import fs from 'node:fs';
import net from 'node:net';
import dgram from 'node:dgram';
import dns from 'node:dns';
import tls from 'node:tls';
import child_process from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { PassThrough } from 'node:stream';
import crypto from 'node:crypto';
import { createRequire } from 'node:module';
import process from 'node:process';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';

const L = (...args) => process.env.MOHABBAT_VERBOSE === '1' && console.error(...args);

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

class UserMountServer {
  constructor(mountPath, readonly) {
    this.mountPath = mountPath;
    this.readonly = !!readonly;
    this.closed = false;
    this.nextReqId = 1n;
    this.reqQueue = [];
    this.waiters = [];
    this.pending = new Map();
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
    const payload = payloadBytes ? Buffer.from(payloadBytes) : Buffer.alloc(0);
    const frame = Buffer.alloc(MOUNT_REQ_HDR_SIZE + payload.length);
    frame.writeBigUInt64LE(BigInt(reqId), 0);
    frame.writeBigUInt64LE(BigInt(fid), 8);
    frame.writeBigUInt64LE(BigInt(offset), 16);
    frame.writeUInt32LE(flags >>> 0, 24);
    frame.writeUInt32LE(maxLen >>> 0, 28);
    frame.writeUInt32LE(payload.length >>> 0, 32);
    frame.writeUInt8(op & 0xff, 36);
    if (payload.length > 0) payload.copy(frame, MOUNT_REQ_HDR_SIZE);
    return frame;
  }

  sendClose(fid) {
    if (this.closed) return;
    const reqId = this.nextReqId++;
    this.reqQueue.push(this.buildFrame(reqId, MOUNT_OP_CLOSE, 0, fid, 0n, 0, null));
    this.pumpWaiters();
  }

  submitRequest(callerHs, op, flags, fid, offset, maxLen, payloadBytes, kind, ovPtr, outPtr, outLen, openHandle, isPositional) {
    const ptr = Number(ovPtr) >>> 0;
    if (this.closed) {
      writeOverlapped(callerHs.view, ptr, wasiENOENT, 0, 0);
      return;
    }
    if (this.readonly && isUserMountWriteOp(op)) {
      writeOverlapped(callerHs.view, ptr, wasiEROFS, 0, 0);
      return;
    }
    const reqId = this.nextReqId++;
    const opId = callerHs.registerOp(ptr);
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
    callerHs.setOpCanceler(ptr, opId, () => {
      this.pending.delete(reqId);
    });
    this.reqQueue.push(this.buildFrame(reqId, op, flags, fid, offset, maxLen, payloadBytes));
    this.pumpWaiters();
  }

