# Embedded Node.js WASM Runtime (`node.wasm`)

Mohabbat embeds **`node.wasm`** (a pure-Rust, Boa-powered Node.js-compatible runtime built on the custom async `rusticated-rust` sysroot) once inside `MHBTPOOL`—analogous to [`kwemu.wasm`](kwemu.md)—so **any** Mohabbat vegetable (Kabibi, Go apps, Rust apps, or standalone scripts) can execute JavaScript and Node.js workloads natively in WASM across Windows, Linux, macOS, Android, Node.js, and web browsers without external downloads, AArch64 emulation, or native host dependencies.

---

## Design Mandates & Non-Goals

- **Zero WASI, zero WASIX:** `node.wasm` targets `wasm32-rusticated-unknown-unknown` and imports **only** the Rusticated `"env"` ABI (plus optional `kw_host_jit_*`). No WASI/WASIX shims or foreign import namespaces are permitted.
- **Strictly asynchronous host I/O:** All host filesystem, network, timer, TTY, and process operations use Rusticated `Overlapped` completions with full `run()` stack unwinding. No blocking I/O, no `block_on`, no Binaryen Asyncify, no JSPI, and no `SharedArrayBuffer`/COOP/COEP headers.
- **Zero C++ in the runtime:** Built entirely in Rust (`boa_engine` + `rusticated-rust` + pure-Rust crates) with Cargo’s size-optimized release profile (`opt-level = "z"`, `lto = "fat"`, `strip = "symbols"`), keeping the compressed pool footprint small enough (~1.5–3 MB zstd) to live inside every vegetable’s `MHBTPOOL`.
- **Host parity:** Native `zwasm` (`mohabbat/runtime/`), browser JS (`mohabbat/js/browser/index.js`), and Node JS (`mohabbat/js/node/index.js`) hosts execute `node.wasm` identically.
- **Explicit non-goals:**
  - Native `.node` C/C++ addons (`dlopen`/N-API native binaries) are not supported; portable pure-JS npm packages are the target.
  - Full ICU / `Intl` data tables are excluded from the default `MHBTPOOL` build to preserve vegetable size (optional lazy mount if needed later).
  - Nested `WebAssembly.*` execution inside JS guests is deferred out of the initial runtime surface.

---

## Vegetable Packaging & `MHBTPOOL` Integration

Similarly to `kwemu.wasm`, `node.wasm` is compiled once by the Mohabbat builder and stored as a single TOC entry (`"node.wasm"`) inside the shared Zstandard-compressed `MHBTPOOL`:

- **Builder integration (`mohabbat/build/`, `mohabbat/patch_boa.go`):** Fetches upstream `boa-dev/boa` (`v0.21.1`) into `target/boa-upstream`, applies deterministic `rusticated-rust` & linear-memory suspend patches in memory into the gitignored `mohabbat/rusticated-jit/boa` overlay (`ApplyBoaOverlay`, mirroring `ApplyKwemuOverlay` for `kwemu`), compiles `mohabbat/node` targeting `wasm32-rusticated-unknown-unknown` in parallel with `kwemu.wasm`, and packs `"node.wasm"` into `MHBTPOOL` (for both vegetables and the runner).
- **Brot & PAL handoff (`PalAbiTable`):** Brot launchers extract `"node.wasm"` alongside `"kwemu.wasm"` and pass `(node_bytes, node_len)` via `PalAbiTable` (and `ReloadRequest` on in-process reload) to the `zwasm` runtime, or via `nodeWasm` / `params.node` to the Node and browser hosts.
- **Cached module & virtual executable exposure:** Each host runtime exposes the embedded `node.wasm` bytes (zero-copy) at `/.mohabbat/bin/node`, `/usr/bin/node`, and `/bin/node`, prepending `/.mohabbat/bin` to `PATH` so `node`, `which node`, and `#!/usr/bin/env node` resolve automatically without requiring any `--mount` or network fetch. The `node.wasm` module is compiled once on first use and cached (`ensureNodeCompiled` / `cachedNodeModule`), while every invocation instantiates a fresh lightweight `GuestContext`.
- **Process isolation:** Running `node.wasm` as a child WASM process (rather than linking a JS engine into each guest application) gives every vegetable—Go or Rust—full Node.js process semantics (`process.argv`, `process.env`, `process.cwd()`, `process.exit()`, virtual stdio/pipes/PTYs, `SIGINT`/`SIGTERM`, concurrent `node` processes, and complete linear-memory reclamation on exit).

