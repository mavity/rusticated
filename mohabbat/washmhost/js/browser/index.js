// ─────────────────────────────────────────────────────────────────────────────
// washmhost.js — Unified Rusticated WASM Browser Host
// Implements the rusticated WASM ABI ("env" import object) for the browser,
// backed directly by asynchronous IndexedDB storage and a cooperative,
// event-driven scheduler.
// ─────────────────────────────────────────────────────────────────────────────

(function () {
'use strict';

// Overlapped.flags: bit 0 is completion, bits 1-23 are shared-reserved, and
// bits 24-31 are operation-specific.
const FLAG_COMPLETED = 1;
// This request flag selects the read-specific u64 offset at ovPtr + 24.
const READ_FLAG_POSITIONAL = 1 << 24;

// ── WASI (wasip1) errno mapping ───────────────────────────────────────────────
const wasiSuccess          = 0;
const wasiE2BIG            = 1;
const wasiEACCES           = 2;
const wasiEADDRINUSE       = 3;
const wasiEADDRNOTAVAIL    = 4;
const wasiEAFNOSUPPORT     = 5;
const wasiEAGAIN           = 6;
const wasiEALREADY         = 7;
const wasiEBADF            = 8;
const wasiEBADMSG          = 9;
const wasiEBUSY            = 10;
const wasiECANCELED        = 11;
const wasiECHILD           = 12;
const wasiECONNABORTED     = 13;
const wasiECONNREFUSED     = 14;
const wasiECONNRESET       = 15;
const wasiEDEADLK          = 16;
const wasiEDESTADDRREQ     = 17;
const wasiEDOM             = 18;
const wasiEDQUOT           = 19;
const wasiEEXIST           = 20;
const wasiEFAULT           = 21;
const wasiEFBIG            = 22;
const wasiEHOSTUNREACH     = 23;
const wasiEIDRM            = 24;
const wasiEILSEQ           = 25;
const wasiEINPROGRESS      = 26;
const wasiEINTR            = 27;
const wasiEINVAL           = 28;
const wasiEIO              = 29;
const wasiEISCONN          = 30;
const wasiEISDIR           = 31;
const wasiELOOP            = 32;
const wasiEMFILE           = 33;
const wasiEMLINK           = 34;
const wasiEMSGSIZE         = 35;
const wasiEMULTIHOP        = 36;
const wasiENAMETOOLONG     = 37;
const wasiENETDOWN         = 38;
const wasiENETRESET        = 39;
const wasiENETUNREACH      = 40;
const wasiENFILE           = 41;
const wasiENOBUFS          = 42;
const wasiENODEV           = 43;
const wasiENOENT           = 44;
const wasiENOEXEC          = 45;
const wasiENOLCK           = 46;
const wasiENOLINK          = 47;
const wasiENOMEM           = 48;
const wasiENOMSG           = 49;
const wasiENOPROTOOPT      = 50;
const wasiENOSPC           = 51;
const wasiENOSYS           = 52;
const wasiENOTCONN         = 53;
const wasiENOTDIR          = 54;
const wasiENOTEMPTY        = 55;
const wasiENOTRECOVERABLE  = 56;
const wasiENOTSOCK         = 57;
const wasiENOTSUP          = 58;
const wasiENOTTY           = 59;
const wasiENXIO            = 60;
const wasiEOVERFLOW        = 61;
const wasiEOWNERDEAD       = 62;
const wasiEPERM            = 63;
const wasiEPIPE            = 64;
const wasiEPROTO           = 65;
const wasiEPROTONOSUPPORT  = 66;
const wasiEPROTOTYPE       = 67;
const wasiERANGE           = 68;
const wasiEROFS            = 69;
const wasiESPIPE           = 70;
const wasiESRCH            = 71;
const wasiESTALE           = 72;
const wasiETIMEDOUT        = 73;
const wasiETXTBSY          = 74;
const wasiEXDEV            = 75;
const wasiENOTCAPABLE      = 76;

function mapErrno(e) {
  if (!e) return wasiSuccess;
  switch (e.code || e.name) {
    case 'ENOENT':
    case 'NotFoundError':     return wasiENOENT;
    case 'ESRCH':             return wasiESRCH;
    case 'EINTR':             return wasiEINTR;
    case 'EIO':               return wasiEIO;
    case 'ENXIO':             return wasiENXIO;
    case 'EBADF':             return wasiEBADF;
    case 'ECHILD':            return wasiECHILD;
    case 'EAGAIN':            return wasiEAGAIN;
    case 'ENOMEM':
    case 'QuotaExceededError':return wasiENOMEM;
    case 'EACCES':            return wasiEACCES;
    case 'EFAULT':            return wasiEFAULT;
    case 'EBUSY':             return wasiEBUSY;
    case 'EEXIST':            return wasiEEXIST;
    case 'EFBIG':             return wasiEFBIG;
    case 'EXDEV':             return wasiEXDEV;
    case 'ENODEV':            return wasiENODEV;
    case 'ENOTDIR':           return wasiENOTDIR;
    case 'EISDIR':            return wasiEISDIR;
    case 'EINVAL':            return wasiEINVAL;
    case 'ELOOP':              return wasiELOOP;
    case 'EMFILE':            return wasiEMFILE;
    case 'ENOSPC':            return wasiENOSPC;
    case 'ENOSYS':            return wasiENOSYS;
    case 'ENOTSUP':           return wasiENOTSUP;
    case 'EPIPE':             return wasiEPIPE;
    case 'ERANGE':            return wasiERANGE;
    case 'ENOTEMPTY':         return wasiENOTEMPTY;
    case 'ECONNREFUSED':      return wasiECONNREFUSED;
    case 'EADDRINUSE':        return wasiEADDRINUSE;
    case 'ECANCELED':
    case 'AbortError':        return wasiECANCELED;
    default:
      return wasiEIO;
  }
}

// ── Path resolution ──────────────────────────────────────────────────────────
function resolvePath(baseCwd, target) {
  let full;
  const t = String(target ?? '').replace(/\\/g, '/');
  if (t.startsWith('/')) {
    full = t;
  } else {
    const cwd = String(baseCwd || '/').replace(/\\/g, '/');
    full = cwd.endsWith('/') ? cwd + t : cwd + '/' + t;
  }
  const parts = [];
  for (const seg of full.split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      if (parts.length > 0) parts.pop();
    } else {
      parts.push(seg);
    }
  }
  return '/' + parts.join('/');
}

// ── Virtual Eval Dylib Handles ──────────────────────────────────────────────
const EVAL_LIB_HANDLE = 0xEEEE0001n;
const EVAL_SYM_HANDLE = 0xEEEE0002n;

// ── Stat Marshalling (112 bytes little-endian) ───────────────────────────────
const STAT_KIND_UNKNOWN = 0;
const STAT_KIND_FILE    = 1;
const STAT_KIND_DIR     = 2;
const STAT_KIND_SYMLINK = 3;

function storedTimeNs(entry, field, legacyField, fallback = null) {
  const value = entry[field];
  if (typeof value === 'bigint') return value;
  if (typeof value === 'number' && Number.isFinite(value)) return BigInt(Math.trunc(value));
  const legacyValue = entry[legacyField];
  if (typeof legacyValue === 'number' && Number.isFinite(legacyValue)) {
    return BigInt(Math.trunc(legacyValue)) * 1_000_000n;
  }
  return fallback;
}

function normalizeEntryTimes(entry) {
  const mtimeNs = storedTimeNs(entry, 'mtimeNs', 'mtime', BigInt(Date.now()) * 1_000_000n);
  const atimeNs = storedTimeNs(entry, 'atimeNs', 'atime', mtimeNs);
  entry.mtimeNs = mtimeNs;
  entry.atimeNs = atimeNs;
  return entry;
}

function updateEntryMtime(entry) {
  const now = Date.now();
  entry.mtime = now;
  entry.mtimeNs = BigInt(now) * 1_000_000n;
}

function marshalStat(entry) {
  const isDir = entry.type === 'dir';
  const isSymlink = entry.type === 'symlink';
  const kind = isDir ? STAT_KIND_DIR : isSymlink ? STAT_KIND_SYMLINK : STAT_KIND_FILE;
  const modeBase = isDir ? 0o040000 : isSymlink ? 0o120000 : 0o100000;
  const mode = modeBase | ((entry.mode ?? (isDir ? 0o755 : 0o644)) & 0o7777);
  const symlinkSize = isSymlink
    ? (entry.targetBytes?.length ?? new TextEncoder().encode(entry.target ?? '').length)
    : 0;
  const size = BigInt(entry.size ?? (isSymlink ? symlinkSize : entry.content ? entry.content.length : 0));
  const mtimeNs = storedTimeNs(entry, 'mtimeNs', 'mtime', BigInt(Date.now()) * 1_000_000n);
  const atimeNs = storedTimeNs(entry, 'atimeNs', 'atime', mtimeNs);
  const ctimeNs = storedTimeNs(entry, 'ctimeNs', 'ctime', mtimeNs);
  const birthtimeNs = storedTimeNs(entry, 'birthtimeNs', 'birthtime', mtimeNs);
  const blksize = 4096n;
  const blocks = (size + 511n) / 512n;
  const validMask = (1n << 2n) | (1n << 3n) | (1n << 6n) |
    (1n << 10n) | (1n << 11n);

  const ab = new ArrayBuffer(112);
  const view = new DataView(ab);
  view.setUint32(0, kind, true);
  view.setUint32(4, mode, true);
  view.setUint32(8, 0, true);     // uid
  view.setUint32(12, 0, true);    // gid
  view.setBigUint64(16, size, true);
  view.setBigInt64(24, mtimeNs, true);
  view.setBigInt64(32, atimeNs, true);
  view.setBigInt64(40, ctimeNs, true);
  view.setBigInt64(48, birthtimeNs, true);
  view.setBigUint64(56, 1n, true);
  view.setBigUint64(64, 0n, true);
  view.setBigUint64(72, 0n, true);
  view.setBigUint64(80, 0n, true);
  view.setBigInt64(88, blksize, true);
  view.setBigInt64(96, blocks, true);
  view.setBigUint64(104, validMask, true);
  return new Uint8Array(ab);
}

// ── Overlapped struct write helper ───────────────────────────────────────────
// Layout: u32 FLAG_COMPLETED | u32 errorCode | u64 continued | u64 resultExt
function writeOverlapped(view, ovPtr, errorCode, continued, resultExt) {
  view.setUint32(ovPtr,      FLAG_COMPLETED, true);
  view.setUint32(ovPtr + 4,  errorCode,      true);
  view.setBigUint64(ovPtr + 8,  BigInt(continued), true);
  view.setBigUint64(ovPtr + 16, BigInt(resultExt), true);
}

// ── Asynchronous IndexedDB Storage ───────────────────────────────────────────
class AsyncIndexedDBFS {
  constructor(dbName = 'RusticatedFS') {
    this.dbName = dbName;
    this.db = null;
  }

  async init() {
    if (typeof indexedDB === 'undefined') {
      // Fallback in-memory map for headless/non-browser testing environments
      this.memFallback = new Map();
      return;
    }
    this.db = await new Promise((resolve, reject) => {
      const req = indexedDB.open(this.dbName, 1);
      req.onupgradeneeded = (e) => {
        const db = e.target.result;
        if (!db.objectStoreNames.contains('files')) {
          db.createObjectStore('files', { keyPath: 'path' });
        }
      };
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
  }

  async getEntry(path) {
    if (this.memFallback) return this.memFallback.get(path) || null;
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction('files', 'readonly');
      const store = tx.objectStore('files');
      const req = store.get(path);
      req.onsuccess = () => resolve(req.result || null);
      req.onerror = () => reject(req.error);
    });
  }

  async putEntry(entry) {
    normalizeEntryTimes(entry);
    if (this.memFallback) {
      this.memFallback.set(entry.path, entry);
      return;
    }
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction('files', 'readwrite');
      const store = tx.objectStore('files');
      const req = store.put(entry);
      req.onsuccess = () => resolve();
      req.onerror = () => reject(req.error);
    });
  }

  async removeEntry(path) {
    if (this.memFallback) {
      return this.memFallback.delete(path);
    }
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction('files', 'readwrite');
      const store = tx.objectStore('files');
      const req = store.delete(path);
      req.onsuccess = () => resolve(true);
      req.onerror = () => reject(req.error);
    });
  }

  async readdir(dirPath) {
    const normDir = dirPath.endsWith('/') ? dirPath : dirPath + '/';
    let entries = [];
    if (this.memFallback) {
      for (const [p, e] of this.memFallback) {
        if (p !== dirPath && p.startsWith(normDir)) {
          const rest = p.slice(normDir.length);
          if (!rest.includes('/')) entries.push(e);
        }
      }
      return entries;
    }
    return new Promise((resolve, reject) => {
      const tx = this.db.transaction('files', 'readonly');
      const store = tx.objectStore('files');
      const req = store.getAll();
      req.onsuccess = () => {
        const all = req.result || [];
        const res = all.filter(e => {
          if (e.path === dirPath) return false;
          if (e.path.startsWith(normDir)) {
            const rest = e.path.slice(normDir.length);
            return !rest.includes('/');
          }
          return false;
        });
        resolve(res);
      };
      req.onerror = () => reject(req.error);
    });
  }

  async seed(extraEntries = []) {
    const existing = await this.getEntry('/');
    if (existing) return; // already seeded

    const now = Date.now();
    const encoder = new TextEncoder();
    const defaultEntries = [
      { path: '/', type: 'dir', mode: 0o755, mtime: now },
      { path: '/bin', type: 'dir', mode: 0o755, mtime: now },
      { path: '/etc', type: 'dir', mode: 0o755, mtime: now },
      { path: '/etc/hosts', type: 'file', content: encoder.encode('127.0.0.1 localhost\n'), size: 20, mode: 0o644, mtime: now },
      { path: '/etc/hostname', type: 'file', content: encoder.encode('rusticated-browser\n'), size: 19, mode: 0o644, mtime: now },
      { path: '/etc/passwd', type: 'file', content: encoder.encode('root:x:0:0:root:/root:/bin/sh\nuser:x:1000:1000:user:/home/user:/bin/sh\n'), size: 73, mode: 0o644, mtime: now },
      { path: '/etc/motd', type: 'file', content: encoder.encode('Welcome to the Rusticated Browser Environment!\n'), size: 47, mode: 0o644, mtime: now },
      { path: '/home', type: 'dir', mode: 0o755, mtime: now },
      { path: '/home/user', type: 'dir', mode: 0o755, mtime: now },
      { path: '/dev', type: 'dir', mode: 0o755, mtime: now },
      { path: '/tmp', type: 'dir', mode: 0o777, mtime: now },
      { path: '/var', type: 'dir', mode: 0o755, mtime: now },
      { path: '/usr', type: 'dir', mode: 0o755, mtime: now },
      ...extraEntries
    ];

    for (const ent of defaultEntries) {
      if (!ent.size) ent.size = ent.content ? ent.content.length : 0;
      await this.putEntry(ent);
    }
  }
}