  readAsync(serverHs, ovPtr, bufPtr, bufLen) {
    const ptr = Number(ovPtr) >>> 0;
    if (this.closed) {
      writeOverlapped(serverHs.view, ptr, wasiECANCELED, 0, 0);
      return;
    }
    const opId = serverHs.registerOp(ptr);
    const waiter = {
      hs: serverHs,
      ovPtr: ptr,
      opId,
      bufPtr: Number(bufPtr) >>> 0,
      bufLen: Number(bufLen) >>> 0
    };
    serverHs.setOpCanceler(ptr, opId, () => {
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
    const payload = buf.subarray(MOUNT_REP_HDR_SIZE, MOUNT_REP_HDR_SIZE + payloadLen);

    const p = this.pending.get(reqId);
    if (!p) return 0; // Unknown or canceled reqId: ignore late reply.
    this.pending.delete(reqId);

    const payloadCopy = Buffer.from(payload);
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
          const kind = payloadCopy.length >= 4 ? payloadCopy.readUInt32LE(0) : STAT_KIND_FILE;
          const gh = kind === STAT_KIND_DIR
            ? p.hs.allocHandle({ type: 'user_dir', server: this, fid: aux, offset: 0n })
            : p.hs.allocHandle({ type: 'user_file', server: this, fid: aux, offset: 0n });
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

let cachedRootCerts = null;
function getRootCerts() {
  if (cachedRootCerts) return cachedRootCerts;
  cachedRootCerts = tls.rootCertificates.map(pem => {
    try { return new crypto.X509Certificate(pem); }
    catch (e) { return null; }
  }).filter(c => c !== null);
  return cachedRootCerts;
}

// ─────────────────────────────────────────────────────────────────────────────
// WASI (wasip1) errno mapping.
// Our ABI mandates that all system handlers return these values to the guest.
// These differ significantly from Linux/Darwin host errnos.
// ─────────────────────────────────────────────────────────────────────────────
const wasiSuccess      = 0;
const wasiE2BIG        = 1;
const wasiEACCES       = 2;
const wasiEADDRINUSE   = 3;
const wasiEADDRNOTAVAIL = 4;
const wasiEAFNOSUPPORT = 5;
const wasiEAGAIN       = 6;
const wasiEALREADY     = 7;
const wasiEBADF        = 8;
const wasiEBADMSG      = 9;
const wasiEBUSY        = 10;
const wasiECANCELED    = 11;
const wasiECHILD       = 12;
const wasiECONNABORTED = 13;
const wasiECONNREFUSED = 14;
const wasiECONNRESET   = 15;
const wasiEDEADLK      = 16;
const wasiEDESTADDRREQ = 17;
const wasiEDOM         = 18;
const wasiEDQUOT       = 19;
const wasiEEXIST       = 20;
const wasiEFAULT       = 21;
const wasiEFBIG        = 22;
const wasiEHOSTUNREACH = 23;
const wasiEIDRM        = 24;
const wasiEILSEQ       = 25;
const wasiEINPROGRESS  = 26;
const wasiEINTR        = 27;
const wasiEINVAL       = 28;
const wasiEIO          = 29;
const wasiEISCONN      = 30;
const wasiEISDIR       = 31;
const wasiELOOP        = 32;
const wasiEMFILE       = 33;
const wasiEMLINK       = 34;
const wasiEMSGSIZE     = 35;
const wasiEMULTIHOP    = 36;
const wasiENAMETOOLONG = 37;
const wasiENETDOWN     = 38;
const wasiENETRESET    = 39;
const wasiENETUNREACH  = 40;
const wasiENFILE       = 41;
const wasiENOBUFS      = 42;
const wasiENODEV       = 43;
const wasiENOENT       = 44;
const wasiENOEXEC      = 45;
const wasiENOLCK       = 46;
const wasiENOLINK      = 47;
const wasiENOMEM       = 48;
const wasiENOMSG       = 49;
const wasiENOPROTOOPT  = 50;
const wasiENOSPC       = 51;
const wasiENOSYS       = 52;
const wasiENOTCONN     = 53;
const wasiENOTDIR      = 54;
const wasiENOTEMPTY    = 55;
const wasiENOTRECOVERABLE = 56;
const wasiENOTSOCK     = 57;
const wasiENOTSUP      = 58;
const wasiENOTTY       = 59;
const wasiENXIO        = 60;
const wasiEOVERFLOW    = 61;
const wasiEOWNERDEAD   = 62;
const wasiEPERM        = 63;
const wasiEPIPE        = 64;
const wasiEPROTO       = 65;
const wasiEPROTONOSUPPORT = 66;
const wasiEPROTOTYPE   = 67;
const wasiERANGE       = 68;
const wasiEROFS        = 69;
const wasiESPIPE       = 70;
const wasiESRCH        = 71;
const wasiESTALE       = 72;
const wasiETIMEDOUT    = 73;
const wasiETXTBSY      = 74;
const wasiEXDEV        = 75;
const wasiENOTCAPABLE  = 76;

export function mapErrno(e) {
  if (!e) return wasiSuccess;
  switch (e.code) {
    case 'EADDRNOTAVAIL': return wasiEADDRNOTAVAIL;
    case 'EAFNOSUPPORT': return wasiEAFNOSUPPORT;
    case 'EALREADY': return wasiEALREADY;
    case 'ENOENT':    return wasiENOENT;
    case 'EIO':       return wasiEIO;
    case 'ENXIO':     return wasiENXIO;
    case 'EBADF':     return wasiEBADF;
    case 'EAGAIN':    return wasiEAGAIN;
    case 'EACCES':    return wasiEACCES;
    case 'EFAULT':    return wasiEFAULT;
    case 'EEXIST':    return wasiEEXIST;
    case 'ECONNABORTED': return wasiECONNABORTED;
    case 'ECONNRESET': return wasiECONNRESET;
    case 'EFBIG':     return wasiEFBIG;
    case 'EXDEV':     return wasiEXDEV;
    case 'ENODEV':    return wasiENODEV;
    case 'ENOTDIR':   return wasiENOTDIR;
    case 'EISDIR':    return wasiEISDIR;
    case 'EPERM':     return wasiEPERM;
    case 'EINVAL':    return wasiEINVAL;
    case 'EMFILE':    return wasiEMFILE;
    case 'ELOOP':     return wasiELOOP;
    case 'EMLINK':    return wasiEMLINK;
    case 'ENAMETOOLONG': return wasiENAMETOOLONG;
    case 'ENFILE':    return wasiENFILE;
    case 'ENOSYS':    return wasiENOSYS;
    case 'ETIMEDOUT': return wasiETIMEDOUT;
    case 'EROFS':     return wasiEROFS;
    case 'ESPIPE':    return wasiESPIPE;
    case 'ENOTSUP':
    case 'EOPNOTSUPP': return wasiENOTSUP;
    case 'EPIPE':     return wasiEPIPE;
    case 'ERANGE':    return wasiERANGE;
    case 'ENOTEMPTY': return wasiENOTEMPTY;
    case 'ECONNREFUSED': return wasiECONNREFUSED;
    case 'EADDRINUSE': return wasiEADDRINUSE;
    default:
      return wasiEIO;
  }
}

function canonicalGuestEnvKey(key) {
  if (process.platform === 'win32') {
    const upper = key.toUpperCase();
    if (upper === 'PATH' || upper === 'PATHEXT') return upper;
  }
  return key;
}

function lookupGuestEnvValue(env, key) {
  if (Object.hasOwn(env, key)) return [env[key], true];
  const lowerKey = key.toLowerCase();
  for (const [candidate, value] of Object.entries(env)) {
    if (candidate.toLowerCase() === lowerKey) return [value, true];
  }
  return ['', false];
}

function expandWindowsGuestEnv(value, env) {
  for (let iteration = 0; iteration < 8; iteration++) {
    let changed = false;
    value = value.replace(/%([^%]+)%/g, (match, name) => {
      const [replacement, found] = lookupGuestEnvValue(env, name);
      if (!found) return match;
      changed = true;
      return replacement;
    });
    if (!changed) break;
  }
  return value;
}

function guestEnvForWasm(env) {
  const values = Object.create(null);
  const ordered = [];
  for (const [rawKey, rawValue] of Object.entries(env)) {
    const key = canonicalGuestEnvKey(rawKey);
    if (!Object.hasOwn(values, key)) ordered.push(key);
    values[key] = String(rawValue);
  }

  for (let iteration = 0; iteration < 8; iteration++) {
    let changed = false;
    for (const key of ordered) {
      const expanded = expandWindowsGuestEnv(values[key], values);
      if (expanded !== values[key]) {
        values[key] = expanded;
        changed = true;
      }
    }
    if (!changed) break;
  }

  return ordered
    .filter(key => key.toUpperCase() !== 'PWD' && key.toUpperCase() !== 'OLDPWD')
    .map(key => `${key}=${values[key]}`);
}

function guestRuntimeEnvForWasm(env) {
  const result = Object.create(null);
  for (const variable of guestEnvForWasm(env)) {
    const separator = variable.indexOf('=');
    const key = variable.slice(0, separator);
    result[key] = variable.slice(separator + 1);
  }
  return result;
}

function createPtyAddonLoader(addon) {
  return () => {
    if (!addon || typeof addon.spawn !== 'function') {
      throw new Error(`PTY addon is unavailable for ${process.platform}-${process.arch}`);
    }
    return addon;
  };
}

function mapPtyError(code) {
  if (code === 0) return wasiSuccess;
  if (code === 22) return wasiEINVAL;
  if (process.platform === 'win32') {
    switch (code) {
      case 2:
      case 3: return wasiENOENT;
      case 5: return wasiEACCES;
      case 8:
      case 14: return wasiENOMEM;
      case 87: return wasiEINVAL;
      case 206: return wasiENAMETOOLONG;
      default: return wasiEIO;
    }
  }
  const errno = os.constants.errno;
  const name = Object.keys(errno).find(key => errno[key] === code);
  return name ? mapErrno({ code: name }) : wasiEIO;
}

async function resolvePtyProgram(program, env, cwd) {
  const searchPath = env.PATH ?? '/usr/bin:/bin';
  const candidates = program.includes('/')
    ? [path.resolve(cwd, program)]
    : searchPath.split(path.delimiter).map(entry => path.resolve(cwd, entry || '.', program));
  let denied = false;
  for (const candidate of candidates) {
    try {
      await fs.promises.access(candidate, fs.constants.X_OK);
      return candidate;
    } catch (error) {
      if (error.code === 'EACCES') denied = true;
      else if (error.code !== 'ENOENT' && error.code !== 'ENOTDIR') throw error;
    }
  }
  const error = new Error(`cannot find executable: ${program}`);
  error.code = denied ? 'EACCES' : 'ENOENT';
  throw error;
}

// ─────────────────────────────────────────────────────────────────────────────
// Path translation — only reverse the canonical guest-root encoding.
// The guest uses /C:/... while the host OS expects C:/... . Native host paths
// are left alone and temp/user/cwd paths are never rewritten.
// ─────────────────────────────────────────────────────────────────────────────
function translatePath(p, cwd = null) {
  if (typeof p !== 'string' || p.length === 0) return p;
  if (process.platform === 'win32') {
    const upper = p.toUpperCase();
    if (p === '/dev/null' || upper === 'NUL' || upper === '\\\\.\\NUL') return '\\\\.\\NUL';
    if (upper === 'CONIN$' || upper === '\\\\.\\CONIN$') return '\\\\.\\CONIN$';
    if (upper === 'CONOUT$' || upper === '\\\\.\\CONOUT$') return '\\\\.\\CONOUT$';
    if (p === '/') return path.win32.normalize(cwd || process.cwd());
    const guestDrivePath = p.replace(/^\/([A-Za-z]:\/)/, '$1');
    const nativePath = guestDrivePath.replace(/\//g, '\\');
    if (cwd && !path.win32.isAbsolute(nativePath)) {
      return path.win32.resolve(cwd, nativePath);
    }
    return path.win32.normalize(nativePath);
  }
  const normalized = path.posix.normalize(p.replace(/\\/g, '/'));
  if (cwd && !path.posix.isAbsolute(normalized)) {
    return path.posix.resolve(cwd, normalized);
  }
  return path.posix.normalize(normalized);
}

// ─────────────────────────────────────────────────────────────────────────────
// AbiStat marshalling (112 bytes, little-endian)
// Layout mirrors marshalAbiStat / createAbiStat in env_fs.go
// ─────────────────────────────────────────────────────────────────────────────
const STAT_KIND_UNKNOWN = 0;
const STAT_KIND_FILE    = 1;
const STAT_KIND_DIR     = 2;
const STAT_KIND_SYMLINK = 3;
const STAT_KIND_CHAR    = 4;
const STAT_KIND_BLOCK   = 5;
const STAT_KIND_FIFO    = 6;
const STAT_KIND_SOCKET  = 7;

const STAT_VALID_UID       = 1n << 0n;
const STAT_VALID_GID       = 1n << 1n;
const STAT_VALID_ATIME     = 1n << 2n;
const STAT_VALID_MTIME     = 1n << 3n;
const STAT_VALID_CTIME     = 1n << 4n;
const STAT_VALID_BIRTHTIME = 1n << 5n;
const STAT_VALID_NLINK     = 1n << 6n;
const STAT_VALID_INODE     = 1n << 7n;
const STAT_VALID_DEV       = 1n << 8n;
const STAT_VALID_RDEV      = 1n << 9n;
const STAT_VALID_BLKSIZE   = 1n << 10n;
const STAT_VALID_BLOCKS    = 1n << 11n;

function isWindowsExecutableHostFile(hostPath) {
  if (!hostPath) return false;
  const ext = path.extname(hostPath).toLowerCase();
  if (ext === '.sh') return true;
  if (ext) {
    const pathext = process.env.PATHEXT || '.COM;.EXE;.BAT;.CMD';
    for (const item of pathext.split(';')) {
      if (item.trim().toLowerCase() === ext) return true;
    }
  }
  return false;
}

function normalizeModeOverrideKey(hostPath) {
  const cleaned = path.resolve(hostPath);
  return process.platform === 'win32' ? cleaned.toLowerCase() : cleaned;
}

export function marshalStat(st, hostPath = '', modeOverride = undefined) {
  let kind = STAT_KIND_UNKNOWN;
  if (st.isFile())               kind = STAT_KIND_FILE;
  else if (st.isDirectory())     kind = STAT_KIND_DIR;
  else if (st.isSymbolicLink()) kind = STAT_KIND_SYMLINK;
  else if (st.isCharacterDevice()) kind = STAT_KIND_CHAR;
  else if (st.isBlockDevice())  kind = STAT_KIND_BLOCK;
  else if (st.isFIFO())         kind = STAT_KIND_FIFO;
  else if (st.isSocket())       kind = STAT_KIND_SOCKET;

  let mode = Number(st.mode & 0xffffffffn);
  if (process.platform === 'win32') {
    if (hostPath) {
      if (kind === STAT_KIND_DIR) {
        mode = 0o040000 | 0o755;
      } else if (kind === STAT_KIND_SYMLINK) {
        mode = 0o120000 | 0o777;
      } else if (kind === STAT_KIND_FILE) {
        const readonly = (mode & 0o200) === 0;
        const exec = isWindowsExecutableHostFile(hostPath);
        const perm = readonly ? (exec ? 0o555 : 0o444) : (exec ? 0o755 : 0o644);
        mode = 0o100000 | perm;
      }
    } else if (kind === STAT_KIND_DIR) {
      mode |= 0o111;
    }
    if (modeOverride !== undefined) {
      mode = (mode & ~0o7777) | (Number(modeOverride) & 0o7777);
    }
  }
  const size = st.size;
  const blksize = st.blksize > 0n ? st.blksize : 4096n;
  const blocks = st.blocks > 0n || size === 0n ? st.blocks : (size + 511n) / 512n;
  let validMask = STAT_VALID_ATIME | STAT_VALID_MTIME | STAT_VALID_CTIME |
    STAT_VALID_BIRTHTIME | STAT_VALID_NLINK | STAT_VALID_INODE | STAT_VALID_DEV |
    STAT_VALID_RDEV | STAT_VALID_BLKSIZE | STAT_VALID_BLOCKS;
  if (process.platform !== 'win32') validMask |= STAT_VALID_UID | STAT_VALID_GID;
  const buf = Buffer.alloc(112);
  buf.writeUInt32LE(kind, 0);
  buf.writeUInt32LE(mode, 4);
  buf.writeUInt32LE(Number(st.uid & 0xffffffffn), 8);
  buf.writeUInt32LE(Number(st.gid & 0xffffffffn), 12);
  buf.writeBigUInt64LE(size, 16);
  buf.writeBigInt64LE(st.mtimeNs, 24);
  buf.writeBigInt64LE(st.atimeNs, 32);
  buf.writeBigInt64LE(st.ctimeNs, 40);
  buf.writeBigInt64LE(st.birthtimeNs, 48);
  buf.writeBigUInt64LE(st.nlink, 56);
  buf.writeBigUInt64LE(st.ino, 64);
  buf.writeBigUInt64LE(st.dev, 72);
  buf.writeBigUInt64LE(st.rdev, 80);
  buf.writeBigInt64LE(blksize, 88);
  buf.writeBigInt64LE(blocks, 96);
  buf.writeBigUInt64LE(validMask, 104);
  return buf;
}

// ─────────────────────────────────────────────────────────────────────────────
// Overlapped result write — mirrors writeOverlapped in env_utils.go
// Layout: u32 FLAG_COMPLETED | u32 errorCode | u64 continued | u64 resultExt
// ─────────────────────────────────────────────────────────────────────────────
function writeOverlapped(view, ovPtr, errorCode, continued, resultExt) {
  view.setUint32(ovPtr,      FLAG_COMPLETED, true);
  view.setUint32(ovPtr + 4,  errorCode,      true);
  view.setBigUint64(ovPtr + 8,  BigInt(continued), true);
  view.setBigUint64(ovPtr + 16, BigInt(resultExt), true);
}

function writeOverlappedExtended(view, ovPtr, errorCode, continued, resultExt, childHandle, ptyHandle) {
  writeOverlapped(view, ovPtr, errorCode, continued, resultExt);
  view.setBigUint64(ovPtr + 24, BigInt(childHandle), true);
  view.setBigUint64(ovPtr + 32, BigInt(ptyHandle), true);
  view.setBigUint64(ovPtr + 40, 0n, true);
  view.setBigUint64(ovPtr + 48, 0n, true);
  view.setBigUint64(ovPtr + 56, 0n, true);
}

// ─────────────────────────────────────────────────────────────────────────────
// HostState  — owns handles, pending-op tracking, signal delivery
// ─────────────────────────────────────────────────────────────────────────────
class HostState {
  constructor(options = {}) {
    this.memory     = null;   // set after instantiation
    this.instance   = null;   // set after instantiation
    this.jitMods    = new Map();
    this.handles    = new Map();
    this.nextHandle = 3n;
    this.stdin = options.stdin || process.stdin;
    this.stdout = options.stdout || process.stdout;
    this.stderr = options.stderr || process.stderr;
    this.cwd = path.resolve(options.cwd || process.cwd());
    this.env = { ...(options.env || process.env) };
    this.mounts = options.mounts || null;
    this.userMounts = options.userMounts || [];
    this.kwemuWasm = options.kwemuWasm || null;
    this.nodeWasm = options.nodeWasm || null;
    this.cachedNodeModulePromise = options.cachedNodeModulePromise || null;
    this.brotWasm = options.brotWasm || null;
    const before = BigInt(Date.now()) * 1_000_000n;
    const monotonic = process.hrtime.bigint();
    const after = BigInt(Date.now()) * 1_000_000n;
    this.timeOriginNs = (before + after) / 2n - monotonic;
    this.terminalSize = {
      cols: Number(options.terminalSize && options.terminalSize.cols) || this.stdout.columns || 80,
      rows: Number(options.terminalSize && options.terminalSize.rows) || this.stdout.rows || 24
    };
    this.terminalHandles = new Set(options.terminalHandles || []);
    this.handles.set(0n, { type: 'stdio', stream: this.stdin, fd: 0 });
    this.handles.set(1n, { type: 'stdio', stream: this.stdout, fd: 1 });
    this.handles.set(2n, { type: 'stdio', stream: this.stderr, fd: 2 });

    // Pending-op tracking (mirrors outstandingOps / activeOps)
    this.activeOps    = new Map();   // ovPtr(number) -> { opId, cancel }
    this.nextOpId     = 1;
    this.pendingCount = 0;

    // Signal waiters: signum(number) -> Map<ovPtr(number), opId(number)>
    this.signalWaiters = new Map();

    // Pending completions queue (functions to call before next run())
    this.completionQueue = [];

    this.forcedExitCode = -1;
    this.exitSignal = new Error('Guest exited');
    this.deliverSignal = (signum) => {
      const waiters = this.signalWaiters.get(signum);
      if (!waiters || waiters.size === 0) return;
      this.signalWaiters.delete(signum);
      for (const [ovPtr, opId] of waiters) {
        this.enqueue(() => this.completeOp(ovPtr, opId, 0, 0, BigInt(signum)));
      }
    };

    this.signalCleanups = [];
    if (options.listenProcessSignals) this._setupSignals();
  }

  // ── handle helpers ──────────────────────────────────────────────────────────
  allocHandle(item) {
    if (item.type === 'file') {
      item.position ??= 0;
      item.fileOperations ??= [];
      item.fileOperationActive ??= false;
    }
    item.references ??= 1;
    const h = this.nextHandle++;
    this.handles.set(h, item);
    return h;
  }

  getHandle(h) {
    return this.handles.get(typeof h === 'bigint' ? h : BigInt(h));
  }

  retainHandle(h) {
    const item = this.getHandle(h);
    if (!item) return null;
    item.references = (item.references ?? 1) + 1;
    return item;
  }

  freeHandle(h) {
    const bh = typeof h === 'bigint' ? h : BigInt(h);
    const item = this.handles.get(bh);
    if (item == null) return;
    this.handles.delete(bh);
    this.releaseHandle(item);
  }

  releaseHandle(item) {
    item.references = (item.references ?? 1) - 1;
    if (item.references > 0) return;
    if (item._watch) {
      try { item._watch.watcher.close(); } catch (_) {}
      item._watch.waiter = null;
      item._watch = null;
    }
    // Close underlying resource if owned (handle >= 3)
    try {
      if (item.type === 'file')        fs.close(item.fd, () => {});
      else if (item.type === 'mount_server') {
        item.server.close();
        if (this.mounts && typeof this.mounts.removeUserMount === 'function') {
          this.mounts.removeUserMount(item.server);
        }
        const idx = this.userMounts.indexOf(item.server);
        if (idx >= 0) this.userMounts.splice(idx, 1);
      }
      else if (item.type === 'user_file' || item.type === 'user_dir') {
        item.server.sendClose(item.fid);
      }
      else if (item.type === 'socket') {
        item.socket.destroy();
        if (item.leftovers) item.leftovers = null;
      }
      else if (item.type === 'udp') item.socket.close();
      else if (item.type === 'server') {
        if (item.onConnection) item.server.removeListener('connection', item.onConnection);
        if (item.pendingConnections) {
          for (const socket of item.pendingConnections) socket.destroy();
          item.pendingConnections = [];
        }
        item.server.close();
      }
      else if (item.type === 'pipe_r') {
        item.stream.destroy();
        if (item.leftovers) item.leftovers = null;
      }
      else if (item.type === 'pipe_w') item.stream.end();
      else if (item.type === 'stream_pipe') {
        item.closed = true;
        if (item.stream) item.stream.destroy();
        if (item.inputStream) item.inputStream.end();
        if (item.leftovers) item.leftovers = null;
      }
      else if (item.type === 'pty') {
        item.closed = true;
        item.stream.destroy();
        item.inputStream.end();
        try {
          const status = item.addon.closePty(item.nativeId);
          if (status !== 0) L('[pty] closePty failed:', status);
        } catch (error) {
          L('[pty] closePty threw:', error);
        }
      }
      else if (item.type === 'pty_child') {
        try {
          const status = item.addon.closeChild(item.nativeId);
          if (status !== 0) L('[pty] closeChild failed:', status);
        } catch (error) {
          L('[pty] closeChild threw:', error);
        }
      }
      else if (item.type === 'dirscan') {
        if (item.fd != null) fs.close(item.fd, () => {});
        if (item._dir) item._dir.close().catch(() => {});
      }
    } catch (_) { /* best effort */ }
  }

  // ── view helper ────────────────────────────────────────────────────────────
  get view() { return new DataView(this.memory.buffer); }

  getGuestSlice(ptr, len) {
    return new Uint8Array(this.memory.buffer, ptr, len);
  }

  // ── op management ───────────────────────────────────────────────────────────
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

  isOpActive(ovPtr, opId) {
    const active = this.activeOps.get(ovPtr);
    return active !== undefined && active.opId === opId;
  }

  completeOp(ovPtr, opId, errorCode, continued, resultExt) {
    if (!this.isOpActive(ovPtr, opId)) return false;
    this.activeOps.delete(ovPtr);
    this.pendingCount--;
    writeOverlapped(this.view, ovPtr, errorCode, continued, resultExt);
    return true;
  }

  setOpCanceler(ovPtr, opId, cancel) {
    const active = this.activeOps.get(ovPtr);
    if (active && active.opId === opId) {
      active.cancel = cancel;
    }
  }

  completeOpExtended(ovPtr, opId, errorCode, continued, resultExt, childHandle, ptyHandle) {
    if (!this.isOpActive(ovPtr, opId)) return false;
    this.activeOps.delete(ovPtr);
    this.pendingCount--;
    writeOverlappedExtended(this.view, ovPtr, errorCode, continued, resultExt, childHandle, ptyHandle);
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

  // Enqueue a completion callback to run before the next run() call.
  enqueue(fn) {
    this.completionQueue.push(fn);
  }

  // Drain all enqueued completions.
  drainQueue() {
    while (this.completionQueue.length > 0) {
      const fn = this.completionQueue.shift();
      fn();
    }
  }

  // ── signals ─────────────────────────────────────────────────────────────────
  _setupSignals() {
    const listen = (name, handler) => {
      try {
        process.on(name, handler);
        this.signalCleanups.push(() => process.removeListener(name, handler));
      } catch (_) {}
    };
    listen('SIGINT', () => this.deliverSignal(2));
    listen('SIGTERM', () => this.deliverSignal(15));
    // SIGWINCH = 27 — emit if terminal resizes
    if (this.stdout.isTTY) {
      const onResize = () => this.deliverSignal(27);
      this.stdout.on('resize', onResize);
      this.signalCleanups.push(() => this.stdout.removeListener('resize', onResize));
    }
  }

  requestExit(code) {
    if (this.forcedExitCode < 0) this.forcedExitCode = Math.max(0, Number(code) | 0);
  }

  exitGuest(code) {
    this.requestExit(code);
    throw this.exitSignal;
  }

  removeSignalListeners() {
    for (const cleanup of this.signalCleanups.splice(0)) cleanup();
  }

  cancelPendingOperations() {
    for (const ovPtr of this.activeOps.keys()) {
      this.cancelOp(ovPtr);
    }
  }

  closeHandles() {
    for (const [handle, item] of [...this.handles]) {
      if (handle < 3n) continue;
      if (item.type === 'child') {
        try { item.cp.kill('SIGKILL'); } catch (_) {}
      } else if (item.type === 'pty_child') {
        try { item.addon.signal(item.nativeId, 9); } catch (_) {}
      }
      this.freeHandle(handle);
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// makeBrainImports — builds the "env" import object
// ─────────────────────────────────────────────────────────────────────────────
export function makeBrainImports(hostState, argv, ptyAddon = null) {
  const hs = hostState;
  const loadPtyAddon = createPtyAddonLoader(ptyAddon);

  const findUserMount = (rawPath) => {
    if (!hs.userMounts || hs.userMounts.length === 0) return null;
    const norm = normalizeGuestPosixForUserMount(rawPath, hs.cwd);
    if (!norm) return null;
    for (let i = hs.userMounts.length - 1; i >= 0; i--) {
      const srv = hs.userMounts[i];
      const rel = srv.relPath(norm);
      if (rel !== null) return { server: srv, relPath: rel };
    }
    return null;
  };

  function mount_open(ovPtr, pathPtr, pathLen, flags) {
    const ptr = Number(ovPtr) >>> 0;
    const raw = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const norm = normalizeUserMountPath(raw);
    if (!norm) {
      writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
      return;
    }
    for (const existing of hs.userMounts) {
      if (existing.mountPath === norm) {
        writeOverlapped(hs.view, ptr, wasiEEXIST, 0, 0);
        return;
      }
    }
    const readonly = ((Number(flags) >>> 0) & MOUNT_FLAG_READONLY) !== 0;
    const srv = new UserMountServer(norm, readonly);
    if (!hs.mounts) hs.mounts = new MountTable();
    hs.mounts.addUserMount(norm, srv);
    hs.userMounts.push(srv);
    const gh = hs.allocHandle({ type: 'mount_server', server: srv });
    writeOverlapped(hs.view, ptr, 0, 0, gh);
  }

  function mount_read(ovPtr, handle, bufPtr, bufLen) {
    const ptr = Number(ovPtr) >>> 0;
    const bPtr = Number(bufPtr) >>> 0;
    const bLen = Number(bufLen) >>> 0;
    if (bPtr + bLen > hs.view.byteLength) {
      writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
      return;
    }
    const h = hs.getHandle(handle);
    if (!h || h.type !== 'mount_server') {
      writeOverlapped(hs.view, ptr, wasiEBADF, 0, 0);
      return;
    }
    h.server.readAsync(hs, ptr, bPtr, bLen);
  }

  function mount_reply(ovPtr, handle, bufPtr, bufLen) {
    const ptr = Number(ovPtr) >>> 0;
    const bPtr = Number(bufPtr) >>> 0;
    const bLen = Number(bufLen) >>> 0;
    if (bPtr + bLen > hs.view.byteLength) {
      writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
      return;
    }
    const h = hs.getHandle(handle);
    if (!h || h.type !== 'mount_server') {
      writeOverlapped(hs.view, ptr, wasiEBADF, 0, 0);
      return;
    }
    const err = h.server.reply(hs.getGuestSlice(bPtr, bLen));
    writeOverlapped(hs.view, ptr, err, 0, err === 0 ? bLen : 0);
  }
  let systemInfoSnapshot = null;
  const systemInfoWaiters = new Map();
  let systemInfoTimer = null;
  let systemInfoTimerGeneration = 0;

  const currentSystemContext = () => {
    const options = new Intl.DateTimeFormat().resolvedOptions();
    return {
      locale: options.locale || '',
      timeZone: options.timeZone || ''
    };
  };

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
          current.timeZone === systemInfoSnapshot.timeZone) {
        armSystemInfoPolling();
        return;
      }

      systemInfoSnapshot = current;
      const waiters = [...systemInfoWaiters.entries()];
      systemInfoWaiters.clear();
      for (const [ovPtr, opId] of waiters) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiSuccess, 0, 0));
      }
    }, 250);
  };

  const WATCH_EVENT_CREATE = 1 << 0;
  const WATCH_EVENT_MODIFY = 1 << 1;
  const WATCH_EVENT_REMOVE = 1 << 2;
  const WATCH_EVENT_RESCAN = 0x80000000;

  function packNodeWatchEvents(dirtyMap, rescan, maxLen) {
    if (maxLen < 16) return Buffer.alloc(0);
    if (rescan) {
      const out = Buffer.alloc(16);
      out.writeUInt32LE(WATCH_EVENT_RESCAN >>> 0, 0);
      return out;
    }
    const chunks = [];
    let written = 0;
    for (const [name, events] of dirtyMap.entries()) {
      const nameBuf = Buffer.from(name, 'utf8');
      const recSize = (16 + nameBuf.length + 3) & ~3;
      if (written + recSize > maxLen) {
        if (written > 0) break;
        const out = Buffer.alloc(16);
        out.writeUInt32LE(WATCH_EVENT_RESCAN >>> 0, 0);
        return out;
      }
      const rec = Buffer.alloc(recSize);
      rec.writeUInt32LE(events >>> 0, 0);
      rec.writeUInt32LE(0, 4);
      rec.writeUInt32LE(nameBuf.length >>> 0, 8);
      rec.writeUInt32LE(0, 12);
      nameBuf.copy(rec, 16);
      chunks.push(rec);
      written += recSize;
      dirtyMap.delete(name);
    }
    if (written === 0) {
      const out = Buffer.alloc(16);
      out.writeUInt32LE(WATCH_EVENT_RESCAN >>> 0, 0);
      return out;
    }
    return Buffer.concat(chunks, written);
  }

  function watch_read(ovPtr, handle, bufferPtr, bufferLen) {
    const ptr = Number(ovPtr) >>> 0;
    const bPtr = Number(bufferPtr) >>> 0;
    const bLen = Number(bufferLen) >>> 0;
    if (bLen < 16) {
      writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
      return;
    }
    const h = hs.getHandle(handle);
    if (!h) {
      writeOverlapped(hs.view, ptr, wasiEBADF, 0, 0);
      return;
    }
    if (h.type === 'mem_dir' || h.type === 'mem_file') {
      writeOverlapped(hs.view, ptr, wasiENOTSUP, 0, 0);
      return;
    }
    if ((h.type !== 'file' && h.type !== 'dirscan') || !h.path) {
      writeOverlapped(hs.view, ptr, wasiEBADF, 0, 0);
      return;
    }

    const deliver = (w) => {
      const waiter = w.waiter;
      if (!waiter) return;
      if (!w.rescan && w.dirty.size === 0) return;
      w.waiter = null;
      const out = packNodeWatchEvents(w.dirty, w.rescan, waiter.bufLen);
      w.rescan = false;
      if (out.length > 0) guestWrite(waiter.bufPtr, out);
      hs.enqueue(() => hs.completeOp(waiter.ovPtr, waiter.opId, 0, 0, out.length));
    };

    if (!h._watch) {
      const w = { watcher: null, dirty: new Map(), rescan: false, waiter: null };
      try {
        w.watcher = fs.watch(h.path, { persistent: false }, (eventType, filename) => {
          const name = filename ? String(filename).replace(/\\/g, '/') : '';
          const bits = eventType === 'rename'
            ? (WATCH_EVENT_CREATE | WATCH_EVENT_REMOVE)
            : WATCH_EVENT_MODIFY;
          if (!w.rescan) {
            if (!w.dirty.has(name) && w.dirty.size >= 1024) {
              w.dirty.clear();
              w.rescan = true;
            } else {
              w.dirty.set(name, (w.dirty.get(name) || 0) | bits);
            }
          }
          deliver(w);
        });
        w.watcher.on('error', () => {
          w.dirty.clear();
          w.rescan = true;
          deliver(w);
        });
      } catch (err) {
        writeOverlapped(hs.view, ptr, mapErrno(err), 0, 0);
        return;
      }
      h._watch = w;
    }

    const w = h._watch;
    const opId = hs.registerOp(ptr, () => {
      if (w.waiter && w.waiter.opId === opId) w.waiter = null;
    });
    w.waiter = { ovPtr: ptr, opId, bufPtr: bPtr, bufLen: bLen };
    if (w.rescan || w.dirty.size > 0) {
      deliver(w);
    }
  }

  function system_info_wait(ovPtr) {
    const ptr = Number(ovPtr) >>> 0;
    if (systemInfoSnapshot === null) systemInfoSnapshot = currentSystemContext();
    const opId = hs.registerOp(ptr, () => {
      systemInfoWaiters.delete(ptr);
      if (systemInfoWaiters.size === 0) stopSystemInfoPolling();
    });
    systemInfoWaiters.set(ptr, opId);
    armSystemInfoPolling();
  }

  // Helper: write bytes to guest memory
  function guestWrite(ptr, buf) {
    new Uint8Array(hs.memory.buffer, ptr, buf.length).set(buf);
  }

  function queueFileOperation(handle, operation) {
    handle.fileOperations.push(operation);
    if (handle.fileOperationActive) return;

    const runNext = () => {
      const next = handle.fileOperations[0];
      if (!next) {
        handle.fileOperationActive = false;
        return;
      }

      handle.fileOperationActive = true;
      let completed = false;
      next(() => {
        if (completed) return;
        completed = true;
        handle.fileOperations.shift();
        runNext();
      });
    };

    runNext();
  }

  // ── get_time ────────────────────────────────────────────────────────────────
  // Returns: i64 nanoseconds
  function get_time() {
    return hs.timeOriginNs + process.hrtime.bigint();
  }

  // ── host_panic ──────────────────────────────────────────────────────────────
  function host_panic(ptr, len) {
    const msg = Buffer.from(hs.getGuestSlice(ptr, len)).toString();
    hs.stderr.write(`GUEST PANIC: ${msg}\n`);
    hs.requestExit(1);
  }

  // ── get_random ──────────────────────────────────────────────────────────────
  function get_random(ptr, len) {
    const buf = hs.getGuestSlice(ptr, len);
    for (let offset = 0; offset < buf.length; offset += 65536) {
      crypto.getRandomValues(buf.subarray(offset, Math.min(offset + 65536, buf.length)));
    }
  }

  // ── get_args ─────────────────────────────────────────────────────────────────
  // Returns: i64  (count << 32) | totalBytes
  function get_args(ptr, len) {
    const args = argv;
    const encoded = args.map(a => Buffer.concat([Buffer.from(a), Buffer.from([0])]));
    const totalBytes = encoded.reduce((s, b) => s + b.length, 0);
    const count = BigInt(args.length);
    if (ptr !== 0 && len >= totalBytes) {
      let off = ptr;
      for (const b of encoded) { guestWrite(off, b); off += b.length; }
    }
    return (count << 32n) | BigInt(totalBytes);
  }

  // ── get_env ──────────────────────────────────────────────────────────────────
  // Returns: i64  (count << 32) | totalBytes
  function get_env(ptr, len) {
    const vars = guestEnvForWasm(hs.env).map(value => Buffer.concat([Buffer.from(value), Buffer.from([0])]));
    const totalBytes = vars.reduce((s, b) => s + b.length, 0);
    const count = BigInt(vars.length);
    if (ptr !== 0 && len >= totalBytes) {
      let off = ptr;
      for (const b of vars) { guestWrite(off, b); off += b.length; }
    }
    return (count << 32n) | BigInt(totalBytes);
  }

  // ── get_cwd ──────────────────────────────────────────────────────────────────
  // Returns: i64  (0 << 32) | bytesNeeded   (high 32 = errno on failure)
  function get_cwd(ptr, len) {
    const cwd = hs.cwd;
    const bytes = Buffer.byteLength(cwd);
    if (ptr !== 0 && len >= bytes) guestWrite(ptr, Buffer.from(cwd));
    return BigInt(bytes);
  }

  // ── set_cwd ──────────────────────────────────────────────────────────────────
  // Returns: i32 errno
  function set_cwd(ptr, len) {
    const guestPath = Buffer.from(hs.getGuestSlice(ptr, len)).toString().trim();
    if (guestPath.length === 0) return wasiEINVAL;
    if (hs.mounts && !hs.mounts.isEmpty()) {
      const res = hs.mounts.resolve(guestPath, hs.cwd, true);
      if (res.errno) return res.errno;
      if (res.found) {
        if (res.syntheticDir || (res.node && res.node.kind === 'dir')) {
          hs.cwd = normalizeGuestPosixPath(guestPath, hs.cwd);
          return wasiSuccess;
        }
        return wasiENOTDIR;
      }
    }
    const hostPath = translatePath(guestPath, hs.cwd);
    try {
      if (!fs.statSync(hostPath).isDirectory()) return wasiENOTDIR;
    } catch (error) {
      return mapErrno(error);
    }
    hs.cwd = hostPath;
    return wasiSuccess;
  }

  // ── timer_set ────────────────────────────────────────────────────────────────
  function timer_set(ovPtr, delayMs) {
    const opId = hs.registerOp(ovPtr);
    const id = setTimeout(() => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0));
    }, Number(delayMs));
    hs.setOpCanceler(ovPtr, opId, () => clearTimeout(id));
  }

  // ── cancel ───────────────────────────────────────────────────────────────────
  function cancel(ovPtr) {
    hs.cancelOp(ovPtr);
  }

  // ── read ─────────────────────────────────────────────────────────────────────
  // Signature is unchanged; positioned reads extend the Overlapped request.
  function read(ovPtr, handle, bufferPtr, bufferLen) {
    const ovPtrNum = Number(ovPtr) >>> 0;
    const view = hs.view;
    const requestFlags = view.getUint32(ovPtrNum, true);
    if ((requestFlags & ~READ_FLAG_POSITIONAL) !== 0) {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }

    const positioned = (requestFlags & READ_FLAG_POSITIONAL) !== 0;
    let position = null;
    if (positioned) {
      if (ovPtrNum + 32 > view.byteLength) {
        writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
        return;
      }
      const offset = view.getBigUint64(ovPtrNum + 24, true);
      if (offset > BigInt(Number.MAX_SAFE_INTEGER)) {
        writeOverlapped(view, ovPtrNum, wasiEOVERFLOW, 0, 0);
        return;
      }
      // fs.read's position argument is a JS Number, so reject lossy offsets.
      position = Number(offset);
    }

    const h = hs.getHandle(handle);
    if (!h) { writeOverlapped(view, ovPtrNum, wasiEBADF, 0, 0); return; }
    if (h.type === 'mount_server') {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }
    if (positioned && h.type !== 'file' && h.type !== 'mem_file' && h.type !== 'user_file') {
      writeOverlapped(view, ovPtrNum, wasiESPIPE, 0, 0);
      return;
    }

    const bLen = Number(bufferLen) >>> 0;
    const bPtr = Number(bufferPtr) >>> 0;
    if (bPtr + bLen > view.byteLength) {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }

    if (h.type === 'user_file') {
      const pos = positioned ? BigInt(position) : h.offset;
      h.server.submitRequest(hs, MOUNT_OP_READ, requestFlags, h.fid, pos, bLen, null, 'read', ovPtrNum, bPtr, bLen, h, positioned);
      return;
    }

    if (h.type === 'mem_file') {
      const pos = positioned ? position : h.position;
      const avail = pos < h.data.length ? h.data.length - pos : 0;
      const n = Math.min(avail, bLen);
      if (n > 0) guestWrite(bPtr, h.data.subarray(pos, pos + n));
      if (!positioned) h.position = pos + n;
      writeOverlapped(view, ovPtrNum, 0, 0, n);
      return;
    }
    const opId = hs.registerOp(ovPtrNum);

    if (h.type === 'udp') {
      const deliver = (message) => {
        const slice = message.slice(0, bLen);
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          if (slice.length > 0) guestWrite(bPtr, slice);
          hs.completeOp(ovPtr, opId, 0, 0, slice.length);
        });
      };
      if (h.error) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(h.error), 0, 0));
      } else if (h.messages.length > 0) {
        deliver(h.messages.shift());
      } else {
        const waiter = (error, message) => {
          if (h.readWaiter !== waiter) return;
          h.readWaiter = null;
          if (error) {
            hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(error), 0, 0));
          } else {
            deliver(message);
          }
        };
        if (h.readWaiter) {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEBUSY, 0, 0));
          return;
        }
        h.readWaiter = waiter;
        hs.setOpCanceler(ovPtrNum, opId, () => {
          if (h.readWaiter === waiter) h.readWaiter = null;
        });
      }
      return;
    }

    if (handle === 0n || (h.type === 'stdio' && h.fd === 0)) {
      // stdin — check already-buffered data / already-ended stream before waiting on events
      const stream = h.stream;
      const finishChunk = (chunk) => {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        const n = Math.min(buf.length, bLen);
        const slice = buf.subarray(0, n);
        if (buf.length > n && typeof stream.unshift === 'function') {
          stream.unshift(buf.subarray(n));
        }
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          guestWrite(bPtr, slice);
          hs.completeOp(ovPtr, opId, 0, 0, n);
        });
      };
      if (typeof stream.read === 'function' && stream.readableLength > 0) {
        const immediate = stream.read(Math.min(bLen, stream.readableLength)) ?? stream.read();
        if (immediate !== null && immediate.length > 0) {
          finishChunk(immediate);
          return;
        }
      }
      if (stream.readableEnded || stream.destroyed) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0));
        return;
      }
      const onData = (chunk) => {
        cleanup();
        finishChunk(chunk);
      };
      const onEnd = () => {
        cleanup();
        hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0));
      };
      const onError = (e) => {
        cleanup();
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
      };
      const cleanup = () => {
        stream.removeListener('data', onData);
        stream.removeListener('end', onEnd);
        stream.removeListener('error', onError);
        if (stream.listenerCount('data') === 0) stream.pause();
      };
      hs.setOpCanceler(ovPtrNum, opId, cleanup);
      stream.once('data', onData);
      stream.once('end', onEnd);
      stream.once('error', onError);
      stream.resume();
      return;
    }

    if (h.type === 'file') {
      const tmp = Buffer.allocUnsafe(bLen);
      queueFileOperation(h, (done) => {
        const filePosition = positioned ? position : h.position;
        fs.read(h.fd, tmp, 0, bLen, filePosition, (err, n) => {
          if (!positioned && n > 0) h.position += n;
          hs.enqueue(() => {
            if (!hs.isOpActive(ovPtr, opId)) return;
            if (err) { hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0); return; }
            guestWrite(bPtr, tmp.slice(0, n));
            hs.completeOp(ovPtr, opId, 0, 0, n);
          });
          done();
        });
      });
      return;
    }

    if (h.type === 'socket' || h.type === 'pipe_r' || h.type === 'pty' || h.type === 'stream_pipe') {
      const bPtrNum = Number(bufferPtr);
      const bLenNum = Number(bufferLen);
      let cleanupWait = () => {};

      const waitForPipeData = () => {
        const stream = h.stream;
        const cleanup = () => {
          stream.removeListener('data', onData);
          stream.removeListener('end', onEnd);
          stream.removeListener('error', onError);
          stream.removeListener('close', onClose);
          if (cleanupWait === cleanup) cleanupWait = () => {};
        };
        const onData = (chunk) => {
          cleanup();
          stream.pause();
          h.leftovers = Buffer.from(chunk);
          deliver();
        };
        const onEnd = () => {
          cleanup();
          h.closed = true;
          deliver();
        };
        const onError = (err) => {
          cleanup();
          h.error = err;
          deliver();
        };
        const onClose = () => {
          cleanup();
          h.closed = true;
          deliver();
        };
        cleanupWait = cleanup;
        stream.once('data', onData);
        stream.once('end', onEnd);
        stream.once('error', onError);
        stream.once('close', onClose);
        stream.resume();
      };

      const deliver = () => {
        h.onData = null;
        if (h.error) {
          if (h.ptyEioIsEof && h.error.code === 'EIO') {
            h.error = null;
            h.closed = true;
            deliver();
            return;
          }
          hs.enqueue(() => {
            if (!hs.isOpActive(ovPtr, opId)) return;
            hs.completeOp(ovPtr, opId, mapErrno(h.error), 0, 0n);
          });
          return;
        }

        if ((h.type === 'pipe_r' || h.type === 'stream_pipe') && h.stream.readableEnded) h.closed = true;

        if (h.leftovers && h.leftovers.length > 0) {
          const n = Math.min(h.leftovers.length, bLenNum);
          const chunk = h.leftovers.slice(0, n);
          h.leftovers = h.leftovers.length > n ? h.leftovers.slice(n) : null;
          hs.enqueue(() => {
            if (!hs.isOpActive(ovPtr, opId)) return;
            guestWrite(bPtrNum, chunk);
            hs.completeOp(ovPtr, opId, 0, 0, BigInt(n));
          });
          return;
        }

        if (h.closed) {
          hs.enqueue(() => {
            if (!hs.isOpActive(ovPtr, opId)) return;
            hs.completeOp(ovPtr, opId, 0, 0, 0n);
          });
          return;
        }

        h.onData = deliver;
        if (h.type === 'pipe_r' || h.type === 'pty' || h.type === 'stream_pipe') waitForPipeData();
      };

      hs.setOpCanceler(ovPtr, opId, () => {
        if (h.onData === deliver) h.onData = null;
        cleanupWait();
      });
      deliver();
      return;
    }

    // Unreadable handle type
    hs.activeOps.delete(ovPtr); hs.pendingCount--;
    writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0);
  }

  // ── write ────────────────────────────────────────────────────────────────────
  // Positioned writes extend the Overlapped request with a u64 offset.
  function write(ovPtr, handle, bufferPtr, bufferLen) {
    const ovPtrNum = Number(ovPtr) >>> 0;
    const view = hs.view;
    if (ovPtrNum + 24 > view.byteLength) {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }
    const requestFlags = view.getUint32(ovPtrNum, true);
    if ((requestFlags & ~WRITE_FLAG_POSITIONAL) !== 0) {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }
    const positioned = (requestFlags & WRITE_FLAG_POSITIONAL) !== 0;
    let position = null;
    if (positioned) {
      if (ovPtrNum + 32 > view.byteLength) {
        writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
        return;
      }
      const offset = view.getBigUint64(ovPtrNum + 24, true);
      if (offset > BigInt(Number.MAX_SAFE_INTEGER)) {
        writeOverlapped(view, ovPtrNum, wasiEOVERFLOW, 0, 0);
        return;
      }
      position = Number(offset);
    }

    const bLen = Number(bufferLen) >>> 0;
    const bPtr = Number(bufferPtr) >>> 0;
    if (bPtr + bLen > view.byteLength) {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }
    const dataCopy = Buffer.from(hs.getGuestSlice(bPtr, bLen));

    const h = hs.getHandle(handle);
    if (!h) { writeOverlapped(view, ovPtrNum, wasiEBADF, 0, 0); return; }
    if (h.type === 'mount_server') {
      writeOverlapped(view, ovPtrNum, wasiEINVAL, 0, 0);
      return;
    }
    if (positioned && h.type !== 'file' && h.type !== 'user_file') {
      writeOverlapped(view, ovPtrNum, wasiESPIPE, 0, 0);
      return;
    }
    if (h.type === 'user_file') {
      const pos = positioned ? BigInt(position) : h.offset;
      h.server.submitRequest(hs, MOUNT_OP_WRITE, requestFlags, h.fid, pos, dataCopy.length, dataCopy, 'write', ovPtrNum, 0, 0, h, positioned);
      return;
    }
    if (h.type === 'stdio') {
      if (h.fd === 0) {
        writeOverlapped(view, ovPtrNum, wasiEBADF, 0, 0);
        return;
      }
      h.stream.write(dataCopy);
      writeOverlapped(view, ovPtrNum, wasiSuccess, 0, bLen);
      return;
    }
    const opId = hs.registerOp(ovPtrNum);

    if (h.type === 'file') {
      queueFileOperation(h, (done) => {
        const filePosition = positioned ? position : h.append ? null : h.position;
        fs.write(h.fd, dataCopy, 0, dataCopy.length, filePosition, (err, n) => {
          const complete = (writeErr, errno = writeErr ? mapErrno(writeErr) : wasiSuccess) => {
            if (!writeErr && !positioned && !h.append && n > 0) h.position += n;
            hs.enqueue(() => {
              if (!hs.isOpActive(ovPtrNum, opId)) return;
              hs.completeOp(ovPtrNum, opId, errno, 0, errno ? 0 : n);
            });
            done();
          };

          if (err || positioned || !h.append) {
            complete(err);
            return;
          }
          fs.fstat(h.fd, { bigint: true }, (statErr, stat) => {
            if (statErr) {
              complete(statErr);
              return;
            }
            if (stat.size > BigInt(Number.MAX_SAFE_INTEGER)) {
              complete(null, wasiEOVERFLOW);
              return;
            }
            h.position = Number(stat.size);
            complete(null);
          });
        });
      });
      return;
    }

    if (h.type === 'udp') {
      h.socket.send(dataCopy, (err) => {
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          hs.completeOp(ovPtr, opId, err ? mapErrno(err) : 0, 0, err ? 0 : dataCopy.length);
        });
      });
      return;
    }

    if (h.type === 'socket' || h.type === 'pipe_w' || h.type === 'pty' || h.type === 'stream_pipe') {
      const stream = (h.type === 'pty' || h.type === 'stream_pipe') ? h.inputStream : (h.socket || h.stream);
      if (h.type === 'pipe_w' && (stream.destroyed || stream.writableEnded || (h.peerRead && h.peerRead.destroyed))) {
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          hs.completeOp(ovPtr, opId, wasiEPIPE, 0, 0);
        });
        return;
      }
      stream.write(dataCopy, (err) => {
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          hs.completeOp(ovPtr, opId, err ? mapErrno(err) : 0, 0, err ? 0 : dataCopy.length);
        });
      });
      return;
    }

    hs.activeOps.delete(ovPtr); hs.pendingCount--;
    writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0);
  }

  // ── handle_truncate ──────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, handle i64, length i64)
  function handle_truncate(ovPtr, handle, length) {
    const ptr = Number(ovPtr);
    const h = hs.getHandle(handle);
    if (h && h.type === 'user_file') {
      const target = BigInt(length) < 0n ? 0n : BigInt(length);
      h.server.submitRequest(hs, MOUNT_OP_TRUNCATE, 0, h.fid, target, 0, null, 'truncate', ptr, 0, 0, h, false);
      return;
    }
    const opId = hs.registerOp(ptr);
    if (!h || h.type !== 'file') {
      hs.enqueue(() => hs.completeOp(ptr, opId, wasiEBADF, 0, 0));
      return;
    }

    let size;
    if (typeof length === 'bigint') {
      if (length < 0n) {
        hs.enqueue(() => hs.completeOp(ptr, opId, wasiEINVAL, 0, 0));
        return;
      }
      if (length > BigInt(Number.MAX_SAFE_INTEGER)) {
        hs.enqueue(() => hs.completeOp(ptr, opId, wasiEFBIG, 0, 0));
        return;
      }
      size = Number(length);
    } else if (typeof length === 'number' && Number.isSafeInteger(length)) {
      if (length < 0) {
        hs.enqueue(() => hs.completeOp(ptr, opId, wasiEINVAL, 0, 0));
        return;
      }
      size = length;
    } else {
      hs.enqueue(() => hs.completeOp(ptr, opId, wasiEINVAL, 0, 0));
      return;
    }

    fs.ftruncate(h.fd, size, (err) => {
      hs.enqueue(() => {
        if (!hs.isOpActive(ptr, opId)) return;
        hs.completeOp(ptr, opId, err ? mapErrno(err) : 0, 0, 0);
      });
    });
  }

  // ── handle_close ─────────────────────────────────────────────────────────────
  // Signature: (handle i64)
  function handle_close(handle) {
    hs.freeHandle(handle);
  }

  // ── path_open ────────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, pathPtr i32, pathLen i32, flags i32)
  // flags: O_RDONLY=0, O_WRONLY=1, O_RDWR=2, O_CREAT=64, O_EXCL=128, O_TRUNC=512, O_APPEND=1024
  function path_open(ovPtr, pathPtr, pathLen, flags) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const iFlags   = Number(flags);
    const access   = iFlags & 3;
    const isCreate = (iFlags & 64)   !== 0;
    const isExcl   = (iFlags & 128)  !== 0;
    const isTrunc  = (iFlags & 512)  !== 0;
    const isAppend = (iFlags & 1024) !== 0;

    const umHit = findUserMount(rawPath);
    if (umHit) {
      const isWrite = access !== 0 || isCreate || isTrunc || isAppend;
      if (umHit.server.readonly && isWrite) {
        writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
        return;
      }
      umHit.server.submitRequest(hs, MOUNT_OP_OPEN, iFlags >>> 0, 0n, 0n, 0, Buffer.from(umHit.relPath), 'open', ovPtr, 0, 0, null, false);
      return;
    }

    if (hs.mounts && !hs.mounts.isEmpty()) {
      const isWrite = access !== 0 || isCreate || isTrunc || isAppend;
      const tryCompleteMountOpen = (res) => {
        if (res.errno) {
          writeOverlapped(hs.view, Number(ovPtr), res.errno, 0, 0);
          return true;
        }
        if (res.found) {
          if (isCreate && isExcl) {
            writeOverlapped(hs.view, Number(ovPtr), wasiEEXIST, 0, 0);
            return true;
          }
          if (isWrite) {
            writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
            return true;
          }
          if (res.syntheticDir || (res.node && res.node.kind === 'dir')) {
            const entries = hs.mounts.dirEntries(rawPath, hs.cwd) || [];
            const h = hs.allocHandle({ type: 'mem_dir', entries, cursor: 0 });
            writeOverlapped(hs.view, Number(ovPtr), 0, 0, h);
            return true;
          }
          if ((iFlags & 0x2000) !== 0) {
            writeOverlapped(hs.view, Number(ovPtr), wasiENOTDIR, 0, 0);
            return true;
          }
          if (res.mount && res.mount.lazyFailed) {
            writeOverlapped(hs.view, Number(ovPtr), wasiEIO, 0, 0);
            return true;
          }
          const h = hs.allocHandle({ type: 'mem_file', data: res.node.data, position: 0 });
          writeOverlapped(hs.view, Number(ovPtr), 0, 0, h);
          return true;
        }
        if (hs.mounts.isReadOnlyTarget(rawPath, hs.cwd)) {
          writeOverlapped(hs.view, Number(ovPtr), isWrite ? wasiEROFS : wasiENOENT, 0, 0);
          return true;
        }
        return false;
      };

      const res = hs.mounts.resolve(rawPath, hs.cwd, true);
      const lazyTc = (res.found && !res.syntheticDir && res.node && res.node.kind !== 'dir' &&
        !isWrite && (iFlags & 0x2000) === 0 && res.mount && !res.mount.lazyLoaded && res.mount.lazyTcName)
        ? res.mount.lazyTcName
        : (!res.found && !isWrite && typeof hs.mounts.unloadedToolchainForPath === 'function')
          ? hs.mounts.unloadedToolchainForPath(rawPath, hs.cwd)
          : null;

      if (lazyTc && typeof hs.mounts.ensureToolchainLoaded === 'function') {
        const opId = hs.registerOp(ovPtr);
        hs.mounts.ensureToolchainLoaded(lazyTc).then(
          () => {
            hs.enqueue(() => {
              if (!hs.isOpActive(ovPtr, opId)) return;
              hs.activeOps.delete(ovPtr);
              hs.pendingCount--;
              const res2 = hs.mounts.resolve(rawPath, hs.cwd, true);
              if (!tryCompleteMountOpen(res2)) {
                openHostPath();
              }
            });
          },
          () => {
            hs.enqueue(() => {
              if (!hs.isOpActive(ovPtr, opId)) return;
              hs.completeOp(ovPtr, opId, wasiEIO, 0, 0);
            });
          }
        );
        return;
      }

      if (tryCompleteMountOpen(res)) return;
    }

    openHostPath();
    function openHostPath() {
    const pathStr  = translatePath(rawPath, hs.cwd);

    let nodeFlags;
    if (isCreate) {
      if (isExcl)          nodeFlags = (access === 2) ? 'wx+' : 'wx';
      else if (isTrunc)    nodeFlags = (access === 2) ? 'w+'  : 'w';
      else if (isAppend)   nodeFlags = (access === 2) ? 'a+'  : 'a';
      else                 nodeFlags = (access === 2) ? 'a+'  : (access === 1 ? 'a' : 'r+');
    } else {
      if (isTrunc)         nodeFlags = (access === 2) ? 'w+'  : 'w';
      else if (isAppend)   nodeFlags = (access === 2) ? 'a+'  : 'a';
      else if (access === 2) nodeFlags = 'r+'; // O_RDWR existing file
      else if (access === 1) nodeFlags = 'r+'; // O_WRONLY existing file (r+ is write-capable superset)
      else                   nodeFlags = 'r';  // O_RDONLY
    }

    const opId = hs.registerOp(ovPtr);
    fs.open(pathStr, nodeFlags, 0o666, (err, fd) => {
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) {
          if (!err) fs.close(fd, () => {});
          return;
        }
        if (err) { hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0); return; }
        const h = hs.allocHandle({ type: 'file', fd, path: pathStr, append: isAppend });
        hs.completeOp(ovPtr, opId, 0, 0, h);
      });
    });
    }
  }

  // ── seek ────────────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, handle i64, offset i64, whence i32)
  function seek(ovPtr, handle, offset, whence) {
    const ptr = Number(ovPtr) >>> 0;
    const h = hs.getHandle(handle);
    if (!h || (h.type !== 'file' && h.type !== 'mem_file' && h.type !== 'user_file')) {
      writeOverlapped(hs.view, ptr, wasiEBADF, 0, 0);
      return;
    }

    const seekOffset = typeof offset === 'bigint' ? offset : BigInt(offset);
    if (seekOffset > BigInt(Number.MAX_SAFE_INTEGER) || seekOffset < BigInt(Number.MIN_SAFE_INTEGER)) {
      writeOverlapped(hs.view, ptr, wasiEOVERFLOW, 0, 0);
      return;
    }
    const origin = Number(whence);
    if (h.type === 'user_file') {
      if (origin !== 0 && origin !== 1) {
        writeOverlapped(hs.view, ptr, wasiENOSYS, 0, 0);
        return;
      }
      const base = origin === 0 ? 0n : h.offset;
      const next = base + seekOffset;
      if (next < 0n) {
        writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
        return;
      }
      h.offset = next;
      writeOverlapped(hs.view, ptr, wasiSuccess, 0, next);
      return;
    }
    if (origin !== 0 && origin !== 1 && origin !== 2) {
      writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
      return;
    }

    if (h.type === 'mem_file') {
      const base = origin === 0 ? 0n : origin === 1 ? BigInt(h.position) : BigInt(h.data.length);
      const next = base + seekOffset;
      if (next < 0n) {
        writeOverlapped(hs.view, ptr, wasiEINVAL, 0, 0);
        return;
      }
      if (next > BigInt(Number.MAX_SAFE_INTEGER)) {
        writeOverlapped(hs.view, ptr, wasiEOVERFLOW, 0, 0);
        return;
      }
      h.position = Number(next);
      writeOverlapped(hs.view, ptr, wasiSuccess, 0, next);
      return;
    }

    const opId = hs.registerOp(ptr);
    queueFileOperation(h, (done) => {
      const complete = (error, position) => {
        hs.enqueue(() => hs.completeOp(ptr, opId, error, 0, position ?? 0));
        done();
      };
      const applyOffset = (base) => {
        const nextPosition = base + seekOffset;
        if (nextPosition < 0n) {
          complete(wasiEINVAL);
          return;
        }
        if (nextPosition > BigInt(Number.MAX_SAFE_INTEGER)) {
          complete(wasiEOVERFLOW);
          return;
        }
        h.position = Number(nextPosition);
        complete(wasiSuccess, nextPosition);
      };

      if (origin === 0) {
        applyOffset(0n);
      } else if (origin === 1) {
        applyOffset(BigInt(h.position));
      } else {
        fs.fstat(h.fd, { bigint: true }, (err, stat) => {
          if (err) {
            complete(mapErrno(err));
            return;
          }
          if (stat.size > BigInt(Number.MAX_SAFE_INTEGER)) {
            complete(wasiEOVERFLOW);
            return;
          }
          applyOffset(stat.size);
        });
      }
    });
  }

  // ── dir_read ─────────────────────────────────────────────────────────────────
  // Encoding per entry: [1 byte kind][N bytes name][0 byte terminator]
  // Returns: resultExt = bytes copied
  function dir_read(ovPtr, handle, bufferPtr, bufferLen) {
    const bLen = Number(bufferLen);
    const bPtr = Number(bufferPtr);
    const h = hs.getHandle(handle);
    if (!h) { writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0); return; }

    if (h.type === 'user_dir') {
      h.server.submitRequest(hs, MOUNT_OP_READDIR, 0, h.fid, h.offset, bLen, null, 'readdir', ovPtr, bPtr, bLen, h, false);
      return;
    }

    if (h.type === 'mem_dir') {
      let written = 0;
      const chunks = [];
      while (h.cursor < h.entries.length) {
        const ent = h.entries[h.cursor];
        const nameBuf = Buffer.from(ent.name);
        const need = 1 + nameBuf.length + 1;
        if (written + need > bLen) break;
        chunks.push(Buffer.from([ent.kind]), nameBuf, Buffer.from([0]));
        written += need;
        h.cursor++;
      }
      if (written > 0) guestWrite(bPtr, Buffer.concat(chunks));
      writeOverlapped(hs.view, ovPtr, 0, 0, written);
      return;
    }

    const opId = hs.registerOp(ovPtr);

    // Upgrade plain file handle to dirscan on first dir_read
    let scan;
    if (h.type === 'file') {
      if (h.fd != null) fs.close(h.fd, () => {});
      scan = { type: 'dirscan', fd: null, path: h.path, leftovers: Buffer.alloc(0), done: false };
      // Replace handle in map
      const bh = typeof handle === 'bigint' ? handle : BigInt(handle);
      hs.handles.set(bh, scan);
    } else if (h.type === 'dirscan') {
      scan = h;
    } else {
      hs.activeOps.delete(ovPtr); hs.pendingCount--;
      writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0); return;
    }

    const fillAndDeliver = async () => {
      while (scan.leftovers.length < bLen && !scan.done) {
        let entries;
        try {
          // Read 32 entries at a time
          if (!scan._dir) scan._dir = await fs.promises.opendir(scan.path);
          const batch = [];
          for (let i = 0; i < 32; i++) {
            const dirent = await scan._dir.read();
            if (!dirent) {
              scan.done = true;
              const d = scan._dir;
              scan._dir = null;
              await d.close().catch(() => {});
              break;
            }
            if (dirent.name === '.' || dirent.name === '..') continue;
            batch.push(dirent);
          }
          entries = batch;
        } catch (e) {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
          return;
        }
        for (const de of entries) {
          let kind = STAT_KIND_UNKNOWN;
          if (de.isDirectory())      kind = STAT_KIND_DIR;
          else if (de.isSymbolicLink()) kind = STAT_KIND_SYMLINK;
          else                        kind = STAT_KIND_FILE;
          const nameBuf = Buffer.from(de.name);
          const entry = Buffer.concat([Buffer.from([kind]), nameBuf, Buffer.from([0])]);
          scan.leftovers = Buffer.concat([scan.leftovers, entry]);
        }
        if (entries.length === 0) {
          scan.done = true;
          if (scan._dir) {
            const d = scan._dir;
            scan._dir = null;
            await d.close().catch(() => {});
          }
          break;
        }
      }

      const toCopy = Math.min(scan.leftovers.length, bLen);
      const payload = scan.leftovers.slice(0, toCopy);
      scan.leftovers = scan.leftovers.slice(toCopy);
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        if (toCopy > 0) guestWrite(bPtr, payload);
        hs.completeOp(ovPtr, opId, 0, 0, toCopy);
      });
    };

    fillAndDeliver().catch((e) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_stat ────────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, pathPtr i32, pathLen i32, flags i32, outPtr i32, outLen i32)
  // flags bit 0 = STAT_FLAG_NO_FOLLOW (use lstat)
  function path_stat(ovPtr, pathPtr, pathLen, flags, outPtr, outLen) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const noFollow = (Number(flags) & 1) !== 0;
    const umHit = findUserMount(rawPath);
    if (umHit) {
      umHit.server.submitRequest(hs, MOUNT_OP_STAT, Number(flags) >>> 0, 0n, 0n, Number(outLen) >>> 0, Buffer.from(umHit.relPath), 'stat', ovPtr, outPtr, outLen, null, false);
      return;
    }
    if (hs.mounts && !hs.mounts.isEmpty()) {
      const res = hs.mounts.resolve(rawPath, hs.cwd, !noFollow);
      if (res.errno) {
        writeOverlapped(hs.view, Number(ovPtr), res.errno, 0, 0);
        return;
      }
      if (res.found) {
        if (Number(outLen) < 112) {
          writeOverlapped(hs.view, Number(ovPtr), wasiERANGE, 0, 112);
          return;
        }
        guestWrite(Number(outPtr), marshalMountStat(res.node, res.syntheticDir));
        writeOverlapped(hs.view, Number(ovPtr), 0, 0, 112);
        return;
      }
    }
    const pathStr = translatePath(rawPath, hs.cwd);
    const opId = hs.registerOp(ovPtr);

    const statFn = noFollow ? fs.promises.lstat : fs.promises.stat;
    statFn(pathStr, { bigint: true }).then((st) => {
      let modeOverride;
      if (process.platform === 'win32' && hs.modeOverrides && hs.modeOverrides.size > 0) {
        modeOverride = hs.modeOverrides.get(normalizeModeOverrideKey(pathStr));
        if (modeOverride === undefined && !noFollow) {
          try {
            modeOverride = hs.modeOverrides.get(normalizeModeOverrideKey(fs.realpathSync(pathStr)));
          } catch (_) {}
        }
      }
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        if (Number(outLen) < 112) { hs.completeOp(ovPtr, opId, wasiERANGE, 0, 112); return; }
        guestWrite(Number(outPtr), marshalStat(st, pathStr, modeOverride));
        hs.completeOp(ovPtr, opId, 0, 0, 112);
      });
    }).catch((e) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_link ────────────────────────────────────────────────────────────────
  function path_link(ovPtr, sourcePtr, sourceLen, newPathPtr, newPathLen, flags) {
    const rawNew = Buffer.from(hs.getGuestSlice(Number(newPathPtr), Number(newPathLen))).toString();
    if (hs.mounts && hs.mounts.isReadOnlyTarget(rawNew, hs.cwd)) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const sourcePath = translatePath(Buffer.from(hs.getGuestSlice(Number(sourcePtr), Number(sourceLen))).toString(), hs.cwd);
    const newPath = translatePath(rawNew, hs.cwd);
    const flagBits = Number(flags);
    const opId = hs.registerOp(ovPtr);
    if ((flagBits & ~1) !== 0) {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEINVAL, 0, 0));
      return;
    }

    let sourceOperation = Promise.resolve(sourcePath);
    if ((flagBits & 1) !== 0) {
      sourceOperation = fs.promises.realpath(sourcePath);
    } else if (process.platform === 'win32') {
      sourceOperation = fs.promises.lstat(sourcePath).then((st) => {
        if (st.isSymbolicLink()) {
          const err = new Error('hard links to symbolic links are unsupported on this host');
          err.code = 'ENOTSUP';
          throw err;
        }
        return sourcePath;
      });
    }
    sourceOperation.then((resolvedSource) => fs.promises.link(resolvedSource, newPath)).then(() => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiSuccess, 0, 0));
    }).catch((e) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_symlink ────────────────────────────────────────────────────────────
  function path_symlink(ovPtr, targetPtr, targetLen, linkPathPtr, linkPathLen, targetKind) {
    const rawLink = Buffer.from(hs.getGuestSlice(Number(linkPathPtr), Number(linkPathLen))).toString();
    if (hs.mounts && hs.mounts.isReadOnlyTarget(rawLink, hs.cwd)) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const target = Buffer.from(hs.getGuestSlice(Number(targetPtr), Number(targetLen))).toString();
    const linkPath = translatePath(rawLink, hs.cwd);
    const kind = Number(targetKind);
    const opId = hs.registerOp(ovPtr);
    if (kind < 0 || kind > 2 || !Number.isInteger(kind)) {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEINVAL, 0, 0));
      return;
    }

    let symlinkType = kind === 2 ? 'dir' : 'file';
    let typeOperation = Promise.resolve(symlinkType);
    if (process.platform === 'win32' && kind === 0) {
      let statPath = target;
      if (!path.isAbsolute(statPath)) statPath = path.resolve(path.dirname(linkPath), statPath);
      typeOperation = fs.promises.stat(statPath).then((st) => st.isDirectory() ? 'dir' : 'file').catch((e) => {
        if (e.code === 'ENOENT') return 'file';
        throw e;
      });
    }
    typeOperation.then((type) => fs.promises.symlink(target, linkPath, type)).then(() => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiSuccess, 0, 0));
    }).catch((e) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_readlink ───────────────────────────────────────────────────────────
  function path_readlink(ovPtr, pathPtr, pathLen, outPtr, outLen) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const output = hs.getGuestSlice(Number(outPtr), Number(outLen));
    const umHit = findUserMount(rawPath);
    if (umHit) {
      umHit.server.submitRequest(hs, MOUNT_OP_READLINK, 0, 0n, 0n, Number(outLen) >>> 0, Buffer.from(umHit.relPath), 'readlink', ovPtr, outPtr, outLen, null, false);
      return;
    }
    if (hs.mounts && !hs.mounts.isEmpty()) {
      const res = hs.mounts.resolve(rawPath, hs.cwd, false);
      if (res.errno) {
        writeOverlapped(hs.view, Number(ovPtr), res.errno, 0, 0);
        return;
      }
      if (res.found) {
        if (res.syntheticDir || !res.node || res.node.kind !== 'symlink') {
          writeOverlapped(hs.view, Number(ovPtr), wasiEINVAL, 0, 0);
          return;
        }
        const target = Buffer.from(res.node.target);
        if (target.length > output.length) {
          writeOverlapped(hs.view, Number(ovPtr), wasiERANGE, 0, target.length);
          return;
        }
        output.set(target);
        writeOverlapped(hs.view, Number(ovPtr), wasiSuccess, 0, target.length);
        return;
      }
    }
    const pathStr = translatePath(rawPath, hs.cwd);
    const opId = hs.registerOp(ovPtr);
    fs.promises.readlink(pathStr, { encoding: 'buffer' }).then((target) => {
      if (target.length > output.length) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiERANGE, 0, target.length));
        return;
      }
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        output.set(target);
        hs.completeOp(ovPtr, opId, wasiSuccess, 0, target.length);
      });
    }).catch((e) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_chmod ───────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, pathPtr i32, pathLen i32, mode i32)
  // Go impl is synchronous for chmod; mirror that.
  function path_chmod(ovPtr, pathPtr, pathLen, mode) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    if (hs.mounts && hs.mounts.isReadOnlyTarget(rawPath, hs.cwd)) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const pathStr = translatePath(rawPath, hs.cwd);
    const opId = hs.registerOp(ovPtr);
    const chmod = (targetPath) => fs.chmod(targetPath, Number(mode), (err) => {
      if (!err && process.platform === 'win32') {
        if (!hs.modeOverrides) hs.modeOverrides = new Map();
        hs.modeOverrides.set(normalizeModeOverrideKey(targetPath), Number(mode) & 0o7777);
      }
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0));
    });
    if (process.platform === 'win32') {
      fs.realpath(pathStr, (err, targetPath) => {
        if (err) {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0));
          return;
        }
        chmod(targetPath);
      });
      return;
    }
    chmod(pathStr);
  }

  // ── path_set_times ──────────────────────────────────────────────────────────
  // Signature: (ovPtr, pathPtr, pathLen, atimeSec, atimeNsec,
  //             mtimeSec, mtimeNsec, flags)
  function path_set_times(ovPtr, pathPtr, pathLen, atimeSec, atimeNsec, mtimeSec, mtimeNsec, flags) {
    const pathStr = translatePath(Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString(), hs.cwd);
    const opId = hs.registerOp(ovPtr);
    const flagBits = Number(flags);
    const setAtime = (flagBits & 0x01) !== 0;
    const atimeNow = (flagBits & 0x02) !== 0;
    const setMtime = (flagBits & 0x04) !== 0;
    const mtimeNow = (flagBits & 0x08) !== 0;
    const noFollow = (flagBits & 0x10) !== 0;
    const invalid = (flagBits & ~0x1f) !== 0 ||
      (setAtime && atimeNow) || (setMtime && mtimeNow) ||
      (setAtime && (Number(atimeNsec) < 0 || Number(atimeNsec) >= 1_000_000_000)) ||
      (setMtime && (Number(mtimeNsec) < 0 || Number(mtimeNsec) >= 1_000_000_000));
    if (invalid) {
      hs.enqueue(() => hs.completeOp(Number(ovPtr), opId, wasiEINVAL, 0, 0));
      return;
    }
    // Node/libuv on Windows does not round-trip negative Unix timestamps.
    if (process.platform === 'win32' &&
        ((setAtime && Number(atimeSec) < 0) || (setMtime && Number(mtimeSec) < 0))) {
      hs.enqueue(() => hs.completeOp(Number(ovPtr), opId, wasiENOTSUP, 0, 0));
      return;
    }

    const hasUpdate = setAtime || atimeNow || setMtime || mtimeNow;
    const statFn = noFollow ? fs.promises.lstat : fs.promises.stat;
    const setFn = noFollow ? fs.promises.lutimes : fs.promises.utimes;
    if (noFollow && hasUpdate && typeof setFn !== 'function') {
      hs.enqueue(() => hs.completeOp(Number(ovPtr), opId, wasiENOTSUP, 0, 0));
      return;
    }
    statFn(pathStr, { bigint: true }).then((st) => {
      if (!hasUpdate) return;
      const now = new Date();
      const toSeconds = (sec, nsec) => Number(sec) + Number(nsec) / 1_000_000_000;
      const atime = atimeNow ? now : setAtime ? toSeconds(atimeSec, atimeNsec) : Number(st.atimeNs) / 1_000_000_000;
      const mtime = mtimeNow ? now : setMtime ? toSeconds(mtimeSec, mtimeNsec) : Number(st.mtimeNs) / 1_000_000_000;
      return setFn(pathStr, atime, mtime);
    }).then(() => {
      hs.enqueue(() => hs.completeOp(Number(ovPtr), opId, wasiSuccess, 0, 0));
    }).catch((e) => {
      hs.enqueue(() => hs.completeOp(Number(ovPtr), opId, mapErrno(e), 0, 0));
    });
  }

  // ── path_remove ──────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, pathPtr i32, pathLen i32, flags i32)
  function path_remove(ovPtr, pathPtr, pathLen, flags = 0) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const umHit = findUserMount(rawPath);
    if (umHit) {
      umHit.server.submitRequest(hs, MOUNT_OP_REMOVE, Number(flags) >>> 0, 0n, 0n, 0, Buffer.from(umHit.relPath), 'remove', ovPtr, 0, 0, null, false);
      return;
    }
    if (hs.mounts && hs.mounts.isReadOnlyTarget(rawPath, hs.cwd)) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const pathStr = translatePath(rawPath, hs.cwd);
    const flagBits = Number(flags);
    const isDirRemove = (flagBits === 1 || flagBits === 0x200);
    const opId = hs.registerOp(ovPtr);
    if (flagBits !== 0 && !isDirRemove) {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEINVAL, 0, 0));
      return;
    }
    fs.promises.lstat(pathStr).then((st) => {
      if (isDirRemove && !st.isDirectory()) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiENOTDIR, 0, 0));
        return;
      }
      if (flagBits === 0 && st.isDirectory()) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEISDIR, 0, 0));
        return;
      }
      const removePromise = st.isDirectory()
        ? fs.promises.rmdir(pathStr)
        : fs.promises.unlink(pathStr);
      return removePromise.then(() => {
        if (hs.modeOverrides) hs.modeOverrides.delete(normalizeModeOverrideKey(pathStr));
        hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0));
      });
    }).catch((err) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0));
    });
  }

  // ── path_mkdir ───────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, pathPtr i32, pathLen i32, mode i32)
  function path_mkdir(ovPtr, pathPtr, pathLen, mode) {
    const rawPath = Buffer.from(hs.getGuestSlice(Number(pathPtr), Number(pathLen))).toString();
    const umHit = findUserMount(rawPath);
    if (umHit) {
      umHit.server.submitRequest(hs, MOUNT_OP_MKDIR, Number(mode) >>> 0, 0n, 0n, 0, Buffer.from(umHit.relPath), 'mkdir', ovPtr, 0, 0, null, false);
      return;
    }
    if (hs.mounts && hs.mounts.isReadOnlyTarget(rawPath, hs.cwd)) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const pathStr = translatePath(rawPath, hs.cwd);
    const opId = hs.registerOp(ovPtr);
    fs.mkdir(pathStr, { mode: Number(mode) }, (err) => {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0));
    });
  }

  // ── path_rename ──────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, oldPtr i32, oldLen i32, newPtr i32, newLen i32)
  function path_rename(ovPtr, oldPtr, oldLen, newPtr, newLen) {
    const rawOld = Buffer.from(hs.getGuestSlice(Number(oldPtr), Number(oldLen))).toString();
    const rawNew = Buffer.from(hs.getGuestSlice(Number(newPtr), Number(newLen))).toString();
    const hitOld = findUserMount(rawOld);
    const hitNew = findUserMount(rawNew);
    if (hitOld || hitNew) {
      if (!hitOld || !hitNew || hitOld.server !== hitNew.server) {
        writeOverlapped(hs.view, Number(ovPtr), wasiEACCES, 0, 0);
        return;
      }
      const oldBuf = Buffer.from(hitOld.relPath);
      const newBuf = Buffer.from(hitNew.relPath);
      const payload = Buffer.alloc(4 + oldBuf.length + newBuf.length);
      payload.writeUInt32LE(oldBuf.length, 0);
      oldBuf.copy(payload, 4);
      newBuf.copy(payload, 4 + oldBuf.length);
      hitOld.server.submitRequest(hs, MOUNT_OP_RENAME, 0, 0n, 0n, 0, payload, 'rename', ovPtr, 0, 0, null, false);
      return;
    }
    if (hs.mounts && (hs.mounts.isReadOnlyTarget(rawOld, hs.cwd) || hs.mounts.isReadOnlyTarget(rawNew, hs.cwd))) {
      writeOverlapped(hs.view, Number(ovPtr), wasiEROFS, 0, 0);
      return;
    }
    const oldStr = translatePath(rawOld, hs.cwd);
    const newStr = translatePath(rawNew, hs.cwd);
    const opId = hs.registerOp(ovPtr);
    fs.rename(oldStr, newStr, (err) => {
      if (!err && hs.modeOverrides) {
        const oldKey = normalizeModeOverrideKey(oldStr);
        if (hs.modeOverrides.has(oldKey)) {
          hs.modeOverrides.set(normalizeModeOverrideKey(newStr), hs.modeOverrides.get(oldKey));
          hs.modeOverrides.delete(oldKey);
        }
      }
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0));
    });
  }

  // ── net_open ─────────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, addrPtr i32, addrLen i32, port i32, flags i32)
  // flags bit 0 = connect (1) vs listen (0)
  function ensureServerAcceptQueue(serverState) {
    if (!serverState.acceptWaiters) serverState.acceptWaiters = [];
    if (!serverState.pendingConnections) serverState.pendingConnections = [];
    if (serverState.onConnection) return;
    serverState.onConnection = (socket) => {
      const waiter = serverState.acceptWaiters.shift();
      if (waiter) waiter(socket);
      else serverState.pendingConnections.push(socket);
    };
    serverState.server.on('connection', serverState.onConnection);
  }

  function net_open(ovPtr, addrPtr, addrLen, port, flags) {
    const addr      = Buffer.from(hs.getGuestSlice(Number(addrPtr), Number(addrLen))).toString();
    const iPort     = Number(port);
    const isConnect = (Number(flags) & 1) !== 0;
    const isUDP      = (Number(flags) & (1 << 2)) !== 0;
    const opId = hs.registerOp(ovPtr);

    if (isUDP) {
      let socket;
      try {
        socket = dgram.createSocket(net.isIP(addr) === 6 ? 'udp6' : 'udp4');
      } catch (e) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0n));
        return;
      }

      let hItem = null;
      const onError = (e) => {
        if (hItem) {
          hItem.error = e;
          if (hItem.readWaiter) hItem.readWaiter(e);
          return;
        }
        socket.removeListener('connect', onConnect);
        socket.removeListener('listening', onListening);
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0n));
        try { socket.close(); } catch {}
      };
      const onMessage = (message) => {
        if (hItem.readWaiter) {
          hItem.readWaiter(null, Buffer.from(message));
        } else {
          hItem.messages.push(Buffer.from(message));
        }
      };
      const onConnect = () => finishOpen(0);
      const onListening = () => {
        const address = socket.address();
        finishOpen(address && typeof address === 'object' ? address.port : iPort);
      };
      const finishOpen = (boundPort) => {
        if (!hs.isOpActive(ovPtr, opId)) {
          try { socket.close(); } catch {}
          return;
        }
        hItem = {
          type: 'udp',
          socket,
          messages: [],
          readWaiter: null,
          error: null,
        };
        socket.on('message', onMessage);
        const h = hs.allocHandle(hItem);
        if (h === null) {
          try { socket.close(); } catch {}
          hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiENOMEM, 0, 0n));
          return;
        }
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) {
            hs.freeHandle(h);
            return;
          }
          hs.completeOp(ovPtr, opId, 0, boundPort, h);
        });
      };

      socket.on('error', onError);
      hs.setOpCanceler(ovPtr, opId, () => {
        socket.removeListener('connect', onConnect);
        socket.removeListener('listening', onListening);
        try { socket.close(); } catch {}
      });
      if (isConnect) {
        socket.once('connect', onConnect);
        socket.connect(iPort, addr);
      } else {
        socket.once('listening', onListening);
        if (addr) socket.bind(iPort, addr);
        else socket.bind(iPort);
      }
      return;
    }

    if (isConnect) {
      const socket = net.createConnection({ host: addr, port: iPort });
      let hItem = null;
      const onData = (chunk) => {
        if (!hItem.leftovers) hItem.leftovers = chunk;
        else hItem.leftovers = Buffer.concat([hItem.leftovers, chunk]);
        if (hItem.onData) hItem.onData();
      };
      const onEnd = () => {
        hItem.closed = true;
        if (hItem.onData) hItem.onData();
      };
      const onError = (e) => {
        if (hItem) {
          hItem.error = e;
          if (hItem.onData) hItem.onData();
          return;
        }
        socket.removeListener('connect', onConnect);
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0n));
      };
      const onConnect = () => {
        hItem = { type: 'socket', socket, leftovers: null, onData: null, closed: false, error: null };
        socket.on('data', onData);
        socket.on('end', onEnd);
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) {
            socket.destroy();
            return;
          }
          const h = hs.allocHandle(hItem);
          hs.completeOp(ovPtr, opId, 0, 0, h);
        });
      };
      hs.setOpCanceler(ovPtr, opId, () => {
        socket.removeListener('connect', onConnect);
        if (hItem) {
          socket.removeListener('data', onData);
          socket.removeListener('end', onEnd);
        }
        socket.destroy();
      });
      socket.once('connect', onConnect);
      socket.on('error', onError);
    } else {
      const server = net.createServer();
      const serverState = { type: 'server', server };
      ensureServerAcceptQueue(serverState);
      const onListening = () => {
        const address = server.address();
        const boundPort = (address && typeof address === 'object' && address.port) ? address.port : iPort;
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) {
            server.close();
            return;
          }
          const h = hs.allocHandle(serverState);
          hs.completeOp(ovPtr, opId, 0, boundPort, h);
        });
      };
      const onError = (e) => {
        server.removeListener('listening', onListening);
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
      };
      hs.setOpCanceler(ovPtr, opId, () => {
        server.removeListener('listening', onListening);
        server.close();
      });
      server.once('error', onError);
      server.once('listening', onListening);
      server.listen(iPort, addr);
    }
  }

  // ── net_accept ───────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, listenHandle i64)
  function net_accept(ovPtr, listenHandle) {
    const h = hs.getHandle(listenHandle);
    if (!h) {
      writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0);
      return;
    }
    if (h.type !== 'server') { writeOverlapped(hs.view, ovPtr, wasiEINVAL, 0, 0); return; }
    ensureServerAcceptQueue(h);
    const opId = hs.registerOp(ovPtr);
    const onConnection = (socket) => {
      cleanup();
      if (!hs.isOpActive(ovPtr, opId)) {
        socket.destroy();
        return;
      }
      const shItem = { type: 'socket', socket, leftovers: null, onData: null, closed: false, error: null };
      socket.on('data', (chunk) => {
        if (!shItem.leftovers) shItem.leftovers = chunk;
        else shItem.leftovers = Buffer.concat([shItem.leftovers, chunk]);
        if (shItem.onData) shItem.onData();
      });
      socket.on('end', () => {
        shItem.closed = true;
        if (shItem.onData) shItem.onData();
      });
      socket.on('error', (err) => {
        shItem.error = err;
        if (shItem.onData) shItem.onData();
      });
      const sh = hs.allocHandle(shItem);
      hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, sh));
    };
    const onError = (e) => {
      cleanup();
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
    };
    const cleanup = () => {
      const waiterIndex = h.acceptWaiters.indexOf(onConnection);
      if (waiterIndex !== -1) h.acceptWaiters.splice(waiterIndex, 1);
      h.server.removeListener('error', onError);
    };
    hs.setOpCanceler(ovPtr, opId, cleanup);
    h.server.once('error', onError);
    const pending = h.pendingConnections.shift();
    if (pending) onConnection(pending);
    else h.acceptWaiters.push(onConnection);
  }

  // ── net_lookup ───────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, namePtr i32, nameLen i32, bufPtr i32, bufLen i32)
  function net_lookup(ovPtr, namePtr, nameLen, bufPtr, bufLen) {
    const name = Buffer.from(hs.getGuestSlice(Number(namePtr), Number(nameLen))).toString();
    const opId = hs.registerOp(ovPtr);
    if (name.length === 0) {
      hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEINVAL, 0, 0));
      return;
    }
    dns.lookup(name, { all: true }, (err, addresses) => {
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        if (err) { hs.completeOp(ovPtr, opId, mapErrno(err), 0, 0); return; }

        const entries = [];
        for (const a of addresses) {
          if (a.family === 4) {
            const parts = a.address.split('.').map(Number);
            entries.push({ af: 4, data: Buffer.from(parts) });
          } else if (a.family === 6) {
            try {
              // Simple IPv6 parser
              let ip = a.address;
              const ipv4Tail = ip.match(/:(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
              if (ipv4Tail) {
                const octets = ipv4Tail.slice(1).map(Number);
                if (octets.some(octet => octet > 255)) continue;
                const highWord = ((octets[0] << 8) | octets[1]).toString(16);
                const lowWord = ((octets[2] << 8) | octets[3]).toString(16);
                ip = `${ip.slice(0, ipv4Tail.index)}:${highWord}:${lowWord}`;
              }
              if (ip.includes('::')) {
                const [pre, post] = ip.split('::').map(s => s ? s.split(':') : []);
                const mid = new Array(8 - (pre.length + post.length)).fill('0');
                ip = [...pre, ...mid, ...post].join(':');
              }
              const parts = ip.split(':');
              const buf = Buffer.alloc(16);
              for (let i = 0; i < 8; i++) buf.writeUInt16BE(parseInt(parts[i] || '0', 16), i * 2);
              entries.push({ af: 6, data: buf });
            } catch (_) {}
          }
        }

        const N = entries.length;
        let dataBytes = 0;
        for (const e of entries) dataBytes += e.data.length;
        const totalSize = 4 + 4 + N + dataBytes;
        const payload = Buffer.alloc(totalSize);
        payload.writeUInt32LE(totalSize, 0);
        payload.writeUInt32LE(N, 4);
        let off = 8;
        for (const e of entries) payload[off++] = e.af;
        for (const e of entries) {
          e.data.copy(payload, off);
          off += e.data.length;
        }

        const toWrite = Math.min(Number(bufLen), payload.length);
        if (toWrite > 0) guestWrite(Number(bufPtr), payload.slice(0, toWrite));
        hs.completeOp(ovPtr, opId, 0, 0, BigInt(totalSize));
      });
    });
  }

  // ── net_cert_verify ──────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, namePtr i32, nameLen i32, chainPtr i32, chainLen i32)
  function net_cert_verify(ovPtr, namePtr, nameLen, chainPtr, chainLen) {
    const name = Buffer.from(hs.getGuestSlice(Number(namePtr), Number(nameLen))).toString();
    const chainBuf = Buffer.from(hs.getGuestSlice(Number(chainPtr), Number(chainLen)));
    const opId = hs.registerOp(ovPtr);

    Promise.resolve().then(() => {
      try {
        if (chainBuf.length < 4) throw { code: 'EINVAL' };
        const count = chainBuf.readUInt32LE(0);
        if (count === 0) throw { code: 'EINVAL' };

        const headerSize = 4 + 4 * count;
        if (chainBuf.length < headerSize) throw { code: 'EINVAL' };

        const certs = [];
        let off = headerSize;
        for (let i = 0; i < count; i++) {
          const dlen = chainBuf.readUInt32LE(4 + 4 * i);
          if (off + dlen > chainBuf.length) throw { code: 'EINVAL' };
          const der = chainBuf.slice(off, off + dlen);
          try {
            certs.push(new crypto.X509Certificate(der));
          } catch (_) {
            throw { code: 'EINVAL' };
          }
          off += dlen;
        }

        const now = new Date();
        const leaf = certs[0];

        // 1. Check hostname
        if (!leaf.checkHost(name)) {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0n));
          return;
        }

        // 2. Verify all certs in provided chain are currently valid
        for (const cert of certs) {
          if (now < new Date(cert.validFrom) || now > new Date(cert.validTo)) {
            hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0n));
            return;
          }
        }

        // 3. Verify the chain links (each cert signed by the next)
        for (let i = 0; i < certs.length - 1; i++) {
          if (!certs[i].verify(certs[i + 1].publicKey)) {
            hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, 0n));
            return;
          }
        }

        // 4. Verify the anchor (last cert in chain signed by a trusted root)
        const last = certs[certs.length - 1];
        const roots = getRootCerts();
        let verified = false;

        // Check if last is signed by a root
        for (const root of roots) {
          if (last.issuer === root.subject) {
            if (last.verify(root.publicKey)) {
              verified = true;
              break;
            }
          }
        }

        // Or if last IS a root we trust (self-signed)
        if (!verified && last.subject === last.issuer) {
          for (const root of roots) {
            if (last.fingerprint === root.fingerprint) {
              verified = true;
              break;
            }
          }
        }

        hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, verified ? 1n : 0n));
      } catch (e) {
        hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0n));
      }
    });
  }

  // ── process_spawn ────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, cfgPtr i32, cfgLen i32)
  // Wire protocol: NUL-separated bytes.  Four sections separated by empty tokens:
  //   section 0: [program, arg1, arg2, ...]
  //   section 1: env overrides ("KEY=VALUE")
  //   section 2: cwd (first non-empty token)
  //   section 3: stdio specs ("inherit"|"pipe"|"null"|"fd:<handle>")
  function process_spawn(ovPtr, cfgPtr, cfgLen) {
    const cfg   = Buffer.from(hs.getGuestSlice(Number(cfgPtr), Number(cfgLen)));
    const opId  = hs.registerOp(ovPtr);

    // Parse
    const parts = [];
    let start = 0;
    for (let i = 0; i < cfg.length; i++) {
      if (cfg[i] === 0) { parts.push(cfg.slice(start, i)); start = i + 1; }
    }
    if (start < cfg.length) parts.push(cfg.slice(start));

    if (parts.length === 0 || parts[0].length === 0) {
      hs.completeOp(ovPtr, opId, wasiEINVAL, 0, 0); return;
    }

    const rawProgram = parts[0].toString();
    const program = /[\\/]/.test(rawProgram)
      ? translatePath(rawProgram, hs.cwd)
      : translatePath(rawProgram);
    const sections = [[], [], [], []];
    let secIdx = 0;
    for (let i = 1; i < parts.length; i++) {
      if (parts[i].length === 0) { if (++secIdx > 3) break; continue; }
      sections[secIdx].push(parts[i].toString());
    }

    const spawnArgs   = sections[0];
    const envOverrides = sections[1];
    const cwd         = sections[2][0] ? translatePath(sections[2][0], hs.cwd) : hs.cwd;
    const stdioSpecs  = sections[3];

    // Merge env
    let envObj = { ...hs.env };
    for (const kv of envOverrides) {
      const eq = kv.indexOf('=');
      if (eq > 0) envObj[kv.slice(0, eq)] = kv.slice(eq + 1);
    }
    envObj = guestRuntimeEnvForWasm(envObj);

    {
      const launchKwemuOrHost = (resolvedKw) => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        let targetWasmBytes = null;
        if (resolvedKw.isWasm && resolvedKw.wasmBytes) {
          targetWasmBytes = resolvedKw.wasmBytes;
        } else if (resolvedKw.isArm64 && hs.kwemuWasm) {
          targetWasmBytes = hs.kwemuWasm;
        }
        if (!targetWasmBytes) {
          fallbackToHostSpawn();
          return;
        }
        const kwArgs = [resolvedKw.program, ...resolvedKw.args];
        let stdinStream = hs.stdin;
        let stdoutStream = hs.stdout;
        let stderrStream = hs.stderr;
        let inHandle = 0n;
        let outHandle = 0n;
        let errHandle = 0n;
        let ptyHandle = 0n;
        let ptyHandleObj = null;
        let childTerminalSize = null;
        let childTerminalHandles = null;
        const inheritedStdinRawMode = stdinStream === hs.stdin && hs.stdin.isTTY
          ? hs.stdin.isRaw
          : undefined;
        let childEnv = envObj;
        const ptySpec = stdioSpecs.find(s => s === 'pty' || s.startsWith('pty:'));
        if (ptySpec) {
          let ptyCols = hs.terminalSize ? hs.terminalSize.cols : 80;
          let ptyRows = hs.terminalSize ? hs.terminalSize.rows : 24;
          if (ptySpec.startsWith('pty:')) {
            const parts = ptySpec.slice(4).split(',');
            if (parts.length >= 2) {
              ptyCols = parseInt(parts[0], 10) || ptyCols;
              ptyRows = parseInt(parts[1], 10) || ptyRows;
            }
            if (parts.length >= 3 && parts[2]) {
              childEnv = { ...childEnv, TERM: parts[2] };
            }
          }
          const p2c = new PassThrough();
          const c2p = new PassThrough();
          stdinStream = p2c;
          stdoutStream = c2p;
          stderrStream = c2p;
          ptyHandleObj = {
            type: 'stream_pipe',
            stream: c2p,
            inputStream: p2c,
            cols: ptyCols,
            rows: ptyRows,
            resize: null
          };
          ptyHandle = hs.allocHandle(ptyHandleObj);
          outHandle = ptyHandle;
          childTerminalSize = { cols: ptyCols, rows: ptyRows };
          childTerminalHandles = [0n, 1n, 2n];
        } else {
          if (stdioSpecs[0] === 'pipe') {
            const p = new PassThrough();
            stdinStream = p;
            inHandle = hs.allocHandle({ type: 'pipe_w', stream: p });
          } else if (stdioSpecs[0] === 'null') {
            const p = new PassThrough();
            p.end();
            stdinStream = p;
          }
          if (stdioSpecs[1] === 'pipe') {
            const p = new PassThrough();
            stdoutStream = p;
            outHandle = hs.allocHandle({ type: 'pipe_r', stream: p });
          } else if (stdioSpecs[1] === 'null') {
            stdoutStream = new PassThrough();
            stdoutStream.resume();
          }
          if (stdioSpecs[2] === 'pipe') {
            const p = new PassThrough();
            stderrStream = p;
            errHandle = hs.allocHandle({ type: 'pipe_r', stream: p });
          } else if (stdioSpecs[2] === 'null') {
            stderrStream = new PassThrough();
            stderrStream.resume();
          }
        }

        const exitListeners = new Set();
        let exited = false;
        let exitCodeVal = 0;
        const childHost = createNodeWashmhost({
          args: kwArgs,
          env: childEnv,
          cwd,
          stdin: stdinStream,
          stdout: stdoutStream,
          stderr: stderrStream,
          terminalSize: childTerminalSize || undefined,
          terminalHandles: childTerminalHandles || undefined,
          mounts: hs.mounts,
          userMounts: hs.userMounts,
          kwemuWasm: hs.kwemuWasm,
          nodeWasm: hs.nodeWasm,
          cachedNodeModulePromise: hs.cachedNodeModulePromise,
          brotWasm: hs.brotWasm,
        });
        if (ptyHandleObj) {
          ptyHandleObj.resize = (c, r) => {
            ptyHandleObj.cols = c;
            ptyHandleObj.rows = r;
            childHost.resize(c, r);
          };
        }
        const fakeCp = {
          once(ev, fn) {
            if (ev !== 'exit') return;
            if (exited) { queueMicrotask(() => fn(exitCodeVal, null)); return; }
            exitListeners.add(fn);
          },
          removeListener(ev, fn) {
            if (ev === 'exit') exitListeners.delete(fn);
          },
          kill() {
            childHost.requestExit(130);
          }
        };
        const childHandle = hs.allocHandle({ type: 'child', cp: fakeCp });
        const restoreInheritedStdinMode = () => {
          if (typeof inheritedStdinRawMode === 'boolean' &&
              hs.stdin.isTTY &&
              typeof hs.stdin.setRawMode === 'function') {
            hs.stdin.setRawMode(inheritedStdinRawMode);
          }
        };
        const runPromise = (hs.nodeWasm && targetWasmBytes === hs.nodeWasm)
          ? (hs.cachedNodeModulePromise || (hs.cachedNodeModulePromise = WebAssembly.compile(hs.nodeWasm))).then((mod) => childHost.run(mod))
          : childHost.run(targetWasmBytes);
        runPromise.then(
          (code) => {
            exited = true;
            exitCodeVal = Number(code) || 0;
            restoreInheritedStdinMode();
            if (stdoutStream !== hs.stdout && typeof stdoutStream.end === 'function') stdoutStream.end();
            if (stderrStream !== hs.stderr && stderrStream !== stdoutStream && typeof stderrStream.end === 'function') stderrStream.end();
            for (const fn of exitListeners) fn(exitCodeVal, null);
            exitListeners.clear();
          },
          (err) => {
            exited = true;
            exitCodeVal = 1;
            restoreInheritedStdinMode();
            const msg = `[washmhost/kwemu] child failed: ${err && err.message ? err.message : err}\n`;
            console.error(msg.trimEnd());
            if (stderrStream && typeof stderrStream.write === 'function' && !stderrStream.destroyed && !stderrStream.writableEnded) {
              try { stderrStream.write(msg); } catch (_) {}
            }
            if (stdoutStream !== hs.stdout && typeof stdoutStream.end === 'function') stdoutStream.end();
            if (stderrStream !== hs.stderr && stderrStream !== stdoutStream && typeof stderrStream.end === 'function') stderrStream.end();
            for (const fn of exitListeners) fn(1, null);
            exitListeners.clear();
          }
        );
        hs.enqueue(() => {
          if (!hs.isOpActive(ovPtr, opId)) return;
          hs.activeOps.delete(ovPtr);
          hs.pendingCount--;
          const v = hs.view;
          writeOverlapped(v, Number(ovPtr), 0, 0, childHandle);
          v.setBigUint64(Number(ovPtr) + 24, childHandle, true);
          v.setBigUint64(Number(ovPtr) + 32, ptyHandle, true);
          v.setBigUint64(Number(ovPtr) + 40, inHandle, true);
          v.setBigUint64(Number(ovPtr) + 48, outHandle, true);
          v.setBigUint64(Number(ovPtr) + 56, errHandle, true);
        });
      };

      resolveExecutableForKwemuAsync(rawProgram, spawnArgs, cwd, envObj, hs.mounts).then(
        (resolvedKw) => launchKwemuOrHost(resolvedKw),
        () => {
          if (hs.isOpActive(ovPtr, opId)) fallbackToHostSpawn();
        }
      );
      return;
    }

    fallbackToHostSpawn();
    function fallbackToHostSpawn() {
    const ptySpec = stdioSpecs.find(spec => spec === 'pty' || spec.startsWith('pty:'));
    if (ptySpec) {
      let cols = 80;
      let rows = 24;
      if (ptySpec.startsWith('pty:')) {
        const [colsText, rowsText, term] = ptySpec.slice(4).split(',');
        const parsedCols = Number.parseInt(colsText, 10);
        const parsedRows = Number.parseInt(rowsText, 10);
        if (Number.isFinite(parsedCols) && parsedCols > 0) cols = parsedCols;
        if (Number.isFinite(parsedRows) && parsedRows > 0) rows = parsedRows;
        if (term) envObj.TERM = term;
      }

      const startPty = ptyProgram => {
      if (!ptyAddon) {
        hs.completeOp(ovPtr, opId, wasiENOSYS, 0, 0);
        return;
      }

      let addon;
      try {
        addon = loadPtyAddon();
      } catch (error) {
        L('[pty] failed to load native addon:', error);
        hs.completeOp(ovPtr, opId, wasiEIO, 0, 0);
        return;
      }

      const envEntries = Object.keys(envObj)
        .sort((a, b) => {
          const upperA = a.toUpperCase();
          const upperB = b.toUpperCase();
          return upperA < upperB ? -1 : upperA > upperB ? 1 : 0;
        })
        .map(key => `${key}=${envObj[key]}`);
      const nativeConfig = [
        ptyProgram, ...spawnArgs, '',
        ...envEntries, '',
        cwd, '',
        ...stdioSpecs, '',
      ].join('\0');

      let nativeResult;
      try {
        nativeResult = addon.spawn(nativeConfig, cols, rows);
      } catch (error) {
        L('[pty] native spawn failed:', error);
        hs.completeOp(ovPtr, opId, wasiEIO, 0, 0);
        return;
      }
      if (typeof nativeResult !== 'string') {
        hs.completeOp(ovPtr, opId, mapPtyError(Number(nativeResult)), 0, 0);
        return;
      }

      const resultFields = nativeResult.split('|');
      const [idText, pidText, readFdText, writeFdText, inputPath, outputPath] = resultFields;
      const nativeId = Number(idText);
      const pid = Number(pidText);
      const readFd = Number(readFdText);
      const writeFd = Number(writeFdText);
      if (resultFields.length !== 6 || nativeId <= 0 || nativeId > 32 || !Number.isSafeInteger(nativeId) ||
          !Number.isSafeInteger(pid) || !Number.isInteger(readFd) || !Number.isInteger(writeFd) ||
          inputPath == null || outputPath == null) {
        L('[pty] invalid native spawn response:', nativeResult);
        if (Number.isSafeInteger(nativeId) && nativeId > 0) {
          addon.closePty(nativeId);
          addon.closeChild(nativeId);
        }
        hs.completeOp(ovPtr, opId, wasiEIO, 0, 0);
        return;
      }

      let outputStream;
      let inputStream;
      try {
        if (process.platform === 'win32') {
          outputStream = fs.createReadStream(outputPath);
          inputStream = fs.createWriteStream(inputPath);
        } else {
          outputStream = fs.createReadStream(null, { fd: readFd, autoClose: false });
          inputStream = fs.createWriteStream(null, { fd: writeFd, autoClose: false });
        }
      } catch (error) {
        L('[pty] failed to create PTY streams:', error);
        addon.signal(nativeId, 9);
        addon.closePty(nativeId);
        addon.closeChild(nativeId);
        hs.completeOp(ovPtr, opId, mapErrno(error), 0, 0);
        return;
      }

      const pty = {
        type: 'pty',
        addon,
        nativeId,
        pid,
        stream: outputStream,
        inputStream,
        cols,
        rows,
        leftovers: null,
        onData: null,
        closed: false,
        error: null,
        inputError: null,
        ptyEioIsEof: process.platform !== 'win32',
      };
      outputStream.on('end', () => {
        pty.closed = true;
        if (pty.onData) pty.onData();
      });
      outputStream.on('error', error => {
        pty.error = error;
        if (pty.onData) pty.onData();
      });
      inputStream.on('error', error => {
        pty.inputError = error;
        L('[pty] input stream failed:', error);
      });

      const childHandle = hs.allocHandle({
        type: 'pty_child',
        addon,
        nativeId,
        pid,
      });
      const ptyHandle = hs.allocHandle(pty);
      const resultExt = childHandle | (ptyHandle << 32n);
      hs.enqueue(() => hs.completeOpExtended(
        ovPtr, opId, 0, 0, resultExt, childHandle, ptyHandle,
      ));
      };
      if (process.platform === 'win32') {
        startPty(program);
      } else {
        resolvePtyProgram(program, envObj, cwd).then(startPty, error => {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(error), 0, 0));
        });
      }
      return;
    }

    // Set up stdio
    const pipePairs = [];
    const stdioArr  = [];
    const retainedHandles = [];
    for (let i = 0; i < stdioSpecs.length; i++) {
      const spec = stdioSpecs[i];
      if (spec === 'inherit') {
        stdioArr.push(i === 0 ? hs.stdin : i === 1 ? hs.stdout : hs.stderr);
      } else if (spec === 'pipe') {
        const p = new PassThrough();
        // parent side: for stdin slot, parent writes; for stdout/stderr, parent reads
        if (i === 0) {
          const wh = hs.allocHandle({ type: 'pipe_w', stream: p });
          pipePairs.push(wh);
          stdioArr.push(p);           // child reads from p
        } else {
          const rh = hs.allocHandle({ type: 'pipe_r', stream: p });
          pipePairs.push(rh);
          stdioArr.push(p);           // child writes to p
        }
      } else if (spec === 'null') {
        stdioArr.push('ignore');
      } else if (spec.startsWith('fd:')) {
        const fh = BigInt(spec.slice(3));
        const fhItem = hs.getHandle(fh);
        if (fhItem && fhItem.type === 'file') {
          stdioArr.push(i === 0
            ? fs.createReadStream(fhItem.path)
            : fs.createWriteStream(fhItem.path, { flags: 'a' }));
        }
        else if (fhItem && ((i === 0 && fhItem.type === 'pipe_r') ||
            (i > 0 && fhItem.type === 'pipe_w'))) {
          const retained = hs.retainHandle(fh);
          if (retained) {
            retainedHandles.push(retained);
            stdioArr.push(fhItem.stream);
          } else {
            stdioArr.push('ignore');
          }
        }
        else stdioArr.push('ignore');
      } else {
        stdioArr.push('ignore');
      }
    }
    if (stdioArr.length === 0) {
      stdioArr.push(hs.stdin, hs.stdout, hs.stderr);
    }

    // Pack pipe handles into reserved (up to 4, 16 bits each)
    let pipePackedRes = 0n;
    for (let j = 0; j < pipePairs.length && j < 4; j++) {
      pipePackedRes |= (pipePairs[j] & 0xFFFFn) << BigInt(j * 16);
    }

    let cp;
    const releaseRetainedHandles = () => {
      for (const handle of retainedHandles.splice(0)) hs.releaseHandle(handle);
    };
    try {
      cp = child_process.spawn(program, spawnArgs, {
        cwd,
        env:   envObj,
        stdio: stdioArr.map(s => typeof s === 'string' ? s : 'pipe'),
      });
      cp.once('close', releaseRetainedHandles);
      // Wire up passthrough pipes to child stdio streams
      for (let i = 0; i < stdioArr.length; i++) {
        if (typeof stdioArr[i] !== 'string') {
          const isSharedStdio = stdioArr[i] === hs.stdin || stdioArr[i] === hs.stdout || stdioArr[i] === hs.stderr;
          if (i === 0 && cp.stdin)   stdioArr[i].pipe(cp.stdin, { end: !isSharedStdio });
          else if (cp.stdio[i])      cp.stdio[i].pipe(stdioArr[i], { end: !isSharedStdio });
        }
      }
    } catch (e) {
      releaseRetainedHandles();
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(e), 0, 0));
      return;
    }

    let spawnResolved = false;
    const cleanupSpawnPipes = () => {
      releaseRetainedHandles();
      for (const handle of pipePairs) hs.freeHandle(handle);
    };
    const onSpawn = () => {
      if (spawnResolved) return;
      spawnResolved = true;
      const ch = hs.allocHandle({ type: 'child', cp });
      // resultExt = (pipeHandles << 32) | childHandle
      const extResult = ch | (pipePackedRes << 32n);
      hs.enqueue(() => {
        if (!hs.isOpActive(ovPtr, opId)) {
          try { cp.kill('SIGKILL'); } catch (_) {}
          hs.freeHandle(ch);
          for (const handle of pipePairs) hs.freeHandle(handle);
          return;
        }
        hs.completeOp(ovPtr, opId, 0, 0, extResult);
      });
    };
    const onSpawnError = error => {
      if (spawnResolved) {
        L('[process] child process error:', error);
        return;
      }
      spawnResolved = true;
      cp.removeListener('spawn', onSpawn);
      cleanupSpawnPipes();
      hs.enqueue(() => hs.completeOp(ovPtr, opId, mapErrno(error), 0, 0));
    };
    cp.once('spawn', onSpawn);
    cp.on('error', onSpawnError);
    cp.once('close', () => {
      cp.removeListener('error', onSpawnError);
      releaseRetainedHandles();
    });
  // Close fallbackToHostSpawn() helper
    }
  }

  // ── process_pipe ─────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32)
  // Creates a pipe: returns resultExt = (writeHandle << 32) | readHandle
  function process_pipe(ovPtr) {
    const r = new PassThrough();
    const w = new PassThrough();
    w.on('error', () => {});
    r.on('close', () => {
      if (!w.destroyed) {
        const err = new Error('broken pipe');
        err.code = 'EPIPE';
        w.destroy(err);
      }
    });
    w.pipe(r);
    const rh = hs.allocHandle({ type: 'pipe_r', stream: r });
    const wh = hs.allocHandle({ type: 'pipe_w', stream: w, peerRead: r });
    writeOverlapped(hs.view, ovPtr, 0, 0, (wh << 32n) | rh);
  }

  // ── process_wait ─────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, handle i64)
  // Returns resultExt = (exitCode << 32) | exitCode
  function process_wait(ovPtr, handle) {
    const h = hs.getHandle(handle);
    if (!h || (h.type !== 'child' && h.type !== 'pty_child')) {
      writeOverlapped(hs.view, ovPtr, wasiEBADF, 0, 0);
      return;
    }
    const opId = hs.registerOp(ovPtr);
    if (h.type === 'pty_child') {
      let pollTimer = null;
      const pollChild = () => {
        if (!hs.isOpActive(ovPtr, opId)) return;
        let status;
        try {
          status = h.addon.poll(h.nativeId);
        } catch (error) {
          L('[pty] process poll failed:', error);
          hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEIO, 0, 0));
          return;
        }
        if (typeof status !== 'bigint') {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEIO, 0, 0));
          return;
        }
        if (status === 0n) {
          pollTimer = setTimeout(pollChild, 10);
          return;
        }
          if ((status >> 63n) !== 0n) {
          const errorCode = Number(-BigInt.asIntN(64, status));
          hs.enqueue(() => hs.completeOp(ovPtr, opId, mapPtyError(errorCode), 0, 0));
          return;
        }
        if ((status >> 32n) !== 1n) {
          hs.enqueue(() => hs.completeOp(ovPtr, opId, wasiEIO, 0, 0));
          return;
        }
        const exitCode = status & 0xFFFFFFFFn;
        hs.enqueue(() => hs.completeOp(
          ovPtr, opId, 0, 0, (exitCode << 32n) | exitCode,
        ));
      };
      hs.setOpCanceler(ovPtr, opId, () => {
        if (pollTimer !== null) clearTimeout(pollTimer);
      });
      pollChild();
      return;
    }
    const onExit = (code, signal) => {
      const exitCode = code != null ? code : (signal ? 1 : 0);
      const ec = BigInt(exitCode >>> 0);
      hs.enqueue(() => hs.completeOp(ovPtr, opId, 0, 0, (ec << 32n) | ec));
    };
    hs.setOpCanceler(ovPtr, opId, () => h.cp.removeListener('exit', onExit));
    h.cp.once('exit', onExit);
  }

  // ── process_signal ───────────────────────────────────────────────────────────
  // Signature: (handle i64, signum i32)
  function process_signal(handle, signum) {
    const h = hs.getHandle(handle);
    if (!h) return;
    if (h.type === 'pty_child') {
      const status = h.addon.signal(h.nativeId, Number(signum));
      if (status !== 0) L('[pty] process signal failed:', status);
      return;
    }
    if (h.type !== 'child') return;
    const sigMap = { 2: 'SIGINT', 9: 'SIGKILL', 15: 'SIGTERM' };
    const sig = sigMap[Number(signum)];
    if (sig) try { h.cp.kill(sig); } catch (_) {}
  }

  // ── signal_wait ──────────────────────────────────────────────────────────────
  // Signature: (ovPtr i32, signum i32)
  function signal_wait(ovPtr, signum) {
    const sn = Number(signum);
    let waiters = hs.signalWaiters.get(sn);
    if (!waiters) {
      waiters = new Map();
      hs.signalWaiters.set(sn, waiters);
    }
    const opId = hs.registerOp(ovPtr, () => {
      const current = hs.signalWaiters.get(sn);
      if (current) {
        current.delete(ovPtr);
        if (current.size === 0) hs.signalWaiters.delete(sn);
      }
    });
    waiters.set(ovPtr, opId);
  }

  // ── process_exit ─────────────────────────────────────────────────────────────
  // Signature: (code i32, reqPtr i32) -> i32
  function process_exit(code, reqPtr) {
    if (Number(reqPtr) !== 0) return 52; // ERROR_UNSUPPORTED in Node host
    hs.exitGuest(code);
    return 0;
  }

  // ── tty_set_mode ─────────────────────────────────────────────────────────────
  // Signature: (handle i64, mode i32)
  // mode 1 = raw, 0 = normal
  function tty_set_mode(handle, mode) {
    const h = hs.getHandle(handle);
    if (handle === 0n && h && h.stream.isTTY && typeof h.stream.setRawMode === 'function') {
      h.stream.setRawMode(Number(mode) === 1);
    }
  }

  // ── tty_get_size ─────────────────────────────────────────────────────────────
  // Signature: (handle i64) -> i32  (width << 16) | height
  function tty_get_size(handle) {
    const h = hs.getHandle(handle);
    if (h && h.type === 'pty') return (h.cols << 16) | h.rows;
    if (h && h.type === 'stream_pipe' && h.cols && h.rows) return (h.cols << 16) | h.rows;
    if (h && h.type === 'stdio' &&
        (h.stream.isTTY || (hs.terminalHandles && hs.terminalHandles.has(BigInt(handle))))) {
      const cols = hs.terminalSize ? hs.terminalSize.cols : (h.stream.columns || 80);
      const rows = hs.terminalSize ? hs.terminalSize.rows : (h.stream.rows || 24);
      return (cols << 16) | rows;
    }
    return (80 << 16) | 24;
  }

  function tty_set_size(handle, cols, rows) {
    const h = hs.getHandle(handle);
    if (!h) return wasiEBADF;
    if (h.type === 'pty') {
      const status = h.addon.resize(h.nativeId, Number(cols), Number(rows));
      if (status === 0) {
        h.cols = Number(cols);
        h.rows = Number(rows);
        return wasiSuccess;
      }
      return mapPtyError(status);
    }
    if (h.type === 'stream_pipe' && typeof h.resize === 'function') {
      h.resize(Number(cols), Number(rows));
      return wasiSuccess;
    }
    if (h.type === 'stdio' &&
        (h.stream.isTTY || (hs.terminalHandles && hs.terminalHandles.has(BigInt(handle))))) {
      if (hs.terminalSize) hs.terminalSize = { cols: Number(cols), rows: Number(rows) };
      return wasiSuccess;
    }
    return wasiENOTTY;
  }

  // ── fd_isatty ────────────────────────────────────────────────────────────────
  // Signature: (fd i32) -> i32
  function fd_isatty(fd) {
    const h = hs.getHandle(BigInt(Number(fd)));
    return h && h.type === 'stdio' &&
      (h.stream.isTTY || (hs.terminalHandles && hs.terminalHandles.has(BigInt(Number(fd))))) ? 1 : 0;
  }

  // ── get_platform_info ────────────────────────────────────────────────────────
  // Signature: (ptr i32, len i32) -> i32 errno
  // 1264-byte binary struct — mirrors env_utils.go layout
  function get_platform_info(ptr, maxLen) {
    const structSize = 1328;
    const cap = Number(maxLen);
    if (cap < structSize) return wasiE2BIG;

    const buf = Buffer.alloc(structSize);

    // Flags (bit 0: case-sensitive FS)
    const isWindows = process.platform === 'win32';
    const isDarwin  = process.platform === 'darwin';
    const osName = isWindows ? 'windows' :
      process.platform === 'sunos' ? 'solaris' : process.platform;
    const caseSens  = (!isWindows && !isDarwin) ? 1 : 0;
    buf.writeUInt32LE(caseSens, 0);

    // Path separators
    buf[4] = isWindows ? 0x5C : 0x2F;  // '\' or '/'
    buf[5] = isWindows ? 0x3B : 0x3A;  // ';' or ':'

    // OS Kind: 1=Windows, 2=Linux, 3=Darwin, 4=Bsd/other
    const osKind = isWindows ? 1 : (isDarwin ? 3 : (osName === 'linux' ? 2 : 4));
    buf.writeUInt16LE(osKind, 6);

    // CPU type: 1=x86_64, 2=arm64, 3=arm
    const arch = process.arch;
    const goArch = arch === 'x64' ? 'amd64' : (arch === 'ia32' ? '386' : arch);
    const cpuType = goArch === 'amd64' ? 1 : (goArch === 'arm64' ? 2 : (goArch === 'arm' ? 3 : 0));
    buf.writeUInt16LE(cpuType, 16);
    buf[18] = goArch === 'arm' || goArch === '386' ? 32 : 64;

    const copySafe = (offset, s) => {
      const b = Buffer.from(s);
      b.copy(buf, offset, 0, Math.min(b.length, 63));
    };

    copySafe(20,  osName);
    copySafe(84,  'node');
    copySafe(156, process.version);
    copySafe(220, 'washmhost-node');
    copySafe(292, '0.0.0-dev');
    copySafe(356, '0.0.0-dev');
    copySafe(420, new Date().toISOString().slice(0, 19));
    copySafe(484, `${osName}-${goArch}`);
    copySafe(548, os.homedir());
    copySafe(612, os.tmpdir());
    buf[680] = 1;
    buf.writeBigUInt64LE(BigInt(os.totalmem()), 688);
    buf[696] = 2;
    buf.writeBigUInt64LE(BigInt(os.freemem()), 704);

    const systemContext = currentSystemContext();
    buf.writeUInt32LE(1, 936);
    const copyContext = (offset, size, value) => {
      let written = 0;
      for (const character of value) {
        const bytes = Buffer.from(character);
        if (written + bytes.length >= size) break;
        bytes.copy(buf, offset + written);
        written += bytes.length;
      }
    };
    copyContext(940, 64, systemContext.locale);
    copyContext(1004, 64, systemContext.timeZone);
    copyContext(1264, 64, os.hostname());

    const writeLen = Math.min(cap, structSize);
    guestWrite(Number(ptr), buf.subarray(0, writeLen));
    return 0;
  }

  // ── rusticated_debug ─────────────────────────────────────────────────────────
  function rusticated_debug(val) {
    L('GUEST DEBUG:', Number(val), '(0x' + Number(val).toString(16) + ')');
  }

  const env = {
    get_time,
    host_panic,
    get_random,
    get_args,
    get_env,
    get_cwd,
    set_cwd,
    timer_set,
    cancel,
    read,
    write,
    seek,
    handle_truncate,
    handle_close,
    path_open,
    dir_read,
    path_stat,
    path_link,
    path_symlink,
    path_readlink,
    path_chmod,
    path_set_times,
    path_remove,
    path_mkdir,
    path_rename,
    net_open,
    net_accept,
    net_lookup,
    net_cert_verify,
    process_spawn,
    process_pipe,
    process_wait,
    process_signal,
    signal_wait,
    process_exit,
    system_info_wait,
    watch_read,
    mount_open,
    mount_read,
    mount_reply,
    tty_set_mode,
    tty_get_size,
    tty_set_size,
    fd_isatty,
    get_platform_info,
    rusticated_debug,
    kw_host_jit_caps: () => 1 | 2 | 16 | 32,
    kw_host_jit_compile: (ptr, len, slot, flags) => {
      try {
        const start = Number(ptr) >>> 0;
        const size = Number(len) >>> 0;
        const bytes = hs.u8.subarray(start, start + size).slice();
        const mod = new WebAssembly.Module(bytes);
        const inst = new WebAssembly.Instance(mod, {
          kwemu: {
            memory: hs.memory,
            __indirect_function_table: hs.instance && hs.instance.exports.__indirect_function_table
          }
        });
        hs.jitMods.set(Number(slot), inst);
        if ((Number(flags) & 1) !== 0 && typeof inst.exports.f === 'function') {
          inst.exports.f(0n, 0n, 0n, 0n);
        }
        return 0;
      } catch (err) {
        console.error('[washmhost/kwemu] JIT compile failed:', err);
        return -1;
      }
    },
    kw_host_jit_free: (slot) => {
      hs.jitMods.delete(Number(slot));
    },
  };

  // Aliases used by some builds
  env.proc_spawn        = env.process_spawn;
  env.process_kill      = env.process_signal;
  env.get_pid           = () => 1234n;
  env.process_get_pid   = env.get_pid;
  env.fs_chmod          = env.path_chmod;
  env.fs_remove         = env.path_remove;
  env.fs_mkdir          = env.path_mkdir;

  return { env };
}

