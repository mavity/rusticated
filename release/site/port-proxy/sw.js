// ─────────────────────────────────────────────────────────────────────────────
// sw.js — Subdomain Service Worker for https://<port>.kabi.bi/
// Maintains a cooperating pool of bridge MessagePorts ("brothers") and proxies
// unmodified HTTP responses from the listening vegetable in kabi.bi.
// ─────────────────────────────────────────────────────────────────────────────

/* global self, Response, ReadableStream, URL */
'use strict';

function sanitizeFramingHeaders(headers, destination) {
  const entries = Array.isArray(headers)
    ? headers.filter((pair) => Array.isArray(pair) && pair.length >= 2).map(([k, v]) => [String(k), String(v)])
    : [];
  if (destination !== 'iframe') return entries;

  const out = [];
  for (const [name, value] of entries) {
    const lower = name.toLowerCase();
    if (lower === 'x-frame-options' && /^deny$/i.test(value.trim())) {
      out.push([name, 'SAMEORIGIN']);
      continue;
    }
    if (lower === 'content-security-policy') {
      out.push([name, value.replace(/frame-ancestors\s+'none'/gi, "frame-ancestors 'self'")]);
      continue;
    }
    out.push([name, value]);
  }
  return out;
}

function createSubdomainServiceWorker(scope = self, options = {}) {
  const bridgePorts = new Set();
  let rrCursor = 0;
  let reqSeq = 1;
  const inflight = new Map(); // id -> { onMessage, port }

  const shellHtmlPromise = typeof options.shellHtml === 'string'
    ? Promise.resolve(options.shellHtml)
    : null;

  const getShellHtml = async () => {
    if (shellHtmlPromise) return shellHtmlPromise;
    try {
      const res = await scope.fetch('/shell.html', { cache: 'no-store' });
      if (res && res.ok) return await res.text();
    } catch (_) {}
    return '<!doctype html><html><head><meta charset="utf-8"><title>Loading...</title></head><body>Reload to connect to kabi.bi bridge.</body></html>';
  };

  const removeBridgePort = (port) => {
    bridgePorts.delete(port);
    for (const [id, entry] of inflight.entries()) {
      if (entry.port === port) {
        inflight.delete(id);
        entry.onDisconnect();
      }
    }
  };

  const registerBridgePort = (port) => {
    if (!port) return;
    bridgePorts.add(port);
    const onMessage = (event) => {
      const msg = event && event.data;
      if (!msg || typeof msg !== 'object') return;
      const entry = inflight.get(msg.id);
      if (entry) entry.onMessage(msg);
    };
    if (typeof port.addEventListener === 'function') {
      port.addEventListener('message', onMessage);
      port.addEventListener('messageerror', () => removeBridgePort(port));
    } else {
      port.onmessage = onMessage;
    }
    if (typeof port.start === 'function') port.start();
  };

  const pickNextPort = (excluded) => {
    const candidates = [];
    for (const p of bridgePorts) {
      if (!excluded.has(p)) candidates.push(p);
    }
    if (candidates.length === 0) return null;
    const picked = candidates[rrCursor % candidates.length];
    rrCursor = (rrCursor + 1) >>> 0;
    return picked;
  };

  const proxyOverBridge = async (request) => {
    const url = new URL(request.url);
    const method = (request.method || 'GET').toUpperCase();
    const path = (url.pathname || '/') + (url.search || '');
    const headers = [];
    if (request.headers && typeof request.headers.entries === 'function') {
      for (const [k, v] of request.headers.entries()) headers.push([k, v]);
    }
    let body = null;
    if (method !== 'GET' && method !== 'HEAD' && typeof request.arrayBuffer === 'function') {
      const ab = await request.arrayBuffer();
      if (ab && ab.byteLength > 0) body = new Uint8Array(ab);
    }

    const tried = new Set();
    while (true) {
      const port = pickNextPort(tried);
      if (!port) {
        return new Response('Bridge disconnected', {
          status: 503,
          statusText: 'Service Unavailable',
          headers: { 'Content-Type': 'text/plain; charset=utf-8' }
        });
      }
      tried.add(port);

      const id = `req-${reqSeq++}`;
      try {
        return await new Promise((resolve, reject) => {
          let headersReceived = false;
          let streamController = null;
          let streamClosed = false;

          const closeStream = () => {
            if (streamClosed) return;
            streamClosed = true;
            inflight.delete(id);
            if (streamController) {
              try { streamController.close(); } catch (_) {}
            }
          };

          const errorStream = (err) => {
            if (streamClosed) return;
            streamClosed = true;
            inflight.delete(id);
            if (streamController) {
              try { streamController.error(err); } catch (_) {}
            } else {
              reject(err);
            }
          };

          inflight.set(id, {
            port,
            onDisconnect: () => {
              if (!headersReceived) {
                reject(new Error('Bridge port disconnected before headers'));
              } else {
                errorStream(new Error('Bridge port disconnected'));
              }
            },
            onMessage: (msg) => {
              if (msg.type === 'http-headers') {
                headersReceived = true;
                const rawHeaders = sanitizeFramingHeaders(msg.headers, request.destination);
                const respHeaders = new Headers();
                for (const [k, v] of rawHeaders) {
                  try { respHeaders.append(k, v); } catch (_) {}
                }
                const stream = new ReadableStream({
                  start(controller) {
                    streamController = controller;
                  },
                  cancel() {
                    streamClosed = true;
                    inflight.delete(id);
                  }
                });
                resolve(new Response(stream, {
                  status: msg.status || 200,
                  statusText: msg.statusText || '',
                  headers: respHeaders
                }));
              } else if (msg.type === 'http-chunk') {
                if (streamController && !streamClosed) {
                  const bytes = msg.chunk instanceof Uint8Array ? msg.chunk : new Uint8Array(msg.chunk);
                  streamController.enqueue(bytes);
                }
              } else if (msg.type === 'http-end') {
                closeStream();
              } else if (msg.type === 'http-error') {
                errorStream(new Error(msg.message || 'Bridge HTTP error'));
              }
            }
          });

          const payload = {
            type: 'http-request',
            id,
            method,
            path,
            host: url.host,
            headers,
            body
          };
          port.postMessage(payload, body ? [body.buffer] : []);
        });
      } catch (_) {
        removeBridgePort(port);
      }
    }
  };

  const handleFetch = (event) => {
    const request = event.request;
    const url = new URL(request.url);
    if (url.origin !== scope.location.origin) return;
    if (url.pathname === '/sw.js' || url.pathname === '/shell.html') {
      return;
    }

    if (bridgePorts.size > 0) {
      event.respondWith(proxyOverBridge(request));
      return;
    }

    if (request.mode === 'navigate' && request.destination !== 'iframe') {
      event.respondWith(
        getShellHtml().then((html) => new Response(html, {
          status: 200,
          headers: { 'Content-Type': 'text/html; charset=utf-8' }
        }))
      );
      return;
    }

    event.respondWith(new Response('No active bridge for this port', {
      status: 503,
      statusText: 'Service Unavailable',
      headers: { 'Content-Type': 'text/plain; charset=utf-8' }
    }));
  };

  const handleMessage = (event) => {
    const data = event && event.data;
    if (!data || typeof data !== 'object') return;
    if (data.type === 'register-bridge' && event.ports && event.ports[0]) {
      registerBridgePort(event.ports[0]);
    }
  };

  return {
    bridgePorts,
    registerBridgePort,
    removeBridgePort,
    handleFetch,
    handleMessage
  };
}

if (typeof self !== 'undefined' && typeof self.addEventListener === 'function' && typeof self.ServiceWorkerGlobalScope !== 'undefined') {
  const sw = createSubdomainServiceWorker(self);
  self.addEventListener('install', (event) => {
    event.waitUntil(self.skipWaiting());
  });
  self.addEventListener('activate', (event) => {
    event.waitUntil(self.clients.claim());
  });
  self.addEventListener('message', sw.handleMessage);
  self.addEventListener('fetch', sw.handleFetch);
}

if (typeof globalThis !== 'undefined') {
  globalThis.createSubdomainServiceWorker = createSubdomainServiceWorker;
}
