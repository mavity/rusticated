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
// This request flag selects the write-specific u64 offset at ovPtr + 24.
const WRITE_FLAG_POSITIONAL = 1 << 25;

const MOUNT_FLAG_READONLY = 1 << 0;
const MOUNT_OP_STAT     = 1;
const MOUNT_OP_OPEN     = 2;
const MOUNT_OP_READ     = 3;
const MOUNT_OP_READDIR  = 4;
const MOUNT_OP_READLINK = 5;
const MOUNT_OP_CLOSE    = 6;
const MOUNT_OP_WRITE    = 7;
const MOUNT_OP_TRUNCATE = 8;
const MOUNT_OP_MKDIR    = 9;
const MOUNT_OP_REMOVE   = 10;
const MOUNT_OP_RENAME   = 11;
const MOUNT_REQ_HDR_SIZE = 40;
const MOUNT_REP_HDR_SIZE = 24;

function isUserMountWriteOp(op) {
  return op === MOUNT_OP_WRITE || op === MOUNT_OP_TRUNCATE ||
         op === MOUNT_OP_MKDIR || op === MOUNT_OP_REMOVE || op === MOUNT_OP_RENAME;
}

function normalizeUserMountPath(raw) {
  if (typeof raw !== 'string' || raw.length === 0) return null;
  if (/^[A-Za-z]:[\\/]/.test(raw)) return null;
  const parts = [];
  for (const seg of raw.split(/[/\\]+/)) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      if (parts.length === 0) return null;
      parts.pop();
      continue;
    }
    parts.push(seg);
  }
  return parts.length === 0 ? '/' : '/' + parts.join('/');
}

function normalizeGuestPosixForUserMount(raw, cwd) {
  if (typeof raw !== 'string' || raw.length === 0) return null;
  if (/^[A-Za-z]:[\\/]/.test(raw)) return null;
  const parts = [];
  const isAbs = raw[0] === '/' || raw[0] === '\\';
  if (!isAbs && cwd) {
    if (/^[A-Za-z]:[\\/]/.test(cwd)) return null;
    for (const seg of cwd.split(/[/\\]+/)) {
      if (!seg || seg === '.') continue;
      if (seg === '..') { if (parts.length > 0) parts.pop(); continue; }
      parts.push(seg);
    }
  }
  for (const seg of raw.split(/[/\\]+/)) {
    if (!seg || seg === '.') continue;
    if (seg === '..') { if (parts.length > 0) parts.pop(); continue; }
    parts.push(seg);
  }
  return parts.length === 0 ? '/' : '/' + parts.join('/');
}

class BrowserUserMountServer {
  constructor(mountPath, readonly) {
    this.mountPath = mountPath;
    this.mountPoint = mountPath;
    this.name = `user-mount:${mountPath}`;
    this.binDirs = [];
    this.env = {};
    this.entries = new Map();
    this.isUserMount = true;
    this.readonly = !!readonly;
    this.closed = false;
    this.nextReqId = 1n;
    this.reqQueue = [];
    this.waiters = [];
    this.pending = new Map();
    this._mountId = null;
  }

  hasExactEntry() {
    return false;
  }

  async statEntry(path) {
    if (path === this.mountPoint) {
      return { path: this.mountPoint, type: 'dir', mode: 0o755, size: 0, mtime: Date.now() };
    }
    return null;
  }

  async getEntry(path) {
    return this.statEntry(path);
  }

  async readdir() {
    return null;
  }

  covers(normPath) {
    if (this.mountPath === '/') return true;
    if (normPath === this.mountPath) return true;
    return normPath.length > this.mountPath.length &&
           normPath.startsWith(this.mountPath) &&
           normPath[this.mountPath.length] === '/';
  }

  relPath(normPath) {
    if (!this.covers(normPath)) return null;
    if (this.mountPath === '/') return normPath.length <= 1 ? '' : normPath.slice(1);
    if (normPath.length === this.mountPath.length) return '';
    return normPath.slice(this.mountPath.length + 1);
  }

  buildFrame(reqId, op, flags, fid, offset, maxLen, payloadBytes) {
    const payload = payloadBytes ? payloadBytes : new Uint8Array(0);
    const frame = new Uint8Array(MOUNT_REQ_HDR_SIZE + payload.length);
    const dv = new DataView(frame.buffer);
    dv.setBigUint64(0, BigInt(reqId), true);
    dv.setBigUint64(8, BigInt(fid), true);
    dv.setBigUint64(16, BigInt(offset), true);
    dv.setUint32(24, flags >>> 0, true);
    dv.setUint32(28, maxLen >>> 0, true);
    dv.setUint32(32, payload.length >>> 0, true);
    frame[36] = op & 0xff;
    if (payload.length > 0) frame.set(payload, MOUNT_REQ_HDR_SIZE);
    return frame;
  }

  sendClose(fid) {
    if (this.closed) return;
    const reqId = this.nextReqId++;
    this.reqQueue.push(this.buildFrame(reqId, MOUNT_OP_CLOSE, 0, fid, 0n, 0, null));
    this.pumpWaiters();
  }

  submitRequest(callerHs, op, flags, fid, offset, maxLen, payloadBytes, kind, ovPtr, opId, outPtr, outLen, openHandle, isPositional) {
    const ptr = Number(ovPtr) >>> 0;
    if (this.closed) {
      callerHs.enqueue(() => callerHs.completeOp(ptr, opId, wasiENOENT, 0, 0));
      return;
    }
    if (this.readonly && isUserMountWriteOp(op)) {
      callerHs.enqueue(() => callerHs.completeOp(ptr, opId, wasiEROFS, 0, 0));
      return;
    }
    const reqId = this.nextReqId++;
    this.pending.set(reqId, {
      hs: callerHs,
      ovPtr: ptr,
      opId,
      kind,
      outPtr: Number(outPtr) >>> 0,
      outLen: Number(outLen) >>> 0,
      openHandle: openHandle || null,
      isPositional: !!isPositional
    });
    callerHs.setOpCancel(ptr, opId, () => {
      this.pending.delete(reqId);
    });
    this.reqQueue.push(this.buildFrame(reqId, op, flags, fid, offset, maxLen, payloadBytes));
    this.pumpWaiters();
  }

  readAsync(serverHs, ovPtr, opId, bufPtr, bufLen) {
    const ptr = Number(ovPtr) >>> 0;
    if (this.closed) {
      serverHs.enqueue(() => serverHs.completeOp(ptr, opId, wasiECANCELED, 0, 0));
      return;
    }
    const waiter = {
      hs: serverHs,
      ovPtr: ptr,
      opId,
      bufPtr: Number(bufPtr) >>> 0,
      bufLen: Number(bufLen) >>> 0
    };
    serverHs.setOpCancel(ptr, opId, () => {
      const idx = this.waiters.indexOf(waiter);
      if (idx >= 0) this.waiters.splice(idx, 1);
    });
    this.waiters.push(waiter);
    this.pumpWaiters();
  }

  pumpWaiters() {
    while (this.waiters.length > 0 && this.reqQueue.length > 0) {
      const w = this.waiters.shift();
      if (!w.hs.isOpActive(w.ovPtr, w.opId)) continue;
      const head = this.reqQueue[0];
      if (w.bufLen < head.length) {
        const needed = head.length;
        w.hs.enqueue(() => {
          if (!w.hs.isOpActive(w.ovPtr, w.opId)) return;
          w.hs.completeOp(w.ovPtr, w.opId, wasiEMSGSIZE, needed, 0);
        });
        continue;
      }
      const frame = this.reqQueue.shift();
      w.hs.enqueue(() => {
        if (!w.hs.isOpActive(w.ovPtr, w.opId)) return;
        w.hs.getGuestSlice(w.bufPtr, frame.length).set(frame);
        w.hs.completeOp(w.ovPtr, w.opId, 0, 0, frame.length);
      });
    }
  }

  reply(buf) {
    if (this.closed) return wasiEBADF;
    if (buf.length < MOUNT_REP_HDR_SIZE) return wasiEINVAL;
    const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    const reqId = dv.getBigUint64(0, true);
    const aux = dv.getBigUint64(8, true);
    const err = dv.getUint32(16, true);
    const payloadLen = dv.getUint32(20, true);
    if (buf.length !== MOUNT_REP_HDR_SIZE + payloadLen) return wasiEINVAL;
    const payloadCopy = buf.slice(MOUNT_REP_HDR_SIZE, MOUNT_REP_HDR_SIZE + payloadLen);

    const p = this.pending.get(reqId);
    if (!p) return 0;
    this.pending.delete(reqId);

    p.hs.enqueue(() => {
      if (!p.hs.isOpActive(p.ovPtr, p.opId)) return;
      if (err !== 0) {
        p.hs.completeOp(p.ovPtr, p.opId, err, aux, 0);
        return;
      }
      switch (p.kind) {
        case 'stat': {
          if (payloadCopy.length < 112 || p.outLen < 112) {
            p.hs.completeOp(p.ovPtr, p.opId, wasiEIO, 0, 0);
            return;
          }
          p.hs.getGuestSlice(p.outPtr, 112).set(payloadCopy.subarray(0, 112));
          p.hs.completeOp(p.ovPtr, p.opId, 0, 0, 112);
          return;
        }
        case 'open': {
          const kind = payloadCopy.length >= 4
            ? new DataView(payloadCopy.buffer, payloadCopy.byteOffset, 4).getUint32(0, true)
            : 1;
          const srv = this;
          const gh = kind === 2
            ? p.hs.allocHandle({ type: 'user_dir', server: srv, fid: aux, offset: 0n, close: () => srv.sendClose(aux) })
            : p.hs.allocHandle({ type: 'user_file', server: srv, fid: aux, offset: 0n, close: () => srv.sendClose(aux) });
          p.hs.completeOp(p.ovPtr, p.opId, 0, 0, gh);
          return;
        }
        case 'read': {
          const n = Math.min(p.outLen, payloadCopy.length);
          if (n > 0) p.hs.getGuestSlice(p.outPtr, n).set(payloadCopy.subarray(0, n));
          if (!p.isPositional && p.openHandle) p.openHandle.offset += BigInt(n);
          p.hs.completeOp(p.ovPtr, p.opId, 0, 0, n);
          return;
        }
        case 'readdir': {
          const n = Math.min(p.outLen, payloadCopy.length);
          if (n > 0) p.hs.getGuestSlice(p.outPtr, n).set(payloadCopy.subarray(0, n));
          if (p.openHandle && aux > p.openHandle.offset) p.openHandle.offset = aux;
          p.hs.completeOp(p.ovPtr, p.opId, 0, aux, n);
          return;
        }
        case 'readlink': {
          const n = Math.min(p.outLen, payloadCopy.length);
          if (n > 0) p.hs.getGuestSlice(p.outPtr, n).set(payloadCopy.subarray(0, n));
          p.hs.completeOp(p.ovPtr, p.opId, 0, 0, payloadCopy.length);
          return;
        }
        case 'write': {
          if (!p.isPositional && p.openHandle) p.openHandle.offset += aux;
          p.hs.completeOp(p.ovPtr, p.opId, 0, 0, aux);
          return;
        }
        default: {
          p.hs.completeOp(p.ovPtr, p.opId, 0, aux, 0);
          return;
        }
      }
    });
    return 0;
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    this.reqQueue.length = 0;
    while (this.waiters.length > 0) {
      const w = this.waiters.shift();
      w.hs.enqueue(() => {
        if (!w.hs.isOpActive(w.ovPtr, w.opId)) return;
        w.hs.completeOp(w.ovPtr, w.opId, wasiECANCELED, 0, 0);
      });
    }
    for (const p of this.pending.values()) {
      p.hs.enqueue(() => {
        if (!p.hs.isOpActive(p.ovPtr, p.opId)) return;
        p.hs.completeOp(p.ovPtr, p.opId, wasiENOENT, 0, 0);
      });
    }
    this.pending.clear();
  }
}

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
    case 'ECONNABORTED':      return wasiECONNABORTED;
    case 'ECONNRESET':        return wasiECONNRESET;
    case 'EADDRINUSE':        return wasiEADDRINUSE;
    case 'EADDRNOTAVAIL':     return wasiEADDRNOTAVAIL;
    case 'EAFNOSUPPORT':      return wasiEAFNOSUPPORT;
    case 'EHOSTUNREACH':      return wasiEHOSTUNREACH;
    case 'ENOTCONN':          return wasiENOTCONN;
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

function pathInode(p) {
  const s = String(p || '/');
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < s.length; i++) {
    h ^= BigInt(s.charCodeAt(i));
    h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
  }
  return h === 0n ? 1n : h;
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
  const inode = entry.inode !== undefined ? BigInt(entry.inode) : pathInode(entry.path);
  const dev = entry.dev !== undefined ? BigInt(entry.dev) : 1n;
  view.setBigUint64(56, 1n, true);
  view.setBigUint64(64, dev, true);
  view.setBigUint64(72, inode, true);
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
      { path: '/etc/hosts', type: 'file', content: encoder.encode('127.0.0.1 localhost\n::1 localhost\n10.0.0.1 rusticated-browser\n10.0.0.2 proxy\n'), mode: 0o644, mtime: now },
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

// ── Lazy ZIP Mount & Offline-First Cache API Loader ──────────────────────────
const DEFAULT_TOOLCHAIN_CACHE_NAME = 'washmhost-toolchains-v1';

async function inflateRawBytes(compBytes) {
  if (typeof DecompressionStream === 'undefined') {
    throw new Error('DecompressionStream("deflate-raw") is not available in this runtime');
  }
  const ds = new DecompressionStream('deflate-raw');
  const writer = ds.writable.getWriter();
  const writePromise = writer.write(compBytes).then(() => writer.close());
  const reader = ds.readable.getReader();
  const chunks = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    total += value.byteLength;
  }
  await writePromise;
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

function dosDateTimeToMs(dosTime, dosDate) {
  if (!dosDate && !dosTime) return Date.now();
  const sec = (dosTime & 0x1f) * 2;
  const min = (dosTime >> 5) & 0x3f;
  const hour = (dosTime >> 11) & 0x1f;
  const day = Math.max(1, dosDate & 0x1f);
  const month = Math.max(1, (dosDate >> 5) & 0x0f) - 1;
  const year = ((dosDate >> 9) & 0x7f) + 1980;
  return Date.UTC(year, month, day, hour, min, sec);
}

function normalizeMountPoint(mp) {
  const norm = resolvePath('/', mp || '/');
  return norm === '/' ? '/' : norm.replace(/\/+$/, '');
}

function parseZipCentralDirectory(bytes, mountPoint = '/', stripComponents = 0) {
  const len = bytes.byteLength;
  if (len < 22) throw new Error('Invalid ZIP archive: too small');
  const view = new DataView(bytes.buffer, bytes.byteOffset, len);

  // Locate End of Central Directory (EOCD) signature 0x06054b50
  const minPos = Math.max(0, len - 22 - 65535);
  let eocdPos = -1;
  for (let i = len - 22; i >= minPos; i--) {
    if (view.getUint32(i, true) === 0x06054b50) {
      eocdPos = i;
      break;
    }
  }
  if (eocdPos < 0) throw new Error('Invalid ZIP archive: EOCD signature not found');

  let cdCount = view.getUint16(eocdPos + 10, true);
  let cdSize = view.getUint32(eocdPos + 12, true);
  let cdOffset = view.getUint32(eocdPos + 16, true);

  // Handle ZIP64 EOCD locator if present
  if ((cdCount === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) && eocdPos >= 20) {
    const locPos = eocdPos - 20;
    if (view.getUint32(locPos, true) === 0x07064b50) {
      const z64Off = Number(view.getBigUint64(locPos + 8, true));
      if (z64Off >= 0 && z64Off + 56 <= len && view.getUint32(z64Off, true) === 0x06064b50) {
        cdCount = Number(view.getBigUint64(z64Off + 32, true));
        cdSize = Number(view.getBigUint64(z64Off + 40, true));
        cdOffset = Number(view.getBigUint64(z64Off + 48, true));
      }
    }
  }

  if (cdOffset + cdSize > len) {
    throw new Error('Invalid ZIP archive: Central Directory out of bounds');
  }

  const decoder = new TextDecoder();
  const normMount = normalizeMountPoint(mountPoint);
  const entries = new Map();
  const dirs = new Map();

  const ensureDir = (dirPath, mtime) => {
    if (!dirs.has(dirPath)) dirs.set(dirPath, new Set());
    if (!entries.has(dirPath)) {
      entries.set(dirPath, {
        path: dirPath,
        type: 'dir',
        mode: 0o755,
        size: 0,
        mtime: mtime || Date.now()
      });
    }
    if (dirPath !== '/' && dirPath !== normMount) {
      const slash = dirPath.lastIndexOf('/');
      const parent = slash <= 0 ? '/' : dirPath.slice(0, slash);
      ensureDir(parent, mtime);
      dirs.get(parent).add(dirPath);
    }
  };

  ensureDir(normMount, Date.now());

  let pos = cdOffset;
  const cdEnd = cdOffset + cdSize;
  for (let idx = 0; idx < cdCount && pos + 46 <= cdEnd; idx++) {
    if (view.getUint32(pos, true) !== 0x02014b50) {
      throw new Error(`Invalid ZIP Central Directory header at offset ${pos}`);
    }
    const versionMadeBy = view.getUint16(pos + 4, true);
    const method = view.getUint16(pos + 10, true);
    const dosTime = view.getUint16(pos + 12, true);
    const dosDate = view.getUint16(pos + 14, true);
    let compSize = view.getUint32(pos + 20, true);
    let uncompSize = view.getUint32(pos + 24, true);
    const nameLen = view.getUint16(pos + 28, true);
    const extraLen = view.getUint16(pos + 30, true);
    const commentLen = view.getUint16(pos + 32, true);
    const extAttr = view.getUint32(pos + 38, true);
    let localHeaderOffset = view.getUint32(pos + 42, true);

    const nameBytes = bytes.subarray(pos + 46, pos + 46 + nameLen);
    const extraStart = pos + 46 + nameLen;
    const extraEnd = extraStart + extraLen;

    // Parse ZIP64 extra field (header ID 0x0001) if needed
    if (uncompSize === 0xffffffff || compSize === 0xffffffff || localHeaderOffset === 0xffffffff) {
      let ep = extraStart;
      while (ep + 4 <= extraEnd) {
        const hdrId = view.getUint16(ep, true);
        const dataSz = view.getUint16(ep + 2, true);
        ep += 4;
        if (hdrId === 0x0001 && ep + dataSz <= extraEnd) {
          let zoff = ep;
          if (uncompSize === 0xffffffff && zoff + 8 <= ep + dataSz) {
            uncompSize = Number(view.getBigUint64(zoff, true));
            zoff += 8;
          }
          if (compSize === 0xffffffff && zoff + 8 <= ep + dataSz) {
            compSize = Number(view.getBigUint64(zoff, true));
            zoff += 8;
          }
          if (localHeaderOffset === 0xffffffff && zoff + 8 <= ep + dataSz) {
            localHeaderOffset = Number(view.getBigUint64(zoff, true));
            zoff += 8;
          }
          break;
        }
        ep += dataSz;
      }
    }

    pos = extraEnd + commentLen;

    let rawName = decoder.decode(nameBytes).replace(/\\/g, '/');
    const trailingSlash = rawName.endsWith('/');
    rawName = rawName.replace(/^\/+/, '').replace(/\/+$/, '');
    if (!rawName) continue;

    let parts = rawName.split('/').filter((s) => s && s !== '.');
    if (stripComponents > 0) {
      if (parts.length <= stripComponents) continue;
      parts = parts.slice(stripComponents);
    }
    if (parts.length === 0 || parts.includes('..')) continue;

    const fullPath = normMount === '/' ? '/' + parts.join('/') : normMount + '/' + parts.join('/');
    const mtime = dosDateTimeToMs(dosTime, dosDate);

    // Determine entry type & POSIX mode from Unix external attributes when present
    const madeByOS = versionMadeBy >>> 8;
    const unixMode = extAttr >>> 16;
    const fileTypeBits = unixMode & 0o170000;
    let type = trailingSlash ? 'dir' : 'file';
    let mode = trailingSlash ? 0o755 : 0o644;
    if ((madeByOS === 3 || madeByOS === 19) && fileTypeBits !== 0) {
      if (fileTypeBits === 0o120000) {
        type = 'symlink';
        mode = 0o777;
      } else if (fileTypeBits === 0o040000) {
        type = 'dir';
        mode = (unixMode & 0o7777) || 0o755;
      } else {
        type = 'file';
        mode = (unixMode & 0o7777) || 0o644;
      }
    }

    const slash = fullPath.lastIndexOf('/');
    const parent = slash <= 0 ? '/' : fullPath.slice(0, slash);
    ensureDir(parent, mtime);
    dirs.get(parent).add(fullPath);

    if (type === 'dir') {
      ensureDir(fullPath, mtime);
      const existing = entries.get(fullPath);
      if (existing) existing.mode = mode;
    } else {
      entries.set(fullPath, {
        path: fullPath,
        type,
        mode,
        size: uncompSize,
        mtime,
        method,
        compSize,
        uncompSize,
        localHeaderOffset,
        target: null
      });
    }
  }

  return { mountPoint: normMount, entries, dirs };
}