// ─────────────────────────────────────────────────────────────────────────────
// --mount: Archive, Toolchain, and Micro-Git In-Memory Overlay VFS
// ─────────────────────────────────────────────────────────────────────────────

function isWindowsDrivePath(s) {
  return s.length >= 3 && /^[A-Za-z]:[\\/]/.test(s);
}

function hasUrlScheme(s) {
  return /^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(s);
}

function classifyMountSource(source) {
  if (source === 'go' || source === 'golang') return 'toolchain_go';
  if (source === 'rust') return 'toolchain_rust';
  if (source === 'c' || source === 'crt-musl') return 'toolchain_c';
  if (source === 'zig') return 'toolchain_zig';
  if (source === 'python') return 'toolchain_python';
  if (hasUrlScheme(source)) return 'url';
  return 'local_file';
}

function normalizePosixMountPath(raw) {
  if (!raw) throw new Error('empty mount path');
  const stack = [];
  for (const seg of String(raw).split(/[\\/]/)) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      if (stack.length === 0) throw new Error(`mount path escapes root: ${raw}`);
      stack.pop();
      continue;
    }
    stack.push(seg);
  }
  return stack.length === 0 ? '/' : '/' + stack.join('/');
}

function normalizeGuestPosixPath(raw, cwd = '/') {
  if (!raw) return '';
  const normRaw = String(raw).replace(/\\/g, '/');
  const joined = normRaw.startsWith('/')
    ? normRaw
    : `${String(cwd || '/').replace(/\\/g, '/')}/${normRaw}`;
  const stack = [];
  for (const seg of joined.split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      if (stack.length > 0) stack.pop();
      continue;
    }
    stack.push(seg);
  }
  return stack.length === 0 ? '/' : '/' + stack.join('/');
}

