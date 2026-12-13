# 14 Browser Cross-Tab TCP & Subdomain HTTP Exposure (`browser-network`)

**Related:** [2 Browser Host](./2-browser.md) · [13 HTML Polyglot Vegetables](./13-html.md)

---

## 1. Goal & Scope

Extend the browser `washmhost` virtual network (`mohabbat/washmhost/js/browser/index.js`) from single-tab loopback into a browser-session-wide virtual TCP fabric with direct browser HTTP access:

1. **Cross-tab virtual TCP (`localhost:<port>` / `127.0.0.1:<port>` / `::1` / `10.0.0.1`):** Any vegetable running in a browser tab can listen on a local TCP port and accept connections from any other vegetable running in another tab on the same origin—working for arbitrary TCP protocols (HTTP, raw sockets, RPC), not only HTTP.
2. **Direct browser HTTP access (`https://<port>.kabi.bi/...`):** Any HTTP server listening inside a vegetable on `https://kabi.bi` is reachable directly from the browser's address bar at `https://<port>.kabi.bi/`, serving unmodified HTML, JS, CSS, binary assets, and streaming responses (chunked / SSE) straight from the guest's Rusticated `net_open` / `net_accept` / `read` / `write` ABI.
3. **Graceful fallback off `kabi.bi`:**
   * **Other HTTP/HTTPS origins (e.g., `http://127.0.0.1:8080`, self-hosted domains):** Cross-tab virtual TCP over `BroadcastChannel` still works (e.g., `curl.html` in Tab B can reach `server.html` in Tab A). Subdomain HTTP exposure (`<port>.kabi.bi`) is specific to `kabi.bi` (or a configured wildcard base domain).
   * **`file://` polyglots:** Browsers assign each `file://` tab an opaque (`null`) origin and isolate `BroadcastChannel` across tabs, so `washmhost` falls back cleanly to the existing single-tab in-memory loopback in `createBrowserVirtualNet`.

**Explicit non-goals:**
* No Service Worker on `https://kabi.bi` itself (a flat `BroadcastChannel` suffices; `kabi.bi` only hosts a tiny static `bridge.html`).
* No `window.open()` popup workarounds (blocked by browsers without user gestures) and no Shadow DOM / `innerHTML` HTML-stuffing (breaks `<script>` execution, `<head>` metadata, and `document.write`).
* No WebSocket (`ws://`/`wss://`) interception on `https://<port>.kabi.bi` (Service Workers only intercept HTTP `fetch` events).

---

## 2. Architectural Overview

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Origin: https://kabi.bi  (NO Service Worker required)                    │
│                                                                           │
│  ┌─────────────────────┐        ┌─────────────────────┐                   │
│  │  Tab A: server.html │        │  Tab B: curl.html   │                   │
│  │  washmhost (listen  │        │  washmhost (connect │                   │
│  │  127.0.0.1:8080)    │        │  127.0.0.1:8080)    │                   │
│  └──────────┬──────────┘        └──────────┬──────────┘                   │
│             │                              │                              │
│             └──────────────┬───────────────┘                              │
│                            ▼                                              │
│              BroadcastChannel("mohabbat-net-v1")                          │
│                            ▲                                              │
│                            │                                              │
│             ┌──────────────┴───────────────┐                              │
│             │ hidden <iframe               │  postMessage (origin-checked)│
│             │   src="https://kabi.bi/      │◄────────────────────────┐    │
│             │        bridge.html">         │                         │    │
│             └──────────────────────────────┘                         │    │
└──────────────────────────────────────────────────────────────────────┼────┘
                                                                       │
