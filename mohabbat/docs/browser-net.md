# Browser Virtual Network

Implemented in `mohabbat/js/browser/index.js` and `mohabbat/js/browser/net-bridge.js`. Extends single-tab loopback into a browser-session-wide virtual TCP fabric with direct subdomain HTTP exposure (`https://<port>.kabi.bi/`), requiring zero changes to guest WASM code or the Rusticated `net_open`/`net_accept`/`read`/`write` ABI.

## 1. Layer 1: Cross-Tab Virtual TCP (`BroadcastChannel`)

- **Channel & identity:** Opens `BroadcastChannel('mohabbat-net-v1')` when `typeof BroadcastChannel === 'function'` and `location.origin !== 'null'` (non-opaque origin), with a random per-instance `nodeId`. On `file://` (opaque origin), falls back cleanly to single-tab in-memory loopback.
- **Local-first resolution:** Connections to `127.0.0.1` / `::1` / `10.0.0.1` check local `listenersByPort` first (zero serialization overhead), then broadcast `connect-req` for `(port, scope)` with a bounded discovery timeout (~250 ms), returning `ECONNREFUSED` if no tab accepts.
- **Exclusive port ownership (`EADDRINUSE`):** Listening on explicit `port > 0` acquires `navigator.locks` (`mohabbat-net-port-<port>-<scope>`) for race-free ownership with automatic release on tab crash/close (falling back to a short `bind-probe` window where `navigator.locks` is unavailable).
- **Stream framing:** Connections carry unique `connId` with `{ type, connId, from, to, ... }` frames: `connect-req`, `connect-ack`, `connect-err`, ordered `data` (monotonic `seq` + `Uint8Array`), `eof` (half-close), and `close` (full teardown). Accepted remote streams wrap a `createByteChannel()` pair passed into `listener.enqueueClient()`.
- **Teardown:** `pagehide` / `beforeunload` / `host.terminate()` close local listeners and broadcast `close` for active `connId`s so peer reads observe EOF cleanly.

## 2. Layer 2: Subdomain HTTP Exposure (`https://<port>.kabi.bi/`)

- **Origin matching (`parsePortOrigin` in `net-bridge.js`):** Accepts `^https://([1-9][0-9]{0,4})\.kabi\.bi$` and dev `^https?://([1-9][0-9]{0,4})\.localhost(?::\d+)?$` with `1 <= port <= 65535`. Named subdomains (`assets.kabi.bi`) are unaffected.
- **`https://kabi.bi/bridge.html`:** Embedded as a hidden iframe inside each `<port>.kabi.bi` outer shell tab. Validates `event.origin`, derives target `port` strictly from `event.origin` (never trusting payload-claimed ports), and bridges `postMessage` HTTP requests onto `BroadcastChannel('mohabbat-net-v1')`.
- **Subdomain Service Worker (`/sw.js`) & cooperating brothers:**
  - Each open `<port>.kabi.bi` outer shell registers a `MessageChannel` port with `/sw.js`. If one tab closes, `/sw.js` routes through any remaining live port.
  - **Warm path (≥1 live port):** Proxies `FetchEvent.request` and returns unmodified `new Response(readableStream, { status, statusText, headers })` (relaxing `X-Frame-Options: DENY` and CSP `frame-ancestors 'none'` when `destination === 'iframe'`).
  - **Cold path (0 live ports):** Top-level navigations receive the outer shell HTML (which registers `/sw.js`, mounts `bridge.html`, and loads the requested URL into a full-viewport same-origin inner `<iframe>`); nested iframe or non-navigation fetches return `503 Service Unavailable`.
- **Outer shell sync:** Mirrors inner `<title>`, `<link rel="icon">` (via `MutationObserver`), and `history.pushState`/`replaceState` into the top-level tab; aborts via recursion guard if `window.top !== window`.
- **Non-goals:** No Service Worker on `https://kabi.bi`, no `window.open()` popups, no HTML rewriting, and no WebSocket (`ws://`/`wss://`) interception through the Service Worker.

## 3. Layer 3: HTTP/1.1 ↔ Virtual TCP (`net-bridge.js`)

`serializeHttpRequest` converts browser `FetchEvent.request` objects into raw HTTP/1.1 bytes (`<METHOD> <path+query> HTTP/1.1`, `Host`, safe headers, `Connection: close`, `Content-Length` or `Transfer-Encoding: chunked`, followed by `eof` half-close) over virtual TCP, and parses raw HTTP/1.1 response bytes back into streaming `Response` metadata and body chunks (including chunked encoding and SSE).