function stripCompressionExtensions(name) {
  const exts = [
    '.tar.gz', '.tar.xz', '.tar.zst', '.tar.bz2',
    '.tgz', '.txz', '.tzst', '.tbz2',
    '.zip', '.apk', '.tar', '.gz', '.xz', '.zst', '.bz2', '.git',
  ];
  const low = name.toLowerCase();
  for (const ext of exts) {
    if (low.endsWith(ext) && name.length > ext.length) {
      return name.slice(0, name.length - ext.length);
    }
  }
  return name;
}

function defaultMountPath(source, kind) {
  if (kind === 'toolchain_go') return '/opt/go';
  if (kind === 'toolchain_rust') return '/opt/rust';
  if (kind === 'toolchain_zig') return '/opt/zig';
  if (kind === 'toolchain_c' || kind === 'toolchain_python') return '/';
  let s = source;
  if (kind === 'url') {
    const q = s.indexOf('?');
    if (q >= 0) s = s.slice(0, q);
    const h = s.indexOf('#');
    if (h >= 0) s = s.slice(0, h);
  }
  s = s.replace(/[\\/]+$/, '');
  const idx = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  const base = idx >= 0 ? s.slice(idx + 1) : s;
  const stripped = stripCompressionExtensions(base);
  return `/opt/${stripped || 'mount'}`;
}