function browserFilesystemError(code, message) {
  return Object.assign(new Error(message), { code });
}

function createBrowserFilesystem(baseFS) {
  const filesystem = {
    init() {
      return baseFS.init();
    },

    seed(extraEntries) {
      return baseFS.seed(extraEntries);
    },

    getEntry(path) {
      return baseFS.getEntry(path);
    },

    putEntry(entry) {
      return baseFS.putEntry(entry);
    },

    removeEntry(path) {
      return baseFS.removeEntry(path);
    },

    readdir(path) {
      return baseFS.readdir(path);
    },

    async statEntry(path) {
      if (typeof baseFS.statEntry === 'function') return baseFS.statEntry(path);
      return baseFS.getEntry(path);
    },

    async chmodEntry(entry) {
      if (typeof baseFS.chmodEntry === 'function') return baseFS.chmodEntry(entry);
      if (entry.type === 'file' && entry.content === undefined) {
        const current = await baseFS.getEntry(entry.path);
        return baseFS.putEntry({ ...(current || {}), ...entry });
      }
      return baseFS.putEntry(entry);
    },

    async setEntryTimes(entry) {
      if (typeof baseFS.setEntryTimes === 'function') return baseFS.setEntryTimes(entry);
      if (entry.type === 'file' && entry.content === undefined) {
        const current = await baseFS.getEntry(entry.path);
        return baseFS.putEntry({ ...(current || {}), ...entry });
      }
      return baseFS.putEntry(entry);
    },

    async renameEntry(source, destination) {
      if (source === destination) return true;
      if (destination.startsWith(`${source}/`)) {
        throw browserFilesystemError('EINVAL', 'cannot move a directory into itself');
      }
      if (typeof baseFS.renameEntry === 'function') {
        return baseFS.renameEntry(source, destination);
      }
      if (!(await filesystem.getEntry(source))) return false;
      if (await filesystem.getEntry(destination)) {
        throw browserFilesystemError('EEXIST', `destination already exists: ${destination}`);
      }

      async function copyTree(sourcePath, destinationPath) {
        const entry = await filesystem.getEntry(sourcePath);
        if (!entry) {
          throw browserFilesystemError('ENOENT', `no such file or directory: ${sourcePath}`);
        }
        if (entry.type === 'dir') {
          await filesystem.putEntry({
            path: destinationPath,
            type: 'dir',
            mode: entry.mode || 0o755,
            mtime: entry.mtime
          });
          for (const child of await filesystem.readdir(sourcePath)) {
            const name = child.path.slice(sourcePath === '/' ? 1 : sourcePath.length + 1);
            await copyTree(child.path, `${destinationPath}/${name}`);
          }
          return;
        }
        await filesystem.putEntry({ ...entry, path: destinationPath });
      }

      async function removeTree(path) {
        const entry = await filesystem.getEntry(path);
        if (!entry) return;
        if (entry.type === 'dir') {
          for (const child of await filesystem.readdir(path)) {
            await removeTree(child.path);
          }
        }
        await filesystem.removeEntry(path);
      }

      await copyTree(source, destination);
      try {
        await removeTree(source);
      } catch (error) {
        try {
          await removeTree(destination);
        } catch (cleanupError) {
          throw new Error(
            `move failed: ${error.message}; destination cleanup failed: ${cleanupError.message}`
          );
        }
        throw error;
      }
      return true;
    },

    async resolveEntryPath(pathValue, cwd = '/', followFinal = true) {
      const raw = String(pathValue || '').replace(/\\/g, '/');
      const absolute = raw.startsWith('/') ? raw : `${cwd}/${raw}`;
      const pending = absolute.split('/');
      const resolved = [];
      let followed = 0;
      let finalEntry = null;

      while (pending.length > 0) {
        const component = pending.shift();
        if (!component || component === '.') continue;
        if (component === '..') {
          resolved.pop();
          finalEntry = null;
          continue;
        }

        const candidate = `/${resolved.concat(component).join('/')}`;
        const hasMore = pending.some((part) => part !== '' && part !== '.');
        const entry = await filesystem.statEntry(candidate);
        if (!entry) {
          if (hasMore) {
            throw browserFilesystemError('ENOENT', `no such file or directory: ${candidate}`);
          }
          return { path: candidate, entry: null };
        }

        if (entry.type === 'symlink' && (hasMore || followFinal)) {
          if (++followed > 40) {
            throw browserFilesystemError('ELOOP', 'too many symbolic links');
          }
          if (typeof entry.target !== 'string' || entry.target.length === 0) {
            throw browserFilesystemError('ENOENT', 'empty symbolic link target');
          }
          if (entry.target.startsWith('/')) resolved.length = 0;
          pending.unshift(...entry.target.replace(/\\/g, '/').split('/'));
          finalEntry = null;
          continue;
        }
        if (hasMore && entry.type !== 'dir') {
          throw browserFilesystemError('ENOTDIR', `not a directory: ${candidate}`);
        }
        resolved.push(component);
        finalEntry = entry;
      }

      const path = resolved.length === 0 ? '/' : `/${resolved.join('/')}`;
      return {
        path,
        entry: finalEntry !== null ? finalEntry : await filesystem.statEntry(path)
      };
    }
  };

  return filesystem;
}

// ── HostState: Handles, Overlapped Ops, and Wakers ────────────────────────────
class HostState {
  constructor(memory = null) {
    this.memory = memory;
    this.handles = new Map();
    this.nextHandle = 3n;

    // stdio descriptors
    this.handles.set(0n, { type: 'stdin', fd: 0 });
    this.handles.set(1n, { type: 'stdout', fd: 1 });
    this.handles.set(2n, { type: 'stderr', fd: 2 });

    this.activeOps = new Map(); // ovPtr -> { opId, cancel }
    this.nextOpId = 1;
    this.pendingCount = 0;

    // Signal waiters: signum -> Map<ovPtr, opId>
    this.signalWaiters = new Map();
    this.completionQueue = [];

    // Stdin FIFO and pending read requests
    this.stdinBuffer = [];
    this.pendingStdinReads = []; // { ovPtr, opId, ptr, len }

    this.cwd = '/home/user';
    this.forcedExitCode = -1;
    this.rawTtyMode = 0;

    this.terminalAttached = false;
    this.stdoutCb = null;
    this.stderrCb = null;
    this.getTtySizeCb = () => ({ cols: 80, rows: 24 });
    this.setTtySizeCb = null;
    this.onExitCb = null;
    this.earlyOutput = [];

    // Async wake coordination
    this._wakeResolver = null;
  }

  get view() {
    return new DataView(this.memory.buffer);
  }

  getGuestSlice(ptr, len) {
    return new Uint8Array(this.memory.buffer, ptr, len);
  }

  allocHandle(item) {
    const h = this.nextHandle++;
    this.handles.set(h, item);
    return h;
  }

  getHandle(h) {
    return this.handles.get(typeof h === 'bigint' ? h : BigInt(h));
  }

  freeHandle(h) {
    const bh = typeof h === 'bigint' ? h : BigInt(h);
    const item = this.handles.get(bh);
    if (!item) return;
    this.handles.delete(bh);
    if (bh >= 3n && item.close) {
      try { item.close(); } catch (_) {}
    }
  }

  registerOp(ovPtr, cancel = null) {
    const existing = this.activeOps.get(ovPtr);
    if (existing) {
      if (typeof existing.cancel === 'function') existing.cancel();
    } else {
      this.pendingCount++;
    }
    const opId = this.nextOpId++;
    this.activeOps.set(ovPtr, { opId, cancel });
    return opId;
  }

  setOpCancel(ovPtr, opId, cancel) {
    const active = this.activeOps.get(ovPtr);
    if (active && active.opId === opId) {
      active.cancel = cancel;
    }
  }

  isOpActive(ovPtr, opId) {
    const active = this.activeOps.get(ovPtr);
    return active !== undefined && active.opId === opId;
  }

  completeOp(ovPtr, opId, errorCode, continued, resultExt, extraBytes = null) {
    if (!this.isOpActive(ovPtr, opId)) return false;
    this.activeOps.delete(ovPtr);
    this.pendingCount--;
    writeOverlapped(this.view, ovPtr, errorCode, continued, resultExt);
    if (extraBytes && extraBytes.length > 0) {
      this.getGuestSlice(ovPtr + 24, extraBytes.length).set(extraBytes);
    }
    return true;
  }

  cancelOp(ovPtr) {
    const active = this.activeOps.get(ovPtr);
    if (!active) return false;
    if (typeof active.cancel === 'function') active.cancel();
    return this.completeOp(ovPtr, active.opId, wasiECANCELED, 0, 0);
  }

  hasPending() {
    return this.pendingCount > 0;
  }

  enqueue(fn) {
    this.completionQueue.push(fn);
    this.wakeScheduler();
  }

  drainQueue() {
    while (this.completionQueue.length > 0) {
      const fn = this.completionQueue.shift();
      fn();
    }
  }

  wakeScheduler() {
    if (this._wakeResolver) {
      const resolve = this._wakeResolver;
      this._wakeResolver = null;
      resolve();
    }
  }

  waitForNotification() {
    if (this.completionQueue.length > 0) return Promise.resolve();
    return new Promise((resolve) => {
      this._wakeResolver = resolve;
    });
  }

  writeOverlapped(ovPtr, errorCode, continued, resultExt) {
    writeOverlapped(this.view, ovPtr, errorCode, continued, resultExt);
  }

  // ── Stdin interaction ──────────────────────────────────────────────────────
  pushStdin(data) {
    const encoder = new TextEncoder();
    const bytes = typeof data === 'string' ? encoder.encode(data) : data;
    for (let i = 0; i < bytes.length; i++) {
      this.stdinBuffer.push(bytes[i]);
    }
    this.pumpStdinReads();
    this.wakeScheduler();
  }

  pumpStdinReads() {
    if (this.pendingStdinReads.length === 0 || this.stdinBuffer.length === 0) return;
    const { ovPtr, opId, ptr, len } = this.pendingStdinReads.shift();
    if (!this.isOpActive(ovPtr, opId)) {
      this.pumpStdinReads();
      return;
    }
    const toRead = Math.min(len, this.stdinBuffer.length);
    const chunk = this.stdinBuffer.splice(0, toRead);
    const guestBuf = this.getGuestSlice(ptr, toRead);
    guestBuf.set(chunk);

    this.enqueue(() => {
      this.completeOp(ovPtr, opId, 0, 0, toRead);
    });
  }

  // ── Signals ────────────────────────────────────────────────────────────────
  triggerSignal(signum) {
    let completed = 0;
    const waiters = this.signalWaiters.get(signum);
    if (waiters && waiters.size > 0) {
      this.signalWaiters.delete(signum);
      for (const [ovPtr, opId] of waiters) {
        this.enqueue(() => {
          this.completeOp(ovPtr, opId, 0, 0, signum);
        });
        completed++;
      }
    }
    this.wakeScheduler();
    return completed;
  }
}

