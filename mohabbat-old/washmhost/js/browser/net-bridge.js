// ─────────────────────────────────────────────────────────────────────────────
// net-bridge.js — HTTP/1.1 <-> Virtual TCP Translator & Subdomain Helpers
// Shared by https://kabi.bi/bridge.html, subdomain Service Workers, and tests.
// ─────────────────────────────────────────────────────────────────────────────

(function (root) {
'use strict';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function parsePortOrigin(origin) {
  if (typeof origin !== 'string') return null;
  let match = /^https:\/\/([1-9][0-9]{0,4})\.kabi\.bi$/i.exec(origin);
  if (!match) {
    match = /^https?:\/\/([1-9][0-9]{0,4})\.localhost(?::\d+)?$/i.exec(origin);
  }
  if (!match) return null;
  const port = Number(match[1]);
  if (!Number.isInteger(port) || port < 1 || port > 65535) return null;
  return port;
}

function concatBytes(...parts) {
  let total = 0;
  for (let i = 0; i < parts.length; i++) {
    if (parts[i]) total += parts[i].length;
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i];
    if (!p || p.length === 0) continue;
    out.set(p, offset);
    offset += p.length;
  }
  return out;
}

function normalizeHeaderEntries(headers) {
  if (!headers) return [];
  if (Array.isArray(headers)) {
    return headers
      .filter((pair) => Array.isArray(pair) && pair.length >= 2)
      .map(([k, v]) => [String(k), String(v)]);
  }
  if (typeof headers.entries === 'function') {
    const out = [];
    for (const [k, v] of headers.entries()) out.push([String(k), String(v)]);
    return out;
  }
  if (typeof headers === 'object') {
    return Object.entries(headers).map(([k, v]) => [String(k), String(v)]);
  }
  return [];
}

function serializeHttpRequest(reqInfo, bodyInput = null) {
  const method = String((reqInfo && reqInfo.method) || 'GET').toUpperCase();
  const rawUrl = String((reqInfo && (reqInfo.path || reqInfo.url)) || '/');
  let target = '/';
  let defaultHost = reqInfo && reqInfo.host ? String(reqInfo.host) : 'localhost';
  if (/^https?:\/\//i.test(rawUrl)) {
    try {
      const parsed = new URL(rawUrl);
      target = (parsed.pathname || '/') + (parsed.search || '');
      if (!reqInfo.host && parsed.host) defaultHost = parsed.host;
    } catch (_) {
      target = '/';
    }
  } else {
    target = rawUrl.startsWith('/') ? rawUrl : `/${rawUrl}`;
  }

  let bodyBytes = null;
  if (bodyInput !== null && bodyInput !== undefined) {
    if (typeof bodyInput === 'string') {
      bodyBytes = encoder.encode(bodyInput);
    } else if (bodyInput instanceof Uint8Array) {
      bodyBytes = bodyInput;
    } else if (bodyInput instanceof ArrayBuffer) {
      bodyBytes = new Uint8Array(bodyInput);
    } else if (ArrayBuffer.isView(bodyInput)) {
      bodyBytes = new Uint8Array(bodyInput.buffer, bodyInput.byteOffset, bodyInput.byteLength);
    }
  }

  const hopByHop = new Set([
    'connection',
    'keep-alive',
    'proxy-connection',
    'transfer-encoding',
    'upgrade',
    'content-length'
  ]);

  const lines = [`${method} ${target} HTTP/1.1`];
  let hasHost = false;
  for (const [name, value] of normalizeHeaderEntries(reqInfo && reqInfo.headers)) {
    const lower = name.toLowerCase();
    if (hopByHop.has(lower)) continue;
    if (lower === 'host') hasHost = true;
    lines.push(`${name}: ${value}`);
  }
  if (!hasHost) {
    lines.push(`Host: ${defaultHost}`);
  }
  lines.push('Connection: close');
  if (bodyBytes && bodyBytes.length > 0) {
    lines.push(`Content-Length: ${bodyBytes.length}`);
  }
  const headBytes = encoder.encode(lines.join('\r\n') + '\r\n\r\n');
  return bodyBytes && bodyBytes.length > 0 ? concatBytes(headBytes, bodyBytes) : headBytes;
}

function indexOfCRLFCRLF(buf) {
  for (let i = 0; i <= buf.length - 4; i++) {
    if (buf[i] === 13 && buf[i + 1] === 10 && buf[i + 2] === 13 && buf[i + 3] === 10) {
      return i;
    }
  }
  return -1;
}

function indexOfCRLF(buf, start = 0) {
  for (let i = start; i <= buf.length - 2; i++) {
    if (buf[i] === 13 && buf[i + 1] === 10) {
      return i;
    }
  }
  return -1;
}

function createHttpResponseParser(opts = {}) {
  const method = String(opts.method || 'GET').toUpperCase();
  const onHeaders = typeof opts.onHeaders === 'function' ? opts.onHeaders : () => {};
  const onBodyChunk = typeof opts.onBodyChunk === 'function' ? opts.onBodyChunk : () => {};
  const onEnd = typeof opts.onEnd === 'function' ? opts.onEnd : () => {};
  const onError = typeof opts.onError === 'function' ? opts.onError : () => {};

  let buffer = new Uint8Array(0);
  let headersDone = false;
  let finished = false;
  let bodyMode = 'eof'; // 'none' | 'length' | 'chunked' | 'eof'
  let remainingLength = 0;

  // Chunked decoder state: 'size' | 'data' | 'data-crlf' | 'trailers'
  let chunkState = 'size';
  let chunkRemaining = 0;

  const finish = () => {
    if (finished) return;
    finished = true;
    onEnd();
  };

  const fail = (err) => {
    if (finished) return;
    finished = true;
    onError(err instanceof Error ? err : new Error(String(err)));
  };

  const processBody = () => {
    if (finished) return;
    if (bodyMode === 'none') {
      buffer = new Uint8Array(0);
      finish();
      return;
    }
    if (bodyMode === 'eof') {
      if (buffer.length > 0) {
        const out = buffer;
        buffer = new Uint8Array(0);
        onBodyChunk(out);
      }
      return;
    }
    if (bodyMode === 'length') {
      if (remainingLength === 0) {
        buffer = new Uint8Array(0);
        finish();
        return;
      }
      if (buffer.length === 0) return;
      const take = Math.min(remainingLength, buffer.length);
      const out = buffer.subarray(0, take);
      buffer = buffer.subarray(take);
      remainingLength -= take;
      if (out.length > 0) onBodyChunk(out);
      if (remainingLength === 0) finish();
      return;
    }
    if (bodyMode === 'chunked') {
      while (!finished) {
        if (chunkState === 'size') {
          const lineEnd = indexOfCRLF(buffer);
          if (lineEnd === -1) return;
          const rawLine = decoder.decode(buffer.subarray(0, lineEnd));
          buffer = buffer.subarray(lineEnd + 2);
          const semi = rawLine.indexOf(';');
          const hex = (semi >= 0 ? rawLine.slice(0, semi) : rawLine).trim();
          const size = parseInt(hex, 16);
          if (!Number.isFinite(size) || size < 0) {
            fail(new Error(`Invalid HTTP chunk size: "${rawLine}"`));
            return;
          }
          if (size === 0) {
            chunkState = 'trailers';
            continue;
          }
          chunkRemaining = size;
          chunkState = 'data';
        } else if (chunkState === 'data') {
          if (buffer.length === 0) return;
          const take = Math.min(chunkRemaining, buffer.length);
          const out = buffer.subarray(0, take);
          buffer = buffer.subarray(take);
          chunkRemaining -= take;
          if (out.length > 0) onBodyChunk(out);
          if (chunkRemaining === 0) {
            chunkState = 'data-crlf';
          } else {
            return;
          }
        } else if (chunkState === 'data-crlf') {
          if (buffer.length < 2) return;
          if (buffer[0] !== 13 || buffer[1] !== 10) {
            fail(new Error('Invalid HTTP chunk terminator'));
            return;
          }
          buffer = buffer.subarray(2);
          chunkState = 'size';
        } else if (chunkState === 'trailers') {
          // Trailers end with an empty line (\r\n)
          if (buffer.length >= 2 && buffer[0] === 13 && buffer[1] === 10) {
            buffer = buffer.subarray(2);
            finish();
            return;
          }
          const endIdx = indexOfCRLFCRLF(buffer);
          if (endIdx === -1) return;
          buffer = buffer.subarray(endIdx + 4);
          finish();
          return;
        }
      }
    }
  };

  return {
    push(chunk) {
      if (finished || !chunk || chunk.length === 0) return;
      const bytes = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
      buffer = buffer.length === 0 ? bytes : concatBytes(buffer, bytes);

      if (!headersDone) {
        const hdrEnd = indexOfCRLFCRLF(buffer);
        if (hdrEnd === -1) return;
        const headerText = decoder.decode(buffer.subarray(0, hdrEnd));
        buffer = buffer.subarray(hdrEnd + 4);

        const lines = headerText.split('\r\n');
        const statusLine = lines[0] || '';
        const statusMatch = /^HTTP\/\d+\.\d+\s+(\d{3})(?:\s+(.*))?$/i.exec(statusLine);
        if (!statusMatch) {
          fail(new Error(`Invalid HTTP status line: "${statusLine}"`));
          return;
        }
        const status = Number(statusMatch[1]);
        const statusText = statusMatch[2] || '';
        const headers = [];
        let contentLength = null;
        let isChunked = false;

        for (let i = 1; i < lines.length; i++) {
          const line = lines[i];
          const colon = line.indexOf(':');
          if (colon <= 0) continue;
          const name = line.slice(0, colon).trim();
          const value = line.slice(colon + 1).trim();
          headers.push([name, value]);
          const lower = name.toLowerCase();
          if (lower === 'transfer-encoding' && /\bchunked\b/i.test(value)) {
            isChunked = true;
          } else if (lower === 'content-length' && /^\d+$/.test(value)) {
            contentLength = Number(value);
          }
        }

        if (method === 'HEAD' || (status >= 100 && status < 200) || status === 204 || status === 304) {
          bodyMode = 'none';
        } else if (isChunked) {
          bodyMode = 'chunked';
        } else if (contentLength !== null) {
          bodyMode = 'length';
          remainingLength = contentLength;
        } else {
          bodyMode = 'eof';
        }

        headersDone = true;
        onHeaders({ status, statusText, headers });
      }

      processBody();
    },

    eof() {
      if (finished) return;
      if (!headersDone) {
        fail(new Error('Unexpected EOF before HTTP response headers'));
        return;
      }
      if (bodyMode === 'eof') {
        processBody();
        finish();
        return;
      }
      if (bodyMode === 'none' || (bodyMode === 'length' && remainingLength === 0)) {
        finish();
        return;
      }
      fail(new Error('Unexpected EOF in HTTP response body'));
    }
  };
}

function sanitizeFramingHeaders(headers, destination) {
  const entries = normalizeHeaderEntries(headers);
  if (destination !== 'iframe') return entries;

  const out = [];
  for (const [name, value] of entries) {
    const lower = name.toLowerCase();
    if (lower === 'x-frame-options' && /^deny$/i.test(value.trim())) {
      out.push([name, 'SAMEORIGIN']);
      continue;
    }
    if (lower === 'content-security-policy') {
      const relaxed = value.replace(/frame-ancestors\s+'none'/gi, "frame-ancestors 'self'");
      out.push([name, relaxed]);
      continue;
    }
    out.push([name, value]);
  }
  return out;
}

const api = {
  parsePortOrigin,
  serializeHttpRequest,
  createHttpResponseParser,
  sanitizeFramingHeaders
};

if (typeof module === 'object' && module.exports) {
  module.exports = api;
}
root.MohabbatNetBridge = api;
})(typeof globalThis !== 'undefined' ? globalThis : self);