export function parseMountParam(param) {
  if (!param) throw new Error('empty --mount parameter');
  let explicitMount = null;
  let sourceRaw = param;
  if (!isWindowsDrivePath(param) && !hasUrlScheme(param)) {
    const colon = param.indexOf(':');
    if (colon >= 0) {
      const left = param.slice(0, colon);
      const right = param.slice(colon + 1);
      if (!left || !right) throw new Error(`invalid --mount parameter: ${param}`);
      explicitMount = left;
      sourceRaw = right;
    }
  }
  const kind = classifyMountSource(sourceRaw);
  const mountPath = explicitMount ? normalizePosixMountPath(explicitMount) : defaultMountPath(sourceRaw, kind);
  return { mountPath, source: sourceRaw, kind };
}

export function splitMountArgs(argv) {
  const specs = [];
  const filtered = [];
  let passthrough = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (i === 0) {
      filtered.push(arg);
      continue;
    }
    if (!passthrough && arg === '--') {
      passthrough = true;
      filtered.push(arg);
      continue;
    }
    if (!passthrough && arg === '--mount') {
      if (i + 1 >= argv.length) throw new Error('missing argument after --mount');
      specs.push(argv[++i]);
      continue;
    }
    if (!passthrough && arg.startsWith('--mount=')) {
      specs.push(arg.slice('--mount='.length));
      continue;
    }
    filtered.push(arg);
  }
  return { mountSpecs: specs, filteredArgs: filtered };
}