// ── ABI Import Constructor ───────────────────────────────────────────────────
function makeBrowserImports(hostState, fs, params = {}) {
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  let systemInfoSnapshot = null;
  const systemInfoWaiters = new Map();
  let systemInfoTimer = null;
  let systemInfoTimerGeneration = 0;

  const currentSystemContext = () => ({
    locale: typeof navigator !== 'undefined' && navigator ? navigator.language || '' : '',
    timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone || '',
    appearance: typeof matchMedia === 'function'
      ? (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light')
      : ''
  });

  const stopSystemInfoPolling = () => {
    if (systemInfoTimer !== null) {
      clearTimeout(systemInfoTimer);
      systemInfoTimer = null;
      systemInfoTimerGeneration++;
    }
  };

  const armSystemInfoPolling = () => {
    if (systemInfoTimer !== null || systemInfoWaiters.size === 0) return;
    const generation = ++systemInfoTimerGeneration;
    systemInfoTimer = setTimeout(() => {
      const current = currentSystemContext();
      if (generation !== systemInfoTimerGeneration) return;
      systemInfoTimer = null;
      if (systemInfoWaiters.size === 0) return;
      if (current.locale === systemInfoSnapshot.locale &&
          current.timeZone === systemInfoSnapshot.timeZone &&
          current.appearance === systemInfoSnapshot.appearance) {
        armSystemInfoPolling();
        return;
      }

      systemInfoSnapshot = current;
      const waiters = [...systemInfoWaiters.entries()];
      systemInfoWaiters.clear();
      for (const [ovPtr, opId] of waiters) {
        hostState.enqueue(() => hostState.completeOp(ovPtr, opId, wasiSuccess, 0, 0));
      }
    }, 250);
  };

  const system_info_wait = (ovPtr) => {
    const ptr = Number(ovPtr) >>> 0;
    if (systemInfoSnapshot === null) systemInfoSnapshot = currentSystemContext();
    const opId = hostState.registerOp(ptr, () => {
      systemInfoWaiters.delete(ptr);
      if (systemInfoWaiters.size === 0) stopSystemInfoPolling();
    });
    systemInfoWaiters.set(ptr, opId);
    armSystemInfoPolling();
  };

  if (typeof params.stdout === 'function') {
    hostState.stdoutCb = params.stdout;
    hostState.terminalAttached = true;
  }
  if (typeof params.stderr === 'function') {
    hostState.stderrCb = params.stderr;
    hostState.terminalAttached = true;
  }
  if (typeof params.getTtySize === 'function') {
    hostState.getTtySizeCb = params.getTtySize;
    hostState.terminalAttached = true;
  }
  if (typeof params.setTtySize === 'function') {
    hostState.setTtySizeCb = params.setTtySize;
    hostState.terminalAttached = true;
  }
  if (typeof params.onExit === 'function') {
    hostState.onExitCb = params.onExit;
  }
  const args = params.args || ['vegetable'];
  const envObj = params.env || {
    TERM: 'xterm-256color',
    COLORTERM: 'truecolor',
    PATH: '/bin',
    HOME: '/home/user'
  };
  const extensions = params.extensions || {};

  function pathStr(ptr, len) {
    const raw = decoder.decode(hostState.getGuestSlice(Number(ptr), Number(len)));
    return resolvePath(hostState.cwd, raw);
  }

  async function resolveStoredPath(path, followFinal = true) {
    return fs.resolveEntryPath(path, hostState.cwd, followFinal);
  }

  function finishPipeReads(pipe) {
    while (pipe.readers.length > 0 && (pipe.buffer.length > 0 || pipe.writerClosed || pipe.readerClosed)) {
      const request = pipe.readers.shift();
      const targetHost = request.hostState || hostState;
      if (!targetHost.isOpActive(request.ovPtr, request.opId)) continue;
      if (pipe.readerClosed) {
        targetHost.enqueue(() => targetHost.completeOp(request.ovPtr, request.opId, wasiEBADF, 0, 0));
        continue;
      }
      const count = Math.min(request.len, pipe.buffer.length);
      if (count > 0) {
        targetHost.getGuestSlice(request.ptr, count).set(pipe.buffer.splice(0, count));
      }
      targetHost.enqueue(() => targetHost.completeOp(request.ovPtr, request.opId, 0, 0, count));
    }
  }

  const env = {
    // ── Process & Environment ────────────────────────────────────────────────
    get_args: (ptr, len) => {
      let totalLen = 0;
      const encoded = args.map(a => {
        const e = encoder.encode(a + '\0');
        totalLen += e.length;
        return e;
      });
      if (ptr !== 0 && len >= totalLen) {
        let offset = Number(ptr);
        for (const e of encoded) {
          hostState.getGuestSlice(offset, e.length).set(e);
          offset += e.length;
        }
      }
      return (BigInt(args.length) << 32n) | BigInt(totalLen);
    },

    get_env: (ptr, len) => {
      const pairs = Array.isArray(envObj)
        ? envObj
        : Object.entries(envObj).map(([k, v]) => `${k}=${v}`);
      let totalLen = 0;
      const encoded = pairs.map(p => {
        const e = encoder.encode(p + '\0');
        totalLen += e.length;
        return e;
      });
      if (ptr !== 0 && len >= totalLen) {
        let offset = Number(ptr);
        for (const e of encoded) {
          hostState.getGuestSlice(offset, e.length).set(e);
          offset += e.length;
        }
      }
      return (BigInt(pairs.length) << 32n) | BigInt(totalLen);
    },

    get_cwd: (ptr, len) => {
      const enc = encoder.encode(hostState.cwd);
      if (ptr !== 0) {
        const n = Math.min(enc.length, Number(len));
        hostState.getGuestSlice(Number(ptr), n).set(enc.subarray(0, n));
      }
      return BigInt(enc.length);
    },

    set_cwd: (ptr, len) => {
      const p = pathStr(ptr, len);
      // Asynchronously verify against fs or update cwd optimistically
      hostState.cwd = p;
      return 0;
    },

    get_time: () => BigInt(Date.now()) * 1000000n,

    get_random: (ptr, len) => {
      if (typeof crypto !== 'undefined' && crypto.getRandomValues) {
        crypto.getRandomValues(hostState.getGuestSlice(Number(ptr), Number(len)));
      }
    },

    timer_set: (ovPtr, delayMs) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const timer = setTimeout(() => {
        hostState.enqueue(() => {
          hostState.completeOp(ptr, opId, 0, 0, 0);
        });
      }, Math.max(0, Number(delayMs)));
      hostState.setOpCancel(ptr, opId, () => clearTimeout(timer));
    },

    cancel: (ovPtr) => {
      hostState.cancelOp(Number(ovPtr));
    },

    process_exit: (code) => {
      hostState.forcedExitCode = Number(code);
    },

    host_panic: (ptr, len) => {
      const msg = decoder.decode(hostState.getGuestSlice(Number(ptr), Number(len)));
      console.error('[HOST PANIC]', msg);
      if (typeof hostState.stderrCb === 'function') {
        hostState.stderrCb(encoder.encode(`\r\n[HOST PANIC]: ${msg}\r\n`));
      }
      throw new Error(`Guest panicked: ${msg}`);
    },

    rusticated_debug: (val) => {
      console.debug('[GUEST DEBUG]', Number(val));
    },

    // ── Overlapped I/O ───────────────────────────────────────────────────────
    read: (ovPtr, handle, ptr, len) => {
      const ovPtrNum = Number(ovPtr) >>> 0;
      const opId = hostState.registerOp(ovPtrNum);
      const view = hostState.view;
      const requestFlags = view.getUint32(ovPtrNum, true);
      if ((requestFlags & ~READ_FLAG_POSITIONAL) !== 0) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }

      const positioned = (requestFlags & READ_FLAG_POSITIONAL) !== 0;
      let position = null;
      if (positioned) {
        if (ovPtrNum + 32 > view.byteLength) {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
          return;
        }
        const offset = view.getBigUint64(ovPtrNum + 24, true);
        if (offset > BigInt(Number.MAX_SAFE_INTEGER)) {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEOVERFLOW, 0, 0));
          return;
        }
        position = Number(offset);
      }

      const h = hostState.getHandle(handle);
      const uPtr = Number(ptr) >>> 0;
      const uLen = Number(len) >>> 0;

      if (!h) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEBADF, 0, 0));
        return;
      }
      if (positioned && h.type !== 'file') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiESPIPE, 0, 0));
        return;
      }
      if (uPtr + uLen > view.byteLength) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }

      if (h.type === 'stdin') {
        if (typeof h.onRead === 'function') {
          h.onRead(ovPtrNum, opId, uPtr, uLen);
          return;
        }
        if (hostState.stdinBuffer.length > 0) {
          const toRead = Math.min(uLen, hostState.stdinBuffer.length);
          const chunk = hostState.stdinBuffer.splice(0, toRead);
          hostState.getGuestSlice(uPtr, toRead).set(chunk);
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, toRead));
        } else {
          // Park read until stdin data is pushed
          const waiter = { ovPtr: Number(ovPtr), opId, ptr: uPtr, len: uLen };
          hostState.pendingStdinReads.push(waiter);
          hostState.setOpCancel(ovPtrNum, opId, () => {
            const idx = hostState.pendingStdinReads.indexOf(waiter);
            if (idx >= 0) hostState.pendingStdinReads.splice(idx, 1);
          });
        }
        return;
      }

      if (h.type === 'null') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, 0, 0, 0));
        return;
      }

      if (h.type === 'pipe_r' || h.type === 'pty') {
        const pipe = h.type === 'pty' ? h.outPipe : h.pipe;
        if (uLen === 0) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 0));
          return;
        }
        const reader = { hostState, ovPtr: Number(ovPtr), opId, ptr: uPtr, len: uLen };
        pipe.readers.push(reader);
        hostState.setOpCancel(ovPtrNum, opId, () => {
          const idx = pipe.readers.indexOf(reader);
          if (idx >= 0) pipe.readers.splice(idx, 1);
        });
        finishPipeReads(pipe);
        return;
      }

      if (h.type === 'file') {
        const entry = h.entry;
        const offset = positioned ? position : (h.offset || 0);
        const available = entry.content ? entry.content.length - offset : 0;
        const toRead = Math.min(uLen, Math.max(0, available));
        if (toRead > 0 && entry.content) {
          hostState.getGuestSlice(uPtr, toRead).set(entry.content.subarray(offset, offset + toRead));
          if (!positioned) h.offset = offset + toRead;
        }
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, 0, 0, toRead));
        return;
      }

      if (h.type === 'proxy') {
        Promise.resolve(h.proxy.read(uLen)).then((chunk) => {
          hostState.enqueue(() => {
            if (!hostState.isOpActive(ovPtrNum, opId)) return;
            const n = Math.min(uLen, chunk ? chunk.length : 0);
            if (n > 0) hostState.getGuestSlice(uPtr, n).set(chunk.subarray(0, n));
            hostState.completeOp(ovPtrNum, opId, 0, 0, n);
          });
        }).catch((err) => {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, mapErrno(err), 0, 0));
        });
        return;
      }

      hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
    },

    write: (ovPtr, handle, ptr, len) => {
      const h = hostState.getHandle(handle);
      const opId = hostState.registerOp(Number(ovPtr));
      const uPtr = Number(ptr);
      const uLen = Number(len);

      if (!h) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEBADF, 0, 0));
        return;
      }

      const chunk = hostState.getGuestSlice(uPtr, uLen).slice();

      if (h.type === 'stdout') {
        if (typeof hostState.stdoutCb === 'function') {
          hostState.stdoutCb(chunk);
        } else if (Array.isArray(hostState.earlyOutput)) {
          hostState.earlyOutput.push({ stream: 'stdout', bytes: chunk });
        }
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        return;
      }

      if (h.type === 'stderr') {
        if (typeof hostState.stderrCb === 'function') {
          hostState.stderrCb(chunk);
        } else if (Array.isArray(hostState.earlyOutput)) {
          hostState.earlyOutput.push({ stream: 'stderr', bytes: chunk });
        }
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        return;
      }

      if (h.type === 'null') {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        return;
      }

      if (h.type === 'pipe_w' || h.type === 'pty') {
        const pipe = h.type === 'pty' ? h.inPipe : h.pipe;
        if (pipe.readerClosed) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEPIPE, 0, 0));
          return;
        }
        for (const byte of chunk) pipe.buffer.push(byte);
        finishPipeReads(pipe);
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        return;
      }

      if (h.type === 'file') {
        const entry = h.entry;
        const offset = h.offset || 0;
        const needed = offset + uLen;
        let buf = entry.content;
        if (!buf || buf.length < needed) {
          const next = new Uint8Array(Math.max(needed, (buf ? buf.length : 0) * 2));
          if (buf) next.set(buf);
          buf = next;
        }
        buf.set(chunk, offset);
        const newSize = Math.max(entry.size || 0, needed);
        entry.size = newSize;
        entry.content = buf.subarray(0, newSize);
        updateEntryMtime(entry);
        h.offset = needed;

        fs.putEntry(entry).then(() => {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        }).catch((err) => {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
        });
        return;
      }

      if (h.type === 'proxy') {
        try {
          h.proxy.write(chunk);
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        } catch (err) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
        }
        return;
      }

      hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
    },

    handle_truncate: (ovPtr, handle, length) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const h = hostState.getHandle(handle);
      if (!h) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
        return;
      }
      if (h.type !== 'file' || !h.entry || h.entry.type !== 'file') {
        const err = h.entry?.type === 'dir' ? wasiEISDIR : wasiEBADF;
        hostState.enqueue(() => hostState.completeOp(ptr, opId, err, 0, 0));
        return;
      }

      let size;
      if (typeof length === 'bigint') {
        if (length < 0n) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
          return;
        }
        if (length > BigInt(Number.MAX_SAFE_INTEGER)) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEFBIG, 0, 0));
          return;
        }
        size = Number(length);
      } else if (typeof length === 'number' && Number.isSafeInteger(length)) {
        if (length < 0) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
          return;
        }
        size = length;
      } else {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
        return;
      }

      let content;
      try {
        content = new Uint8Array(size);
      } catch (err) {
        hostState.enqueue(() => hostState.completeOp(
          ptr,
          opId,
          err instanceof RangeError ? wasiEFBIG : mapErrno(err),
          0,
          0
        ));
        return;
      }

      const previous = h.entry.content;
      if (previous) content.set(previous.subarray(0, Math.min(previous.length, size)));
      const updatedEntry = { ...h.entry, content, size };
      updateEntryMtime(updatedEntry);

      fs.putEntry(updatedEntry).then(() => {
        Object.assign(h.entry, updatedEntry);
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    handle_close: (handle) => {
      hostState.freeHandle(handle);
      return 0;
    },

    seek: (ovPtr, handle, offset, whence) => {
      const h = hostState.getHandle(handle);
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!h || h.type !== 'file') {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
        return;
      }

      const currentOffset = Number(h.offset || 0);
      const fileSize = Number(h.entry.size ?? h.entry.content?.length ?? 0);
      const seekOffset = Number(offset);
      const whenceValue = Number(whence);
      const base = whenceValue === 0 ? 0
        : whenceValue === 1 ? currentOffset
        : whenceValue === 2 ? fileSize
        : NaN;
      const nextOffset = base + seekOffset;
      if (!Number.isSafeInteger(seekOffset) || !Number.isSafeInteger(nextOffset) || nextOffset < 0) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
        return;
      }

      h.offset = nextOffset;
      hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, nextOffset));
    },

    // ── Filesystem ───────────────────────────────────────────────────────────
    path_open: (ovPtr, pathPtr, pathLen, flags, mode) => {
      const p = pathStr(pathPtr, pathLen);
      const opId = hostState.registerOp(Number(ovPtr));

      if (p === '/dev/eval' || p === 'dev/eval') {
        const evalProxy = {
          reqChunks: [],
          respBytes: null,
          readOffset: 0,
          write(chunk) {
            this.reqChunks.push(chunk);
          },
          read(uLen) {
            if (!this.respBytes) {
              let totalLen = 0;
              for (const c of this.reqChunks) totalLen += c.length;
              const allReq = new Uint8Array(totalLen);
              let off = 0;
              for (const c of this.reqChunks) {
                allReq.set(c, off);
                off += c.length;
              }
              const code = decoder.decode(allReq);
              let resultPromise;
              try {
                const res = (0, eval)(code);
                resultPromise = Promise.resolve(res);
              } catch (syncErr) {
                resultPromise = Promise.reject(syncErr);
              }
              return resultPromise.then((val) => {
                const text = String(val ?? '');
                const encoded = encoder.encode(text);
                const out = new Uint8Array(1 + encoded.length);
                out[0] = 0; // status ok
                out.set(encoded, 1);
                this.respBytes = out;
                const sliceLen = Math.min(uLen, out.length - this.readOffset);
                const chunk = out.subarray(this.readOffset, this.readOffset + sliceLen);
                this.readOffset += sliceLen;
                return chunk;
              }).catch((err) => {
                const errText = String(err?.stack || err?.message || err);
                const encoded = encoder.encode(errText);
                const out = new Uint8Array(1 + encoded.length);
                out[0] = 1; // status error
                out.set(encoded, 1);
                this.respBytes = out;
                const sliceLen = Math.min(uLen, out.length - this.readOffset);
                const chunk = out.subarray(this.readOffset, this.readOffset + sliceLen);
                this.readOffset += sliceLen;
                return chunk;
              });
            }
            if (this.readOffset >= this.respBytes.length) {
              return new Uint8Array(0); // EOF
            }
            const sliceLen = Math.min(uLen, this.respBytes.length - this.readOffset);
            const chunk = this.respBytes.subarray(this.readOffset, this.readOffset + sliceLen);
            this.readOffset += sliceLen;
            return chunk;
          }
        };
        const handle = hostState.allocHandle({
          type: 'proxy',
          proxy: evalProxy,
        });
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, Number(handle)));
        return;
      }

      const openFlags = Number(flags);
      const O_CREAT = 64;
      const O_EXCL = 128;
      const O_TRUNC = 512;
      const O_APPEND = 1024;

      const exclusive = (openFlags & O_CREAT) !== 0 && (openFlags & O_EXCL) !== 0;
      const existingLink = exclusive ? fs.getEntry(p) : Promise.resolve(null);
      Promise.all([resolveStoredPath(p, true), existingLink]).then(([resolved, rawEntry]) => {
        const resolvedPath = resolved.path;
        let entry = resolved.entry;
        if (exclusive && (rawEntry || entry)) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEEXIST, 0, 0));
          return null;
        }
        if (!entry) {
          // If write flags allow creation
          if ((openFlags & O_CREAT) !== 0) {
            const newEntry = { path: resolvedPath, type: 'file', content: new Uint8Array(0), size: 0, mode: Number(mode) || 0o644 };
            updateEntryMtime(newEntry);
            newEntry.atimeNs = newEntry.mtimeNs;
            return fs.putEntry(newEntry).then(() => newEntry);
          }
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOENT, 0, 0));
          return null;
        }
        if (entry.type === 'file' && (openFlags & O_TRUNC) !== 0) {
          entry.content = new Uint8Array(0);
          entry.size = 0;
          updateEntryMtime(entry);
          return fs.putEntry(entry).then(() => entry);
        }
        if (entry.type === 'file' && entry.content === undefined) {
          return fs.getEntry(resolvedPath);
        }
        return entry;
      }).then((entry) => {
        if (!entry) return;
        const initialOffset = (entry.type === 'file' && (openFlags & O_APPEND) !== 0)
          ? Number(entry.size ?? entry.content?.length ?? 0)
          : 0;
        const handle = hostState.allocHandle({
          type: entry.type === 'dir' ? 'dir' : 'file',
          entry,
          offset: initialOffset,
          flags: openFlags
        });
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, Number(handle)));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_stat: (ovPtr, pathPtr, pathLen, flags, outPtr, outLen) => {
      const p = pathStr(pathPtr, pathLen);
      const opId = hostState.registerOp(Number(ovPtr));

      if (p === '/dev/eval' || p === 'dev/eval') {
        if (Number(outLen) < 112) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiERANGE, 0, 112));
          return;
        }
        const statBytes = marshalStat({ path: p, type: 'file', size: 0, mode: 0o666, mtime: Date.now() });
        hostState.getGuestSlice(Number(outPtr), 112).set(statBytes);
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 112));
        return;
      }

      const noFollow = (Number(flags) & 1) !== 0;
      resolveStoredPath(p, !noFollow).then(({ entry }) => {
        if (!entry) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOENT, 0, 0));
          return;
        }
        if (Number(outLen) < 112) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiERANGE, 0, 112));
          return;
        }
        const statBytes = marshalStat(entry);
        hostState.getGuestSlice(Number(outPtr), 112).set(statBytes);
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 112));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_link: (ovPtr, sourcePtr, sourceLen, newPathPtr, newPathLen, flags) => {
      const source = pathStr(sourcePtr, sourceLen);
      const newPath = pathStr(newPathPtr, newPathLen);
      const flagBits = Number(flags);
      const opId = hostState.registerOp(Number(ovPtr));
      if ((flagBits & ~1) !== 0) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
        return;
      }
      hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOTSUP, 0, 0));
    },

    path_symlink: (ovPtr, targetPtr, targetLen, linkPathPtr, linkPathLen, targetKind) => {
      const targetBytes = hostState.getGuestSlice(Number(targetPtr), Number(targetLen)).slice();
      const target = decoder.decode(targetBytes);
      const linkPath = pathStr(linkPathPtr, linkPathLen);
      const kind = Number(targetKind);
      const opId = hostState.registerOp(Number(ovPtr));
      if (!Number.isInteger(kind) || kind < 0 || kind > 2) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
        return;
      }
      resolveStoredPath(linkPath, false).then(({ path: resolvedLink, entry }) => {
        if (entry) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEEXIST, 0, 0));
          return;
        }
        const linkEntry = {
          path: resolvedLink,
          type: 'symlink',
          target,
          targetBytes,
          size: targetBytes.length,
          mode: 0o777,
          mtime: Date.now()
        };
        return fs.putEntry(linkEntry).then(() => {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiSuccess, 0, 0));
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_readlink: (ovPtr, pathPtr, pathLen, outPtr, outLen) => {
      const p = pathStr(pathPtr, pathLen);
      const output = hostState.getGuestSlice(Number(outPtr), Number(outLen));
      const opId = hostState.registerOp(Number(ovPtr));
      resolveStoredPath(p, false).then(({ entry }) => {
        if (!entry) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOENT, 0, 0));
          return;
        }
        if (entry.type !== 'symlink') {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
          return;
        }
        const target = entry.targetBytes
          ? new Uint8Array(entry.targetBytes)
          : encoder.encode(entry.target ?? '');
        if (target.length > output.length) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiERANGE, 0, target.length));
          return;
        }
        hostState.enqueue(() => {
          if (!hostState.isOpActive(Number(ovPtr), opId)) return;
          output.set(target);
          hostState.completeOp(Number(ovPtr), opId, wasiSuccess, 0, target.length);
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    dir_read: (ovPtr, handle, bufPtr, bufLen) => {
      const h = hostState.getHandle(handle);
      const opId = hostState.registerOp(Number(ovPtr));

      if (!h || h.type !== 'dir') {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEBADF, 0, 0));
        return;
      }

      fs.readdir(h.entry.path).then((children) => {
        let offset = 0;
        const dest = hostState.getGuestSlice(Number(bufPtr), Number(bufLen));
        const startIdx = h.dirIdx || 0;
        let count = 0;

        for (let i = startIdx; i < children.length; i++) {
          const c = children[i];
          const name = c.path.slice(c.path.lastIndexOf('/') + 1);
          const encName = encoder.encode(name);
          const entryLen = 1 + encName.length + 1;
          if (offset + entryLen > Number(bufLen)) break;
          dest[offset] = c.type === 'dir' ? 2 : c.type === 'symlink' ? 3 : 1;
          dest.subarray(offset + 1, offset + entryLen).set(encName);
          dest[offset + entryLen - 1] = 0;
          offset += entryLen;
          count++;
          h.dirIdx = i + 1;
        }
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, offset));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_chmod: (ovPtr, pathPtr, pathLen, mode) => {
      const p = pathStr(pathPtr, pathLen);
      const opId = hostState.registerOp(Number(ovPtr));
      resolveStoredPath(p, true).then(({ entry }) => {
        if (!entry) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOENT, 0, 0));
          return;
        }
        entry.mode = Number(mode);
        return Promise.resolve(fs.chmodEntry(entry)).then(() => {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 0));
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_set_times: (ovPtr, pathPtr, pathLen, atimeSec, atimeNsec, mtimeSec, mtimeNsec, flags) => {
      const p = pathStr(pathPtr, pathLen);
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const flagBits = Number(flags);
      const setAtime = (flagBits & 0x01) !== 0;
      const atimeNow = (flagBits & 0x02) !== 0;
      const setMtime = (flagBits & 0x04) !== 0;
      const mtimeNow = (flagBits & 0x08) !== 0;
      const invalid = (flagBits & ~0x1f) !== 0 ||
        (setAtime && atimeNow) || (setMtime && mtimeNow) ||
        (setAtime && (Number(atimeNsec) < 0 || Number(atimeNsec) >= 1_000_000_000)) ||
        (setMtime && (Number(mtimeNsec) < 0 || Number(mtimeNsec) >= 1_000_000_000));
      if (invalid) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
        return;
      }

      const noFollow = (flagBits & 0x10) !== 0;
      resolveStoredPath(p, !noFollow).then(({ entry }) => {
        if (!entry) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOENT, 0, 0));
          return;
        }
        if (entry.type === 'symlink') {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOTSUP, 0, 0));
          return;
        }
        normalizeEntryTimes(entry);
        if (setAtime) {
          entry.atimeNs = BigInt(atimeSec) * 1_000_000_000n + BigInt(atimeNsec);
        } else if (atimeNow) {
          entry.atimeNs = BigInt(Date.now()) * 1_000_000n;
        }
        if (setMtime) {
          entry.mtimeNs = BigInt(mtimeSec) * 1_000_000_000n + BigInt(mtimeNsec);
          entry.mtime = Number(entry.mtimeNs / 1_000_000n);
        } else if (mtimeNow) {
          updateEntryMtime(entry);
        }
        if (!setAtime && !atimeNow && !setMtime && !mtimeNow) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiSuccess, 0, 0));
          return;
        }
        return Promise.resolve(fs.setEntryTimes(entry)).then(() => {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiSuccess, 0, 0));
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    path_remove: (ovPtr, pathPtr, pathLen, flags = 0) => {
      const p = pathStr(pathPtr, pathLen);
      const opId = hostState.registerOp(Number(ovPtr));
      const removeFlags = Number(flags);
      if (removeFlags !== 0 && removeFlags !== 0x200) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
        return;
      }
      resolveStoredPath(p, false).then(({ path: resolved, entry }) => {
        if (!entry) return false;
        if (removeFlags === 0x200 && entry.type !== 'dir') {
          throw Object.assign(new Error('not a directory'), { code: 'ENOTDIR' });
        }
        if (removeFlags === 0 && entry.type === 'dir') {
          throw Object.assign(new Error('is a directory'), { code: 'EISDIR' });
        }
        return fs.removeEntry(resolved);
      }).then((ok) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, ok ? 0 : wasiENOENT, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_mkdir: (ovPtr, pathPtr, pathLen, mode) => {
      const p = pathStr(pathPtr, pathLen);
      const opId = hostState.registerOp(Number(ovPtr));
      resolveStoredPath(p, false).then(({ path: resolved, entry: existing }) => {
        if (existing) throw Object.assign(new Error('file exists'), { code: 'EEXIST' });
        const entry = { path: resolved, type: 'dir', mode: Number(mode) || 0o755, mtime: Date.now() };
        return fs.putEntry(entry).then(() => {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 0));
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    path_rename: (ovPtr, srcPtr, srcLen, dstPtr, dstLen) => {
      const src = pathStr(srcPtr, srcLen);
      const dst = pathStr(dstPtr, dstLen);
      const opId = hostState.registerOp(Number(ovPtr));
      Promise.all([resolveStoredPath(src, false), resolveStoredPath(dst, false)]).then(([source, destination]) =>
        fs.renameEntry(source.path, destination.path)).then((ok) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, ok === false ? wasiENOENT : 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    // ── TTY & Terminal ───────────────────────────────────────────────────────
    signal_wait: (ovPtr, signum) => {
      const sig = Number(signum);
      const ptr = Number(ovPtr);
      let waiters = hostState.signalWaiters.get(sig);
      if (!waiters) {
        waiters = new Map();
        hostState.signalWaiters.set(sig, waiters);
      }
      const opId = hostState.registerOp(ptr, () => {
        const current = hostState.signalWaiters.get(sig);
        if (current) {
          current.delete(ptr);
          if (current.size === 0) hostState.signalWaiters.delete(sig);
        }
      });
      waiters.set(ptr, opId);
    },

    tty_get_size: (ptrOrHandle) => {
      if (typeof ptrOrHandle === 'bigint') {
        const h = hostState.getHandle(ptrOrHandle);
        if (h && typeof h.cols === 'number' && typeof h.rows === 'number') {
          return ((h.cols & 0xffff) << 16) | (h.rows & 0xffff);
        }
      }
      const sizeCb = typeof hostState.getTtySizeCb === 'function'
        ? hostState.getTtySizeCb
        : (() => ({ cols: 80, rows: 24 }));
      const { cols, rows } = sizeCb();
      if (typeof ptrOrHandle !== 'bigint' && ptrOrHandle !== 0) {
        const view = hostState.view;
        view.setUint16(Number(ptrOrHandle), rows, true);
        view.setUint16(Number(ptrOrHandle) + 2, cols, true);
      }
      return ((cols & 0xffff) << 16) | (rows & 0xffff);
    },

    tty_set_size: (handle, cols, rows) => {
      const h = hostState.getHandle(handle);
      if (!h) return wasiEBADF;
      if (!Number.isInteger(cols) || !Number.isInteger(rows) || cols <= 0 || rows <= 0 || cols > 0xffff || rows > 0xffff) {
        return wasiEINVAL;
      }
      if (typeof h.resize === 'function') {
        h.resize(cols, rows);
        return wasiSuccess;
      }
      if (h.type !== 'stdin' && h.type !== 'stdout' && h.type !== 'stderr') return wasiENOTTY;
      if (typeof hostState.setTtySizeCb !== 'function') return wasiENOTTY;
      hostState.setTtySizeCb(cols, rows);
      return wasiSuccess;
    },

    tty_set_mode: (handle, mode) => {
      hostState.rawTtyMode = Number(mode);
      return 0;
    },

    fd_isatty: (handle) => {
      const h = hostState.getHandle(handle);
      if (!h) return 0;
      if (typeof h.isatty === 'boolean') return h.isatty ? 1 : 0;
      return (h.type === 'stdin' || h.type === 'stdout' || h.type === 'stderr' || h.type === 'pty') ? 1 : 0;
    },

    get_platform_info: (ptr, maxLen) => {
      const descriptor = new Uint8Array(1264);
      const view = new DataView(descriptor.buffer);
      view.setUint32(0, 1, true);
      descriptor[4] = '/'.charCodeAt(0);
      descriptor[5] = ':'.charCodeAt(0);
      view.setUint16(6, 0, true);
      descriptor[18] = 32;

      const setString = (offset, value) => {
        descriptor.set(encoder.encode(value).subarray(0, 63), offset);
      };
      setString(20, 'browser');
      setString(84, 'browser');
      setString(220, 'washmhost');
      setString(548, '/home/user');
      setString(612, '/tmp');
      const memoryGB = Number(typeof navigator !== 'undefined' && navigator ? navigator.deviceMemory : 0);
      if (Number.isFinite(memoryGB) && memoryGB > 0) {
        descriptor[680] = 1;
        descriptor[681] = 2;
        view.setBigUint64(688, BigInt(Math.floor(memoryGB * 1024 ** 3)), true);
      }

      const systemContext = currentSystemContext();
      view.setUint32(936, 1, true);
      const setContextString = (offset, size, value) => {
        let written = 0;
        for (const character of value) {
          const bytes = encoder.encode(character);
          if (written + bytes.length >= size) break;
          descriptor.set(bytes, offset + written);
          written += bytes.length;
        }
      };
      setContextString(940, 64, systemContext.locale);
      setContextString(1004, 64, systemContext.timeZone);
      setContextString(1196, 32, systemContext.appearance);

      if (Number(maxLen) < descriptor.length) return wasiE2BIG;
      hostState.getGuestSlice(Number(ptr), descriptor.length).set(descriptor);
      return 0;
    },
    system_info_wait,

    // ── Extension & Dynamic Library Hooks ────────────────────────────────────
    dylib_open: (ovPtr, pathPtr, pathLen, flags) => {
      const raw = decoder.decode(hostState.getGuestSlice(Number(pathPtr), Number(pathLen)));
      const opId = hostState.registerOp(Number(ovPtr));
      if (raw === 'eval' || raw.endsWith('/eval')) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, EVAL_LIB_HANDLE));
        return;
      }
      if (!extensions.dylib) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOSYS, 0, 0));
        return;
      }
      const libPath = pathStr(pathPtr, pathLen);
      Promise.resolve(extensions.dylib.open(libPath, Number(flags))).then((handle) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, handle == null ? wasiENOENT : 0, 0, handle || 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    dylib_sym: (ovPtr, libHandle, symPtr, symLen) => {
      const sym = decoder.decode(hostState.getGuestSlice(Number(symPtr), Number(symLen)));
      const opId = hostState.registerOp(Number(ovPtr));
      if (BigInt(libHandle) === EVAL_LIB_HANDLE) {
        if (sym === 'eval') {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, EVAL_SYM_HANDLE));
        } else {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOENT, 0, 0));
        }
        return;
      }
      if (!extensions.dylib || !extensions.dylib.resolveSymbol) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOSYS, 0, 0));
        return;
      }
      Promise.resolve(extensions.dylib.resolveSymbol(BigInt(libHandle), sym)).then((symHandle) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, symHandle == null ? wasiENOENT : 0, 0, symHandle || 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    dylib_resolve: (libHandle, symPtr, symLen) => {
      const sym = decoder.decode(hostState.getGuestSlice(Number(symPtr), Number(symLen)));
      if (BigInt(libHandle) === EVAL_LIB_HANDLE) {
        return sym === 'eval' ? EVAL_SYM_HANDLE : 0;
      }
      if (!extensions.dylib || !extensions.dylib.resolveSymbol) return 0;
      return extensions.dylib.resolveSymbol(BigInt(libHandle), sym) || 0;
    },

    dylib_close: (ovPtr, libHandle) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (BigInt(libHandle) === EVAL_LIB_HANDLE) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
        return;
      }
      if (!extensions.dylib || !extensions.dylib.close) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
        return;
      }
      Promise.resolve().then(() => extensions.dylib.close(BigInt(libHandle))).then(() => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    dylib_call: (ovPtr, symHandle, sigPtr, sigLen, argsPtr, argsCount, parentInvID, resultsPtr, resultsCap) => {
      const opId = hostState.registerOp(Number(ovPtr));
      if (BigInt(symHandle) === EVAL_SYM_HANDLE) {
        try {
          const count = Number(argsCount || 0);
          const base = Number(argsPtr || 0);
          if (count < 5 || base === 0) {
            hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
            return;
          }
          const initialView = hostState.view;
          const codePtr = Number(initialView.getBigUint64(base + 0, true));
          const codeLen = Number(initialView.getBigUint64(base + 8, true));
          const outPtr = Number(initialView.getBigUint64(base + 16, true));
          const outCap = Number(initialView.getBigUint64(base + 24, true));
          const outLenPtr = Number(initialView.getBigUint64(base + 32, true));

          const code = decoder.decode(hostState.getGuestSlice(codePtr, codeLen));

          const finishEval = (status, text) => {
            const rawStr = String(text ?? '');
            const encoded = encoder.encode(rawStr);
            const currentView = hostState.view;
            if (outLenPtr !== 0) {
              currentView.setUint32(outLenPtr, encoded.length, true);
            }
            if (outCap > 0 && encoded.length > 0 && outPtr !== 0) {
              const toCopy = Math.min(outCap, encoded.length);
              hostState.getGuestSlice(outPtr, toCopy).set(encoded.subarray(0, toCopy));
            }
            let rc = BigInt(status);
            if (encoded.length > outCap) {
              rc = 2n; // buffer overflow
              if (typeof globalThis !== 'undefined') {
                evalOverflow = rawStr;
              }
            }
            if (Number(resultsCap || 0) > 0 && Number(resultsPtr || 0) !== 0) {
              currentView.setBigUint64(Number(resultsPtr), rc, true);
            }
            hostState.completeOp(Number(ovPtr), opId, 0, 0, rc);
          };

          let result;
          try {
            result = (0, eval)(code);
          } catch (syncErr) {
            hostState.enqueue(() => finishEval(1, syncErr?.stack || syncErr?.message || String(syncErr)));
            return;
          }

          if (result != null && typeof result.then === 'function') {
            Promise.resolve(result).then(
              (val) => hostState.enqueue(() => finishEval(0, val)),
              (err) => hostState.enqueue(() => finishEval(1, err?.stack || err?.message || String(err)))
            );
          } else {
            hostState.enqueue(() => finishEval(0, result));
          }
        } catch (e) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(e), 0, 0));
        }
        return;
      }

      if (!extensions.dylib || !extensions.dylib.call) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOSYS, 0, 0));
        return;
      }
      Promise.resolve(extensions.dylib.call(BigInt(symHandle), Number(sigPtr), Number(sigLen), { hostState, fs, argsPtr, argsCount, parentInvID, resultsPtr, resultsCap })).then((res) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, res || 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      });
    },

    dylib_alloc: (ovPtr, libHandle, size, align) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.dylib || !extensions.dylib.alloc) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      Promise.resolve().then(() => extensions.dylib.alloc(BigInt(libHandle), BigInt(size), Number(align))).then((address) => {
        if (address == null) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOMEM, 0, 0));
          return;
        }
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, address));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    dylib_free: (ovPtr, libHandle, address) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.dylib || !extensions.dylib.free) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      Promise.resolve().then(() => extensions.dylib.free(BigInt(libHandle), BigInt(address))).then(() => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    dylib_read_mem: (ovPtr, libHandle, address, guestPtr, length) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.dylib || !extensions.dylib.readMem) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      Promise.resolve().then(() => extensions.dylib.readMem(BigInt(libHandle), BigInt(address), Number(length))).then((bytes) => {
        if (!(bytes instanceof Uint8Array) || bytes.length < Number(length)) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEIO, 0, 0));
          return;
        }
        hostState.getGuestSlice(Number(guestPtr), Number(length)).set(bytes.subarray(0, Number(length)));
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    dylib_write_mem: (ovPtr, libHandle, address, guestPtr, length) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.dylib || !extensions.dylib.writeMem) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      const bytes = hostState.getGuestSlice(Number(guestPtr), Number(length)).slice();
      Promise.resolve().then(() => extensions.dylib.writeMem(BigInt(libHandle), BigInt(address), bytes)).then(() => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    dylib_callback_register: (ovPtr, libHandle, sigPtr, sigLen, cbOvPtr, cbOvLen) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.dylib || !extensions.dylib.registerCallback) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      const signature = hostState.getGuestSlice(Number(sigPtr), Number(sigLen)).slice();
      Promise.resolve().then(() => extensions.dylib.registerCallback(
        BigInt(libHandle),
        signature,
        Number(cbOvPtr),
        Number(cbOvLen),
        { hostState, fs }
      )).then((trampoline) => {
        if (trampoline == null) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
          return;
        }
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, trampoline));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    // ── Network Hooks ────────────────────────────────────────────────────────
    net_open: (ovPtr, addrPtr, addrLen, port, flags) => {
      const addr = decoder.decode(hostState.getGuestSlice(Number(addrPtr), Number(addrLen)));
      const opId = hostState.registerOp(Number(ovPtr));
      if (!extensions.net || !extensions.net.open) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiENOTSUP, 0, 0));
        return;
      }
      try {
        const proxy = extensions.net.open(addr, Number(port), Number(flags));
        if (!proxy) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiECONNREFUSED, 0, 0));
          return;
        }
        hostState.enqueue(() => {
          if (!hostState.isOpActive(Number(ovPtr), opId)) {
            if (typeof proxy.close === 'function') {
              Promise.resolve().then(() => proxy.close()).catch((error) => {
                console.error('failed to close cancelled network connection:', error);
              });
            }
            return;
          }
          const handle = hostState.allocHandle({ type: 'proxy', proxy });
          hostState.completeOp(Number(ovPtr), opId, 0, 0, Number(handle));
        });
      } catch (err) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, mapErrno(err), 0, 0));
      }
    },

    net_accept: (ovPtr, handle) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.net || !extensions.net.accept) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOTSUP, 0, 0));
        return;
      }
      Promise.resolve().then(() => extensions.net.accept(BigInt(handle))).then((proxy) => {
        if (!hostState.isOpActive(ptr, opId)) {
          if (proxy && typeof proxy.close === 'function') {
            Promise.resolve().then(() => proxy.close()).catch((error) => {
              console.error('failed to close cancelled accepted connection:', error);
            });
          }
          return;
        }
        if (!proxy) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiECONNABORTED, 0, 0));
          return;
        }
        const clientHandle = hostState.allocHandle({ type: 'proxy', proxy });
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, Number(clientHandle)));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    net_lookup: (ovPtr, hostPtr, hostLen, outPtr, outLen) => {
      const hostname = decoder.decode(hostState.getGuestSlice(Number(hostPtr), Number(hostLen)));
      const opId = hostState.registerOp(Number(ovPtr));
      if (hostname === '127.0.0.1' || hostname === 'localhost') {
        const ip = new Uint8Array([127, 0, 0, 1]);
        hostState.getGuestSlice(Number(outPtr), Math.min(4, Number(outLen))).set(ip);
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, 4));
        return;
      }
      hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEHOSTUNREACH, 0, 0));
    },

    net_cert_verify: (ovPtr, namePtr, nameLen, chainPtr, chainLen) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      if (!extensions.net || !extensions.net.verifyCertificate) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
        return;
      }
      const name = decoder.decode(hostState.getGuestSlice(Number(namePtr), Number(nameLen)));
      const chain = hostState.getGuestSlice(Number(chainPtr), Number(chainLen)).slice();
      Promise.resolve().then(() => extensions.net.verifyCertificate(name, chain)).then((verified) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, verified ? 1 : 0));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    // ── Process Control & Kwemu ARM64 ELF Dispatch ───────────────────────────
    process_spawn: (ovPtr, cfgPtr, cfgLen) => {
      const ovPtrNum = Number(ovPtr) >>> 0;
      const opId = hostState.registerOp(ovPtrNum);
      const uPtr = Number(cfgPtr) >>> 0;
      const uLen = Number(cfgLen) >>> 0;
      if (uLen === 0 || uPtr + uLen > hostState.view.byteLength) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }
      const cfgBytes = hostState.getGuestSlice(uPtr, uLen).slice();
      const parsed = parseProcessSpawnConfig(cfgBytes, decoder);
      if (!parsed.program) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }

      const mergedEnv = mergeProcessEnv(envObj, parsed.envVars);
      const childCwd = parsed.cwd ? resolvePath(hostState.cwd, parsed.cwd) : hostState.cwd;

      (async () => {
        const resolved = await resolveExecutableForKwemuBrowser(fs, childCwd, mergedEnv, parsed.program, parsed.args);
        if (!resolved.isArm64) {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiENOSYS, 0, 0));
          return;
        }
        const kwemuModule = await loadKwemuModule(params);
        if (!kwemuModule) {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiENOSYS, 0, 0));
          return;
        }
        const spawned = await spawnKwemuProcess({
          kwemuModule,
          parentHost: hostState,
          fs,
          params,
          args: [resolved.program, ...resolved.args],
          env: mergedEnv,
          cwd: childCwd,
          stdio: parsed.stdio,
          finishPipeReads
        });
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, 0, 0, spawned.extResult, spawned.extra));
      })().catch((err) => {
        console.error('[washmhost] process_spawn failed:', err);
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, mapErrno(err), 0, 0));
      });
    },
    process_pipe: (ovPtr) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const pipe = { buffer: [], readers: [], readerClosed: false, writerClosed: false, readerRefs: 1, writerRefs: 1 };
      const readHandle = hostState.allocHandle({
        type: 'pipe_r',
        pipe,
        close: () => {
          pipe.readerRefs = Math.max(0, (pipe.readerRefs || 1) - 1);
          if (pipe.readerRefs === 0) {
            pipe.readerClosed = true;
            pipe.buffer.length = 0;
            finishPipeReads(pipe);
          }
        }
      });
      const writeHandle = hostState.allocHandle({
        type: 'pipe_w',
        pipe,
        close: () => {
          pipe.writerRefs = Math.max(0, (pipe.writerRefs || 1) - 1);
          if (pipe.writerRefs === 0) {
            pipe.writerClosed = true;
            finishPipeReads(pipe);
          }
        }
      });
      const resultExt = (writeHandle << 32n) | readHandle;
      hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, resultExt));
    },
    process_wait: (ovPtr, procHandle) => {
      const ovPtrNum = Number(ovPtr) >>> 0;
      const opId = hostState.registerOp(ovPtrNum);
      const proc = hostState.getHandle(procHandle);
      if (!proc || proc.type !== 'process') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEBADF, 0, 0));
        return;
      }
      if (proc.exited) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, 0, 0, proc.exitCode));
        return;
      }
      const waiter = { ovPtr: ovPtrNum, opId };
      proc.waiters.push(waiter);
      hostState.setOpCancel(ovPtrNum, opId, () => {
        const idx = proc.waiters.indexOf(waiter);
        if (idx >= 0) proc.waiters.splice(idx, 1);
      });
    },
    process_signal: (procHandle, signum) => {
      const proc = hostState.getHandle(procHandle);
      if (!proc || proc.type !== 'process') return wasiEBADF;
      const sig = Number(signum);
      if (sig === 2 || sig === 9 || sig === 15) {
        if (!proc.exited && proc.childHost) {
          proc.childHost.forcedExitCode = 128 + sig;
          proc.childHost.wakeScheduler();
        }
      }
      return 0;
    }
  };

  if (params.kwemuHost) {
    const kh = params.kwemuHost;
    env.kw_host_jit_caps = () => kh.caps();
    env.kw_host_jit_compile = (ptr, len, slot, flags) => kh.compile(ptr, len, slot, flags);
    env.kw_host_jit_free = (slot) => kh.free(slot);
  }

  if (params.kwemuHost) {
    const kh = params.kwemuHost;
    env.kw_host_jit_caps = () => kh.caps();
    env.kw_host_jit_compile = (ptr, len, slot, flags) => kh.compile(ptr, len, slot, flags);
    env.kw_host_jit_free = (slot) => kh.free(slot);
  }

  // ABI aliases for compatibility across builds
  env.proc_spawn = env.process_spawn;
  env.process_kill = env.process_signal;
  env.get_pid = () => 1234n;
  env.process_get_pid = env.get_pid;
  env.fs_chmod = env.path_chmod;
  env.fs_remove = env.path_remove;
  env.fs_mkdir = env.path_mkdir;

  return { env };
}