┌──────────────────────────────────────────────────────────────────────┼────┐
│  Origin: https://8080.kabi.bi                                        │    │
│                                                                      │    │
│  ┌────────────────────────────┐   MessagePort   ┌─────────────────┐  │    │
│  │  Service Worker (/sw.js)   │◄───────────────►│ Outer Shell Tab │──┘    │
│  │  - Pool of cooperating     │  (brother pool) │ - hidden bridge │       │
│  │    bridge clients          │                 │   iframe        │       │
│  │  - Warm: proxy HTTP via    │                 │ - full-viewport │       │
│  │    any live bridge port    │                 │   inner iframe  │       │
│  │  - Cold: serve outer shell │                 │   (same origin) │       │
│  └─────────────┬──────────────┘                 │ - title/favicon │       │
│                │ warm FetchEvent                │   + URL sync    │       │
│                ▼                                └────────▲────────┘       │
│  ┌────────────────────────────┐                          │                │
│  │  Inner <iframe>            │  same-origin DOM access  │                │
│  │  (unmodified guest HTTP    ├──────────────────────────┘                │
│  │   HTML / CSS / JS / PNG)   │                                           │
│  └────────────────────────────┘                                           │
└───────────────────────────────────────────────────────────────────────────┘
```

Because `https://8080.kabi.bi` and `https://kabi.bi` are **cross-origin** (same site, different origin), they cannot share a `BroadcastChannel` directly. The hidden `https://kabi.bi/bridge.html` iframe inside each `8080.kabi.bi` outer shell tab bridges the two origins via `window.postMessage`, while `https://8080.kabi.bi` and `https://kabi.bi` share the same `kabi.bi` eTLD+1 site so same-site storage partitioning aligns `bridge.html` with top-level `kabi.bi` tabs.

---

## 3. Layer 1: Cross-Tab Virtual TCP (`BroadcastChannel`)

### 3.1 Extending `createBrowserVirtualNet`

Today, `createBrowserVirtualNet(fetchImpl)` in `mohabbat/washmhost/js/browser/index.js` keeps `listenersByPort` private to each `washmhost()` instance. To connect tabs while preserving the async overlapped ABI (`net_open`, `net_accept`, `read`, `write`, `handle_close`):

* **Channel name:** `BroadcastChannel('mohabbat-net-v1')` when `typeof BroadcastChannel === 'function'` and `location.origin !== 'null'` (non-opaque origin).
* **Node identity:** Each `washmhost` instance generates a random `nodeId` (e.g., `crypto.randomUUID()`).
* **Local-first resolution:**
  1. When connecting to `loopback` (`127.0.0.1` / `::1`) or `own` (`10.0.0.1`), `virtualNet.open()` checks local `listenersByPort` first (zero serialization overhead for in-tab loopback).
  2. If no local listener matches, it sends a `connect-req` over `BroadcastChannel` for `(port, scope)` and awaits `connect-ack` / `connect-err` with a bounded discovery timeout (e.g., `250ms`), returning `ECONNREFUSED` if no tab accepts.
* **Cross-tab bind conflict (`EADDRINUSE`):**
  * When listening on an explicit `port > 0`, `virtualNet.open()` checks local `listenersByPort` and probes the channel (`bind-probe` / `bind-conflict` or `navigator.locks` keyed by `mohabbat-net-port-<port>-<scope>`).
  * `navigator.locks` (where available) gives race-free exclusive port ownership with automatic release on tab crash or close, without waiting for timeouts. Where `navigator.locks` is unavailable (e.g., unit tests or older runtimes), fall back to a short `bind-probe` window.
* **Virtual stream framing over `BroadcastChannel`:**
  * Each remote connection gets a unique `connId`.
  * Messages carry `{ type, connId, from, to, ... }` so non-participating tabs discard them in O(1):
    * `connect-req`: `{ connId, from, port, scope }`
    * `connect-ack`: `{ connId, from, to }`
    * `connect-err`: `{ connId, from, to, code }` (`ECONNREFUSED`, `ECONNABORTED`)
    * `data`: `{ connId, from, to, seq, payload: Uint8Array }` (ordered per direction by monotonic `seq`)
    * `eof`: `{ connId, from, to }` (half-close write side)
    * `close`: `{ connId, from, to }` (full teardown)
  * On the listening tab, an accepted remote `connId` wraps a `createByteChannel()` pair and passes `serverEnd` into `listener.enqueueClient(serverEnd)` — identical to local loopback, requiring **zero** changes to guest WASM code or Rusticated ABI handlers.
  * On `pagehide` / `beforeunload` / `host.terminate()`, the tab closes all local listeners and broadcasts `close` for active remote `connId`s so peer reads observe EOF cleanly.

---

## 4. Layer 2: Browser HTTP Exposure (`https://<port>.kabi.bi/`)

### 4.1 Wildcard Subdomain & Static Infrastructure