export class MountTable {
  constructor() {
    this.mounts = [];
    this.specs = [];
  }

  isEmpty() {
    return this.mounts.length === 0;
  }

  static createMountEntry(mountPath) {
    const norm = normalizePosixMountPath(mountPath);
    const entry = {
      mountPath: norm,
      lazyLoaded: true,
      lazyFailed: false,
      lazyTcName: null,
      lazyRootPrefixes: [],
      root: { kind: 'dir', mode: 0o755, mtimeNs: 0n, children: new Map() },
      covers(p) {
        return norm === '/' || p === norm || (p.length > norm.length && p.startsWith(norm) && p[norm.length] === '/');
      },
      relPath(p) {
        if (!this.covers(p)) return null;
        if (norm === '/') return p.length <= 1 ? '' : p.slice(1);
        return p.length === norm.length ? '' : p.slice(norm.length + 1);
      },
      lookupDirect(rel) {
        let cur = this.root;
        if (!rel) return cur;
        for (const seg of rel.split('/')) {
          if (!seg || seg === '.') continue;
          if (cur.kind !== 'dir' || !cur.children) return null;
          cur = cur.children.get(seg);
          if (!cur) return null;
        }
        return cur;
      }
    };
    return entry;
  }

  addMount(mountPath) {
    const entry = MountTable.createMountEntry(mountPath);
    this.mounts.push(entry);
    return entry;
  }

  addUserMount(mountPath, server) {
    const entry = MountTable.createMountEntry(mountPath);
    entry.userServer = server;
    this.mounts.push(entry);
    return entry;
  }

  removeUserMount(server) {
    const idx = this.mounts.findIndex((m) => m.userServer === server);
    if (idx !== -1) this.mounts.splice(idx, 1);
  }

  removeMount(target) {
    const idx = this.mounts.indexOf(target);
    if (idx !== -1) this.mounts.splice(idx, 1);
  }

  static _ensureParentDir(root, rel, mtimeNs) {
    let cur = root;
    let leaf = '';
    for (const seg of rel.split('/')) {
      if (!seg || seg === '.') continue;
      if (leaf) {
        let next = cur.children.get(leaf);
        if (!next) {
          next = { kind: 'dir', mode: 0o755, mtimeNs, children: new Map() };
          cur.children.set(leaf, next);
        } else if (next.kind !== 'dir') {
          return { parent: null, leaf: '' };
        }
        cur = next;
      }
      leaf = seg;
    }
    return { parent: cur, leaf };
  }

  static insertDir(m, relPath, mode = 0o755, mtimeNs = 0n) {
    const trimmed = relPath.replace(/^\/+|\/+$/g, '');
    if (!trimmed) return;
    const { parent, leaf } = MountTable._ensureParentDir(m.root, trimmed, mtimeNs);
    if (!parent || !leaf) return;
    const existing = parent.children.get(leaf);
    if (existing) {
      if (existing.kind === 'dir' && mode) existing.mode = mode;
      return;
    }
    parent.children.set(leaf, { kind: 'dir', mode: mode || 0o755, mtimeNs, children: new Map() });
  }

  static insertFile(m, relPath, data, mode = 0o644, mtimeNs = 0n) {
    const trimmed = relPath.replace(/^\/+|\/+$/g, '');
    if (!trimmed) return;
    const { parent, leaf } = MountTable._ensureParentDir(m.root, trimmed, mtimeNs);
    if (!parent || !leaf) return;
    const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
    parent.children.set(leaf, { kind: 'file', mode: mode || 0o644, mtimeNs, data: buf });
  }

  static insertSymlink(m, relPath, target, mode = 0o777, mtimeNs = 0n) {
    const trimmed = relPath.replace(/^\/+|\/+$/g, '');
    if (!trimmed) return;
    const { parent, leaf } = MountTable._ensureParentDir(m.root, trimmed, mtimeNs);
    if (!parent || !leaf) return;
    parent.children.set(leaf, { kind: 'symlink', mode: mode || 0o777, mtimeNs, target: String(target) });
  }

  static insertShallowNode(m, relPath, kind, mode = 0o755, size = 0, mtimeNs = 0n, linkTarget = '') {
    const trimmed = String(relPath || '').replace(/^\/+|\/+$/g, '');
    if (!trimmed) {
      if (mode) m.root.mode = mode;
      m.root.mtimeNs = mtimeNs;
      return;
    }
    if (kind === 2 || kind === 'dir') {
      MountTable.insertDir(m, trimmed, mode || 0o755, mtimeNs);
      return;
    }
    if (kind === 3 || kind === 'symlink') {
      MountTable.insertSymlink(m, trimmed, linkTarget || '', mode || 0o777, mtimeNs);
      return;
    }
    const { parent, leaf } = MountTable._ensureParentDir(m.root, trimmed, mtimeNs);
    if (!parent || !leaf) return;
    const existing = parent.children.get(leaf);
    if (existing) {
      if (existing.kind === 'file' && existing.data.length === 0) {
        existing.mode = mode || 0o644;
        existing.mtimeNs = mtimeNs;
        existing.sizeOverride = Number(size || 0);
      }
      return;
    }
    parent.children.set(leaf, {
      kind: 'file',
      mode: mode || 0o644,
      mtimeNs,
      data: Buffer.alloc(0),
      sizeOverride: Number(size || 0),
    });
  }

  _lookupDirectWithMount(normPath) {
    for (let i = this.mounts.length - 1; i >= 0; i--) {
      const m = this.mounts[i];
      const rel = m.relPath(normPath);
      if (rel !== null) {
        const n = m.lookupDirect(rel);
        if (n) return { node: n, mount: m };
      }
    }
    return null;
  }

  _lookupDirectAny(normPath) {
    const hit = this._lookupDirectWithMount(normPath);
    return hit ? hit.node : null;
  }

  unloadedToolchainForPath(rawPath, cwd = '/') {
    if (this.mounts.length === 0) return null;
    const norm = normalizeGuestPosixPath(rawPath, cwd);
    if (!norm) return null;
    if (norm.endsWith('.so') || norm.includes('.so.')) return null;
    for (let i = this.mounts.length - 1; i >= 0; i--) {
      const m = this.mounts[i];
      if (!m.lazyLoaded && m.lazyTcName) {
        if (m.mountPath !== '/' && m.covers(norm)) {
          return m.lazyTcName;
        }
        if (m.mountPath === '/' && Array.isArray(m.lazyRootPrefixes)) {
          for (const pfx of m.lazyRootPrefixes) {
            if (norm.startsWith(pfx)) return m.lazyTcName;
          }
        }
      }
    }
    return null;
  }

  _isAncestorOfAnyMount(normPath) {
    if (normPath === '/') return this.mounts.length > 0;
    for (const m of this.mounts) {
      if (m.mountPath === normPath) return true;
      if (m.mountPath.length > normPath.length && m.mountPath.startsWith(normPath) && m.mountPath[normPath.length] === '/') {
        return true;
      }
    }
    return false;
  }

  resolve(rawPath, cwd = '/', followFinal = true) {
    if (this.mounts.length === 0) return { found: false };
    let curPath = normalizeGuestPosixPath(rawPath, cwd);
    if (!curPath) return { found: false };

    for (let hops = 0; hops <= 40;) {
      if (curPath === '/') {
        const hit = this._lookupDirectWithMount('/');
        if (hit) return { found: true, node: hit.node, mount: hit.mount, syntheticDir: false };
        if (this._isAncestorOfAnyMount('/')) return { found: true, node: null, mount: null, syntheticDir: true };
        return { found: false };
      }

      const segs = curPath.slice(1).split('/');
      let prefix = '';
      let restarted = false;
      let finalHit = null;

      for (let i = 0; i < segs.length; i++) {
        const seg = segs[i];
        if (!seg) continue;
        prefix += '/' + seg;
        const hasMore = i < segs.length - 1;
        const hit = this._lookupDirectWithMount(prefix);
        if (hit) {
          const node = hit.node;
          if (node.kind === 'symlink' && (hasMore || followFinal)) {
            if (++hops > 40) return { found: false, errno: wasiELOOP };
            const parent = prefix.slice(0, prefix.lastIndexOf('/')) || '/';
            const targetPath = node.target.startsWith('/')
              ? normalizeGuestPosixPath(node.target, '/')
              : normalizeGuestPosixPath(node.target, parent);
            if (hasMore) {
              const rest = segs.slice(i + 1).join('/');
              curPath = normalizeGuestPosixPath(targetPath === '/' ? `/${rest}` : `${targetPath}/${rest}`, '/');
            } else {
              curPath = targetPath;
            }
            restarted = true;
            break;
          }
          if (hasMore && node.kind !== 'dir') return { found: false, errno: wasiENOTDIR };
          if (!hasMore) finalHit = hit;
        } else {
          finalHit = null;
        }
      }
      if (restarted) continue;
      if (finalHit) return { found: true, node: finalHit.node, mount: finalHit.mount, syntheticDir: false };
      if (this._isAncestorOfAnyMount(curPath)) return { found: true, node: null, mount: null, syntheticDir: true };
      return { found: false };
    }
    return { found: false, errno: wasiELOOP };
  }

  isReadOnlyTarget(rawPath, cwd = '/') {
    if (this.mounts.length === 0) return false;
    const norm = normalizeGuestPosixPath(rawPath, cwd);
    for (let i = this.mounts.length - 1; i >= 0; i--) {
      const m = this.mounts[i];
      if (m.userServer) {
        if (m.covers(norm)) return !!m.userServer.readonly;
        continue;
      }
      if (m.mountPath === '/') {
        const rel = m.relPath(norm);
        if (rel !== null && m.lookupDirect(rel) !== null) return true;
      } else if (m.covers(norm)) {
        return true;
      }
    }
    return false;
  }

  dirEntries(rawPath, cwd = '/') {
    if (this.mounts.length === 0) return null;
    const norm = normalizeGuestPosixPath(rawPath, cwd);
    const seen = new Map();
    let matchedAny = false;

    for (let i = this.mounts.length - 1; i >= 0; i--) {
      const m = this.mounts[i];
      const rel = m.relPath(norm);
      if (rel !== null) {
        const node = m.lookupDirect(rel);
        if (node && node.kind === 'dir') {
          matchedAny = true;
          for (const [name, child] of node.children.entries()) {
            if (!seen.has(name)) {
              const kind = child.kind === 'dir' ? STAT_KIND_DIR
                : child.kind === 'symlink' ? STAT_KIND_SYMLINK
                : STAT_KIND_FILE;
              seen.set(name, kind);
            }
          }
        }
      }
    }

    for (const m of this.mounts) {
      if (m.mountPath === '/') continue;
      let rest = null;
      if (norm === '/') rest = m.mountPath.slice(1);
      else if (m.mountPath.length > norm.length && m.mountPath.startsWith(norm) && m.mountPath[norm.length] === '/') {
        rest = m.mountPath.slice(norm.length + 1);
      }
      if (rest) {
        const sl = rest.indexOf('/');
        const child = sl >= 0 ? rest.slice(0, sl) : rest;
        if (child) {
          matchedAny = true;
          if (!seen.has(child)) seen.set(child, STAT_KIND_DIR);
        }
      }
    }

    if (!matchedAny) return null;
    return Array.from(seen.entries())
      .sort((a, b) => a[0].localeCompare(b[0]))
      .map(([name, kind]) => ({ name, kind }));
  }
}

function marshalMountStat(node, syntheticDir) {
  const buf = Buffer.alloc(112);
  if (syntheticDir) {
    buf.writeUInt32LE(STAT_KIND_DIR, 0);
    buf.writeUInt32LE(0o040755, 4);
    buf.writeBigUInt64LE(1n, 56);
    buf.writeBigInt64LE(4096n, 88);
    buf.writeBigUInt64LE((1n << 6n) | (1n << 10n), 104);
    return buf;
  }
  const kind = node.kind === 'dir' ? STAT_KIND_DIR : node.kind === 'symlink' ? STAT_KIND_SYMLINK : STAT_KIND_FILE;
  const typeBits = node.kind === 'dir' ? 0o040000 : node.kind === 'symlink' ? 0o120000 : 0o100000;
  const size = BigInt(
    node.kind === 'file'
      ? (node.sizeOverride != null ? node.sizeOverride : node.data.length)
      : node.kind === 'symlink'
        ? Buffer.byteLength(node.target)
        : 0
  );
  buf.writeUInt32LE(kind, 0);
  buf.writeUInt32LE((node.mode & 0o777) | typeBits, 4);
  buf.writeBigUInt64LE(size, 16);
  buf.writeBigInt64LE(BigInt(node.mtimeNs || 0), 24);
  buf.writeBigUInt64LE(1n, 56);
  buf.writeBigInt64LE(4096n, 88);
  buf.writeBigInt64LE((size + 511n) / 512n, 96);
  buf.writeBigUInt64LE((1n << 3n) | (1n << 6n) | (1n << 10n) | (1n << 11n), 104);
  return buf;
}

export function mergeMountEnvObject(baseEnv, specs) {
  const env = { ...baseEnv };
  if (!specs || specs.length === 0) return env;
  const setIfMissing = (k, v) => {
    for (const ek of Object.keys(env)) {
      if (ek.toLowerCase() === k.toLowerCase()) return;
    }
    env[k] = v;
  };
  const extraBins = [];
  for (const sp of specs) {
    const mp = sp.mountPath.replace(/\/+$/, '');
    if (sp.kind === 'toolchain_zig') {
      extraBins.push(sp.mountPath);
      setIfMissing('ZIG_GLOBAL_CACHE_DIR', '/tmp/zig-cache');
    } else if (sp.kind === 'toolchain_go') {
      extraBins.push(`${mp}/bin`);
      setIfMissing('GOROOT', sp.mountPath);
      setIfMissing('CGO_ENABLED', '0');
      setIfMissing('GOCACHE', '/tmp/go-cache');
      setIfMissing('GOPATH', '/home/user/go');
    } else if (sp.kind === 'toolchain_rust') {
      extraBins.push(`${mp}/bin`, '/usr/bin');
      setIfMissing('CARGO_HOME', '/home/user/.cargo');
      setIfMissing('LD_LIBRARY_PATH', `/lib:/usr/lib:${mp}/lib`);
    } else if (sp.kind === 'toolchain_c' || sp.kind === 'toolchain_python') {
      extraBins.push(mp ? `${mp}/usr/bin` : '/usr/bin');
      if (sp.kind === 'toolchain_python') {
        setIfMissing('PYTHONDONTWRITEBYTECODE', '1');
        setIfMissing('SSL_CERT_FILE', '/etc/ssl/certs/ca-certificates.crt');
        setIfMissing('LD_LIBRARY_PATH', '/lib:/usr/lib');
      }
    }
  }
  if (extraBins.length > 0) {
    const sep = path.delimiter;
    const prefix = extraBins.join(sep);
    const pathKey = Object.keys(env).find(k => k.toLowerCase() === 'path') || 'PATH';
    env[pathKey] = env[pathKey] ? `${prefix}${sep}${env[pathKey]}` : prefix;
  }
  return env;
}