// ── Kwemu Browser Process Runner ─────────────────────────────────────────────
let cachedKwemuModule = null;
let cachedKwemuPromise = null;

function parseProcessSpawnConfig(cfgBytes, decoder) {
  const parts = [];
  let start = 0;
  for (let i = 0; i < cfgBytes.length; i++) {
    if (cfgBytes[i] === 0) {
      parts.push(decoder.decode(cfgBytes.subarray(start, i)));
      start = i + 1;
    }
  }
  if (start < cfgBytes.length) {
    parts.push(decoder.decode(cfgBytes.subarray(start)));
  }
  const program = parts[0] || '';
  const args = [];
  const envVars = [];
  let cwd = '';
  const stdio = [];
  let section = 0;
  for (let i = 1; i < parts.length; i++) {
    if (parts[i] === '') {
      section++;
      if (section > 3) break;
      continue;
    }
    if (section === 0) args.push(parts[i]);
    else if (section === 1) envVars.push(parts[i]);
    else if (section === 2 && !cwd) cwd = parts[i];
    else if (section === 3) stdio.push(parts[i]);
  }
  return { program, args, envVars, cwd, stdio };
}

function mergeProcessEnv(baseEnv, overrides) {
  const out = {};
  if (Array.isArray(baseEnv)) {
    for (const kv of baseEnv) {
      const eq = kv.indexOf('=');
      if (eq > 0) out[kv.slice(0, eq)] = kv.slice(eq + 1);
    }
  } else if (baseEnv && typeof baseEnv === 'object') {
    Object.assign(out, baseEnv);
  }
  for (const kv of overrides) {
    const eq = kv.indexOf('=');
    if (eq > 0) out[kv.slice(0, eq)] = kv.slice(eq + 1);
  }
  return out;
}