* **DNS & TLS:** Wildcard `*.kabi.bi` DNS + TLS certificate.
* **Subdomain matching:** Only numeric port subdomains matching `^([1-9][0-9]{0,4})\.kabi\.bi$` with `1 <= port <= 65535` are routed to the port-proxy bootstrap handler. Named subdomains (e.g., `assets.kabi.bi`) are unaffected.
* **Minimal static assets:**
  1. `https://kabi.bi/bridge.html` — tiny static HTML/JS page on the main origin (cached normally; no `kabi.bi` Service Worker needed).
  2. `https://<port>.kabi.bi/sw.js` — subdomain Service Worker script.
  3. `https://<port>.kabi.bi/*` (server-side fallback before SW activation) — returns the outer shell HTML so a cold first hit to any path (e.g., `https://8080.kabi.bi/docs/index.html`) installs `/sw.js`, establishes the bridge, and loads the exact requested path.

### 4.2 `https://kabi.bi/bridge.html`

* Embedded as a hidden `<iframe>` inside every `<port>.kabi.bi` outer shell tab.
* Validates `event.origin` on every `message` event against `^https://([1-9][0-9]{0,4})\.kabi\.bi$` (plus optional dev override on `localhost`).
* Extracts the target `port` from `event.origin` (not trusting an arbitrary port claimed in the payload) so `8080.kabi.bi` can only talk to port `8080`.
* Connects to `BroadcastChannel('mohabbat-net-v1')` on `https://kabi.bi` and translates HTTP proxy requests from the outer shell into virtual TCP connections (`connect-req` / `data` / `eof` / `close`) targeting `port` on `loopback`/`any`.

### 4.3 Subdomain Service Worker (`<port>.kabi.bi/sw.js`) & Cooperating Brothers

* **Bridge client pool ("cooperating brothers"):**
  * Every open outer shell tab on `<port>.kabi.bi` creates a `MessageChannel`, keeps port 1 (connected to its `bridge.html` iframe), and transfers port 2 to `/sw.js` via `navigator.serviceWorker.controller.postMessage({ type: 'register-bridge' }, [port2])`.
  * `/sw.js` maintains a `Set` of live bridge ports. All open tabs on `<port>.kabi.bi` cooperate: if one tab closes or its bridge stops responding, `/sw.js` removes that port and transparently routes new requests through any remaining live brother.
* **Fetch routing:**
  1. **Bypass internal bootstrap assets:** Requests for `/sw.js` itself pass through to the network.
  2. **Warm path (at least one live bridge port exists):**
     * Select an active bridge port (round-robin or MRU) and forward the serialized `FetchEvent.request` (method, path + query, headers, and streamed/buffered body).
     * Construct and return a `new Response(readableStream, { status, statusText, headers })` directly from the guest's HTTP/1.1 response bytes — **without modifying HTML, JS, CSS, or binary payloads**.
     * If `event.request.destination === 'iframe'` (loading inside the outer shell), strip or relax `X-Frame-Options: DENY` and `Content-Security-Policy` `frame-ancestors 'none'` so the guest page is not blocked from rendering inside its same-origin shell frame.
  3. **Cold-start path (zero live bridge ports):**
     * If `event.request.mode === 'navigate'` and `event.request.destination !== 'iframe'`, return the **outer shell HTML** (which will mount `bridge.html`, register its bridge port with `/sw.js`, and immediately load the requested URL into its full-viewport inner `<iframe>` via the warm path).
     * If `event.request.destination === 'iframe'` (preventing recursive shell-inside-shell nesting) or non-navigation asset/API fetch with no bridge available, return `503 Service Unavailable` with a concise message instructing the user to reload or open the port tab.

### 4.4 Outer Shell Page (`<port>.kabi.bi`)

When a user navigates cold to `https://8080.kabi.bi/some/path?x=1#top`:

1. **SW bootstrap:** Checks `navigator.serviceWorker.register('/sw.js', { scope: '/' })` and waits until the SW is active and controlling the page (reloading once if needed on the very first visit when `navigator.serviceWorker.controller` is `null`).
2. **Bridge setup:** Creates `<iframe src="https://kabi.bi/bridge.html" hidden>`, waits for its ready handshake (verifying `event.origin === 'https://kabi.bi'`), and registers a `MessageChannel` port with the active SW.
3. **Full-viewport inner `<iframe>`:** Creates `<iframe id="app">` styled `position:fixed; inset:0; width:100%; height:100%; border:0;` and sets `src = location.pathname + location.search + location.hash`.
   * Because the outer shell has already registered its bridge port, this inner frame request hits the SW's **warm path** and receives the guest server's exact response (HTML page, JSON, image, PDF, etc.).