class ZipMount {
  constructor(bytes, opts = {}) {
    this.bytes = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    this.name = opts.name || opts.url || 'zip-mount';
    this.stripComponents = Number(opts.stripComponents) || 0;
    this.maxCacheBytes = Number(opts.maxCacheBytes) || (32 * 1024 * 1024);
    this.binDirs = Array.isArray(opts.binDirs) ? opts.binDirs.slice() : [];
    this.env = opts.env && typeof opts.env === 'object' ? { ...opts.env } : {};
    const parsed = parseZipCentralDirectory(this.bytes, opts.mountPoint || '/', this.stripComponents);
    this.mountPoint = parsed.mountPoint;
    this.entries = parsed.entries;
    this.dirs = parsed.dirs;
    this._lru = new Map();
    this._lruBytes = 0;
  }

  covers(path) {
    return this.mountPoint === '/' || path === this.mountPoint || path.startsWith(this.mountPoint + '/');
  }

  hasExactEntry(path) {
    return this.entries.has(path);
  }

  async _readEntryBytes(meta) {
    if (this._lru.has(meta.path)) {
      const cached = this._lru.get(meta.path);
      this._lru.delete(meta.path);
      this._lru.set(meta.path, cached);
      return cached;
    }
    const view = new DataView(this.bytes.buffer, this.bytes.byteOffset, this.bytes.byteLength);
    const lfh = meta.localHeaderOffset;
    if (lfh + 30 > this.bytes.byteLength || view.getUint32(lfh, true) !== 0x04034b50) {
      throw browserFilesystemError('EIO', `corrupt ZIP local header for ${meta.path}`);
    }
    const nameLen = view.getUint16(lfh + 26, true);
    const extraLen = view.getUint16(lfh + 28, true);
    const dataOff = lfh + 30 + nameLen + extraLen;
    if (dataOff + meta.compSize > this.bytes.byteLength) {
      throw browserFilesystemError('EIO', `truncated ZIP entry for ${meta.path}`);
    }
    const comp = this.bytes.subarray(dataOff, dataOff + meta.compSize);
    let data;
    if (meta.method === 0) {
      data = comp.slice();
    } else if (meta.method === 8) {
      data = await inflateRawBytes(comp);
    } else {
      throw browserFilesystemError('ENOTSUP', `unsupported ZIP compression method ${meta.method} for ${meta.path}`);
    }
    if (data.byteLength <= this.maxCacheBytes) {
      while (this._lruBytes + data.byteLength > this.maxCacheBytes && this._lru.size > 0) {
        const oldestKey = this._lru.keys().next().value;
        const oldestVal = this._lru.get(oldestKey);
        this._lru.delete(oldestKey);
        this._lruBytes -= oldestVal.byteLength;
      }
      this._lru.set(meta.path, data);
      this._lruBytes += data.byteLength;
    }
    return data;
  }

  async statEntry(path) {
    const meta = this.entries.get(path);
    if (!meta) return null;
    if (meta.type === 'symlink') {
      if (meta.target === null) {
        const raw = await this._readEntryBytes(meta);
        meta.target = new TextDecoder().decode(raw);
      }
      return {
        path: meta.path,
        type: 'symlink',
        target: meta.target,
        mode: meta.mode,
        size: meta.target.length,
        mtime: meta.mtime
      };
    }
    return {
      path: meta.path,
      type: meta.type,
      mode: meta.mode,
      size: meta.size,
      mtime: meta.mtime
    };
  }

  async getEntry(path) {
    const meta = this.entries.get(path);
    if (!meta) return null;
    if (meta.type === 'dir') {
      return { path: meta.path, type: 'dir', mode: meta.mode, size: 0, mtime: meta.mtime };
    }
    if (meta.type === 'symlink') {
      return this.statEntry(path);
    }
    const content = await this._readEntryBytes(meta);
    return {
      path: meta.path,
      type: 'file',
      content,
      size: content.byteLength,
      mode: meta.mode,
      mtime: meta.mtime
    };
  }

  async readdir(path) {
    const set = this.dirs.get(path);
    if (!set) return null;
    const out = [];
    for (const childPath of set) {
      const st = await this.statEntry(childPath);
      if (st) out.push(st);
    }
    return out;
  }
}

class ShallowToolchainMount {
  constructor(tcName, mountPoint, entriesList, opts = {}) {
    this.tcName = tcName;
    this.mountPoint = normalizeMountPoint(mountPoint || '/');
    this.name = `shallow:${tcName}`;
    this.binDirs = Array.isArray(opts.binDirs) ? opts.binDirs.slice() : [];
    this.env = opts.env && typeof opts.env === 'object' ? { ...opts.env } : {};
    this.rootPrefixes = Array.isArray(opts.rootPrefixes) ? opts.rootPrefixes.slice() : [];
    this.ensureLoadedFn = opts.ensureLoaded || null;
    this.entries = new Map();
    this.dirs = new Map();
    this._ensureDir(this.mountPoint, Date.now());

    if (Array.isArray(entriesList)) {
      for (const eo of entriesList) {
        if (!eo || typeof eo.p !== 'string') continue;
        const p = normalizeMountPoint(eo.p);
        if (!this.covers(p)) continue;
        const mtime = eo.t ? Number(BigInt(eo.t) * 1000n) : Date.now();
        if (eo.k === 2) {
          this._ensureDir(p, mtime, eo.m || 0o755);
        } else if (eo.k === 3) {
          const parent = p === '/' ? '/' : (p.slice(0, p.lastIndexOf('/')) || '/');
          if (this.covers(parent)) this._ensureDir(parent, mtime);
          this.entries.set(p, {
            path: p,
            type: 'symlink',
            target: eo.l || '',
            mode: eo.m || 0o777,
            size: (eo.l || '').length,
            mtime
          });
          if (p !== this.mountPoint && this.dirs.has(parent)) {
            this.dirs.get(parent).add(p);
          }
        } else {
          const parent = p === '/' ? '/' : (p.slice(0, p.lastIndexOf('/')) || '/');
          if (this.covers(parent)) this._ensureDir(parent, mtime);
          this.entries.set(p, {
            path: p,
            type: 'file',
            mode: eo.m || 0o755,
            size: Number(eo.s || 0),
            mtime
          });
          if (p !== this.mountPoint && this.dirs.has(parent)) {
            this.dirs.get(parent).add(p);
          }
        }
      }
    }
  }

  _ensureDir(dirPath, mtime, mode = 0o755) {
    const norm = normalizeMountPoint(dirPath);
    if (!this.dirs.has(norm)) this.dirs.set(norm, new Set());
    if (!this.entries.has(norm)) {
      this.entries.set(norm, {
        path: norm,
        type: 'dir',
        mode,
        size: 0,
        mtime: mtime || Date.now()
      });
    } else if (mode) {
      const existing = this.entries.get(norm);
      if (existing && existing.type === 'dir') existing.mode = mode;
    }
    if (norm !== '/' && norm !== this.mountPoint) {
      const parent = norm.slice(0, norm.lastIndexOf('/')) || '/';
      if (this.covers(parent)) {
        this._ensureDir(parent, mtime);
        this.dirs.get(parent).add(norm);
      }
    }
  }

  covers(path) {
    return this.mountPoint === '/' || path === this.mountPoint || path.startsWith(this.mountPoint + '/');
  }

  hasExactEntry(path) {
    return this.entries.has(path);
  }

  async statEntry(path) {
    const meta = this.entries.get(path);
    if (!meta) return null;
    return { ...meta };
  }

  async readdir(path) {
    const set = this.dirs.get(path);
    if (!set) return null;
    const out = [];
    for (const childPath of set) {
      const st = await this.statEntry(childPath);
      if (st) out.push(st);
    }
    return out;
  }

  async getEntry(path) {
    const meta = this.entries.get(path);
    if (meta && (meta.type === 'dir' || meta.type === 'symlink')) {
      return { ...meta };
    }
    if (!meta) {
      if (!this.covers(path)) return null;
      if (path.endsWith('.so') || path.includes('.so.')) return null;
      if (this.mountPoint === '/' && !this.rootPrefixes.some((pfx) => path.startsWith(pfx))) {
        return null;
      }
    }
    if (typeof this.ensureLoadedFn === 'function') {
      const loadedMount = await this.ensureLoadedFn();
      if (loadedMount && typeof loadedMount.getEntry === 'function') {
        return loadedMount.getEntry(path);
      }
    }
    return null;
  }
}

async function fetchZipBytes(source, opts = {}) {
  if (source instanceof Uint8Array) return { bytes: source, fromCache: false };
  if (source instanceof ArrayBuffer) return { bytes: new Uint8Array(source), fromCache: false };
  if (ArrayBuffer.isView(source)) {
    return { bytes: new Uint8Array(source.buffer, source.byteOffset, source.byteLength), fromCache: false };
  }
  if (source && typeof source.arrayBuffer === 'function') {
    return { bytes: new Uint8Array(await source.arrayBuffer()), fromCache: false };
  }
  if (typeof source !== 'string' || !source.trim()) {
    throw new Error('fetchZipBytes: unsupported ZIP source');
  }

  const url = source.trim();
  const fetchImpl = opts.fetch || fetch;
  const cacheStorage = opts.caches !== undefined ? opts.caches : (typeof caches !== 'undefined' ? caches : null);
  const cacheName = opts.cacheName || DEFAULT_TOOLCHAIN_CACHE_NAME;
  const useCache = Boolean(cacheStorage) && !opts.skipCache;

  if (useCache) {
    try {
      if (typeof navigator !== 'undefined' && navigator.storage && typeof navigator.storage.persist === 'function') {
        navigator.storage.persist().catch(() => {});
      }
      const cache = await cacheStorage.open(cacheName);
      const cached = await cache.match(url);
      if (cached) {
        const buf = await cached.arrayBuffer();
        return { bytes: new Uint8Array(buf), fromCache: true };
      }
    } catch (_) {
      // Cache API unavailable or blocked; fall through to network fetch
    }
  }

  const fetchUrl = typeof opts.corsProxy === 'function'
    ? opts.corsProxy(url)
    : (typeof opts.corsProxy === 'string' && opts.corsProxy ? opts.corsProxy + encodeURIComponent(url) : url);
  const res = await fetchImpl(fetchUrl);
  if (!res.ok) {
    throw new Error(`HTTP ${res.status} fetching ZIP from ${url}`);
  }

  let bytes;
  const total = Number(res.headers?.get?.('content-length')) || 0;
  if (typeof opts.onProgress === 'function' && res.body && typeof res.body.getReader === 'function') {
    const reader = res.body.getReader();
    const chunks = [];
    let loaded = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      chunks.push(value);
      loaded += value.byteLength;
      opts.onProgress({ url, loaded, total });
    }
    bytes = new Uint8Array(loaded);
    let off = 0;
    for (const c of chunks) {
      bytes.set(c, off);
      off += c.byteLength;
    }
  } else {
    bytes = new Uint8Array(await res.arrayBuffer());
    if (typeof opts.onProgress === 'function') {
      opts.onProgress({ url, loaded: bytes.byteLength, total: total || bytes.byteLength });
    }
  }

  if (useCache) {
    try {
      const cache = await cacheStorage.open(cacheName);
      if (typeof Response !== 'undefined') {
        await cache.put(url, new Response(bytes, { status: 200, headers: { 'Content-Type': 'application/zip' } }));
      }
    } catch (_) {
      // Ignore cache write quota errors; keep mounted in memory
    }
  }

  return { bytes, fromCache: false };
}