function isArm64ElfBytes(bytes) {
  if (!bytes || bytes.length < 20) return false;
  if (bytes[0] !== 0x7f || bytes[1] !== 0x45 || bytes[2] !== 0x4c || bytes[3] !== 0x46) return false;
  if (bytes[4] !== 2 || bytes[5] !== 1) return false; // ELF64, little-endian
  const machine = bytes[18] | (bytes[19] << 8);
  return machine === 183; // EM_AARCH64
}

function parseShebangLine(bytes) {
  if (!bytes || bytes.length < 2 || bytes[0] !== 0x23 || bytes[1] !== 0x21) return null;
  let end = bytes.length;
  for (let i = 2; i < Math.min(bytes.length, 256); i++) {
    if (bytes[i] === 0x0a || bytes[i] === 0x0d) {
      end = i;
      break;
    }
  }
  const line = new TextDecoder().decode(bytes.subarray(2, end)).trim();
  if (!line) return null;
  const idx = line.search(/\s/);
  if (idx < 0) return { interp: line, arg: '' };
  return { interp: line.slice(0, idx), arg: line.slice(idx).trim() };
}

async function readBrowserExecutable(fs, cwd, envMap, target) {
  if (!target) return null;
  const tryPath = async (p) => {
    try {
      const resolved = await fs.resolveEntryPath(p, cwd, true);
      if (resolved && resolved.entry && resolved.entry.type === 'file') {
        const full = await fs.getEntry(resolved.path);
        const content = (full && full.content) || resolved.entry.content || new Uint8Array(0);
        return { path: resolved.path, content };
      }
    } catch (_) {}
    return null;
  };
  if (target.includes('/')) {
    return tryPath(target);
  }
  const pathStr = envMap.PATH || '/bin';
  for (const dir of pathStr.split(':')) {
    if (!dir) continue;
    const hit = await tryPath(resolvePath(cwd, `${dir}/${target}`));
    if (hit) return hit;
  }
  return null;
}