---

## Generic WASM Executable Dispatch (`\x00asm`)

To execute `node.wasm` (and any other Rusticated `.wasm` executable placed in the VFS or mounted via `--mount`/`?mount`), Mohabbat generalizes child executable dispatch across all three hosts (`mohabbat/runtime/src/kwemu_spawn.zig`, `mohabbat/js/browser/index.js`, and `mohabbat/js/node/index.js`):

- **Format-driven detection:** During the existing async `Overlapped`-driven `SpawnProbe` header read (after `PATH` resolution and up to 4 `#!` / `#!/usr/bin/env` shebang hops):
  - **`\x7fELF` (AArch64):** Dispatches to `kwemu.wasm` (existing behavior).
  - **`\x00asm` (`00 61 73 6D`):** Validates that the module imports **only** `"env"` (preserving `zwasm`’s `validateImports` invariant), compiles/caches the `Module` (caching embedded `node.wasm` once on first spawn), and instantiates an isolated child `GuestContext`.
  - **Other formats:** Forwards unchanged to `PalAbiTable.process_spawn`.
- **Isolated `GuestContext` & Virtual I/O:** The spawned WASM child receives its own linear memory, `argv`, `env`, `cwd`, `HandleTable` (wired to virtual pipes, virtual PTYs, null streams, or inherited host handles), `JitSlotHost` (`kw_host_jit_*`), and `ChildProc` exit/signal wiring (`process_wait`, `process_signal`), participating directly in the runtime’s cooperative `run()` stepping loop.
- **Symmetric spawning:** Both root `brain.wasm` and `kwemu.wasm` children can spawn `/bin/node` (and `node.wasm` can spawn `kwemu.wasm`, host processes, or nested `node.wasm` children) through standard `env.process_spawn`.

---

## Boa Register VM & Cooperative Event Loop

`node.wasm` embeds **Boa (`boa_engine` v0.21+)**, whose register-based VM stores all JS activation frames (`Vec<CallFrame>`) and registers/arguments (`Vec<JsValue>`) on the Rust heap in WASM linear memory—decoupled from the WASM call stack.

A single `async_main()` on `rusticated-rust`’s executor (`std::rt`) drives the Node.js event loop:

- **Budgeted VM execution:** Scripts and callbacks run through `Context::run_async_with_budget(budget).await`. Each bytecode opcode decrements the instruction budget; when exhausted, the VM yields cooperatively (`yield_now().await`) so timers, signals, and I/O completions are never starved.
- **Microtask & Promise queue:** A custom `boa_engine::job::JobExecutor` integrates ECMAScript Promise reactions, `queueMicrotask`, and `NativeAsyncJob` futures directly with `std::rt` (no Tokio).
- **Ref-counted handle lifecycle:** Active servers, open sockets, timers, filesystem watchers, and child processes increment an `active_refs` counter (supporting Node’s `.ref()` and `.unref()`). When the VM and microtask queues are empty and `active_refs == 0`, the loop emits `beforeExit` / `exit` and terminates cleanly.
- **Clean control-inversion idle:** Whenever all pending work is waiting on host `Overlapped` completions, every Rust `Future` returns `Poll::Pending` and `run()` unwinds completely back to the Mohabbat host.

---

## Dual-Mode Asynchronous & Synchronous I/O Bridge

`node.wasm` supports **both** asynchronous and synchronous Node.js APIs on top of Mohabbat’s strictly asynchronous `Overlapped` ABI without Binaryen Asyncify:

### Asynchronous Path
- Applies to `node:fs/promises`, callback-based `fs.readFile(path, cb)`, `node:net`, `node:http`/`https`, `node:dns`, `node:child_process.spawn`, `fetch`, timers, and streams.
- Native bindings spawn a `rusticated-rust` async task (`std::fs`, `std::net`, `std::process`, `std::time`) and return a `Promise` or handle object immediately without pausing the VM.
- On `Overlapped` completion, the event loop resolves/rejects the `Promise` or queues the Node `(err, value)` callback on the next JS turn.

