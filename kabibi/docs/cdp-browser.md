# CDP Browser Automation (`web` / `cdp`)

`kabibi/tools/browser/` implements pure-Go Chrome DevTools Protocol (CDP) browser automation over localhost WebSockets (`ws://127.0.0.1:<port>/devtools/page/<targetId>`), exposed through Kabibi's `web` and `cdp` shell builtins (invoked directly or by the AI agent via `run`).

## 1. Process Lifetime & Re-Attachment

Mohabbat enforces cascading child-process shutdown on exit (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` on Windows, `PR_SET_PDEATHSIG` on Linux), whereas browser tabs managed by Kabibi must survive Kabibi exiting:

- **Detached launch:** Launch Chrome/Edge with `CREATE_BREAKAWAY_FROM_JOB | DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP` on Windows (or `Setsid: true` on POSIX), `--user-data-dir=<cache>/kabibi-browser-profile`, and `--remote-debugging-port=0`.
- **Deterministic discovery & re-attachment:** Before spawning, read `<user-data-dir>/DevToolsActivePort` and probe `GET /json/version` on `127.0.0.1:<port>`. If alive, attach directly over HTTP/WebSocket without launching a new process.
- **Tab ownership registry (`kabibi_tabs.json`):** Persisted per browser profile using native OS locks (`registry_lock_windows.go`, `registry_lock_unix.go`), atomic replacement, and per-page nickname markers to repair stale entries across runs.

## 2. Token-Frugal Action Transactions

Every browser action runs as an atomic **Action → Settle → AX/Network Delta** transaction to keep small on-device models fast without dumping raw HTML into context:

- **Settling (`settle.go`):** Waits for SPA hydration and in-flight network requests to settle.
- **AX-tree trimming & diffing (`ax.go`):** Emits compact accessibility-tree deltas rather than full DOM markup.
- **Human-like input (`input.go`):** Clicks land on a truncated-Gaussian point inside the target box (clamped to ±1.8σ, σ = 18% of width/height) rather than dead centre; pointer paths use minimum-jerk easing; a 25–60 ms hover settles before press and switch hold lasts 45–95 ms. Typing inserts per-key jitter, scaled down (×0.5, then ×0.25) for long passages so tools stay responsive.
- **Raw escape hatch (`cdp.go`):** Exposes direct `cdp(method, params)` JSON-RPC alongside high-level navigation, click, type, and screenshot actions.