4. **Same-origin Title, Favicon, and URL Sync:**
   * Since both outer shell and inner `<iframe>` share origin `https://<port>.kabi.bi`, the outer shell has full access to `appFrame.contentDocument` and `appFrame.contentWindow`.
   * **On every `appFrame` `'load'` event:**
     * **Title:** Mirror `innerDoc.title` to `document.title` when non-empty.
     * **Favicon:** Query `innerDoc.head?.querySelector('link[rel~="icon"]')`, resolve `href` against `innerDoc.baseURI`, and mirror onto the outer `<link rel="icon">`. When the guest omits an explicit `<link rel="icon">`, leave the outer shell without a hardcoded icon so `/favicon.ico` resolves naturally through the SW.
     * **Dynamic updates:** Attach a `MutationObserver` to `innerDoc.head` (`{ childList: true, subtree: true, characterData: true, attributes: true }`) to propagate SPA `<title>` and favicon changes in real time; disconnect the previous observer before attaching a new one on subsequent navigations.
     * **Address bar sync:** Call `window.history.replaceState(null, '', appFrame.contentWindow.location.href)` on `load`, and wrap `appFrame.contentWindow.history.pushState` / `replaceState` so client-side router transitions keep the browser address bar and reload URL accurate.
5. **Recursion guard:** If the outer shell ever detects `window.top !== window`, it aborts mounting a nested shell and renders a plain error instead.

---

## 5. Layer 3: HTTP/1.1 ↔ Virtual TCP Translation

The HTTP-to-TCP translator (living in `bridge.html` or a shared module bundled with `washmhost`) converts browser `Request` objects into raw HTTP/1.1 bytes written to the guest's virtual TCP socket and parses raw HTTP/1.1 response bytes back into streaming `Response` metadata + body chunks:

* **Request serialization:**
  * Request line: `<METHOD> <pathname + search> HTTP/1.1\r\n`
  * Headers: `Host: <port>.kabi.bi` (or `localhost:<port>`), all safe request headers from `FetchEvent.request.headers`, `Connection: close` (simplifies per-request socket lifecycle cleanly), and `Content-Length` (or `Transfer-Encoding: chunked` for streamed bodies).
  * Body bytes written through the virtual TCP stream, followed by `eof` (half-close) when the request body finishes.
* **Response parsing & streaming:**
  * Incrementally buffer until `\r\n\r\n` to parse status code, status text, and headers (preserving repeated headers such as `Set-Cookie` where allowed).
  * Stream response body bytes into the `FetchEvent` `Response`'s `ReadableStream` as they arrive from the guest:
    * `Transfer-Encoding: chunked`: decode chunk sizes and emit each decoded slice immediately (supporting SSE / `text/event-stream` and progressive HTML).
    * `Content-Length: N`: emit bytes until `N` bytes are delivered, then close the stream.
    * Neither (`Connection: close`): emit bytes until guest TCP `eof`/`close`.
  * Handle bodyless statuses (`1xx`, `204`, `304`, and `HEAD` responses) without waiting for body bytes.
* **Error responses:**
  * `ECONNREFUSED` (no vegetable listening on `<port>`): return `502 Bad Gateway` with a clean diagnostic page naming the port and explaining how to start a listener on `kabi.bi`.
  * Bridge/guest timeout or abrupt reset before response headers: return `504 Gateway Timeout` / `502 Bad Gateway`.

---

## 6. Security & Browser Constraints

* **Port-scoped origin isolation:** `bridge.html` derives the allowed TCP port strictly from `event.origin` (`^https://([1-9][0-9]{0,4})\.kabi\.bi$`). A page on `8080.kabi.bi` cannot probe or connect to port `3000`.
* **No cross-site exposure:** `bridge.html` rejects `postMessage` from any origin outside numeric `*.kabi.bi` subdomains, and the outer shell rejects messages from any origin other than `https://kabi.bi`.
* **Same-site storage partitioning:** Because `<port>.kabi.bi` and `kabi.bi` share the same eTLD+1 (`kabi.bi`), `BroadcastChannel` inside the embedded `kabi.bi/bridge.html` iframe shares the same partition as top-level `kabi.bi` tabs. Verify this explicitly across Chromium, Firefox, and Safari during E2E testing.
* **Browser limitations:**
  * **WebSockets:** `ws://`/`wss://` upgrades bypass Service Worker `fetch` handlers and are not supported over `<port>.kabi.bi`.
  * **`file://`:** Cross-tab `BroadcastChannel` is isolated by opaque `null` origins; single-tab loopback continues to work.
  * **Last-shell-closed edge case:** If a user closes all HTML shell tabs for `8080.kabi.bi` while leaving only a standalone raw-asset tab (e.g., an image opened directly) open, subsequent fetches from that asset tab have no live bridge until a shell tab is opened or reloaded.

