// Core Node.js v22 & WinterTC stdlib over __rusticated.* native bindings.
(function (global) {
  'use strict';

  const R = global.__rusticated;

  // ── TextEncoder / TextDecoder / Base64 ───────────────────────────────────
  class TextEncoder {
    constructor() { this.encoding = 'utf-8'; }
    encode(str = '') {
      const s = String(str);
      const out = [];
      for (let i = 0; i < s.length; i++) {
        let c = s.charCodeAt(i);
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
          const lo = s.charCodeAt(i + 1);
          if (lo >= 0xDC00 && lo <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
            i++;
          }
        }
        if (c < 0x80) out.push(c);
        else if (c < 0x800) out.push(0xC0 | (c >> 6), 0x80 | (c & 0x3F));
        else if (c < 0x10000) out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
        else out.push(0xF0 | (c >> 18), 0x80 | ((c >> 12) & 0x3F), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
      }
      return new Uint8Array(out);
    }
    encodeInto(src, dest) {
      const s = String(src);
      let read = 0;
      let written = 0;
      for (let i = 0; i < s.length; i++) {
        let c = s.charCodeAt(i);
        let units = 1;
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
          const lo = s.charCodeAt(i + 1);
          if (lo >= 0xDC00 && lo <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
            units = 2;
          }
        }
        const need = c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
        if (written + need > dest.length) break;
        if (need === 1) {
          dest[written++] = c;
        } else if (need === 2) {
          dest[written++] = 0xC0 | (c >> 6);
          dest[written++] = 0x80 | (c & 0x3F);
        } else if (need === 3) {
          dest[written++] = 0xE0 | (c >> 12);
          dest[written++] = 0x80 | ((c >> 6) & 0x3F);
          dest[written++] = 0x80 | (c & 0x3F);
        } else {
          dest[written++] = 0xF0 | (c >> 18);
          dest[written++] = 0x80 | ((c >> 12) & 0x3F);
          dest[written++] = 0x80 | ((c >> 6) & 0x3F);
          dest[written++] = 0x80 | (c & 0x3F);
        }
        read += units;
        if (units === 2) i++;
      }
      return { read, written };
    }
  }

  class TextDecoder {
    constructor(label = 'utf-8', opts = {}) {
      const l = String(label).trim().toLowerCase();
      if (l === 'utf8' || l === 'utf-8' || l === 'unicode-1-1-utf-8') this.encoding = 'utf-8';
      else if (l === 'latin1' || l === 'iso-8859-1' || l === 'windows-1252' || l === 'ascii' || l === 'us-ascii') this.encoding = l === 'ascii' || l === 'us-ascii' ? 'ascii' : 'windows-1252';
      else if (l === 'utf-16le' || l === 'utf-16' || l === 'ucs-2' || l === 'ucs2') this.encoding = 'utf-16le';
      else throw new RangeError(`The encoding label provided ('${label}') is invalid.`);
      this.fatal = !!opts.fatal;
      this.ignoreBOM = !!opts.ignoreBOM;
    }
    decode(input) {
      if (!input) return '';
      const bytes = input instanceof Uint8Array
        ? input
        : ArrayBuffer.isView(input)
          ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength)
          : new Uint8Array(input);
      if (bytes.length === 0) return '';
      if (this.encoding === 'windows-1252' || this.encoding === 'ascii') {
        const mask = this.encoding === 'ascii' ? 0x7F : 0xFF;
        const parts = [];
        for (let off = 0; off < bytes.length; off += 4096) {
          const end = Math.min(off + 4096, bytes.length);
          const arr = new Array(end - off);
          for (let j = off; j < end; j++) arr[j - off] = bytes[j] & mask;
          parts.push(String.fromCharCode.apply(null, arr));
        }
        return parts.join('');
      }
      if (this.encoding === 'utf-16le') {
        let off = (!this.ignoreBOM && bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) ? 2 : 0;
        let s = '';
        for (; off + 1 < bytes.length; off += 2) s += String.fromCharCode(bytes[off] | (bytes[off + 1] << 8));
        return s;
      }
      if (!this.fatal && R.zlib && typeof R.zlib.utf8Decode === 'function') {
        return R.zlib.utf8Decode(bytes, this.ignoreBOM);
      }
      let i = 0;
      if (!this.ignoreBOM && bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
        i = 3;
      }
      const CHUNK = 4096;
      const parts = [];
      let codes = [];
      const bad = () => {
        if (this.fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
        codes.push(0xFFFD);
      };
      while (i < bytes.length) {
        const b0 = bytes[i++];
        if (b0 < 0x80) {
          codes.push(b0);
        } else if (b0 >= 0xC2 && b0 <= 0xDF) {
          if (i < bytes.length && (bytes[i] & 0xC0) === 0x80) {
            codes.push(((b0 & 0x1F) << 6) | (bytes[i++] & 0x3F));
          } else bad();
        } else if (b0 >= 0xE0 && b0 <= 0xEF) {
          if (i + 1 < bytes.length && (bytes[i] & 0xC0) === 0x80 && (bytes[i + 1] & 0xC0) === 0x80) {
            const cp = ((b0 & 0x0F) << 12) | ((bytes[i] & 0x3F) << 6) | (bytes[i + 1] & 0x3F);
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) bad();
            else { codes.push(cp); i += 2; }
          } else bad();
        } else if (b0 >= 0xF0 && b0 <= 0xF4) {
          if (i + 2 < bytes.length && (bytes[i] & 0xC0) === 0x80 && (bytes[i + 1] & 0xC0) === 0x80 && (bytes[i + 2] & 0xC0) === 0x80) {
            const cp = ((b0 & 0x07) << 18) | ((bytes[i] & 0x3F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F);
            if (cp < 0x10000 || cp > 0x10FFFF) bad();
            else {
              const off = cp - 0x10000;
              codes.push(0xD800 + (off >> 10), 0xDC00 + (off & 0x3FF));
              i += 3;
            }
          } else bad();
        } else {
          bad();
        }
        if (codes.length >= CHUNK) {
          parts.push(String.fromCharCode.apply(null, codes));
          codes.length = 0;
        }
      }
      if (codes.length > 0) parts.push(String.fromCharCode.apply(null, codes));
      return parts.join('');
    }
  }

  const B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function bytesToBase64(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i += 3) {
      const a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
      const tri = (a << 16) | (b << 8) | c;
      out += B64_CHARS[(tri >> 18) & 63] + B64_CHARS[(tri >> 12) & 63] +
        (i + 1 < bytes.length ? B64_CHARS[(tri >> 6) & 63] : '=') +
        (i + 2 < bytes.length ? B64_CHARS[tri & 63] : '=');
    }
    return out;
  }
  function base64ToBytes(str) {
    const clean = String(str).replace(/-/g, '+').replace(/_/g, '/').replace(/[\s=]+/g, '');
    const out = [];
    for (let i = 0; i < clean.length; i += 4) {
      const a = B64_CHARS.indexOf(clean[i]);
      const b = B64_CHARS.indexOf(clean[i + 1]);
      const c = i + 2 < clean.length ? B64_CHARS.indexOf(clean[i + 2]) : -1;
      const d = i + 3 < clean.length ? B64_CHARS.indexOf(clean[i + 3]) : -1;
      if (a < 0 || b < 0) break;
      out.push((a << 2) | (b >> 4));
      if (c >= 0) out.push(((b & 15) << 4) | (c >> 2));
      if (d >= 0) out.push(((c & 3) << 6) | d);
    }
    return new Uint8Array(out);
  }
  function btoa(s) {
    const bytes = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i) & 0xFF;
    return bytesToBase64(bytes);
  }
  function atob(s) {
    const bytes = base64ToBytes(s);
    let out = '';
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  const _enc = new TextEncoder();
  const _dec = new TextDecoder();

  // ── Buffer ───────────────────────────────────────────────────────────────
  const VALID_ENCODINGS = new Set(['utf8', 'utf-8', 'ascii', 'latin1', 'binary', 'hex', 'base64', 'base64url', 'utf16le', 'ucs2', 'ucs-2', 'utf-16le']);

  function normalizeEncoding(enc) {
    if (!enc) return 'utf8';
    const e = String(enc).toLowerCase();
    if (e === 'utf-8') return 'utf8';
    if (e === 'binary') return 'latin1';
    if (e === 'ucs2' || e === 'ucs-2' || e === 'utf-16le') return 'utf16le';
    return e;
  }

  function encodeStringToBytes(str, encoding) {
    const enc = normalizeEncoding(encoding);
    if (enc === 'base64' || enc === 'base64url') return base64ToBytes(str);
    if (enc === 'hex') {
      const len = Math.floor(str.length / 2);
      const out = new Uint8Array(len);
      for (let i = 0; i < len; i++) {
        const v = parseInt(str.slice(i * 2, i * 2 + 2), 16);
        if (Number.isNaN(v)) return out.subarray(0, i);
        out[i] = v;
      }
      return out;
    }
    if (enc === 'latin1' || enc === 'ascii') {
      const out = new Uint8Array(str.length);
      for (let i = 0; i < str.length; i++) out[i] = str.charCodeAt(i) & 0xFF;
      return out;
    }
    if (enc === 'utf16le') {
      const out = new Uint8Array(str.length * 2);
      for (let i = 0; i < str.length; i++) {
        const c = str.charCodeAt(i);
        out[i * 2] = c & 0xFF;
        out[i * 2 + 1] = (c >> 8) & 0xFF;
      }
      return out;
    }
    return _enc.encode(str);
  }

  function decodeBytesToString(slice, encoding) {
    const enc = normalizeEncoding(encoding);
    if (enc === 'hex') {
      let s = '';
      for (let i = 0; i < slice.length; i++) s += slice[i].toString(16).padStart(2, '0');
      return s;
    }
    if (enc === 'base64') return bytesToBase64(slice);
    if (enc === 'base64url') return bytesToBase64(slice).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    if (enc === 'latin1') {
      const parts = [];
      for (let i = 0; i < slice.length; i += 4096) {
        parts.push(String.fromCharCode.apply(null, slice.subarray(i, Math.min(i + 4096, slice.length))));
      }
      return parts.join('');
    }
    if (enc === 'ascii') {
      const parts = [];
      for (let i = 0; i < slice.length; i += 4096) {
        const end = Math.min(i + 4096, slice.length);
        const chunk = new Array(end - i);
        for (let j = i; j < end; j++) chunk[j - i] = slice[j] & 0x7F;
        parts.push(String.fromCharCode.apply(null, chunk));
      }
      return parts.join('');
    }
    if (enc === 'utf16le') {
      let s = '';
      for (let i = 0; i + 1 < slice.length; i += 2) s += String.fromCharCode(slice[i] | (slice[i + 1] << 8));
      return s;
    }
    return _dec.decode(slice);
  }

  function formatReceived(val) {
    if (val === null) return ' Received null';
    if (val === undefined) return ' Received undefined';
    if (typeof val === 'function' && val.name) return ` Received function ${val.name}`;
    if (typeof val === 'object') {
      if (val.constructor && val.constructor.name) return ` Received an instance of ${val.constructor.name}`;
      return ' Received an object';
    }
    return ` Received type ${typeof val} (${typeof val === 'string' ? `'${val}'` : String(val)})`;
  }

  function errInvalidArgType(name, expected, actual) {
    const err = new TypeError(`The "${name}" argument must be ${expected}.${formatReceived(actual)}`);
    err.code = 'ERR_INVALID_ARG_TYPE';
    return err;
  }

  function checkOffset(offset, ext, length) {
    if (length < ext) {
      const err = new RangeError('Attempt to access memory outside buffer bounds');
      err.code = 'ERR_BUFFER_OUT_OF_BOUNDS';
      throw err;
    }
    if (typeof offset !== 'number' || Number.isNaN(offset) || offset < 0 || offset + ext > length) {
      const err = new RangeError(`The value of "offset" is out of range. It must be >= 0 and <= ${length - ext}. Received ${offset}`);
      err.code = 'ERR_OUT_OF_RANGE';
      throw err;
    }
  }

  class Buffer extends Uint8Array {
    static from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        return new Buffer(encodeStringToBytes(value, encodingOrOffset));
      }
      if (value instanceof ArrayBuffer) {
        const off = encodingOrOffset || 0;
        const view = length === undefined ? new Uint8Array(value, off) : new Uint8Array(value, off, length);
        const b = new Buffer(view.buffer, view.byteOffset, view.byteLength);
        return b;
      }
      if (ArrayBuffer.isView(value)) {
        const copy = new Buffer(value.byteLength);
        copy.set(new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
        return copy;
      }
      if (value && typeof value === 'object' && value.type === 'Buffer' && Array.isArray(value.data)) {
        return new Buffer(value.data);
      }
      if (value == null) {
        const err = new TypeError('The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      return new Buffer(value);
    }
    static alloc(size, fill, encoding) {
      if (typeof size !== 'number' || size < 0) {
        const err = new RangeError(`Invalid buffer size: ${size}`);
        err.code = 'ERR_INVALID_ARG_VALUE';
        throw err;
      }
      const b = new Buffer(size);
      if (fill !== undefined && size > 0) b.fill(fill, 0, size, encoding);
      return b;
    }
    static allocUnsafe(size) { return Buffer.alloc(size); }
    static allocUnsafeSlow(size) { return Buffer.alloc(size); }
    static isBuffer(obj) { return obj instanceof Buffer; }
    static isEncoding(enc) { return typeof enc === 'string' && VALID_ENCODINGS.has(enc.toLowerCase()); }
    static byteLength(val, encoding) {
      if (typeof val === 'string') return encodeStringToBytes(val, encoding).length;
      if (val && typeof val.byteLength === 'number') return val.byteLength;
      return val ? val.length || 0 : 0;
    }
    static compare(a, b) {
      if (!(a instanceof Uint8Array) || !(b instanceof Uint8Array)) {
        const err = new TypeError('Arguments must be Buffer or Uint8Array');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      const len = Math.min(a.length, b.length);
      for (let i = 0; i < len; i++) {
        if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1;
      }
      if (a.length !== b.length) return a.length < b.length ? -1 : 1;
      return 0;
    }
    static concat(list, totalLength) {
      if (!Array.isArray(list)) {
        throw errInvalidArgType('list', 'an instance of Array', list);
      }
      if (list.length === 0) return Buffer.alloc(0);
      for (let i = 0; i < list.length; i++) {
        if (!(list[i] instanceof Uint8Array)) {
          throw errInvalidArgType(`list[${i}]`, 'an instance of Buffer or Uint8Array', list[i]);
        }
      }
      let total = totalLength;
      if (total === undefined) {
        total = 0;
        for (let i = 0; i < list.length; i++) total += list[i].length;
      }
      const out = new Buffer(total);
      let off = 0;
      for (let i = 0; i < list.length && off < total; i++) {
        const chunk = list[i];
        const n = Math.min(chunk.length, total - off);
        out.set(chunk.subarray(0, n), off);
        off += n;
      }
      return out;
    }

    _dv() { return new DataView(this.buffer, this.byteOffset, this.byteLength); }

    toString(encoding = 'utf8', start = 0, end = this.length) {
      const s = Math.max(0, start | 0);
      const e = Math.min(this.length, end === undefined ? this.length : end | 0);
      if (s >= e) return '';
      return decodeBytesToString(this.subarray(s, e), encoding);
    }
    toJSON() { return { type: 'Buffer', data: Array.from(this) }; }
    subarray(start, end) {
      const sub = super.subarray(start, end);
      Object.setPrototypeOf(sub, Buffer.prototype);
      return sub;
    }
    slice(start, end) { return this.subarray(start, end); }
    equals(other) {
      if (!(other instanceof Uint8Array)) {
        throw errInvalidArgType('otherBuffer', 'an instance of Buffer or Uint8Array', other);
      }
      return Buffer.compare(this, other) === 0;
    }
    compare(target, targetStart, targetEnd, sourceStart, sourceEnd) {
      if (!(target instanceof Uint8Array)) {
        throw errInvalidArgType('target', 'an instance of Buffer or Uint8Array', target);
      }
      if (targetStart === undefined) targetStart = 0;
      else if (typeof targetStart !== 'number') throw errInvalidArgType('targetStart', 'of type number', targetStart);
      if (targetEnd === undefined) targetEnd = target.length;
      else if (typeof targetEnd !== 'number') throw errInvalidArgType('targetEnd', 'of type number', targetEnd);
      if (sourceStart === undefined) sourceStart = 0;
      else if (typeof sourceStart !== 'number') throw errInvalidArgType('sourceStart', 'of type number', sourceStart);
      if (sourceEnd === undefined) sourceEnd = this.length;
      else if (typeof sourceEnd !== 'number') throw errInvalidArgType('sourceEnd', 'of type number', sourceEnd);

      const checkRange = (name, val, max) => {
        if (!Number.isFinite(val) || val < 0 || val > max) {
          const err = new RangeError(`The value of "${name}" is out of range. It must be >= 0 && <= ${max}. Received ${val}`);
          err.code = 'ERR_OUT_OF_RANGE';
          throw err;
        }
      };
      checkRange('targetStart', targetStart, 0x7fffffff);
      checkRange('targetEnd', targetEnd, target.length);
      checkRange('sourceStart', sourceStart, 0x7fffffff);
      checkRange('sourceEnd', sourceEnd, this.length);
      if (targetStart >= targetEnd) return sourceStart >= sourceEnd ? 0 : 1;
      if (sourceStart >= sourceEnd) return -1;
      return Buffer.compare(this.subarray(sourceStart, sourceEnd), target.subarray(targetStart, targetEnd));
    }
    copy(target, targetStart = 0, sourceStart = 0, sourceEnd = this.length) {
      const tStart = Math.max(0, targetStart | 0);
      const sStart = Math.max(0, sourceStart | 0);
      const sEnd = Math.min(this.length, sourceEnd === undefined ? this.length : sourceEnd | 0);
      if (sStart >= sEnd || tStart >= target.length) return 0;
      const len = Math.min(sEnd - sStart, target.length - tStart);
      target.set(this.subarray(sStart, sStart + len), tStart);
      return len;
    }
    fill(val, offset = 0, end = this.length, encoding = 'utf8') {
      if (typeof offset === 'string') { encoding = offset; offset = 0; end = this.length; }
      else if (typeof end === 'string') { encoding = end; end = this.length; }
      const s = Math.max(0, offset | 0);
      const e = Math.min(this.length, end | 0);
      if (s >= e) return this;
      if (typeof val === 'number') {
        super.fill(val & 0xFF, s, e);
        return this;
      }
      const pat = typeof val === 'string' ? encodeStringToBytes(val, encoding) : val;
      if (!pat || pat.length === 0) {
        super.fill(0, s, e);
        return this;
      }
      for (let i = s; i < e; i++) this[i] = pat[(i - s) % pat.length];
      return this;
    }
    write(string, offset = 0, length, encoding = 'utf8') {
      if (typeof offset === 'string') { encoding = offset; offset = 0; length = this.length; }
      else if (typeof length === 'string') { encoding = length; length = this.length - offset; }
      if (!Buffer.isEncoding(encoding)) {
        const err = new TypeError(`Unknown encoding: ${encoding}`);
        err.code = 'ERR_UNKNOWN_ENCODING';
        throw err;
      }
      const off = offset | 0;
      if (typeof offset !== 'number' || Number.isNaN(offset) || offset < 0 || offset > this.length) {
        const err = new RangeError(`The value of "offset" is out of range. It must be >= 0 && <= ${this.length}. Received ${offset}`);
        err.code = 'ERR_OUT_OF_RANGE';
        throw err;
      }
      if (length !== undefined && length < 0) {
        const err = new RangeError('Attempt to write outside buffer bounds');
        err.code = 'ERR_BUFFER_OUT_OF_BOUNDS';
        throw err;
      }
      const maxLen = length === undefined ? this.length - off : Math.min(length | 0, this.length - off);
      if (maxLen <= 0) return 0;
      const norm = normalizeEncoding(encoding);
      const effMax = norm === 'utf16le' ? (maxLen & ~1) : maxLen;
      if (effMax <= 0) return 0;
      const bytes = encodeStringToBytes(String(string), encoding);
      let n = Math.min(bytes.length, effMax);
      if (norm === 'utf16le') n &= ~1;
      this.set(bytes.subarray(0, n), off);
      return n;
    }
    asciiWrite(string, offset = 0, length) { return this.write(string, offset, length, 'ascii'); }
    latin1Write(string, offset = 0, length) { return this.write(string, offset, length, 'latin1'); }
    utf8Write(string, offset = 0, length) { return this.write(string, offset, length, 'utf8'); }
    indexOf(val, byteOffset = 0, encoding = 'utf8') {
      if (typeof byteOffset === 'string') { encoding = byteOffset; byteOffset = 0; }
      const needle = typeof val === 'number' ? new Uint8Array([val & 0xFF])
        : typeof val === 'string' ? encodeStringToBytes(val, encoding) : val;
      let start = byteOffset | 0;
      if (start < 0) start = Math.max(0, this.length + start);
      if (needle.length === 0) return start <= this.length ? start : this.length;
      outer: for (let i = start; i <= this.length - needle.length; i++) {
        for (let j = 0; j < needle.length; j++) {
          if (this[i + j] !== needle[j]) continue outer;
        }
        return i;
      }
      return -1;
    }
    lastIndexOf(val, byteOffset = this.length - 1, encoding = 'utf8') {
      if (typeof byteOffset === 'string') { encoding = byteOffset; byteOffset = this.length - 1; }
      const needle = typeof val === 'number' ? new Uint8Array([val & 0xFF])
        : typeof val === 'string' ? encodeStringToBytes(val, encoding) : val;
      let start = byteOffset | 0;
      if (start < 0) start = this.length + start;
      start = Math.min(start, this.length - needle.length);
      if (needle.length === 0) return Math.max(0, Math.min(byteOffset, this.length));
      outer: for (let i = start; i >= 0; i--) {
        for (let j = 0; j < needle.length; j++) {
          if (this[i + j] !== needle[j]) continue outer;
        }
        return i;
      }
      return -1;
    }
    includes(val, byteOffset, encoding) { return this.indexOf(val, byteOffset, encoding) !== -1; }
    swap16() {
      if (this.length % 2 !== 0) throw new RangeError('Buffer size must be a multiple of 16-bits');
      for (let i = 0; i < this.length; i += 2) { const t = this[i]; this[i] = this[i + 1]; this[i + 1] = t; }
      return this;
    }
    swap32() {
      if (this.length % 4 !== 0) throw new RangeError('Buffer size must be a multiple of 32-bits');
      for (let i = 0; i < this.length; i += 4) {
        const a = this[i], b = this[i + 1];
        this[i] = this[i + 3]; this[i + 1] = this[i + 2]; this[i + 2] = b; this[i + 3] = a;
      }
      return this;
    }
    swap64() {
      if (this.length % 8 !== 0) throw new RangeError('Buffer size must be a multiple of 64-bits');
      for (let i = 0; i < this.length; i += 8) {
        for (let j = 0; j < 4; j++) { const t = this[i + j]; this[i + j] = this[i + 7 - j]; this[i + 7 - j] = t; }
      }
      return this;
    }

    // Binary reads
    readInt8(off = 0) { checkOffset(off, 1, this.length); return this._dv().getInt8(off); }
    readUInt8(off = 0) { checkOffset(off, 1, this.length); return this[off]; }
    readUint8(off = 0) { return this.readUInt8(off); }
    readInt16LE(off = 0) { checkOffset(off, 2, this.length); return this._dv().getInt16(off, true); }
    readInt16BE(off = 0) { checkOffset(off, 2, this.length); return this._dv().getInt16(off, false); }
    readUInt16LE(off = 0) { checkOffset(off, 2, this.length); return this._dv().getUint16(off, true); }
    readUint16LE(off = 0) { return this.readUInt16LE(off); }
    readUInt16BE(off = 0) { checkOffset(off, 2, this.length); return this._dv().getUint16(off, false); }
    readUint16BE(off = 0) { return this.readUInt16BE(off); }
    readInt32LE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getInt32(off, true); }
    readInt32BE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getInt32(off, false); }
    readUInt32LE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getUint32(off, true); }
    readUint32LE(off = 0) { return this.readUInt32LE(off); }
    readUInt32BE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getUint32(off, false); }
    readUint32BE(off = 0) { return this.readUInt32BE(off); }
    readFloatLE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getFloat32(off, true); }
    readFloatBE(off = 0) { checkOffset(off, 4, this.length); return this._dv().getFloat32(off, false); }
    readDoubleLE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getFloat64(off, true); }
    readDoubleBE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getFloat64(off, false); }
    readBigInt64LE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getBigInt64(off, true); }
    readBigInt64BE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getBigInt64(off, false); }
    readBigUInt64LE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getBigUint64(off, true); }
    readBigUint64LE(off = 0) { return this.readBigUInt64LE(off); }
    readBigUInt64BE(off = 0) { checkOffset(off, 8, this.length); return this._dv().getBigUint64(off, false); }
    readBigUint64BE(off = 0) { return this.readBigUInt64BE(off); }
    readUIntLE(off, byteLength) {
      checkOffset(off, byteLength, this.length);
      let val = this[off], mul = 1;
      for (let i = 1; i < byteLength; i++) { mul *= 0x100; val += this[off + i] * mul; }
      return val;
    }
    readUintLE(off, byteLength) { return this.readUIntLE(off, byteLength); }
    readUIntBE(off, byteLength) {
      checkOffset(off, byteLength, this.length);
      let val = this[off + byteLength - 1], mul = 1;
      for (let i = byteLength - 2; i >= 0; i--) { mul *= 0x100; val += this[off + i] * mul; }
      return val;
    }
    readUintBE(off, byteLength) { return this.readUIntBE(off, byteLength); }
    readIntLE(off, byteLength) {
      let val = this.readUIntLE(off, byteLength);
      const limit = Math.pow(2, byteLength * 8 - 1);
      if (val >= limit) val -= limit * 2;
      return val;
    }
    readIntBE(off, byteLength) {
      let val = this.readUIntBE(off, byteLength);
      const limit = Math.pow(2, byteLength * 8 - 1);
      if (val >= limit) val -= limit * 2;
      return val;
    }

    // Binary writes
    writeInt8(v, off = 0) { checkOffset(off, 1, this.length); this._dv().setInt8(off, v); return off + 1; }
    writeUInt8(v, off = 0) { checkOffset(off, 1, this.length); this[off] = v & 0xFF; return off + 1; }
    writeUint8(v, off = 0) { return this.writeUInt8(v, off); }
    writeInt16LE(v, off = 0) { checkOffset(off, 2, this.length); this._dv().setInt16(off, v, true); return off + 2; }
    writeInt16BE(v, off = 0) { checkOffset(off, 2, this.length); this._dv().setInt16(off, v, false); return off + 2; }
    writeUInt16LE(v, off = 0) { checkOffset(off, 2, this.length); this._dv().setUint16(off, v, true); return off + 2; }
    writeUint16LE(v, off = 0) { return this.writeUInt16LE(v, off); }
    writeUInt16BE(v, off = 0) { checkOffset(off, 2, this.length); this._dv().setUint16(off, v, false); return off + 2; }
    writeUint16BE(v, off = 0) { return this.writeUInt16BE(v, off); }
    writeInt32LE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setInt32(off, v, true); return off + 4; }
    writeInt32BE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setInt32(off, v, false); return off + 4; }
    writeUInt32LE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setUint32(off, v, true); return off + 4; }
    writeUint32LE(v, off = 0) { return this.writeUInt32LE(v, off); }
    writeUInt32BE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setUint32(off, v, false); return off + 4; }
    writeUint32BE(v, off = 0) { return this.writeUInt32BE(v, off); }
    writeFloatLE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setFloat32(off, v, true); return off + 4; }
    writeFloatBE(v, off = 0) { checkOffset(off, 4, this.length); this._dv().setFloat32(off, v, false); return off + 4; }
    writeDoubleLE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setFloat64(off, v, true); return off + 8; }
    writeDoubleBE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setFloat64(off, v, false); return off + 8; }
    writeBigInt64LE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setBigInt64(off, v, true); return off + 8; }
    writeBigInt64BE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setBigInt64(off, v, false); return off + 8; }
    writeBigUInt64LE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setBigUint64(off, v, true); return off + 8; }
    writeBigUint64LE(v, off = 0) { return this.writeBigUInt64LE(v, off); }
    writeBigUInt64BE(v, off = 0) { checkOffset(off, 8, this.length); this._dv().setBigUint64(off, v, false); return off + 8; }
    writeBigUint64BE(v, off = 0) { return this.writeBigUInt64BE(v, off); }
    writeUIntLE(v, off, byteLength) {
      checkOffset(off, byteLength, this.length);
      let cur = v;
      for (let i = 0; i < byteLength; i++) { this[off + i] = cur & 0xFF; cur = Math.floor(cur / 0x100); }
      return off + byteLength;
    }
    writeUintLE(v, off, byteLength) { return this.writeUIntLE(v, off, byteLength); }
    writeUIntBE(v, off, byteLength) {
      checkOffset(off, byteLength, this.length);
      let cur = v;
      for (let i = byteLength - 1; i >= 0; i--) { this[off + i] = cur & 0xFF; cur = Math.floor(cur / 0x100); }
      return off + byteLength;
    }
    writeUintBE(v, off, byteLength) { return this.writeUIntBE(v, off, byteLength); }
    writeIntLE(v, off, byteLength) {
      let cur = v < 0 ? v + Math.pow(2, byteLength * 8) : v;
      return this.writeUIntLE(cur, off, byteLength);
    }
    writeIntBE(v, off, byteLength) {
      let cur = v < 0 ? v + Math.pow(2, byteLength * 8) : v;
      return this.writeUIntBE(cur, off, byteLength);
    }
  }
  Buffer.poolSize = 8192;

  // ── EventEmitter ─────────────────────────────────────────────────────────
  class EventEmitter {
    constructor() {
      this._events = Object.create(null);
      this._maxListeners = undefined;
    }
    setMaxListeners(n) { this._maxListeners = n; return this; }
    getMaxListeners() { return this._maxListeners !== undefined ? this._maxListeners : EventEmitter.defaultMaxListeners; }
    _add(event, fn, prepend) {
      if (typeof fn !== 'function') throw new TypeError('The "listener" argument must be of type Function');
      if (!this._events) this._events = Object.create(null);
      if (this._events.newListener && event !== 'newListener') {
        this.emit('newListener', event, fn.listener || fn);
      }
      const list = this._events[event] || (this._events[event] = []);
      if (prepend) list.unshift(fn);
      else list.push(fn);
      return this;
    }
    on(event, fn) { return this._add(event, fn, false); }
    addListener(event, fn) { return this._add(event, fn, false); }
    prependListener(event, fn) { return this._add(event, fn, true); }
    once(event, fn) {
      if (typeof fn !== 'function') throw new TypeError('The "listener" argument must be of type Function');
      let fired = false;
      const wrap = (...args) => {
        if (fired) return;
        fired = true;
        this.off(event, wrap);
        fn.apply(this, args);
      };
      wrap.listener = fn;
      return this.on(event, wrap);
    }
    prependOnceListener(event, fn) {
      if (typeof fn !== 'function') throw new TypeError('The "listener" argument must be of type Function');
      let fired = false;
      const wrap = (...args) => {
        if (fired) return;
        fired = true;
        this.off(event, wrap);
        fn.apply(this, args);
      };
      wrap.listener = fn;
      return this.prependListener(event, wrap);
    }
    off(event, fn) {
      if (typeof fn !== 'function') throw new TypeError('The "listener" argument must be of type Function');
      const list = this._events && this._events[event];
      if (!list) return this;
      for (let i = list.length - 1; i >= 0; i--) {
        if (list[i] === fn || list[i].listener === fn) {
          const removed = list.splice(i, 1)[0];
          if (list.length === 0) delete this._events[event];
          if (this._events.removeListener && event !== 'removeListener') {
            this.emit('removeListener', event, removed.listener || removed);
          }
          break;
        }
      }
      return this;
    }
    removeListener(event, fn) { return this.off(event, fn); }
    removeAllListeners(event) {
      if (!this._events) return this;
      if (event === undefined) {
        const keys = Reflect.ownKeys(this._events);
        for (const k of keys) { if (k !== 'removeListener') this.removeAllListeners(k); }
        delete this._events.removeListener;
        this._events = Object.create(null);
      } else {
        const list = this._events[event];
        delete this._events[event];
        if (list && this._events.removeListener && event !== 'removeListener') {
          for (let i = list.length - 1; i >= 0; i--) {
            this.emit('removeListener', event, list[i].listener || list[i]);
          }
        }
      }
      return this;
    }
    rawListeners(event) { return this._events && this._events[event] ? this._events[event].slice() : []; }
    listeners(event) { return this.rawListeners(event).map(l => l.listener || l); }
    listenerCount(event) { return this._events && this._events[event] ? this._events[event].length : 0; }
    eventNames() { return this._events ? Reflect.ownKeys(this._events) : []; }
    emit(event, ...args) {
      const list = this._events && this._events[event];
      if (!list || list.length === 0) {
        if (event === 'error') {
          const er = args[0];
          if (er instanceof Error) throw er;
          const err = new Error('Unhandled error.' + (er !== undefined ? ` (${er})` : ''));
          err.context = er;
          throw err;
        }
        return false;
      }
      const copy = list.slice();
      for (let i = 0; i < copy.length; i++) copy[i].apply(this, args);
      return true;
    }
  }
  EventEmitter.defaultMaxListeners = 10;
  EventEmitter.EventEmitter = EventEmitter;
  EventEmitter.listenerCount = function listenerCount(emitter, event) {
    return emitter.listenerCount(event);
  };
  EventEmitter.once = function once(emitter, name, options = {}) {
    return new Promise((resolve, reject) => {
      const signal = options && options.signal;
      if (signal && signal.aborted) {
        const err = new Error('The operation was aborted');
        err.name = 'AbortError';
        err.code = 'ABORT_ERR';
        return reject(err);
      }
      const onEvent = (...args) => {
        if (name !== 'error') emitter.off('error', onError);
        resolve(args);
      };
      const onError = (err) => {
        emitter.off(name, onEvent);
        reject(err);
      };
      emitter.once(name, onEvent);
      if (name !== 'error') emitter.once('error', onError);
    });
  };

  // ── node:path (posix & win32) ────────────────────────────────────────────
  function assertPathString(p) {
    if (typeof p !== 'string') {
      const err = new TypeError(`The "path" argument must be of type string. Received ${typeof p}`);
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
  }

  function normalizeParts(parts, allowAboveRoot) {
    const out = [];
    for (let i = 0; i < parts.length; i++) {
      const p = parts[i];
      if (!p || p === '.') continue;
      if (p === '..') {
        if (out.length > 0 && out[out.length - 1] !== '..') out.pop();
        else if (allowAboveRoot) out.push('..');
      } else {
        out.push(p);
      }
    }
    return out;
  }

  function createPathImpl(isWin) {
    const sep = isWin ? '\\' : '/';
    const delimiter = isWin ? ';' : ':';
    const isSep = ch => ch === '/' || (isWin && ch === '\\');

    // Parse Windows root prefix: UNC (\\server\share\), device (\\?\x\ or \\.\x\), drive (C:\ or C:), or root (\)
    function parseWinRoot(p) {
      if (!p) return { root: '', isAbs: false, isUnc: false, rest: '' };
      if (isSep(p[0])) {
        if (p.length > 1 && isSep(p[1]) && (p.length === 2 || !isSep(p[2]))) {
          // Potential UNC: \\server\share...
          let i = 2;
          while (i < p.length && !isSep(p[i])) i++;
          const server = p.slice(2, i);
          if (server && i < p.length && isSep(p[i])) {
            let j = i + 1;
            while (j < p.length && isSep(p[j])) j++;
            let k = j;
            while (k < p.length && !isSep(p[k])) k++;
            const share = p.slice(j, k);
            if (share) {
              const hasTrailingSep = k < p.length && isSep(p[k]);
              const rest = hasTrailingSep ? p.slice(k + 1) : '';
              return { root: `\\\\${server}\\${share}\\`, rawRoot: `\\\\${server}\\${share}`, isAbs: true, isUnc: true, rest };
            }
          }
        }
        return { root: '\\', rawRoot: '\\', isAbs: true, isUnc: false, rest: p.slice(1) };
      }
      if (p.length >= 2 && /[A-Za-z]/.test(p[0]) && p[1] === ':') {
        if (p.length >= 3 && isSep(p[2])) {
          return { root: `${p[0]}:\\`, rawRoot: `${p[0]}:\\`, isAbs: true, isUnc: false, rest: p.slice(3) };
        }
        return { root: `${p[0]}:`, rawRoot: `${p[0]}:`, isAbs: false, isUnc: false, rest: p.slice(2) };
      }
      return { root: '', rawRoot: '', isAbs: false, isUnc: false, rest: p };
    }

    const api = {
      sep,
      delimiter,
      isAbsolute(p) {
        assertPathString(p);
        if (!p) return false;
        if (isSep(p[0])) return true;
        if (isWin && p.length >= 3 && /[A-Za-z]/.test(p[0]) && p[1] === ':' && isSep(p[2])) return true;
        return false;
      },
      normalize(p) {
        assertPathString(p);
        if (!p) return '.';
        const trailing = isSep(p[p.length - 1]);
        if (isWin) {
          const { root, isAbs, isUnc, rest } = parseWinRoot(p);
          const parts = normalizeParts(rest.split(/[\\/]+/), !isAbs);
          let body = parts.join('\\');
          if (!root && !isAbs) {
            if (!body) return trailing ? '.\\' : '.';
            // Prevent relative path normalization from turning into a drive or device path (CVE-2024-36139)
            if ((body.length >= 2 && /[A-Za-z]/.test(body[0]) && body[1] === ':') ||
                body.startsWith('??\\') || body === '??') {
              body = '.\\' + body;
            }
            if (trailing && !body.endsWith('\\')) body += '\\';
            return body;
          }
          if (root && !isAbs) {
            // Drive-relative like C: or C:..\abc
            if (!body) return trailing ? root + '.\\' : root + '.';
            let res = root + body;
            if (trailing && !res.endsWith('\\')) res += '\\';
            return res;
          }
          // Absolute (UNC, C:\, or \)
          if (isUnc && !body) return root;
          let res = root + body;
          if (trailing && body && !res.endsWith('\\')) res += '\\';
          return res;
        } else {
          const isAbs = p[0] === '/';
          const body = isAbs ? p.slice(1) : p;
          const parts = normalizeParts(body.split(/\/+/), !isAbs);
          let res = (isAbs ? '/' : '') + parts.join('/');
          if (!res) res = isAbs ? '/' : '.';
          if (trailing && res !== '/' && !res.endsWith('/')) res += '/';
          return res;
        }
      },
      join(...args) {
        if (args.length === 0) return '.';
        let joined;
        let firstPart;
        for (let i = 0; i < args.length; i++) {
          const arg = args[i];
          assertPathString(arg);
          if (arg.length > 0) {
            if (joined === undefined) joined = firstPart = arg;
            else joined += sep + arg;
          }
        }
        if (joined === undefined) return '.';
        if (isWin) {
          // Only preserve UNC double-slash if the first non-empty part had exactly 2 leading slashes followed by non-slash
          let needsReplace = true;
          let slashCount = 0;
          if (isSep(firstPart[0])) {
            slashCount++;
            if (firstPart.length > 1 && isSep(firstPart[1])) {
              slashCount++;
              if (firstPart.length > 2) {
                if (isSep(firstPart[2])) slashCount++;
                else needsReplace = false;
              }
            }
          }
          if (needsReplace) {
            while (slashCount < joined.length && isSep(joined[slashCount])) slashCount++;
            if (slashCount >= 2) joined = '\\' + joined.slice(slashCount);
          }
        }
        return api.normalize(joined);
      },
      resolve(...args) {
        if (isWin) {
          let resolvedDevice = '';
          let resolvedTail = '';
          let resolvedAbsolute = false;
          for (let i = args.length - 1; i >= -1; i--) {
            let p;
            if (i >= 0) {
              p = args[i];
              assertPathString(p);
              if (p.length === 0) continue;
            } else if (!resolvedDevice) {
              p = R.process.cwd();
            } else {
              p = R.process.cwd();
            }
            const parsed = parseWinRoot(p);
            const device = parsed.isUnc ? parsed.rawRoot : (parsed.root.endsWith(':') || parsed.root.length === 3 ? parsed.root.slice(0, 2) : '');
            if (device && resolvedDevice && device.toLowerCase() !== resolvedDevice.toLowerCase()) continue;
            if (!resolvedDevice && device) resolvedDevice = device;
            if (!resolvedAbsolute) {
              resolvedTail = parsed.rest + (resolvedTail ? '\\' + resolvedTail : '');
              resolvedAbsolute = parsed.isAbs;
            }
            if (resolvedDevice && resolvedAbsolute) break;
          }
          const parts = normalizeParts(resolvedTail.split(/[\\/]+/), !resolvedAbsolute);
          const body = parts.join('\\');
          if (resolvedDevice.startsWith('\\\\')) {
            return body ? `${resolvedDevice}\\${body}` : `${resolvedDevice}\\`;
          }
          const root = resolvedDevice ? (resolvedAbsolute ? `${resolvedDevice}\\` : resolvedDevice) : (resolvedAbsolute ? '\\' : '');
          return root + body || '.';
        }
        let resolved = '';
        let isAbs = false;
        for (let i = args.length - 1; i >= -1 && !isAbs; i--) {
          const p = i >= 0 ? args[i] : R.process.cwd();
          assertPathString(p);
          if (!p) continue;
          resolved = resolved ? p + '/' + resolved : p;
          isAbs = p[0] === '/';
        }
        let out = api.normalize(resolved || '/');
        if (out.length > 1 && out.endsWith('/')) out = out.slice(0, -1);
        return out;
      },
      relative(from, to) {
        assertPathString(from);
        assertPathString(to);
        if (from === to) return '';
        const f = api.resolve(from);
        const t = api.resolve(to);
        if (f === t) return '';
        if (isWin) {
          const fr = parseWinRoot(f);
          const tr = parseWinRoot(t);
          if (fr.isUnc && tr.isUnc) {
            const fParts = f.slice(2).split(/[\\/]+/).filter(Boolean);
            const tParts = t.slice(2).split(/[\\/]+/).filter(Boolean);
            if (!fParts[0] || !tParts[0] || fParts[0].toLowerCase() !== tParts[0].toLowerCase()) return t;
            let common = 1;
            const max = Math.min(fParts.length, tParts.length);
            while (common < max && fParts[common].toLowerCase() === tParts[common].toLowerCase()) common++;
            const ups = [];
            for (let i = common; i < fParts.length; i++) ups.push('..');
            return ups.concat(tParts.slice(common)).join('\\');
          }
          if (fr.rawRoot.toLowerCase() !== tr.rawRoot.toLowerCase()) return t;
          const fParts = fr.rest.split(/[\\/]+/).filter(Boolean);
          const tParts = tr.rest.split(/[\\/]+/).filter(Boolean);
          let common = 0;
          const max = Math.min(fParts.length, tParts.length);
          while (common < max && fParts[common].toLowerCase() === tParts[common].toLowerCase()) common++;
          const ups = [];
          for (let i = common; i < fParts.length; i++) ups.push('..');
          return ups.concat(tParts.slice(common)).join('\\');
        }
        const fParts = f.split(/\/+/).filter(Boolean);
        const tParts = t.split(/\/+/).filter(Boolean);
        let common = 0;
        const max = Math.min(fParts.length, tParts.length);
        while (common < max && fParts[common] === tParts[common]) common++;
        const ups = [];
        for (let i = common; i < fParts.length; i++) ups.push('..');
        return ups.concat(tParts.slice(common)).join('/');
      },
      dirname(p) {
        assertPathString(p);
        if (!p) return '.';
        if (isWin) {
          let end = p.length;
          while (end > 1 && isSep(p[end - 1])) end--;
          // UNC \\server\share...
          if (p.length >= 2 && isSep(p[0]) && isSep(p[1]) && (p.length === 2 || !isSep(p[2]))) {
            let i = 2;
            while (i < p.length && !isSep(p[i])) i++;
            if (i < p.length && isSep(p[i])) {
              let j = i + 1;
              while (j < p.length && isSep(p[j])) j++;
              let k = j;
              while (k < p.length && !isSep(p[k])) k++;
              if (k > j) {
                // k is end of share
                if (end <= k) return p.slice(0, k);
                let last = end - 1;
                while (last > k && !isSep(p[last])) last--;
                if (last <= k) return p.slice(0, k + 1);
                return p.slice(0, last);
              }
            }
          }
          // Drive prefix C:\ or C:
          let rootEnd = 0;
          if (p.length >= 2 && /[A-Za-z]/.test(p[0]) && p[1] === ':') {
            rootEnd = p.length >= 3 && isSep(p[2]) ? 3 : 2;
          } else if (isSep(p[0])) {
            rootEnd = 1;
          }
          if (end <= rootEnd) return p.slice(0, rootEnd);
          let last = end - 1;
          while (last >= rootEnd && !isSep(p[last])) last--;
          if (last < rootEnd) return rootEnd > 0 ? p.slice(0, rootEnd) : '.';
          return p.slice(0, last);
        }
        let end = p.length;
        while (end > 1 && p[end - 1] === '/') end--;
        if (end === 1 && p[0] === '/') return '/';
        const idx = p.lastIndexOf('/', end - 1);
        if (idx < 0) return '.';
        if (idx === 0) return '/';
        if (idx === 1 && p[0] === '/') return '//';
        return p.slice(0, idx);
      },
      basename(p, suffix) {
        assertPathString(p);
        if (suffix !== undefined) assertPathString(suffix);
        let start = 0;
        if (isWin && p.length >= 2 && /[A-Za-z]/.test(p[0]) && p[1] === ':') start = 2;
        let end = p.length;
        while (end > start && isSep(p[end - 1])) end--;
        let lastSep = -1;
        for (let i = end - 1; i >= start; i--) {
          if (isSep(p[i])) { lastSep = i; break; }
        }
        const baseStart = lastSep >= 0 ? lastSep + 1 : start;
        let base = p.slice(baseStart, end);
        if (suffix && suffix.length > 0 && suffix.length <= base.length && base.endsWith(suffix)) {
          if (!(base.length === suffix.length && lastSep >= 0)) {
            base = base.slice(0, base.length - suffix.length);
          }
        }
        return base;
      },
      extname(p) {
        assertPathString(p);
        let base = api.basename(p);
        if (base === '.' || base === '..') return '';
        const dot = base.lastIndexOf('.');
        if (dot <= 0) return '';
        return base.slice(dot);
      },
      parse(p) {
        assertPathString(p);
        const dir = api.dirname(p);
        const base = api.basename(p);
        const ext = api.extname(p);
        const name = ext ? base.slice(0, -ext.length) : base;
        let root = '';
        if (isWin) {
          root = parseWinRoot(p).root;
        } else if (p.startsWith('/')) {
          root = '/';
        }
        return { root, dir: p ? dir : '', base, ext, name };
      },
      format(obj) {
        if (!obj || typeof obj !== 'object') throw new TypeError('The "pathObject" argument must be of type Object');
        const dir = obj.dir || obj.root || '';
        const base = obj.base || ((obj.name || '') + (obj.ext || ''));
        if (!dir) return base;
        return dir === obj.root ? dir + base : dir + sep + base;
      },
      toNamespacedPath(p) { return p; },
    };
    return api;
  }

  const pathPosix = createPathImpl(false);
  const pathWin32 = createPathImpl(true);
  pathPosix.posix = pathPosix;
  pathPosix.win32 = pathWin32;
  pathWin32.posix = pathPosix;
  pathWin32.win32 = pathWin32;
  const pathMod = R.sys.platform === 'win32' ? pathWin32 : pathPosix;

  // ── Timers (Timeout / Immediate handles) ─────────────────────────────────
  class Timeout {
    constructor(id, cb, delay, isRepeat, args) {
      this._id = id;
      this._cb = cb;
      this._delay = delay;
      this._isRepeat = isRepeat;
      this._args = args;
    }
    ref() { R.timers.setRef(this._id, true); return this; }
    unref() { R.timers.setRef(this._id, false); return this; }
    hasRef() { return R.timers.hasRef(this._id); }
    refresh() {
      R.timers.clearTimer(this._id);
      this._id = R.timers.scheduleTimer(this._cb, this._delay, this._isRepeat, ...this._args);
      return this;
    }
    [Symbol.toPrimitive]() { return this._id; }
  }

  class Immediate {
    constructor(id) { this._id = id; }
    ref() { R.timers.setRef(this._id, true); return this; }
    unref() { R.timers.setRef(this._id, false); return this; }
    hasRef() { return R.timers.hasRef(this._id); }
    [Symbol.toPrimitive]() { return this._id; }
  }

  function timerIdOf(handle) {
    if (handle instanceof Timeout || handle instanceof Immediate) return handle._id;
    return Number(handle) >>> 0;
  }

  function setTimeoutFn(cb, delay = 0, ...args) {
    const id = R.timers.scheduleTimer(cb, delay, false, ...args);
    return new Timeout(id, cb, delay, false, args);
  }
  function setIntervalFn(cb, delay = 1, ...args) {
    const id = R.timers.scheduleTimer(cb, delay, true, ...args);
    return new Timeout(id, cb, delay, true, args);
  }
  function setImmediateFn(cb, ...args) {
    const id = R.timers.scheduleImmediate(cb, ...args);
    return new Immediate(id);
  }
  function clearTimerFn(handle) {
    if (handle != null) R.timers.clearTimer(timerIdOf(handle));
  }

  const timersPromises = {
    setTimeout(delay = 0, value) {
      return new Promise(resolve => setTimeoutFn(() => resolve(value), delay));
    },
    setImmediate(value) {
      return new Promise(resolve => setImmediateFn(() => resolve(value)));
    },
  };

  // ── node:util & node:assert ──────────────────────────────────────────────
  const utilTypes = {
    isUint8Array: v => v instanceof Uint8Array,
    isArrayBuffer: v => v instanceof ArrayBuffer,
    isArrayBufferView: v => ArrayBuffer.isView(v),
    isDate: v => v instanceof Date,
    isRegExp: v => v instanceof RegExp,
    isMap: v => v instanceof Map,
    isSet: v => v instanceof Set,
    isPromise: v => v instanceof Promise,
    isNativeError: v => v instanceof Error,
    isTypedArray: v => ArrayBuffer.isView(v) && !(v instanceof DataView),
    isDataView: v => v instanceof DataView,
  };

  const INSPECT_CUSTOM = Symbol.for('nodejs.util.inspect.custom');
  const INSPECT_COLORS = {
    reset: [0, 0],
    bold: [1, 22],
    dim: [2, 22],
    italic: [3, 23],
    underline: [4, 24],
    white: [37, 39],
    grey: [90, 39],
    black: [30, 39],
    blue: [34, 39],
    cyan: [36, 39],
    green: [32, 39],
    magenta: [35, 39],
    red: [31, 39],
    yellow: [33, 39],
  };
  const INSPECT_STYLES = {
    bigint: 'yellow',
    boolean: 'yellow',
    date: 'magenta',
    module: 'underline',
    name: undefined,
    null: 'bold',
    number: 'yellow',
    regexp: 'red',
    special: 'cyan',
    string: 'green',
    symbol: 'green',
    undefined: 'grey',
  };
  const INSPECT_DEFAULT_OPTIONS = {
    showHidden: false,
    depth: 2,
    colors: false,
    customInspect: true,
    showProxy: false,
    maxArrayLength: 100,
    maxStringLength: 10000,
    breakLength: 80,
    compact: 3,
    sorted: false,
    getters: false,
  };
  const IDENT_RE = /^[a-zA-Z_$][a-zA-Z0-9_$]*$/;

  function stylizeNoColor(str) { return str; }
  function stylizeWithColor(str, styleType) {
    const style = INSPECT_STYLES[styleType];
    if (!style) return str;
    const codes = INSPECT_COLORS[style];
    if (!codes) return str;
    return `\u001b[${codes[0]}m${str}\u001b[${codes[1]}m`;
  }

  function stripAnsi(s) {
    return s.replace(/\u001b\[[0-9;]*m/g, '');
  }

  function quoteString(str, maxLen) {
    let truncated = '';
    let s = str;
    if (typeof maxLen === 'number' && maxLen >= 0 && s.length > maxLen) {
      const rem = s.length - maxLen;
      s = s.slice(0, maxLen);
      truncated = `... ${rem} more character${rem > 1 ? 's' : ''}`;
    }
    const escaped = s
      .replace(/\\/g, '\\\\')
      .replace(/'/g, "\\'")
      .replace(/\n/g, '\\n')
      .replace(/\r/g, '\\r')
      .replace(/\t/g, '\\t');
    return `'${escaped}'${truncated}`;
  }

  function formatKey(k, stylize) {
    if (typeof k === 'symbol') return `[${stylize(String(k), 'symbol')}]`;
    return IDENT_RE.test(k) ? k : quoteString(k);
  }

  function collectInspectKeys(v, opts) {
    let keys = opts.showHidden ? Object.getOwnPropertyNames(v) : Object.keys(v);
    if (opts.sorted) {
      keys = keys.slice().sort(typeof opts.sorted === 'function' ? opts.sorted : undefined);
    }
    const syms = Object.getOwnPropertySymbols(v).filter((sym) =>
      opts.showHidden || Object.prototype.propertyIsEnumerable.call(v, sym)
    );
    return keys.concat(syms);
  }

  function formatContainer(open, close, items, prefix, opts, indent) {
    if (items.length === 0) return prefix ? `${prefix}${open}${close}` : `${open}${close}`;
    const inner = items.join(', ');
    const single = prefix ? `${prefix}${open} ${inner} ${close}` : `${open} ${inner} ${close}`;
    const breakLen = typeof opts.breakLength === 'number' ? opts.breakLength : 80;
    const forceMulti = opts.compact === false || items.some((it) => it.includes('\n'));
    if (!forceMulti && stripAnsi(single).length + indent <= breakLen) {
      return single;
    }
    const pad = ' '.repeat(indent + 2);
    const closePad = ' '.repeat(indent);
    const body = items.map((it) => pad + it.replace(/\n/g, '\n' + pad)).join(',\n');
    return prefix ? `${prefix}${open}\n${body}\n${closePad}${close}` : `${open}\n${body}\n${closePad}${close}`;
  }

  function getObjectPrefix(v) {
    if (Array.isArray(v)) return '';
    const proto = Object.getPrototypeOf(v);
    if (proto === null) return '[Object: null prototype] ';
    if (proto === Object.prototype) return '';
    const name = v.constructor && v.constructor.name;
    return name && name !== 'Object' ? `${name} ` : '';
  }

  function formatValueInternal(v, opts, recurseTimes, ctx, indent) {
    const stylize = opts.stylize;
    if (v === null) return stylize('null', 'null');
    if (v === undefined) return stylize('undefined', 'undefined');
    const t = typeof v;
    if (t === 'string') return stylize(quoteString(v, opts.maxStringLength), 'string');
    if (t === 'number') return stylize(Object.is(v, -0) ? '-0' : String(v), 'number');
    if (t === 'boolean') return stylize(String(v), 'boolean');
    if (t === 'bigint') return stylize(`${v}n`, 'bigint');
    if (t === 'symbol') return stylize(String(v), 'symbol');
    if (t === 'function') {
      const label = v.name ? `[Function: ${v.name}]` : '[Function (anonymous)]';
      return stylize(label, 'special');
    }

    if (opts.customInspect && typeof v[INSPECT_CUSTOM] === 'function' && v[INSPECT_CUSTOM] !== inspectValue) {
      try {
        const custom = v[INSPECT_CUSTOM](recurseTimes, opts, inspectValue);
        if (typeof custom === 'string') return custom;
        return formatValueInternal(custom, opts, recurseTimes, ctx, indent);
      } catch (_) {}
    }

    if (ctx.seen.has(v)) {
      let id = ctx.refs.get(v);
      if (id === undefined) {
        id = ++ctx.refCounter;
        ctx.refs.set(v, id);
      }
      return stylize(`[Circular *${id}]`, 'special');
    }

    if (v instanceof Date) {
      return stylize(Number.isNaN(v.getTime()) ? 'Invalid Date' : v.toISOString(), 'date');
    }
    if (v instanceof RegExp) return stylize(String(v), 'regexp');
    if (v instanceof Error) return v.stack || `${v.name}: ${v.message}`;

    // Promise inspection via Boa native helper.
    if (v instanceof Promise && R.process && typeof R.process.inspectPromiseState === 'function') {
      const ps = R.process.inspectPromiseState(v);
      if (ps) {
        if (ps.state === 'pending') return `Promise { ${stylize('<pending>', 'special')} }`;
        if (ps.state === 'rejected') {
          const rStr = formatValueInternal(ps.value, opts, recurseTimes, ctx, indent);
          return `Promise { ${stylize('<rejected>', 'red')} ${rStr} }`;
        }
        if (ps.state === 'fulfilled') {
          const vStr = formatValueInternal(ps.value, opts, recurseTimes, ctx, indent);
          return `Promise { ${vStr} }`;
        }
      }
    }

    if (Buffer.isBuffer(v)) {
      const max = Math.min(v.length, 50);
      let hex = '';
      for (let i = 0; i < max; i++) hex += (i > 0 ? ' ' : '') + v[i].toString(16).padStart(2, '0');
      const more = v.length > 50 ? ` ... ${v.length - 50} more byte${v.length - 50 > 1 ? 's' : ''}` : '';
      return `<Buffer${hex ? ' ' + hex : ''}${more}>`;
    }
    if (ArrayBuffer.isView(v) && !(v instanceof DataView)) {
      const name = (v.constructor && v.constructor.name) || 'TypedArray';
      const max = Math.min(v.length, opts.maxArrayLength === null ? v.length : opts.maxArrayLength);
      const items = [];
      for (let i = 0; i < max; i++) items.push(stylize(String(v[i]), 'number'));
      if (v.length > max) items.push(`... ${v.length - max} more item${v.length - max > 1 ? 's' : ''}`);
      return `${name}(${v.length}) [ ${items.join(', ')} ]`;
    }
    if (v instanceof ArrayBuffer) {
      return `ArrayBuffer { ${stylize('[Uint8Contents]', 'special')}: <${new Buffer(new Uint8Array(v)).subarray(0, 50).toString('hex').replace(/(..)/g, '$1 ').trim()}>, byteLength: ${stylize(String(v.byteLength), 'number')} }`;
    }
    if (v instanceof DataView) {
      return `DataView { byteLength: ${stylize(String(v.byteLength), 'number')}, byteOffset: ${stylize(String(v.byteOffset), 'number')} }`;
    }

    if (recurseTimes < 0) {
      if (Array.isArray(v)) return stylize('[Array]', 'special');
      if (v instanceof Map) return stylize('[Map]', 'special');
      if (v instanceof Set) return stylize('[Set]', 'special');
      return stylize(`[${getObjectPrefix(v).trim() || 'Object'}]`, 'special');
    }

    ctx.seen.add(v);
    let out;
    try {
      if (Array.isArray(v)) {
        const max = opts.maxArrayLength === null ? v.length : opts.maxArrayLength;
        const limit = Math.min(v.length, max);
        const items = [];
        for (let i = 0; i < limit; i++) {
          if (!(i in v)) items.push(stylize('<1 empty item>', 'undefined'));
          else items.push(formatValueInternal(v[i], opts, recurseTimes - 1, ctx, indent + 2));
        }
        if (v.length > limit) {
          const rem = v.length - limit;
          items.push(stylize(`... ${rem} more item${rem > 1 ? 's' : ''}`, 'undefined'));
        }
        out = formatContainer('[', ']', items, '', opts, indent);
      } else if (v instanceof Map) {
        const items = [];
        for (const [k, val] of v.entries()) {
          items.push(`${formatValueInternal(k, opts, recurseTimes - 1, ctx, indent + 2)} => ${formatValueInternal(val, opts, recurseTimes - 1, ctx, indent + 2)}`);
        }
        out = formatContainer('{', '}', items, `Map(${v.size}) `, opts, indent);
      } else if (v instanceof Set) {
        const items = [];
        for (const val of v.values()) {
          items.push(formatValueInternal(val, opts, recurseTimes - 1, ctx, indent + 2));
        }
        out = formatContainer('{', '}', items, `Set(${v.size}) `, opts, indent);
      } else {
        const prefix = getObjectPrefix(v);
        const keys = collectInspectKeys(v, opts);
        const items = [];
        for (let i = 0; i < keys.length; i++) {
          const k = keys[i];
          const keyStr = formatKey(k, stylize);
          const desc = Object.getOwnPropertyDescriptor(v, k);
          if (desc && (desc.get || desc.set) && !opts.getters) {
            const label = desc.get && desc.set ? '[Getter/Setter]' : desc.get ? '[Getter]' : '[Setter]';
            items.push(`${keyStr}: ${stylize(label, 'special')}`);
          } else {
            let propVal;
            try { propVal = v[k]; } catch (err) {
              items.push(`${keyStr}: ${stylize(`[Thrown ${err && err.name ? err.name : 'Error'}]`, 'red')}`);
              continue;
            }
            items.push(`${keyStr}: ${formatValueInternal(propVal, opts, recurseTimes - 1, ctx, indent + 2)}`);
          }
        }
        out = formatContainer('{', '}', items, prefix, opts, indent);
      }
    } finally {
      ctx.seen.delete(v);
    }

    const refId = ctx.refs.get(v);
    if (refId !== undefined) {
      return `${stylize(`<ref *${refId}>`, 'special')} ${out}`;
    }
    return out;
  }

  function inspectValue(v, optionsOrShowHidden, depthArg, colorArg) {
    let opts;
    if (optionsOrShowHidden && typeof optionsOrShowHidden === 'object') {
      opts = Object.assign({}, INSPECT_DEFAULT_OPTIONS, optionsOrShowHidden);
    } else if (typeof optionsOrShowHidden === 'number') {
      // Backwards-compatible internal call inspectValue(v, depth)
      opts = Object.assign({}, INSPECT_DEFAULT_OPTIONS, { depth: optionsOrShowHidden });
    } else {
      opts = Object.assign({}, INSPECT_DEFAULT_OPTIONS);
      if (optionsOrShowHidden !== undefined) opts.showHidden = !!optionsOrShowHidden;
      if (depthArg !== undefined) opts.depth = depthArg;
      if (colorArg !== undefined) opts.colors = !!colorArg;
    }
    const useColor = !!opts.colors && !(R.process && R.process.env && R.process.env.NO_COLOR && !opts._forceColor);
    opts.stylize = useColor ? stylizeWithColor : stylizeNoColor;
    const depth = opts.depth === null ? Infinity : (typeof opts.depth === 'number' ? opts.depth : 2);
    const ctx = { seen: new Set(), refs: new Map(), refCounter: 0 };
    return formatValueInternal(v, opts, depth, ctx, 0);
  }
  inspectValue.defaultOptions = INSPECT_DEFAULT_OPTIONS;
  inspectValue.styles = INSPECT_STYLES;
  inspectValue.colors = INSPECT_COLORS;
  inspectValue.custom = INSPECT_CUSTOM;

  function format(...args) {
    if (args.length === 0) return '';
    let i = 0;
    let out = '';
    if (typeof args[0] === 'string') {
      const fmt = args[0];
      i = 1;
      for (let p = 0; p < fmt.length; p++) {
        if (fmt[p] === '%' && p + 1 < fmt.length) {
          const spec = fmt[p + 1];
          if (spec === '%') { out += '%'; p++; continue; }
          if (i < args.length) {
            if (spec === 's') { out += String(args[i++]); p++; continue; }
            if (spec === 'd' || spec === 'f') { out += String(Number(args[i++])); p++; continue; }
            if (spec === 'i') { out += String(parseInt(args[i++], 10)); p++; continue; }
            if (spec === 'j') {
              try { out += JSON.stringify(args[i++]); } catch (_) { out += '[Circular]'; }
              p++;
              continue;
            }
            if (spec === 'o' || spec === 'O') { out += inspectValue(args[i++]); p++; continue; }
          }
        }
        out += fmt[p];
      }
    }
    for (; i < args.length; i++) {
      if (out.length > 0) out += ' ';
      out += typeof args[i] === 'string' ? args[i] : inspectValue(args[i]);
    }
    return out;
  }

  function isDeepStrictEqual(a, b, seenA = new Map()) {
    if (Object.is(a, b)) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    if (Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
    if (seenA.get(a) === b) return true;
    seenA.set(a, b);
    if (a instanceof Date) return Object.is(a.getTime(), b.getTime());
    if (a instanceof RegExp) return a.source === b.source && a.flags === b.flags;
    if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
      if (a.byteLength !== b.byteLength) return false;
      const ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
      const ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
      for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
      return true;
    }
    if (a instanceof Map) {
      if (a.size !== b.size) return false;
      for (const [k, v] of a.entries()) {
        if (!b.has(k) || !isDeepStrictEqual(v, b.get(k), seenA)) return false;
      }
      return true;
    }
    if (a instanceof Set) {
      if (a.size !== b.size) return false;
      for (const v of a.values()) if (!b.has(v)) return false;
      return true;
    }
    if (Array.isArray(a)) {
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) {
        if (!isDeepStrictEqual(a[i], b[i], seenA)) return false;
      }
      return true;
    }
    const keysA = Object.keys(a);
    const keysB = Object.keys(b);
    if (keysA.length !== keysB.length) return false;
    for (let i = 0; i < keysA.length; i++) {
      const k = keysA[i];
      if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
      if (!isDeepStrictEqual(a[k], b[k], seenA)) return false;
    }
    return true;
  }

  const utilMod = {
    format,
    inspect: inspectValue,
    isDeepStrictEqual,
    types: utilTypes,
    promisify(fn) {
      return function (...args) {
        return new Promise((resolve, reject) => {
          fn.call(this, ...args, (err, val) => (err ? reject(err) : resolve(val)));
        });
      };
    },
    callbackify(fn) {
      return function (...args) {
        const cb = args.pop();
        Promise.resolve(fn.apply(this, args)).then(v => cb(null, v), e => cb(e));
      };
    },
    deprecate(fn) { return fn; },
    inherits(ctor, superCtor) {
      ctor.super_ = superCtor;
      Object.setPrototypeOf(ctor.prototype, superCtor.prototype);
    },
    TextEncoder,
    TextDecoder,
    parseArgs(config = {}) {
      const args = config.args !== undefined ? config.args : R.process.argv.slice(2);
      const options = config.options || {};
      const strict = config.strict !== false;
      const allowPositionals = config.allowPositionals !== undefined ? config.allowPositionals : !strict;
      const shortMap = Object.create(null);
      const values = Object.create(null);
      for (const [name, spec] of Object.entries(options)) {
        if (spec && spec.short) shortMap[spec.short] = name;
        if (spec && spec.default !== undefined) values[name] = spec.default;
      }
      const positionals = [];
      const setVal = (name, val) => {
        const spec = options[name];
        if (spec && spec.multiple) {
          if (!Array.isArray(values[name])) values[name] = [];
          values[name].push(val);
        } else {
          values[name] = val;
        }
      };
      let i = 0;
      let afterDash = false;
      while (i < args.length) {
        const tok = args[i++];
        if (!afterDash && tok === '--') { afterDash = true; continue; }
        if (!afterDash && tok.startsWith('--') && tok.length > 2) {
          const eq = tok.indexOf('=');
          const name = eq >= 0 ? tok.slice(2, eq) : tok.slice(2);
          const inlineVal = eq >= 0 ? tok.slice(eq + 1) : undefined;
          const spec = options[name];
          if (!spec && strict) {
            const err = new TypeError(`Unknown option '--${name}'`);
            err.code = 'ERR_PARSE_ARGS_UNKNOWN_OPTION';
            throw err;
          }
          const isStr = spec && spec.type === 'string';
          if (isStr) {
            const v = inlineVal !== undefined ? inlineVal : args[i++];
            if (v === undefined) {
              const err = new TypeError(`Option '--${name} <value>' argument missing`);
              err.code = 'ERR_PARSE_ARGS_INVALID_OPTION_VALUE';
              throw err;
            }
            setVal(name, v);
          } else {
            setVal(name, inlineVal !== undefined ? inlineVal : true);
          }
          continue;
        }
        if (!afterDash && tok.startsWith('-') && tok.length > 1) {
          const chars = tok.slice(1);
          for (let j = 0; j < chars.length; j++) {
            const ch = chars[j];
            const name = shortMap[ch];
            if (!name) {
              if (strict) {
                const err = new TypeError(`Unknown option '-${ch}'`);
                err.code = 'ERR_PARSE_ARGS_UNKNOWN_OPTION';
                throw err;
              }
              setVal(ch, true);
              continue;
            }
            const spec = options[name];
            if (spec && spec.type === 'string') {
              const rest = chars.slice(j + 1);
              const v = rest.length > 0 ? rest : args[i++];
              if (v === undefined) {
                const err = new TypeError(`Option '-${ch}, --${name} <value>' argument missing`);
                err.code = 'ERR_PARSE_ARGS_INVALID_OPTION_VALUE';
                throw err;
              }
              setVal(name, v);
              break;
            }
            setVal(name, true);
          }
          continue;
        }
        if (!allowPositionals && strict) {
          const err = new TypeError(`Unexpected argument '${tok}'`);
          err.code = 'ERR_PARSE_ARGS_UNEXPECTED_POSITIONAL';
          throw err;
        }
        positionals.push(tok);
      }
      return { values, positionals };
    },
  };

  class AssertionError extends Error {
    constructor(opts = {}) {
      const msg = opts.message || `${inspectValue(opts.actual)} ${opts.operator || '=='} ${inspectValue(opts.expected)}`;
      super(msg);
      this.name = 'AssertionError';
      this.code = 'ERR_ASSERTION';
      this.actual = opts.actual;
      this.expected = opts.expected;
      this.operator = opts.operator || '';
      this.generatedMessage = !opts.message;
    }
  }

  function matchError(err, expected) {
    if (expected === undefined) return true;
    if (expected instanceof RegExp) return expected.test(String(err && err.message !== undefined ? err.message : err));
    if (typeof expected === 'function') {
      if (err instanceof expected) return true;
      return !!expected(err);
    }
    if (expected && typeof expected === 'object') {
      for (const k of Object.keys(expected)) {
        const want = expected[k];
        const got = err ? err[k] : undefined;
        if (want instanceof RegExp) { if (!want.test(String(got))) return false; }
        else if (!isDeepStrictEqual(got, want)) return false;
      }
      return true;
    }
    return true;
  }

  function assertFn(cond, msg) {
    if (!cond) {
      if (msg instanceof Error) throw msg;
      throw new AssertionError({ actual: cond, expected: true, operator: '==', message: msg });
    }
  }
  assertFn.AssertionError = AssertionError;
  assertFn.ok = assertFn;
  assertFn.fail = (msg) => { throw msg instanceof Error ? msg : new AssertionError({ message: msg || 'Failed', operator: 'fail' }); };
  assertFn.ifError = (v) => { if (v !== null && v !== undefined) throw v; };
  assertFn.equal = (a, b, msg) => { if (a != b) throw new AssertionError({ actual: a, expected: b, operator: '==', message: msg }); };
  assertFn.notEqual = (a, b, msg) => { if (a == b) throw new AssertionError({ actual: a, expected: b, operator: '!=', message: msg }); };
  assertFn.strictEqual = (a, b, msg) => { if (!Object.is(a, b)) throw new AssertionError({ actual: a, expected: b, operator: 'strictEqual', message: msg }); };
  assertFn.notStrictEqual = (a, b, msg) => { if (Object.is(a, b)) throw new AssertionError({ actual: a, expected: b, operator: 'notStrictEqual', message: msg }); };
  assertFn.deepStrictEqual = (a, b, msg) => { if (!isDeepStrictEqual(a, b)) throw new AssertionError({ actual: a, expected: b, operator: 'deepStrictEqual', message: msg }); };
  assertFn.notDeepStrictEqual = (a, b, msg) => { if (isDeepStrictEqual(a, b)) throw new AssertionError({ actual: a, expected: b, operator: 'notDeepStrictEqual', message: msg }); };
  assertFn.deepEqual = assertFn.deepStrictEqual;
  assertFn.notDeepEqual = assertFn.notDeepStrictEqual;
  assertFn.match = (str, re, msg) => { if (!re.test(String(str))) throw new AssertionError({ actual: str, expected: re, operator: 'match', message: msg }); };
  assertFn.doesNotMatch = (str, re, msg) => { if (re.test(String(str))) throw new AssertionError({ actual: str, expected: re, operator: 'doesNotMatch', message: msg }); };
  assertFn.throws = (fn, expected, msg) => {
    if (typeof expected === 'string') { msg = expected; expected = undefined; }
    let threw = false, caught;
    try { fn(); } catch (e) { threw = true; caught = e; }
    if (!threw) throw new AssertionError({ message: msg || 'Missing expected exception.', operator: 'throws' });
    if (!matchError(caught, expected)) throw new AssertionError({ actual: caught, expected, message: msg || `Unexpected error: ${caught}`, operator: 'throws' });
  };
  assertFn.doesNotThrow = (fn, msg) => {
    try { fn(); } catch (e) { throw new AssertionError({ actual: e, message: msg || `Got unwanted exception: ${e}`, operator: 'doesNotThrow' }); }
  };
  assertFn.rejects = async (fnOrPromise, expected, msg) => {
    if (typeof expected === 'string') { msg = expected; expected = undefined; }
    let threw = false, caught;
    try { await (typeof fnOrPromise === 'function' ? fnOrPromise() : fnOrPromise); } catch (e) { threw = true; caught = e; }
    if (!threw) throw new AssertionError({ message: msg || 'Missing expected rejection.', operator: 'rejects' });
    if (!matchError(caught, expected)) throw new AssertionError({ actual: caught, expected, message: msg || `Unexpected rejection: ${caught}`, operator: 'rejects' });
  };
  assertFn.doesNotReject = async (fnOrPromise, msg) => {
    try { await (typeof fnOrPromise === 'function' ? fnOrPromise() : fnOrPromise); }
    catch (e) { throw new AssertionError({ actual: e, message: msg || `Got unwanted rejection: ${e}`, operator: 'doesNotReject' }); }
  };
  assertFn.strict = assertFn;

  // ── node:fs & node:fs/promises ───────────────────────────────────────────
  function wrapStats(raw) {
    return {
      size: raw.size,
      mode: raw.mode,
      uid: raw.uid || 0,
      gid: raw.gid || 0,
      nlink: raw.nlink || 1,
      ino: raw.ino || 0,
      dev: raw.dev || 0,
      rdev: raw.rdev || 0,
      blksize: raw.blksize || 4096,
      blocks: raw.blocks || 0,
      mtimeMs: raw.mtimeMs,
      atimeMs: raw.atimeMs,
      ctimeMs: raw.ctimeMs,
      birthtimeMs: raw.birthtimeMs,
      mtime: new Date(raw.mtimeMs),
      atime: new Date(raw.atimeMs),
      ctime: new Date(raw.ctimeMs),
      birthtime: new Date(raw.birthtimeMs),
      isFile() { return !!raw._isFile; },
      isDirectory() { return !!raw._isDirectory; },
      isSymbolicLink() { return !!raw._isSymbolicLink; },
      isFIFO() { return raw._kind === 5; },
      isSocket() { return raw._kind === 6; },
      isCharacterDevice() { return raw._kind === 4; },
      isBlockDevice() { return false; },
    };
  }

  function wrapDirents(rawList, withTypes) {
    if (!withTypes) return rawList;
    return rawList.map(d => ({
      name: d.name,
      isFile() { return d._kind === 1; },
      isDirectory() { return d._kind === 2; },
      isSymbolicLink() { return d._kind === 3; },
      isFIFO() { return d._kind === 5; },
      isSocket() { return d._kind === 6; },
      isCharacterDevice() { return d._kind === 4; },
      isBlockDevice() { return false; },
    }));
  }

  function extractReadEncoding(opts) {
    if (typeof opts === 'string') return opts;
    if (opts && typeof opts === 'object' && opts.encoding) return opts.encoding;
    return null;
  }

  function decodeFileBytes(rawBytes, opts) {
    const buf = new Buffer(rawBytes);
    const enc = extractReadEncoding(opts);
    return enc ? buf.toString(enc) : buf;
  }

  function encodeWriteData(data, opts) {
    if (data instanceof Uint8Array) return data;
    const enc = typeof opts === 'string' ? opts : (opts && opts.encoding) || 'utf8';
    return Buffer.from(String(data), enc);
  }

  function toMs(t) {
    if (t instanceof Date) return t.getTime();
    if (typeof t === 'number') return t * 1000;
    return Number(t) * 1000;
  }

  class FileHandle extends EventEmitter {
    constructor(fd) {
      super();
      this.fd = fd;
      this._closed = false;
    }
    async read(buffer, offset = 0, length, position = null) {
      if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array)) {
        const opts = buffer;
        buffer = opts.buffer || Buffer.alloc(16384);
        offset = opts.offset || 0;
        length = opts.length !== undefined ? opts.length : buffer.byteLength - offset;
        position = opts.position !== undefined ? opts.position : null;
      }
      if (!buffer) buffer = Buffer.alloc(16384);
      if (length === undefined) length = buffer.byteLength - offset;
      const bytes = await R.fs.read(this.fd, length, position);
      new Uint8Array(buffer.buffer, buffer.byteOffset + offset, bytes.length).set(bytes);
      return { bytesRead: bytes.length, buffer };
    }
    async write(data, offsetOrPos, length, position) {
      if (typeof data === 'string') {
        const buf = Buffer.from(data, typeof length === 'string' ? length : 'utf8');
        const bytesWritten = await R.fs.write(this.fd, buf);
        return { bytesWritten, buffer: data };
      }
      const off = offsetOrPos || 0;
      const len = length !== undefined ? length : data.byteLength - off;
      const slice = new Uint8Array(data.buffer, data.byteOffset + off, len);
      const bytesWritten = await R.fs.write(this.fd, slice);
      return { bytesWritten, buffer: data };
    }
    async readFile(opts) {
      const chunks = [];
      for (;;) {
        const bytes = await R.fs.read(this.fd, 65536, null);
        if (!bytes || bytes.length === 0) break;
        chunks.push(bytes);
      }
      const total = chunks.reduce((s, c) => s + c.length, 0);
      const out = new Uint8Array(total);
      let pos = 0;
      for (const c of chunks) { out.set(c, pos); pos += c.length; }
      return decodeFileBytes(out, opts);
    }
    async writeFile(data, opts) {
      const bytes = encodeWriteData(data, opts);
      let off = 0;
      while (off < bytes.length) {
        const n = await R.fs.write(this.fd, bytes.subarray(off));
        if (n <= 0) break;
        off += n;
      }
    }
    async stat() { return wrapStats(await R.fs.fstat(this.fd)); }
    async truncate(len = 0) { return R.fs.ftruncate(this.fd, len); }
    async close() {
      if (this._closed) return;
      this._closed = true;
      R.fs.closeSync(this.fd);
      this.emit('close');
    }
  }

  const fsPromises = {
    async open(p, flags = 'r') { return new FileHandle(await R.fs.open(String(p), flags)); },
    async readFile(p, opts) { return decodeFileBytes(await R.fs.readFile(String(p)), opts); },
    async writeFile(p, data, opts) { return R.fs.writeFile(String(p), encodeWriteData(data, opts)); },
    async appendFile(p, data, opts) { return R.fs.appendFile(String(p), encodeWriteData(data, opts)); },
    async stat(p) { return wrapStats(await R.fs.stat(String(p), false)); },
    async lstat(p) { return wrapStats(await R.fs.stat(String(p), true)); },
    async readdir(p, opts) {
      const wt = !!(opts && opts.withFileTypes);
      return wrapDirents(await R.fs.readdir(String(p), wt), wt);
    },
    async mkdir(p, opts) {
      const rec = !!(opts && opts.recursive);
      const mode = (opts && typeof opts === 'object' && opts.mode) || (typeof opts === 'number' ? opts : 0o777);
      const target = String(p);
      if (!rec) return R.fs.mkdir(target, false, mode);
      const norm = target.replace(/\\/g, '/');
      let cur, rest;
      if (/^[A-Za-z]:\//.test(norm)) {
        cur = norm.slice(0, 2);
        rest = norm.slice(3);
      } else if (norm.startsWith('/')) {
        cur = '';
        rest = norm.slice(1);
      } else {
        cur = '.';
        rest = norm;
      }
      const parts = rest.split('/').filter(Boolean);
      let firstCreated;
      for (const seg of parts) {
        cur = cur === '' ? `/${seg}` : cur === '.' ? seg : `${cur}/${seg}`;
        if (!R.fs.existsSync(cur)) {
          await R.fs.mkdir(cur, false, mode);
          if (firstCreated === undefined) firstCreated = cur;
        }
      }
      return firstCreated;
    },
    async unlink(p) { return R.fs.unlink(String(p)); },
    async rmdir(p, opts) {
      if (opts && opts.recursive) return fsPromises.rm(String(p), { recursive: true, force: false });
      return R.fs.rmdir(String(p));
    },
    async rm(p, opts) {
      const target = String(p);
      const rec = !!(opts && opts.recursive);
      const force = !!(opts && opts.force);
      let st;
      try { st = await R.fs.stat(target, true); } catch (e) {
        if (force && e && e.code === 'ENOENT') return;
        throw e;
      }
      if (st && (st._isDirectory || st._kind === 2)) {
        if (!rec) {
          const e = new Error(`EISDIR: illegal operation on a directory, rm '${target}'`);
          e.code = 'EISDIR';
          throw e;
        }
        const entries = await R.fs.readdir(target, false);
        for (const name of entries) {
          if (name === '.' || name === '..') continue;
          await fsPromises.rm(pathMod.join(target, name), { recursive: true, force });
        }
        await R.fs.rmdir(target);
        return;
      }
      await R.fs.unlink(target);
    },
    async rename(a, b) { return R.fs.rename(String(a), String(b)); },
    async copyFile(a, b, mode = 0) {
      const src = String(a), dst = String(b);
      if ((mode & 1) !== 0 && R.fs.existsSync(dst)) {
        const e = new Error(`EEXIST: file already exists, copyfile '${src}' -> '${dst}'`);
        e.code = 'EEXIST';
        throw e;
      }
      const data = await R.fs.readFile(src);
      await R.fs.writeFile(dst, data);
    },
    async access(p) { await R.fs.stat(String(p), false); },
    async readlink(p) { return R.fs.readlink(String(p)); },
    async symlink(target, link) { return R.fs.symlink(String(target), String(link)); },
    async link(src, dst) { return R.fs.link(String(src), String(dst)); },
    async chmod(p, mode) { return R.fs.chmod(String(p), mode); },
    async truncate(p, len = 0) {
      const fd = await R.fs.open(String(p), 'r+');
      try { await R.fs.ftruncate(fd, len); } finally { R.fs.closeSync(fd); }
    },
    async utimes(p, atime, mtime) { return R.fs.utimes(String(p), toMs(atime), toMs(mtime)); },
    async mkdtemp(prefix) { return R.fs.mkdtemp(String(prefix)); },
    async realpath(p) {
      let cur = pathMod.resolve(String(p));
      for (let hops = 0; hops < 40; hops++) {
        const st = await R.fs.stat(cur, true);
        if (st && (st._isSymbolicLink || st._kind === 3)) {
          const target = await R.fs.readlink(cur);
          cur = pathMod.isAbsolute(target) ? pathMod.resolve(target) : pathMod.resolve(pathMod.dirname(cur), target);
          continue;
        }
        return cur;
      }
      const e = new Error(`ELOOP: too many symbolic links encountered, realpath '${p}'`);
      e.code = 'ELOOP';
      throw e;
    },
  };

  function cbWrap(promise, cb) {
    promise.then(v => cb(null, v), e => cb(e));
  }

  class FSWatcher extends EventEmitter {
    constructor(filename) {
      super();
      this._closed = false;
      this._fd = null;
      R.fs.watchOpen(String(filename)).then(async (fd) => {
        if (this._closed) { R.fs.closeSync(fd); return; }
        this._fd = fd;
        while (!this._closed) {
          try {
            const events = await R.fs.watchNext(fd);
            if (this._closed) break;
            for (const ev of events) this.emit('change', ev.eventType, ev.filename);
          } catch (e) {
            if (!this._closed) this.emit('error', e);
            break;
          }
        }
      }, (e) => {
      if (!this._closed) {
        this._closed = true;
        this.emit('error', e);
        this.emit('close');
      }
    });
    }
    close() {
      if (this._closed) return;
      this._closed = true;
      if (this._fd !== null) {
        try { R.fs.closeSync(this._fd); } catch (_) {}
        this._fd = null;
      }
      this.emit('close');
    }
    ref() { return this; }
    unref() { return this; }
  }

  const fsMod = {
    promises: fsPromises,
    constants: {
      F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
      O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 0x40, O_EXCL: 0x80, O_TRUNC: 0x200, O_APPEND: 0x400,
      COPYFILE_EXCL: 1,
    },
    openSync(p, flags = 'r') { return R.fs.openSync(String(p), flags); },
    closeSync(fd) { return R.fs.closeSync(fd); },
    readSync(fd, buffer, offset = 0, length, position = null) {
      if (offset && typeof offset === 'object') {
        const opts = offset;
        offset = opts.offset || 0;
        length = opts.length !== undefined ? opts.length : buffer.byteLength - offset;
        position = opts.position !== undefined ? opts.position : null;
      }
      if (length === undefined) length = buffer.byteLength - offset;
      const bytes = R.fs.readSync(fd, length, position);
      new Uint8Array(buffer.buffer, buffer.byteOffset + offset, bytes.length).set(bytes);
      return bytes.length;
    },
    writeSync(fd, data, offsetOrPos, length, position) {
      if (typeof data === 'string') {
        const pos = typeof offsetOrPos === 'number' ? offsetOrPos : null;
        const enc = typeof length === 'string' ? length : (typeof position === 'string' ? position : 'utf8');
        return R.fs.writeSync(fd, Buffer.from(data, enc), pos);
      }
      const off = offsetOrPos || 0;
      const len = length !== undefined ? length : data.byteLength - off;
      const pos = typeof position === 'number' ? position : null;
      return R.fs.writeSync(fd, new Uint8Array(data.buffer, data.byteOffset + off, len), pos);
    },
    fstatSync(fd) { return wrapStats(R.fs.fstatSync(fd)); },
    ftruncateSync(fd, len = 0) { return R.fs.ftruncateSync(fd, len); },
    truncateSync(p, len = 0) {
      const fd = R.fs.openSync(String(p), 'r+');
      try { R.fs.ftruncateSync(fd, len); } finally { R.fs.closeSync(fd); }
    },
    linkSync(src, dst) { return R.fs.linkSync(String(src), String(dst)); },
    utimesSync(p, atime, mtime) { return R.fs.utimesSync(String(p), toMs(atime), toMs(mtime)); },
    mkdtempSync(prefix) { return R.fs.mkdtempSync(String(prefix)); },
    readFileSync(p, opts) { return decodeFileBytes(R.fs.readFileSync(String(p)), opts); },
    writeFileSync(p, data, opts) { return R.fs.writeFileSync(String(p), encodeWriteData(data, opts)); },
    appendFileSync(p, data, opts) { return R.fs.appendFileSync(String(p), encodeWriteData(data, opts)); },
    statSync(p) { return wrapStats(R.fs.statSync(String(p), false)); },
    lstatSync(p) { return wrapStats(R.fs.statSync(String(p), true)); },
    existsSync(p) { return R.fs.existsSync(String(p)); },
    readdirSync(p, opts) {
      const wt = !!(opts && opts.withFileTypes);
      return wrapDirents(R.fs.readdirSync(String(p), wt), wt);
    },
    mkdirSync(p, opts) {
      const rec = !!(opts && opts.recursive);
      const mode = (opts && typeof opts === 'object' && opts.mode) || (typeof opts === 'number' ? opts : 0o777);
      const target = String(p);
      if (!rec) return R.fs.mkdirSync(target, false, mode);
      const norm = target.replace(/\\/g, '/');
      let cur, rest;
      if (/^[A-Za-z]:\//.test(norm)) {
        cur = norm.slice(0, 2);
        rest = norm.slice(3);
      } else if (norm.startsWith('/')) {
        cur = '';
        rest = norm.slice(1);
      } else {
        cur = '.';
        rest = norm;
      }
      const parts = rest.split('/').filter(Boolean);
      let firstCreated;
      for (const seg of parts) {
        cur = cur === '' ? `/${seg}` : cur === '.' ? seg : `${cur}/${seg}`;
        if (!R.fs.existsSync(cur)) {
          R.fs.mkdirSync(cur, false, mode);
          if (firstCreated === undefined) firstCreated = cur;
        }
      }
      return firstCreated;
    },
    unlinkSync(p) { return R.fs.unlinkSync(String(p)); },
    rmdirSync(p, opts) {
      if (opts && opts.recursive) return fsMod.rmSync(String(p), { recursive: true, force: false });
      return R.fs.rmdirSync(String(p));
    },
    rmSync(p, opts) {
      const target = String(p);
      const rec = !!(opts && opts.recursive);
      const force = !!(opts && opts.force);
      let st;
      try { st = R.fs.statSync(target, true); } catch (e) {
        if (force && e && e.code === 'ENOENT') return;
        throw e;
      }
      if (st && (st._isDirectory || st._kind === 2)) {
        if (!rec) {
          const e = new Error(`EISDIR: illegal operation on a directory, rm '${target}'`);
          e.code = 'EISDIR';
          throw e;
        }
        const entries = R.fs.readdirSync(target, false);
        for (const name of entries) {
          if (name === '.' || name === '..') continue;
          fsMod.rmSync(pathMod.join(target, name), { recursive: true, force });
        }
        R.fs.rmdirSync(target);
        return;
      }
      R.fs.unlinkSync(target);
    },
    renameSync(a, b) { return R.fs.renameSync(String(a), String(b)); },
    copyFileSync(a, b, mode = 0) {
      const src = String(a), dst = String(b);
      if ((mode & 1) !== 0 && R.fs.existsSync(dst)) {
        const e = new Error(`EEXIST: file already exists, copyfile '${src}' -> '${dst}'`);
        e.code = 'EEXIST';
        throw e;
      }
      R.fs.writeFileSync(dst, R.fs.readFileSync(src));
    },
    accessSync(p) { R.fs.statSync(String(p), false); },
    readlinkSync(p) { return R.fs.readlinkSync(String(p)); },
    symlinkSync(target, link) { return R.fs.symlinkSync(String(target), String(link)); },
    chmodSync(p, mode) { return R.fs.chmodSync(String(p), mode); },
    realpathSync(p) {
      let cur = pathMod.resolve(String(p));
      for (let hops = 0; hops < 40; hops++) {
        const st = R.fs.statSync(cur, true);
        if (st && (st._isSymbolicLink || st._kind === 3)) {
          const target = R.fs.readlinkSync(cur);
          cur = pathMod.isAbsolute(target) ? pathMod.resolve(target) : pathMod.resolve(pathMod.dirname(cur), target);
          continue;
        }
        return cur;
      }
      const e = new Error(`ELOOP: too many symbolic links encountered, realpath '${p}'`);
      e.code = 'ELOOP';
      throw e;
    },
    open(p, flags, mode, cb) {
      if (typeof flags === 'function') { cb = flags; flags = 'r'; }
      else if (typeof mode === 'function') { cb = mode; }
      cbWrap(R.fs.open(String(p), flags), cb);
    },
    close(fd, cb) {
      try { R.fs.closeSync(fd); if (cb) R.timers.enqueueNextTick(() => cb(null)); }
      catch (e) { if (cb) R.timers.enqueueNextTick(() => cb(e)); }
    },
    read(fd, buffer, offset, length, position, cb) {
      if (typeof offset === 'function') { cb = offset; offset = 0; length = buffer.byteLength; position = null; }
      else if (typeof position === 'function') { cb = position; position = null; }
      R.fs.read(fd, length, position).then((bytes) => {
        new Uint8Array(buffer.buffer, buffer.byteOffset + offset, bytes.length).set(bytes);
        if (cb) cb(null, bytes.length, buffer);
      }, (e) => { if (cb) cb(e); });
    },
    write(fd, data, offset, length, position, cb) {
      if (typeof offset === 'function') { cb = offset; offset = 0; length = undefined; position = null; }
      else if (typeof length === 'function') { cb = length; length = undefined; position = null; }
      else if (typeof position === 'function') { cb = position; position = null; }
      const slice = typeof data === 'string'
        ? Buffer.from(data, typeof length === 'string' ? length : 'utf8')
        : new Uint8Array(data.buffer, data.byteOffset + (offset || 0), length !== undefined ? length : data.byteLength - (offset || 0));
      const pos = typeof data === 'string'
        ? (typeof offset === 'number' ? offset : null)
        : (typeof position === 'number' ? position : null);
      R.fs.write(fd, slice, pos).then((n) => { if (cb) cb(null, n, data); }, (e) => { if (cb) cb(e); });
    },
    fstat(fd, opts, cb) {
      if (typeof opts === 'function') cb = opts;
      cbWrap(R.fs.fstat(fd).then(wrapStats), cb);
    },
    ftruncate(fd, len, cb) {
      if (typeof len === 'function') { cb = len; len = 0; }
      cbWrap(R.fs.ftruncate(fd, len || 0), cb);
    },
    truncate(p, len, cb) {
      if (typeof len === 'function') { cb = len; len = 0; }
      cbWrap(fsPromises.truncate(p, len || 0), cb);
    },
    link(src, dst, cb) { cbWrap(fsPromises.link(src, dst), cb); },
    utimes(p, atime, mtime, cb) { cbWrap(fsPromises.utimes(p, atime, mtime), cb); },
    mkdtemp(prefix, opts, cb) {
      if (typeof opts === 'function') cb = opts;
      cbWrap(fsPromises.mkdtemp(prefix), cb);
    },
    readFile(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.readFile(p, opts), cb);
    },
    writeFile(p, data, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.writeFile(p, data, opts), cb);
    },
    appendFile(p, data, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.appendFile(p, data, opts), cb);
    },
    stat(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; }
      cbWrap(fsPromises.stat(p), cb);
    },
    lstat(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; }
      cbWrap(fsPromises.lstat(p), cb);
    },
    readdir(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.readdir(p, opts), cb);
    },
    mkdir(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.mkdir(p, opts), cb);
    },
    unlink(p, cb) { cbWrap(fsPromises.unlink(p), cb); },
    rmdir(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.rmdir(p, opts), cb);
    },
    rm(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = undefined; }
      cbWrap(fsPromises.rm(p, opts), cb);
    },
    rename(a, b, cb) { cbWrap(fsPromises.rename(a, b), cb); },
    copyFile(a, b, mode, cb) {
      if (typeof mode === 'function') { cb = mode; }
      cbWrap(fsPromises.copyFile(a, b), cb);
    },
    access(p, mode, cb) {
      if (typeof mode === 'function') { cb = mode; }
      cbWrap(fsPromises.access(p), cb);
    },
    readlink(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; }
      cbWrap(fsPromises.readlink(p), cb);
    },
    symlink(t, l, type, cb) {
      if (typeof type === 'function') { cb = type; }
      cbWrap(fsPromises.symlink(t, l), cb);
    },
    chmod(p, mode, cb) { cbWrap(fsPromises.chmod(p, mode), cb); },
    realpath(p, opts, cb) {
      if (typeof opts === 'function') { cb = opts; }
      cbWrap(fsPromises.realpath(p), cb);
    },
    watch(filename, opts, listener) {
      if (typeof opts === 'function') { listener = opts; opts = undefined; }
      const watcher = new FSWatcher(filename);
      if (typeof listener === 'function') watcher.on('change', listener);
      return watcher;
    },
    createReadStream(p, opts = {}) {
      if (typeof opts === 'string') opts = { encoding: opts };
      const hwm = opts.highWaterMark || 64 * 1024;
      const start = opts.start !== undefined ? opts.start : 0;
      const end = opts.end !== undefined ? opts.end : Infinity;
      let pos = start;
      let fd = null;
      const rs = new Readable({ highWaterMark: hwm, encoding: opts.encoding });
      rs.path = String(p);
      rs.bytesRead = 0;
      const pump = async () => {
        try {
          fd = await R.fs.open(String(p), opts.flags || 'r');
          rs.emit('open', fd);
          while (!rs.destroyed && pos <= end) {
            const toRead = end === Infinity ? hwm : Math.min(hwm, end - pos + 1);
            if (toRead <= 0) break;
            const bytes = await R.fs.read(fd, toRead, pos > 0 || start > 0 ? pos : null);
            if (!bytes || bytes.length === 0) break;
            pos += bytes.length;
            rs.bytesRead += bytes.length;
            const buf = new Buffer(bytes);
            rs.push(opts.encoding ? buf.toString(opts.encoding) : buf);
          }
          if (!rs.destroyed) rs.push(null);
        } catch (e) {
          rs.destroy(e);
        } finally {
          if (fd !== null) {
            try { R.fs.closeSync(fd); } catch (_) {}
            fd = null;
            rs.emit('close');
          }
        }
      };
      R.timers.enqueueNextTick(pump);
      return rs;
    },
    createWriteStream(p, opts = {}) {
      if (typeof opts === 'string') opts = { encoding: opts };
      let openPromise = null;
      let fd = null;
      const ensureOpen = () => {
        if (!openPromise) {
          openPromise = R.fs.open(String(p), opts.flags || 'w').then((f) => {
            fd = f;
            ws.emit('open', f);
            return f;
          });
        }
        return openPromise;
      };
      const ws = new Writable({
        highWaterMark: opts.highWaterMark || 16384,
        write(chunk, encoding, cb) {
          const bytes = chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), encoding || 'utf8');
          ensureOpen().then(
            (f) => R.fs.write(f, bytes).then((n) => { ws.bytesWritten += n; cb(); }, cb),
            cb
          );
        },
        final(cb) {
          ensureOpen().then(() => {
            if (fd !== null) { try { R.fs.closeSync(fd); } catch (_) {} fd = null; }
            ws.emit('close');
            cb();
          }, cb);
        },
      });
      ws.path = String(p);
      ws.bytesWritten = 0;
      return ws;
    },
  };

  // ── node:os, node:stream, node:string_decoder, node:querystring ──────────
  const osMod = {
    EOL: R.sys.eol,
    devNull: '/dev/null',
    platform() { return R.sys.platform; },
    arch() { return R.sys.arch; },
    type() { return R.sys.osName || (R.sys.platform === 'win32' ? 'Windows_NT' : R.sys.platform === 'darwin' ? 'Darwin' : 'Linux'); },
    release() { return R.sys.osVersion || R.sys.osRelease || '0.0.0'; },
    version() { return R.sys.osVersion || R.sys.osRelease || '0.0.0'; },
    machine() { return R.sys.machine || R.sys.arch; },
    endianness() { return 'LE'; },
    homedir() { return R.sys.homedir; },
    tmpdir() { return R.sys.tmpdir; },
    hostname() { return R.sys.hostname; },
    totalmem() { return R.sys.totalmem || 0; },
    freemem() { return R.sys.freemem || R.sys.totalmem || 0; },
    uptime() { return R.process.uptime(); },
    loadavg() { return [0, 0, 0]; },
    availableParallelism() { return 1; },
    networkInterfaces() { return { lo: [{ address: '127.0.0.1', netmask: '255.0.0.0', family: 'IPv4', mac: '00:00:00:00:00:00', internal: true, cidr: '127.0.0.1/8' }] }; },
    userInfo() { return { uid: 1000, gid: 1000, username: R.process.env.USER || R.process.env.USERNAME || 'user', homedir: R.sys.homedir, shell: '/bin/sh' }; },
    cpus() { return [{ model: R.sys.machine || 'wasm32', speed: 0, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } }]; },
    constants: { signals: { SIGINT: 2, SIGTERM: 15, SIGKILL: 9, SIGHUP: 1, SIGWINCH: 28 }, errno: { ENOENT: 2, EACCES: 13, EEXIST: 17, EISDIR: 21, EINVAL: 22, EPIPE: 32 } },
  };

  class Stream extends EventEmitter {
    pipe(dest, opts) {
      const end = !opts || opts.end !== false;
      const onData = (chunk) => {
        if (dest.write(chunk) === false && typeof this.pause === 'function') this.pause();
      };
      const onDrain = () => { if (typeof this.resume === 'function') this.resume(); };
      const onEnd = () => { if (end && typeof dest.end === 'function') dest.end(); };
      this.on('data', onData);
      dest.on('drain', onDrain);
      this.on('end', onEnd);
      this._pipes = this._pipes || [];
      this._pipes.push({ dest, onData, onDrain, onEnd });
      dest.emit('pipe', this);
      if (typeof this.resume === 'function') this.resume();
      return dest;
    }
    unpipe(dest) {
      if (!this._pipes) return this;
      this._pipes = this._pipes.filter((p) => {
        if (!dest || p.dest === dest) {
          this.off('data', p.onData);
          p.dest.off('drain', p.onDrain);
          this.off('end', p.onEnd);
          p.dest.emit('unpipe', this);
          return false;
        }
        return true;
      });
      return this;
    }
  }
  class Readable extends Stream {
    constructor(opts = {}) {
      super();
      this._buf = [];
      this._bufLen = 0;
      this._ended = false;
      this._endEmitted = false;
      this._paused = false;
      this._flowing = null;
      this._encoding = (opts && opts.encoding) || null;
      this.readableObjectMode = !!(opts && opts.objectMode);
      this.readableHighWaterMark = (opts && opts.highWaterMark !== undefined) ? opts.highWaterMark : (this.readableObjectMode ? 16 : 16384);
      this.readableEnded = false;
      this.destroyed = false;
      if (opts && typeof opts.read === 'function') this._read = opts.read;
    }
    get readableLength() { return this._bufLen; }
    setEncoding(enc) { this._encoding = enc; return this; }
    isPaused() { return this._paused || this._flowing === false; }
    _chunkLen(chunk) { return this.readableObjectMode ? 1 : (chunk.length || 0); }
    _maybeRead() {
      if (!this._ended && !this.destroyed && typeof this._read === 'function' && this._bufLen < this.readableHighWaterMark) {
        this._read(this.readableHighWaterMark);
      }
    }
    push(chunk, encoding) {
      if (chunk === null) {
        this._ended = true;
        if (this._buf.length === 0 && !this._endEmitted) {
          this._endEmitted = true;
          this.readableEnded = true;
          this.emit('end');
        }
        return false;
      }
      if (!this.readableObjectMode && typeof chunk === 'string' && !this._encoding) {
        chunk = Buffer.from(chunk, encoding || 'utf8');
      } else if (this._encoding && chunk instanceof Uint8Array) {
        chunk = Buffer.from(chunk).toString(this._encoding);
      }
      if (this._flowing && !this._paused && this._buf.length === 0) {
        this.emit('data', chunk);
        return true;
      }
      this._buf.push(chunk);
      this._bufLen += this._chunkLen(chunk);
      if (this._flowing && !this._paused) this._drainBuf();
      else this.emit('readable');
      return this._bufLen < this.readableHighWaterMark;
    }
    unshift(chunk) {
      if (chunk === null || chunk === undefined) return;
      this._buf.unshift(chunk);
      this._bufLen += this._chunkLen(chunk);
    }
    read(size) {
      this._maybeRead();
      if (this._buf.length === 0) {
        if (this._ended && !this._endEmitted) {
          this._endEmitted = true;
          this.readableEnded = true;
          this.emit('end');
        }
        return null;
      }
      if (this.readableObjectMode || size === undefined) {
        const c = this._buf.shift();
        this._bufLen -= this._chunkLen(c);
        if (this._buf.length === 0 && this._ended && !this._endEmitted) {
          this._endEmitted = true;
          this.readableEnded = true;
          R.timers.enqueueNextTick(() => this.emit('end'));
        }
        return c;
      }
      const all = Buffer.concat(this._buf.map(c => typeof c === 'string' ? Buffer.from(c) : c));
      this._buf = [];
      this._bufLen = 0;
      if (size >= all.length) return this._encoding ? all.toString(this._encoding) : all;
      const head = all.subarray(0, size);
      const tail = all.subarray(size);
      this._buf.push(tail);
      this._bufLen = tail.length;
      return this._encoding ? head.toString(this._encoding) : head;
    }
    _drainBuf() {
      while (this._flowing && !this._paused && this._buf.length > 0) {
        const c = this._buf.shift();
        this._bufLen -= this._chunkLen(c);
        this.emit('data', c);
      }
      if (this._buf.length === 0 && this._ended && !this._endEmitted) {
        this._endEmitted = true;
        this.readableEnded = true;
        this.emit('end');
      } else if (this._flowing && !this._paused) {
        this._maybeRead();
      }
    }
    on(ev, fn) {
      super.on(ev, fn);
      if (ev === 'data' && this._flowing !== true) {
        this._flowing = true;
        this._paused = false;
        R.timers.enqueueNextTick(() => this._drainBuf());
      }
      return this;
    }
    pause() { this._paused = true; this._flowing = false; return this; }
    resume() {
      this._paused = false;
      this._flowing = true;
      R.timers.enqueueNextTick(() => this._drainBuf());
      return this;
    }
    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (err) this.emit('error', err);
      this.emit('close');
      return this;
    }
    async *[Symbol.asyncIterator]() {
      const queue = [];
      let done = false, error = null, wake = null;
      const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
      this.on('data', c => { queue.push(c); notify(); });
      this.on('end', () => { done = true; notify(); });
      this.on('error', e => { error = e; done = true; notify(); });
      while (true) {
        if (queue.length > 0) { yield queue.shift(); continue; }
        if (error) throw error;
        if (done) return;
        await new Promise(r => { wake = r; });
      }
    }
    static from(iterable, opts = {}) {
      const r = new Readable({ objectMode: opts.objectMode !== undefined ? opts.objectMode : true });
      Promise.resolve().then(async () => {
        try {
          for await (const chunk of iterable) r.push(chunk);
          r.push(null);
        } catch (e) { r.destroy(e); }
      });
      return r;
    }
  }
  class Writable extends Stream {
    constructor(opts = {}) {
      super();
      this.writableObjectMode = !!(opts && opts.objectMode);
      this.writableHighWaterMark = (opts && opts.highWaterMark !== undefined) ? opts.highWaterMark : (this.writableObjectMode ? 16 : 16384);
      this.writableLength = 0;
      this.writableNeedDrain = false;
      this.writableEnded = false;
      this.writableFinished = false;
      this.destroyed = false;
      this._corked = 0;
      this._writing = false;
      this._queue = [];
      this._endCbs = [];
      if (opts && typeof opts.write === 'function') this._write = opts.write;
      if (opts && typeof opts.final === 'function') this._final = opts.final;
    }
    cork() { this._corked++; }
    uncork() {
      if (this._corked > 0) this._corked--;
      if (this._corked === 0) this._flushQueue();
    }
    _chunkLen(chunk) { return this.writableObjectMode ? 1 : (chunk && chunk.length ? chunk.length : 0); }
    _flushQueue() {
      if (this._writing || this._corked > 0) return;
      if (this._queue.length === 0) {
        if (this.writableNeedDrain && this.writableLength < this.writableHighWaterMark) {
          this.writableNeedDrain = false;
          R.timers.enqueueNextTick(() => this.emit('drain'));
        }
        if (this.writableEnded && !this.writableFinished) {
          this._finish();
        }
        return;
      }
      const item = this._queue.shift();
      this._writing = true;
      const done = (err) => {
        this._writing = false;
        this.writableLength = Math.max(0, this.writableLength - item.len);
        if (err) this.emit('error', err);
        if (item.cb) item.cb(err);
        this._flushQueue();
      };
      if (typeof this._write === 'function') {
        try { this._write(item.chunk, item.encoding, done); } catch (e) { done(e); }
      } else {
        done();
      }
    }
    _finish() {
      const complete = (err) => {
        if (err) this.emit('error', err);
        this.writableFinished = true;
        this.emit('finish');
        const cbs = this._endCbs.splice(0);
        for (const fn of cbs) fn(err);
      };
      if (typeof this._final === 'function') {
        try { this._final(complete); } catch (e) { complete(e); }
      } else {
        complete();
      }
    }
    write(chunk, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = 'utf8'; }
      const len = this._chunkLen(chunk);
      this.writableLength += len;
      this._queue.push({ chunk, encoding: encoding || 'utf8', cb, len });
      this._flushQueue();
      const ok = this.writableLength < this.writableHighWaterMark;
      if (!ok) this.writableNeedDrain = true;
      return ok;
    }
    end(chunk, encoding, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = 'utf8'; }
      if (chunk !== undefined) this.write(chunk, encoding);
      this.writableEnded = true;
      if (cb) this._endCbs.push(cb);
      this._flushQueue();
      return this;
    }
    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (err) this.emit('error', err);
      this.emit('close');
      return this;
    }
  }
  class Duplex extends Writable {
    constructor(opts = {}) {
      super(opts);
      this._rBuf = [];
      this._rEnded = false;
      this._rFlowing = false;
      this._rPaused = false;
      this.readableObjectMode = !!(opts && (opts.readableObjectMode || opts.objectMode));
      this.readableEnded = false;
      if (opts && typeof opts.read === 'function') this._read = opts.read;
    }
    push(chunk) {
      if (chunk === null) {
        this._rEnded = true;
        if (this._rBuf.length === 0) {
          this.readableEnded = true;
          this.emit('end');
        }
        return false;
      }
      if (this._rFlowing && !this._rPaused && this._rBuf.length === 0) {
        this.emit('data', chunk);
        return true;
      }
      this._rBuf.push(chunk);
      if (this._rFlowing && !this._rPaused) this._drainR();
      return true;
    }
    read() {
      if (this._rBuf.length === 0 && typeof this._read === 'function' && !this._rEnded) this._read(16384);
      if (this._rBuf.length === 0) return null;
      const chunk = this._rBuf.shift();
      if (this._rBuf.length === 0 && this._rEnded && !this.readableEnded) {
        this.readableEnded = true;
        this.emit('end');
      }
      return chunk;
    }
    _drainR() {
      if (this._rBuf.length === 0 && typeof this._read === 'function' && !this._rEnded) this._read(16384);
      while (this._rFlowing && !this._rPaused && this._rBuf.length > 0) {
        this.emit('data', this._rBuf.shift());
      }
      if (this._rBuf.length === 0 && this._rEnded && !this.readableEnded) {
        this.readableEnded = true;
        this.emit('end');
      }
    }
    on(ev, fn) {
      super.on(ev, fn);
      if (ev === 'data' && !this._rFlowing) {
        this._rFlowing = true;
        this._rPaused = false;
        R.timers.enqueueNextTick(() => this._drainR());
      }
      return this;
    }
    pause() { this._rPaused = true; return this; }
    resume() { this._rPaused = false; this._rFlowing = true; R.timers.enqueueNextTick(() => this._drainR()); return this; }
  }
  class Transform extends Duplex {
    constructor(opts = {}) {
      super(opts);
      if (opts && typeof opts.transform === 'function') this._transform = opts.transform;
      if (opts && typeof opts.flush === 'function') this._flush = opts.flush;
    }
    _write(chunk, encoding, cb) {
      if (typeof this._transform === 'function') {
        this._transform(chunk, encoding, (err, data) => {
          if (data !== undefined && data !== null) this.push(data);
          cb(err);
        });
      } else {
        this.push(chunk);
        cb();
      }
    }
    _final(cb) {
      const done = (err, data) => {
        if (data !== undefined && data !== null) this.push(data);
        this.push(null);
        cb(err);
      };
      if (typeof this._flush === 'function') {
        try { this._flush(done); } catch (e) { done(e); }
      } else {
        done();
      }
    }
  }
  class PassThrough extends Transform {}

  function finishedFn(stream, opts, cb) {
    if (typeof opts === 'function') { cb = opts; opts = {}; }
    let done = false;
    const finish = (err) => {
      if (done) return;
      done = true;
      cb(err);
    };
    if (stream.writableFinished || stream.readableEnded || stream.destroyed) {
      R.timers.enqueueNextTick(() => finish());
      return () => {};
    }
    stream.once('finish', () => finish());
    stream.once('end', () => finish());
    stream.once('error', (e) => finish(e));
    stream.once('close', () => finish());
    return () => { done = true; };
  }

  function pipelineFn(...args) {
    const cb = typeof args[args.length - 1] === 'function' ? args.pop() : null;
    const streams = args.length === 1 && Array.isArray(args[0]) ? args[0] : args;
    let settled = false;
    const done = (err) => {
      if (settled) return;
      settled = true;
      if (err) {
        for (const s of streams) { if (s && typeof s.destroy === 'function') s.destroy(); }
      }
      if (cb) cb(err);
    };
    for (let i = 0; i < streams.length; i++) {
      streams[i].on('error', done);
      if (i > 0) streams[i - 1].pipe(streams[i]);
    }
    const last = streams[streams.length - 1];
    finishedFn(last, (err) => done(err));
    return last;
  }

  const streamPromises = {
    finished(stream, opts) {
      return new Promise((resolve, reject) => finishedFn(stream, opts || {}, (err) => err ? reject(err) : resolve()));
    },
    pipeline(...streams) {
      return new Promise((resolve, reject) => pipelineFn(...streams, (err) => err ? reject(err) : resolve()));
    },
  };
  const streamMod = {
    Stream, Readable, Writable, Duplex, Transform, PassThrough,
    pipeline: pipelineFn, finished: finishedFn, promises: streamPromises,
  };

  class StringDecoder {
    constructor(encoding = 'utf8') {
      this.encoding = normalizeEncoding(encoding);
      this._pending = new Uint8Array(0);
    }
    write(buf) {
      if (typeof buf === 'string') return buf;
      const input = buf instanceof Uint8Array ? buf : Buffer.from(buf);
      if (input.length === 0) return '';
      if (this.encoding === 'utf8') {
        let bytes = input;
        if (this._pending.length > 0) {
          bytes = new Uint8Array(this._pending.length + input.length);
          bytes.set(this._pending, 0);
          bytes.set(input, this._pending.length);
          this._pending = new Uint8Array(0);
        }
        // Check trailing incomplete UTF-8 sequence (at most 3 bytes)
        let cut = bytes.length;
        for (let back = 1; back <= 3 && back <= bytes.length; back++) {
          const b = bytes[bytes.length - back];
          if ((b & 0xC0) === 0x80) continue; // continuation byte
          let expected = 1;
          if ((b & 0xE0) === 0xC0) expected = 2;
          else if ((b & 0xF0) === 0xE0) expected = 3;
          else if ((b & 0xF8) === 0xF0) expected = 4;
          if (back < expected) cut = bytes.length - back;
          break;
        }
        if (cut < bytes.length) this._pending = bytes.slice(cut);
        return cut > 0 ? decodeBytesToString(bytes.subarray(0, cut), 'utf8') : '';
      }
      if (this.encoding === 'utf16le') {
        let bytes = input;
        if (this._pending.length > 0) {
          bytes = new Uint8Array(this._pending.length + input.length);
          bytes.set(this._pending, 0);
          bytes.set(input, this._pending.length);
          this._pending = new Uint8Array(0);
        }
        const cut = bytes.length & ~1;
        if (cut < bytes.length) this._pending = bytes.slice(cut);
        return cut > 0 ? decodeBytesToString(bytes.subarray(0, cut), 'utf16le') : '';
      }
      if (this.encoding === 'base64' || this.encoding === 'base64url') {
        let bytes = input;
        if (this._pending.length > 0) {
          bytes = new Uint8Array(this._pending.length + input.length);
          bytes.set(this._pending, 0);
          bytes.set(input, this._pending.length);
          this._pending = new Uint8Array(0);
        }
        const rem = bytes.length % 3;
        const cut = bytes.length - rem;
        if (rem > 0) this._pending = bytes.slice(cut);
        return cut > 0 ? decodeBytesToString(bytes.subarray(0, cut), this.encoding) : '';
      }
      return decodeBytesToString(input, this.encoding);
    }
    end(buf) {
      let out = buf ? this.write(buf) : '';
      if (this._pending.length > 0) {
        const rem = this._pending;
        this._pending = new Uint8Array(0);
        out += decodeBytesToString(rem, this.encoding);
      }
      return out;
    }
  }

  const HEX_TABLE = Array.from({ length: 256 }, (_, i) => '%' + i.toString(16).toUpperCase().padStart(2, '0'));
  function qsEscape(str) {
    if (typeof str !== 'string') {
      if (typeof str === 'object') str = String(str);
      else str += '';
    }
    let out = '';
    for (let i = 0; i < str.length; i++) {
      let c = str.charCodeAt(i);
      if (
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) ||
        c === 0x21 || c === 0x27 || c === 0x28 || c === 0x29 || c === 0x2A ||
        c === 0x2D || c === 0x2E || c === 0x5F || c === 0x7E
      ) {
        out += str[i];
        continue;
      }
      if (c < 0x80) {
        out += HEX_TABLE[c];
        continue;
      }
      if (c < 0x800) {
        out += HEX_TABLE[0xC0 | (c >> 6)] + HEX_TABLE[0x80 | (c & 0x3F)];
        continue;
      }
      if (c < 0xD800 || c >= 0xE000) {
        out += HEX_TABLE[0xE0 | (c >> 12)] + HEX_TABLE[0x80 | ((c >> 6) & 0x3F)] + HEX_TABLE[0x80 | (c & 0x3F)];
        continue;
      }
      if (c >= 0xD800 && c <= 0xDBFF && i + 1 < str.length) {
        const c2 = str.charCodeAt(++i);
        const cp = 0x10000 + (((c & 0x3FF) << 10) | (c2 & 0x3FF));
        out += HEX_TABLE[0xF0 | (cp >> 18)] +
          HEX_TABLE[0x80 | ((cp >> 12) & 0x3F)] +
          HEX_TABLE[0x80 | ((cp >> 6) & 0x3F)] +
          HEX_TABLE[0x80 | (cp & 0x3F)];
        continue;
      }
      const err = new URIError('URI malformed');
      err.code = 'ERR_INVALID_URI';
      throw err;
    }
    return out;
  }

  const querystringMod = {
    escape: qsEscape,
    unescape(s) {
      try { return decodeURIComponent(String(s).replace(/\+/g, ' ')); } catch { return String(s); }
    },
    parse(str, sep = '&', eq = '=') {
      const out = Object.create(null);
      if (!str || typeof str !== 'string') return out;
      for (const pair of str.split(sep)) {
        if (!pair) continue;
        const idx = pair.indexOf(eq);
        const k = decodeURIComponent((idx >= 0 ? pair.slice(0, idx) : pair).replace(/\+/g, ' '));
        const v = idx >= 0 ? decodeURIComponent(pair.slice(idx + eq.length).replace(/\+/g, ' ')) : '';
        if (Object.prototype.hasOwnProperty.call(out, k)) {
          if (Array.isArray(out[k])) out[k].push(v);
          else out[k] = [out[k], v];
        } else {
          out[k] = v;
        }
      }
      return out;
    },
    stringify(obj, sep = '&', eq = '=') {
      if (!obj || typeof obj !== 'object') return '';
      const parts = [];
      for (const k of Object.keys(obj)) {
        const v = obj[k];
        if (Array.isArray(v)) {
          for (const item of v) parts.push(encodeURIComponent(k) + eq + encodeURIComponent(String(item)));
        } else if (v !== undefined) {
          parts.push(encodeURIComponent(k) + eq + encodeURIComponent(String(v)));
        }
      }
      return parts.join(sep);
    },
  };

  // ── URL / URLSearchParams / AbortController / structuredClone ────────────
  class URLSearchParams {
    constructor(init = '') {
      this._entries = [];
      if (typeof init === 'string') {
        const s = init.startsWith('?') ? init.slice(1) : init;
        if (s) {
          for (const pair of s.split('&')) {
            if (!pair) continue;
            const idx = pair.indexOf('=');
            const k = decodeURIComponent((idx >= 0 ? pair.slice(0, idx) : pair).replace(/\+/g, ' '));
            const v = idx >= 0 ? decodeURIComponent(pair.slice(idx + 1).replace(/\+/g, ' ')) : '';
            this._entries.push([k, v]);
          }
        }
      } else if (init instanceof URLSearchParams) {
        for (const [k, v] of init._entries) this._entries.push([k, v]);
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this._entries.push([String(k), String(v)]);
      } else if (init && typeof init === 'object') {
        for (const k of Object.keys(init)) this._entries.push([k, String(init[k])]);
      }
    }
    _notify() {
      if (this._url) {
        const s = this.toString();
        this._url._search = s ? '?' + s : '';
      }
    }
    append(k, v) { this._entries.push([String(k), String(v)]); this._notify(); }
    delete(k) { this._entries = this._entries.filter(([ek]) => ek !== String(k)); this._notify(); }
    get(k) { const f = this._entries.find(([ek]) => ek === String(k)); return f ? f[1] : null; }
    getAll(k) { return this._entries.filter(([ek]) => ek === String(k)).map(([, v]) => v); }
    has(k) { return this._entries.some(([ek]) => ek === String(k)); }
    set(k, v) {
      const ks = String(k), vs = String(v);
      let replaced = false;
      this._entries = this._entries.filter(([ek], idx) => {
        if (ek !== ks) return true;
        if (!replaced) { replaced = true; this._entries[idx] = [ks, vs]; return true; }
        return false;
      });
      if (!replaced) this._entries.push([ks, vs]);
      this._notify();
    }
    sort() { this._entries.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)); this._notify(); }
    entries() { return this._entries[Symbol.iterator](); }
    keys() { return this._entries.map(([k]) => k)[Symbol.iterator](); }
    values() { return this._entries.map(([, v]) => v)[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this); }
    get size() { return this._entries.length; }
    toString() {
      return this._entries.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&');
    }
  }

  class URL {
    constructor(input, base) {
      let str = String(input);
      if (base !== undefined) {
        const b = base instanceof URL ? base : new URL(base);
        if (!/^[A-Za-z][A-Za-z0-9+.-]*:/.test(str)) {
          if (str.startsWith('//')) str = b.protocol + str;
          else if (str.startsWith('/')) str = b.origin + str;
          else str = b.origin + pathPosix.resolve(pathPosix.dirname(b.pathname), str);
        }
      }
      const m = /^([A-Za-z][A-Za-z0-9+.-]*:)(?:\/\/(?:([^:@/?#]*)(?::([^@/?#]*))?@)?(\[[^\]]+\]|[^:/?#]*)(?::(\d*))?)?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(str);
      if (!m) {
        const err = new TypeError(`Invalid URL: ${input}`);
        err.code = 'ERR_INVALID_URL';
        throw err;
      }
      this.protocol = m[1].toLowerCase();
      this.username = m[2] || '';
      this.password = m[3] || '';
      this.hostname = (m[4] || '').toLowerCase();
      const rawPort = m[5] || '';
      const isDefaultPort = (this.protocol === 'http:' && rawPort === '80') ||
        (this.protocol === 'https:' && rawPort === '443') ||
        (this.protocol === 'ws:' && rawPort === '80') ||
        (this.protocol === 'wss:' && rawPort === '443');
      this.port = isDefaultPort ? '' : rawPort;
      this.pathname = m[6] || (this.hostname ? '/' : '');
      this._search = m[7] || '';
      this.hash = m[8] || '';
      this.searchParams = new URLSearchParams(this._search);
      this.searchParams._url = this;
    }
    get search() { return this._search; }
    set search(val) {
      const s = String(val || '');
      this._search = s ? (s.startsWith('?') ? s : '?' + s) : '';
      const sp = new URLSearchParams(this._search);
      this.searchParams._entries = sp._entries;
    }
    get host() { return this.port ? `${this.hostname}:${this.port}` : this.hostname; }
    get origin() { return this.hostname ? `${this.protocol}//${this.host}` : 'null'; }
    get href() {
      const auth = this.username ? `${this.username}${this.password ? ':' + this.password : ''}@` : '';
      const sp = this.searchParams.toString();
      const q = sp ? '?' + sp : '';
      return `${this.protocol}${this.hostname || this.protocol === 'file:' ? '//' + auth + this.host : ''}${this.pathname}${q}${this.hash}`;
    }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }

  const urlMod = {
    URL,
    URLSearchParams,
    fileURLToPath(u) {
      const parsed = u instanceof URL ? u : new URL(u);
      if (parsed.protocol !== 'file:') throw new TypeError('The URL must be of scheme file');
      return decodeURIComponent(parsed.pathname);
    },
    pathToFileURL(p) {
      const abs = pathPosix.resolve(String(p));
      return new URL('file://' + encodeURI(abs));
    },
  };

  class AbortSignal extends EventEmitter {
    constructor() { super(); this.aborted = false; this.reason = undefined; }
    throwIfAborted() { if (this.aborted) throw this.reason; }
    static abort(reason) {
      const s = new AbortSignal();
      s.aborted = true;
      s.reason = reason !== undefined ? reason : Object.assign(new Error('This operation was aborted'), { name: 'AbortError' });
      return s;
    }
    static timeout(ms) {
      const c = new AbortController();
      setTimeoutFn(() => c.abort(Object.assign(new Error('The operation timed out'), { name: 'TimeoutError' })), ms).unref();
      return c.signal;
    }
  }
  class AbortController {
    constructor() { this.signal = new AbortSignal(); }
    abort(reason) {
      if (this.signal.aborted) return;
      this.signal.aborted = true;
      this.signal.reason = reason !== undefined ? reason : Object.assign(new Error('This operation was aborted'), { name: 'AbortError' });
      this.signal.emit('abort');
    }
  }

  function structuredClone(val, seen = new Map()) {
    if (val === null || typeof val !== 'object') return val;
    if (seen.has(val)) return seen.get(val);
    if (val instanceof Date) return new Date(val.getTime());
    if (val instanceof RegExp) return new RegExp(val.source, val.flags);
    if (val instanceof ArrayBuffer) return val.slice(0);
    if (ArrayBuffer.isView(val)) {
      const copy = new val.constructor(val.buffer.slice(val.byteOffset, val.byteOffset + val.byteLength));
      seen.set(val, copy);
      return copy;
    }
    if (val instanceof Map) {
      const out = new Map();
      seen.set(val, out);
      for (const [k, v] of val.entries()) out.set(structuredClone(k, seen), structuredClone(v, seen));
      return out;
    }
    if (val instanceof Set) {
      const out = new Set();
      seen.set(val, out);
      for (const v of val.values()) out.add(structuredClone(v, seen));
      return out;
    }
    if (Array.isArray(val)) {
      const out = new Array(val.length);
      seen.set(val, out);
      for (let i = 0; i < val.length; i++) if (i in val) out[i] = structuredClone(val[i], seen);
      return out;
    }
    const out = {};
    seen.set(val, out);
    for (const k of Object.keys(val)) out[k] = structuredClone(val[k], seen);
    return out;
  }

  // ── WHATWG Web Standards (Blob, File, FormData, Headers, Request, Response, Web Streams) ─
  class ReadableStream {
    constructor(underlyingSource = {}) {
      this._queue = [];
      this._waiters = [];
      this._closed = false;
      this._errored = false;
      this._error = null;
      this.locked = false;
      this._source = underlyingSource;
      const controller = {
        enqueue: (chunk) => {
          if (this._closed || this._errored) return;
          if (this._waiters.length > 0) this._waiters.shift().resolve({ value: chunk, done: false });
          else this._queue.push(chunk);
        },
        close: () => {
          if (this._closed) return;
          this._closed = true;
          while (this._waiters.length > 0) this._waiters.shift().resolve({ value: undefined, done: true });
        },
        error: (err) => {
          this._errored = true;
          this._error = err;
          while (this._waiters.length > 0) this._waiters.shift().reject(err);
        },
      };
      this._controller = controller;
      if (typeof underlyingSource.start === 'function') {
        Promise.resolve(underlyingSource.start(controller)).catch((e) => controller.error(e));
      }
    }
    getReader() {
      if (this.locked) throw new TypeError('ReadableStream is locked');
      this.locked = true;
      const stream = this;
      return {
        async read() {
          if (stream._queue.length > 0) return { value: stream._queue.shift(), done: false };
          if (stream._errored) throw stream._error;
          if (stream._closed) return { value: undefined, done: true };
          if (typeof stream._source.pull === 'function') {
            await stream._source.pull(stream._controller);
            if (stream._queue.length > 0) return { value: stream._queue.shift(), done: false };
            if (stream._closed) return { value: undefined, done: true };
          }
          return new Promise((resolve, reject) => stream._waiters.push({ resolve, reject }));
        },
        releaseLock() { stream.locked = false; },
        async cancel(reason) {
          stream._closed = true;
          stream.locked = false;
          if (typeof stream._source.cancel === 'function') await stream._source.cancel(reason);
        },
      };
    }
    async cancel(reason) {
      this._closed = true;
      if (typeof this._source.cancel === 'function') await this._source.cancel(reason);
    }
    async pipeTo(dest) {
      const reader = this.getReader();
      const writer = dest.getWriter();
      try {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) break;
          await writer.write(value);
        }
        await writer.close();
      } catch (e) {
        await writer.abort(e);
        throw e;
      } finally {
        reader.releaseLock();
        writer.releaseLock();
      }
    }
    pipeThrough(transform) {
      this.pipeTo(transform.writable).catch(() => {});
      return transform.readable;
    }
    tee() {
      const reader = this.getReader();
      let c1, c2;
      const pull = async () => {
        const { value, done } = await reader.read();
        if (done) { c1.close(); c2.close(); }
        else { c1.enqueue(value); c2.enqueue(value); }
      };
      return [
        new ReadableStream({ start(c) { c1 = c; }, pull }),
        new ReadableStream({ start(c) { c2 = c; }, pull }),
      ];
    }
    [Symbol.asyncIterator]() {
      const reader = this.getReader();
      return {
        next() {
          return reader.read().then((r) => {
            if (r.done) reader.releaseLock();
            return r;
          });
        },
        return() {
          reader.releaseLock();
          return Promise.resolve({ value: undefined, done: true });
        },
      };
    }
  }

  class WritableStream {
    constructor(underlyingSink = {}) {
      this._sink = underlyingSink;
      this.locked = false;
      if (typeof underlyingSink.start === 'function') underlyingSink.start({});
    }
    getWriter() {
      if (this.locked) throw new TypeError('WritableStream is locked');
      this.locked = true;
      const sink = this._sink;
      const stream = this;
      return {
        ready: Promise.resolve(),
        async write(chunk) { if (typeof sink.write === 'function') await sink.write(chunk); },
        async close() { if (typeof sink.close === 'function') await sink.close(); stream.locked = false; },
        async abort(reason) { if (typeof sink.abort === 'function') await sink.abort(reason); stream.locked = false; },
        releaseLock() { stream.locked = false; },
      };
    }
  }

  function TransformStream(transformer = {}) {
    this.readable = new ReadableStream();
    const rCtrl = this.readable._controller;
    if (typeof transformer.start === 'function') transformer.start(rCtrl);
    this.writable = new WritableStream({
      async write(chunk) {
        if (typeof transformer.transform === 'function') await transformer.transform(chunk, rCtrl);
        else rCtrl.enqueue(chunk);
      },
      async close() {
        if (typeof transformer.flush === 'function') await transformer.flush(rCtrl);
        rCtrl.close();
      },
      abort(reason) { rCtrl.error(reason); },
    });
  }

  class Blob {
    constructor(parts = [], opts = {}) {
      const chunks = [];
      for (const p of parts) {
        if (p instanceof Blob) chunks.push(p._bytes);
        else if (ArrayBuffer.isView(p)) chunks.push(new Uint8Array(p.buffer, p.byteOffset, p.byteLength));
        else if (p instanceof ArrayBuffer) chunks.push(new Uint8Array(p));
        else chunks.push(_enc.encode(String(p)));
      }
      const total = chunks.reduce((s, c) => s + c.length, 0);
      this._bytes = new Uint8Array(total);
      let off = 0;
      for (const c of chunks) { this._bytes.set(c, off); off += c.length; }
      this.type = opts && opts.type ? String(opts.type).toLowerCase() : '';
    }
    get size() { return this._bytes.byteLength; }
    async arrayBuffer() { return this._bytes.slice().buffer; }
    async bytes() { return this._bytes.slice(); }
    async text() { return _dec.decode(this._bytes); }
    slice(start = 0, end = this.size, contentType = '') {
      const s = start < 0 ? Math.max(this.size + start, 0) : Math.min(start, this.size);
      const e = end < 0 ? Math.max(this.size + end, 0) : Math.min(end, this.size);
      return new Blob([this._bytes.subarray(s, Math.max(s, e))], { type: contentType });
    }
    stream() {
      const b = this._bytes;
      return new ReadableStream({
        start(c) { if (b.length > 0) c.enqueue(b); c.close(); },
      });
    }
  }

  class File extends Blob {
    constructor(parts, name, opts = {}) {
      super(parts, opts);
      this.name = String(name);
      this.lastModified = opts && opts.lastModified !== undefined ? Number(opts.lastModified) : Date.now();
    }
  }

  class FormData {
    constructor() { this._entries = []; }
    append(name, value, filename) {
      const v = value instanceof Blob ? (filename !== undefined ? new File([value], filename, { type: value.type }) : value) : String(value);
      this._entries.push([String(name), v]);
    }
    set(name, value, filename) {
      const k = String(name);
      this.delete(k);
      this.append(k, value, filename);
    }
    delete(name) { const k = String(name); this._entries = this._entries.filter(([ek]) => ek !== k); }
    get(name) { const k = String(name); const hit = this._entries.find(([ek]) => ek === k); return hit ? hit[1] : null; }
    getAll(name) { const k = String(name); return this._entries.filter(([ek]) => ek === k).map(([, v]) => v); }
    has(name) { const k = String(name); return this._entries.some(([ek]) => ek === k); }
    entries() { return this._entries[Symbol.iterator](); }
    keys() { return this._entries.map(([k]) => k)[Symbol.iterator](); }
    values() { return this._entries.map(([, v]) => v)[Symbol.iterator](); }
    forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this); }
    [Symbol.iterator]() { return this.entries(); }
  }

  class Headers {
    constructor(init) {
      this._map = new Map();
      this._setCookies = [];
      if (init instanceof Headers) {
        for (const [k, v] of init.entries()) this.append(k, v);
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this.append(k, v);
      } else if (init && typeof init === 'object') {
        for (const [k, v] of Object.entries(init)) this.append(k, v);
      }
    }
    append(name, value) {
      const k = String(name).toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') this._setCookies.push(v);
      const prev = this._map.get(k);
      this._map.set(k, prev !== undefined ? `${prev}, ${v}` : v);
    }
    set(name, value) {
      const k = String(name).toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') this._setCookies = [v];
      this._map.set(k, v);
    }
    get(name) { const v = this._map.get(String(name).toLowerCase()); return v !== undefined ? v : null; }
    getSetCookie() { return this._setCookies.slice(); }
    has(name) { return this._map.has(String(name).toLowerCase()); }
    delete(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') this._setCookies = [];
      this._map.delete(k);
    }
    entries() { return this._map.entries(); }
    keys() { return this._map.keys(); }
    values() { return this._map.values(); }
    forEach(cb, thisArg) { for (const [k, v] of this._map.entries()) cb.call(thisArg, v, k, this); }
    [Symbol.iterator]() { return this.entries(); }
  }

  function bodyToBytes(body) {
    if (body == null) return new Uint8Array(0);
    if (body instanceof Uint8Array) return body;
    if (body instanceof ArrayBuffer) return new Uint8Array(body);
    if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
    if (body instanceof Blob) return body._bytes;
    if (body instanceof URLSearchParams) return _enc.encode(body.toString());
    return _enc.encode(String(body));
  }

  class Request {
    constructor(input, init = {}) {
      if (input instanceof Request) {
        this.url = input.url;
        this.method = (init.method || input.method).toUpperCase();
        this.headers = new Headers(init.headers || input.headers);
        this.signal = init.signal || input.signal;
        this._bodyBytes = init.body !== undefined ? bodyToBytes(init.body) : input._bodyBytes.slice();
      } else {
        this.url = String(input);
        this.method = (init.method || 'GET').toUpperCase();
        this.headers = new Headers(init.headers);
        this.signal = init.signal || null;
        this._bodyBytes = init.body !== undefined ? bodyToBytes(init.body) : new Uint8Array(0);
      }
      this.bodyUsed = false;
    }
    get body() {
      const b = this._bodyBytes;
      return b.length === 0 ? null : new ReadableStream({ start(c) { c.enqueue(b); c.close(); } });
    }
    async arrayBuffer() { this.bodyUsed = true; return this._bodyBytes.slice().buffer; }
    async bytes() { this.bodyUsed = true; return this._bodyBytes.slice(); }
    async text() { this.bodyUsed = true; return _dec.decode(this._bodyBytes); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { this.bodyUsed = true; return new Blob([this._bodyBytes], { type: this.headers.get('content-type') || '' }); }
    clone() { return new Request(this); }
  }

  class Response {
    constructor(body = null, init = {}) {
      this.status = init.status !== undefined ? Number(init.status) : 200;
      this.statusText = init.statusText !== undefined ? String(init.statusText) : '';
      this.headers = new Headers(init.headers);
      this.url = init.url || '';
      this.redirected = !!init.redirected;
      this.type = init.type || 'default';
      this._bodyBytes = bodyToBytes(body);
      this.bodyUsed = false;
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    get body() {
      const b = this._bodyBytes;
      return new ReadableStream({ start(c) { if (b.length > 0) c.enqueue(b); c.close(); } });
    }
    async arrayBuffer() { this.bodyUsed = true; return this._bodyBytes.slice().buffer; }
    async bytes() { this.bodyUsed = true; return this._bodyBytes.slice(); }
    async text() { this.bodyUsed = true; return _dec.decode(this._bodyBytes); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { this.bodyUsed = true; return new Blob([this._bodyBytes], { type: this.headers.get('content-type') || '' }); }
    clone() {
      return new Response(this._bodyBytes.slice(), {
        status: this.status, statusText: this.statusText, headers: this.headers, url: this.url,
      });
    }
    static json(data, init = {}) {
      const h = new Headers(init.headers);
      if (!h.has('content-type')) h.set('content-type', 'application/json');
      return new Response(JSON.stringify(data), Object.assign({}, init, { headers: h }));
    }
    static redirect(url, status = 302) {
      return new Response(null, { status, headers: { location: String(url) } });
    }
    static error() {
      return new Response(null, { status: 0, type: 'error' });
    }
  }

  const streamWebMod = { ReadableStream, WritableStream, TransformStream };

  // ── node:test ────────────────────────────────────────────────────────────
  const testQueue = [];
  let testScheduled = false;
  let testHooks = { before: [], after: [], beforeEach: [], afterEach: [] };

  function scheduleTestRun() {
    if (testScheduled) return;
    testScheduled = true;
    R.timers.enqueueNextTick(async () => {
      let failed = 0;
      for (const h of testHooks.before) await h();
      for (const item of testQueue) {
        if (item.skip) { consoleObj.log(`# SKIP ${item.name}`); continue; }
        try {
          for (const h of testHooks.beforeEach) await h();
          const ctx = { name: item.name, test: testFn };
          await item.fn(ctx);
          for (const h of testHooks.afterEach) await h();
          consoleObj.log(`ok - ${item.name}`);
        } catch (err) {
          failed++;
          consoleObj.error(`not ok - ${item.name}\n  ${err && err.stack ? err.stack : err}`);
        }
      }
      for (const h of testHooks.after) await h();
      if (failed > 0 && (processObj.exitCode === undefined || processObj.exitCode === 0)) {
        processObj.exitCode = 1;
      }
    });
  }

  function testFn(name, opts, fn) {
    if (typeof opts === 'function') { fn = opts; opts = {}; }
    if (typeof name === 'function') { fn = name; name = fn.name || '<anonymous>'; opts = {}; }
    testQueue.push({ name: String(name), fn, skip: !!(opts && opts.skip) });
    scheduleTestRun();
  }
  testFn.skip = (name, fn) => testFn(name, { skip: true }, fn);
  testFn.test = testFn;
  testFn.describe = (name, fn) => { if (typeof fn === 'function') fn(); };
  testFn.it = testFn;
  testFn.before = (fn) => testHooks.before.push(fn);
  testFn.after = (fn) => testHooks.after.push(fn);
  testFn.beforeEach = (fn) => testHooks.beforeEach.push(fn);
  testFn.afterEach = (fn) => testHooks.afterEach.push(fn);
  testFn.mock = {
    fn(impl) {
      const calls = [];
      const wrapped = function (...args) {
        const res = typeof impl === 'function' ? impl.apply(this, args) : undefined;
        calls.push({ arguments: args, result: res, this: this });
        return res;
      };
      wrapped.mock = { calls, callCount: () => calls.length, resetCalls: () => { calls.length = 0; } };
      return wrapped;
    },
  };

  // ── node:crypto + WebCrypto subtle, node:zlib, node:dns, node:net, node:http, fetch ─
  function toU8(v, enc = 'utf8') {
    if (v instanceof Uint8Array) return v;
    if (v instanceof ArrayBuffer) return new Uint8Array(v);
    if (ArrayBuffer.isView(v)) return new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
    return Buffer.from(String(v), enc);
  }

  class Hash {
    constructor(alg) { this._alg = alg; this._chunks = []; }
    update(data, enc) { this._chunks.push(toU8(data, enc || 'utf8')); return this; }
    digest(enc) {
      const all = Buffer.concat(this._chunks);
      const raw = new Buffer(R.crypto.hash(this._alg, all));
      return enc ? raw.toString(enc) : raw;
    }
  }

  class HmacObj {
    constructor(alg, key) { this._alg = alg; this._key = toU8(key); this._chunks = []; }
    update(data, enc) { this._chunks.push(toU8(data, enc || 'utf8')); return this; }
    digest(enc) {
      const all = Buffer.concat(this._chunks);
      const raw = new Buffer(R.crypto.hmac(this._alg, this._key, all));
      return enc ? raw.toString(enc) : raw;
    }
  }

  class StreamCipher {
    constructor(mode, isEncrypt, key, iv) {
      this._mode = mode;
      this._isEnc = isEncrypt;
      this._key = toU8(key);
      this._iv = toU8(iv);
      this._aad = null;
      this._tag = null;
      this._chunks = [];
    }
    setAAD(buf) { this._aad = toU8(buf); return this; }
    setAuthTag(buf) { this._tag = toU8(buf); return this; }
    getAuthTag() { return this._tag || Buffer.alloc(0); }
    update(data, inEnc, outEnc) {
      this._chunks.push(typeof data === 'string' ? Buffer.from(data, inEnc || 'utf8') : toU8(data));
      return outEnc ? '' : Buffer.alloc(0);
    }
    final(outEnc) {
      const all = Buffer.concat(this._chunks);
      let out;
      if (this._mode === 'gcm') {
        if (this._isEnc) {
          const res = new Buffer(R.crypto.aesGcmEncrypt(this._key, this._iv, all, this._aad));
          this._tag = res.subarray(res.length - 16);
          out = res.subarray(0, res.length - 16);
        } else {
          const combined = this._tag ? Buffer.concat([all, this._tag]) : all;
          out = new Buffer(R.crypto.aesGcmDecrypt(this._key, this._iv, combined, this._aad));
        }
      } else if (this._mode === 'chacha') {
        if (this._isEnc) {
          const res = new Buffer(R.crypto.chachaEncrypt(this._key, this._iv, all, this._aad));
          this._tag = res.subarray(res.length - 16);
          out = res.subarray(0, res.length - 16);
        } else {
          const combined = this._tag ? Buffer.concat([all, this._tag]) : all;
          out = new Buffer(R.crypto.chachaDecrypt(this._key, this._iv, combined, this._aad));
        }
      } else if (this._mode === 'ctr') {
        out = new Buffer(R.crypto.aesCtr(this._key, this._iv, all));
      } else if (this._mode === 'cbc') {
        out = new Buffer(this._isEnc ? R.crypto.aesCbcEncrypt(this._key, this._iv, all) : R.crypto.aesCbcDecrypt(this._key, this._iv, all));
      } else {
        throw new Error(`Unsupported cipher mode: ${this._mode}`);
      }
      return outEnc ? out.toString(outEnc) : out;
    }
  }

  function randomUUID() {
    const b = R.crypto.randomBytes(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = new Buffer(b).toString('hex');
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  }

  const subtleCrypto = {
    async digest(algorithm, data) {
      const alg = typeof algorithm === 'string' ? algorithm : algorithm.name;
      const bytes = R.crypto.hash(alg, toU8(data));
      return bytes.slice().buffer;
    },
    async generateKey(algorithm, extractable, keyUsages) {
      const name = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      if (name === 'AES-GCM' || name === 'AES-CBC' || name === 'AES-CTR') {
        const bits = (algorithm && algorithm.length) || 256;
        return { type: 'secret', extractable: !!extractable, algorithm: { name, length: bits }, usages: keyUsages || [], _raw: R.crypto.randomBytes(bits >> 3) };
      }
      if (name === 'HMAC') {
        const bits = (algorithm && algorithm.length) || 256;
        return { type: 'secret', extractable: !!extractable, algorithm, usages: keyUsages || [], _raw: R.crypto.randomBytes(bits >> 3) };
      }
      if (name === 'ED25519') {
        const kp = R.crypto.ed25519Keypair();
        return {
          publicKey: { type: 'public', extractable: true, algorithm: { name: 'Ed25519' }, usages: ['verify'], _raw: new Uint8Array(kp.publicKey) },
          privateKey: { type: 'private', extractable: !!extractable, algorithm: { name: 'Ed25519' }, usages: ['sign'], _raw: new Uint8Array(kp.privateKey) },
        };
      }
      throw new Error(`Unsupported generateKey algorithm: ${name}`);
    },
    async exportKey(format, key) {
      if (!key || !key.extractable) throw new Error('Key is not extractable');
      if (format === 'raw') return key._raw.slice().buffer;
      if (format === 'jwk') {
        return { kty: 'oct', k: new Buffer(key._raw).toString('base64url'), ext: true };
      }
      throw new Error(`Unsupported exportKey format: ${format}`);
    },
    async importKey(format, keyData, algorithm, extractable, keyUsages) {
      if (format === 'raw') {
        const name = (typeof algorithm === 'string' ? algorithm : (algorithm && algorithm.name) || '').toUpperCase();
        const type = name === 'ED25519' ? ((keyUsages || []).includes('sign') ? 'private' : 'public') : 'secret';
        return { type, extractable: !!extractable, algorithm, usages: keyUsages || [], _raw: toU8(keyData) };
      }
      throw new Error(`Unsupported key format: ${format}`);
    },
    async deriveBits(algorithm, baseKey, length) {
      const name = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      const byteLen = Math.ceil((length || 256) / 8);
      if (name === 'PBKDF2') {
        const hash = typeof algorithm.hash === 'string' ? algorithm.hash : (algorithm.hash && algorithm.hash.name) || 'SHA-256';
        return R.crypto.pbkdf2(baseKey._raw, toU8(algorithm.salt), algorithm.iterations | 0, byteLen, hash.toLowerCase().replace('-', '')).slice().buffer;
      }
      if (name === 'HKDF') {
        const hash = typeof algorithm.hash === 'string' ? algorithm.hash : (algorithm.hash && algorithm.hash.name) || 'SHA-256';
        return R.crypto.hkdf(hash.toLowerCase().replace('-', ''), baseKey._raw, toU8(algorithm.salt || new Uint8Array(0)), toU8(algorithm.info || new Uint8Array(0)), byteLen).slice().buffer;
      }
      throw new Error(`Unsupported deriveBits algorithm: ${name}`);
    },
    async deriveKey(algorithm, baseKey, derivedKeyType, extractable, keyUsages) {
      const bits = (derivedKeyType && derivedKeyType.length) || 256;
      const raw = await subtleCrypto.deriveBits(algorithm, baseKey, bits);
      return subtleCrypto.importKey('raw', raw, derivedKeyType, extractable, keyUsages);
    },
    async sign(algorithm, key, data) {
      const algName = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      if (algName === 'HMAC') {
        const hash = key.algorithm && key.algorithm.hash ? (typeof key.algorithm.hash === 'string' ? key.algorithm.hash : key.algorithm.hash.name) : 'SHA-256';
        return R.crypto.hmac(hash, key._raw, toU8(data)).slice().buffer;
      }
      if (algName === 'ED25519') {
        return R.crypto.ed25519Sign(key._raw, toU8(data)).slice().buffer;
      }
      throw new Error(`Unsupported sign algorithm: ${algName}`);
    },
    async verify(algorithm, key, signature, data) {
      const algName = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      if (algName === 'ED25519') {
        return R.crypto.ed25519Verify(key._raw, toU8(data), toU8(signature));
      }
      const expected = new Uint8Array(await subtleCrypto.sign(algorithm, key, data));
      const actual = toU8(signature);
      if (expected.length !== actual.length) return false;
      return R.crypto.timingSafeEqual(expected, actual);
    },
    async encrypt(algorithm, key, data) {
      const name = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      if (name === 'AES-GCM') {
        return R.crypto.aesGcmEncrypt(key._raw, toU8(algorithm.iv), toU8(data), algorithm.additionalData ? toU8(algorithm.additionalData) : null).slice().buffer;
      }
      if (name === 'AES-CBC') {
        return R.crypto.aesCbcEncrypt(key._raw, toU8(algorithm.iv), toU8(data)).slice().buffer;
      }
      if (name === 'AES-CTR') {
        return R.crypto.aesCtr(key._raw, toU8(algorithm.counter), toU8(data)).slice().buffer;
      }
      throw new Error(`Unsupported encrypt algorithm: ${name}`);
    },
    async decrypt(algorithm, key, data) {
      const name = (typeof algorithm === 'string' ? algorithm : algorithm.name).toUpperCase();
      if (name === 'AES-GCM') {
        return R.crypto.aesGcmDecrypt(key._raw, toU8(algorithm.iv), toU8(data), algorithm.additionalData ? toU8(algorithm.additionalData) : null).slice().buffer;
      }
      if (name === 'AES-CBC') {
        return R.crypto.aesCbcDecrypt(key._raw, toU8(algorithm.iv), toU8(data)).slice().buffer;
      }
      if (name === 'AES-CTR') {
        return R.crypto.aesCtr(key._raw, toU8(algorithm.counter), toU8(data)).slice().buffer;
      }
      throw new Error(`Unsupported decrypt algorithm: ${name}`);
    },
  };

  const cryptoMod = {
    randomBytes(size, cb) {
      const b = new Buffer(R.crypto.randomBytes(size | 0));
      if (typeof cb === 'function') { R.timers.enqueueNextTick(() => cb(null, b)); return; }
      return b;
    },
    randomFillSync(buf, offset = 0, size) {
      const view = new Uint8Array(buf.buffer, buf.byteOffset + offset, size !== undefined ? size : buf.byteLength - offset);
      view.set(R.crypto.randomBytes(view.length));
      return buf;
    },
    getRandomValues(typedArray) {
      const view = new Uint8Array(typedArray.buffer, typedArray.byteOffset, typedArray.byteLength);
      view.set(R.crypto.randomBytes(view.length));
      return typedArray;
    },
    randomUUID,
    randomInt(min, max) {
      if (max === undefined) { max = min; min = 0; }
      min = Math.floor(Number(min));
      max = Math.floor(Number(max));
      const range = max - min;
      if (!(range > 0) || range > 281474976710655) {
        throw new RangeError('The value of "max - min" is out of range');
      }
      const MAX_RAND = 281474976710656; // 2^48
      const limit = MAX_RAND - (MAX_RAND % range);
      while (true) {
        const b = R.crypto.randomBytes(6);
        const v = ((((b[0] * 256 + b[1]) * 256 + b[2]) * 256 + b[3]) * 256 + b[4]) * 256 + b[5];
        if (v < limit) return min + (v % range);
      }
    },
    timingSafeEqual(a, b) { return R.crypto.timingSafeEqual(toU8(a), toU8(b)); },
    createHash(alg) { return new Hash(alg); },
    createHmac(alg, key) { return new HmacObj(alg, key); },
    pbkdf2Sync(password, salt, iterations, keylen, digest = 'sha256') {
      return new Buffer(R.crypto.pbkdf2(toU8(password), toU8(salt), iterations | 0, keylen | 0, digest));
    },
    pbkdf2(password, salt, iterations, keylen, digest, cb) {
      if (typeof digest === 'function') { cb = digest; digest = 'sha256'; }
      R.timers.enqueueNextTick(() => {
        try { cb(null, cryptoMod.pbkdf2Sync(password, salt, iterations, keylen, digest)); }
        catch (e) { cb(e); }
      });
    },
    hkdfSync(digest, ikm, salt, info, keylen) {
      return new Buffer(R.crypto.hkdf(String(digest), toU8(ikm), toU8(salt), toU8(info), keylen | 0)).buffer;
    },
    hkdf(digest, ikm, salt, info, keylen, cb) {
      R.timers.enqueueNextTick(() => {
        try { cb(null, cryptoMod.hkdfSync(digest, ikm, salt, info, keylen)); }
        catch (e) { cb(e); }
      });
    },
    generateKeyPairSync(type) {
      if (String(type).toLowerCase() === 'ed25519') {
        const kp = R.crypto.ed25519Keypair();
        return { publicKey: new Buffer(kp.publicKey), privateKey: new Buffer(kp.privateKey) };
      }
      throw new Error(`Unsupported keypair type: ${type}`);
    },
    sign(_alg, data, key) {
      const k = key && key._raw ? key._raw : toU8(key);
      return new Buffer(R.crypto.ed25519Sign(k, toU8(data)));
    },
    verify(_alg, data, key, sig) {
      const k = key && key._raw ? key._raw : toU8(key);
      return R.crypto.ed25519Verify(k, toU8(data), toU8(sig));
    },
    createCipheriv(alg, key, iv) {
      const a = String(alg).toLowerCase();
      if (a === 'aes-128-gcm' || a === 'aes-256-gcm') return new StreamCipher('gcm', true, key, iv);
      if (a === 'aes-128-cbc' || a === 'aes-256-cbc') return new StreamCipher('cbc', true, key, iv);
      if (a === 'aes-128-ctr' || a === 'aes-256-ctr') return new StreamCipher('ctr', true, key, iv);
      if (a === 'chacha20-poly1305') return new StreamCipher('chacha', true, key, iv);
      throw new Error(`Unsupported cipher algorithm: ${alg}`);
    },
    createDecipheriv(alg, key, iv) {
      const a = String(alg).toLowerCase();
      if (a === 'aes-128-gcm' || a === 'aes-256-gcm') return new StreamCipher('gcm', false, key, iv);
      if (a === 'aes-128-cbc' || a === 'aes-256-cbc') return new StreamCipher('cbc', false, key, iv);
      if (a === 'aes-128-ctr' || a === 'aes-256-ctr') return new StreamCipher('ctr', false, key, iv);
      if (a === 'chacha20-poly1305') return new StreamCipher('chacha', false, key, iv);
      throw new Error(`Unsupported decipher algorithm: ${alg}`);
    },
    subtle: subtleCrypto,
    webcrypto: { subtle: subtleCrypto, getRandomValues: (t) => cryptoMod.getRandomValues(t), randomUUID },
  };

  function makeZlibStream(fn) {
    const chunks = [];
    return new Transform({
      transform(chunk, _enc, cb) { chunks.push(toU8(chunk)); cb(); },
      flush(cb) {
        try { cb(null, new Buffer(fn(Buffer.concat(chunks)))); }
        catch (e) { cb(e); }
      },
    });
  }

  function wrapZlibAsync(fn) {
    return (buf, opts, cb) => {
      if (typeof opts === 'function') cb = opts;
      R.timers.enqueueNextTick(() => {
        try { cb(null, new Buffer(fn(toU8(buf)))); }
        catch (e) { cb(e); }
      });
    };
  }

  const zlibMod = {
    gzipSync: (b) => new Buffer(R.zlib.gzip(toU8(b))),
    gunzipSync: (b) => new Buffer(R.zlib.gunzip(toU8(b))),
    deflateSync: (b) => new Buffer(R.zlib.deflate(toU8(b))),
    inflateSync: (b) => new Buffer(R.zlib.inflate(toU8(b))),
    deflateRawSync: (b) => new Buffer(R.zlib.deflateRaw(toU8(b))),
    inflateRawSync: (b) => new Buffer(R.zlib.inflateRaw(toU8(b))),
    gzip: wrapZlibAsync(R.zlib.gzip),
    gunzip: wrapZlibAsync(R.zlib.gunzip),
    deflate: wrapZlibAsync(R.zlib.deflate),
    inflate: wrapZlibAsync(R.zlib.inflate),
    deflateRaw: wrapZlibAsync(R.zlib.deflateRaw),
    inflateRaw: wrapZlibAsync(R.zlib.inflateRaw),
    createGzip: () => makeZlibStream(R.zlib.gzip),
    createGunzip: () => makeZlibStream(R.zlib.gunzip),
    createDeflate: () => makeZlibStream(R.zlib.deflate),
    createInflate: () => makeZlibStream(R.zlib.inflate),
    createDeflateRaw: () => makeZlibStream(R.zlib.deflateRaw),
    createInflateRaw: () => makeZlibStream(R.zlib.inflateRaw),
  };

  const dnsPromises = {
    async lookup(hostname, opts) {
      const addrs = await R.net.lookup(String(hostname));
      if (!addrs || addrs.length === 0) {
        const e = new Error(`getaddrinfo ENOTFOUND ${hostname}`);
        e.code = 'ENOTFOUND';
        throw e;
      }
      if (opts && opts.all) return addrs.map((a) => ({ address: a, family: a.includes(':') ? 6 : 4 }));
      const first = addrs[0];
      return { address: first, family: first.includes(':') ? 6 : 4 };
    },
    async resolve4(hostname) {
      const addrs = await R.net.lookup(String(hostname));
      const v4 = (addrs || []).filter((a) => !a.includes(':'));
      if (v4.length === 0) { const e = new Error(`queryA ENOTFOUND ${hostname}`); e.code = 'ENOTFOUND'; throw e; }
      return v4;
    },
    async resolve6(hostname) {
      const addrs = await R.net.lookup(String(hostname));
      const v6 = (addrs || []).filter((a) => a.includes(':'));
      if (v6.length === 0) { const e = new Error(`queryAaaa ENOTFOUND ${hostname}`); e.code = 'ENOTFOUND'; throw e; }
      return v6;
    },
    async resolve(hostname, rrtype = 'A') {
      const t = String(rrtype).toUpperCase();
      if (t === 'A') return dnsPromises.resolve4(hostname);
      if (t === 'AAAA') return dnsPromises.resolve6(hostname);
      const e = new Error(`DNS record type '${t}' is not supported by PAL net_lookup`);
      e.code = 'ENOSYS';
      throw e;
    },
  };
  class DnsResolver {
    resolve(h, rrtype, cb) {
      if (typeof rrtype === 'function') { cb = rrtype; rrtype = 'A'; }
      dnsPromises.resolve(h, rrtype).then((r) => cb(null, r), (e) => cb(e));
    }
    resolve4(h, cb) { dnsPromises.resolve4(h).then((r) => cb(null, r), (e) => cb(e)); }
    resolve6(h, cb) { dnsPromises.resolve6(h).then((r) => cb(null, r), (e) => cb(e)); }
  }
  const dnsMod = {
    promises: dnsPromises,
    Resolver: DnsResolver,
    lookup(hostname, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = {}; }
      dnsPromises.lookup(hostname, opts).then(
        (res) => Array.isArray(res) ? cb(null, res) : cb(null, res.address, res.family),
        (err) => cb(err)
      );
    },
    resolve(hostname, rrtype, cb) {
      if (typeof rrtype === 'function') { cb = rrtype; rrtype = 'A'; }
      dnsPromises.resolve(hostname, rrtype).then((r) => cb(null, r), (e) => cb(e));
    },
    resolve4(hostname, cb) { dnsPromises.resolve4(hostname).then((r) => cb(null, r), (e) => cb(e)); },
    resolve6(hostname, cb) { dnsPromises.resolve6(hostname).then((r) => cb(null, r), (e) => cb(e)); },
  };

  function isIPv4(s) {
    if (typeof s !== 'string') return false;
    const parts = s.split('.');
    return parts.length === 4 && parts.every((p) => /^\d+$/.test(p) && Number(p) >= 0 && Number(p) <= 255);
  }
  function isIPv6(s) { return typeof s === 'string' && s.includes(':') && /^[0-9a-fA-F:.]+$/.test(s); }
  function isIP(s) { return isIPv4(s) ? 4 : (isIPv6(s) ? 6 : 0); }

  class Socket extends Duplex {
    constructor(opts = {}) {
      super(opts);
      this._sockId = opts._sockId || null;
      this._closed = false;
      this._timeoutMs = 0;
      this._timeoutHandle = null;
      this.connecting = false;
      this.remoteAddress = undefined;
      this.remotePort = undefined;
      if (this._sockId !== null) this._startReadLoop();
    }
    _resetTimeout() {
      if (this._timeoutHandle) { clearTimerFn(this._timeoutHandle); this._timeoutHandle = null; }
      if (this._timeoutMs > 0 && !this._closed && !this.destroyed) {
        this._timeoutHandle = setTimeoutFn(() => { this.emit('timeout'); }, this._timeoutMs);
        this._timeoutHandle.unref();
      }
    }
    connect(port, host, cb) {
      if (typeof port === 'object') { cb = host; host = port.host || '127.0.0.1'; port = port.port; }
      else if (typeof host === 'function') { cb = host; host = '127.0.0.1'; }
      host = host || '127.0.0.1';
      if (typeof cb === 'function') this.once('connect', cb);
      this.connecting = true;
      this.remoteAddress = host;
      this.remotePort = Number(port);
      R.net.connect(String(host), Number(port)).then((id) => {
        this._sockId = id;
        this.connecting = false;
        this.emit('connect');
        this._startReadLoop();
      }, (e) => {
        this.connecting = false;
        this.destroy(e);
      });
      return this;
    }
    _startReadLoop() {
      if (this._reading || this._closed || this.destroyed || this._idle || this._sockId === null) return;
      this._reading = true;
      const pump = async () => {
        while (!this._closed && !this.destroyed && !this._idle && this._sockId !== null) {
          try {
            const bytes = await R.net.read(this._sockId, 16384);
            if (!bytes || bytes.length === 0) {
              // Peer half-closed (EOF): end the readable side, but keep the
              // write side open until end()/destroy() so HTTP servers can reply.
              this.push(null);
              break;
            }
            this._gotData = true;
            this.push(new Buffer(bytes));
          } catch (e) {
            if (this._closed || this.destroyed) break;
            if (this._gotData) {
              this.push(null);
            } else {
              this.destroy(e);
            }
            break;
          }
        }
        this._reading = false;
      };
      pump();
    }
    _write(chunk, encoding, cb) {
      const data = chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), encoding || 'utf8');
      const doWrite = () => {
        if (this._sockId === null) { cb(new Error('Socket is not connected')); return; }
        R.net.write(this._sockId, data).then(() => cb(), (e) => cb(e));
      };
      if (this.connecting) this.once('connect', doWrite);
      else doWrite();
    }
    _final(cb) {
      this._closeSock();
      cb();
    }
    _closeSock() {
      if (this._closed) return;
      this._closed = true;
      if (this._timeoutHandle) { clearTimerFn(this._timeoutHandle); this._timeoutHandle = null; }
      if (this._sockId !== null) {
        const id = this._sockId;
        this._sockId = null;
        try { R.net.close(id); } catch (_) {}
      }
      this.emit('close');
    }
    destroy(err) {
      this._closeSock();
      return super.destroy(err);
    }
    setNoDelay() { return this; }
    setKeepAlive() { return this; }
    setTimeout(ms, cb) {
      if (typeof cb === 'function') this.once('timeout', cb);
      this._timeoutMs = Number(ms) || 0;
      this._resetTimeout();
      return this;
    }
    ref() { return this; }
    unref() { return this; }
  }

  class NetServer extends EventEmitter {
    constructor(opts, listener) {
      super();
      if (typeof opts === 'function') listener = opts;
      if (typeof listener === 'function') this.on('connection', listener);
      this._sockId = null;
      this._addr = null;
      this.listening = false;
    }
    address() { return this._addr; }
    listen(port, host, cb) {
      if (typeof port === 'object') { cb = host; host = port.host || '127.0.0.1'; port = port.port || 0; }
      else if (typeof host === 'function') { cb = host; host = '127.0.0.1'; }
      host = host || '127.0.0.1';
      if (typeof cb === 'function') this.once('listening', cb);
      R.net.listen(String(host), Number(port)).then((id) => {
        this._sockId = id;
        const boundPort = (R.net.port && R.net.port(id)) || Number(port);
        this._addr = { address: host, family: host.includes(':') ? 'IPv6' : 'IPv4', port: boundPort };
        this.listening = true;
        this.emit('listening');
        const acceptLoop = async () => {
          while (this.listening && this._sockId !== null) {
            try {
              const cid = await R.net.accept(this._sockId);
              if (!this.listening) { try { R.net.close(cid); } catch (_) {} break; }
              const sock = new Socket({ _sockId: cid });
              this.emit('connection', sock);
            } catch (e) {
              if (this.listening) this.emit('error', e);
              break;
            }
          }
        };
        acceptLoop();
      }, (e) => this.emit('error', e));
      return this;
    }
    close(cb) {
      this.listening = false;
      if (this._sockId !== null) {
        const id = this._sockId;
        this._sockId = null;
        try { R.net.close(id); } catch (_) {}
      }
      this.emit('close');
      if (typeof cb === 'function') R.timers.enqueueNextTick(cb);
      return this;
    }
    ref() { return this; }
    unref() { return this; }
  }

  const netMod = {
    Socket,
    Server: NetServer,
    createServer: (opts, cb) => new NetServer(opts, cb),
    createConnection: (port, host, cb) => new Socket().connect(port, host, cb),
    connect: (port, host, cb) => new Socket().connect(port, host, cb),
    isIP,
    isIPv4,
    isIPv6,
  };

  // ── node:http & global fetch() ───────────────────────────────────────────
  const HTTP_STATUS_CODES = {
    100: 'Continue', 101: 'Switching Protocols', 102: 'Processing', 103: 'Early Hints',
    200: 'OK', 201: 'Created', 202: 'Accepted', 203: 'Non-Authoritative Information',
    204: 'No Content', 205: 'Reset Content', 206: 'Partial Content', 207: 'Multi-Status',
    300: 'Multiple Choices', 301: 'Moved Permanently', 302: 'Found', 303: 'See Other',
    304: 'Not Modified', 307: 'Temporary Redirect', 308: 'Permanent Redirect',
    400: 'Bad Request', 401: 'Unauthorized', 402: 'Payment Required', 403: 'Forbidden',
    404: 'Not Found', 405: 'Method Not Allowed', 406: 'Not Acceptable', 407: 'Proxy Authentication Required',
    408: 'Request Timeout', 409: 'Conflict', 410: 'Gone', 411: 'Length Required',
    412: 'Precondition Failed', 413: 'Payload Too Large', 414: 'URI Too Long',
    415: 'Unsupported Media Type', 416: 'Range Not Satisfiable', 417: 'Expectation Failed',
    418: "I'm a Teapot", 422: 'Unprocessable Entity', 426: 'Upgrade Required',
    429: 'Too Many Requests', 431: 'Request Header Fields Too Large', 451: 'Unavailable For Legal Reasons',
    500: 'Internal Server Error', 501: 'Not Implemented', 502: 'Bad Gateway',
    503: 'Service Unavailable', 504: 'Gateway Timeout', 505: 'HTTP Version Not Supported',
  };

  function parseHttpHeaders(headerBlock) {
    const lines = headerBlock.split('\r\n');
    const first = lines[0] || '';
    const headers = Object.create(null);
    for (let i = 1; i < lines.length; i++) {
      const idx = lines[i].indexOf(':');
      if (idx > 0) {
        const k = lines[i].slice(0, idx).trim().toLowerCase();
        const v = lines[i].slice(idx + 1).trim();
        if (headers[k] !== undefined) headers[k] = `${headers[k]}, ${v}`;
        else headers[k] = v;
      }
    }
    return { first, headers };
  }

  function decodeChunkedBody(buf) {
    const parts = [];
    let pos = 0;
    while (pos < buf.length) {
      const crlf = buf.indexOf('\r\n', pos);
      if (crlf < 0) break;
      const size = parseInt(buf.subarray(pos, crlf).toString('ascii').split(';')[0].trim(), 16);
      if (Number.isNaN(size) || size === 0) break;
      const start = crlf + 2;
      parts.push(buf.subarray(start, start + size));
      pos = start + size + 2;
    }
    return Buffer.concat(parts);
  }

  class IncomingMessage extends Readable {
    constructor(socket) {
      super();
      this.socket = socket;
      this.httpVersion = '1.1';
      this.headers = Object.create(null);
      this.method = undefined;
      this.url = undefined;
      this.statusCode = undefined;
      this.statusMessage = undefined;
    }
  }

  class ServerResponse extends Writable {
    constructor(socket) {
      super();
      this.socket = socket;
      this.statusCode = 200;
      this.statusMessage = '';
      this.headersSent = false;
      this._headers = Object.create(null);
      this._bodyChunks = [];
    }
    setHeader(name, val) { this._headers[String(name).toLowerCase()] = String(val); return this; }
    getHeader(name) { return this._headers[String(name).toLowerCase()]; }
    removeHeader(name) { delete this._headers[String(name).toLowerCase()]; }
    writeHead(code, statusMsg, headers) {
      if (typeof statusMsg === 'object') { headers = statusMsg; statusMsg = ''; }
      this.statusCode = code;
      if (statusMsg) this.statusMessage = statusMsg;
      if (headers) { for (const [k, v] of Object.entries(headers)) this.setHeader(k, v); }
      return this;
    }
    _write(chunk, enc, cb) {
      this._bodyChunks.push(chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), enc || 'utf8'));
      cb();
    }
    _final(cb) {
      const body = Buffer.concat(this._bodyChunks);
      if (!this._headers['content-length']) this._headers['content-length'] = String(body.length);
      if (!this._headers['connection']) this._headers['connection'] = 'close';
      const msg = this.statusMessage || HTTP_STATUS_CODES[this.statusCode] || 'OK';
      let head = `HTTP/1.1 ${this.statusCode} ${msg}\r\n`;
      for (const [k, v] of Object.entries(this._headers)) head += `${k}: ${v}\r\n`;
      head += '\r\n';
      this.headersSent = true;
      const wire = Buffer.concat([Buffer.from(head, 'utf8'), body]);
      this.socket.write(wire, () => {
        this.socket.end();
        cb();
      });
    }
  }

  // ── node:tls, HTTP CONNECT proxy, node:https & upgraded fetch ───────────
  class TLSSocket extends Transform {
    constructor(tlsId, opts = {}) {
      super();
      this._tlsId = tlsId || 0;
      this._reading = false;
      this.authorized = true;
      this.encrypted = true;
      this.remoteAddress = opts.host || '127.0.0.1';
      this.remotePort = opts.port || 443;
      if (this._tlsId) this._startReadLoop();
    }
    _attach(tlsId) {
      this._tlsId = tlsId;
      this.emit('connect');
      this.emit('secureConnect');
      this._startReadLoop();
    }
    _startReadLoop() {
      if (this._reading || !this._tlsId || this.destroyed || this._idle) return;
      this._reading = true;
      const step = () => {
        if (!this._tlsId || this.destroyed || this._idle) { this._reading = false; return; }
        R.tls.read(this._tlsId, 16384).then((bytes) => {
          if (!bytes || bytes.length === 0) {
            this._reading = false;
            this.push(null);
            return;
          }
          this.push(new Buffer(bytes));
          if (!this._idle && !this.destroyed && this._tlsId) step();
          else this._reading = false;
        }, (e) => {
          this._reading = false;
          this._closeSock();
          this.emit('error', e);
        });
      };
      step();
    }
    _write(chunk, enc, cb) {
      if (!this._tlsId) { cb(new Error('TLS socket not connected')); return; }
      const buf = chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), enc || 'utf8');
      R.tls.write(this._tlsId, buf).then(() => cb(), (e) => cb(e));
    }
    _final(cb) { this._closeSock(); cb(); }
    _closeSock() {
      if (this._tlsId) {
        const id = this._tlsId;
        this._tlsId = 0;
        R.tls.close(id);
        this.emit('close', false);
      }
    }
    destroy(err) {
      this._closeSock();
      return super.destroy(err);
    }
  }

  function tlsConnect(portOrOpts, hostOrCb, optsOrCb, cb) {
    let opts = {};
    if (typeof portOrOpts === 'object' && portOrOpts !== null) {
      opts = Object.assign({}, portOrOpts);
      if (typeof hostOrCb === 'function') cb = hostOrCb;
    } else {
      opts.port = Number(portOrOpts) || 443;
      if (typeof hostOrCb === 'string') {
        opts.host = hostOrCb;
        if (typeof optsOrCb === 'function') cb = optsOrCb;
        else if (optsOrCb && typeof optsOrCb === 'object') Object.assign(opts, optsOrCb);
      } else if (typeof hostOrCb === 'function') {
        cb = hostOrCb;
      } else if (hostOrCb && typeof hostOrCb === 'object') {
        Object.assign(opts, hostOrCb);
        if (typeof optsOrCb === 'function') cb = optsOrCb;
      }
    }
    const host = opts.host || opts.hostname || '127.0.0.1';
    const port = Number(opts.port) || 443;
    const servername = opts.servername || host;
    const rejectUnauthorized = opts.rejectUnauthorized !== false;
    const sock = new TLSSocket(0, { host, port });
    if (typeof cb === 'function') sock.once('secureConnect', cb);
    const p = opts.socket && opts.socket._sockId
      ? R.tls.upgrade(opts.socket._sockId, servername, rejectUnauthorized)
      : R.tls.connect(host, port, servername, rejectUnauthorized);
    if (opts.socket && opts.socket._sockId) {
      opts.socket._sockId = 0;
      opts.socket._reading = false;
    }
    p.then((tlsId) => sock._attach(tlsId), (e) => sock.emit('error', e));
    return sock;
  }

  const tlsMod = {
    TLSSocket,
    connect: tlsConnect,
    createSecureContext() { return {}; },
  };

  function shouldBypassProxy(hostname) {
    const h = String(hostname || '').toLowerCase();
    if (!h) return true;
    const raw = R.process.env.NO_PROXY || R.process.env.no_proxy || '';
    if (!raw) return false;
    const entries = raw.split(',');
    for (let i = 0; i < entries.length; i++) {
      let item = entries[i].trim().toLowerCase();
      if (!item) continue;
      if (item === '*') return true;
      const colon = item.lastIndexOf(':');
      if (colon > 0 && !item.includes(']')) item = item.slice(0, colon);
      if (item.startsWith('.')) {
        if (h === item.slice(1) || h.endsWith(item)) return true;
      } else if (h === item || h.endsWith('.' + item)) {
        return true;
      }
    }
    return false;
  }

  function resolveProxyForUrl(protocol, hostname) {
    if (shouldBypassProxy(hostname)) return null;
    const raw = protocol === 'https:'
      ? (R.process.env.HTTPS_PROXY || R.process.env.https_proxy || R.process.env.HTTP_PROXY || R.process.env.http_proxy || '')
      : (R.process.env.HTTP_PROXY || R.process.env.http_proxy || '');
    if (!raw) return null;
    try {
      const pu = new URL(raw.includes('://') ? raw : 'http://' + raw);
      const auth = pu.username
        ? Buffer.from(`${decodeURIComponent(pu.username)}:${decodeURIComponent(pu.password || '')}`).toString('base64')
        : '';
      return {
        host: pu.hostname,
        port: Number(pu.port) || (pu.protocol === 'https:' ? 443 : 80),
        auth,
      };
    } catch (_) {
      return null;
    }
  }

  async function openConnectTunnel(proxy, targetHost, targetPort) {
    const sockId = await R.net.connect(proxy.host, proxy.port);
    try {
      let req = `CONNECT ${targetHost}:${targetPort} HTTP/1.1\r\nHost: ${targetHost}:${targetPort}\r\n`;
      if (proxy.auth) req += `Proxy-Authorization: Basic ${proxy.auth}\r\n`;
      req += '\r\n';
      await R.net.write(sockId, Buffer.from(req, 'utf8'));
      const chunks = [];
      let total = 0;
      for (;;) {
        const bytes = await R.net.read(sockId, 4096);
        if (!bytes || bytes.length === 0) {
          throw new Error(`Proxy CONNECT to ${targetHost}:${targetPort} closed prematurely`);
        }
        chunks.push(new Buffer(bytes));
        total += bytes.length;
        const all = Buffer.concat(chunks);
        const sep = all.indexOf('\r\n\r\n');
        if (sep >= 0) {
          const headStr = all.subarray(0, sep).toString('utf8');
          const firstLine = headStr.split('\r\n')[0] || '';
          const m = /^HTTP\/\d\.\d\s+(\d+)/.exec(firstLine);
          if (!m || Number(m[1]) !== 200) {
            throw new Error(`Proxy CONNECT failed: ${firstLine}`);
          }
          return sockId;
        }
        if (total > 65536) throw new Error('Proxy CONNECT response header too large');
      }
    } catch (e) {
      R.net.close(sockId);
      throw e;
    }
  }

  class HttpAgent {
    constructor(opts = {}) {
      this.options = opts;
      this.keepAlive = opts.keepAlive !== false;
      this.keepAliveMsecs = Number(opts.keepAliveMsecs) || 15000;
      this.maxFreeSockets = Number(opts.maxFreeSockets) || 12;
      this._free = new Map();
    }
    _evict(key, entry) {
      const list = this._free.get(key);
      if (list) {
        const idx = list.indexOf(entry);
        if (idx >= 0) list.splice(idx, 1);
        if (list.length === 0) this._free.delete(key);
      }
      if (entry.timer) { clearTimerFn(entry.timer); entry.timer = null; }
      entry.sock.off('close', entry.onDead);
      entry.sock.off('error', entry.onDead);
      entry.sock.off('end', entry.onDead);
    }
    acquire(key) {
      if (!this.keepAlive) return null;
      const list = this._free.get(key);
      while (list && list.length > 0) {
        const entry = list.pop();
        if (list.length === 0) this._free.delete(key);
        if (entry.timer) { clearTimerFn(entry.timer); entry.timer = null; }
        entry.sock.off('close', entry.onDead);
        entry.sock.off('error', entry.onDead);
        entry.sock.off('end', entry.onDead);
        const s = entry.sock;
        if (!s.destroyed && !s._closed && (s._tlsId || s._sockId !== null)) {
          s._idle = false;
          return s;
        }
      }
      return null;
    }
    release(key, sock) {
      if (!this.keepAlive || sock.destroyed || sock._closed || (!sock._tlsId && sock._sockId === null)) {
        sock._closeSock();
        return;
      }
      let list = this._free.get(key);
      if (!list) { list = []; this._free.set(key, list); }
      while (list.length >= this.maxFreeSockets) {
        const oldest = list.shift();
        if (oldest.timer) clearTimerFn(oldest.timer);
        oldest.sock.off('close', oldest.onDead);
        oldest.sock.off('error', oldest.onDead);
        oldest.sock.off('end', oldest.onDead);
        oldest.sock._closeSock();
      }
      sock._idle = true;
      const entry = { sock, timer: null, onDead: null };
      entry.onDead = () => { this._evict(key, entry); };
      sock.on('close', entry.onDead);
      sock.on('error', entry.onDead);
      sock.on('end', entry.onDead);
      entry.timer = setTimeoutFn(() => {
        this._evict(key, entry);
        sock._closeSock();
      }, this.keepAliveMsecs);
      if (entry.timer && typeof entry.timer.unref === 'function') entry.timer.unref();
      list.push(entry);
    }
    destroy() {
      for (const [key, list] of Array.from(this._free.entries())) {
        for (const entry of list.slice()) {
          this._evict(key, entry);
          entry.sock._closeSock();
        }
      }
      this._free.clear();
    }
  }

  class ClientRequest extends Writable {
    constructor(opts, cb) {
      super();
      this._opts = opts;
      this._headers = Object.create(null);
      if (opts.headers) { for (const [k, v] of Object.entries(opts.headers)) this._headers[k.toLowerCase()] = String(v); }
      this._bodyChunks = [];
      if (typeof cb === 'function') this.once('response', cb);
    }
    setHeader(k, v) { this._headers[String(k).toLowerCase()] = String(v); }
    _write(chunk, enc, cb) {
      this._bodyChunks.push(chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), enc || 'utf8'));
      cb();
    }
    _final(cb) {
      const body = Buffer.concat(this._bodyChunks);
      const isHttps = this._opts.protocol === 'https:' || this._opts._tls === true;
      const defaultPort = isHttps ? 443 : 80;
      const host = this._opts.hostname || this._opts.host || '127.0.0.1';
      const port = Number(this._opts.port || defaultPort);
      const method = (this._opts.method || 'GET').toUpperCase();
      const reqPath = this._opts.path || '/';
      const proxy = resolveProxyForUrl(isHttps ? 'https:' : 'http:', host);
      const servername = this._opts.servername || host;
      const rejectUnauthorized = this._opts.rejectUnauthorized !== false;

      const agent = this._opts.agent === false
        ? null
        : (this._opts.agent || (isHttps ? httpsMod.globalAgent : httpMod.globalAgent));
      const wantKeepAlive = !!(agent && agent.keepAlive && this._headers['connection'] !== 'close');

      if (!this._headers['host']) this._headers['host'] = port === defaultPort ? host : `${host}:${port}`;
      if (!this._headers['connection']) this._headers['connection'] = wantKeepAlive ? 'keep-alive' : 'close';
      if (body.length > 0 && !this._headers['content-length']) this._headers['content-length'] = String(body.length);

      const requestTarget = (!isHttps && proxy)
        ? `http://${host}${port === 80 ? '' : ':' + port}${reqPath}`
        : reqPath;
      if (!isHttps && proxy && proxy.auth && !this._headers['proxy-authorization']) {
        this._headers['proxy-authorization'] = `Basic ${proxy.auth}`;
      }

      let head = `${method} ${requestTarget} HTTP/1.1\r\n`;
      for (const [k, v] of Object.entries(this._headers)) head += `${k}: ${v}\r\n`;
      head += '\r\n';
      const wire = Buffer.concat([Buffer.from(head, 'utf8'), body]);

      const poolKey = `${isHttps ? 'https' : 'http'}://${host}:${port}:${servername}:${rejectUnauthorized ? 1 : 0}:${proxy ? proxy.host + ':' + proxy.port : ''}`;
      let cbDone = false;
      const finishCb = () => { if (!cbDone) { cbDone = true; cb(); } };

      const sendOnSocket = (sock, connectEvent, fromPool) => {
        let buf = Buffer.alloc(0);
        let headersParsed = false;
        let res = null;
        let mode = 'eof'; // 'none' | 'length' | 'chunked' | 'eof'
        let remaining = 0;
        let chunkState = 'size'; // 'size' | 'data' | 'crlf' | 'trailers'
        let chunkNeed = 0;
        let finished = false;
        let canReuse = wantKeepAlive;

        const detach = () => {
          sock.off('data', onData);
          sock.off('end', onEnd);
          sock.off('error', onError);
          if (connectEvent) sock.off(connectEvent, onConnect);
        };

        const completeResponse = (allowReuse) => {
          if (finished) return;
          finished = true;
          detach();
          if (allowReuse && canReuse && agent) {
            sock._idle = true;
            agent.release(poolKey, sock);
          } else {
            sock._closeSock();
          }
          if (res) res.push(null);
          finishCb();
        };

        const processBody = () => {
          if (mode === 'none') {
            completeResponse(true);
            return;
          }
          if (mode === 'length') {
            if (remaining === 0) {
              completeResponse(true);
              return;
            }
            if (buf.length > 0) {
              const take = Math.min(buf.length, remaining);
              const out = buf.subarray(0, take);
              buf = buf.subarray(take);
              remaining -= take;
              if (out.length > 0) res.push(out);
              if (remaining === 0) {
                completeResponse(true);
              }
            }
            return;
          }
          if (mode === 'chunked') {
            for (;;) {
              if (chunkState === 'size') {
                const nl = buf.indexOf('\r\n');
                if (nl < 0) return;
                const line = buf.subarray(0, nl).toString('ascii').split(';')[0].trim();
                const sz = parseInt(line, 16);
                buf = buf.subarray(nl + 2);
                if (Number.isNaN(sz)) {
                  completeResponse(false);
                  return;
                }
                if (sz === 0) {
                  chunkState = 'trailers';
                } else {
                  chunkNeed = sz;
                  chunkState = 'data';
                }
              } else if (chunkState === 'data') {
                if (buf.length === 0) return;
                const take = Math.min(buf.length, chunkNeed);
                const out = buf.subarray(0, take);
                buf = buf.subarray(take);
                chunkNeed -= take;
                if (out.length > 0) res.push(out);
                if (chunkNeed === 0) chunkState = 'crlf';
              } else if (chunkState === 'crlf') {
                if (buf.length < 2) return;
                buf = buf.subarray(2);
                chunkState = 'size';
              } else if (chunkState === 'trailers') {
                if (buf.length >= 2 && buf[0] === 0x0d && buf[1] === 0x0a) {
                  buf = buf.subarray(2);
                  completeResponse(true);
                  return;
                }
                const endT = buf.indexOf('\r\n\r\n');
                if (endT < 0) return;
                buf = buf.subarray(endT + 4);
                completeResponse(true);
                return;
              }
            }
          }
          // mode === 'eof'
          if (buf.length > 0) {
            const out = buf;
            buf = Buffer.alloc(0);
            res.push(out);
          }
        };

        const onData = (c) => {
          if (finished) return;
          const chunk = Buffer.isBuffer(c) ? c : Buffer.from(c);
          buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
          if (!headersParsed) {
            const sep = buf.indexOf('\r\n\r\n');
            if (sep < 0) return;
            const headStr = buf.subarray(0, sep).toString('utf8');
            buf = buf.subarray(sep + 4);
            const { first, headers } = parseHttpHeaders(headStr);
            const m = /^HTTP\/\d\.\d\s+(\d+)\s*(.*)$/.exec(first);
            res = new IncomingMessage(sock);
            res.statusCode = m ? Number(m[1]) : 200;
            res.statusMessage = m ? m[2] : '';
            res.headers = headers;
            headersParsed = true;
            if ((headers['connection'] || '').toLowerCase().includes('close')) {
              canReuse = false;
            }
            if (method === 'HEAD' || res.statusCode === 204 || res.statusCode === 304 || (res.statusCode >= 100 && res.statusCode < 200)) {
              mode = 'none';
            } else if (headers['transfer-encoding'] && headers['transfer-encoding'].toLowerCase().includes('chunked')) {
              mode = 'chunked';
            } else if (headers['content-length'] !== undefined) {
              mode = 'length';
              remaining = Math.max(0, Number(headers['content-length']) || 0);
            } else {
              mode = 'eof';
              canReuse = false;
            }
            this.emit('response', res);
          }
          processBody();
        };

        const onEnd = () => {
          if (finished) return;
          if (!headersParsed && fromPool) {
            detach();
            sock._closeSock();
            openFresh();
            return;
          }
          if (!headersParsed) {
            const headStr = buf.toString('utf8');
            const { first, headers } = parseHttpHeaders(headStr);
            const m = /^HTTP\/\d\.\d\s+(\d+)\s*(.*)$/.exec(first);
            res = new IncomingMessage(sock);
            res.statusCode = m ? Number(m[1]) : 200;
            res.statusMessage = m ? m[2] : '';
            res.headers = headers;
            headersParsed = true;
            this.emit('response', res);
          } else if (buf.length > 0 && mode === 'eof') {
            res.push(buf);
            buf = Buffer.alloc(0);
          }
          completeResponse(false);
        };

        const onError = (e) => {
          if (finished) return;
          if (!headersParsed && fromPool) {
            detach();
            sock._closeSock();
            openFresh();
            return;
          }
          finished = true;
          detach();
          sock._closeSock();
          this.emit('error', e);
          finishCb();
        };

        const onConnect = () => {
          sock.write(wire);
        };

        sock.on('data', onData);
        sock.on('end', onEnd);
        sock.on('error', onError);
        if (fromPool) {
          sock._idle = false;
          sock.write(wire);
          sock._startReadLoop();
        } else {
          sock.on(connectEvent, onConnect);
        }
      };

      const openFresh = () => {
        if (isHttps) {
          if (proxy) {
            openConnectTunnel(proxy, host, port).then((sockId) => {
              const tlsSock = new TLSSocket(0, { host, port });
              sendOnSocket(tlsSock, 'secureConnect', false);
              R.tls.upgrade(sockId, servername, rejectUnauthorized).then(
                (tlsId) => tlsSock._attach(tlsId),
                (e) => { R.net.close(sockId); tlsSock.emit('error', e); }
              );
            }, (e) => { this.emit('error', e); finishCb(); });
          } else {
            const tlsSock = tlsConnect({ host, port, servername, rejectUnauthorized });
            sendOnSocket(tlsSock, 'secureConnect', false);
          }
        } else if (proxy) {
          const sock = netMod.createConnection(proxy.port, proxy.host);
          sendOnSocket(sock, 'connect', false);
        } else {
          const sock = netMod.createConnection(port, host);
          sendOnSocket(sock, 'connect', false);
        }
      };

      const pooled = agent ? agent.acquire(poolKey) : null;
      if (pooled) {
        sendOnSocket(pooled, null, true);
      } else {
        openFresh();
      }
    }
  }

  function attachHttpServerSocket(srv, sock) {
    const chunks = [];
    let dispatched = false;
    sock.on('data', (c) => {
      chunks.push(c);
      if (dispatched) return;
      const all = Buffer.concat(chunks);
      const sep = all.indexOf('\r\n\r\n');
      if (sep < 0) return;
      const { first, headers } = parseHttpHeaders(all.subarray(0, sep).toString('utf8'));
      const contentLen = headers['content-length'] ? Number(headers['content-length']) : 0;
      const bodySlice = all.subarray(sep + 4);
      if (bodySlice.length < contentLen) return;
      dispatched = true;
      const parts = first.split(' ');
      const req = new IncomingMessage(sock);
      req.method = parts[0] || 'GET';
      req.url = parts[1] || '/';
      req.headers = headers;
      const res = new ServerResponse(sock);
      srv.emit('request', req, res);
      if (bodySlice.length > 0) req.push(bodySlice.subarray(0, contentLen || bodySlice.length));
      req.push(null);
    });
  }

  function createHttpServer(listener) {
    const srv = netMod.createServer((sock) => attachHttpServerSocket(srv, sock));
    if (typeof listener === 'function') srv.on('request', listener);
    return srv;
  }

  function normalizeHttpOptions(input, opts, cb) {
    if (typeof opts === 'function') { cb = opts; opts = {}; }
    if (typeof input === 'string' || input instanceof URL) {
      const u = input instanceof URL ? input : new URL(input);
      opts = Object.assign({
        protocol: u.protocol,
        hostname: u.hostname,
        port: u.port ? Number(u.port) : (u.protocol === 'https:' ? 443 : 80),
        path: u.pathname + u.search,
      }, opts || {});
    } else {
      opts = Object.assign({}, input || {});
    }
    return { opts, cb };
  }

  const httpMod = {
    STATUS_CODES: HTTP_STATUS_CODES,
    METHODS: ['GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS'],
    IncomingMessage,
    ServerResponse,
    _attachServerSocket: attachHttpServerSocket,
    ClientRequest,
    Agent: HttpAgent,
    globalAgent: new HttpAgent(),
    createServer: createHttpServer,
    request(input, opts, cb) {
      const norm = normalizeHttpOptions(input, opts, cb);
      return new ClientRequest(norm.opts, norm.cb);
    },
    get(input, opts, cb) {
      const req = httpMod.request(input, opts, cb);
      req.end();
      return req;
    },
  };

  const httpsMod = {
    Agent: HttpAgent,
    globalAgent: new HttpAgent(),
    request(input, opts, cb) {
      const norm = normalizeHttpOptions(input, opts, cb);
      norm.opts.protocol = 'https:';
      if (!norm.opts.port) norm.opts.port = 443;
      return new ClientRequest(norm.opts, norm.cb);
    },
    get(input, opts, cb) {
      const req = httpsMod.request(input, opts, cb);
      req.end();
      return req;
    },
  };

  function fetchFn(input, init = {}) {
    const reqObj = input instanceof Request ? input : new Request(input, init);
    const redirectMode = init.redirect || 'follow';
    const signal = init.signal || reqObj.signal || null;

    const doRequest = (targetUrl, method, headers, bodyBytes, hops) => new Promise((resolve, reject) => {
      if (signal && signal.aborted) {
        return reject(signal.reason || new Error('The operation was aborted'));
      }
      const u = new URL(targetUrl);
      if (u.protocol !== 'http:' && u.protocol !== 'https:') {
        return reject(new Error(`fetch: unsupported protocol '${u.protocol}'`));
      }
      const reqHeaders = Object.assign({}, headers);
      if (!Object.keys(reqHeaders).some((k) => k.toLowerCase() === 'accept-encoding')) {
        reqHeaders['accept-encoding'] = 'gzip';
      }
      const transport = u.protocol === 'https:' ? httpsMod : httpMod;
      const req = transport.request({
        protocol: u.protocol,
        hostname: u.hostname,
        port: u.port ? Number(u.port) : (u.protocol === 'https:' ? 443 : 80),
        path: u.pathname + u.search,
        method,
        headers: reqHeaders,
      }, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const status = res.statusCode;
          const loc = res.headers['location'];
          if (loc && (status === 301 || status === 302 || status === 303 || status === 307 || status === 308)) {
            if (redirectMode === 'error') {
              return reject(new TypeError(`fetch failed: redirect not allowed (${status})`));
            }
            if (redirectMode === 'follow') {
              if (hops >= 20) return reject(new Error('fetch: too many redirects'));
              const nextUrl = new URL(loc, targetUrl).toString();
              const nextMethod = (status === 303 || ((status === 301 || status === 302) && method === 'POST')) ? 'GET' : method;
              const nextBody = nextMethod === 'GET' ? null : bodyBytes;
              const nextHeaders = Object.assign({}, headers);
              if (new URL(nextUrl).origin !== u.origin) {
                for (const k of Object.keys(nextHeaders)) {
                  if (k.toLowerCase() === 'authorization') delete nextHeaders[k];
                }
              }
              return doRequest(nextUrl, nextMethod, nextHeaders, nextBody, hops + 1).then(resolve, reject);
            }
          }
          let body = Buffer.concat(chunks);
          const ce = (res.headers['content-encoding'] || '').toLowerCase().trim();
          if (body.length > 0 && ce === 'gzip') {
            try { body = zlibMod.gunzipSync(body); } catch (e) { return reject(e); }
          } else if (body.length > 0 && ce === 'deflate') {
            try { body = zlibMod.inflateSync(body); } catch (e) { return reject(e); }
          }
          resolve(new Response(body, {
            status,
            statusText: res.statusMessage,
            headers: res.headers,
            url: targetUrl,
            redirected: hops > 0,
          }));
        });
      });
      if (signal) {
        const onAbort = () => {
          if (typeof req.destroy === 'function') req.destroy();
          reject(signal.reason || Object.assign(new Error('This operation was aborted'), { name: 'AbortError' }));
        };
        signal.once('abort', onAbort);
        req.once('close', () => { if (typeof signal.off === 'function') signal.off('abort', onAbort); });
      }
      req.on('error', reject);
      if (bodyBytes && bodyBytes.length > 0) req.write(bodyBytes);
      req.end();
    });

    const headers = {};
    for (const [k, v] of reqObj.headers.entries()) headers[k] = v;
    let bodyBytes = reqObj._bodyBytes || null;
    if (init && init.body instanceof FormData) {
      const boundary = '----MohabbatFormBoundary' + new Buffer(R.crypto.randomBytes(8)).toString('hex');
      const parts = [];
      for (const [k, v] of init.body.entries()) {
        if (v instanceof Blob) {
          const fname = v.name || 'blob';
          const ctype = v.type || 'application/octet-stream';
          parts.push(Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${k}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`, 'utf8'));
          parts.push(Buffer.from(v._bytes));
          parts.push(Buffer.from('\r\n', 'utf8'));
        } else {
          parts.push(Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${k}"\r\n\r\n${String(v)}\r\n`, 'utf8'));
        }
      }
      parts.push(Buffer.from(`--${boundary}--\r\n`, 'utf8'));
      bodyBytes = Buffer.concat(parts);
      headers['content-type'] = `multipart/form-data; boundary=${boundary}`;
    }
    return doRequest(reqObj.url, reqObj.method, headers, bodyBytes, 0);
  }

  // ── process.stdin, node:tty, node:readline, node:child_process ───────────
  function makeStdinStream() {
    let reading = false;
    const s = new Readable({
      read() {
        if (reading || s.destroyed || s.readableEnded) return;
        reading = true;
        R.process.stdinRead(4096).then((bytes) => {
          reading = false;
          if (!bytes || bytes.length === 0) s.push(null);
          else s.push(new Buffer(bytes));
        }, (e) => {
          reading = false;
          s.destroy(e);
        });
      },
    });
    s.fd = 0;
    s.isTTY = R.process.isTTY(0);
    s.isRaw = false;
    s.setRawMode = (mode) => {
      s.isRaw = !!mode;
      R.process.ttySetRawMode(0, s.isRaw);
      return s;
    };
    s.ref = () => s;
    s.unref = () => s;
    return s;
  }

  const ttyMod = {
    isatty(fd) { return R.process.isTTY(fd | 0); },
    ReadStream: class ReadStream extends Readable {
      constructor(fd) {
        super();
        this.fd = fd;
        this.isTTY = R.process.isTTY(fd);
        this.isRaw = false;
      }
      setRawMode(mode) { this.isRaw = !!mode; R.process.ttySetRawMode(this.fd, this.isRaw); return this; }
    },
    WriteStream: class WriteStream extends Writable {
      constructor(fd) {
        super();
        this.fd = fd;
        this.isTTY = R.process.isTTY(fd);
        const sz = R.process.ttySize(fd);
        this.columns = sz[0];
        this.rows = sz[1];
      }
      getWindowSize() { return R.process.ttySize(this.fd); }
      hasColors() { return this.isTTY; }
    },
  };

  class ReadlineInterface extends EventEmitter {
    constructor(opts = {}) {
      super();
      this.input = opts.input;
      this.output = opts.output || null;
      this._prompt = opts.prompt !== undefined ? String(opts.prompt) : '> ';
      this._buf = '';
      this._closed = false;
      this._questionCb = null;
      if (this.input) {
        this._onData = (chunk) => {
          this._buf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
          let nl;
          while ((nl = this._buf.indexOf('\n')) >= 0) {
            let line = this._buf.slice(0, nl);
            if (line.endsWith('\r')) line = line.slice(0, -1);
            this._buf = this._buf.slice(nl + 1);
            if (this._questionCb) {
              const cb = this._questionCb;
              this._questionCb = null;
              cb(line);
            } else {
              this.emit('line', line);
            }
          }
        };
        this._onEnd = () => {
          if (this._buf.length > 0) {
            const line = this._buf;
            this._buf = '';
            if (this._questionCb) {
              const cb = this._questionCb;
              this._questionCb = null;
              cb(line);
            } else {
              this.emit('line', line);
            }
          }
          this.close();
        };
        this.input.on('data', this._onData);
        this.input.on('end', this._onEnd);
      }
    }
    setPrompt(p) { this._prompt = String(p); }
    getPrompt() { return this._prompt; }
    prompt() { if (this.output) this.output.write(this._prompt); }
    write(data) { if (this._onData && data != null) this._onData(String(data)); }
    question(query, opts, cb) {
      if (typeof opts === 'function') cb = opts;
      if (this.output && query) this.output.write(String(query));
      this._questionCb = cb;
    }
    pause() { if (this.input && this.input.pause) this.input.pause(); this.emit('pause'); return this; }
    resume() { if (this.input && this.input.resume) this.input.resume(); this.emit('resume'); return this; }
    close() {
      if (this._closed) return;
      this._closed = true;
      if (this.input && this._onData) {
        this.input.off('data', this._onData);
        this.input.off('end', this._onEnd);
      }
      this.emit('close');
    }
    [Symbol.asyncIterator]() {
      const queue = [];
      let done = false;
      let wake = null;
      const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
      this.on('line', (l) => { queue.push(l); notify(); });
      this.on('close', () => { done = true; notify(); });
      return {
        async next() {
          while (queue.length === 0 && !done) await new Promise((r) => { wake = r; });
          if (queue.length > 0) return { value: queue.shift(), done: false };
          return { value: undefined, done: true };
        },
        return() { return Promise.resolve({ value: undefined, done: true }); },
      };
    }
  }

  const readlineMod = {
    Interface: ReadlineInterface,
    createInterface(input, output) {
      const opts = (input && typeof input === 'object' && typeof input.on !== 'function')
        ? input
        : { input, output };
      return new ReadlineInterface(opts);
    },
    promises: {
      createInterface(opts) {
        const rl = new ReadlineInterface(opts);
        const origQ = rl.question.bind(rl);
        rl.question = (query) => new Promise((resolve) => origQ(query, resolve));
        return rl;
      },
    },
  };

  const SIG_MAP = { SIGHUP: 1, SIGINT: 2, SIGKILL: 9, SIGTERM: 15, SIGWINCH: 28 };
  const activeSignalLoops = new Set();

  function parseCommandArgs(command, args, opts) {
    if (args && !Array.isArray(args)) { opts = args; args = []; }
    args = Array.isArray(args) ? args.map(String) : [];
    opts = opts || {};
    let prog = String(command);
    let finalArgs = args;
    if (opts.shell) {
      const sh = typeof opts.shell === 'string'
        ? opts.shell
        : (R.sys.platform === 'win32' ? 'cmd.exe' : '/bin/sh');
      const full = args.length > 0 ? `${prog} ${args.join(' ')}` : prog;
      prog = sh;
      finalArgs = R.sys.platform === 'win32' ? ['/d', '/s', '/c', full] : ['-c', full];
    }
    const env = opts.env || R.process.env;
    return { prog, args: finalArgs, env, opts };
  }

  class ChildProcess extends EventEmitter {
    constructor() {
      super();
      this.pid = 0;
      this.exitCode = null;
      this.signalCode = null;
      this.killed = false;
      this.stdin = null;
      this.stdout = new Readable();
      this.stderr = new Readable();
    }
    kill(sig = 'SIGTERM') {
      const num = typeof sig === 'number' ? sig : (SIG_MAP[sig] || 15);
      this.killed = true;
      return this.pid ? R.process.childKill(this.pid, num) : false;
    }
  }

  const childProcessMod = {
    ChildProcess,
    spawn(command, args, opts) {
      const parsed = parseCommandArgs(command, args, opts);
      const cp = new ChildProcess();
      const stdioOpt = parsed.opts.stdio;
      const stdinPiped = stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && stdioOpt[0] === 'pipe');
      const spawnPromise = R.process.childSpawn(parsed.prog, parsed.args, parsed.env, parsed.opts.cwd, stdioOpt);
      if (stdinPiped) {
        cp.stdin = new Writable({
          write(chunk, encoding, cb) {
            const bytes = chunk instanceof Uint8Array ? chunk : Buffer.from(String(chunk), encoding || 'utf8');
            spawnPromise.then(
              (info) => {
                if (!info.hasIn) { cb(); return; }
                R.process.childWriteStream(info.id, bytes).then(() => cb(), cb);
              },
              cb
            );
          },
          final(cb) {
            spawnPromise.then(
              (info) => {
                if (info.hasIn) R.process.childCloseStdin(info.id);
                cb();
              },
              cb
            );
          },
        });
      }
      spawnPromise.then(async (info) => {
        cp.pid = info.id;
        cp.emit('spawn');
        const pump = async (isErr, stream) => {
          for (;;) {
            const bytes = await R.process.childReadStream(info.id, isErr);
            if (!bytes || bytes.length === 0) break;
            stream.push(new Buffer(bytes));
          }
          stream.push(null);
        };
        const readers = [];
        if (info.hasOut) readers.push(pump(false, cp.stdout));
        else cp.stdout.push(null);
        if (info.hasErr) readers.push(pump(true, cp.stderr));
        else cp.stderr.push(null);
        const [code] = await Promise.all([R.process.childWait(info.id), Promise.all(readers)]);
        cp.exitCode = code;
        cp.emit('exit', code, null);
        cp.emit('close', code, null);
      }, (e) => {
        cp.emit('error', e);
      });
      return cp;
    },
    spawnSync(command, args, opts) {
      const parsed = parseCommandArgs(command, args, opts);
      try {
        const hasInput = parsed.opts.input !== undefined && parsed.opts.input !== null;
        const stdioOpt = hasInput ? ['pipe', 'pipe', 'pipe'] : parsed.opts.stdio;
        const inputBytes = hasInput ? (parsed.opts.input instanceof Uint8Array ? parsed.opts.input : Buffer.from(String(parsed.opts.input), 'utf8')) : null;
        const res = R.process.childSpawnSync(parsed.prog, parsed.args, parsed.env, parsed.opts.cwd, stdioOpt, inputBytes);
        const enc = parsed.opts.encoding;
        const outBuf = new Buffer(res.stdout);
        const errBuf = new Buffer(res.stderr);
        const stdoutVal = enc && enc !== 'buffer' ? outBuf.toString(enc) : outBuf;
        const stderrVal = enc && enc !== 'buffer' ? errBuf.toString(enc) : errBuf;
        return {
          pid: 0,
          output: [null, stdoutVal, stderrVal],
          stdout: stdoutVal,
          stderr: stderrVal,
          status: res.status,
          signal: null,
          error: undefined,
        };
      } catch (e) {
        return { pid: 0, output: [null, null, null], stdout: null, stderr: null, status: null, signal: null, error: e };
      }
    },
    execFile(file, args, opts, cb) {
      if (typeof args === 'function') { cb = args; args = []; opts = {}; }
      else if (typeof opts === 'function') { cb = opts; if (!Array.isArray(args)) { opts = args; args = []; } else { opts = {}; } }
      opts = opts || {};
      const cp = childProcessMod.spawn(file, args || [], opts);
      const maxBuf = opts.maxBuffer !== undefined ? Number(opts.maxBuffer) : 1024 * 1024;
      const outChunks = [];
      const errChunks = [];
      let outLen = 0, errLen = 0, settled = false, timer = null;
      const done = (err, out, serr) => {
        if (settled) return;
        settled = true;
        if (timer) { clearTimerFn(timer); timer = null; }
        if (cb) cb(err, out, serr);
      };
      if (opts.timeout && opts.timeout > 0) {
        timer = setTimeoutFn(() => {
          cp.kill(opts.killSignal || 'SIGTERM');
          const te = new Error(`Command timed out: ${file}`);
          te.killed = true;
          te.code = 'ETIMEDOUT';
          done(te, Buffer.concat(outChunks).toString('utf8'), Buffer.concat(errChunks).toString('utf8'));
        }, opts.timeout);
        timer.unref();
      }
      cp.stdout.on('data', (c) => {
        const b = Buffer.isBuffer(c) ? c : Buffer.from(c);
        outLen += b.length;
        if (outLen > maxBuf) {
          cp.kill(opts.killSignal || 'SIGTERM');
          const me = new Error('stdout maxBuffer length exceeded');
          me.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
          done(me, Buffer.concat(outChunks).toString('utf8'), Buffer.concat(errChunks).toString('utf8'));
          return;
        }
        outChunks.push(b);
      });
      cp.stderr.on('data', (c) => {
        const b = Buffer.isBuffer(c) ? c : Buffer.from(c);
        errLen += b.length;
        if (errLen > maxBuf) {
          cp.kill(opts.killSignal || 'SIGTERM');
          const me = new Error('stderr maxBuffer length exceeded');
          me.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
          done(me, Buffer.concat(outChunks).toString('utf8'), Buffer.concat(errChunks).toString('utf8'));
          return;
        }
        errChunks.push(b);
      });
      cp.on('error', (e) => done(e, '', ''));
      cp.on('close', (code) => {
        const enc = opts.encoding || 'utf8';
        const out = enc === 'buffer' ? Buffer.concat(outChunks) : Buffer.concat(outChunks).toString(enc);
        const err = enc === 'buffer' ? Buffer.concat(errChunks) : Buffer.concat(errChunks).toString(enc);
        if (code !== 0) {
          const e = new Error(`Command failed: ${file}`);
          e.code = code;
          done(e, out, err);
        } else {
          done(null, out, err);
        }
      });
      return cp;
    },
    exec(command, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = {}; }
      return childProcessMod.execFile(command, [], Object.assign({}, opts, { shell: true }), cb);
    },
    execFileSync(file, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      const res = childProcessMod.spawnSync(file, args || [], opts || {});
      if (res.error) throw res.error;
      if (res.status !== 0) {
        const e = new Error(`Command failed: ${file}`);
        e.status = res.status;
        e.stdout = res.stdout;
        e.stderr = res.stderr;
        throw e;
      }
      return res.stdout;
    },
    execSync(command, opts) {
      return childProcessMod.execFileSync(command, [], Object.assign({}, opts, { shell: true }));
    },
  };

  // ── process & console ────────────────────────────────────────────────────
  function makeStdStream(fd, writeFn) {
    const s = new Writable({
      write(chunk, _enc, cb) {
        writeFn(Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk));
        cb();
      },
    });
    s.fd = fd;
    s.isTTY = R.process.isTTY(fd);
    const sz = R.process.ttySize(fd);
    s.columns = sz[0];
    s.rows = sz[1];
    return s;
  }

  const processObj = Object.assign(new EventEmitter(), {
    argv: R.process.argv,
    execArgv: R.process.execArgv,
    execPath: R.process.argv[0] || '/.mohabbat/bin/node',
    env: R.process.env,
    platform: R.process.platform,
    arch: R.process.arch,
    pid: 1,
    ppid: 0,
    exitCode: undefined,
    version: 'v22.0.0-mohabbat',
    versions: { node: '22.0.0-mohabbat', mohabbat: '0.10.0' },
    release: { name: 'node' },
    cwd: () => R.process.cwd(),
    chdir: (d) => R.process.chdir(d),
    exit: (code) => R.process.exit(code !== undefined ? code : (processObj.exitCode ?? 0)),
    uptime: () => R.process.uptime(),
    nextTick(fn, ...args) { R.timers.enqueueNextTick(fn, ...args); },
    hrtime: Object.assign(
      (prev) => {
        const ns = R.process.hrtimeBigInt();
        let sec = Number(ns / 1000000000n);
        let rem = Number(ns % 1000000000n);
        if (Array.isArray(prev)) {
          sec -= prev[0];
          rem -= prev[1];
          if (rem < 0) { sec -= 1; rem += 1e9; }
        }
        return [sec, rem];
      },
      { bigint: () => R.process.hrtimeBigInt() }
    ),
    stdin: makeStdinStream(),
    stdout: makeStdStream(1, (s) => R.process.stdoutWrite(s)),
    stderr: makeStdStream(2, (s) => R.process.stderrWrite(s)),
  });
  const _origProcessOn = processObj.on.bind(processObj);
  processObj.on = function (ev, fn) {
    _origProcessOn(ev, fn);
    if (Object.prototype.hasOwnProperty.call(SIG_MAP, ev) && !activeSignalLoops.has(ev)) {
      activeSignalLoops.add(ev);
      const num = SIG_MAP[ev];
      const loop = () => {
        if (processObj.listenerCount(ev) === 0) { activeSignalLoops.delete(ev); return; }
        R.process.signalWait(num).then(() => {
          processObj.emit(ev, ev);
          loop();
        }, () => { activeSignalLoops.delete(ev); });
      };
      loop();
    }
    return processObj;
  };

  const consoleTimers = Object.create(null);
  const consoleCounts = Object.create(null);
  let consoleIndent = 0;
  function consolePrefix() { return consoleIndent > 0 ? '  '.repeat(consoleIndent) : ''; }
  class Console {
    constructor(stdout, stderr) {
      this._stdout = stdout || processObj.stdout;
      this._stderr = stderr || this._stdout;
      this._indent = 0;
    }
    log(...args) { this._stdout.write(('  '.repeat(this._indent)) + format(...args) + '\n'); }
    info(...args) { this.log(...args); }
    debug(...args) { this.log(...args); }
    warn(...args) { this._stderr.write(('  '.repeat(this._indent)) + format(...args) + '\n'); }
    error(...args) { this.warn(...args); }
    dir(obj) { this._stdout.write(inspectValue(obj) + '\n'); }
    table(data) { this._stdout.write(inspectValue(data) + '\n'); }
    assert(cond, ...args) { if (!cond) this.error('Assertion failed:', ...args); }
    trace(...args) { this.error('Trace:', ...args, new Error().stack || ''); }
    group(...args) { if (args.length) this.log(...args); this._indent++; }
    groupEnd() { if (this._indent > 0) this._indent--; }
    clear() {}
  }
  const consoleObj = {
    Console,
    log(...args) { R.process.stdoutWrite(consolePrefix() + format(...args) + '\n'); },
    info(...args) { R.process.stdoutWrite(consolePrefix() + format(...args) + '\n'); },
    debug(...args) { R.process.stdoutWrite(consolePrefix() + format(...args) + '\n'); },
    warn(...args) { R.process.stderrWrite(consolePrefix() + format(...args) + '\n'); },
    error(...args) { R.process.stderrWrite(consolePrefix() + format(...args) + '\n'); },
    dir(obj) { R.process.stdoutWrite(inspectValue(obj) + '\n'); },
    table(data) { R.process.stdoutWrite(inspectValue(data) + '\n'); },
    assert(cond, ...args) { if (!cond) consoleObj.error('Assertion failed:', ...args); },
    trace(...args) { consoleObj.error('Trace:', ...args, new Error().stack || ''); },
    time(label = 'default') { consoleTimers[label] = R.process.hrtimeNs(); },
    timeLog(label = 'default', ...args) {
      const start = consoleTimers[label];
      if (start !== undefined) consoleObj.log(`${label}: ${((R.process.hrtimeNs() - start) / 1e6).toFixed(3)}ms`, ...args);
    },
    timeEnd(label = 'default') {
      consoleObj.timeLog(label);
      delete consoleTimers[label];
    },
    count(label = 'default') {
      consoleCounts[label] = (consoleCounts[label] || 0) + 1;
      consoleObj.log(`${label}: ${consoleCounts[label]}`);
    },
    countReset(label = 'default') { delete consoleCounts[label]; },
    group(...args) { if (args.length) consoleObj.log(...args); consoleIndent++; },
    groupEnd() { if (consoleIndent > 0) consoleIndent--; },
    clear() {},
  };

  const performanceObj = {
    now: () => R.process.hrtimeNs() / 1e6,
    timeOrigin: Date.now(),
  };

  // ── node:repl & Interactive REPL Helpers ─────────────────────────────────
  const REPL_MODE_SLOPPY = Symbol('repl-sloppy');
  const REPL_MODE_STRICT = Symbol('repl-strict');
  const customReplCommands = Object.create(null);

  function Recoverable(err) {
    this.err = err;
  }
  Recoverable.prototype = Object.create(Error.prototype);
  Recoverable.prototype.constructor = Recoverable;

  function commonPrefix(strings) {
    if (strings.length === 0) return '';
    let prefix = strings[0];
    for (let i = 1; i < strings.length; i++) {
      while (!strings[i].startsWith(prefix)) {
        prefix = prefix.slice(0, -1);
        if (!prefix) return '';
      }
    }
    return prefix;
  }

  function defaultReplCompleter(line) {
    const builtinsList = Object.keys(builtins);
    const dotCmds = ['.break', '.clear', '.editor', '.exit', '.help', '.load', '.save']
      .concat(Object.keys(customReplCommands).map((k) => '.' + k));

    const trimmed = String(line || '').trimStart();
    if (trimmed.startsWith('.') && !trimmed.includes(' ')) {
      const hits = dotCmds.filter((c) => c.startsWith(trimmed));
      return [hits, trimmed];
    }

    // require('...') / import('...') specifier completion
    const reqMatch = /(?:require|import)\(\s*['"]([^'"]*)$/.exec(line);
    if (reqMatch) {
      const part = reqMatch[1];
      const candidates = [];
      for (const b of builtinsList) {
        candidates.push(b);
        candidates.push('node:' + b);
      }
      const hits = candidates.filter((c) => c.startsWith(part)).sort();
      return [hits, part];
    }

    // Property / global identifier completion
    const exprMatch = /([a-zA-Z0-9_$.]*)$/.exec(line);
    const token = exprMatch ? exprMatch[1] : '';
    const lastDot = token.lastIndexOf('.');
    let obj = global;
    let filter = token;
    if (lastDot >= 0) {
      const objExpr = token.slice(0, lastDot);
      filter = token.slice(lastDot + 1);
      try {
        obj = objExpr.split('.').reduce((acc, part) => (acc != null ? acc[part] : undefined), global);
      } catch (_) {
        obj = undefined;
      }
    }
    if (obj == null) return [[], filter];
    const names = new Set();
    let cur = obj;
    for (let depth = 0; cur != null && depth < 5; depth++) {
      try {
        for (const k of Object.getOwnPropertyNames(cur)) names.add(k);
      } catch (_) {}
      cur = Object.getPrototypeOf(cur);
    }
    const hits = Array.from(names).filter((n) => n.startsWith(filter)).sort();
    return [hits, filter];
  }

  function REPLServer(options) {
    this._events = Object.create(null);
    this._maxListeners = undefined;
    const opts = typeof options === 'string' ? { prompt: options } : (options || {});
    this._prompt = opts.prompt !== undefined ? String(opts.prompt) : '> ';
    this.input = opts.input || processObj.stdin;
    this.output = opts.output || processObj.stdout;
    this.useColors = opts.useColors !== undefined ? !!opts.useColors : !!(this.output && this.output.isTTY);
    this.useGlobal = opts.useGlobal !== false;
    this.commands = Object.create(null);
    this.completer = opts.completer || defaultReplCompleter;
    this.writer = opts.writer || ((v) => inspectValue(v, { colors: this.useColors, depth: 2 }));
    this.eval = typeof opts.eval === 'function' ? opts.eval : ((code, _ctx, _file, cb) => {
      try { cb(null, eval(code)); } catch (e) { cb(e); }
    });
    this.context = global;
    this.lines = [];
    this._closed = false;
    this._buf = '';
    this.defineCommand('help', { help: 'Print this help message', action: () => {
      if (this.output) this.output.write('Available commands: ' + Object.keys(this.commands).map(c => '.' + c).join(', ') + '\n');
    }});
    this.defineCommand('exit', { help: 'Exit the REPL', action: () => this.close() });
    if (this.input && typeof this.input.on === 'function' && opts.input) {
      this.displayPrompt();
      this._onData = (chunk) => {
        if (this._closed) return;
        this._buf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
        let nl;
        while ((nl = this._buf.indexOf('\n')) >= 0) {
          const line = this._buf.slice(0, nl).replace(/\r$/, '');
          this._buf = this._buf.slice(nl + 1);
          this._handleLine(line);
        }
      };
      this._onEnd = () => this.close();
      this.input.on('data', this._onData);
      this.input.on('end', this._onEnd);
    }
  }
  REPLServer.prototype = Object.create(EventEmitter.prototype);
  REPLServer.prototype.constructor = REPLServer;
  REPLServer.prototype._handleLine = function (line) {
    const trimmed = line.trim();
    if (trimmed.startsWith('.')) {
      const sp = trimmed.indexOf(' ');
      const cmd = (sp < 0 ? trimmed.slice(1) : trimmed.slice(1, sp));
      const arg = sp < 0 ? '' : trimmed.slice(sp + 1).trim();
      if (this.commands[cmd] && typeof this.commands[cmd].action === 'function') {
        this.commands[cmd].action.call(this, arg);
        if (!this._closed) this.displayPrompt();
        return;
      }
    }
    this.eval(line, this.context, 'repl', (err, res) => {
      if (err) {
        if (this.output) this.output.write((err && err.stack ? err.stack : String(err)) + '\n');
      } else if (res !== undefined) {
        if (this.output) this.output.write(this.writer(res) + '\n');
      }
      if (!this._closed) this.displayPrompt();
    });
  };
  REPLServer.prototype.defineCommand = function (keyword, cmd) {
    const k = String(keyword).replace(/^\./, '');
    const spec = typeof cmd === 'function' ? { action: cmd, help: '' } : cmd;
    this.commands[k] = spec;
    customReplCommands[k] = spec;
  };
  REPLServer.prototype.displayPrompt = function () {
    if (this.output) this.output.write(this._prompt);
  };
  REPLServer.prototype.setPrompt = function (p) { this._prompt = String(p); };
  REPLServer.prototype.getPrompt = function () { return this._prompt; };
  REPLServer.prototype.setupHistory = function (_path, cb) {
    if (typeof cb === 'function') R.timers.enqueueNextTick(() => cb(null, this));
  };
  REPLServer.prototype.close = function () {
    this.emit('exit');
  };

  const replMod = {
    REPLServer,
    Recoverable,
    REPL_MODE_SLOPPY,
    REPL_MODE_STRICT,
    writer: (v) => inspectValue(v, { colors: !!(processObj.stdout && processObj.stdout.isTTY), depth: 2 }),
    start(opts) {
      return new REPLServer(opts);
    },
  };

  // ── Builtin Registry & CommonJS require() ────────────────────────────────
  const builtins = {
    path: pathMod,
    'path/posix': pathPosix,
    'path/win32': pathWin32,
    events: EventEmitter,
    buffer: { Buffer, SlowBuffer: Buffer, kMaxLength: 0x7fffffff },
    fs: fsMod,
    'fs/promises': fsPromises,
    os: osMod,
    util: utilMod,
    assert: assertFn,
    'assert/strict': assertFn,
    stream: streamMod,
    'stream/promises': streamPromises,
    'stream/web': streamWebMod,
    string_decoder: { StringDecoder },
    querystring: querystringMod,
    url: urlMod,
    perf_hooks: { performance: performanceObj },
    process: processObj,
    tty: ttyMod,
    readline: readlineMod,
    'readline/promises': readlineMod.promises,
    repl: replMod,
    child_process: childProcessMod,
    crypto: cryptoMod,
    zlib: zlibMod,
    dns: dnsMod,
    'dns/promises': dnsPromises,
    net: netMod,
    tls: tlsMod,
    http: httpMod,
    https: httpsMod,
    console: consoleObj,
    constants: Object.assign({}, fsMod.constants, osMod.constants.signals, osMod.constants.errno),
    test: testFn,
    timers: {
      setTimeout: setTimeoutFn,
      clearTimeout: clearTimerFn,
      setInterval: setIntervalFn,
      clearInterval: clearTimerFn,
      setImmediate: setImmediateFn,
      clearImmediate: clearTimerFn,
      promises: timersPromises,
    },
    'timers/promises': timersPromises,
  };

  const cjsCache = Object.create(null);

  function tryFile(p) {
    if (R.fs.existsSync(p)) {
      const st = R.fs.statSync(p, false);
      if (st._isFile) return p;
    }
    return null;
  }

  function resolveFileOrDir(base) {
    const candidates = [base, base + '.js', base + '.cjs', base + '.json'];
    for (let i = 0; i < candidates.length; i++) {
      const hit = tryFile(candidates[i]);
      if (hit) return hit;
    }
    const pkgPath = pathMod.join(base, 'package.json');
    if (tryFile(pkgPath)) {
      try {
        const pkg = JSON.parse(fsMod.readFileSync(pkgPath, 'utf8'));
        if (pkg.main) {
          const hit = resolveFileOrDir(pathMod.join(base, pkg.main));
          if (hit) return hit;
        }
      } catch (_) {}
    }
    const idxCandidates = ['index.js', 'index.cjs', 'index.json'];
    for (let i = 0; i < idxCandidates.length; i++) {
      const hit = tryFile(pathMod.join(base, idxCandidates[i]));
      if (hit) return hit;
    }
    return null;
  }

  function moduleNotFound(spec, fromDir) {
    const err = new Error(`Cannot find module '${spec}'` + (fromDir ? ` from '${fromDir}'` : ''));
    err.code = 'MODULE_NOT_FOUND';
    return err;
  }

  function resolveExportTarget(target, conditions) {
    if (typeof target === 'string') return target;
    if (Array.isArray(target)) {
      for (const item of target) {
        const hit = resolveExportTarget(item, conditions);
        if (hit) return hit;
      }
      return null;
    }
    if (target && typeof target === 'object') {
      for (const [cond, val] of Object.entries(target)) {
        if (conditions.includes(cond)) {
          const hit = resolveExportTarget(val, conditions);
          if (hit) return hit;
        }
      }
    }
    return null;
  }

  function resolvePackageExports(pkgDir, pkg, subpath, conditions) {
    if (!pkg || pkg.exports === undefined) return null;
    const exp = pkg.exports;
    if (typeof exp === 'string' || Array.isArray(exp)) {
      if (subpath === '.') {
        const rel = resolveExportTarget(exp, conditions);
        return rel ? pathMod.resolve(pkgDir, rel) : null;
      }
      return null;
    }
    if (exp && typeof exp === 'object') {
      const keys = Object.keys(exp);
      if (keys.length > 0 && !keys[0].startsWith('.')) {
        if (subpath === '.') {
          const rel = resolveExportTarget(exp, conditions);
          return rel ? pathMod.resolve(pkgDir, rel) : null;
        }
        return null;
      }
      if (Object.prototype.hasOwnProperty.call(exp, subpath)) {
        const rel = resolveExportTarget(exp[subpath], conditions);
        return rel ? pathMod.resolve(pkgDir, rel) : null;
      }
      // Subpath pattern matching (e.g. "./*": "./dist/*.js")
      for (const [pat, val] of Object.entries(exp)) {
        const star = pat.indexOf('*');
        if (star >= 0) {
          const prefix = pat.slice(0, star);
          const suffix = pat.slice(star + 1);
          if (subpath.startsWith(prefix) && subpath.endsWith(suffix) && subpath.length >= prefix.length + suffix.length) {
            const matched = subpath.slice(prefix.length, subpath.length - suffix.length);
            const rel = resolveExportTarget(val, conditions);
            if (rel) return pathMod.resolve(pkgDir, rel.replace(/\*/g, matched));
          }
        }
      }
    }
    return null;
  }

  function findNearestPackage(startDir) {
    let dir = pathMod.resolve(startDir);
    for (;;) {
      const pkgPath = pathMod.join(dir, 'package.json');
      if (tryFile(pkgPath)) {
        try { return { dir, pkg: JSON.parse(fsMod.readFileSync(pkgPath, 'utf8')) }; } catch (_) {}
      }
      const parent = pathMod.dirname(dir);
      if (parent === dir) break;
      dir = parent;
    }
    return null;
  }

  function isEsmFile(filename) {
    const abs = pathMod.resolve(String(filename));
    if (abs.endsWith('.mjs')) return true;
    if (abs.endsWith('.cjs') || abs.endsWith('.json')) return false;
    const nearest = findNearestPackage(pathMod.dirname(abs));
    return !!(nearest && nearest.pkg && nearest.pkg.type === 'module');
  }

  function resolvePackageFromNodeModules(spec, fromDir, conditions) {
    const parts = spec.split('/');
    const pkgName = spec.startsWith('@') && parts.length >= 2 ? `${parts[0]}/${parts[1]}` : parts[0];
    const rest = spec.slice(pkgName.length);
    const subpath = rest ? '.' + rest : '.';
    let dir = pathMod.resolve(fromDir);
    for (;;) {
      const pkgDir = pathMod.join(dir, 'node_modules', pkgName);
      const pkgPath = pathMod.join(pkgDir, 'package.json');
      if (tryFile(pkgPath)) {
        try {
          const pkg = JSON.parse(fsMod.readFileSync(pkgPath, 'utf8'));
          if (pkg.exports !== undefined) {
            const expHit = resolvePackageExports(pkgDir, pkg, subpath, conditions);
            if (expHit && tryFile(expHit)) return expHit;
          }
        } catch (_) {}
      }
      const direct = resolveFileOrDir(pathMod.join(dir, 'node_modules', spec));
      if (direct) return direct;
      const parent = pathMod.dirname(dir);
      if (parent === dir) break;
      dir = parent;
    }
    return null;
  }

  function resolveModule(spec, fromDir) {
    const bare = spec.startsWith('node:') ? spec.slice(5) : spec;
    if (Object.prototype.hasOwnProperty.call(builtins, bare)) {
      return { builtin: bare };
    }
    if (spec.startsWith('#')) {
      const nearest = findNearestPackage(fromDir);
      if (nearest && nearest.pkg && nearest.pkg.imports) {
        const rel = resolveExportTarget(nearest.pkg.imports[spec], ['node', 'require', 'default']);
        if (rel) {
          const hit = resolveFileOrDir(pathMod.resolve(nearest.dir, rel));
          if (hit) return { filename: hit };
        }
      }
      throw moduleNotFound(spec, fromDir);
    }
    if (spec.startsWith('./') || spec.startsWith('../') || pathMod.isAbsolute(spec) || pathWin32.isAbsolute(spec)) {
      const target = (pathMod.isAbsolute(spec) || pathWin32.isAbsolute(spec))
        ? pathMod.normalize(spec)
        : pathMod.resolve(fromDir, spec);
      const hit = resolveFileOrDir(target);
      if (hit) return { filename: hit };
      throw moduleNotFound(spec, fromDir);
    }
    const nmHit = resolvePackageFromNodeModules(spec, fromDir, ['node', 'require', 'default']);
    if (nmHit) return { filename: nmHit };
    throw moduleNotFound(spec, fromDir);
  }

  function resolveEsm(spec, referrerPath) {
    const bare = spec.startsWith('node:') ? spec.slice(5) : spec;
    if (Object.prototype.hasOwnProperty.call(builtins, bare)) {
      return { kind: 'builtin', id: 'node:' + bare, filename: '' };
    }
    const fromDir = referrerPath ? pathMod.dirname(referrerPath) : R.process.cwd();
    let targetPath = null;
    if (spec.startsWith('file://')) {
      targetPath = urlMod.fileURLToPath(spec);
    } else if (spec.startsWith('#')) {
      const nearest = findNearestPackage(fromDir);
      if (nearest && nearest.pkg && nearest.pkg.imports) {
        const rel = resolveExportTarget(nearest.pkg.imports[spec], ['node', 'import', 'default']);
        if (rel) targetPath = pathMod.resolve(nearest.dir, rel);
      }
    } else if (spec.startsWith('./') || spec.startsWith('../') || pathMod.isAbsolute(spec) || pathWin32.isAbsolute(spec)) {
      const candidate = (pathMod.isAbsolute(spec) || pathWin32.isAbsolute(spec))
        ? pathMod.normalize(spec)
        : pathMod.resolve(fromDir, spec);
      targetPath = tryFile(candidate) || tryFile(candidate + '.mjs') || resolveFileOrDir(candidate);
    } else {
      targetPath = resolvePackageFromNodeModules(spec, fromDir, ['node', 'import', 'default']);
    }
    if (!targetPath) throw moduleNotFound(spec, fromDir);
    if (targetPath.endsWith('.json')) return { kind: 'json', id: targetPath, filename: targetPath };
    if (isEsmFile(targetPath)) return { kind: 'esm', id: targetPath, filename: targetPath };
    return { kind: 'cjs', id: targetPath, filename: targetPath };
  }

  function makeRequire(fromDir) {
    function require(spec) {
      const resolved = resolveModule(spec, fromDir);
      if (resolved.builtin !== undefined) return builtins[resolved.builtin];
      const filename = resolved.filename;
      if (Object.prototype.hasOwnProperty.call(cjsCache, filename)) {
        return cjsCache[filename].exports;
      }
      const mod = { id: filename, filename, exports: {}, loaded: false };
      cjsCache[filename] = mod;
      let source = fsMod.readFileSync(filename, 'utf8');
      if (filename.endsWith('.json')) {
        mod.exports = JSON.parse(source);
        mod.loaded = true;
        return mod.exports;
      }
      if (source.startsWith('#!')) {
        const nl = source.indexOf('\n');
        source = nl >= 0 ? source.slice(nl) : '';
      }
      const dirname = pathMod.dirname(filename);
      const childReq = makeRequire(dirname);
      const fn = new Function('exports', 'require', 'module', '__filename', '__dirname', source);
      fn(mod.exports, childReq, mod, filename, dirname);
      mod.loaded = true;
      return mod.exports;
    }
    require.cache = cjsCache;
    require.resolve = (spec) => {
      const r = resolveModule(spec, fromDir);
      return r.builtin !== undefined ? 'node:' + r.builtin : r.filename;
    };
    return require;
  }

  builtins.module = {
    createRequire(filename) {
      return makeRequire(pathMod.dirname(pathMod.resolve(String(filename))));
    },
    builtinModules: Object.keys(builtins),
    isBuiltin(name) {
      const bare = String(name).startsWith('node:') ? String(name).slice(5) : String(name);
      return Object.prototype.hasOwnProperty.call(builtins, bare);
    },
  };

  // ── Install Globals ──────────────────────────────────────────────────────
  global.global = global;
  global.Buffer = Buffer;
  global.TextEncoder = TextEncoder;
  global.TextDecoder = TextDecoder;
  global.URL = URL;
  global.URLSearchParams = URLSearchParams;
  global.AbortController = AbortController;
  global.AbortSignal = AbortSignal;
  global.structuredClone = structuredClone;
  global.atob = atob;
  global.btoa = btoa;
  global.console = consoleObj;
  global.process = processObj;
  global.setTimeout = setTimeoutFn;
  global.clearTimeout = clearTimerFn;
  global.setInterval = setIntervalFn;
  global.clearInterval = clearTimerFn;
  global.setImmediate = setImmediateFn;
  global.clearImmediate = clearTimerFn;
  global.queueMicrotask = (fn) => { Promise.resolve().then(fn); };
  global.performance = performanceObj;
  global.Blob = Blob;
  global.File = File;
  global.FormData = FormData;
  global.Headers = Headers;
  global.Request = Request;
  global.Response = Response;
  global.ReadableStream = ReadableStream;
  global.WritableStream = WritableStream;
  global.TransformStream = TransformStream;
  global.crypto = cryptoMod.webcrypto;
  global.fetch = fetchFn;
  global.require = makeRequire(R.process.cwd());
  global.__mohabbatMakeRequire = makeRequire;
  global.__mohabbatIsEsmFile = isEsmFile;
  global.__mohabbatResolveEsm = resolveEsm;
  global.__mohabbatMatchPkgExports = (pkgJsonStr, subpath) => {
    try {
      const pkg = JSON.parse(pkgJsonStr);
      if (!pkg || pkg.exports === undefined) return null;
      const exp = pkg.exports;
      const conds = ['node', 'import', 'default'];
      if (typeof exp === 'string' || Array.isArray(exp)) {
        return subpath === '.' ? resolveExportTarget(exp, conds) : null;
      }
      if (exp && typeof exp === 'object') {
        const keys = Object.keys(exp);
        if (keys.length > 0 && !keys[0].startsWith('.')) {
          return subpath === '.' ? resolveExportTarget(exp, conds) : null;
        }
        if (Object.prototype.hasOwnProperty.call(exp, subpath)) {
          return resolveExportTarget(exp[subpath], conds);
        }
        for (const [pat, val] of Object.entries(exp)) {
          const star = pat.indexOf('*');
          if (star >= 0) {
            const prefix = pat.slice(0, star);
            const suffix = pat.slice(star + 1);
            if (subpath.startsWith(prefix) && subpath.endsWith(suffix) && subpath.length >= prefix.length + suffix.length) {
              const matched = subpath.slice(prefix.length, subpath.length - suffix.length);
              const rel = resolveExportTarget(val, conds);
              if (rel) return rel.replace(/\*/g, matched);
            }
          }
        }
      }
    } catch (_) {}
    return null;
  };
  global.__mohabbatReplFormat = (val, useColors) => inspectValue(val, { colors: !!useColors, depth: 2 });
  global.__mohabbatReplComplete = (prefix) => {
    const [hits, part] = defaultReplCompleter(prefix);
    const lcp = commonPrefix(hits);
    return { hits, common: lcp.startsWith(part) ? lcp.slice(part.length) : '' };
  };
  global.__mohabbatReplRunCommand = (cmd, arg) => {
    const key = String(cmd).replace(/^\./, '');
    const spec = customReplCommands[key];
    if (spec && typeof spec.action === 'function') {
      spec.action(arg);
      return true;
    }
    return false;
  };
  global.__mohabbatEvalCjsSource = (filename, source) => {
    if (Object.prototype.hasOwnProperty.call(cjsCache, filename)) {
      return cjsCache[filename].exports;
    }
    const mod = { id: filename, filename, exports: {}, loaded: false };
    cjsCache[filename] = mod;
    const dirname = pathMod.dirname(filename);
    const childReq = makeRequire(dirname);
    const fn = new Function('exports', 'require', 'module', '__filename', '__dirname', source);
    fn(mod.exports, childReq, mod, filename, dirname);
    mod.loaded = true;
    return mod.exports;
  };
})(globalThis);