function stripArchivePath(raw, strip) {
  const stack = [];
  for (const seg of String(raw).replace(/\\/g, '/').split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      if (stack.length > 0) stack.pop();
      continue;
    }
    stack.push(seg);
  }
  if (stack.length <= strip) return '';
  return stack.slice(strip).join('/');
}

function detectArchiveFormat(buf) {
  if (buf.length >= 4 && buf[0] === 0x50 && buf[1] === 0x4b &&
      ((buf[2] === 3 && buf[3] === 4) || (buf[2] === 5 && buf[3] === 6))) return 'zip';
  if (buf.length >= 2 && buf[0] === 0x1f && buf[1] === 0x8b) return 'gzip';
  if (buf.length >= 6 && buf[0] === 0xfd && buf[1] === 0x37 && buf[2] === 0x7a &&
      buf[3] === 0x58 && buf[4] === 0x5a && buf[5] === 0x00) return 'xz';
  if (buf.length >= 4 && buf[0] === 0x28 && buf[1] === 0xb5 && buf[2] === 0x2f && buf[3] === 0xfd) return 'zstd';
  if (buf.length >= 263 && buf.subarray(257, 262).toString('ascii') === 'ustar') return 'tar';
  return 'unknown';
}

async function decompressViaBrotWasm(brotWasm, exportName, data) {
  if (!brotWasm) throw new Error(`brotli.wasm unavailable for ${exportName}`);
  const { instance } = await WebAssembly.instantiate(brotWasm, { env: { js_eval() {} } });
  const { memory, brot_alloc, brot_free } = instance.exports;
  const fn = instance.exports[exportName];
  if (!fn || !brot_alloc || !memory) throw new Error(`brotli.wasm missing ${exportName}`);
  const inPtr = brot_alloc(data.length);
  new Uint8Array(memory.buffer, inPtr, data.length).set(data);
  const packed = fn(inPtr, data.length);
  if (brot_free) brot_free(inPtr, data.length);
  if (packed === 0n) throw new Error(`${exportName} decompression failed`);
  const outPtr = Number(packed & 0xffffffffn);
  const outLen = Number(packed >> 32n);
  const out = Buffer.from(new Uint8Array(memory.buffer, outPtr, outLen));
  if (brot_free) brot_free(outPtr, outLen);
  return out;
}

function unpackZipIntoMount(m, bytes, strip = 0) {
  if (bytes.length < 22) throw new Error('invalid ZIP');
  const minScan = Math.max(0, bytes.length - 65557);
  let eocd = -1;
  for (let p = bytes.length - 22; p >= minScan; p--) {
    if (bytes.readUInt32LE(p) === 0x06054b50) { eocd = p; break; }
  }
  if (eocd < 0) throw new Error('ZIP EOCD not found');
  const total = bytes.readUInt16LE(eocd + 10);
  let cur = bytes.readUInt32LE(eocd + 16);
  for (let i = 0; i < total; i++) {
    if (cur + 46 > bytes.length || bytes.readUInt32LE(cur) !== 0x02014b50) throw new Error('corrupt ZIP CD');
    const madeBy = bytes.readUInt16LE(cur + 4);
    const method = bytes.readUInt16LE(cur + 10);
    const compSize = bytes.readUInt32LE(cur + 20);
    const nameLen = bytes.readUInt16LE(cur + 28);
    const extraLen = bytes.readUInt16LE(cur + 30);
    const commentLen = bytes.readUInt16LE(cur + 32);
    const extAttrs = bytes.readUInt32LE(cur + 38);
    const lfhOff = bytes.readUInt32LE(cur + 42);
    const rawName = bytes.subarray(cur + 46, cur + 46 + nameLen).toString('utf8');
    cur += 46 + nameLen + extraLen + commentLen;

    const rel = stripArchivePath(rawName, strip);
    if (!rel) continue;
    const unixMode = (madeBy >> 8) === 3 ? (extAttrs >>> 16) : 0;
    const isSymlink = (unixMode & 0o170000) === 0o120000;
    const isDir = rawName.endsWith('/') || rawName.endsWith('\\') || (unixMode & 0o170000) === 0o040000;
    const perm = (unixMode & 0o777) || (isDir ? 0o755 : 0o644);
    if (isDir) {
      MountTable.insertDir(m, rel, perm, 0n);
      continue;
    }
    if (lfhOff + 30 > bytes.length || bytes.readUInt32LE(lfhOff) !== 0x04034b50) throw new Error('corrupt ZIP LFH');
    const lfhNameLen = bytes.readUInt16LE(lfhOff + 26);
    const lfhExtraLen = bytes.readUInt16LE(lfhOff + 28);
    const dataOff = lfhOff + 30 + lfhNameLen + lfhExtraLen;
    const comp = bytes.subarray(dataOff, dataOff + compSize);
    const raw = method === 0 ? Buffer.from(comp) : method === 8 ? zlib.inflateRawSync(comp) : (() => { throw new Error(`unsupported ZIP method ${method}`); })();
    if (isSymlink) MountTable.insertSymlink(m, rel, raw.toString('utf8'), 0o777, 0n);
    else MountTable.insertFile(m, rel, raw, perm, 0n);
  }
}

function parseTarOctal(buf) {
  const s = buf.toString('ascii').replace(/\0.*$/, '').trim();
  return s ? parseInt(s, 8) : 0;
}

function parseTarSize(buf) {
  if (buf.length === 12 && (buf[0] & 0x80) !== 0) {
    return buf[0] === 0x80 ? Number(buf.readBigUInt64BE(4)) : 0;
  }
  return parseTarOctal(buf);
}

function unpackTarIntoMount(m, tarBytes, strip = 0) {
  let off = 0;
  let longName = null;
  let longLink = null;
  while (off + 512 <= tarBytes.length) {
    const hdr = tarBytes.subarray(off, off + 512);
    off += 512;
    let allZero = true;
    for (let i = 0; i < 512; i++) { if (hdr[i] !== 0) { allZero = false; break; } }
    if (allZero) break;

    const size = parseTarSize(hdr.subarray(124, 136));
    const payload = tarBytes.subarray(off, off + size);
    off += Math.min((size + 511) & ~511, tarBytes.length - off);
    const typeflag = hdr[156];

    if (typeflag === 0x4c) { // 'L'
      longName = payload.toString('utf8').replace(/\0.*$/, '');
      continue;
    }
    if (typeflag === 0x4b) { // 'K'
      longLink = payload.toString('utf8').replace(/\0.*$/, '');
      continue;
    }
    if (typeflag === 0x78) { // 'x' PAX
      let p = 0;
      const txt = payload.toString('utf8');
      while (p < txt.length) {
        const sp = txt.indexOf(' ', p);
        if (sp < 0) break;
        const rlen = parseInt(txt.slice(p, sp), 10);
        if (!rlen || p + rlen > txt.length) break;
        const rec = txt.slice(sp + 1, p + rlen).replace(/\n$/, '');
        const eq = rec.indexOf('=');
        if (eq > 0) {
          const k = rec.slice(0, eq);
          const v = rec.slice(eq + 1);
          if (k === 'path') longName = v;
          else if (k === 'linkpath') longLink = v;
        }
        p += rlen;
      }
      continue;
    }
    if (typeflag === 0x67) continue; // 'g'

    let rawName = longName;
    longName = null;
    if (!rawName) {
      const namePart = hdr.subarray(0, 100).toString('utf8').replace(/\0.*$/, '');
      const prefixPart = hdr.subarray(257, 262).toString('ascii') === 'ustar'
        ? hdr.subarray(345, 500).toString('utf8').replace(/\0.*$/, '')
        : '';
      rawName = prefixPart ? `${prefixPart}/${namePart}` : namePart;
    }
    const rawLink = longLink ?? hdr.subarray(157, 257).toString('utf8').replace(/\0.*$/, '');
    longLink = null;

    const rel = stripArchivePath(rawName, strip);
    if (!rel || rel.startsWith('.PKGINFO') || rel.startsWith('.SIGN.')) continue;
    const mode = parseTarOctal(hdr.subarray(100, 108)) & 0o777;
    const mtimeNs = BigInt(parseTarOctal(hdr.subarray(136, 148))) * 1_000_000_000n;

    if (typeflag === 0x35) { // '5' dir
      MountTable.insertDir(m, rel, mode || 0o755, mtimeNs);
    } else if (typeflag === 0x32) { // '2' symlink
      MountTable.insertSymlink(m, rel, rawLink, 0o777, mtimeNs);
    } else if (typeflag === 0x31) { // '1' hardlink
      const targetRel = stripArchivePath(rawLink, strip);
      if (targetRel) {
        const base = m.mountPath.replace(/\/+$/, '');
        MountTable.insertSymlink(m, rel, base ? `${base}/${targetRel}` : `/${targetRel}`, 0o777, mtimeNs);
      }
    } else if (typeflag === 0 || typeflag === 0x30 || typeflag === 0x37) {
      MountTable.insertFile(m, rel, Buffer.from(payload), mode || 0o644, mtimeNs);
    }
  }
}

export async function unpackArchiveIntoMount(m, data, strip = 0, opts = {}) {
  const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
  const fmt = detectArchiveFormat(buf);
  if (fmt === 'zip') {
    unpackZipIntoMount(m, buf, strip);
    return;
  }
  if (fmt === 'tar') {
    unpackTarIntoMount(m, buf, strip);
    return;
  }
  if (fmt === 'gzip') {
    const raw = zlib.gunzipSync(buf);
    unpackTarIntoMount(m, raw, strip);
    return;
  }
  if (fmt === 'zstd') {
    const raw = typeof zlib.zstdDecompressSync === 'function'
      ? zlib.zstdDecompressSync(buf)
      : await decompressViaBrotWasm(opts.brotWasm, 'brot_decompress_zstd', buf);
    unpackTarIntoMount(m, raw, strip);
    return;
  }
  if (fmt === 'xz') {
    const raw = await decompressViaBrotWasm(opts.brotWasm, 'brot_decompress_xz', buf);
    unpackTarIntoMount(m, raw, strip);
    return;
  }
  throw new Error('unsupported archive format');
}

function parseGitAdvertisement(body) {
  let headRef = null;
  let firstBranch = null;
  let pos = 0;
  while (pos + 4 <= body.length) {
    const pktLen = parseInt(body.subarray(pos, pos + 4).toString('ascii'), 16);
    if (Number.isNaN(pktLen)) return null;
    pos += 4;
    if (pktLen === 0) continue;
    if (pktLen < 4 || pos + (pktLen - 4) > body.length) return null;
    const payload = body.subarray(pos, pos + pktLen - 4).toString('utf8').replace(/[\r\n]+$/, '');
    pos += pktLen - 4;
    if (!payload || payload[0] === '#') continue;
    const nul = payload.indexOf('\0');
    const refPart = nul >= 0 ? payload.slice(0, nul) : payload;
    const sp = refPart.indexOf(' ');
    if (sp !== 40) continue;
    const oidHex = refPart.slice(0, 40);
    const refName = refPart.slice(41);
    if (!/^[0-9a-fA-F]{40}$/.test(oidHex)) continue;
    if (refName === 'HEAD') headRef = { oidHex, oid: Buffer.from(oidHex, 'hex') };
    else if (!firstBranch && refName.startsWith('refs/heads/')) firstBranch = { oidHex, oid: Buffer.from(oidHex, 'hex') };
  }
  return headRef || firstBranch;
}

function pktLine(s) {
  return (Buffer.byteLength(s) + 4).toString(16).padStart(4, '0') + s;
}

function buildGitUploadPackRequest(oidHex) {
  return Buffer.from(
    pktLine(`want ${oidHex} side-band-64k ofs-delta shallow no-progress\n`) +
    pktLine('deepen 1\n') +
    '0000' +
    pktLine('done\n')
  );
}

function demuxGitSideband(body) {
  if (body.length >= 4 && body.subarray(0, 4).toString('ascii') === 'PACK') return body;
  const chunks = [];
  let pos = 0;
  while (pos + 4 <= body.length) {
    const pktLen = parseInt(body.subarray(pos, pos + 4).toString('ascii'), 16);
    if (Number.isNaN(pktLen)) throw new Error('invalid git pkt-line');
    pos += 4;
    if (pktLen === 0) continue;
    if (pktLen < 4 || pos + (pktLen - 4) > body.length) throw new Error('truncated git pkt-line');
    const payload = body.subarray(pos, pos + pktLen - 4);
    pos += pktLen - 4;
    if (payload.length === 0) continue;
    if (chunks.length === 0) {
      const txt = payload.toString('ascii', 0, Math.min(10, payload.length));
      if (txt.startsWith('NAK') || txt.startsWith('shallow ') || txt.startsWith('unshallow ')) continue;
    }
    if (payload[0] === 1) chunks.push(payload.subarray(1));
    else if (payload[0] === 3) throw new Error(`git remote error: ${payload.subarray(1).toString('utf8').trim()}`);
  }
  return Buffer.concat(chunks);
}

function computeGitOID(kind, data) {
  const typeName = kind === 1 ? 'commit' : kind === 2 ? 'tree' : kind === 3 ? 'blob' : 'tag';
  const h = crypto.createHash('sha1');
  h.update(`${typeName} ${data.length}\0`);
  h.update(data);
  return h.digest('hex');
}

function applyGitDelta(base, delta) {
  let pos = 0;
  const readVarint = () => {
    let val = 0, shift = 0;
    while (pos < delta.length) {
      const b = delta[pos++];
      val |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) return val;
      shift += 7;
    }
    throw new Error('truncated git delta');
  };
  const baseLen = readVarint();
  if (baseLen !== base.length) throw new Error('git delta base size mismatch');
  const outLen = readVarint();
  const out = Buffer.alloc(outLen);
  let outPos = 0;
  while (pos < delta.length) {
    const cmd = delta[pos++];
    if (cmd & 0x80) {
      let off = 0, sz = 0;
      if (cmd & 0x01) off |= delta[pos++];
      if (cmd & 0x02) off |= delta[pos++] << 8;
      if (cmd & 0x04) off |= delta[pos++] << 16;
      if (cmd & 0x08) off |= delta[pos++] << 24;
      if (cmd & 0x10) sz |= delta[pos++];
      if (cmd & 0x20) sz |= delta[pos++] << 8;
      if (cmd & 0x40) sz |= delta[pos++] << 16;
      if (sz === 0) sz = 0x10000;
      base.copy(out, outPos, off, off + sz);
      outPos += sz;
    } else if (cmd !== 0) {
      delta.copy(out, outPos, pos, pos + cmd);
      pos += cmd;
      outPos += cmd;
    } else {
      throw new Error('invalid git delta opcode');
    }
  }
  if (outPos !== outLen) throw new Error('git delta output size mismatch');
  return out;
}

function inflatePackObjectNode(pack, state) {
  const res = zlib.inflateSync(pack.subarray(state.pos), { info: true });
  state.pos += res.engine.bytesWritten;
  return res.buffer;
}

function unpackGitPackIntoMount(pack, headOidHex, m) {
  if (pack.length < 12 || pack.subarray(0, 4).toString('ascii') !== 'PACK') throw new Error('invalid PACK');
  if (pack.readUInt32BE(4) !== 2) throw new Error('unsupported PACK version');
  const numObjs = pack.readUInt32BE(8);

  const oidMap = new Map();
  const offsetMap = new Map();
  const pending = [];
  const state = { pos: 12 };

  for (let i = 0; i < numObjs; i++) {
    const objOffset = state.pos;
    let b = pack[state.pos++];
    const kind = (b >> 4) & 7;
    while (b & 0x80) b = pack[state.pos++];
    if (kind >= 1 && kind <= 4) {
      const data = inflatePackObjectNode(pack, state);
      const oid = computeGitOID(kind, data);
      oidMap.set(oid, { kind, data });
      offsetMap.set(objOffset, oid);
    } else if (kind === 6) {
      let ob = pack[state.pos++];
      let backOff = ob & 0x7f;
      while (ob & 0x80) {
        ob = pack[state.pos++];
        backOff = ((backOff + 1) << 7) | (ob & 0x7f);
      }
      const delta = inflatePackObjectNode(pack, state);
      const baseOid = offsetMap.get(objOffset - backOff);
      const baseObj = oidMap.get(baseOid);
      const resolved = applyGitDelta(baseObj.data, delta);
      const oid = computeGitOID(baseObj.kind, resolved);
      oidMap.set(oid, { kind: baseObj.kind, data: resolved });
      offsetMap.set(objOffset, oid);
    } else if (kind === 7) {
      const baseOid = pack.subarray(state.pos, state.pos + 20).toString('hex');
      state.pos += 20;
      const delta = inflatePackObjectNode(pack, state);
      const baseObj = oidMap.get(baseOid);
      if (baseObj) {
        const resolved = applyGitDelta(baseObj.data, delta);
        const oid = computeGitOID(baseObj.kind, resolved);
        oidMap.set(oid, { kind: baseObj.kind, data: resolved });
        offsetMap.set(objOffset, oid);
      } else {
        pending.push({ baseOid, delta, objOffset });
      }
    } else {
      throw new Error(`unsupported PACK object type ${kind}`);
    }
  }

  while (pending.length > 0) {
    let progressed = false;
    for (let i = pending.length - 1; i >= 0; i--) {
      const p = pending[i];
      const baseObj = oidMap.get(p.baseOid);
      if (baseObj) {
        const resolved = applyGitDelta(baseObj.data, p.delta);
        const oid = computeGitOID(baseObj.kind, resolved);
        oidMap.set(oid, { kind: baseObj.kind, data: resolved });
        offsetMap.set(p.objOffset, oid);
        pending.splice(i, 1);
        progressed = true;
      }
    }
    if (!progressed) throw new Error('unresolved REF_DELTA base');
  }

  const commit = oidMap.get(headOidHex.toLowerCase());
  if (!commit || commit.kind !== 1) throw new Error('missing HEAD commit');
  const treeLine = commit.data.toString('utf8').split('\n').find(l => l.startsWith('tree '));
  if (!treeLine) throw new Error('commit missing tree');
  const rootTreeHex = treeLine.slice(5, 45).toLowerCase();

  const checkout = (treeHex, prefix) => {
    const tree = oidMap.get(treeHex);
    if (!tree || tree.kind !== 2) throw new Error('missing tree object');
    const data = tree.data;
    let p = 0;
    while (p < data.length) {
      const sp = data.indexOf(0x20, p);
      const modeStr = data.subarray(p, sp).toString('ascii');
      const nul = data.indexOf(0, sp + 1);
      const name = data.subarray(sp + 1, nul).toString('utf8');
      const childHex = data.subarray(nul + 1, nul + 21).toString('hex');
      p = nul + 21;
      const rel = prefix ? `${prefix}/${name}` : name;
      if (modeStr === '40000' || modeStr === '040000') {
        MountTable.insertDir(m, rel, 0o755, 0n);
        checkout(childHex, rel);
      } else if (modeStr === '120000') {
        const blob = oidMap.get(childHex);
        MountTable.insertSymlink(m, rel, blob.data.toString('utf8'), 0o777, 0n);
      } else {
        const blob = oidMap.get(childHex);
        MountTable.insertFile(m, rel, blob.data, modeStr === '100755' ? 0o755 : 0o644, 0n);
      }
    }
  };
  checkout(rootTreeHex, '');
}

export async function tryMountGitHTTP(rawUrl, m, fetchImpl = fetch) {
  const base = rawUrl.replace(/\/+$/, '');
  const candidates = base.endsWith('.git') ? [base] : [base, `${base}.git`];
  for (const cand of candidates) {
    let resp;
    try {
      resp = await fetchImpl(`${cand}/info/refs?service=git-upload-pack`, {
        headers: { Accept: 'application/x-git-upload-pack-advertisement' },
      });
    } catch { continue; }
    if (!resp.ok) continue;
    const ct = resp.headers.get('content-type') || '';
    if (!ct.startsWith('application/x-git-upload-pack-advertisement')) continue;
    const advBody = Buffer.from(await resp.arrayBuffer());
    const head = parseGitAdvertisement(advBody);
    if (!head) continue;

    const postResp = await fetchImpl(`${cand}/git-upload-pack`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-git-upload-pack-request' },
      body: buildGitUploadPackRequest(head.oidHex),
    });
    if (!postResp.ok) throw new Error(`git-upload-pack HTTP ${postResp.status}`);
    const packResp = Buffer.from(await postResp.arrayBuffer());
    const pack = demuxGitSideband(packResp);
    unpackGitPackIntoMount(pack, head.oidHex, m);
    return true;
  }
  return false;
}

function getMountCacheBaseDir() {
  const base = process.env.XDG_CACHE_HOME || path.join(os.homedir(), '.cache');
  return path.join(base, 'mohabbat', 'mounts');
}

async function fetchCachedArchiveNode(tcName, dl, fetchImpl = fetch) {
  const cacheDir = path.join(getMountCacheBaseDir(), tcName);
  const fname = (dl.url.split('?')[0].split('/').pop()) || 'archive.bin';
  const cacheFile = path.join(cacheDir, fname);
  const shaFile = `${cacheFile}.sha256`;

  try {
    const savedSha = fs.readFileSync(shaFile, 'utf8').trim();
    if (savedSha.length === 64 && (!dl.expectedSha256 || savedSha.toLowerCase() === dl.expectedSha256.toLowerCase())) {
      const cached = fs.readFileSync(cacheFile);
      const actual = crypto.createHash('sha256').update(cached).digest('hex');
      if (actual === savedSha.toLowerCase()) return cached;
    }
  } catch {}

  const resp = await fetchImpl(dl.url);
  if (!resp.ok) throw new Error(`HTTP ${resp.status} fetching ${dl.url}`);
  const data = Buffer.from(await resp.arrayBuffer());
  const actual = crypto.createHash('sha256').update(data).digest('hex');
  if (dl.expectedSha256 && actual !== dl.expectedSha256.toLowerCase()) {
    throw new Error(`SHA-256 mismatch for ${dl.url}`);
  }
  try {
    fs.mkdirSync(cacheDir, { recursive: true });
    const tmp = `${cacheFile}.tmp`;
    fs.writeFileSync(tmp, data);
    fs.renameSync(tmp, cacheFile);
    fs.writeFileSync(shaFile, actual);
  } catch {}
  return data;
}