async function resolveExecutableForKwemuBrowser(fs, cwd, envMap, program, args) {
  let cur = await readBrowserExecutable(fs, cwd, envMap, program);
  if (!cur) return { program, args, isArm64: false };
  let curArgs = [...args];
  for (let depth = 0; depth < 4; depth++) {
    if (isArm64ElfBytes(cur.content)) {
      return { program: cur.path, args: curArgs, isArm64: true };
    }
    const sb = parseShebangLine(cur.content);
    if (!sb) break;
    let interp = sb.interp;
    let extra = sb.arg ? [sb.arg] : [];
    if (interp === '/usr/bin/env' || interp === '/bin/env') {
      const fields = sb.arg.split(/\s+/).filter(Boolean);
      if (fields.length === 0) break;
      interp = fields[0];
      extra = fields.slice(1);
    }
    const next = await readBrowserExecutable(fs, cwd, envMap, interp);
    if (!next) break;
    curArgs = [...extra, cur.path, ...curArgs];
    cur = next;
  }
  return { program: cur.path, args: curArgs, isArm64: isArm64ElfBytes(cur.content) };
}

async function loadKwemuModule(params = {}) {
  if (params.kwemuModule instanceof WebAssembly.Module) {
    return params.kwemuModule;
  }
  if (cachedKwemuModule) return cachedKwemuModule;
  if (cachedKwemuPromise) return cachedKwemuPromise;

  cachedKwemuPromise = (async () => {
    const src = params.kwemu;
    if (src instanceof ArrayBuffer || ArrayBuffer.isView(src)) {
      cachedKwemuModule = await WebAssembly.compile(src);
      return cachedKwemuModule;
    }
    const fetchFn = params.fetch || (typeof fetch === 'function' ? fetch : null);
    if (!fetchFn) return null;
    const candidates = Array.isArray(src)
      ? src
      : (typeof src === 'string' && src ? [src] : ['./kwemu.wasm', './release/dist/kwemu.wasm', './mohabbat/kwemu/zig-out/bin/kwemu.wasm']);
    for (const url of candidates) {
      try {
        const res = await fetchFn(url);
        if (!res.ok) continue;
        const buf = await res.arrayBuffer();
        cachedKwemuModule = await WebAssembly.compile(buf);
        return cachedKwemuModule;
      } catch (_) {}
    }
    return null;
  })();

  const mod = await cachedKwemuPromise;
  if (!mod) cachedKwemuPromise = null;
  return mod;
}