---

## 7. Affected Files & Deployment Assets

| File / Asset | Responsibility |
|---|---|
| `mohabbat/washmhost/js/browser/index.js` | Extend `createBrowserVirtualNet` with optional `BroadcastChannel('mohabbat-net-v1')` cross-tab listener discovery, `navigator.locks` port-conflict checks, and framed remote TCP streams; preserve single-tab fallback on `file://`. |
| `mohabbat/washmhost/js/browser/net-bridge.js` (or bundled helper) | Shared HTTP/1.1 request serializer & streaming response parser used by `bridge.html` and unit tests. |
| `release/site/bridge.html` (staged to `release/dist/bridge.html`) | Static `https://kabi.bi/bridge.html` iframe endpoint bridging `postMessage` ↔ `BroadcastChannel('mohabbat-net-v1')`. |
| `release/site/port-proxy/` (`sw.js`, `shell.html`) | Subdomain Service Worker (cooperating bridge pool, warm/cold routing, framing header relaxation) and outer shell (SW registration, hidden `bridge.html`, full-viewport inner `<iframe>`, title/favicon `MutationObserver`, URL sync). |
| `release/main.go` | Stage `bridge.html` into `release/dist/` (and package/deploy subdomain Worker assets for `*.kabi.bi`). |
| `mohabbat/washmhost/js/browser/index.test.js` (or `browser-network.test.js`) | Unit tests for cross-tab `BroadcastChannel` TCP, `EADDRINUSE` / `ECONNREFUSED`, HTTP/1.1 framing, and SW warm/cold/failover behavior. |

---

## 8. Verification & Test Plan

1. **Cross-tab virtual TCP unit tests (`node --test`):**
   * Instantiate two independent `washmhost` instances wired to a shared in-memory `BroadcastChannel` mock.
   * Instance A listens on `127.0.0.1:8080` (`net_open` listen + `net_accept`); Instance B connects (`net_open` connect) and exchanges bidirectional byte streams (`read`/`write`) and clean half-close/close.
   * Verify `EADDRINUSE` when Instance B attempts to bind the same `(port, scope)`, and `ECONNREFUSED` when no listener exists.
   * Verify fallback to local-only loopback when `BroadcastChannel` is absent or origin is `null` (`file://`).
2. **HTTP/1.1 translation unit tests (`node --test`):**
   * Request serialization with query strings, custom headers, and `POST` bodies.
   * Incremental response parsing for `Content-Length`, `Transfer-Encoding: chunked` (including split chunk headers across TCP packets), EOF-terminated bodies, `204`/`304`/`HEAD`, and `ECONNREFUSED` → `502`.
3. **Subdomain Service Worker & outer shell unit tests (`node --test`):**
   * Cold navigation returns outer shell; warm navigation and subresource fetches proxy unmodified bytes through an active bridge port.
   * Cooperating brothers failover: closing bridge port 1 transparently routes subsequent requests through bridge port 2.
   * Recursion guard prevents nested shells when `destination === 'iframe'`; `X-Frame-Options: DENY` is relaxed for inner-frame responses.
   * Origin validation in `bridge.html` rejects non-numeric subdomains and unrelated origins.
4. **End-to-end browser verification (CDP / Playwright against local test host + `*.kabi.bi`):**
   * Run `server.html` in Tab 1 listening on `127.0.0.1:8080` and `curl.html` in Tab 2 fetching `http://127.0.0.1:8080/` → assert expected body.
   * Navigate directly to `https://8080.kabi.bi/` (cold start) → assert SW installs, outer shell mounts hidden `bridge.html` and full-viewport inner `<iframe>`, guest HTML/CSS/JS/image render unmodified, and `document.title`, favicon, and URL bar stay synced across in-app navigations.
   * Open a second tab on `https://8080.kabi.bi/other`, close Tab 1, and trigger a fetch in Tab 2 → assert seamless failover to Tab 2's bridge.