### Synchronous Path (Linear-Memory VM Suspend / Resume)
- Applies to `fs.readFileSync`, `fs.writeFileSync`, `fs.statSync`, `fs.readdirSync`, `fs.realpathSync`, CommonJS `require()`, and `child_process.spawnSync`.
- **Mechanism:**
  - The synchronous native binding constructs the **same** `rusticated-rust` async `Future` used by the async path, stores `Pin<Box<dyn Future<Output = JsResult<JsValue>>>>` in a `PendingSyncIo` slot on `Context`, and returns a `Suspend` sentinel.
  - Inside `run_async_with_budget`, immediately after a native call returns `Suspend`, the VM loop `.await`s `PendingSyncIo` directly inside the `async fn`.
  - `.await`ing suspends the Rust `Future` and unwinds `run()` to Mohabbat while Boa’s `vm.frames` and `vm.stack` remain intact in linear memory. Upon `Overlapped` completion, `run()` re-enters, writes the resolved `JsValue` (or thrown `JsError`) into the caller’s destination register, and resumes at the exact `pc`.
- **Self-hosted higher-order builtins:** Because Boa implements higher-order collection methods in Rust by default, Realm initialization replaces `Array.prototype.{map,forEach,filter,reduce,some,every,find,flatMap}` and `Map`/`Set.prototype.forEach` with lightweight self-hosted JS equivalents. This keeps calls like `files.map(f => fs.readFileSync(f))` inside `run_async_with_budget` at Rust call depth `1` so they suspend and resume cleanly.
- **Reentrant boundary invariant:** If synchronous I/O is attempted across an intervening synchronous Rust builtin frame (e.g., inside a `JSON.parse` reviver, a `Proxy` trap, or `String.prototype.replace` callback), the native binding detects `vm_reentrancy_depth > 1` and throws an explicit `ERR_SYNC_IO_IN_REENTRANT_CALLBACK` error instead of blocking.

---

## Rusticated Native Primitives & Node.js Stdlib Split

The runtime separates a narrow, `rusticated-rust`-backed native surface (`__rusticated.*`) from high-level Node.js semantics written in bundled JS (minified/pre-compiled into `node.wasm`):

### Native Binding Surface (`__rusticated.*`)

| Binding | `rusticated-rust` / Pure-Rust Backing | Node.js & Web Consumers |
| --- | --- | --- |
| `__rusticated.fs` | `std::fs`, `watch_read` | `node:fs`, `node:fs/promises` (sync via `Suspend` + async) |
| `__rusticated.net` | `std::net` (TCP/UDP/DNS) + pure-Rust `rustls` verified via `"env".net_cert_verify` | `node:net`, `node:dgram`, `node:dns`, `node:tls`, `node:http`, `node:https`, `fetch` |
| `__rusticated.process` | `std::process`, `std::env`, `std::signal`, `std::tty` | `process`, `node:child_process`, `node:tty`, stdio streams |
| `__rusticated.time` | `std::time` (clock + async timers & cancel) | `setTimeout`, `setInterval`, `setImmediate`, `performance.now()`, `process.hrtime` |
| `__rusticated.sys` | `std::system_info` (`AbiPlatformInfo`) | `node:os` (`platform`, `arch`, `homedir`, `tmpdir`, `hostname`, `EOL`) |
| `__rusticated.crypto` | Pure-Rust `RustCrypto` (`sha2`, `hmac`, `aes-gcm`, `ed25519`) + `getrandom` (`"env".get_random`) | `node:crypto`, `crypto.getRandomValues`, `crypto.subtle` |
| `__rusticated.zlib` | Pure-Rust `miniz_oxide` / `flate2` / `brotli` | `node:zlib` |

### Browser Virtual Network Integration
Because `__rusticated.net` routes through `std::net` → Rusticated `net_open`/`net_accept`, running `http.createServer(...).listen(port)` in a browser vegetable automatically exposes `https://<port>.kabi.bi/` over Mohabbat’s [Browser Virtual Network](browser-net.md) with zero Node-layer special casing.

### Bundled JS Stdlib & WinterTC Globals
- **WinterTC / Web globals** (reusing `boa_runtime` / `boa_wintertc` where compatible, wired to `__rusticated.*`): `console`, `TextEncoder`/`TextDecoder`, `URL`/`URLSearchParams`, `AbortController`/`AbortSignal`, `structuredClone`, `atob`/`btoa`, `Event`/`EventTarget`, `ReadableStream`/`WritableStream`, `fetch`/`Headers`/`Request`/`Response`.
- **Node.js built-ins (`node:*`):** `node:events`, `node:path` (POSIX/Win32), `node:buffer` (`Buffer` over `Uint8Array`), `node:stream`, `node:util`, `node:assert`, `node:querystring`, `node:string_decoder`, `node:timers`, `node:readline`, `node:fs`, `node:fs/promises`, `node:net`, `node:http`, `node:https`, `node:child_process`, `node:os`, `node:crypto`, `node:zlib`, `node:process`, `node:tty`, `node:module`.