async function spawnKwemuProcess({ kwemuModule, parentHost, fs, params, args, env, cwd, stdio, finishPipeReads }) {
  const childHost = new HostState();
  childHost.cwd = cwd;

  const closers = [];
  const pipeHandles = [];
  let ptySpec = '';
  for (const spec of stdio) {
    if (spec === 'pty' || spec.startsWith('pty:')) {
      ptySpec = spec;
      break;
    }
  }

  let ptyObj = null;
  let ttyCols = 80;
  let ttyRows = 24;

  const wirePipeRead = (pipe, isatty) => ({
    type: 'pipe_r',
    pipe,
    isatty,
    close: () => {
      pipe.readerRefs = Math.max(0, (pipe.readerRefs || 1) - 1);
      if (pipe.readerRefs === 0) {
        pipe.readerClosed = true;
        pipe.buffer.length = 0;
        finishPipeReads(pipe);
      }
    }
  });
  const wirePipeWrite = (pipe, isatty) => ({
    type: 'pipe_w',
    pipe,
    isatty,
    close: () => {
      pipe.writerRefs = Math.max(0, (pipe.writerRefs || 1) - 1);
      if (pipe.writerRefs === 0) {
        pipe.writerClosed = true;
        finishPipeReads(pipe);
      }
    }
  });

  if (ptySpec) {
    if (ptySpec.startsWith('pty:')) {
      const parts = ptySpec.slice(4).split(',');
      if (parts.length >= 2) {
        ttyCols = parseInt(parts[0], 10) || 80;
        ttyRows = parseInt(parts[1], 10) || 24;
      }
      if (parts.length >= 3 && parts[2]) {
        env = { ...env, TERM: parts[2] };
      }
    }
    const inPipe = { buffer: [], readers: [], readerClosed: false, writerClosed: false, readerRefs: 1, writerRefs: 1 };
    const outPipe = { buffer: [], readers: [], readerClosed: false, writerClosed: false, readerRefs: 1, writerRefs: 1 };
    const childIn = wirePipeRead(inPipe, true);
    const childOut = wirePipeWrite(outPipe, true);
    childHost.handles.set(0n, childIn);
    childHost.handles.set(1n, childOut);
    childHost.handles.set(2n, childOut);
    closers.push(() => {
      childIn.close();
      childOut.close();
    });
    ptyObj = {
      type: 'pty',
      inPipe,
      outPipe,
      cols: ttyCols,
      rows: ttyRows,
      resize: (c, r) => {
        ptyObj.cols = c;
        ptyObj.rows = r;
      },
      close: () => {
        inPipe.writerRefs = Math.max(0, inPipe.writerRefs - 1);
        if (inPipe.writerRefs === 0) {
          inPipe.writerClosed = true;
          finishPipeReads(inPipe);
        }
        outPipe.readerRefs = Math.max(0, outPipe.readerRefs - 1);
        if (outPipe.readerRefs === 0) {
          outPipe.readerClosed = true;
          outPipe.buffer.length = 0;
          finishPipeReads(outPipe);
        }
      }
    };
  } else {
    const inheritStdin = {
      type: 'stdin',
      isatty: true,
      onRead: (ovPtr, opId, ptr, len) => {
        if (parentHost.stdinBuffer.length > 0) {
          const toRead = Math.min(len, parentHost.stdinBuffer.length);
          const chunk = parentHost.stdinBuffer.splice(0, toRead);
          childHost.getGuestSlice(ptr, toRead).set(chunk);
          childHost.enqueue(() => childHost.completeOp(ovPtr, opId, 0, 0, toRead));
        } else {
          const waiter = { ovPtr, opId, ptr, len };
          parentHost.pendingStdinReads.push(waiter);
          // Forward parent stdin push to childHost
          const origGetSlice = parentHost.getGuestSlice.bind(parentHost);
          void origGetSlice;
          childHost.setOpCancel(ovPtr, opId, () => {
            const idx = parentHost.pendingStdinReads.indexOf(waiter);
            if (idx >= 0) parentHost.pendingStdinReads.splice(idx, 1);
          });
        }
      }
    };
    const inheritOut = (stream) => ({
      type: stream,
      isatty: false,
      fd: stream === 'stderr' ? 2 : 1
    });
    childHost.handles.set(0n, inheritStdin);
    childHost.handles.set(1n, inheritOut('stdout'));
    childHost.handles.set(2n, inheritOut('stderr'));

    for (let i = 0; i < stdio.length && i < 3; i++) {
      const spec = stdio[i];
      if (spec === 'inherit') {
        continue;
      } else if (spec === 'null') {
        childHost.handles.set(BigInt(i), { type: 'null', isatty: false });
      } else if (spec === 'pipe') {
        const pipe = { buffer: [], readers: [], readerClosed: false, writerClosed: false, readerRefs: 1, writerRefs: 1 };
        if (i === 0) {
          const parentH = parentHost.allocHandle(wirePipeWrite(pipe, false));
          const childR = wirePipeRead(pipe, false);
          childHost.handles.set(0n, childR);
          closers.push(() => childR.close());
          pipeHandles.push(parentH);
        } else {
          const parentH = parentHost.allocHandle(wirePipeRead(pipe, false));
          const childW = wirePipeWrite(pipe, false);
          childHost.handles.set(BigInt(i), childW);
          closers.push(() => childW.close());
          pipeHandles.push(parentH);
        }
      } else if (spec.startsWith('fd:')) {
        const hNum = BigInt(parseInt(spec.slice(3), 10) || 0);
        const target = parentHost.getHandle(hNum);
        if (target) {
          if (target.type === 'pipe_r' && target.pipe) {
            target.pipe.readerRefs = (target.pipe.readerRefs || 1) + 1;
            const cr = wirePipeRead(target.pipe, false);
            childHost.handles.set(BigInt(i), cr);
            closers.push(() => cr.close());
          } else if (target.type === 'pipe_w' && target.pipe) {
            target.pipe.writerRefs = (target.pipe.writerRefs || 1) + 1;
            const cw = wirePipeWrite(target.pipe, false);
            childHost.handles.set(BigInt(i), cw);
            closers.push(() => cw.close());
          } else {
            childHost.handles.set(BigInt(i), target);
          }
        }
      }
    }
  }

  let childInstance = null;
  const jitMods = new Map();
  const kwemuHost = {
    caps: () => 1 | 2 | 16 | 32,
    compile: (ptr, len, slot, flags) => {
      try {
        const bytes = childHost.getGuestSlice(Number(ptr) >>> 0, Number(len) >>> 0).slice();
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          kwemu: {
            memory: childHost.memory,
            __indirect_function_table: childInstance.exports.__indirect_function_table
          }
        });
        jitMods.set(Number(slot), inst);
        if ((Number(flags) & 1) !== 0 && typeof inst.exports.f === 'function') {
          inst.exports.f(0n, 0n, 0n, 0n);
        }
        return 0;
      } catch (err) {
        console.error('[washmhost/kwemu] JIT compile failed:', err);
        return -1;
      }
    },
    free: (slot) => {
      jitMods.delete(Number(slot));
    }
  };

  const childImports = makeBrowserImports(childHost, fs, {
    ...params,
    args,
    env,
    kwemuHost,
    stdout: (bytes) => {
      if (typeof parentHost.stdoutCb === 'function') parentHost.stdoutCb(bytes);
      else if (Array.isArray(parentHost.earlyOutput)) parentHost.earlyOutput.push({ stream: 'stdout', bytes });
    },
    stderr: (bytes) => {
      if (typeof parentHost.stderrCb === 'function') parentHost.stderrCb(bytes);
      else if (Array.isArray(parentHost.earlyOutput)) parentHost.earlyOutput.push({ stream: 'stderr', bytes });
    },
    getTtySize: () => ({ cols: ttyCols, rows: ttyRows })
  });

  childInstance = await WebAssembly.instantiate(kwemuModule, childImports);
  childHost.memory = childInstance.exports.memory;
  const childRun = childInstance.exports.run || childInstance.exports._start;

  const procEntry = {
    type: 'process',
    childHost,
    exited: false,
    exitCode: 0,
    waiters: []
  };
  const childHandle = parentHost.allocHandle(procEntry);

  runEventLoop(childHost, childRun, (code) => {
    procEntry.exited = true;
    procEntry.exitCode = Number(code) || 0;
    jitMods.clear();
    for (const c of closers) {
      try { c(); } catch (_) {}
    }
    const waiters = procEntry.waiters.splice(0);
    for (const w of waiters) {
      parentHost.enqueue(() => parentHost.completeOp(w.ovPtr, w.opId, 0, 0, procEntry.exitCode));
    }
  });

  let ptyHandle = 0n;
  if (ptyObj) {
    ptyHandle = parentHost.allocHandle(ptyObj);
  }

  const extra = new Uint8Array(40);
  const extraView = new DataView(extra.buffer);
  extraView.setBigUint64(0, childHandle, true);
  extraView.setBigUint64(8, ptyHandle, true);

  let extResult = childHandle;
  if (ptyHandle !== 0n) {
    extResult = childHandle | (ptyHandle << 32n);
  } else {
    let packed = 0n;
    for (let j = 0; j < pipeHandles.length && j < 4; j++) {
      packed |= (pipeHandles[j] & 0xffffn) << BigInt(j * 16);
    }
    extResult = childHandle | (packed << 32n);
  }
  return { extResult, extra };
}

// ── Cooperative Event Loop ───────────────────────────────────────────────────
async function runEventLoop(hostState, runFunc, onExit) {
  let firstTurn = true;
  let syncTurns = 0;
  while (true) {
    // 1. Drain pending completions into guest WASM memory
    hostState.drainQueue();

    if (hostState.forcedExitCode !== -1) {
      if (onExit) onExit(hostState.forcedExitCode);
      break;
    }

    // 2. Call guest run loop
    try {
      runFunc();
    } catch (err) {
      if (hostState.forcedExitCode !== -1) {
        if (onExit) onExit(hostState.forcedExitCode);
        break;
      }
      console.error('[washmhost] run() threw error:', err);
      hostState.forcedExitCode = 1;
      if (onExit) onExit(1);
      break;
    }

    // 3. Check for explicit exit
    if (hostState.forcedExitCode !== -1) {
      if (onExit) onExit(hostState.forcedExitCode);
      break;
    }

    // 4. Synchronously queued completions need an immediate next pass
    if (hostState.completionQueue.length > 0) {
      if (++syncTurns % 32 === 0) {
        await new Promise((resolve) => setTimeout(resolve, 0));
      }
      continue;
    }
    syncTurns = 0;

    // 5. A parked guest can have no outstanding host operation yet (for
    // example, before its input goroutine starts). Give startup one extra turn,
    // then sleep until stdin, a signal, or an async completion wakes it.
    if (!hostState.hasPending()) {
      if (firstTurn) {
        firstTurn = false;
        await new Promise((resolve) => setTimeout(resolve, 0));
        continue;
      }
      await hostState.waitForNotification();
      continue;
    }

    // 6. Outstanding ops exist (IndexedDB I/O, timers, net socket).
    // Sleep until notified by enqueue(); do NOT spin-hammer guest.
    firstTurn = false;
    await hostState.waitForNotification();
  }
}