async function resolveToolchainDownloadsNode(kind, fetchImpl = fetch) {
  if (kind === 'toolchain_zig') {
    const r = await fetchImpl('https://ziglang.org/download/index.json');
    if (!r.ok) throw new Error(`HTTP ${r.status} zig index`);
    const idx = await r.json();
    let bestVer = [-1, -1, -1];
    let best = null;
    for (const [ver, rel] of Object.entries(idx)) {
      if (ver === 'master') continue;
      const parts = ver.split('.').map(Number);
      if (parts.length !== 3 || parts.some(Number.isNaN)) continue;
      const tgt = rel['aarch64-linux'];
      if (!tgt || !tgt.tarball) continue;
      if (parts[0] > bestVer[0] || (parts[0] === bestVer[0] && parts[1] > bestVer[1]) ||
          (parts[0] === bestVer[0] && parts[1] === bestVer[1] && parts[2] > bestVer[2])) {
        bestVer = parts;
        best = { url: tgt.tarball, expectedSha256: tgt.shasum || '', strip: 1 };
      }
    }
    if (!best) throw new Error('no aarch64-linux zig tarball found');
    return [best];
  }
  if (kind === 'toolchain_go') {
    const r = await fetchImpl('https://go.dev/dl/?mode=json');
    if (!r.ok) throw new Error(`HTTP ${r.status} go index`);
    const releases = await r.json();
    for (const rel of releases) {
      if (!rel.stable) continue;
      for (const f of (rel.files || [])) {
        if (f.os === 'linux' && f.arch === 'arm64' && f.kind === 'archive' && f.filename.endsWith('.tar.gz')) {
          return [{ url: `https://go.dev/dl/${f.filename}`, expectedSha256: f.sha256 || '', strip: 1 }];
        }
      }
    }
    throw new Error('no stable linux-arm64 go archive found');
  }
  if (kind === 'toolchain_rust') {
    const r = await fetchImpl('https://static.rust-lang.org/dist/channel-rust-stable.toml');
    if (!r.ok) throw new Error(`HTTP ${r.status} rust channel`);
    const txt = await r.text();
    const secs = [
      '[pkg.rustc.target.aarch64-unknown-linux-musl]',
      '[pkg.rust-std.target.aarch64-unknown-linux-musl]',
      '[pkg.cargo.target.aarch64-unknown-linux-musl]',
    ];
    const urls = new Map();
    const hashes = new Map();
    let cur = '';
    for (const rawLine of txt.split('\n')) {
      const line = rawLine.trim();
      if (line.startsWith('[') && line.endsWith(']')) { cur = line; continue; }
      if (line.startsWith('xz_url')) {
        const eq = line.indexOf('=');
        if (eq > 0) urls.set(cur, line.slice(eq + 1).trim().replace(/^"|"$/g, ''));
      } else if (line.startsWith('xz_hash')) {
        const eq = line.indexOf('=');
        if (eq > 0) hashes.set(cur, line.slice(eq + 1).trim().replace(/^"|"$/g, ''));
      }
    }
    return secs.map(s => {
      const u = urls.get(s);
      if (!u) throw new Error(`missing xz_url for ${s}`);
      return { url: u, expectedSha256: hashes.get(s) || '', strip: 2 };
    });
  }
  if (kind === 'toolchain_c' || kind === 'toolchain_python') {
    const repos = [
      'https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/',
      'https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/',
    ];
    const pkgs = new Map();
    const provides = new Map();
    for (const base of repos) {
      const r = await fetchImpl(`${base}APKINDEX.tar.gz`);
      if (!r.ok) throw new Error(`HTTP ${r.status} APKINDEX`);
      const tarBytes = zlib.gunzipSync(Buffer.from(await r.arrayBuffer()));
      let idxTxt = '';
      let off = 0;
      while (off + 512 <= tarBytes.length) {
        const hdr = tarBytes.subarray(off, off + 512);
        off += 512;
        const name = hdr.subarray(0, 100).toString('utf8').replace(/\0.*$/, '');
        const sz = parseTarSize(hdr.subarray(124, 136));
        if (name === 'APKINDEX') { idxTxt = tarBytes.subarray(off, off + sz).toString('utf8'); break; }
        off += (sz + 511) & ~511;
      }
      let cur = { name: '', ver: '', deps: [], prov: [] };
      const flush = () => {
        if (cur.name && cur.ver && !pkgs.has(cur.name)) {
          pkgs.set(cur.name, { ...cur, base });
          if (!provides.has(cur.name)) provides.set(cur.name, cur.name);
          for (const pr of cur.prov) {
            const pn = pr.split('=')[0];
            if (pn && !provides.has(pn)) provides.set(pn, cur.name);
          }
        }
        cur = { name: '', ver: '', deps: [], prov: [] };
      };
      for (const rawLine of idxTxt.split('\n')) {
        const line = rawLine.replace(/\r$/, '');
        if (!line) { flush(); continue; }
        if (line.startsWith('P:')) cur.name = line.slice(2);
        else if (line.startsWith('V:')) cur.ver = line.slice(2);
        else if (line.startsWith('D:')) cur.deps = line.slice(2).split(/\s+/).filter(Boolean);
        else if (line.startsWith('p:')) cur.prov = line.slice(2).split(/\s+/).filter(Boolean);
      }
      flush();
    }
    const stack = kind === 'toolchain_python'
      ? ['python3', 'ca-certificates-bundle']
      : ['musl', 'musl-dev', 'libgcc', 'binutils', 'gcc', 'ca-certificates-bundle'];
    const resolved = new Set();
    const out = [];
    while (stack.length > 0) {
      const n = stack.pop();
      if (resolved.has(n)) continue;
      const pkg = pkgs.get(n);
      if (!pkg) continue;
      resolved.add(n);
      out.push({ url: `${pkg.base}${pkg.name}-${pkg.ver}.apk`, expectedSha256: '', strip: 0 });
      for (const dep of pkg.deps) {
        if (dep.startsWith('!')) continue;
        const dname = dep.split(/[=<>~]/)[0];
        const target = provides.get(dname);
        if (target && !resolved.has(target)) stack.push(target);
      }
    }
    return out;
  }
  return [];
}

export async function loadMounts(rawSpecs, opts = {}) {
  const appConfig = opts.appConfig || null;
  if (appConfig && appConfig.userlandMounts === true) return null;
  const shallowMounts = appConfig && Array.isArray(appConfig.shallowMounts) ? appConfig.shallowMounts : [];
  const defaultMounts = appConfig && Array.isArray(appConfig.defaultMounts) ? appConfig.defaultMounts : [];
  const hasExplicit = Array.isArray(rawSpecs) && rawSpecs.length > 0;
  if (!hasExplicit && shallowMounts.length === 0 && defaultMounts.length === 0) return null;

  const explicitSpecs = hasExplicit ? rawSpecs.map(parseMountParam) : [];
  const needsC = explicitSpecs.some(s => s.kind === 'toolchain_rust' || s.kind === 'toolchain_python');
  const hasCRoot = explicitSpecs.some(s => s.kind === 'toolchain_c' && s.mountPath === '/');
  if (needsC && !hasCRoot) {
    explicitSpecs.unshift({ mountPath: '/', source: 'c', kind: 'toolchain_c' });
  }

  const table = new MountTable();
  const envSpecs = [...explicitSpecs];
  for (const dm of defaultMounts) {
    if (typeof dm !== 'string' || !dm.trim()) continue;
    let sp;
    try { sp = parseMountParam(dm.trim()); } catch { continue; }
    if (!envSpecs.some(e => e.kind === sp.kind && e.mountPath === sp.mountPath)) {
      envSpecs.push(sp);
    }
  }
  table.specs = envSpecs;
  const fetchImpl = opts.fetch || fetch;

  for (const sp of explicitSpecs) {
    const m = table.addMount(sp.mountPath);
    if (sp.kind === 'local_file') {
      const data = fs.readFileSync(sp.source);
      await unpackArchiveIntoMount(m, data, 0, opts);
    } else if (sp.kind === 'url') {
      const isGit = await tryMountGitHTTP(sp.source, m, fetchImpl);
      if (!isGit) {
        const resp = await fetchImpl(sp.source);
        if (!resp.ok) throw new Error(`HTTP ${resp.status} fetching ${sp.source}`);
        const data = Buffer.from(await resp.arrayBuffer());
        await unpackArchiveIntoMount(m, data, 0, opts);
      }
    } else {
      const tcName = sp.kind.replace('toolchain_', '');
      const dls = await resolveToolchainDownloadsNode(sp.kind, fetchImpl);
      for (const dl of dls) {
        const data = await fetchCachedArchiveNode(tcName, dl, fetchImpl);
        await unpackArchiveIntoMount(m, data, dl.strip, opts);
      }
    }
  }

  const shallowRootPrefixes = {
    c: ['/usr/include', '/usr/lib/gcc', '/usr/libexec/gcc', '/lib/ld-musl-'],
    python: ['/usr/lib/python', '/usr/include/python'],
  };
  const shallowByTc = new Map();
  for (const sm of shallowMounts) {
    if (!sm || typeof sm.toolchain !== 'string' || typeof sm.mountPath !== 'string') continue;
    let sp;
    try { sp = parseMountParam(sm.toolchain); } catch { continue; }
    if (explicitSpecs.some(e => e.kind === sp.kind && e.mountPath === sp.mountPath)) continue;
    const canonical = sp.kind.replace('toolchain_', '');
    const m = table.addMount(sm.mountPath);
    m.lazyLoaded = false;
    m.lazyTcName = canonical;
    m.lazyRootPrefixes = shallowRootPrefixes[canonical] || [];
    if (Array.isArray(sm.entries)) {
      for (const eo of sm.entries) {
        if (!eo || typeof eo.p !== 'string') continue;
        const rel = m.relPath(eo.p);
        if (rel === null) continue;
        MountTable.insertShallowNode(
          m,
          rel,
          eo.k || 1,
          eo.m || 0o755,
          eo.s || 0,
          BigInt(eo.t || 0),
          eo.l || ''
        );
      }
    }
    shallowByTc.set(canonical, { spec: sp, mount: m });
  }

  const loadingByTc = new Map();
  table.ensureToolchainLoaded = async (tcName) => {
    const info = shallowByTc.get(tcName);
    if (!info || info.mount.lazyLoaded) return;
    if (loadingByTc.has(tcName)) return loadingByTc.get(tcName);

    const p = (async () => {
      try {
        if ((tcName === 'rust' || tcName === 'python') && shallowByTc.has('c')) {
          await table.ensureToolchainLoaded('c');
        }
        const stagedMount = MountTable.createMountEntry(info.mount.mountPath);
        const dls = await resolveToolchainDownloadsNode(info.spec.kind, fetchImpl);
        for (const dl of dls) {
          const data = await fetchCachedArchiveNode(tcName, dl, fetchImpl);
          await unpackArchiveIntoMount(stagedMount, data, dl.strip, opts);
        }
        table.mounts.push(stagedMount);
        table.removeMount(info.mount);
        info.mount.lazyLoaded = true;
      } catch (err) {
        info.mount.lazyFailed = true;
        info.mount.lazyLoaded = true;
        throw err;
      } finally {
        loadingByTc.delete(tcName);
      }
    })();
    loadingByTc.set(tcName, p);
    return p;
  };

  return table;
}

function isArm64ElfBytes(hdr) {
  return hdr && hdr.length >= 20 &&
    hdr[0] === 0x7f && hdr[1] === 0x45 && hdr[2] === 0x4c && hdr[3] === 0x46 &&
    hdr[4] === 2 && hdr[5] === 1 && hdr.readUInt16LE(18) === 183;
}

function parseShebangBuf(buf) {
  if (!buf || buf.length < 2 || buf[0] !== 0x23 || buf[1] !== 0x21) return null;
  const line = buf.subarray(2).toString('utf8').split(/\r?\n/)[0].trim();
  if (!line) return null;
  const parts = line.split(/\s+/);
  return { interp: parts[0], arg: parts.slice(1).join(' ') };
}

function readExecHeader(p, mounts, cwd) {
  if (mounts && !mounts.isEmpty()) {
    const res = mounts.resolve(p, cwd, true);
    if (res.found && !res.syntheticDir && res.node && res.node.kind === 'file') {
      return res.node.data.subarray(0, Math.min(256, res.node.data.length));
    }
  }
  try {
    const fd = fs.openSync(p, 'r');
    try {
      const buf = Buffer.alloc(256);
      const n = fs.readSync(fd, buf, 0, 256, 0);
      return buf.subarray(0, n);
    } finally {
      fs.closeSync(fd);
    }
  } catch {
    return null;
  }
}

function lookupExecutableNode(program, cwd, envObj, mounts) {
  if (!program) return '';
  const isMountFile = (cand) => {
    if (!mounts || mounts.isEmpty()) return false;
    const res = mounts.resolve(cand, cwd, true);
    return res.found && !res.syntheticDir && res.node && res.node.kind === 'file';
  };
  const isHostFile = (cand) => {
    try { return fs.statSync(cand).isFile(); } catch { return false; }
  };
  if (program.includes('/') || program.includes('\\')) {
    if (isMountFile(program)) return normalizeGuestPosixPath(program, cwd);
    const abs = path.isAbsolute(program) ? program : path.join(cwd || process.cwd(), program);
    return isHostFile(abs) ? abs : '';
  }
  const pathKey = Object.keys(envObj || {}).find(k => k.toLowerCase() === 'path');
  const pathVal = pathKey ? String(envObj[pathKey] || '') : '';
  const dirs = [];
  for (const seg of pathVal.split(path.delimiter)) {
    if (!seg) continue;
    if (path.delimiter !== ':' && seg.startsWith('/') && seg.includes(':')) dirs.push(...seg.split(':'));
    else dirs.push(seg);
  }
  for (const dir of dirs) {
    if (!dir) continue;
    if (dir.startsWith('/') || dir.startsWith('\\')) {
      const mcand = `${dir.replace(/\\/g, '/').replace(/\/+$/, '')}/${program}`;
      if (isMountFile(mcand)) return mcand;
    }
    const cand = path.join(dir, program);
    if (isHostFile(cand)) return cand;
  }
  return '';
}

function isWasmBytes(buf) {
  return !!(buf && buf.length >= 8 &&
    buf[0] === 0x00 && buf[1] === 0x61 && buf[2] === 0x73 && buf[3] === 0x6d &&
    buf[4] === 0x01 && buf[5] === 0x00 && buf[6] === 0x00 && buf[7] === 0x00);
}

function readExecFullBytes(filePath, mounts, cwd) {
  if (mounts && !mounts.isEmpty()) {
    const res = mounts.resolve(filePath, cwd, true);
    if (res.found && !res.syntheticDir && res.node && res.node.kind === 'file' && res.node.data) {
      return res.node.data;
    }
  }
  try {
    return fs.readFileSync(filePath);
  } catch (_) {
    return null;
  }
}

export function resolveExecutableForKwemu(program, args, cwd, envObj, mounts) {
  const resolved = lookupExecutableNode(program, cwd, envObj, mounts);
  if (!resolved) return { program, args, isArm64: false, isWasm: false };
  let curPath = resolved;
  let curArgs = [...args];
  for (let hop = 0; hop < 4; hop++) {
    const hdr = readExecHeader(curPath, mounts, cwd);
    if (!hdr) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    if (isWasmBytes(hdr)) return { program: curPath, args: curArgs, isArm64: false, isWasm: true, wasmBytes: readExecFullBytes(curPath, mounts, cwd) };
    if (isArm64ElfBytes(hdr)) return { program: curPath, args: curArgs, isArm64: true, isWasm: false };
    const sb = parseShebangBuf(hdr);
    if (!sb) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    if ((sb.interp === '/usr/bin/env' || sb.interp.endsWith('/env')) && sb.arg) {
      const fields = sb.arg.split(/\s+/);
      const next = lookupExecutableNode(fields[0], cwd, envObj, mounts);
      if (!next) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
      curArgs = [...fields.slice(1), curPath, ...curArgs];
      curPath = next;
      continue;
    }
    const next = lookupExecutableNode(sb.interp, cwd, envObj, mounts);
    if (!next) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    curArgs = sb.arg ? [sb.arg, curPath, ...curArgs] : [curPath, ...curArgs];
    curPath = next;
  }
  const finalHdr = readExecHeader(curPath, mounts, cwd);
  if (isWasmBytes(finalHdr)) return { program: curPath, args: curArgs, isArm64: false, isWasm: true, wasmBytes: readExecFullBytes(curPath, mounts, cwd) };
  return { program: curPath, args: curArgs, isArm64: isArm64ElfBytes(finalHdr), isWasm: false };
}

async function ensureMountFileLoaded(cand, mounts, cwd) {
  if (!mounts || mounts.isEmpty() || typeof mounts.ensureToolchainLoaded !== 'function') return;
  const res = mounts.resolve(cand, cwd, true);
  if (res.found && !res.syntheticDir && res.node && res.node.kind === 'file' &&
      res.mount && !res.mount.lazyLoaded && res.mount.lazyTcName) {
    await mounts.ensureToolchainLoaded(res.mount.lazyTcName);
  } else if (!res.found && typeof mounts.unloadedToolchainForPath === 'function') {
    const tc = mounts.unloadedToolchainForPath(cand, cwd);
    if (tc) await mounts.ensureToolchainLoaded(tc);
  }
}

export async function resolveExecutableForKwemuAsync(program, args, cwd, envObj, mounts) {
  const resolved = lookupExecutableNode(program, cwd, envObj, mounts);
  if (!resolved) return { program, args, isArm64: false, isWasm: false };
  let curPath = resolved;
  let curArgs = [...args];
  for (let hop = 0; hop < 4; hop++) {
    await ensureMountFileLoaded(curPath, mounts, cwd);
    const hdr = readExecHeader(curPath, mounts, cwd);
    if (!hdr) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    if (isWasmBytes(hdr)) return { program: curPath, args: curArgs, isArm64: false, isWasm: true, wasmBytes: readExecFullBytes(curPath, mounts, cwd) };
    if (isArm64ElfBytes(hdr)) return { program: curPath, args: curArgs, isArm64: true, isWasm: false };
    const sb = parseShebangBuf(hdr);
    if (!sb) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    if ((sb.interp === '/usr/bin/env' || sb.interp.endsWith('/env')) && sb.arg) {
      const fields = sb.arg.split(/\s+/);
      const next = lookupExecutableNode(fields[0], cwd, envObj, mounts);
      if (!next) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
      curArgs = [...fields.slice(1), curPath, ...curArgs];
      curPath = next;
      continue;
    }
    const next = lookupExecutableNode(sb.interp, cwd, envObj, mounts);
    if (!next) return { program: curPath, args: curArgs, isArm64: false, isWasm: false };
    curArgs = sb.arg ? [sb.arg, curPath, ...curArgs] : [curPath, ...curArgs];
    curPath = next;
  }
  await ensureMountFileLoaded(curPath, mounts, cwd);
  const finalHdr = readExecHeader(curPath, mounts, cwd);
  if (isWasmBytes(finalHdr)) return { program: curPath, args: curArgs, isArm64: false, isWasm: true, wasmBytes: readExecFullBytes(curPath, mounts, cwd) };
  return { program: curPath, args: curArgs, isArm64: isArm64ElfBytes(finalHdr), isWasm: false };
}

// ─────────────────────────────────────────────────────────────────────────────
// runHost — instantiates and drives the WASM brain
// ─────────────────────────────────────────────────────────────────────────────
export function createNodeWashmhost(options = {}) {
  const hostState = new HostState(options);
  const env = makeBrainImports(hostState, options.args || [], options.ptyAddon).env;
  let running = null;

  const run = (brainWasm) => {
    if (running) throw new Error('Node washmhost instance can only run once');
    const originalStdinRawMode = hostState.stdin.isTTY ? hostState.stdin.isRaw : undefined;
    running = (async () => {
      try {
        L('[host] instantiating brain wasm...');
        const instantiated = await WebAssembly.instantiate(brainWasm, { env });
        const instance = brainWasm instanceof WebAssembly.Module ? instantiated : instantiated.instance;
        L('[host] brain wasm exports:', Object.keys(instance.exports));
        hostState.instance = instance;
        hostState.memory = instance.exports.memory;

        const runFunc = instance.exports.run;
        if (!runFunc) throw new Error('WASM module missing "run" export');

        L('[host] starting event loop');
        while (true) {
          hostState.drainQueue();
          if (hostState.forcedExitCode !== -1) return hostState.forcedExitCode;

          const result = runFunc();
          const retVal = typeof result === 'number' ? result : Number(result ?? 0);

          if (hostState.forcedExitCode !== -1) return hostState.forcedExitCode;
          if (hostState.completionQueue.length > 0) continue;
          if (!hostState.hasPending()) return retVal === -1 ? 0 : retVal;

          await new Promise(resolve => {
            const check = () => {
              if (hostState.forcedExitCode !== -1 || hostState.completionQueue.length > 0) resolve();
              else setImmediate(check);
            };
            setImmediate(check);
          });
        }
      } catch (err) {
        if (err === hostState.exitSignal) return hostState.forcedExitCode;
        throw err;
      } finally {
        if (typeof originalStdinRawMode === 'boolean' &&
            hostState.stdin.isTTY &&
            typeof hostState.stdin.setRawMode === 'function') {
          hostState.stdin.setRawMode(originalStdinRawMode);
        }
        hostState.jitMods.clear();
        hostState.removeSignalListeners();
        hostState.cancelPendingOperations();
        hostState.closeHandles();
      }
    })();
    return running;
  };

  return {
    env,
    run,
    signal: (signum) => hostState.deliverSignal(Number(signum)),
    resize: (cols, rows) => {
      if (Number.isFinite(Number(cols)) && Number(cols) > 0) hostState.terminalSize.cols = Number(cols);
      if (Number.isFinite(Number(rows)) && Number(rows) > 0) hostState.terminalSize.rows = Number(rows);
      hostState.deliverSignal(27);
      hostState.deliverSignal(28);
    },
    pushStdin: (data) => hostState.stdin.write(data),
    requestExit: (code) => hostState.requestExit(code),
    exitGuest: (code) => hostState.exitGuest(code),
    terminate: (code = 0) => {
      hostState.requestExit(code);
      hostState.cancelPendingOperations();
      hostState.closeHandles();
    },
    get cwd() { return hostState.cwd; }
  };
}

export async function runHost(brainWasm, argv, ptyAddon = null, extra = {}) {
  const userlandMounts = Boolean(extra.appConfig && extra.appConfig.userlandMounts === true);
  const { mountSpecs, filteredArgs } = userlandMounts
    ? { mountSpecs: [], filteredArgs: argv || [] }
    : splitMountArgs(argv || []);
  let mounts = userlandMounts ? null : await loadMounts(mountSpecs, {
    brotWasm: extra.brotWasm || null,
    appConfig: extra.appConfig || null,
  });
  const nodeWasm = extra.nodeWasm && extra.nodeWasm.length > 0 ? extra.nodeWasm : null;
  if (nodeWasm) {
    if (!mounts) {
      mounts = new MountTable();
      mounts.specs = [];
    }
    const nodeMount = mounts.addMount('/');
    for (const p of [
      '.mohabbat/bin/node', 'usr/bin/node', 'bin/node',
      '.mohabbat/bin/npm', 'usr/bin/npm', 'bin/npm',
      '.mohabbat/bin/npx', 'usr/bin/npx', 'bin/npx',
      '.mohabbat/bin/sh', 'usr/bin/sh', 'bin/sh',
      '.mohabbat/bin/bash', 'usr/bin/bash', 'bin/bash',
    ]) {
      MountTable.insertFile(nodeMount, p, nodeWasm, 0o755, 0n);
    }
  }
  let env = mounts ? mergeMountEnvObject(process.env, mounts.specs || []) : undefined;
  if (nodeWasm) {
    env = env ? { ...env } : { ...process.env };
    const sep = path.delimiter;
    const pathKey = Object.keys(env).find(k => k.toLowerCase() === 'path') || 'PATH';
    env[pathKey] = env[pathKey] ? `/.mohabbat/bin${sep}${env[pathKey]}` : '/.mohabbat/bin';
  }
  return createNodeWashmhost({
    args: filteredArgs,
    env,
    ptyAddon,
    mounts,
    kwemuWasm: extra.kwemuWasm || null,
    nodeWasm,
    brotWasm: extra.brotWasm || null,
    listenProcessSignals: true
  }).run(brainWasm);
}

// ─────────────────────────────────────────────────────────────────────────────
// CLI mode: node index.js <brain.wasm> [args...]
// ─────────────────────────────────────────────────────────────────────────────
const isMain = process.argv[1] && (
  import.meta.url.startsWith('file:') &&
  fileURLToPath(import.meta.url) === fs.realpathSync(process.argv[1])
);
if (isMain) {
  const cliArgs = process.argv.slice(2);
  let addonPath = null;
  let explicitAddonPath = false;
  if (cliArgs[0] === '--node-pty-addon') {
    addonPath = cliArgs[1] || null;
    explicitAddonPath = true;
    cliArgs.splice(0, 2);
  }
  const brainPath = cliArgs[0];
  if (!brainPath) {
    console.error('Usage: node index.js [--node-pty-addon <path>] <brain.wasm> [args...]');
    process.exitCode = 1;
  } else {
    const brainWasm = fs.readFileSync(brainPath);
    const argv = cliArgs; // argv[0] = wasm path, matches washmhost convention
    if (!addonPath) {
      const hostDir = path.dirname(fileURLToPath(import.meta.url));
      const addonName = `nodepty-${process.platform}-${process.arch}.node`;
      addonPath = path.join(hostDir, addonName);
      if (!fs.existsSync(addonPath)) {
        const buildAddon = path.join(hostDir, '..', '..', '..', 'target', 'mohabbat-build', addonName);
        if (fs.existsSync(buildAddon)) addonPath = buildAddon;
      }
    }
    if (explicitAddonPath && !fs.existsSync(addonPath)) {
      throw new Error(`Node PTY addon does not exist: ${addonPath}`);
    }
    const ptyAddon = fs.existsSync(addonPath)
      ? createRequire(import.meta.url)(addonPath)
      : null;
    runHost(brainWasm, argv, ptyAddon).then(
      code => { process.exitCode = code; },
      err => {
        console.error(err);
        process.exitCode = 1;
      }
    );
  }
}

export { HostState, READ_FLAG_POSITIONAL, WRITE_FLAG_POSITIONAL, translatePath };