---

## Module System (CommonJS & ESM)

- **ESM (`import` / `export` / top-level `await`):** Wired to Boa’s `ModuleLoader` trait over async `std::fs`, handling `node:*` built-ins, relative specifiers, `package.json` `"exports"`/`"imports"`, and `node_modules` resolution.
- **CommonJS (`require()`, `module.exports`, `__filename`, `__dirname`):** Implemented in JS (mirroring Node’s CJS loader) over `fs.readFileSync` / `fs.statSync` / `fs.realpathSync`. Because CJS resolution executes as pure JS calling leaf sync-I/O natives, it stays at Rust call depth `1` and suspends cleanly through `PendingSyncIo`.
- **Interop:** Supports `.js`, `.cjs`, `.mjs`, `.json`, dynamic `import()`, and `module.createRequire()`.

---

## Optional Flat Register-VM Wasm JIT Tier

Once real workloads are profiled, hot JS loops and functions can be accelerated without introducing C++ or breaking linear-memory pausing by reusing Mohabbat’s existing `kw_host_jit_{caps,compile,free}` ABI (`zwasm.JitSlotHost` and JS host equivalents):

- **Single-frame-deep (`kwemu`-style) dispatch:** JS `CallFrame`s always remain in linear memory; JITted ephemeral `.wasm` modules execute at a fixed WASM call depth of `1` using the existing `(i64, i64, i64, i64) -> i64` `JitSlotHost` signature (`(ctx_ptr, vm_ptr, frame_idx, pc_or_budget) -> exit_status`).
- **Hot-path specialization:** Promotes loop locals to unboxed WASM `i32`/`f64`/`i64` registers, leverages `cap_simd` where applicable, and delegates rare opcodes via `reverse_thunks` `call_indirect` helpers.
- **Pausable exit & deoptimization:** On any guard failure, non-inlined JS call, or synchronous I/O native, the JITted block spills live registers back to `vm.stack[rp..]` and returns an `EXIT_PAUSE` / `EXIT_DEOPT` status to `run_async_with_budget`—preserving zero-Asyncify, zero-cascade-deopt pausing.
- **Browser compile cap:** Emitted ephemeral modules stay `<= 4 KiB` to satisfy Chrome/V8’s synchronous `new WebAssembly.Module` main-thread limit, or use a future async `Overlapped` `jit_compile_async` import backed by `WebAssembly.compile()`.

---

## Delivery Milestones

- **Boa Sysroot Bring-Up:** Compile `boa_engine` (`default-features = false`) against `rusticated-rust` (`wasm32-rusticated-unknown-unknown`), add any minimal `std` shims needed by transitive crates, and run a budgeted async script via `go run . -r`.
- **Suspendable Sync I/O Bridge:** Add `PendingSyncIo` / `Suspend` handling to Boa’s `run_async_with_budget`, self-host higher-order `Array`/`Map`/`Set` builtins in JS, and verify `fs.readFileSync()` + `files.map(fs.readFileSync)` across native `zwasm`, browser, and Node hosts.
- **WASM Executable Dispatch:** Implement `\x00asm` child-WASM detection and instantiation in `kwemu_spawn.zig`, `mohabbat/js/browser/index.js`, and `mohabbat/js/node/index.js`; pack `node.wasm` into `MHBTPOOL` and expose `/bin/node` across all vegetables.
- **Core Node Stdlib & Module Loader:** Build `__rusticated.{fs,process,time,sys}`, core `node:*` modules (`fs`, `path`, `buffer`, `events`, `stream`, `process`, `os`, `child_process`), CommonJS `require()`, and ESM `ModuleLoader`.
- **Networking, TLS & Crypto Stack:** Add `__rusticated.{net,crypto,zlib}` with `node:net`, `node:http`/`https`, `fetch`, `node:crypto`, and `node:zlib`, including `<port>.kabi.bi` verification on browser vegetables.
- **Flat Register-VM Wasm JIT:** Profile CPU-bound JS workloads and implement the `kwemu`-style hot-loop/function WASM emitter over `kw_host_jit_*`.