// ── Vegetable Decompression Helper ───────────────────────────────────────────
async function unpackVegetable(buffer) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  const headerSlice = bytes.subarray(0, Math.min(bytes.length, 32768));
  const headerText = new TextDecoder('utf-8', { fatal: false }).decode(headerSlice);

  const parseVar = (patterns) => {
    for (const pat of patterns) {
      const m = headerText.match(pat);
      if (m && m[1]) return parseInt(m[1].trim(), 10);
    }
    return null;
  };

  const poolLen = parseVar([
    /P_LEN\s*=\s*["']?([0-9]+)/,
    /poolLen\s*=\s*["']?([0-9]+)/,
    /set\s+"P_LEN=([0-9]+)/
  ]);
  const pldOff = parseVar([
    /PLD_OFF\s*=\s*["']?([0-9]+)/,
    /payloadOff\s*=\s*["']?([0-9]+)/,
    /set\s+"PLD_OFF=([0-9]+)/
  ]);
  const pldLen = parseVar([
    /PLD_LEN\s*=\s*["']?([0-9]+)/,
    /payloadLen\s*=\s*["']?([0-9]+)/,
    /set\s+"PLD_LEN=([0-9]+)/
  ]);
  const wasmLen = parseVar([
    /wasmLen\s*=\s*["']?([0-9]+)/
  ]);
  const wasmOff = parseVar([
    /wasmOff\s*=\s*["']?([0-9]+)/
  ]);

  if (poolLen === null || pldOff === null || pldLen === null) {
    throw new Error('Invalid vegetable: missing required pool or payload metadata');
  }

  // Locate decompressor WASM
  let decompressorBytes = null;
  if (wasmOff !== null && wasmLen !== null && wasmOff + wasmLen <= bytes.length) {
    decompressorBytes = bytes.subarray(wasmOff, wasmOff + wasmLen);
  } else {
    // Scan for WASM magic in Zone B
    const wasmMagic = [0x00, 0x61, 0x73, 0x6D];
    let found = -1;
    for (let i = 0; i < Math.min(bytes.length - 4, 100000); i++) {
      if (bytes[i] === wasmMagic[0] &&
          bytes[i+1] === wasmMagic[1] &&
          bytes[i+2] === wasmMagic[2] &&
          bytes[i+3] === wasmMagic[3]) {
        found = i;
        break;
      }
    }
    if (found === -1) {
      throw new Error('Decompressor WASM module not found in vegetable');
    }
    const end = (wasmLen !== null) ? found + wasmLen : bytes.length - poolLen;
    decompressorBytes = bytes.subarray(found, end);
  }

  // Instantiate decompressor WASM
  const { instance } = await WebAssembly.instantiate(decompressorBytes, {});
  const { memory, brot_alloc, brot_decompress } = instance.exports;
  if (!brot_alloc || !brot_decompress || !memory) {
    throw new Error('Vegetable decompressor WASM missing required exports');
  }

  const poolStart = bytes.length - poolLen;
  if (poolStart < 0) {
    throw new Error(`Invalid poolStart (${poolStart}) for vegetable of size ${bytes.length}`);
  }
  const compressedPool = bytes.subarray(poolStart);

  const inPtr = brot_alloc(compressedPool.length);
  new Uint8Array(memory.buffer, inPtr, compressedPool.length).set(compressedPool);

  const uncompressedLen = pldOff + pldLen;
  const packed = brot_decompress(inPtr, compressedPool.length, uncompressedLen);
  if (packed === 0n) {
    throw new Error('Vegetable pool decompression failed');
  }

  const outPtr = Number(packed & 0xFFFFFFFFn);
  const brainWasm = new Uint8Array(memory.buffer, outPtr + pldOff, pldLen);

  // Return an isolated ArrayBuffer copy of the payload WASM
  const outBuf = new ArrayBuffer(pldLen);
  new Uint8Array(outBuf).set(brainWasm);
  return outBuf;
}

// ── Main Entry Closure ───────────────────────────────────────────────────────
let evalOverflow = '';
let activeHost = null;

function normalizeVegetableCandidates(target) {
  if (Array.isArray(target)) {
    return target.filter((item) => item !== null && typeof item !== 'undefined' && item !== '');
  }
  if (typeof target === 'string') {
    const trimmed = target.trim();
    if (!trimmed) return ['./kabibi.bat', './release/dist/kabibi.bat'];
    const normalized = trimmed.startsWith('./') || trimmed.startsWith('../') || trimmed.startsWith('/') || /^[a-z]+:\/\//i.test(trimmed)
      ? trimmed
      : `./${trimmed}`;
    const relativeName = normalized.replace(/^\.\//, '');
    if (!relativeName.startsWith('release/dist/') && !normalized.startsWith('/') && !/^[a-z]+:\/\//i.test(normalized)) {
      return [normalized, `./release/dist/${relativeName}`];
    }
    return [normalized];
  }
  if (target !== null && typeof target !== 'undefined') {
    return [target];
  }
  return ['./kabibi.bat', './release/dist/kabibi.bat'];
}

async function resolveWasmBinary(wasmSource, fetchImpl = fetch, onSourceResolved) {
  if (Array.isArray(wasmSource)) {
    if (wasmSource.length === 0) {
      throw new Error('No WASM or vegetable candidates provided');
    }
    let lastError = null;
    for (const candidate of wasmSource) {
      try {
        return await resolveWasmBinary(candidate, fetchImpl, onSourceResolved);
      } catch (err) {
        lastError = err;
      }
    }
    throw lastError || new Error('Failed to load WASM from candidate sources');
  }
  if (typeof wasmSource === 'string') {
    const res = await fetchImpl(wasmSource);
    if (!res.ok) throw new Error(`HTTP ${res.status} fetching WASM from ${wasmSource}`);
    const binary = await res.arrayBuffer();
    if (typeof onSourceResolved === 'function') onSourceResolved(wasmSource);
    return binary;
  }
  if (typeof Response !== 'undefined' && wasmSource instanceof Response) {
    return await wasmSource.arrayBuffer();
  }
  if (typeof Blob !== 'undefined' && wasmSource instanceof Blob) {
    return await wasmSource.arrayBuffer();
  }
  if (ArrayBuffer.isView(wasmSource)) {
    return wasmSource.buffer.slice(wasmSource.byteOffset, wasmSource.byteOffset + wasmSource.byteLength);
  }
  if (wasmSource instanceof ArrayBuffer) {
    return wasmSource;
  }
  throw new Error('Unsupported WASM binary source');
}

async function loadVegetable(candidates = ['./kabibi.bat', './release/dist/kabibi.bat'], options = {}) {
  const wasmCandidates = normalizeVegetableCandidates(candidates);
  return washmhost({
    ...options,
    wasm: wasmCandidates
  });
}

async function washmhost(params = {}) {
  const hostState = new HostState();
  if (typeof params.cwd === 'string' && params.cwd.trim() !== '') {
    hostState.cwd = resolvePath('/', params.cwd);
  }
  const baseFS = params.fs || new AsyncIndexedDBFS(params.dbName || 'RusticatedFS');
  const fs = createBrowserFilesystem(baseFS);

  // Whitebox / Unit Test Mode
  if (params.test === true) {
    if (params.memory) hostState.memory = params.memory;
    await fs.init();
    const { env } = makeBrowserImports(hostState, fs, params);
    return {
      hostState,
      fs,
      env,
      resolvePath: (target) => resolvePath(hostState.cwd, target),
      marshalStat,
      writeOverlapped: (ovPtr, code, cont, ext) => hostState.writeOverlapped(ovPtr, code, cont, ext)
    };
  }

  // Production Mode: Initialize storage
  await fs.init();
  await fs.seed(params.initialFiles || []);

  // Fetch / load WASM binary or Vegetable
  let loadedWasmURL = '';
  let wasmBinary = await resolveWasmBinary(params.wasm, params.fetch || fetch, (source) => {
    loadedWasmURL = source;
  });

  // Check if wasmBinary is a vegetable (.bat / polyglot) instead of raw WASM
  const headBytes = new Uint8Array(wasmBinary, 0, Math.min(wasmBinary.byteLength, 4));
  const isRawWasm = headBytes.length >= 4 &&
                    headBytes[0] === 0x00 &&
                    headBytes[1] === 0x61 &&
                    headBytes[2] === 0x73 &&
                    headBytes[3] === 0x6D;

  if (!isRawWasm) {
    // Unpack payload WASM (brain) directly from the vegetable
    wasmBinary = await unpackVegetable(wasmBinary);
  }

  const { env } = makeBrowserImports(hostState, fs, params);
  const { instance } = await WebAssembly.instantiate(wasmBinary, { env });

  hostState.memory = instance.exports.memory;

  const runFunc = instance.exports.run || instance.exports._start;
  if (!runFunc) {
    throw new Error('WASM module missing "run" or "_start" export');
  }

  const controller = {
    pushStdin: (data) => hostState.pushStdin(data),
    triggerSignal: (signum) => hostState.triggerSignal(signum),
    hasTerminal: () => Boolean(hostState.terminalAttached),
    attachTerminal: (terminalCallbacks = {}) => {
      if (typeof terminalCallbacks.stdout === 'function') {
        hostState.stdoutCb = terminalCallbacks.stdout;
      }
      if (typeof terminalCallbacks.stderr === 'function') {
        hostState.stderrCb = terminalCallbacks.stderr;
      }
      if (typeof terminalCallbacks.getTtySize === 'function') {
        hostState.getTtySizeCb = terminalCallbacks.getTtySize;
      }
      if (typeof terminalCallbacks.setTtySize === 'function') {
        hostState.setTtySizeCb = terminalCallbacks.setTtySize;
      }
      if (typeof terminalCallbacks.onExit === 'function') {
        const prevOnExit = hostState.onExitCb;
        hostState.onExitCb = (code) => {
          if (typeof prevOnExit === 'function') prevOnExit(code);
          terminalCallbacks.onExit(code);
        };
      }
      hostState.terminalAttached = true;
      if (Array.isArray(hostState.earlyOutput) && hostState.earlyOutput.length > 0) {
        const queued = hostState.earlyOutput.splice(0);
        for (const item of queued) {
          if (item.stream === 'stderr' && typeof hostState.stderrCb === 'function') {
            hostState.stderrCb(item.bytes);
          } else if (typeof hostState.stdoutCb === 'function') {
            hostState.stdoutCb(item.bytes);
          }
        }
      }
      hostState.triggerSignal(27);
      hostState.triggerSignal(28);
      return controller;
    },
    isRunning: () => hostState.forcedExitCode === -1,
    getExitCode: () => hostState.forcedExitCode !== -1 ? hostState.forcedExitCode : null,
    getMemory: () => hostState.memory,
    getInstance: () => instance,
    getFS: () => fs,
    getLoadedWasmURL: () => loadedWasmURL,
    terminate: (exitCode = 0) => {
      hostState.forcedExitCode = exitCode;
      hostState.wakeScheduler();
    }
  };
  activeHost = controller;

  // Trigger initial resize signals to notify TUI (27 = Go wasip1 SIGWINCH, 28 = Unix/Rust SIGWINCH)
  hostState.triggerSignal(27);
  hostState.triggerSignal(28);

  // Launch cooperative scheduler in background
  runEventLoop(hostState, runFunc, (code) => {
    if (typeof hostState.onExitCb === 'function') {
      hostState.onExitCb(code);
    }
  });

  return controller;
}

globalThis.washmhostExports = {
    washmhost,
    loadVegetable,
    normalizeVegetableCandidates,
    getActiveHost: () => activeHost,
    HostState,
    AsyncIndexedDBFS,
    resolvePath,
    marshalStat,
    STAT_KIND_UNKNOWN,
    STAT_KIND_FILE,
    STAT_KIND_DIR,
    STAT_KIND_SYMLINK,
    FLAG_COMPLETED,
    READ_FLAG_POSITIONAL,
    wasiSuccess,
    wasiEFBIG,
    wasiENOENT,
    wasiENOTSUP,
    wasiELOOP,
    wasiECANCELED,
    wasiEBADF,
    wasiE2BIG,
    wasiEINVAL,
    wasiEPIPE,
    wasiENOTTY,
    wasiERANGE,
    mapErrno,
    unpackVegetable,
    makeBrowserImports,
    runEventLoop,
    takeEvalOverflow: () => {
      const result = evalOverflow;
      evalOverflow = '';
      return result;
    }
  };
})();