function createBrowserFilesystem(baseFS) {
  const mounts = [];
  let nextMountId = 1;

  const isAncestorOfAnyMount = (dirPath) => {
    const prefix = dirPath === '/' ? '/' : dirPath + '/';
    for (const m of mounts) {
      if (m.mountPoint === dirPath || m.mountPoint.startsWith(prefix)) return true;
    }
    return false;
  };

  const syntheticMountChildDirs = (dirPath) => {
    const out = new Set();
    const prefix = dirPath === '/' ? '/' : dirPath + '/';
    for (const m of mounts) {
      if (m.mountPoint.startsWith(prefix) && m.mountPoint.length > prefix.length) {
        const rest = m.mountPoint.slice(prefix.length);
        const firstSeg = rest.split('/')[0];
        if (firstSeg) out.add(prefix + firstSeg);
      }
    }
    return out;
  };

  const findInMounts = async (path, wantContent) => {
    for (let i = mounts.length - 1; i >= 0; i--) {
      const m = mounts[i];
      if (!m.covers(path)) continue;
      const entry = wantContent ? await m.getEntry(path) : await m.statEntry(path);
      if (entry) return entry;
    }
    if (isAncestorOfAnyMount(path)) {
      return { path, type: 'dir', mode: 0o755, size: 0, mtime: Date.now() };
    }
    return null;
  };

  const isReadOnlyMountFile = (path) => {
    for (let i = mounts.length - 1; i >= 0; i--) {
      const m = mounts[i];
      if (m.covers(path) && m.hasExactEntry(path)) {
        const meta = m.entries.get(path);
        if (meta && meta.type !== 'dir') return true;
      }
    }
    return false;
  };

  const filesystem = {
    init() {
      return baseFS.init();
    },

    seed(extraEntries) {
      return baseFS.seed(extraEntries);
    },

    addMount(mount) {
      const id = nextMountId++;
      mount.id = id;
      mounts.push(mount);
      return id;
    },

    removeMount(mountPointOrId) {
      let removed = 0;
      for (let i = mounts.length - 1; i >= 0; i--) {
        const m = mounts[i];
        const match = typeof mountPointOrId === 'number'
          ? m.id === mountPointOrId
          : m.mountPoint === normalizeMountPoint(mountPointOrId);
        if (match) {
          mounts.splice(i, 1);
          removed++;
        }
      }
      return removed;
    },

    listMounts() {
      return mounts.map((m) => ({
        id: m.id,
        name: m.name,
        mountPoint: m.mountPoint,
        entries: m.entries.size,
        binDirs: m.binDirs.slice(),
        env: { ...m.env }
      }));
    },

    async getEntry(path) {
      const base = await baseFS.getEntry(path);
      if (base) return base;
      return findInMounts(path, true);
    },

    async putEntry(entry) {
      if (entry && entry.type !== 'dir' && isReadOnlyMountFile(entry.path)) {
        const inBase = await baseFS.getEntry(entry.path);
        if (!inBase) {
          throw browserFilesystemError('EROFS', `read-only mounted file: ${entry.path}`);
        }
      }
      return baseFS.putEntry(entry);
    },

    async removeEntry(path) {
      const inBase = await baseFS.getEntry(path);
      if (!inBase && isReadOnlyMountFile(path)) {
        throw browserFilesystemError('EROFS', `cannot remove read-only mounted file: ${path}`);
      }
      return baseFS.removeEntry(path);
    },

    async readdir(path) {
      const norm = normalizeMountPoint(path);
      const byPath = new Map();
      const baseEntries = await baseFS.readdir(norm);
      if (Array.isArray(baseEntries)) {
        for (const ent of baseEntries) byPath.set(ent.path, ent);
      }
      for (let i = mounts.length - 1; i >= 0; i--) {
        const m = mounts[i];
        if (!m.covers(norm)) continue;
        const mEntries = await m.readdir(norm);
        if (Array.isArray(mEntries)) {
          for (const ent of mEntries) {
            if (!byPath.has(ent.path)) byPath.set(ent.path, ent);
          }
        }
      }
      for (const synthDir of syntheticMountChildDirs(norm)) {
        if (!byPath.has(synthDir)) {
          byPath.set(synthDir, { path: synthDir, type: 'dir', mode: 0o755, size: 0, mtime: Date.now() });
        }
      }
      return Array.from(byPath.values());
    },

    async statEntry(path) {
      const base = typeof baseFS.statEntry === 'function'
        ? await baseFS.statEntry(path)
        : await baseFS.getEntry(path);
      if (base) return base;
      return findInMounts(path, false);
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
    this.userMounts = [];

    // Stdin FIFO and pending read requests
    this.stdinBuffer = [];
    this.canonicalInputBuffer = [];
    this.stdinEOFOffsets = [];
    this.pendingStdinReads = []; // { ovPtr, opId, ptr, len }
    this.stdinConsumed = false;

    this.cwd = '/home/user';
    this.forcedExitCode = -1;
    this.rawTtyMode = 0;
    this.outputLastWasCR = { stdout: false, stderr: false };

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
  terminalModeHost() {
    return this.parentTerminalHost || this;
  }

  appendStdin(bytes) {
    for (let i = 0; i < bytes.length; i++) this.stdinBuffer.push(bytes[i]);
  }

  pushStdin(data) {
    const encoder = new TextEncoder();
    const bytes = typeof data === 'string' ? encoder.encode(data) : data;
    if (this.rawTtyMode === 1) {
      this.appendStdin(bytes);
    } else {
      const echoed = [];
      const flushEcho = () => {
        if (echoed.length === 0) return;
        this.writeTTYOutput('stdout', Uint8Array.from(echoed));
        echoed.length = 0;
      };

      for (let i = 0; i < bytes.length; i++) {
        let byte = bytes[i];
        if (byte === 0x0d) byte = 0x0a;

        if (byte === 0x03) {
          flushEcho();
          this.canonicalInputBuffer.length = 0;
          this.writeTTYOutput('stdout', encoder.encode('^C\r\n'));
          this.triggerSignal(2);
        } else if (byte === 0x04) {
          flushEcho();
          if (this.canonicalInputBuffer.length > 0) {
            this.appendStdin(this.canonicalInputBuffer);
            this.canonicalInputBuffer.length = 0;
          } else {
            this.stdinEOFOffsets.push(this.stdinBuffer.length);
          }
        } else if (byte === 0x7f || byte === 0x08) {
          flushEcho();
          if (this.canonicalInputBuffer.length > 0) {
            let start = this.canonicalInputBuffer.length - 1;
            while (start > 0 && (this.canonicalInputBuffer[start] & 0xc0) === 0x80) {
              start--;
            }
            this.canonicalInputBuffer.length = start;
            this.writeTTYOutput('stdout', encoder.encode('\b \b'));
          }
        } else if (byte === 0x0a) {
          this.canonicalInputBuffer.push(byte);
          flushEcho();
          this.writeTTYOutput('stdout', encoder.encode('\r\n'));
          this.appendStdin(this.canonicalInputBuffer);
          this.canonicalInputBuffer.length = 0;
        } else {
          this.canonicalInputBuffer.push(byte);
          if (byte === 0x09 || byte >= 0x20) echoed.push(byte);
        }
      }
      flushEcho();
    }
    this.pumpStdinReads();
    this.wakeScheduler();
  }

  readStdinInto(targetHost, ptr, len) {
    if (len === 0) return 0;
    if (this.stdinEOFOffsets.length > 0 && this.stdinEOFOffsets[0] === 0) {
      this.stdinEOFOffsets.shift();
      return 0;
    }
    if (this.stdinBuffer.length === 0) return null;

    const eofOffset = this.stdinEOFOffsets.length > 0
      ? this.stdinEOFOffsets[0]
      : this.stdinBuffer.length;
    const toRead = Math.min(len, this.stdinBuffer.length, eofOffset);
    if (toRead === 0) return null;

    const chunk = this.stdinBuffer.splice(0, toRead);
    for (let i = 0; i < this.stdinEOFOffsets.length; i++) {
      this.stdinEOFOffsets[i] -= toRead;
    }
    targetHost.getGuestSlice(ptr, toRead).set(chunk);
    this.stdinConsumed = true;
    return toRead;
  }

  pumpStdinReads() {
    while (this.pendingStdinReads.length > 0) {
      const { ovPtr, opId, ptr, len, targetHost } = this.pendingStdinReads[0];
      const host = targetHost || this;
      if (!host.isOpActive(ovPtr, opId)) {
        this.pendingStdinReads.shift();
        continue;
      }
      const bytesRead = this.readStdinInto(host, ptr, len);
      if (bytesRead === null) return;
      this.pendingStdinReads.shift();
      host.enqueue(() => host.completeOp(ovPtr, opId, 0, 0, bytesRead));
      if (targetHost) host.wakeScheduler();
    }
  }

  setTtyMode(mode) {
    const modeHost = this.terminalModeHost();
    const nextMode = Number(mode);
    if (modeHost.rawTtyMode !== 1 && nextMode === 1 && modeHost.canonicalInputBuffer.length > 0) {
      modeHost.appendStdin(modeHost.canonicalInputBuffer);
      modeHost.canonicalInputBuffer.length = 0;
    }
    modeHost.rawTtyMode = nextMode;
    modeHost.outputLastWasCR.stdout = false;
    modeHost.outputLastWasCR.stderr = false;
    modeHost.pumpStdinReads();
  }

  writeTTYOutput(stream, bytes) {
    const modeHost = this.terminalModeHost();
    let output = bytes;
    if (modeHost.rawTtyMode !== 1) {
      output = new Uint8Array(bytes.length * 2);
      let outputLength = 0;
      let lastWasCR = modeHost.outputLastWasCR[stream];
      for (let i = 0; i < bytes.length; i++) {
        const byte = bytes[i];
        if (byte === 0x0a && !lastWasCR) output[outputLength++] = 0x0d;
        output[outputLength++] = byte;
        lastWasCR = byte === 0x0d;
      }
      modeHost.outputLastWasCR[stream] = lastWasCR;
      output = output.subarray(0, outputLength);
    } else {
      modeHost.outputLastWasCR[stream] = false;
    }

    const callback = stream === 'stderr' ? this.stderrCb : this.stdoutCb;
    if (typeof callback === 'function') {
      callback(output);
    } else if (Array.isArray(this.earlyOutput)) {
      this.earlyOutput.push({ stream, bytes: output });
    }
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

// ── Virtual Browser Network (Loopback + Own-IP TCP & HTTP/TLS-MITM Proxy) ───
const VIRTUAL_LOCAL_IP = '10.0.0.1';
const VIRTUAL_LOCAL_HOST = 'rusticated-browser';
const VIRTUAL_PROXY_IP = '10.0.0.2';
const VIRTUAL_PROXY_HOST = 'proxy';
const VIRTUAL_PROXY_PORT = 8080;
const DEFAULT_PROXY_URL = `http://${VIRTUAL_PROXY_IP}:${VIRTUAL_PROXY_PORT}`;
const DEFAULT_NO_PROXY = `localhost,127.0.0.1,::1,${VIRTUAL_LOCAL_IP},${VIRTUAL_LOCAL_HOST}`;

function netError(code, message) {
  return Object.assign(new Error(message || code), { code });
}

function parseIPv4(text) {
  const parts = text.split('.');
  if (parts.length !== 4) return null;
  const out = new Uint8Array(4);
  for (let i = 0; i < 4; i++) {
    if (!/^\d+$/.test(parts[i])) return null;
    const n = Number(parts[i]);
    if (n < 0 || n > 255) return null;
    out[i] = n;
  }
  return out;
}

function parseIPv6(raw) {
  const text = raw.replace(/^\[|\]$/g, '');
  if (!text.includes(':')) return null;
  const dbl = text.split('::');
  if (dbl.length > 2) return null;
  const parseSide = (side) => {
    if (!side) return [];
    const groups = [];
    const parts = side.split(':');
    for (let i = 0; i < parts.length; i++) {
      const p = parts[i];
      if (i === parts.length - 1 && p.includes('.')) {
        const v4 = parseIPv4(p);
        if (!v4) return null;
        groups.push((v4[0] << 8) | v4[1], (v4[2] << 8) | v4[3]);
      } else {
        if (!/^[0-9a-fA-F]{1,4}$/.test(p)) return null;
        groups.push(parseInt(p, 16));
      }
    }
    return groups;
  };
  const left = parseSide(dbl[0]);
  const right = dbl.length === 2 ? parseSide(dbl[1]) : [];
  if (!left || !right) return null;
  let groups;
  if (dbl.length === 2) {
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return null;
    groups = [...left, ...new Array(missing).fill(0), ...right];
  } else {
    if (left.length !== 8) return null;
    groups = left;
  }
  const out = new Uint8Array(16);
  for (let i = 0; i < 8; i++) {
    out[i * 2] = (groups[i] >> 8) & 0xff;
    out[i * 2 + 1] = groups[i] & 0xff;
  }
  return out;
}

function normalizeVirtualAddr(raw) {
  const s = String(raw || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (s === '' || s === '0.0.0.0') return '';
  if (s === 'localhost' || s === '127.0.0.1') return '127.0.0.1';
  if (s === VIRTUAL_LOCAL_HOST || s === VIRTUAL_LOCAL_IP) return VIRTUAL_LOCAL_IP;
  if (s === VIRTUAL_PROXY_HOST || s === VIRTUAL_PROXY_IP) return VIRTUAL_PROXY_IP;
  const v6 = parseIPv6(s);
  if (v6) {
    let allZero = true;
    for (let i = 0; i < 16; i++) {
      if (v6[i] !== 0) { allZero = false; break; }
    }
    if (allZero) return '';
    let isLoopback = true;
    for (let i = 0; i < 15; i++) {
      if (v6[i] !== 0) { isLoopback = false; break; }
    }
    if (isLoopback && v6[15] === 1) return '::1';
    let isMappedV4 = true;
    for (let i = 0; i < 10; i++) {
      if (v6[i] !== 0) { isMappedV4 = false; break; }
    }
    if (isMappedV4 && v6[10] === 0xff && v6[11] === 0xff) {
      return `${v6[12]}.${v6[13]}.${v6[14]}.${v6[15]}`;
    }
  }
  return s;
}

function classifyVirtualAddr(raw) {
  const norm = normalizeVirtualAddr(raw);
  if (norm === '') return 'any';
  if (norm === '127.0.0.1' || norm === '::1') return 'loopback';
  if (norm === VIRTUAL_LOCAL_IP) return 'own';
  if (norm === VIRTUAL_PROXY_IP) return 'proxy';
  return 'other';
}

function encodeNetLookupPayload(ips) {
  const entries = [];
  let dataBytes = 0;
  for (const ip of ips) {
    const v4 = parseIPv4(ip);
    if (v4) {
      entries.push({ af: 4, data: v4 });
      dataBytes += 4;
      continue;
    }
    const v6 = parseIPv6(ip);
    if (v6) {
      entries.push({ af: 6, data: v6 });
      dataBytes += 16;
    }
  }
  const totalSize = 8 + entries.length + dataBytes;
  const payload = new Uint8Array(totalSize);
  const view = new DataView(payload.buffer);
  view.setUint32(0, totalSize, true);
  view.setUint32(4, entries.length, true);
  let off = 8;
  for (const e of entries) payload[off++] = e.af;
  for (const e of entries) {
    payload.set(e.data, off);
    off += e.data.length;
  }
  return payload;
}

function parseCertChainLeaf(chainBytes) {
  if (!chainBytes || chainBytes.length < 8) return null;
  const view = new DataView(chainBytes.buffer, chainBytes.byteOffset, chainBytes.byteLength);
  const count = view.getUint32(0, true);
  if (count === 0) return null;
  const headerLen = 4 + 4 * count;
  if (chainBytes.length < headerLen) return null;
  const leafLen = view.getUint32(4, true);
  if (headerLen + leafLen > chainBytes.length) return null;
  return chainBytes.subarray(headerLen, headerLen + leafLen);
}

function bytesEqual(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

function concatBytes(...parts) {
  let total = 0;
  for (const p of parts) {
    if (p) total += p.length;
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    if (!p || p.length === 0) continue;
    out.set(p, off);
    off += p.length;
  }
  return out;
}

function createByteChannel() {
  const chunks = [];
  let headOffset = 0;
  let buffered = 0;
  let closed = false;
  let failError = null;
  const waiters = [];

  const pull = (maxLen) => {
    if (buffered === 0 || maxLen <= 0) return new Uint8Array(0);
    const want = Math.min(maxLen, buffered);
    const out = new Uint8Array(want);
    let written = 0;
    while (written < want) {
      const head = chunks[0];
      const avail = head.length - headOffset;
      const take = Math.min(want - written, avail);
      out.set(head.subarray(headOffset, headOffset + take), written);
      written += take;
      headOffset += take;
      buffered -= take;
      if (headOffset >= head.length) {
        chunks.shift();
        headOffset = 0;
      }
    }
    return out;
  };

  const flushWaiters = () => {
    while (waiters.length > 0) {
      if (buffered > 0) {
        const w = waiters.shift();
        w.resolve(pull(w.maxLen));
      } else if (failError) {
        const w = waiters.shift();
        w.reject(failError);
      } else if (closed) {
        const w = waiters.shift();
        w.resolve(new Uint8Array(0));
      } else {
        break;
      }
    }
  };

  return {
    get isClosed() { return closed; },
    push(data) {
      if (closed) return false;
      if (!data || data.length === 0) return true;
      chunks.push(ArrayBuffer.isView(data)
        ? new Uint8Array(data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength))
        : new Uint8Array(data));
      buffered += data.length;
      flushWaiters();
      return true;
    },
    read(maxLen) {
      const cap = Math.max(0, Number(maxLen) || 0);
      if (cap === 0) return Promise.resolve(new Uint8Array(0));
      if (buffered > 0) return Promise.resolve(pull(cap));
      if (failError) return Promise.reject(failError);
      if (closed) return Promise.resolve(new Uint8Array(0));
      let waiter = null;
      const promise = new Promise((resolve, reject) => {
        waiter = { maxLen: cap, resolve, reject };
        waiters.push(waiter);
      });
      promise.cancel = () => {
        const idx = waiters.indexOf(waiter);
        if (idx !== -1) waiters.splice(idx, 1);
      };
      return promise;
    },
    close() {
      if (closed) return;
      closed = true;
      flushWaiters();
    },
    fail(err) {
      failError = err;
      closed = true;
      flushWaiters();
    }
  };
}

function createVirtualStreamPair() {
  const aToB = createByteChannel();
  const bToA = createByteChannel();
  const makeEnd = (rx, tx) => ({
    read(maxLen) {
      return rx.read(maxLen);
    },
    write(chunk) {
      if (!tx.push(chunk)) {
        throw netError('EPIPE', 'peer closed');
      }
    },
    close() {
      rx.close();
      tx.close();
    }
  });
  return [makeEnd(bToA, aToB), makeEnd(aToB, bToA)];
}

// ── Minimal ASN.1 DER + Ephemeral P-256 Self-Signed Cert for MITM ────────────
function derLen(n) {
  if (n < 0x80) return new Uint8Array([n]);
  const bytes = [];
  let v = n;
  while (v > 0) {
    bytes.unshift(v & 0xff);
    v >>>= 8;
  }
  return new Uint8Array([0x80 | bytes.length, ...bytes]);
}

function derTag(tag, content) {
  return concatBytes(new Uint8Array([tag]), derLen(content.length), content);
}

function derInteger(bytes) {
  let start = 0;
  while (start < bytes.length - 1 && bytes[start] === 0) start++;
  const trimmed = bytes.subarray(start);
  if (trimmed[0] & 0x80) {
    return derTag(0x02, concatBytes(new Uint8Array([0x00]), trimmed));
  }
  return derTag(0x02, trimmed);
}

function p1363ToDerEcdsa(sigBytes) {
  const half = sigBytes.length >>> 1;
  const r = derInteger(sigBytes.subarray(0, half));
  const s = derInteger(sigBytes.subarray(half));
  return derTag(0x30, concatBytes(r, s));
}

function encodeSanExtension(sanHost) {
  const enc = new TextEncoder();
  const host = String(sanHost || 'washmhost-proxy').trim().replace(/^\[|\]$/g, '').toLowerCase() || 'washmhost-proxy';
  let generalName;
  const ipv4Match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (ipv4Match && ipv4Match.slice(1).every((oct) => Number(oct) <= 255)) {
    generalName = concatBytes(
      new Uint8Array([0x87, 0x04]),
      new Uint8Array(ipv4Match.slice(1).map((oct) => Number(oct)))
    );
  } else {
    generalName = derTag(0x82, enc.encode(host));
  }
  const oidSAN = new Uint8Array([0x06, 0x03, 0x55, 0x1d, 0x11]); // 2.5.29.17
  const generalNames = derTag(0x30, generalName);
  const sanExt = derTag(0x30, concatBytes(oidSAN, derTag(0x04, generalNames)));
  return derTag(0xa3, derTag(0x30, sanExt));
}

async function createMitmKeyPair() {
  if (typeof crypto === 'undefined' || !crypto.subtle) {
    throw netError('ENOTSUP', 'WebCrypto crypto.subtle is unavailable for TLS MITM');
  }
  const kp = await crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const spki = new Uint8Array(await crypto.subtle.exportKey('spki', kp.publicKey));
  return { privateKey: kp.privateKey, spki };
}

async function createMitmIdentity(sanHost = 'washmhost-proxy', keyPair = null) {
  const { privateKey, spki } = keyPair || await createMitmKeyPair();
  const enc = new TextEncoder();

  // OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
  const oidEcdsaSha256 = new Uint8Array([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]);
  const sigAlg = derTag(0x30, oidEcdsaSha256);

  // CN=washmhost-proxy (OID 2.5.4.3)
  const oidCN = new Uint8Array([0x06, 0x03, 0x55, 0x04, 0x03]);
  const cnAttr = derTag(0x30, concatBytes(oidCN, derTag(0x0c, enc.encode('washmhost-proxy'))));
  const name = derTag(0x30, derTag(0x31, cnAttr));

  const serialBytes = new Uint8Array(8);
  crypto.getRandomValues(serialBytes);
  serialBytes[0] = (serialBytes[0] & 0x7f) || 0x01;

  // Validity: UTCTime 2020-01-01 .. GeneralizedTime 2099-12-31 (RFC 5280)
  const notBefore = derTag(0x17, enc.encode('200101000000Z'));
  const notAfter = derTag(0x18, enc.encode('20991231235959Z'));
  const validity = derTag(0x30, concatBytes(notBefore, notAfter));

  const version = derTag(0xa0, derInteger(new Uint8Array([2]))); // v3
  const extensions = encodeSanExtension(sanHost);
  const tbsCert = derTag(0x30, concatBytes(
    version,
    derInteger(serialBytes),
    sigAlg,
    name,
    validity,
    name,
    spki,
    extensions
  ));

  const rawSig = new Uint8Array(
    await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, privateKey, tbsCert)
  );
  const derSig = p1363ToDerEcdsa(rawSig);
  const bitStringSig = derTag(0x03, concatBytes(new Uint8Array([0x00]), derSig));
  const certDer = derTag(0x30, concatBytes(tbsCert, sigAlg, bitStringSig));

  return { privateKey, certDer };
}

// ── Minimal RFC 8446 TLS 1.3 Server (TLS_AES_128_GCM_SHA256) ─────────────────
const TLS13_HRR_RANDOM = new Uint8Array([
  0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11,
  0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
  0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e,
  0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c
]);

function u16be(n) { return new Uint8Array([(n >> 8) & 0xff, n & 0xff]); }
function u24be(n) { return new Uint8Array([(n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff]); }

function tlsRecord(contentType, payload) {
  return concatBytes(
    new Uint8Array([contentType, 0x03, 0x03]),
    u16be(payload.length),
    payload
  );
}

function tlsHandshakeMsg(msgType, body) {
  return concatBytes(new Uint8Array([msgType]), u24be(body.length), body);
}

async function tlsSha256(data) {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

async function tlsHmacSha256(keyBytes, data) {
  const key = await crypto.subtle.importKey(
    'raw', keyBytes, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']
  );
  return new Uint8Array(await crypto.subtle.sign('HMAC', key, data));
}

async function tlsHkdfExpandLabel(secret, label, context, length) {
  const labelBytes = new TextEncoder().encode('tls13 ' + label);
  const hkdfLabel = concatBytes(
    u16be(length),
    new Uint8Array([labelBytes.length]),
    labelBytes,
    new Uint8Array([context.length]),
    context,
    new Uint8Array([0x01])
  );
  const block = await tlsHmacSha256(secret, hkdfLabel);
  return block.subarray(0, length);
}

async function tlsDeriveSecret(secret, label, transcriptHash) {
  return tlsHkdfExpandLabel(secret, label, transcriptHash, 32);
}

async function tlsMakeTrafficKeys(trafficSecret) {
  const rawKey = await tlsHkdfExpandLabel(trafficSecret, 'key', new Uint8Array(0), 16);
  const iv = await tlsHkdfExpandLabel(trafficSecret, 'iv', new Uint8Array(0), 12);
  const aesKey = await crypto.subtle.importKey('raw', rawKey, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']);
  return { aesKey, iv, seq: 0n };
}

function tlsBuildNonce(iv, seq) {
  const nonce = iv.slice();
  let s = seq;
  for (let i = 11; i >= 4; i--) {
    nonce[i] ^= Number(s & 0xffn);
    s >>= 8n;
  }
  return nonce;
}

async function tlsEncryptRecord(keys, innerType, plaintext) {
  const inner = concatBytes(plaintext, new Uint8Array([innerType]));
  const ciphertextLen = inner.length + 16;
  const aad = new Uint8Array([0x17, 0x03, 0x03, (ciphertextLen >> 8) & 0xff, ciphertextLen & 0xff]);
  const nonce = tlsBuildNonce(keys.iv, keys.seq++);
  const ct = new Uint8Array(
    await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 }, keys.aesKey, inner)
  );
  return concatBytes(aad, ct);
}

async function tlsDecryptRecord(keys, recordHeader, ciphertext) {
  const nonce = tlsBuildNonce(keys.iv, keys.seq++);
  const plain = new Uint8Array(
    await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: nonce, additionalData: recordHeader, tagLength: 128 },
      keys.aesKey,
      ciphertext
    )
  );
  let i = plain.length - 1;
  while (i >= 0 && plain[i] === 0) i--;
  if (i < 0) throw new Error('TLS record missing inner content type');
  return { innerType: plain[i], payload: plain.subarray(0, i) };
}

function parseTlsClientHello(msgBytes) {
  if (msgBytes.length < 4 + 34 || msgBytes[0] !== 0x01) {
    throw new Error('Expected TLS ClientHello');
  }
  const view = new DataView(msgBytes.buffer, msgBytes.byteOffset, msgBytes.byteLength);
  let off = 4 + 2 + 32; // msgType+len24 + legacy_version + random
  const sidLen = msgBytes[off++];
  const sessionId = msgBytes.subarray(off, off + sidLen);
  off += sidLen;
  const csLen = view.getUint16(off, false);
  off += 2;
  let hasAes128Gcm = false;
  for (let i = 0; i < csLen; i += 2) {
    if (view.getUint16(off + i, false) === 0x1301) hasAes128Gcm = true;
  }
  off += csLen;
  const compLen = msgBytes[off++];
  off += compLen;

  let supportsTls13 = false;
  let sni = '';
  const keyShares = new Map();
  const supportedGroups = [];
  const alpn = [];

  if (off + 2 <= msgBytes.length) {
    const extTotalLen = view.getUint16(off, false);
    off += 2;
    const extEnd = Math.min(msgBytes.length, off + extTotalLen);
    while (off + 4 <= extEnd) {
      const extType = view.getUint16(off, false);
      const extLen = view.getUint16(off + 2, false);
      off += 4;
      const extData = msgBytes.subarray(off, off + extLen);
      const extView = new DataView(extData.buffer, extData.byteOffset, extData.byteLength);
      off += extLen;

      if (extType === 0x0000 && extData.length >= 2) {
        const listLen = extView.getUint16(0, false);
        let s = 2;
        const sEnd = Math.min(extData.length, 2 + listLen);
        const dec = new TextDecoder();
        while (s + 3 <= sEnd) {
          const nameType = extData[s++];
          const nameLen = extView.getUint16(s, false);
          s += 2;
          if (s + nameLen <= sEnd && nameType === 0 && !sni) {
            sni = dec.decode(extData.subarray(s, s + nameLen));
          }
          s += nameLen;
        }
      } else if (extType === 0x002b && extData.length >= 1) {
        const listLen = extData[0];
        for (let i = 1; i + 1 < 1 + listLen && i + 1 < extData.length; i += 2) {
          if (extView.getUint16(i, false) === 0x0304) supportsTls13 = true;
        }
      } else if (extType === 0x0033 && extData.length >= 2) {
        const ksLen = extView.getUint16(0, false);
        let k = 2;
        const ksEnd = Math.min(extData.length, 2 + ksLen);
        while (k + 4 <= ksEnd) {
          const group = extView.getUint16(k, false);
          const keyLen = extView.getUint16(k + 2, false);
          k += 4;
          if (k + keyLen <= ksEnd) {
            keyShares.set(group, extData.subarray(k, k + keyLen).slice());
          }
          k += keyLen;
        }
      } else if (extType === 0x000a && extData.length >= 2) {
        const gLen = extView.getUint16(0, false);
        for (let i = 2; i + 1 < 2 + gLen && i + 1 < extData.length; i += 2) {
          supportedGroups.push(extView.getUint16(i, false));
        }
      } else if (extType === 0x0010 && extData.length >= 2) {
        const aLen = extView.getUint16(0, false);
        let a = 2;
        const aEnd = Math.min(extData.length, 2 + aLen);
        const dec = new TextDecoder();
        while (a < aEnd) {
          const pLen = extData[a++];
          if (a + pLen <= aEnd) {
            alpn.push(dec.decode(extData.subarray(a, a + pLen)));
          }
          a += pLen;
        }
      }
    }
  }

  return { sessionId, sni, hasAes128Gcm, supportsTls13, keyShares, supportedGroups, alpn };
}

function createBufferedReader(readFn) {
  let buf = new Uint8Array(0);
  let eof = false;

  const ensure = async (n) => {
    while (buf.length < n && !eof) {
      const chunk = await readFn(Math.max(4096, n - buf.length));
      if (!chunk || chunk.length === 0) {
        eof = true;
        break;
      }
      buf = buf.length === 0 ? chunk : concatBytes(buf, chunk);
    }
    return buf.length >= n;
  };

  return {
    async readExact(n) {
      if (!(await ensure(n))) return null;
      const out = buf.subarray(0, n);
      buf = buf.subarray(n);
      return out;
    },
    async readUntil(delimiterBytes, maxBytes) {
      let searchFrom = 0;
      for (;;) {
        const idx = indexOfBytes(buf, delimiterBytes, searchFrom);
        if (idx !== -1) {
          const end = idx + delimiterBytes.length;
          const out = buf.subarray(0, end);
          buf = buf.subarray(end);
          return out;
        }
        if (buf.length > maxBytes) {
          throw new Error('Header exceeds maximum allowed size');
        }
        searchFrom = Math.max(0, buf.length - delimiterBytes.length + 1);
        if (eof) return null;
        const chunk = await readFn(4096);
        if (!chunk || chunk.length === 0) {
          eof = true;
          return null;
        }
        buf = buf.length === 0 ? chunk : concatBytes(buf, chunk);
      }
    },
    async readSome(maxLen) {
      if (buf.length > 0) {
        const take = Math.min(maxLen, buf.length);
        const out = buf.subarray(0, take);
        buf = buf.subarray(take);
        return out;
      }
      if (eof) return new Uint8Array(0);
      const chunk = await readFn(maxLen);
      if (!chunk || chunk.length === 0) {
        eof = true;
        return new Uint8Array(0);
      }
      return chunk;
    }
  };
}

function indexOfBytes(haystack, needle, start = 0) {
  if (needle.length === 0) return start;
  const limit = haystack.length - needle.length;
  outer: for (let i = start; i <= limit; i++) {
    for (let j = 0; j < needle.length; j++) {
      if (haystack[i + j] !== needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}

async function performTls13MitmHandshake(rawReader, writeRaw, mitmIdentityOrGetter) {
  let hsBuf = new Uint8Array(0);

  const readRecord = async () => {
    const header = await rawReader.readExact(5);
    if (!header) return null;
    const contentType = header[0];
    const len = (header[3] << 8) | header[4];
    const body = len > 0 ? await rawReader.readExact(len) : new Uint8Array(0);
    if (!body) return null;
    return { header, contentType, body };
  };

  const readPlaintextHandshakeMsg = async () => {
    for (;;) {
      if (hsBuf.length >= 4) {
        const msgLen = (hsBuf[1] << 16) | (hsBuf[2] << 8) | hsBuf[3];
        if (hsBuf.length >= 4 + msgLen) {
          const msg = hsBuf.subarray(0, 4 + msgLen);
          hsBuf = hsBuf.subarray(4 + msgLen);
          return msg;
        }
      }
      const rec = await readRecord();
      if (!rec) throw new Error('EOF during TLS handshake');
      if (rec.contentType === 0x14) continue; // ignore ChangeCipherSpec
      if (rec.contentType === 0x15) throw new Error('TLS alert during handshake');
      if (rec.contentType !== 0x16) throw new Error(`Unexpected TLS record type ${rec.contentType}`);
      hsBuf = hsBuf.length === 0 ? rec.body : concatBytes(hsBuf, rec.body);
    }
  };

  const tryKeyExchange = async (ch) => {
    if (ch.keyShares.has(0x001d)) {
      try {
        const clientPub = ch.keyShares.get(0x001d);
        const serverKp = await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits']);
        const clientKey = await crypto.subtle.importKey('raw', clientPub, { name: 'X25519' }, false, []);
        const sharedSecret = new Uint8Array(
          await crypto.subtle.deriveBits({ name: 'X25519', public: clientKey }, serverKp.privateKey, 256)
        );
        const serverPubRaw = new Uint8Array(await crypto.subtle.exportKey('raw', serverKp.publicKey));
        return { group: 0x001d, sharedSecret, serverPubRaw };
      } catch (_) {
        // Fall through to P-256 if X25519 is unavailable in this runtime
      }
    }
    if (ch.keyShares.has(0x0017)) {
      const clientPub = ch.keyShares.get(0x0017);
      const serverKp = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
      const clientKey = await crypto.subtle.importKey('raw', clientPub, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
      const sharedSecret = new Uint8Array(
        await crypto.subtle.deriveBits({ name: 'ECDH', public: clientKey }, serverKp.privateKey, 256)
      );
      const serverPubRaw = new Uint8Array(await crypto.subtle.exportKey('raw', serverKp.publicKey));
      return { group: 0x0017, sharedSecret, serverPubRaw };
    }
    return null;
  };

  let chBytes = await readPlaintextHandshakeMsg();
  let ch = parseTlsClientHello(chBytes);
  if (!ch.supportsTls13 || !ch.hasAes128Gcm) {
    throw new Error('TLS client does not support TLS 1.3 + TLS_AES_128_GCM_SHA256');
  }
  const mitmIdentity = typeof mitmIdentityOrGetter === 'function'
    ? await mitmIdentityOrGetter(ch.sni)
    : mitmIdentityOrGetter;

  let transcript = [chBytes];
  let kex = await tryKeyExchange(ch);
  let sentCCS = false;

  if (!kex) {
    if (!ch.supportedGroups.includes(0x0017)) {
      throw new Error('TLS client supports neither X25519 nor P-256');
    }
    const ch1Hash = await tlsSha256(chBytes);
    const msgHash = concatBytes(new Uint8Array([0xfe, 0x00, 0x00, 0x20]), ch1Hash);
    const hrrExtSupportedVersions = new Uint8Array([0x00, 0x2b, 0x00, 0x02, 0x03, 0x04]);
    const hrrExtKeyShare = new Uint8Array([0x00, 0x33, 0x00, 0x02, 0x00, 0x17]);
    const hrrExts = concatBytes(hrrExtSupportedVersions, hrrExtKeyShare);
    const hrrBody = concatBytes(
      new Uint8Array([0x03, 0x03]),
      TLS13_HRR_RANDOM,
      new Uint8Array([ch.sessionId.length]),
      ch.sessionId,
      new Uint8Array([0x13, 0x01, 0x00]),
      u16be(hrrExts.length),
      hrrExts
    );
    const hrrMsg = tlsHandshakeMsg(0x02, hrrBody);
    transcript = [msgHash, hrrMsg];
    writeRaw(concatBytes(
      tlsRecord(0x16, hrrMsg),
      new Uint8Array([0x14, 0x03, 0x03, 0x00, 0x01, 0x01])
    ));
    sentCCS = true;

    chBytes = await readPlaintextHandshakeMsg();
    ch = parseTlsClientHello(chBytes);
    transcript.push(chBytes);
    kex = await tryKeyExchange(ch);
    if (!kex) throw new Error('TLS client failed to supply P-256 key_share after HRR');
  }

  // ServerHello
  const serverRandom = new Uint8Array(32);
  crypto.getRandomValues(serverRandom);
  const shExtSupportedVersions = new Uint8Array([0x00, 0x2b, 0x00, 0x02, 0x03, 0x04]);
  const ksEntry = concatBytes(u16be(kex.group), u16be(kex.serverPubRaw.length), kex.serverPubRaw);
  const shExtKeyShare = concatBytes(new Uint8Array([0x00, 0x33]), u16be(ksEntry.length), ksEntry);
  const shExts = concatBytes(shExtSupportedVersions, shExtKeyShare);
  const shBody = concatBytes(
    new Uint8Array([0x03, 0x03]),
    serverRandom,
    new Uint8Array([ch.sessionId.length]),
    ch.sessionId,
    new Uint8Array([0x13, 0x01, 0x00]),
    u16be(shExts.length),
    shExts
  );
  const shMsg = tlsHandshakeMsg(0x02, shBody);
  transcript.push(shMsg);

  // Handshake key schedule
  const zero32 = new Uint8Array(32);
  const emptyHash = await tlsSha256(new Uint8Array(0));
  const earlySecret = await tlsHmacSha256(zero32, zero32);
  const derivedEarly = await tlsDeriveSecret(earlySecret, 'derived', emptyHash);
  const handshakeSecret = await tlsHmacSha256(derivedEarly, kex.sharedSecret);
  const chShHash = await tlsSha256(concatBytes(...transcript));
  const clientHsTraffic = await tlsDeriveSecret(handshakeSecret, 'c hs traffic', chShHash);
  const serverHsTraffic = await tlsDeriveSecret(handshakeSecret, 's hs traffic', chShHash);
  const clientHsKeys = await tlsMakeTrafficKeys(clientHsTraffic);
  const serverHsKeys = await tlsMakeTrafficKeys(serverHsTraffic);

  // EncryptedExtensions (select http/1.1 ALPN if client offered it)
  let eeExts = new Uint8Array(0);
  if (ch.alpn.includes('http/1.1')) {
    const proto = new TextEncoder().encode('http/1.1');
    const protoList = concatBytes(new Uint8Array([proto.length]), proto);
    const alpnBody = concatBytes(u16be(protoList.length), protoList);
    eeExts = concatBytes(new Uint8Array([0x00, 0x10]), u16be(alpnBody.length), alpnBody);
  }
  const eeMsg = tlsHandshakeMsg(0x08, concatBytes(u16be(eeExts.length), eeExts));
  transcript.push(eeMsg);

  // Certificate
  const certEntry = concatBytes(u24be(mitmIdentity.certDer.length), mitmIdentity.certDer, new Uint8Array([0x00, 0x00]));
  const certMsg = tlsHandshakeMsg(0x0b, concatBytes(new Uint8Array([0x00]), u24be(certEntry.length), certEntry));
  transcript.push(certMsg);

  // CertificateVerify (ecdsa_secp256r1_sha256 = 0x0403)
  const cvTranscriptHash = await tlsSha256(concatBytes(...transcript));
  const cvSpaces = new Uint8Array(64).fill(0x20);
  const cvContext = new TextEncoder().encode('TLS 1.3, server CertificateVerify');
  const cvInput = concatBytes(cvSpaces, cvContext, new Uint8Array([0x00]), cvTranscriptHash);
  const cvRawSig = new Uint8Array(
    await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, mitmIdentity.privateKey, cvInput)
  );
  const cvDerSig = p1363ToDerEcdsa(cvRawSig);
  const cvMsg = tlsHandshakeMsg(0x0f, concatBytes(new Uint8Array([0x04, 0x03]), u16be(cvDerSig.length), cvDerSig));
  transcript.push(cvMsg);

  // Server Finished
  const sfTranscriptHash = await tlsSha256(concatBytes(...transcript));
  const serverFinishedKey = await tlsHkdfExpandLabel(serverHsTraffic, 'finished', new Uint8Array(0), 32);
  const serverVerifyData = await tlsHmacSha256(serverFinishedKey, sfTranscriptHash);
  const sfMsg = tlsHandshakeMsg(0x14, serverVerifyData);
  transcript.push(sfMsg);

  // Application traffic keys (derived from transcript through server Finished)
  const apTranscriptHash = await tlsSha256(concatBytes(...transcript));
  const derivedHs = await tlsDeriveSecret(handshakeSecret, 'derived', emptyHash);
  const masterSecret = await tlsHmacSha256(derivedHs, zero32);
  const clientApTraffic = await tlsDeriveSecret(masterSecret, 'c ap traffic', apTranscriptHash);
  const serverApTraffic = await tlsDeriveSecret(masterSecret, 's ap traffic', apTranscriptHash);
  const clientApKeys = await tlsMakeTrafficKeys(clientApTraffic);
  const serverApKeys = await tlsMakeTrafficKeys(serverApTraffic);

  // Send server flight
  const encFlight = await tlsEncryptRecord(serverHsKeys, 0x16, concatBytes(eeMsg, certMsg, cvMsg, sfMsg));
  const flightParts = [tlsRecord(0x16, shMsg)];
  if (!sentCCS) flightParts.push(new Uint8Array([0x14, 0x03, 0x03, 0x00, 0x01, 0x01]));
  flightParts.push(encFlight);
  writeRaw(concatBytes(...flightParts));

  // Read & verify client Finished
  const clientFinishedKey = await tlsHkdfExpandLabel(clientHsTraffic, 'finished', new Uint8Array(0), 32);
  const expectedClientVerify = await tlsHmacSha256(clientFinishedKey, apTranscriptHash);
  let encHsBuf = new Uint8Array(0);
  for (;;) {
    if (encHsBuf.length >= 4) {
      const mLen = (encHsBuf[1] << 16) | (encHsBuf[2] << 8) | encHsBuf[3];
      if (encHsBuf.length >= 4 + mLen) {
        const msg = encHsBuf.subarray(0, 4 + mLen);
        encHsBuf = encHsBuf.subarray(4 + mLen);
        if (msg[0] !== 0x14 || mLen !== 32 || !bytesEqual(msg.subarray(4), expectedClientVerify)) {
          throw new Error('Invalid TLS client Finished');
        }
        break;
      }
    }
    const rec = await readRecord();
    if (!rec) throw new Error('EOF waiting for TLS client Finished');
    if (rec.contentType === 0x14) continue;
    if (rec.contentType === 0x15) throw new Error('TLS alert waiting for client Finished');
    if (rec.contentType !== 0x17) throw new Error(`Expected encrypted TLS record, got ${rec.contentType}`);
    const dec = await tlsDecryptRecord(clientHsKeys, rec.header, rec.body);
    if (dec.innerType === 0x15) throw new Error('TLS encrypted alert during handshake');
    if (dec.innerType !== 0x16) throw new Error(`Expected handshake inner type, got ${dec.innerType}`);
    encHsBuf = encHsBuf.length === 0 ? dec.payload : concatBytes(encHsBuf, dec.payload);
  }

  let closed = false;
  return {
    async readAppChunk() {
      while (!closed) {
        const rec = await readRecord();
        if (!rec) {
          closed = true;
          return new Uint8Array(0);
        }
        if (rec.contentType === 0x14) continue;
        if (rec.contentType === 0x15) {
          closed = true;
          return new Uint8Array(0);
        }
        if (rec.contentType !== 0x17) {
          closed = true;
          return new Uint8Array(0);
        }
        const dec = await tlsDecryptRecord(clientApKeys, rec.header, rec.body);
        if (dec.innerType === 0x17) {
          if (dec.payload.length > 0) return dec.payload;
          continue;
        }
        if (dec.innerType === 0x15) {
          // close_notify or fatal alert
          closed = true;
          return new Uint8Array(0);
        }
        // Ignore post-handshake messages (e.g. NewSessionTicket/KeyUpdate)
      }
      return new Uint8Array(0);
    },
    async writeAppData(bytes) {
      if (closed || !bytes || bytes.length === 0) return;
      const MAX_FRAG = 16384;
      for (let off = 0; off < bytes.length; off += MAX_FRAG) {
        const slice = bytes.subarray(off, Math.min(bytes.length, off + MAX_FRAG));
        const rec = await tlsEncryptRecord(serverApKeys, 0x17, slice);
        writeRaw(rec);
      }
    },
    async sendCloseNotify() {
      if (closed) return;
      closed = true;
      try {
        const rec = await tlsEncryptRecord(serverApKeys, 0x15, new Uint8Array([0x01, 0x00]));
        writeRaw(rec);
      } catch (_) {}
    }
  };
}

// ── HTTP/1.1 + CONNECT MITM Proxy over Browser fetch() ───────────────────────
const HTTP_CRLF = new Uint8Array([0x0d, 0x0a]);
const HTTP_HEADER_END = new Uint8Array([0x0d, 0x0a, 0x0d, 0x0a]);
const HTTP_FORBIDDEN_REQ_HEADERS = new Set([
  'connection', 'keep-alive', 'proxy-connection', 'proxy-authenticate',
  'proxy-authorization', 'te', 'trailer', 'transfer-encoding', 'upgrade',
  'host', 'content-length', 'accept-encoding'
]);
const HTTP_STRIP_RESP_HEADERS = new Set([
  'connection', 'keep-alive', 'transfer-encoding', 'content-encoding',
  'content-length', 'proxy-connection'
]);

function httpDefaultReason(status) {
  switch (status) {
    case 200: return 'OK';
    case 201: return 'Created';
    case 204: return 'No Content';
    case 301: return 'Moved Permanently';
    case 302: return 'Found';
    case 304: return 'Not Modified';
    case 400: return 'Bad Request';
    case 401: return 'Unauthorized';
    case 403: return 'Forbidden';
    case 404: return 'Not Found';
    case 405: return 'Method Not Allowed';
    case 500: return 'Internal Server Error';
    case 502: return 'Bad Gateway';
    case 503: return 'Service Unavailable';
    default:  return 'OK';
  }
}

async function readChunkedBody(reader) {
  const dec = new TextDecoder();
  const pieces = [];
  for (;;) {
    const lineBytes = await reader.readUntil(HTTP_CRLF, 8192);
    if (!lineBytes) throw new Error('Unexpected EOF in chunked request body');
    const line = dec.decode(lineBytes.subarray(0, lineBytes.length - 2)).split(';')[0].trim();
    const chunkSize = parseInt(line, 16);
    if (!Number.isFinite(chunkSize) || chunkSize < 0) {
      throw new Error(`Invalid chunk size: ${line}`);
    }
    if (chunkSize === 0) {
      // Drain optional trailers until empty CRLF
      for (;;) {
        const trailer = await reader.readUntil(HTTP_CRLF, 8192);
        if (!trailer || trailer.length === 2) break;
      }
      break;
    }
    const chunk = await reader.readExact(chunkSize);
    if (!chunk) throw new Error('Unexpected EOF reading chunk data');
    pieces.push(chunk);
    const crlf = await reader.readExact(2);
    if (!crlf) throw new Error('Unexpected EOF after chunk data');
  }
  return concatBytes(...pieces);
}

function createHttpProxyConnection(fetchImpl, getMitmIdentity) {
  const guestToProxy = createByteChannel();
  const proxyToGuest = createByteChannel();
  const enc = new TextEncoder();
  const dec = new TextDecoder();
  let closed = false;
  let activeAbort = null;

  const closeAll = () => {
    if (closed) return;
    closed = true;
    if (activeAbort) {
      try { activeAbort.abort(); } catch (_) {}
      activeAbort = null;
    }
    guestToProxy.close();
    proxyToGuest.close();
  };

  const pump = async () => {
    let reader = createBufferedReader((maxLen) => guestToProxy.read(maxLen));
    let writeOut = async (bytes) => {
      if (!closed) proxyToGuest.push(bytes);
    };
    let tlsConn = null;
    let tunnelOrigin = null;

    const sendSimpleError = async (status, reason, message) => {
      const body = enc.encode(String(message || reason));
      const resp =
        `HTTP/1.1 ${status} ${reason}\r\n` +
        `Content-Type: text/plain; charset=utf-8\r\n` +
        `Content-Length: ${body.length}\r\n` +
        `Connection: close\r\n\r\n`;
      await writeOut(concatBytes(enc.encode(resp), body));
    };

    try {
      while (!closed) {
        const headerBytes = await reader.readUntil(HTTP_HEADER_END, 65536);
        if (!headerBytes) break;

        const headerText = dec.decode(headerBytes.subarray(0, headerBytes.length - 4));
        const lines = headerText.split('\r\n');
        const reqLine = lines[0] || '';
        const sp1 = reqLine.indexOf(' ');
        const sp2 = reqLine.lastIndexOf(' ');
        if (sp1 <= 0 || sp2 <= sp1) {
          await sendSimpleError(400, 'Bad Request', 'Malformed HTTP request line');
          break;
        }
        const method = reqLine.slice(0, sp1).toUpperCase();
        const target = reqLine.slice(sp1 + 1, sp2);
        const httpVersion = reqLine.slice(sp2 + 1).toUpperCase();

        const rawHeaders = [];
        const headerMap = new Map();
        for (let i = 1; i < lines.length; i++) {
          const colon = lines[i].indexOf(':');
          if (colon <= 0) continue;
          const k = lines[i].slice(0, colon).trim();
          const v = lines[i].slice(colon + 1).trim();
          rawHeaders.push([k, v]);
          const lk = k.toLowerCase();
          if (headerMap.has(lk)) headerMap.set(lk, headerMap.get(lk) + ', ' + v);
          else headerMap.set(lk, v);
        }

        // CONNECT tunnel -> TLS 1.3 MITM upgrade
        if (method === 'CONNECT') {
          if (tlsConn) {
            await sendSimpleError(400, 'Bad Request', 'Nested CONNECT not supported');
            break;
          }
          const authority = target.replace(/:443$/, '');
          tunnelOrigin = `https://${authority}`;
          await writeOut(enc.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));

          tlsConn = await performTls13MitmHandshake(
            reader,
            (rawBytes) => { if (!closed) proxyToGuest.push(rawBytes); },
            (sni) => getMitmIdentity(sni || authority)
          );
          reader = createBufferedReader(() => tlsConn.readAppChunk());
          writeOut = (plainBytes) => tlsConn.writeAppData(plainBytes);
          continue;
        }

        // Parse request body if present
        let reqBody = undefined;
        const te = (headerMap.get('transfer-encoding') || '').toLowerCase();
        const clHeader = headerMap.get('content-length');
        if (te.includes('chunked')) {
          reqBody = await readChunkedBody(reader);
        } else if (clHeader !== undefined) {
          const cl = parseInt(clHeader, 10);
          if (!Number.isFinite(cl) || cl < 0) {
            await sendSimpleError(400, 'Bad Request', 'Invalid Content-Length');
            break;
          }
          if (cl > 0) {
            reqBody = await reader.readExact(cl);
            if (!reqBody) break;
          }
        }

        // Build target URL
        let url;
        if (/^https?:\/\//i.test(target)) {
          url = target;
        } else if (tunnelOrigin) {
          url = target.startsWith('/') ? `${tunnelOrigin}${target}` : `${tunnelOrigin}/${target}`;
        } else if (headerMap.has('host')) {
          const pathPart = target.startsWith('/') ? target : `/${target}`;
          url = `http://${headerMap.get('host')}${pathPart}`;
        } else {
          await sendSimpleError(400, 'Bad Request', 'Missing target URL or Host header');
          break;
        }

        const connHeader = (headerMap.get('connection') || headerMap.get('proxy-connection') || '').toLowerCase();
        const shouldClose = connHeader.includes('close') || httpVersion === 'HTTP/1.0';

        // Build fetch headers
        const fetchHeaders = typeof Headers !== 'undefined' ? new Headers() : {};
        for (const [k, v] of rawHeaders) {
          const lk = k.toLowerCase();
          if (HTTP_FORBIDDEN_REQ_HEADERS.has(lk)) continue;
          if (typeof Headers !== 'undefined' && fetchHeaders instanceof Headers) {
            try { fetchHeaders.append(k, v); } catch (_) {}
          } else {
            fetchHeaders[k] = v;
          }
        }

        const init = {
          method,
          headers: fetchHeaders,
          redirect: 'follow'
        };
        if (typeof AbortController !== 'undefined') {
          activeAbort = new AbortController();
          init.signal = activeAbort.signal;
        }
        if (reqBody && reqBody.length > 0 && method !== 'GET' && method !== 'HEAD') {
          init.body = reqBody;
        }

        let res;
        try {
          res = await fetchImpl(url, init);
        } catch (err) {
          if (closed) break;
          await sendSimpleError(502, 'Bad Gateway', err && err.message ? err.message : String(err));
          break;
        } finally {
          activeAbort = null;
        }
        if (closed) break;

        const status = Number(res.status) || 200;
        const reason = res.statusText || httpDefaultReason(status);
        const noBody = method === 'HEAD' || status === 204 || status === 304 || (status >= 100 && status < 200);

        let headStr = `HTTP/1.1 ${status} ${reason}\r\n`;
        if (res.headers) {
          if (typeof res.headers.forEach === 'function') {
            res.headers.forEach((val, key) => {
              if (!HTTP_STRIP_RESP_HEADERS.has(key.toLowerCase())) {
                headStr += `${key}: ${val}\r\n`;
              }
            });
          } else if (typeof res.headers === 'object') {
            for (const [key, val] of Object.entries(res.headers)) {
              if (!HTTP_STRIP_RESP_HEADERS.has(key.toLowerCase())) {
                headStr += `${key}: ${val}\r\n`;
              }
            }
          }
        }
        headStr += shouldClose ? 'Connection: close\r\n' : 'Connection: keep-alive\r\n';
        if (noBody) {
          headStr += 'Content-Length: 0\r\n\r\n';
          await writeOut(enc.encode(headStr));
        } else {
          headStr += 'Transfer-Encoding: chunked\r\n\r\n';
          await writeOut(enc.encode(headStr));

          if (res.body && typeof res.body.getReader === 'function') {
            const bodyReader = res.body.getReader();
            try {
              for (;;) {
                const { done, value } = await bodyReader.read();
                if (done || closed) break;
                if (value && value.length > 0) {
                  const chunk = ArrayBuffer.isView(value)
                    ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
                    : new Uint8Array(value);
                  await writeOut(concatBytes(enc.encode(`${chunk.length.toString(16)}\r\n`), chunk, HTTP_CRLF));
                }
              }
            } finally {
              try { bodyReader.releaseLock(); } catch (_) {}
            }
          } else if (typeof res.arrayBuffer === 'function') {
            const ab = await res.arrayBuffer();
            const chunk = new Uint8Array(ab);
            if (chunk.length > 0) {
              await writeOut(concatBytes(enc.encode(`${chunk.length.toString(16)}\r\n`), chunk, HTTP_CRLF));
            }
          } else if (typeof res.text === 'function') {
            const chunk = enc.encode(await res.text());
            if (chunk.length > 0) {
              await writeOut(concatBytes(enc.encode(`${chunk.length.toString(16)}\r\n`), chunk, HTTP_CRLF));
            }
          }
          if (!closed) {
            await writeOut(enc.encode('0\r\n\r\n'));
          }
        }

        if (shouldClose) break;
      }
    } catch (_) {
      // Connection error or TLS handshake error -> close cleanly
    } finally {
      if (tlsConn && !closed) {
        await tlsConn.sendCloseNotify();
      }
      closeAll();
    }
  };

  pump();

  return {
    read(maxLen) {
      return proxyToGuest.read(maxLen);
    },
    write(chunk) {
      if (!guestToProxy.push(chunk)) {
        throw netError('EPIPE', 'proxy connection closed');
      }
    },
    close: closeAll
  };
}

function createBrowserVirtualNet(fetchImpl, netOpts = {}) {
  const listenersByPort = new Map(); // port -> Set<listener>
  let nextEphemeralPort = 49152;
  let mitmKeyPairPromise = null;
  const mitmIdentitiesByHost = new Map();
  const issuedMitmCerts = [];
  const nodeId = netOpts.nodeId || (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `node-${Math.random().toString(36).slice(2)}-${Date.now()}`);
  const connectTimeoutMs = Number.isFinite(netOpts.connectTimeoutMs) ? netOpts.connectTimeoutMs : 250;
  const bindProbeTimeoutMs = Number.isFinite(netOpts.bindProbeTimeoutMs) ? netOpts.bindProbeTimeoutMs : 30;
  const locks = netOpts.locks !== undefined
    ? netOpts.locks
    : (typeof globalThis.navigator === 'object' && globalThis.navigator ? globalThis.navigator.locks : null);
  const hasNonOpaqueOrigin = typeof globalThis.location === 'object' &&
    globalThis.location !== null &&
    globalThis.location.origin !== 'null';
  const channel = netOpts.broadcastChannel !== undefined
    ? netOpts.broadcastChannel
    : (typeof BroadcastChannel === 'function' && hasNonOpaqueOrigin
      ? new BroadcastChannel('mohabbat-net-v1')
      : null);
  const ownsChannel = netOpts.broadcastChannel === undefined && channel !== null;

  const pendingConnects = new Map(); // connId -> { resolve, reject, timer, stream }
  const pendingBindProbes = new Map(); // probeId -> { resolve, timer }
  const remoteStreams = new Map(); // connId -> remote stream controller
  let closedAll = false;

  const makeId = () => (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID()
    : `${nodeId}-${Math.random().toString(36).slice(2)}-${Date.now()}`);

  const postNetMessage = (msg) => {
    if (!channel || closedAll) return;
    try {
      channel.postMessage(msg);
    } catch (_) {}
  };

  const createRemoteStream = (connId, initialPeerId = null) => {
    const rx = createByteChannel();
    let peerId = initialPeerId;
    let outSeq = 0;
    let inSeq = 0;
    const outOfOrder = new Map();
    let localWriteClosed = false;
    let peerWriteClosed = false;
    let fullyClosed = false;

    const deliverOrdered = () => {
      while (outOfOrder.has(inSeq)) {
        const payload = outOfOrder.get(inSeq);
        outOfOrder.delete(inSeq);
        inSeq++;
        rx.push(payload);
      }
      if (peerWriteClosed && outOfOrder.size === 0) {
        rx.close();
      }
    };

    const stream = {
      setPeer(id) {
        peerId = id;
      },
      onData(seq, payload) {
        if (fullyClosed) return;
        const bytes = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
        if (seq === inSeq) {
          inSeq++;
          rx.push(bytes);
          deliverOrdered();
        } else if (seq > inSeq) {
          outOfOrder.set(seq, bytes);
        }
      },
      onEof() {
        peerWriteClosed = true;
        if (outOfOrder.size === 0) rx.close();
      },
      onRemoteClose() {
        peerWriteClosed = true;
        localWriteClosed = true;
        fullyClosed = true;
        outOfOrder.clear();
        rx.close();
        remoteStreams.delete(connId);
      },
      read(maxLen) {
        return rx.read(maxLen);
      },
      write(chunk) {
        if (fullyClosed || localWriteClosed) {
          throw netError('EPIPE', 'peer closed');
        }
        const bytes = ArrayBuffer.isView(chunk)
          ? new Uint8Array(chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + chunk.byteLength))
          : new Uint8Array(chunk);
        postNetMessage({
          type: 'data',
          connId,
          from: nodeId,
          to: peerId,
          seq: outSeq++,
          payload: bytes
        });
      },
      halfClose() {
        if (fullyClosed || localWriteClosed) return;
        localWriteClosed = true;
        postNetMessage({
          type: 'eof',
          connId,
          from: nodeId,
          to: peerId
        });
      },
      close() {
        if (fullyClosed) return;
        fullyClosed = true;
        localWriteClosed = true;
        peerWriteClosed = true;
        outOfOrder.clear();
        rx.close();
        remoteStreams.delete(connId);
        postNetMessage({
          type: 'close',
          connId,
          from: nodeId,
          to: peerId
        });
      }
    };
    return stream;
  };

  const getMitmIdentity = (sanHost = 'washmhost-proxy') => {
    const key = String(sanHost || 'washmhost-proxy').trim().replace(/^\[|\]$/g, '').toLowerCase() || 'washmhost-proxy';
    if (!mitmIdentitiesByHost.has(key)) {
      if (!mitmKeyPairPromise) {
        mitmKeyPairPromise = createMitmKeyPair();
      }
      const p = mitmKeyPairPromise
        .then((kp) => createMitmIdentity(key, kp))
        .then((id) => {
          issuedMitmCerts.push(id.certDer);
          return id;
        });
      mitmIdentitiesByHost.set(key, p);
    }
    return mitmIdentitiesByHost.get(key);
  };

  const hasBindConflict = (port, scope) => {
    const set = listenersByPort.get(port);
    if (!set || set.size === 0) return false;
    for (const ln of set) {
      if (ln.scope === 'any' || scope === 'any' || ln.scope === scope) {
        return true;
      }
    }
    return false;
  };

  const allocatePort = (requestedPort, scope) => {
    if (requestedPort > 0) {
      if (hasBindConflict(requestedPort, scope)) {
        throw netError('EADDRINUSE', `address already in use on port ${requestedPort}`);
      }
      return requestedPort;
    }
    for (let tried = 0; tried < 16384; tried++) {
      const candidate = nextEphemeralPort;
      nextEphemeralPort = candidate >= 65535 ? 49152 : candidate + 1;
      if (!hasBindConflict(candidate, scope)) return candidate;
    }
    throw netError('EADDRINUSE', 'no ephemeral ports available');
  };

  const findListener = (port, scope) => {
    const set = listenersByPort.get(port);
    if (!set || set.size === 0) return null;
    let wildcard = null;
    for (const ln of set) {
      if (ln.scope === scope) return ln;
      if (ln.scope === 'any') wildcard = ln;
    }
    return wildcard;
  };

  const acquireCrossTabBind = async (boundPort, scope) => {
    if (!channel || closedAll) return () => {};

    let releaseLock = null;
    if (locks && typeof locks.request === 'function') {
      const lockName = `mohabbat-net-port-${boundPort}-${scope}`;
      let lockGranted = false;
      await new Promise((resolve, reject) => {
        locks.request(lockName, { ifAvailable: true }, (lock) => {
          if (!lock) {
            reject(netError('EADDRINUSE', `address already in use on port ${boundPort}`));
            return;
          }
          lockGranted = true;
          resolve();
          return new Promise((rel) => {
            releaseLock = rel;
          });
        }).catch((err) => {
          if (!lockGranted) reject(err);
        });
      });
    }

    if (bindProbeTimeoutMs > 0) {
      try {
        await new Promise((resolve, reject) => {
          const probeId = makeId();
          const timer = setTimeout(() => {
            pendingBindProbes.delete(probeId);
            resolve();
          }, bindProbeTimeoutMs);
          pendingBindProbes.set(probeId, {
            resolve: (conflict) => {
              clearTimeout(timer);
              pendingBindProbes.delete(probeId);
              if (conflict) {
                reject(netError('EADDRINUSE', `address already in use on port ${boundPort}`));
              } else {
                resolve();
              }
            },
            timer
          });
          postNetMessage({
            type: 'bind-probe',
            probeId,
            from: nodeId,
            port: boundPort,
            scope
          });
        });
      } catch (err) {
        if (releaseLock) releaseLock();
        throw err;
      }
    }

    return () => {
      if (releaseLock) {
        const fn = releaseLock;
        releaseLock = null;
        fn();
      }
    };
  };

  const onChannelMessage = (event) => {
    const msg = event && event.data;
    if (!msg || typeof msg !== 'object' || msg.from === nodeId || closedAll) return;

    if (msg.type === 'bind-probe') {
      if (hasBindConflict(msg.port, msg.scope)) {
        postNetMessage({
          type: 'bind-conflict',
          probeId: msg.probeId,
          from: nodeId,
          to: msg.from,
          port: msg.port
        });
      }
      return;
    }

    if (msg.type === 'bind-conflict') {
      if (msg.to !== nodeId) return;
      const probe = pendingBindProbes.get(msg.probeId);
      if (probe) probe.resolve(true);
      return;
    }

    if (msg.type === 'connect-req') {
      const listener = findListener(msg.port, msg.scope);
      if (!listener) return;
      const serverStream = createRemoteStream(msg.connId, msg.from);
      remoteStreams.set(msg.connId, serverStream);
      if (!listener.enqueueClient(serverStream)) {
        remoteStreams.delete(msg.connId);
        postNetMessage({
          type: 'connect-err',
          connId: msg.connId,
          from: nodeId,
          to: msg.from,
          code: 'ECONNREFUSED'
        });
        return;
      }
      postNetMessage({
        type: 'connect-ack',
        connId: msg.connId,
        from: nodeId,
        to: msg.from
      });
      return;
    }

    if (msg.type === 'connect-ack') {
      if (msg.to !== nodeId) return;
      const pending = pendingConnects.get(msg.connId);
      if (!pending) return;
      clearTimeout(pending.timer);
      pendingConnects.delete(msg.connId);
      pending.stream.setPeer(msg.from);
      pending.resolve(pending.stream);
      return;
    }

    if (msg.type === 'connect-err') {
      if (msg.to !== nodeId) return;
      const pending = pendingConnects.get(msg.connId);
      if (!pending) return;
      clearTimeout(pending.timer);
      pendingConnects.delete(msg.connId);
      remoteStreams.delete(msg.connId);
      pending.reject(netError(msg.code || 'ECONNREFUSED', `connection refused`));
      return;
    }

    if (msg.to && msg.to !== nodeId) return;
    const stream = remoteStreams.get(msg.connId);
    if (!stream) return;

    if (msg.type === 'data') {
      stream.onData(msg.seq, msg.payload);
    } else if (msg.type === 'eof') {
      stream.onEof();
    } else if (msg.type === 'close') {
      stream.onRemoteClose();
    }
  };

  if (channel) {
    if (typeof channel.addEventListener === 'function') {
      channel.addEventListener('message', onChannelMessage);
    } else {
      channel.onmessage = onChannelMessage;
    }
  }

  const createLocalListener = (boundPort, scope, releaseCrossTabLock = null) => {
    const queue = [];
    const waiters = [];
    let closed = false;

    const listener = {
      scope,
      boundPort,
      enqueueClient(serverEnd) {
        if (closed) {
          serverEnd.close();
          return false;
        }
        if (waiters.length > 0) {
          const w = waiters.shift();
          w.resolve(serverEnd);
        } else {
          queue.push(serverEnd);
        }
        return true;
      },
      accept() {
        if (queue.length > 0) {
          return Promise.resolve(queue.shift());
        }
        if (closed) {
          return Promise.reject(netError('ECONNABORTED', 'listener closed'));
        }
        let waiter = null;
        const promise = new Promise((resolve, reject) => {
          waiter = { resolve, reject };
          waiters.push(waiter);
        });
        promise.cancel = () => {
          const idx = waiters.indexOf(waiter);
          if (idx !== -1) waiters.splice(idx, 1);
        };
        return promise;
      },
      close() {
        if (closed) return;
        closed = true;
        const set = listenersByPort.get(boundPort);
        if (set) {
          set.delete(listener);
          if (set.size === 0) listenersByPort.delete(boundPort);
        }
        if (releaseCrossTabLock) releaseCrossTabLock();
        while (waiters.length > 0) {
          waiters.shift().reject(netError('ECONNABORTED', 'listener closed'));
        }
        while (queue.length > 0) {
          queue.shift().close();
        }
      }
    };

    let set = listenersByPort.get(boundPort);
    if (!set) {
      set = new Set();
      listenersByPort.set(boundPort, set);
    }
    set.add(listener);
    return listener;
  };

  const closeAllNet = () => {
    if (closedAll) return;
    closedAll = true;
    for (const [, pending] of pendingConnects) {
      clearTimeout(pending.timer);
      pending.reject(netError('ECONNABORTED', 'network closed'));
    }
    pendingConnects.clear();
    for (const [, probe] of pendingBindProbes) {
      clearTimeout(probe.timer);
      probe.resolve(false);
    }
    pendingBindProbes.clear();
    for (const [, set] of [...listenersByPort.entries()]) {
      for (const ln of [...set]) ln.close();
    }
    for (const [, stream] of [...remoteStreams.entries()]) {
      stream.close();
    }
    if (channel) {
      if (typeof channel.removeEventListener === 'function') {
        channel.removeEventListener('message', onChannelMessage);
      } else if (channel.onmessage === onChannelMessage) {
        channel.onmessage = null;
      }
      if (ownsChannel && typeof channel.close === 'function') {
        try { channel.close(); } catch (_) {}
      }
    }
    if (typeof globalThis.removeEventListener === 'function') {
      globalThis.removeEventListener('pagehide', closeAllNet);
    }
  };

  if (typeof globalThis.addEventListener === 'function') {
    globalThis.addEventListener('pagehide', closeAllNet);
  }

  return {
    open(addr, port, flags) {
      const isConnect = (flags & 1) !== 0;
      const isUDP = (flags & (1 << 2)) !== 0;
      if (isUDP) {
        throw netError('ENOTSUP', 'UDP sockets are not supported in browser virtual network');
      }
      const scope = classifyVirtualAddr(addr);

      if (!isConnect) {
        if (scope !== 'any' && scope !== 'loopback' && scope !== 'own') {
          throw netError('EADDRNOTAVAIL', `cannot bind non-local address ${addr}`);
        }
        const boundPort = allocatePort(port, scope);
        if (channel && port > 0) {
          return acquireCrossTabBind(boundPort, scope).then((releaseLock) => {
            if (hasBindConflict(boundPort, scope)) {
              releaseLock();
              throw netError('EADDRINUSE', `address already in use on port ${boundPort}`);
            }
            return createLocalListener(boundPort, scope, releaseLock);
          });
        }
        return createLocalListener(boundPort, scope);
      }

      // Connect
      if (scope === 'proxy') {
        if (port !== VIRTUAL_PROXY_PORT) {
          throw netError('ECONNREFUSED', `connection refused to ${addr}:${port}`);
        }
        return createHttpProxyConnection(fetchImpl, getMitmIdentity);
      }

      if (scope === 'loopback' || scope === 'own') {
        const listener = findListener(port, scope);
        if (listener) {
          const [clientEnd, serverEnd] = createVirtualStreamPair();
          if (!listener.enqueueClient(serverEnd)) {
            clientEnd.close();
            throw netError('ECONNREFUSED', `listener closed on ${addr}:${port}`);
          }
          return clientEnd;
        }
        if (!channel) {
          throw netError('ECONNREFUSED', `connection refused to ${addr}:${port}`);
        }
        return new Promise((resolve, reject) => {
          const connId = makeId();
          const stream = createRemoteStream(connId);
          remoteStreams.set(connId, stream);
          const timer = setTimeout(() => {
            pendingConnects.delete(connId);
            remoteStreams.delete(connId);
            reject(netError('ECONNREFUSED', `connection refused to ${addr}:${port}`));
          }, connectTimeoutMs);
          pendingConnects.set(connId, { resolve, reject, timer, stream });
          postNetMessage({
            type: 'connect-req',
            connId,
            from: nodeId,
            port,
            scope
          });
        });
      }

      throw netError('EHOSTUNREACH', `host unreachable: ${addr}:${port}`);
    },

    lookup(hostname) {
      const norm = normalizeVirtualAddr(hostname);
      if (norm === '127.0.0.1') return ['127.0.0.1'];
      if (norm === '::1') return ['::1'];
      if (norm === VIRTUAL_LOCAL_IP) return [VIRTUAL_LOCAL_IP];
      if (norm === VIRTUAL_PROXY_IP) return [VIRTUAL_PROXY_IP];
      return null;
    },

    verifyCertificate(_name, chainBytes) {
      if (issuedMitmCerts.length === 0) return false;
      const leaf = parseCertChainLeaf(chainBytes);
      return leaf !== null && issuedMitmCerts.some((cert) => bytesEqual(leaf, cert));
    },

    close: closeAllNet
  };
}

function resolveToolchainOrder(names) {
  const order = [];
  const visited = new Set();
  const visiting = new Set();
  const errors = [];

  const visit = (name) => {
    if (visited.has(name)) return;
    if (visiting.has(name)) throw new Error(`Toolchain dependency cycle at "${name}"`);
    const tc = BUILTIN_TOOLCHAINS[name];
    if (!tc) throw new Error(`Unknown toolchain "${name}"`);

    visiting.add(name);
    try {
      for (const dep of tc.depends || []) visit(dep);
    } finally {
      visiting.delete(name);
    }
    visited.add(name);
    order.push(name);
  };

  for (const name of names || []) {
    try {
      visit(name);
    } catch (error) {
      errors.push({ name, error });
    }
  }

  return { order, errors };
}

function withDefaultProxyEnv(rawEnv, fs = null, toolchains = null) {
  let outObj;
  if (!rawEnv) {
    outObj = {
      TERM: 'xterm-256color',
      COLORTERM: 'truecolor',
      PATH: '/usr/local/bin:/usr/bin:/bin',
      HOME: '/home/user',
      HTTP_PROXY: DEFAULT_PROXY_URL,
      HTTPS_PROXY: DEFAULT_PROXY_URL,
      NO_PROXY: DEFAULT_NO_PROXY
    };
  } else if (Array.isArray(rawEnv)) {
    outObj = {};
    for (const entry of rawEnv) {
      const s = String(entry);
      const eq = s.indexOf('=');
      if (eq > 0) outObj[s.slice(0, eq)] = s.slice(eq + 1);
    }
  } else {
    outObj = { ...rawEnv };
  }

  const lowerKeys = new Set(Object.keys(outObj).map((k) => k.toLowerCase()));
  if (!lowerKeys.has('http_proxy')) outObj.HTTP_PROXY = DEFAULT_PROXY_URL;
  if (!lowerKeys.has('https_proxy')) outObj.HTTPS_PROXY = DEFAULT_PROXY_URL;
  if (!lowerKeys.has('no_proxy')) outObj.NO_PROXY = DEFAULT_NO_PROXY;

  const extraBins = [];
  const applyEnvLayer = (layer) => {
    if (!layer) return;
    if (Array.isArray(layer.binDirs)) {
      for (const bd of layer.binDirs) {
        const norm = normalizeMountPoint(bd);
        if (!extraBins.includes(norm)) extraBins.push(norm);
      }
    }
    if (layer.env && typeof layer.env === 'object') {
      for (const [k, v] of Object.entries(layer.env)) {
        if (!lowerKeys.has(k.toLowerCase())) {
          outObj[k] = String(v);
          lowerKeys.add(k.toLowerCase());
        }
      }
    }
  };

  if (fs && typeof fs.listMounts === 'function') {
    for (const m of fs.listMounts()) applyEnvLayer(m);
  }
  if (Array.isArray(toolchains) && toolchains.length > 0) {
    const { order } = resolveToolchainOrder(toolchains);
    for (const name of order) applyEnvLayer(BUILTIN_TOOLCHAINS[name]);
  }
  if (extraBins.length > 0) {
    const curPath = outObj.PATH || '/usr/local/bin:/usr/bin:/bin';
    const parts = curPath.split(':').filter(Boolean);
    const merged = [];
    // Only prepend directories not already present so e.g. crt-musl's /usr/bin
    // does not jump ahead of /opt/rust/bin or /usr/local/bin.
    for (const d of [...extraBins.filter((dir) => !parts.includes(dir)), ...parts]) {
      if (!merged.includes(d)) merged.push(d);
    }
    outObj.PATH = merged.join(':');
  }

  if (Array.isArray(rawEnv)) {
    return Object.entries(outObj).map(([k, v]) => `${k}=${v}`);
  }
  return outObj;
}

function mountZipBytesIntoFS(fs, mountPoint, bytes, opts = {}, fromCache = false) {
  const mount = new ZipMount(bytes, {
    ...opts,
    mountPoint,
    name: opts.name || 'zip-mount'
  });
  const id = fs.addMount(mount);
  return { id, mount, fromCache };
}

async function mountZipIntoFS(fs, mountPoint, source, opts = {}) {
  const { bytes, fromCache } = await fetchZipBytes(source, opts);
  return mountZipBytesIntoFS(fs, mountPoint, bytes, opts, fromCache);
}

const DEFAULT_TOOLCHAIN_BASE_URL = 'https://assets.kabi.bi/';

const BUILTIN_TOOLCHAINS = {
  'crt-musl': {
    file: 'crt-musl.zip',
    mountPoint: '/',
    binDirs: ['/usr/bin']
  },
  zig: {
    file: 'zig.zip',
    mountPoint: '/opt/zig',
    binDirs: ['/opt/zig'],
    env: {
      ZIG_GLOBAL_CACHE_DIR: '/tmp/zig-cache'
    }
  },
  go: {
    file: 'go.zip',
    mountPoint: '/opt/go',
    binDirs: ['/opt/go/bin'],
    env: {
      GOROOT: '/opt/go',
      CGO_ENABLED: '0',
      GOCACHE: '/tmp/go-cache',
      GOPATH: '/home/user/go'
    }
  },
  rust: {
    file: 'rust.zip',
    mountPoint: '/opt/rust',
    depends: ['crt-musl'],
    binDirs: ['/opt/rust/bin'],
    env: {
      CARGO_HOME: '/home/user/.cargo',
      LD_LIBRARY_PATH: '/lib:/usr/lib:/opt/rust/lib'
    }
  },
  python: {
    file: 'python.zip',
    mountPoint: '/',
    depends: ['crt-musl'],
    binDirs: ['/usr/bin'],
    env: {
      PYTHONDONTWRITEBYTECODE: '1',
      SSL_CERT_FILE: '/etc/ssl/certs/ca-certificates.crt',
      LD_LIBRARY_PATH: '/lib:/usr/lib'
    }
  }
};

function normalizeBaseUrl(baseUrl) {
  const raw = String(baseUrl || DEFAULT_TOOLCHAIN_BASE_URL).trim();
  if (!raw) return DEFAULT_TOOLCHAIN_BASE_URL;
  return raw.endsWith('/') ? raw : raw + '/';
}

async function mountToolchain(fs, name, baseUrl = DEFAULT_TOOLCHAIN_BASE_URL, opts = {}, visited = new Set()) {
  if (visited.has(name)) return [];
  visited.add(name);
  const tc = BUILTIN_TOOLCHAINS[name];
  if (!tc) throw new Error(`Unknown toolchain "${name}"`);

  const base = normalizeBaseUrl(baseUrl);
  const mounted = [];
  if (Array.isArray(tc.depends)) {
    for (const dep of tc.depends) {
      const depMounts = await mountToolchain(fs, dep, base, opts, visited);
      mounted.push(...depMounts);
    }
  }

  const mountOpts = {
    ...opts,
    name: `${name}:${tc.file}`,
    binDirs: tc.binDirs || [],
    env: tc.env || {}
  };
  const res = await mountZipIntoFS(fs, tc.mountPoint, base + tc.file, mountOpts);
  mounted.push(res);
  return mounted;
}

async function mountToolchains(fs, names, baseUrl = DEFAULT_TOOLCHAIN_BASE_URL, opts = {}, strict = false) {
  const { order, errors } = resolveToolchainOrder(names);
  const base = normalizeBaseUrl(baseUrl);
  const onToolchainChange = typeof opts.onToolchainChange === 'function' ? opts.onToolchainChange : null;

  if (strict && errors.length > 0) throw errors[0].error;

  const mounted = [];
  for (const name of order) {
    const tc = BUILTIN_TOOLCHAINS[name];
    if (onToolchainChange) {
      try {
        onToolchainChange(name);
      } catch (_) {}
    }
    try {
      const { bytes, fromCache } = await fetchZipBytes(base + tc.file, opts);
      mounted.push(mountZipBytesIntoFS(fs, tc.mountPoint, bytes, {
        ...opts,
        name: `${name}:${tc.file}`,
        binDirs: tc.binDirs || [],
        env: tc.env || {}
      }, fromCache));
    } catch (error) {
      errors.push({ name, error });
      if (strict) {
        if (onToolchainChange) {
          try {
            onToolchainChange(null);
          } catch (_) {}
        }
        throw error;
      }
    }
  }

  if (onToolchainChange) {
    try {
      onToolchainChange(null);
    } catch (_) {}
  }

  return { mounted, errors };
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

  const WATCH_EVENT_CREATE = 1 << 0;
  const WATCH_EVENT_MODIFY = 1 << 1;
  const WATCH_EVENT_REMOVE = 1 << 2;
  const WATCH_EVENT_RENAME_FROM = 1 << 3;
  const WATCH_EVENT_RENAME_TO = 1 << 4;
  const WATCH_EVENT_RESCAN = 0x80000000;

  const activeWatchers = new Set();

  const packBrowserWatchEvents = (dirtyMap, rescan, maxLen) => {
    if (maxLen < 16) return new Uint8Array(0);
    if (rescan) {
      const out = new Uint8Array(16);
      new DataView(out.buffer).setUint32(0, WATCH_EVENT_RESCAN >>> 0, true);
      return out;
    }
    const parts = [];
    let written = 0;
    for (const [name, events] of dirtyMap.entries()) {
      const nameBytes = encoder.encode(name);
      const recSize = (16 + nameBytes.length + 3) & ~3;
      if (written + recSize > maxLen) {
        if (written > 0) break;
        const out = new Uint8Array(16);
        new DataView(out.buffer).setUint32(0, WATCH_EVENT_RESCAN >>> 0, true);
        return out;
      }
      const rec = new Uint8Array(recSize);
      const dv = new DataView(rec.buffer);
      dv.setUint32(0, events >>> 0, true);
      dv.setUint32(4, 0, true);
      dv.setUint32(8, nameBytes.length >>> 0, true);
      dv.setUint32(12, 0, true);
      rec.set(nameBytes, 16);
      parts.push(rec);
      written += recSize;
      dirtyMap.delete(name);
    }
    if (written === 0) {
      const out = new Uint8Array(16);
      new DataView(out.buffer).setUint32(0, WATCH_EVENT_RESCAN >>> 0, true);
      return out;
    }
    const out = new Uint8Array(written);
    let off = 0;
    for (const p of parts) {
      out.set(p, off);
      off += p.length;
    }
    return out;
  };

  const deliverBrowserWatcher = (w) => {
    const waiter = w.waiter;
    if (!waiter) return;
    if (!w.rescan && w.dirty.size === 0) return;
    w.waiter = null;
    const out = packBrowserWatchEvents(w.dirty, w.rescan, waiter.bufLen);
    w.rescan = false;
    if (out.length > 0) {
      hostState.getGuestSlice(waiter.bufPtr, out.length).set(out);
    }
    hostState.enqueue(() => hostState.completeOp(waiter.ovPtr, waiter.opId, 0, 0, out.length));
  };

  const notifyBrowserWatchers = (changedPath, bits) => {
    if (activeWatchers.size === 0 || !changedPath) return;
    const norm = String(changedPath).replace(/\/+$/, '') || '/';
    for (const w of activeWatchers) {
      let rel = null;
      if (w.isDir) {
        const prefix = w.path === '/' ? '/' : w.path + '/';
        if (norm.startsWith(prefix)) {
          const rest = norm.slice(prefix.length);
          if (rest.length > 0 && !rest.includes('/')) rel = rest;
        }
      } else if (norm === w.path) {
        rel = '';
      }
      if (rel === null) continue;
      if (!w.rescan) {
        if (!w.dirty.has(rel) && w.dirty.size >= 1024) {
          w.dirty.clear();
          w.rescan = true;
        } else {
          w.dirty.set(rel, (w.dirty.get(rel) || 0) | bits);
        }
      }
      deliverBrowserWatcher(w);
    }
  };

  if (fs && !fs._watchHooked) {
    fs._watchHooked = true;
    const origPut = fs.putEntry.bind(fs);
    fs.putEntry = (entry) => origPut(entry).then((res) => {
      if (entry && entry.path) notifyBrowserWatchers(entry.path, WATCH_EVENT_CREATE | WATCH_EVENT_MODIFY);
      return res;
    });
    const origRemove = fs.removeEntry.bind(fs);
    fs.removeEntry = (targetPath) => origRemove(targetPath).then((res) => {
      if (res !== false) notifyBrowserWatchers(targetPath, WATCH_EVENT_REMOVE);
      return res;
    });
    const origRename = fs.renameEntry.bind(fs);
    fs.renameEntry = (srcPath, dstPath) => origRename(srcPath, dstPath).then((res) => {
      if (res !== false) {
        notifyBrowserWatchers(srcPath, WATCH_EVENT_RENAME_FROM);
        notifyBrowserWatchers(dstPath, WATCH_EVENT_RENAME_TO);
      }
      return res;
    });
  }

  const findUserMount = (rawPath) => {
    if (!hostState.userMounts || hostState.userMounts.length === 0) return null;
    const norm = normalizeGuestPosixForUserMount(rawPath, hostState.cwd);
    if (!norm) return null;
    for (let i = hostState.userMounts.length - 1; i >= 0; i--) {
      const srv = hostState.userMounts[i];
      const rel = srv.relPath(norm);
      if (rel !== null) return { server: srv, relPath: rel };
    }
    return null;
  };

  const mount_open = (ovPtr, pathPtr, pathLen, flags) => {
    const ptr = Number(ovPtr) >>> 0;
    const opId = hostState.registerOp(ptr);
    const raw = pathStr(pathPtr, pathLen);
    const norm = normalizeUserMountPath(raw);
    if (!norm) {
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
      return;
    }
    for (const existing of hostState.userMounts) {
      if (existing.mountPath === norm) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEEXIST, 0, 0));
        return;
      }
    }
    const readonly = ((Number(flags) >>> 0) & MOUNT_FLAG_READONLY) !== 0;
    const srv = new BrowserUserMountServer(norm, readonly);
    hostState.userMounts.push(srv);
    if (fs && typeof fs.addMount === 'function') {
      srv._mountId = fs.addMount(srv);
    }
    const gh = hostState.allocHandle({
      type: 'mount_server',
      server: srv,
      close: () => {
        srv.close();
        if (srv._mountId !== null && fs && typeof fs.removeMount === 'function') {
          fs.removeMount(srv._mountId);
          srv._mountId = null;
        }
        const idx = hostState.userMounts.indexOf(srv);
        if (idx >= 0) hostState.userMounts.splice(idx, 1);
      }
    });
    hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, gh));
  };

  const mount_read = (ovPtr, handle, bufPtr, bufLen) => {
    const ptr = Number(ovPtr) >>> 0;
    const opId = hostState.registerOp(ptr);
    const bPtr = Number(bufPtr) >>> 0;
    const bLen = Number(bufLen) >>> 0;
    if (bPtr + bLen > hostState.view.byteLength) {
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
      return;
    }
    const h = hostState.getHandle(handle);
    if (!h || h.type !== 'mount_server') {
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
      return;
    }
    h.server.readAsync(hostState, ptr, opId, bPtr, bLen);
  };

  const mount_reply = (ovPtr, handle, bufPtr, bufLen) => {
    const ptr = Number(ovPtr) >>> 0;
    const opId = hostState.registerOp(ptr);
    const bPtr = Number(bufPtr) >>> 0;
    const bLen = Number(bufLen) >>> 0;
    if (bPtr + bLen > hostState.view.byteLength) {
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
      return;
    }
    const h = hostState.getHandle(handle);
    if (!h || h.type !== 'mount_server') {
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
      return;
    }
    const err = h.server.reply(hostState.getGuestSlice(bPtr, bLen));
    hostState.enqueue(() => hostState.completeOp(ptr, opId, err, 0, err === 0 ? bLen : 0));
  };

  const watch_read = (ovPtr, handle, bufPtr, bufLen) => {
    const ptr = Number(ovPtr) >>> 0;
    const bPtr = Number(bufPtr) >>> 0;
    const bLen = Number(bufLen) >>> 0;
    if (bLen < 16) {
      const opId = hostState.registerOp(ptr);
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
      return;
    }
    const h = hostState.getHandle(handle);
    if (!h || (h.type !== 'dir' && h.type !== 'file') || !h.entry || !h.entry.path) {
      const opId = hostState.registerOp(ptr);
      hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
      return;
    }
    if (!h._watch) {
      const normPath = String(h.entry.path).replace(/\/+$/, '') || '/';
      const w = { path: normPath, isDir: h.type === 'dir', dirty: new Map(), rescan: false, waiter: null };
      h._watch = w;
      activeWatchers.add(w);
      const prevClose = h.close;
      h.close = () => {
        activeWatchers.delete(w);
        w.waiter = null;
        if (prevClose) prevClose();
      };
    }
    const w = h._watch;
    const opId = hostState.registerOp(ptr, () => {
      if (w.waiter && w.waiter.opId === opId) w.waiter = null;
    });
    w.waiter = { ovPtr: ptr, opId, bufPtr: bPtr, bufLen: bLen };
    if (w.rescan || w.dirty.size > 0) {
      deliverBrowserWatcher(w);
    }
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
  const envObj = withDefaultProxyEnv(params.env, fs, params.toolchains);
  const extensions = params.extensions || {};
  const virtualNet = createBrowserVirtualNet(
    params.fetch || (typeof fetch === 'function' ? fetch.bind(globalThis) : () => Promise.reject(new Error('fetch unavailable'))),
    params.netOptions || {}
  );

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

    process_exit: (code, reqPtr) => {
      if (Number(reqPtr) !== 0) return 52; // ERROR_UNSUPPORTED in browser host
      hostState.forcedExitCode = Number(code);
      return 0;
    },

    host_panic: (ptr, len) => {
      const msg = decoder.decode(hostState.getGuestSlice(Number(ptr), Number(len)));
      console.error('[HOST PANIC]', msg);
      hostState.writeTTYOutput('stderr', encoder.encode(`\r\n[HOST PANIC]: ${msg}\r\n`));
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
      if (h.type === 'mount_server') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }
      if (positioned && h.type !== 'file' && h.type !== 'user_file') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiESPIPE, 0, 0));
        return;
      }
      if (uPtr + uLen > view.byteLength) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }
      if (h.type === 'user_file') {
        const pos = positioned ? BigInt(position) : h.offset;
        h.server.submitRequest(hostState, MOUNT_OP_READ, requestFlags, h.fid, pos, uLen, null, 'read', ovPtrNum, opId, uPtr, uLen, h, positioned);
        return;
      }

      if (h.type === 'stdin') {
        if (typeof h.onRead === 'function') {
          h.onRead(ovPtrNum, opId, uPtr, uLen);
          return;
        }
        const bytesRead = hostState.readStdinInto(hostState, uPtr, uLen);
        if (bytesRead !== null) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, bytesRead));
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
        const readOp = h.proxy.read(uLen);
        if (readOp && typeof readOp.cancel === 'function') {
          hostState.setOpCancel(ovPtrNum, opId, () => readOp.cancel());
        }
        Promise.resolve(readOp).then((chunk) => {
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
      const ovPtrNum = Number(ovPtr) >>> 0;
      const opId = hostState.registerOp(ovPtrNum);
      const view = hostState.view;
      const requestFlags = view.getUint32(ovPtrNum, true);
      if ((requestFlags & ~WRITE_FLAG_POSITIONAL) !== 0) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }

      const positioned = (requestFlags & WRITE_FLAG_POSITIONAL) !== 0;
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
      if (h.type === 'mount_server') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }
      if (positioned && h.type !== 'file' && h.type !== 'user_file') {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiESPIPE, 0, 0));
        return;
      }
      if (uPtr + uLen > view.byteLength) {
        hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiEINVAL, 0, 0));
        return;
      }

      const chunk = hostState.getGuestSlice(uPtr, uLen).slice();

      if (h.type === 'user_file') {
        const pos = positioned ? BigInt(position) : h.offset;
        h.server.submitRequest(hostState, MOUNT_OP_WRITE, requestFlags, h.fid, pos, chunk.length, chunk, 'write', ovPtrNum, opId, 0, 0, h, positioned);
        return;
      }

      if (h.type === 'stdout') {
        hostState.writeTTYOutput('stdout', chunk);
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, 0, 0, uLen));
        return;
      }

      if (h.type === 'stderr') {
        hostState.writeTTYOutput('stderr', chunk);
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
        const offset = positioned ? position : (h.offset || 0);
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
        if (!positioned) h.offset = needed;

        fs.putEntry(entry).then(() => {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, 0, 0, uLen));
        }).catch((err) => {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, mapErrno(err), 0, 0));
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
      if (h.type === 'user_file') {
        const target = BigInt(length) < 0n ? 0n : BigInt(length);
        h.server.submitRequest(hostState, MOUNT_OP_TRUNCATE, 0, h.fid, target, 0, null, 'truncate', ptr, opId, 0, 0, h, false);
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
      if (h && h.type === 'user_file') {
        const seekOffset = typeof offset === 'bigint' ? offset : BigInt(offset);
        const w = Number(whence);
        if (w !== 0 && w !== 1) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiENOSYS, 0, 0));
          return;
        }
        const base = w === 0 ? 0n : h.offset;
        const next = base + seekOffset;
        if (next < 0n) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
          return;
        }
        h.offset = next;
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, next));
        return;
      }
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

      const umHit = findUserMount(p);
      if (umHit) {
        const iFlags = Number(flags) >>> 0;
        const access = iFlags & 3;
        const isWrite = access !== 0 || (iFlags & (64 | 512 | 1024)) !== 0;
        if (umHit.server.readonly && isWrite) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEROFS, 0, 0));
          return;
        }
        umHit.server.submitRequest(hostState, MOUNT_OP_OPEN, iFlags, 0n, 0n, 0, encoder.encode(umHit.relPath), 'open', ovPtr, opId, 0, 0, null, false);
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

      const umHit = findUserMount(p);
      if (umHit) {
        umHit.server.submitRequest(hostState, MOUNT_OP_STAT, Number(flags) >>> 0, 0n, 0n, Number(outLen) >>> 0, encoder.encode(umHit.relPath), 'stat', ovPtr, opId, outPtr, outLen, null, false);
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
      const umHit = findUserMount(p);
      if (umHit) {
        umHit.server.submitRequest(hostState, MOUNT_OP_READLINK, 0, 0n, 0n, Number(outLen) >>> 0, encoder.encode(umHit.relPath), 'readlink', ovPtr, opId, outPtr, outLen, null, false);
        return;
      }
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

      if (h && h.type === 'user_dir') {
        h.server.submitRequest(hostState, MOUNT_OP_READDIR, 0, h.fid, h.offset, Number(bufLen) >>> 0, null, 'readdir', ovPtr, opId, bufPtr, bufLen, h, false);
        return;
      }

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
      const umHit = findUserMount(p);
      if (umHit) {
        umHit.server.submitRequest(hostState, MOUNT_OP_REMOVE, Number(flags) >>> 0, 0n, 0n, 0, encoder.encode(umHit.relPath), 'remove', ovPtr, opId, 0, 0, null, false);
        return;
      }
      const removeFlags = Number(flags);
      const isDirFlag = removeFlags === 1 || removeFlags === 0x200;
      if (removeFlags !== 0 && !isDirFlag) {
        hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
        return;
      }
      resolveStoredPath(p, false).then(({ path: resolved, entry }) => {
        if (!entry) return false;
        if (isDirFlag && entry.type !== 'dir') {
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
      const umHit = findUserMount(p);
      if (umHit) {
        umHit.server.submitRequest(hostState, MOUNT_OP_MKDIR, Number(mode) >>> 0, 0n, 0n, 0, encoder.encode(umHit.relPath), 'mkdir', ovPtr, opId, 0, 0, null, false);
        return;
      }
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
      const hitSrc = findUserMount(src);
      const hitDst = findUserMount(dst);
      if (hitSrc || hitDst) {
        if (!hitSrc || !hitDst || hitSrc.server !== hitDst.server) {
          hostState.enqueue(() => hostState.completeOp(Number(ovPtr), opId, wasiEACCES, 0, 0));
          return;
        }
        const oldBytes = encoder.encode(hitSrc.relPath);
        const newBytes = encoder.encode(hitDst.relPath);
        const payload = new Uint8Array(4 + oldBytes.length + newBytes.length);
        new DataView(payload.buffer).setUint32(0, oldBytes.length, true);
        payload.set(oldBytes, 4);
        payload.set(newBytes, 4 + oldBytes.length);
        hitSrc.server.submitRequest(hostState, MOUNT_OP_RENAME, 0, 0n, 0n, 0, payload, 'rename', ovPtr, opId, 0, 0, null, false);
        return;
      }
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
      const h = hostState.getHandle(handle);
      if (h && (h.type === 'stdin' || h.type === 'stdout' || h.type === 'stderr')) {
        hostState.setTtyMode(mode);
      }
      return 0;
    },

    fd_isatty: (handle) => {
      const h = hostState.getHandle(handle);
      if (!h) return 0;
      if (typeof h.isatty === 'boolean') return h.isatty ? 1 : 0;
      return (h.type === 'stdin' || h.type === 'stdout' || h.type === 'stderr' || h.type === 'pty') ? 1 : 0;
    },

    get_platform_info: (ptr, maxLen) => {
      const descriptor = new Uint8Array(1328);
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
      const browserHost = (typeof location !== 'undefined' && location && location.hostname)
        ? String(location.hostname)
        : 'browser';
      setContextString(1264, 64, browserHost);

      const cap = Number(maxLen);
      if (cap < 1264) return wasiE2BIG;
      const writeLen = Math.min(cap, descriptor.length);
      hostState.getGuestSlice(Number(ptr), writeLen).set(descriptor.subarray(0, writeLen));
      return 0;
    },
    system_info_wait,
    watch_read,
    mount_open,
    mount_read,
    mount_reply,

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
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const openFn = (extensions.net && typeof extensions.net.open === 'function')
        ? extensions.net.open
        : virtualNet.open;
      try {
        const proxyOrPromise = openFn(addr, Number(port), Number(flags));
        const finishOpen = (proxy) => {
          if (!proxy) {
            hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiECONNREFUSED, 0, 0));
            return;
          }
          hostState.enqueue(() => {
            if (!hostState.isOpActive(ptr, opId)) {
              if (typeof proxy.close === 'function') {
                Promise.resolve().then(() => proxy.close()).catch((error) => {
                  console.error('failed to close cancelled network connection:', error);
                });
              }
              return;
            }
            const handle = hostState.allocHandle({
              type: 'proxy',
              proxy,
              close: () => {
                if (typeof proxy.close === 'function') proxy.close();
              }
            });
            const boundPort = Number(proxy.boundPort || 0);
            hostState.completeOp(ptr, opId, 0, boundPort, Number(handle));
          });
        };
        if (proxyOrPromise && typeof proxyOrPromise.then === 'function') {
          proxyOrPromise.then(finishOpen, (err) => {
            hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
          });
        } else {
          finishOpen(proxyOrPromise);
        }
      } catch (err) {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      }
    },

    net_accept: (ovPtr, handle) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      let acceptOp;
      if (extensions.net && typeof extensions.net.accept === 'function') {
        acceptOp = Promise.resolve().then(() => extensions.net.accept(BigInt(handle)));
      } else {
        const h = hostState.getHandle(handle);
        if (!h) {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEBADF, 0, 0));
          return;
        }
        if (h.type !== 'proxy' || !h.proxy || typeof h.proxy.accept !== 'function') {
          hostState.enqueue(() => hostState.completeOp(ptr, opId, wasiEINVAL, 0, 0));
          return;
        }
        acceptOp = h.proxy.accept();
        if (acceptOp && typeof acceptOp.cancel === 'function') {
          hostState.setOpCancel(ptr, opId, () => acceptOp.cancel());
        }
      }
      Promise.resolve(acceptOp).then((proxy) => {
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
        const clientHandle = hostState.allocHandle({
          type: 'proxy',
          proxy,
          close: () => {
            if (typeof proxy.close === 'function') proxy.close();
          }
        });
        hostState.enqueue(() => hostState.completeOp(ptr, opId, 0, 0, Number(clientHandle)));
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    net_lookup: (ovPtr, hostPtr, hostLen, outPtr, outLen) => {
      const hostname = decoder.decode(hostState.getGuestSlice(Number(hostPtr), Number(hostLen)));
      const ptr = Number(ovPtr);
      const uOutPtr = Number(outPtr);
      const uOutLen = Number(outLen);
      const opId = hostState.registerOp(ptr);
      const lookupFn = (extensions.net && typeof extensions.net.lookup === 'function')
        ? extensions.net.lookup
        : virtualNet.lookup;
      Promise.resolve().then(() => lookupFn(hostname)).then((ips) => {
        hostState.enqueue(() => {
          if (!hostState.isOpActive(ptr, opId)) return;
          if (!ips || ips.length === 0) {
            hostState.completeOp(ptr, opId, wasiEHOSTUNREACH, 0, 0);
            return;
          }
          const payload = encodeNetLookupPayload(ips);
          const toWrite = Math.min(uOutLen, payload.length);
          if (toWrite > 0 && uOutPtr !== 0) {
            hostState.getGuestSlice(uOutPtr, toWrite).set(payload.subarray(0, toWrite));
          }
          hostState.completeOp(ptr, opId, 0, 0, payload.length);
        });
      }).catch((err) => {
        hostState.enqueue(() => hostState.completeOp(ptr, opId, mapErrno(err), 0, 0));
      });
    },

    net_cert_verify: (ovPtr, namePtr, nameLen, chainPtr, chainLen) => {
      const ptr = Number(ovPtr);
      const opId = hostState.registerOp(ptr);
      const name = decoder.decode(hostState.getGuestSlice(Number(namePtr), Number(nameLen)));
      const chain = hostState.getGuestSlice(Number(chainPtr), Number(chainLen)).slice();
      const verifyFn = (extensions.net && typeof extensions.net.verifyCertificate === 'function')
        ? extensions.net.verifyCertificate
        : virtualNet.verifyCertificate;
      Promise.resolve().then(() => verifyFn(name, chain)).then((verified) => {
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
        let childModule = null;
        if (resolved.isWasm && resolved.wasmBytes) {
          if (params.node && (
            resolved.program === '/.mohabbat/bin/node' || resolved.program === '/usr/bin/node' || resolved.program === '/bin/node' ||
            resolved.program === '/.mohabbat/bin/npm' || resolved.program === '/usr/bin/npm' || resolved.program === '/bin/npm' ||
            resolved.program === '/.mohabbat/bin/npx' || resolved.program === '/usr/bin/npx' || resolved.program === '/bin/npx' ||
            resolved.program === '/.mohabbat/bin/sh' || resolved.program === '/usr/bin/sh' || resolved.program === '/bin/sh' ||
            resolved.program === '/.mohabbat/bin/bash' || resolved.program === '/usr/bin/bash' || resolved.program === '/bin/bash'
          )) {
            childModule = await loadNodeModule(params);
          } else {
            const mod = await WebAssembly.compile(resolved.wasmBytes);
            const imports = WebAssembly.Module.imports(mod);
            if (!imports.every((imp) => imp.module === 'env')) {
              hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiENOSYS, 0, 0));
              return;
            }
            childModule = mod;
          }
        } else if (resolved.isArm64) {
          childModule = await loadKwemuModule(params);
        }
        if (!childModule) {
          hostState.enqueue(() => hostState.completeOp(ovPtrNum, opId, wasiENOSYS, 0, 0));
          return;
        }
        const spawned = await spawnKwemuProcess({
          kwemuModule: childModule,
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

  // ABI aliases for compatibility across builds
  env.proc_spawn = env.process_spawn;
  env.process_kill = env.process_signal;
  env.get_pid = () => 1234n;
  env.process_get_pid = env.get_pid;
  env.fs_chmod = env.path_chmod;
  env.fs_remove = env.path_remove;
  env.fs_mkdir = env.path_mkdir;

  return { env, virtualNet };
}

// ── Kwemu Browser Process Runner ─────────────────────────────────────────────
let cachedKwemuModule = null;
let cachedKwemuPromise = null;
let cachedNodeModule = null;
let cachedNodePromise = null;

function createBuiltinNodeMount(nodeBytes) {
  const bytes = nodeBytes instanceof Uint8Array ? nodeBytes : new Uint8Array(nodeBytes);
  const now = Date.now();
  const filePaths = new Set([
    '/.mohabbat/bin/node', '/usr/bin/node', '/bin/node',
    '/.mohabbat/bin/npm', '/usr/bin/npm', '/bin/npm',
    '/.mohabbat/bin/npx', '/usr/bin/npx', '/bin/npx',
    '/.mohabbat/bin/sh', '/usr/bin/sh', '/bin/sh',
    '/.mohabbat/bin/bash', '/usr/bin/bash', '/bin/bash',
  ]);
  const dirChildren = new Map([
    ['/', ['/.mohabbat', '/usr', '/bin']],
    ['/.mohabbat', ['/.mohabbat/bin']],
    ['/.mohabbat/bin', ['/.mohabbat/bin/node', '/.mohabbat/bin/npm', '/.mohabbat/bin/npx', '/.mohabbat/bin/sh', '/.mohabbat/bin/bash']],
    ['/usr', ['/usr/bin']],
    ['/usr/bin', ['/usr/bin/node', '/usr/bin/npm', '/usr/bin/npx', '/usr/bin/sh', '/usr/bin/bash']],
    ['/bin', ['/bin/node', '/bin/npm', '/bin/npx', '/bin/sh', '/bin/bash']],
  ]);
  const entries = new Map();
  for (const p of filePaths) {
    entries.set(p, { path: p, type: 'file', mode: 0o755, size: bytes.byteLength, mtime: now });
  }
  for (const p of dirChildren.keys()) {
    entries.set(p, { path: p, type: 'dir', mode: 0o755, size: 0, mtime: now });
  }
  return {
    mountPoint: '/',
    name: 'builtin-node',
    entries,
    binDirs: ['/.mohabbat/bin'],
    env: {},
    covers() { return true; },
    hasExactEntry(p) { return entries.has(p); },
    async statEntry(p) {
      const meta = entries.get(p);
      return meta ? { ...meta } : null;
    },
    async readdir(p) {
      const kids = dirChildren.get(p);
      if (!kids) return null;
      const out = [];
      for (const k of kids) {
        const meta = entries.get(k);
        if (meta) out.push({ ...meta });
      }
      return out;
    },
    async getEntry(p) {
      const meta = entries.get(p);
      if (!meta) return null;
      if (meta.type === 'file') return { ...meta, content: bytes };
      return { ...meta };
    }
  };
}

async function loadNodeModule(params = {}) {
  if (params.nodeModule instanceof WebAssembly.Module) {
    return params.nodeModule;
  }
  if (cachedNodeModule) return cachedNodeModule;
  if (cachedNodePromise) return cachedNodePromise;

  cachedNodePromise = (async () => {
    const src = params.node;
    if (src instanceof ArrayBuffer || ArrayBuffer.isView(src)) {
      const mod = await WebAssembly.compile(src);
      const imports = WebAssembly.Module.imports(mod);
      if (!imports.every((imp) => imp.module === 'env')) return null;
      cachedNodeModule = mod;
      return cachedNodeModule;
    }
    return null;
  })();

  const mod = await cachedNodePromise;
  if (!mod) cachedNodePromise = null;
  return mod;
}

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

function isWasmBytes(bytes) {
  return bytes && bytes.length >= 8 &&
    bytes[0] === 0x00 && bytes[1] === 0x61 && bytes[2] === 0x73 && bytes[3] === 0x6d &&
    bytes[4] === 0x01 && bytes[5] === 0x00 && bytes[6] === 0x00 && bytes[7] === 0x00;
}

async function resolveExecutableForKwemuBrowser(fs, cwd, envMap, program, args) {
  let cur = await readBrowserExecutable(fs, cwd, envMap, program);
  if (!cur) return { program, args, isArm64: false, isWasm: false };
  let curArgs = [...args];
  for (let depth = 0; depth < 4; depth++) {
    if (isWasmBytes(cur.content)) {
      return { program: cur.path, args: curArgs, isArm64: false, isWasm: true, wasmBytes: cur.content };
    }
    if (isArm64ElfBytes(cur.content)) {
      return { program: cur.path, args: curArgs, isArm64: true, isWasm: false };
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
  if (isWasmBytes(cur.content)) {
    return { program: cur.path, args: curArgs, isArm64: false, isWasm: true, wasmBytes: cur.content };
  }
  return { program: cur.path, args: curArgs, isArm64: isArm64ElfBytes(cur.content), isWasm: false };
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
      : (typeof src === 'string' && src ? [src] : ['./kwemu.wasm', './dist/kwemu.wasm', './mohabbat/kwemu/zig-out/bin/kwemu.wasm']);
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
  childHost.parentTerminalHost = parentHost.terminalModeHost();
  childHost.userMounts = parentHost.userMounts;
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
        const bytesRead = parentHost.readStdinInto(childHost, ptr, len);
        if (bytesRead !== null) {
          childHost.enqueue(() => childHost.completeOp(ovPtr, opId, 0, 0, bytesRead));
        } else {
          const waiter = { ovPtr, opId, ptr, len, targetHost: childHost };
          parentHost.pendingStdinReads.push(waiter);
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

    var pipeInHandle = 0n;
    var pipeOutHandle = 0n;
    var pipeErrHandle = 0n;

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
          pipeInHandle = parentH;
        } else {
          const parentH = parentHost.allocHandle(wirePipeRead(pipe, false));
          const childW = wirePipeWrite(pipe, false);
          childHost.handles.set(BigInt(i), childW);
          closers.push(() => childW.close());
          pipeHandles.push(parentH);
          if (i === 1) pipeOutHandle = parentH;
          else if (i === 2) pipeErrHandle = parentH;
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
      parentHost.writeTTYOutput('stdout', bytes);
    },
    stderr: (bytes) => {
      parentHost.writeTTYOutput('stderr', bytes);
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

  const terminalHost = parentHost.terminalModeHost();
  const inheritsTerminal = [0n, 1n, 2n].some((handle) => {
    const type = childHost.getHandle(handle)?.type;
    return type === 'stdin' || type === 'stdout' || type === 'stderr';
  });
  const originalRawTtyMode = terminalHost.rawTtyMode;

  runEventLoop(childHost, childRun, (code) => {
    procEntry.exited = true;
    procEntry.exitCode = Number(code) || 0;
    if (inheritsTerminal) terminalHost.rawTtyMode = originalRawTtyMode;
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
  extraView.setBigUint64(16, typeof pipeInHandle === 'bigint' ? pipeInHandle : 0n, true);
  extraView.setBigUint64(24, typeof pipeOutHandle === 'bigint' ? pipeOutHandle : 0n, true);
  extraView.setBigUint64(32, typeof pipeErrHandle === 'bigint' ? pipeErrHandle : 0n, true);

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
function parseMhbtPoolToc(pool) {
  if (pool.length < 16) {
    throw new Error('MHBTPOOL header truncated');
  }
  const dec = new TextDecoder();
  const magic = dec.decode(pool.subarray(0, 8));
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

function decodeBase64Bytes(b64Bytes) {
  const str = new TextDecoder().decode(b64Bytes);
  if (typeof Buffer === 'function') {
    return new Uint8Array(Buffer.from(str, 'base64'));
  }
  const bin = atob(str);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

function decodeBase122h(data) {
  if (!data || data.length === 0) return new Uint8Array(0);
  const forbidden = [0x00, 0x0d, 0x3c];
  const out = new Uint8Array(data.length);
  let outLen = 0;
  let acc = 0;
  let bits = 0;

  const push7 = (v) => {
    acc = (acc << 7) | v;
    bits += 7;
    if (bits >= 8) {
      bits -= 8;
      out[outLen++] = (acc >> bits) & 0xff;
      acc &= (1 << bits) - 1;
    }
  };

  let i = 0;
  while (i < data.length) {
    const b0 = data[i];
    if (b0 < 0x80) {
      i++;
      push7(b0);
      continue;
    }
    if (i + 1 >= data.length) {
      throw new Error(`Truncated UTF-8 in Base122h at ${i}`);
    }
    const b1 = data[i + 1];
    if ((b0 & 0xe0) !== 0xc0 || (b1 & 0xc0) !== 0x80) {
      throw new Error(`Invalid UTF-8 in Base122h at ${i}`);
    }
    const cp = ((b0 & 0x1f) << 6) | (b1 & 0x3f);
    if (cp < 0x100 || cp >= 0x300) {
      throw new Error(`Invalid Base122h code point U+${cp.toString(16)} at ${i}`);
    }
    i += 2;
    const val = cp - 0x100;
    const k = val >> 7;
    const lo = val & 0x7f;
    if (k < 3) {
      push7(forbidden[k]);
      push7(lo);
    } else {
      if (i !== data.length) {
        throw new Error(`Trailing data after Base122h EOF sentinel at ${i}`);
      }
      push7(lo);
    }
  }
  return out.subarray(0, outLen);
}

async function unpackMohabbatNextBundle(bytes) {
  const len = bytes.length;
  if (len < 64) return null;
  const dec = new TextDecoder();
  if (dec.decode(bytes.subarray(len - 8, len)) !== 'MHBTTAIL') {
    return null;
  }
  if (dec.decode(bytes.subarray(len - 32, len - 24)) !== 'MHBTNODE') {
    throw new Error('Invalid mohabbat vegetable: missing MHBTNODE trailer');
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const poolOff = Number(view.getBigUint64(len - 24, true));
  const poolLen = Number(view.getBigUint64(len - 16, true));
  const zstdOff = Number(view.getBigUint64(len - 48, true));
  const zstdLen = Number(view.getBigUint64(len - 40, true));
  if (poolOff < 0 || poolLen <= 0 || poolOff + poolLen > len - 64) {
    throw new Error('Invalid mohabbat vegetable: pool bounds out of range');
  }
  if (zstdOff < 0 || zstdLen <= 0 || zstdOff + zstdLen > len - 64) {
    throw new Error('Invalid mohabbat vegetable: zstd.wasm bounds out of range');
  }

  const rawZstdSlice = bytes.subarray(zstdOff, zstdOff + zstdLen);
  const isRawWasm = rawZstdSlice.length >= 4 &&
    rawZstdSlice[0] === 0x00 && rawZstdSlice[1] === 0x61 &&
    rawZstdSlice[2] === 0x73 && rawZstdSlice[3] === 0x6d;
  const zstdWasm = isRawWasm ? rawZstdSlice : decodeBase64Bytes(rawZstdSlice);
  const { instance } = await WebAssembly.instantiate(zstdWasm, {
    env: { js_eval: () => {} }
  });
  const { memory, zstd_alloc, zstd_decompress } = instance.exports;
  if (!zstd_alloc || !zstd_decompress || !memory) {
    throw new Error('Vegetable zstd.wasm missing required exports');
  }

  const rawPoolSlice = bytes.subarray(poolOff, poolOff + poolLen);
  const isRawZstd = rawPoolSlice.length >= 4 &&
    rawPoolSlice[0] === 0x28 && rawPoolSlice[1] === 0xb5 &&
    rawPoolSlice[2] === 0x2f && rawPoolSlice[3] === 0xfd;
  const compressedPool = isRawZstd ? rawPoolSlice : decodeBase122h(rawPoolSlice);
  const inPtr = zstd_alloc(compressedPool.length);
  if (!inPtr) {
    throw new Error('Vegetable zstd_alloc failed');
  }
  new Uint8Array(memory.buffer, inPtr >>> 0, compressedPool.length).set(compressedPool);

  const packed = zstd_decompress(inPtr, compressedPool.length);
  if (packed === 0n) {
    throw new Error('Vegetable pool zstd decompression failed');
  }
  const outPtr = Number(packed & 0xFFFFFFFFn);
  const outLen = Number(packed >> 32n);
  const pool = new Uint8Array(memory.buffer, outPtr, outLen);
  const entries = parseMhbtPoolToc(pool);

  const brainSlice = entries.get('brain.wasm');
  if (!brainSlice) {
    throw new Error('MHBTPOOL missing brain.wasm');
  }
  const outBuf = new ArrayBuffer(brainSlice.length);
  new Uint8Array(outBuf).set(brainSlice);

  let kwemuBuf = null;
  const kwemuSlice = entries.get('ddlj.wasm') || entries.get('kwemu.wasm');
  if (kwemuSlice && kwemuSlice.length > 0) {
    kwemuBuf = new ArrayBuffer(kwemuSlice.length);
    new Uint8Array(kwemuBuf).set(kwemuSlice);
  }
  let nodeBuf = null;
  const nodeSlice = entries.get('node.wasm') || kwemuSlice;
  if (nodeSlice && nodeSlice.length > 0) {
    nodeBuf = new ArrayBuffer(nodeSlice.length);
    new Uint8Array(nodeBuf).set(nodeSlice);
  }
  return { brain: outBuf, kwemu: kwemuBuf, node: nodeBuf };
}

async function unpackVegetableBundle(buffer) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  const nextBundle = await unpackMohabbatNextBundle(bytes);
  if (nextBundle) return nextBundle;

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
  const kwemuOff = parseVar([
    /KWEMU_OFF\s*=\s*["']?([0-9]+)/,
    /set\s+"KWEMU_OFF=([0-9]+)/
  ]);
  const kwemuLen = parseVar([
    /KWEMU_LEN\s*=\s*["']?([0-9]+)/,
    /set\s+"KWEMU_LEN=([0-9]+)/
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

  const hasKwemu = kwemuOff !== null && kwemuLen !== null && kwemuLen > 0;
  const uncompressedLen = hasKwemu
    ? Math.max(pldOff + pldLen, kwemuOff + kwemuLen)
    : (pldOff + pldLen);
  const packed = brot_decompress(inPtr, compressedPool.length, uncompressedLen);
  if (packed === 0n) {
    throw new Error('Vegetable pool decompression failed');
  }

  const outPtr = Number(packed & 0xFFFFFFFFn);
  const brainWasm = new Uint8Array(memory.buffer, outPtr + pldOff, pldLen);

  // Return isolated ArrayBuffer copies of the payload WASM and optional embedded kwemu.wasm
  const outBuf = new ArrayBuffer(pldLen);
  new Uint8Array(outBuf).set(brainWasm);

  let kwemuBuf = null;
  if (hasKwemu) {
    const kwemuSlice = new Uint8Array(memory.buffer, outPtr + kwemuOff, kwemuLen);
    kwemuBuf = new ArrayBuffer(kwemuLen);
    new Uint8Array(kwemuBuf).set(kwemuSlice);
  }
  return { brain: outBuf, kwemu: kwemuBuf };
}

async function unpackVegetable(buffer) {
  const { brain } = await unpackVegetableBundle(buffer);
  return brain;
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
    if (!trimmed) return ['./kabibi.sh', './dist/kabibi.sh'];
    const normalized = trimmed.startsWith('./') || trimmed.startsWith('../') || trimmed.startsWith('/') || /^[a-z]+:\/\//i.test(trimmed)
      ? trimmed
      : `./${trimmed}`;
    const relativeName = normalized.replace(/^\.\//, '');
    if (!relativeName.startsWith('dist/') && !normalized.startsWith('/') && !/^[a-z]+:\/\//i.test(normalized)) {
      return [normalized, `./dist/${relativeName}`];
    }
    return [normalized];
  }
  if (target !== null && typeof target !== 'undefined') {
    return [target];
  }
  return ['./kabibi.sh', './dist/kabibi.sh'];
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

async function loadVegetable(candidates = ['./kabibi.sh', './dist/kabibi.sh'], options = {}) {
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
    const { env, virtualNet } = makeBrowserImports(hostState, fs, params);
    return {
      hostState,
      fs,
      env,
      virtualNet,
      resolvePath: (target) => resolvePath(hostState.cwd, target),
      marshalStat,
      writeOverlapped: (ovPtr, code, cont, ext) => hostState.writeOverlapped(ovPtr, code, cont, ext)
    };
  }

  // Production Mode: Initialize storage
  await fs.init();
  await fs.seed(params.initialFiles || []);

  // Mount any startup ZIPs and/or manifest-selected toolchains before guest boot
  if (Array.isArray(params.mounts)) {
    for (const m of params.mounts) {
      if (!m) continue;
      if (m instanceof ZipMount || (typeof m.covers === 'function' && typeof m.readdir === 'function')) {
        fs.addMount(m);
        continue;
      }
      await mountZipIntoFS(fs, m.mountPoint || '/', m.source ?? m.url, {
        fetch: params.fetch,
        caches: params.caches,
        corsProxy: params.corsProxy,
        cacheName: params.cacheName,
        onProgress: params.onMountProgress,
        ...m
      });
    }
  }
  let toolchainsSettled = true;
  let currentToolchain = null;
  const toolchainListeners = new Set();
  const notifyToolchainChange = (name) => {
    currentToolchain = name || null;
    for (const listener of toolchainListeners) {
      try {
        listener(currentToolchain);
      } catch (_) {}
    }
  };
  if (Array.isArray(params.shallowMounts) && params.shallowMounts.length > 0) {
    const eagerSet = new Set();
    if (Array.isArray(params.toolchains)) {
      const stack = params.toolchains.slice();
      while (stack.length > 0) {
        const raw = stack.pop();
        const norm = raw === 'c' ? 'crt-musl' : raw === 'golang' ? 'go' : raw;
        if (eagerSet.has(norm)) continue;
        eagerSet.add(norm);
        const def = BUILTIN_TOOLCHAINS[norm];
        if (def && Array.isArray(def.depends)) {
          for (const d of def.depends) stack.push(d);
        }
      }
    }
    const baseUrl = params.toolchainBaseUrl || DEFAULT_TOOLCHAIN_BASE_URL;
    const shallowByTc = new Map();
    const loadedByTc = new Map();
    const loadingByTc = new Map();
    const activeLoading = new Set();
    const rootPrefixesByTc = {
      'crt-musl': ['/usr/include', '/usr/lib/gcc', '/usr/libexec/gcc', '/lib/ld-musl-'],
      python: ['/usr/lib/python', '/usr/include/python'],
    };

    const normalizeTc = (name) => {
      if (name === 'c') return 'crt-musl';
      if (name === 'golang') return 'go';
      return name;
    };

    const ensureShallowToolchainLoaded = (tcName) => {
      if (loadedByTc.has(tcName)) return Promise.resolve(loadedByTc.get(tcName));
      if (loadingByTc.has(tcName)) return loadingByTc.get(tcName);

      const p = (async () => {
        const tc = BUILTIN_TOOLCHAINS[tcName];
        if (!tc) return null;
        if (Array.isArray(tc.depends)) {
          for (const dep of tc.depends) {
            if (shallowByTc.has(dep) && !loadedByTc.has(dep)) {
              await ensureShallowToolchainLoaded(dep);
            }
          }
        }
        activeLoading.add(tcName);
        notifyToolchainChange(tcName);
        try {
          const { bytes, fromCache } = await fetchZipBytes(normalizeBaseUrl(baseUrl) + tc.file, {
            fetch: params.fetch,
            caches: params.caches,
            corsProxy: params.corsProxy,
            cacheName: params.cacheName,
            onProgress: params.onMountProgress
          });
          const res = mountZipBytesIntoFS(fs, tc.mountPoint, bytes, {
            name: `${tcName}:${tc.file}`,
            binDirs: tc.binDirs || [],
            env: tc.env || {}
          }, fromCache);
          loadedByTc.set(tcName, res.mount);
          const sm = shallowByTc.get(tcName);
          if (sm && sm.id) fs.removeMount(sm.id);
          return res.mount;
        } finally {
          activeLoading.delete(tcName);
          const next = activeLoading.values().next().value || null;
          notifyToolchainChange(next);
          loadingByTc.delete(tcName);
        }
      })();
      loadingByTc.set(tcName, p);
      return p;
    };

    for (const sm of params.shallowMounts) {
      if (!sm || typeof sm.toolchain !== 'string') continue;
      const tcName = normalizeTc(sm.toolchain);
      if (eagerSet.has(tcName) || eagerSet.has(sm.toolchain)) continue;
      const tcDef = BUILTIN_TOOLCHAINS[tcName];
      if (!tcDef) continue;
      const shallowMount = new ShallowToolchainMount(tcName, sm.mountPath || tcDef.mountPoint, sm.entries, {
        binDirs: tcDef.binDirs || [],
        env: tcDef.env || {},
        rootPrefixes: rootPrefixesByTc[tcName] || [],
        ensureLoaded: () => ensureShallowToolchainLoaded(tcName)
      });
      fs.addMount(shallowMount);
      shallowByTc.set(tcName, shallowMount);
    }
  }
  let toolchainsReady = Promise.resolve({ mounted: [], errors: [] });
  if (Array.isArray(params.toolchains) && params.toolchains.length > 0) {
    const baseUrl = params.toolchainBaseUrl || DEFAULT_TOOLCHAIN_BASE_URL;
    const mountPromise = mountToolchains(fs, params.toolchains, baseUrl, {
      fetch: params.fetch,
      caches: params.caches,
      corsProxy: params.corsProxy,
      cacheName: params.cacheName,
      onProgress: params.onMountProgress,
      onToolchainChange: notifyToolchainChange
    }, Boolean(params.strictToolchains));
    if (params.strictToolchains) {
      const result = await mountPromise;
      notifyToolchainChange(null);
      toolchainsReady = Promise.resolve(result);
    } else {
      toolchainsSettled = false;
      toolchainsReady = mountPromise.then((result) => {
        for (const { name, error } of result.errors) {
          console.warn(`[washmhost] failed to mount toolchain "${name}":`, error);
        }
        notifyToolchainChange(null);
        toolchainsSettled = true;
        return result;
      }).catch((error) => {
        console.warn('[washmhost] failed to mount toolchains:', error);
        notifyToolchainChange(null);
        toolchainsSettled = true;
        return { mounted: [], errors: [{ name: '*', error }] };
      });
    }
  }

  // Fetch / load WASM binary or Vegetable
  let loadedWasmURL = '';
  let embeddedKwemu = null;
  let embeddedNode = null;
  let wasmTarget = null;
  if (params.wasm instanceof WebAssembly.Module) {
    wasmTarget = params.wasm;
  } else {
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
      // Unpack payload WASM (brain) and optional embedded kwemu.wasm / node.wasm directly from the vegetable
      const bundle = await unpackVegetableBundle(wasmBinary);
      wasmBinary = bundle.brain;
      embeddedKwemu = bundle.kwemu;
      embeddedNode = bundle.node || null;
    }
    wasmTarget = wasmBinary;
  }

  let effectiveParams = (!params.kwemu && embeddedKwemu)
    ? { ...params, kwemu: embeddedKwemu }
    : params;
  if (!effectiveParams.node && embeddedNode) {
    effectiveParams = { ...effectiveParams, node: embeddedNode };
  }
  if (effectiveParams.node && (effectiveParams.node instanceof ArrayBuffer || ArrayBuffer.isView(effectiveParams.node))) {
    fs.addMount(createBuiltinNodeMount(effectiveParams.node));
  }
  const { env, virtualNet } = makeBrowserImports(hostState, fs, effectiveParams);
  const instantiated = await WebAssembly.instantiate(wasmTarget, { env });
  const instance = wasmTarget instanceof WebAssembly.Module ? instantiated : instantiated.instance;

  hostState.memory = instance.exports.memory;

  const runFunc = instance.exports.run || instance.exports._start;
  if (!runFunc) {
    throw new Error('WASM module missing "run" or "_start" export');
  }

  const controller = {
    pushStdin: (data) => hostState.pushStdin(data),
    hasConsumedStdin: () => Boolean(hostState.stdinConsumed),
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
    mountZip: (mountPoint, source, opts = {}) => mountZipIntoFS(fs, mountPoint, source, {
      fetch: params.fetch,
      caches: params.caches,
      corsProxy: params.corsProxy,
      cacheName: params.cacheName,
      ...opts
    }),
    unmount: (mountPointOrId) => fs.removeMount(mountPointOrId),
    mountToolchain: (name, baseUrl = params.toolchainBaseUrl || DEFAULT_TOOLCHAIN_BASE_URL, opts = {}) => mountToolchain(fs, name, baseUrl, {
      fetch: params.fetch,
      caches: params.caches,
      corsProxy: params.corsProxy,
      cacheName: params.cacheName,
      ...opts
    }),
    listMounts: () => fs.listMounts(),
    toolchainsReady,
    isToolchainsReady: () => toolchainsSettled,
    getCurrentToolchain: () => currentToolchain,
    onToolchainChange: (listener) => {
      if (typeof listener !== 'function') return () => {};
      toolchainListeners.add(listener);
      return () => {
        toolchainListeners.delete(listener);
      };
    },
    getLoadedWasmURL: () => loadedWasmURL,
    terminate: (exitCode = 0) => {
      hostState.forcedExitCode = exitCode;
      virtualNet.close();
      hostState.wakeScheduler();
    }
  };
  activeHost = controller;

  // Trigger initial resize signals to notify TUI (27 = Go wasip1 SIGWINCH, 28 = Unix/Rust SIGWINCH)
  hostState.triggerSignal(27);
  hostState.triggerSignal(28);

  // Launch cooperative scheduler in background
  runEventLoop(hostState, runFunc, (code) => {
    virtualNet.close();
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
    createBrowserFilesystem,
    ZipMount,
    fetchZipBytes,
    mountZipIntoFS,
    mountToolchain,
    mountToolchains,
    BUILTIN_TOOLCHAINS,
    DEFAULT_TOOLCHAIN_BASE_URL,
    DEFAULT_TOOLCHAIN_CACHE_NAME,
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
    wasiEADDRINUSE,
    wasiEADDRNOTAVAIL,
    wasiECONNABORTED,
    wasiECONNREFUSED,
    wasiEHOSTUNREACH,
    mapErrno,
    unpackVegetable,
    unpackVegetableBundle,
    makeBrowserImports,
    createMitmIdentity,
    runEventLoop,
    takeEvalOverflow: () => {
      const result = evalOverflow;
      evalOverflow = '';
      return result;
    }
  };
})();
