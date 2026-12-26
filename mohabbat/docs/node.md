# Embedded Node.js WASM Runtime (`node.wasm`)

Mohabbat embeds **`node.wasm`** (a pure-Rust, Boa-powered Node.js-compatible runtime built on the custom async `rusticated-rust` sysroot) once inside `MHBTPOOL`—analogous to [`kwemu.wasm`](kwemu.md)—so **any** Mohabbat vegetable (Kabibi, Go apps, Rust apps, or standalone scripts) can execute JavaScript and Node.js workloads natively in WASM across Windows, Linux, macOS, Android, Node.js, and web browsers without external downloads, AArch64 emulation, or native host dependencies.

---

## Design Mandates & Explicit Non-Goals

- **Zero WASI, zero WASIX:** `node.wasm` targets `wasm32-rusticated-unknown-unknown` and imports **only** the Rusticated `"env"` ABI (plus optional `kw_host_jit_*`). No WASI/WASIX shims or foreign import namespaces are permitted.
- **Strictly asynchronous host I/O:** All host filesystem, network, timer, TTY, signal, and process operations use Rusticated `Overlapped` completions with full `run()` stack unwinding. No blocking I/O, no `block_on`, no Binaryen Asyncify, no JSPI, and no `SharedArrayBuffer`/COOP/COEP headers.
- **Zero C++ in the runtime:** Built entirely in Rust (`boa_engine` via JIT overlay + `rusticated-rust` + pure-Rust crates) with Cargo’s size-optimized release profile (`opt-level = "z"`, `lto = "fat"`, `strip = "symbols"`), keeping the compressed pool footprint small enough to live inside every vegetable’s `MHBTPOOL`.
- **Host parity:** Native `zwasm` (`mohabbat/runtime/`), browser JS (`mohabbat/js/browser/index.js`), and Node JS (`mohabbat/js/node/index.js`) hosts execute `node.wasm` identically.
- **Explicit non-goals:**
  - Native `.node` C/C++ addons (`dlopen`/N-API native binaries) are not supported; portable pure-JS npm packages are the target.
  - Full ICU / `Intl` data tables are excluded from the default `MHBTPOOL` build to preserve vegetable size.
  - Nested `WebAssembly.*` inside `node.wasm` is intentionally parked for the future reversed-`Overlapped` satellite WASM architecture rather than embedding a second WASM interpreter.
  - V8-specific internal APIs (`node:v8`, `node:inspector`, `node:cluster`, `node:worker_threads`) are out of scope.

---

## Vegetable Packaging & `MHBTPOOL` Integration

Similarly to `kwemu.wasm`, `node.wasm` is compiled once by the Mohabbat builder and stored as a single TOC entry (`"node.wasm"`) inside the shared Zstandard-compressed `MHBTPOOL`:

- **Builder integration (`mohabbat/build/`, `mohabbat/patch_boa.go`):** Fetches upstream `boa-dev/boa` (`v0.21.1`) into gitignored `target/boa-upstream`, applies deterministic `rusticated-rust` and linear-memory suspend patches in memory into gitignored `mohabbat/rusticated-jit/boa` (`ApplyBoaOverlay`, mirroring `ApplyKwemuOverlay` for `kwemu`), compiles `mohabbat/node` targeting `wasm32-rusticated-unknown-unknown` in parallel with `kwemu.wasm`, and packs `"node.wasm"` into `MHBTPOOL` (for both vegetables and the runner).
- **Brot & PAL handoff (`PalAbiTable`):** Brot launchers extract `"node.wasm"` alongside `"kwemu.wasm"` and pass `(node_bytes, node_len)` via `PalAbiTable` (and `ReloadRequest` on in-process reload) to the `zwasm` runtime, or via `nodeWasm` / `params.node` to the Node and browser hosts.
- **Cached module & virtual executable exposure:** Each host runtime exposes the embedded `node.wasm` bytes (zero-copy) at `/.mohabbat/bin/node`, `/usr/bin/node`, `/bin/node`, as well as `/.mohabbat/bin/npm`, `/usr/bin/npm`, `/bin/npm`, `/.mohabbat/bin/npx`, `/usr/bin/npx`, and `/bin/npx`, prepending `/.mohabbat/bin` to `PATH` so `node`, `npm`, `npx`, `which node`, and `#!/usr/bin/env node` resolve automatically without requiring any `--mount` or network fetch. The `node.wasm` module is compiled once on first use and cached (`ensureNodeCompiled` / `cachedNodeModule`), while every invocation instantiates a fresh lightweight `GuestContext` and dispatches `npm`/`npx` via `argv[0]` basename.

---

## Generic WASM Executable Dispatch (`\x00asm`)

To execute `node.wasm` (and any other Rusticated `.wasm` executable placed in the VFS or mounted via `--mount`/`?mount`), Mohabbat generalizes child executable dispatch across all three hosts (`mohabbat/runtime/src/kwemu_spawn.zig`, `mohabbat/js/browser/index.js`, and `mohabbat/js/node/index.js`):

- **Format-driven detection:** During the existing async `Overlapped`-driven `SpawnProbe` header read (after `PATH` resolution and up to 4 `#!` / `#!/usr/bin/env` shebang hops):
  - **`\x7fELF` (AArch64):** Dispatches to `kwemu.wasm`.
  - **`\x00asm` (`00 61 73 6D`):** Validates that the module imports **only** `"env"` (preserving `zwasm`’s `validateImports` invariant), reuses the cached module for built-in `node.wasm` or compiles the target `.wasm`, and instantiates an isolated child `GuestContext`.
  - **Other formats:** Forwards unchanged to `PalAbiTable.process_spawn`.
- **Isolated `GuestContext` & Virtual I/O:** The spawned WASM child receives its own linear memory, `argv`, `env`, `cwd`, `HandleTable` (wired to virtual pipes, virtual PTYs, null streams, or inherited host handles), `JitSlotHost` (`kw_host_jit_*`), and `ChildProc` exit/signal wiring (`process_wait`, `process_signal`), participating directly in the runtime’s cooperative `run()` stepping loop.

---

## CLI Flags, Entrypoints & Exit Lifecycle

`node.wasm` supports standard Node.js CLI invocation:

| Flag / Form | Behavior |
| --- | --- |
| `-v`, `--version` | Prints `v22.0.0-mohabbat\n` and exits `0`. |
| `-h`, `--help` | Prints usage summary and exits `0`. |
| `-e <code>`, `--eval <code>` | Evaluates `<code>` as a script (with CommonJS `require` available) and drains the event loop. |
| `-p <code>`, `--print <code>` | Evaluates `<code>`, formats the result with `util.inspect`, prints it to stdout, and drains the event loop. |
| `-r <mod>`, `--require <mod>` | Preloads one or more modules via `require()` before executing the main script or `-e`/`-p`. |
| `-c`, `--check` | Syntax-checks the target script without executing it. |
| `-i`, `--interactive` | Opens the interactive REPL even if stdin does not appear to be a TTY. |
| `--input-type=module\|commonjs` | Selects ESM or CommonJS parsing for `-e`/`-p`/stdin input. |
| `--no-experimental-repl-await` | Disables top-level `await` wrapping inside the interactive REPL. |
| `--` | Ends node option parsing; subsequent arguments pass verbatim to `process.argv`. |
| `<script>` `[args...]` | Executes `<script>` as ESM (if `.mjs` or nearest `package.json` has `"type": "module"`) or CommonJS (`.cjs` / `.js` default). |
| No script with TTY stdin | Starts the interactive Node.js REPL (`Welcome to Node.js v22.0.0-mohabbat.`). |
| No script with piped stdin | Reads script source from stdin until EOF and executes it. |

- **Exit code lifecycle:** `process.exit(code)` sets the requested exit code, emits `'exit'` (best-effort synchronous listeners), and terminates immediately via `process_exit`. Otherwise, when the event loop drains (`active_refs == 0`, no pending microtasks/nextTicks/immediates), it emits `'beforeExit'` (allowing listeners to schedule more work), then `'exit'`, and calls `process_exit(process.exitCode ?? 0)`.
- **Uncaught errors:** Uncaught synchronous exceptions, uncaught timer/I/O callback exceptions, and unhandled Promise rejections check `process.listeners('uncaughtException')` / `process.listeners('unhandledRejection')`. If unhandled, they print the error/stack to stderr and terminate with exit code `1`.

---

## Boa Register VM, Event Loop & Ordering Semantics

`node.wasm` embeds **Boa (`boa_engine` v0.21.1)**, whose register-based VM stores all JS activation frames (`Vec<CallFrame>`) and registers/arguments (`Vec<JsValue>`) on the Rust heap in WASM linear memory—decoupled from the WASM call stack.

A single `async_main()` on `rusticated-rust`’s executor (`std::rt`) drives the Node.js event loop with deterministic turn ordering:

- **Budgeted VM execution:** Scripts and callbacks run through `Context::run_async_with_budget(budget).await` so long loops yield cooperatively.
- **Turn draining order:**
  - Drain `process.nextTick` queue first (strictly ahead of Promise microtasks).
  - Drain ECMAScript microtask / Promise reaction queue (`ctx.run_jobs()`), re-draining `nextTick` if any microtask scheduled one.
  - Drain ready `setImmediate` callbacks (each tick checks `nextTick` + microtasks afterward).
  - Drain ready host I/O completions and expired `setTimeout` / `setInterval` timers.
  - If `active_refs == 0` and all queues are empty, emit `'beforeExit'`; if still empty, emit `'exit'` and exit cleanly.
  - Otherwise `wait_for_event().await`, returning `Poll::Pending` and unwinding `run()` completely back to Mohabbat.
- **Timer handles (`Timeout` / `Immediate`):**
  - `setTimeout` and `setInterval` return a `Timeout` object supporting `.ref()`, `.unref()`, `.hasRef()`, `.refresh()`, and `[Symbol.toPrimitive]()` (returning numeric ID for legacy callers).
  - `setImmediate` returns an `Immediate` object supporting `.ref()`, `.unref()`, `.hasRef()`, and executes on the dedicated immediate queue (never reusing `setTimeout` delay coercion).
  - `clearTimeout`, `clearInterval`, and `clearImmediate` accept either a handle object or its numeric ID.

---

## Dual-Mode Asynchronous & Synchronous I/O Bridge

`node.wasm` supports **both** asynchronous and synchronous Node.js APIs on top of Mohabbat’s strictly asynchronous `Overlapped` ABI without Binaryen Asyncify:

### Asynchronous Path
- Applies to `node:fs/promises`, callback-based `fs.*`, `node:net`, `node:tls`, `node:http`/`https`, `node:dns`, `node:child_process.spawn`, `fetch`, timers, and streams.
- Native bindings spawn a `rusticated-rust` async task and return a `Promise` or handle object immediately without pausing the VM.

### Synchronous Path (Linear-Memory VM Suspend / Resume)
- Applies to `fs.*Sync`, CommonJS `require()`, and `child_process.*Sync`.
- The synchronous native binding registers `Pin<Box<dyn Future<Output = SyncIoContinuation>>>` in `Context::pending_sync_io` via `Context::suspend_sync_io`.
- Inside `run_async_with_budget`, immediately after the native call returns, the VM `.await`s `pending_sync_io` directly inside the `async fn`, unwinding `run()` while Boa’s `vm.frames` and `vm.stack` remain intact in linear memory.
- **Self-hosted higher-order builtins (`self_hosted.js`):** Replaces `Array.prototype.{forEach,map,filter,reduce,reduceRight,some,every,find,findIndex,flatMap}` and `Map`/`Set.prototype.forEach` with JS implementations so callbacks invoking sync I/O remain at Rust call depth `1`.
- **Reentrant boundary invariant:** Attempting sync I/O across an intervening synchronous Rust builtin frame (e.g., `JSON.parse` reviver or `Proxy` trap) detects `sync_run_depth > 0` and throws `ERR_SYNC_IO_IN_REENTRANT_CALLBACK`.

---

## POSIX Error Semantics (`SystemError`)

Every host-originated failure constructs a JS `Error` with standard Node.js system error fields:

- `.code`: POSIX symbolic string (`ENOENT`, `EEXIST`, `EISDIR`, `ENOTDIR`, `EACCES`, `EPERM`, `EBADF`, `EINVAL`, `EIO`, `EPIPE`, `EROFS`, `ECONNREFUSED`, `ECONNRESET`, `ETIMEDOUT`, `EADDRINUSE`, `ENOSYS`, `ELOOP`, `ENOTEMPTY`, etc.) mapped deterministically from Rusticated PAL errno values.
- `.errno`: Negative POSIX-style integer code.
- `.syscall`: Operation name (`open`, `stat`, `lstat`, `read`, `write`, `mkdir`, `unlink`, `rmdir`, `rename`, `connect`, `bind`, `spawn`, etc.).
- `.path` (and `.dest` for `rename`/`copyFile`): Offending path when applicable.
- Module resolution failures attach `err.code = 'MODULE_NOT_FOUND'`.

---

## Native Binding Surface (`__rusticated.*`)

| Binding | `rusticated-rust` / Pure-Rust Backing | Node.js & Web Consumers |
| --- | --- | --- |
| `__rusticated.fs` | `std::fs`, raw `path_*` (`stat`/`lstat`/`open`/`read`/`write`/`fstat`/`truncate`/`readdir`/`mkdir`/`remove`/`rename`/`link`/`symlink`/`readlink`/`chmod`/`set_times`), `watch_read` | `node:fs`, `node:fs/promises`, `fs.createReadStream`/`createWriteStream` |
| `__rusticated.net` | `std::net` (TCP connect/listen/accept/read/write), `net_lookup`, pure-Rust `rustls` verified via `"env".net_cert_verify` | `node:dns`, `node:net`, `node:tls`, `node:http`, `node:https`, `fetch` |
| `__rusticated.process` | `std::process`, `std::env`, `std::signal`, `std::tty` (`fd_isatty`, `tty_get_size`, `tty_set_mode`) | `process`, `node:child_process`, `node:tty`, `node:readline`, stdio streams |
| `__rusticated.time` | `std::time` (`now_ns` full `u64` split into `(hi, lo)` or `BigInt`, async timers & cancel) | `setTimeout`, `setInterval`, `setImmediate`, `performance.now()`, `process.hrtime` |
| `__rusticated.sys` | `std::system_info` (`AbiPlatformInfo`) | `node:os` |
| `__rusticated.crypto` | Pure-Rust `RustCrypto` (`sha2`, `sha1`, `md5`, `hmac`, `aes-gcm`, `aes`, `cbc`, `ctr`, `pbkdf2`, `scrypt`, `ed25519`) + `"env".get_random` | `node:crypto`, `crypto.getRandomValues`, `crypto.randomUUID`, `crypto.subtle` |
| `__rusticated.zlib` | Pure-Rust `flate2` / `miniz_oxide` (gzip, deflate, deflateRaw, gunzip, inflate, inflateRaw, unzip) | `node:zlib` |

---

## Module-by-Module API Specification

### Core Primitives & Utilities
- **`Buffer` / `node:buffer`:** Full subclass of `Uint8Array` with `from`, `alloc`, `allocUnsafe`, `allocUnsafeSlow`, `isBuffer`, `isEncoding`, `byteLength`, `concat`, `compare`, `copy`, `equals`, `fill`, `indexOf`, `lastIndexOf`, `includes`, `subarray`/`slice` returning `Buffer`, `toString`, `write`, `swap16`/`swap32`/`swap64`, and full binary read/write suites (`readInt8`, `readUInt8`, `readInt16LE/BE`, `readUInt16LE/BE`, `readInt32LE/BE`, `readUInt32LE/BE`, `readFloatLE/BE`, `readDoubleLE/BE`, `readBigInt64LE/BE`, `readBigUInt64LE/BE`, and matching `write*`). Encodings: `utf8`/`utf-8`, `ascii`, `latin1`/`binary`, `hex`, `base64`, `base64url`, `utf16le`/`ucs2`.
- **`node:events` (`EventEmitter`):** `on`/`addListener`, `once`, `off`/`removeListener`, `removeAllListeners`, `prependListener`, `prependOnceListener`, `emit` (throws unhandled `'error'` events), `listeners`, `rawListeners`, `listenerCount`, `eventNames`, `setMaxListeners`/`getMaxListeners`, `defaultMaxListeners`, `events.once(emitter, name, opts)`.
- **`node:path`:** Distinct `path.posix` and `path.win32` implementations (`sep`, `delimiter`, `normalize`, `join`, `resolve`, `isAbsolute`, `relative`, `dirname`, `basename`, `extname`, `parse`, `format`, `toNamespacedPath`), with default `path` matching host platform while preserving POSIX normalization for Mohabbat VFS paths.
- **`console`:** `log`, `info`, `debug`, `warn`, `error`, `assert`, `dir`, `table`, `time`, `timeEnd`, `timeLog`, `trace`, `count`, `countReset`, `group`, `groupEnd`, `clear`.
- **`node:util`:** `format` (full `%s`, `%d`, `%i`, `%f`, `%j`, `%o`, `%O`, `%%`), full `inspect` (options object `{ colors, depth, showHidden, compact, breakLength, maxArrayLength, maxStringLength, sorted, getters }`, `defaultOptions`, `styles`, ANSI TTY coloring, multi-line wrapping with 2-space indentation, `<ref *1>`/`[Circular *1]` labels, `... N more items`/`characters` truncation, class instance prefixes, null-prototype objects, `TypedArray`/`ArrayBuffer`/`DataView`, `Symbol` keys, `[Getter]`/`[Setter]`, `Promise` state via native `JsPromise::state()` helper, and `Symbol.for('nodejs.util.inspect.custom')`), `promisify`, `callbackify`, `deprecate`, `inherits`, `isDeepStrictEqual`, `types` (`isUint8Array`, `isArrayBuffer`, `isDate`, `isRegExp`, `isMap`, `isSet`, `isPromise`, `isNativeError`, `isTypedArray`, `isBoxedPrimitive`, etc.), `parseArgs`, `TextEncoder`, `TextDecoder`.
- **`node:assert` & `node:assert/strict`:** `AssertionError` (with `actual`, `expected`, `operator`, `code: 'ERR_ASSERTION'`), `ok`, `equal`/`notEqual`, `strictEqual`/`notStrictEqual`, `deepEqual`/`notDeepEqual`, `deepStrictEqual`/`notDeepStrictEqual` (structural equality handling `NaN`, `-0`, `BigInt`, `Map`, `Set`, `Date`, `RegExp`, `TypedArray`, cycles), `throws`/`doesNotThrow` (matching class, RegExp, predicate, or error object), `rejects`/`doesNotReject`, `match`/`doesNotMatch`, `fail`, `ifError`.
- **`node:os`:** `EOL`, `platform`, `arch`, `type`, `release`, `version`, `endianness`, `homedir`, `tmpdir`, `hostname`, `cpus`, `totalmem`, `freemem`, `uptime`, `userInfo`, `constants`.

### Complete Filesystem & Streams
- **`node:fs` & `node:fs/promises`:**
  - Sync, callback, and Promise variants for: `readFile`, `writeFile`, `appendFile`, `stat`, `lstat` (`STAT_FLAG_NOFOLLOW`), `readdir` (with `{ withFileTypes: true, recursive: true }`, returning `Dirent` objects), `mkdir` (`recursive`, `mode`), `rmdir`, `rm` (`recursive`, `force`), `unlink`, `rename`, `copyFile`, `realpath`, `readlink`, `symlink`, `link`, `chmod`, `utimes`, `truncate`, `access`, `mkdtemp`, `existsSync`.
  - Low-level descriptor APIs: `open`/`openSync`, `close`/`closeSync`, `read`/`readSync`, `write`/`writeSync`, `fstat`/`fstatSync`, `ftruncate`/`ftruncateSync`, plus `fs.promises.open` (`FileHandle`).
  - Full `Stats` object (`size`, `mode`, `uid`, `gid`, `ino`, `dev`, `rdev`, `nlink`, `blksize`, `blocks`, `atimeMs`, `mtimeMs`, `ctimeMs`, `birthtimeMs`, `atime`/`mtime`/`ctime`/`birthtime` `Date`s, `isFile`, `isDirectory`, `isSymbolicLink`, `isFIFO`, `isSocket`, `isBlockDevice`, `isCharacterDevice`).
  - `fs.constants` (`F_OK`, `R_OK`, `W_OK`, `X_OK`, `O_*`, `COPYFILE_*`), `fs.createReadStream`, `fs.createWriteStream`, `fs.watch` (over `watch_read`).
- **`node:stream` & `node:stream/promises`:** Buffered `Readable`, `Writable`, `Duplex`, `Transform`, `PassThrough` with `highWaterMark`, backpressure (`write()` returning `false` + `'drain'`), `pause`/`resume`, `pipe`/`unpipe`, `cork`/`uncork`, `destroy`, `Symbol.asyncIterator` (`for await`), `Readable.from`, `pipeline`, `finished`.
- **`node:string_decoder`:** `StringDecoder` preserving incomplete multi-byte UTF-8/UTF-16 sequences across chunk boundaries.

### Web Standards & WinterTC Globals
- **`URL`, `URLSearchParams`, & `node:url`:** WHATWG-compliant `URL` and `URLSearchParams` plus `fileURLToPath`, `pathToFileURL`, legacy `url.parse`/`url.format`/`url.resolve`.
- **`node:querystring`:** `parse`, `stringify`, `escape`, `unescape`.
- **`AbortController` & `AbortSignal`:** `abort(reason)`, `aborted`, `reason`, `throwIfAborted()`, `AbortSignal.abort()`, `AbortSignal.timeout(ms)`, `AbortSignal.any(signals)`.
- **`structuredClone`:** Deep structured cloning with cyclic references, `Date`, `RegExp`, `Map`, `Set`, `ArrayBuffer`, `TypedArray`, `Error`.
- **`Blob`, `File`, `FormData`, `Headers`, `Request`, `Response`:** Standard Fetch API data classes.
- **Web Streams (`ReadableStream`, `WritableStream`, `TransformStream`):** Reader/writer locking, `pipeTo`, `pipeThrough`, `tee`, `for await`.
- **`node:perf_hooks` & `node:test`:** `performance.now()`, `performance.timeOrigin`, `performance.mark`/`measure`, plus lightweight `test`/`describe`/`it`/`before`/`after` runner compatible with `node:test`.

### Module System (CommonJS & ESM)
- **CommonJS:** `require()`, `require.resolve()`, `require.cache`, `module.exports`, `exports`, `__filename`, `__dirname`, `module.createRequire()`, `module.builtinModules`. Supports `.js`, `.cjs`, `.json`, `package.json` `"main"`, and `package.json` `"exports"`/`"imports"` conditional resolution (`"node"`, `"require"`, `"default"`).
- **ESM:** Wired to Boa’s async `ModuleLoader` over `std::fs` for `.mjs` files and packages with `"type": "module"`. Supports `import`/`export`, `node:*` built-ins, `package.json` `"exports"` (`"node"`, `"import"`, `"default"`), `import.meta.{url,dirname,filename,resolve}`, and dynamic `import()`.

### Process, TTY, Readline & Child Processes
- **`process` & `node:tty`:** `process.stdin` (`Readable`), `process.stdout`/`stderr` (`Writable` with real `fd_isatty`, `columns`/`rows` from `tty_get_size`, `setRawMode` via `tty_set_mode`), `process.pid`, `process.execPath`, `process.execArgv`, `process.exitCode`, `process.uptime()`, full-precision `process.hrtime.bigint()`, signal listeners (`SIGINT`, `SIGTERM`, `SIGWINCH`) via `signal_wait`, `process.nextTick`.
- **`node:readline` & `node:readline/promises`:** Line-buffered `createInterface({ input, output, prompt, terminal })`, `'line'`/`'close'` events, `question()`, `for await` async iteration.
- **`node:repl` & Interactive REPL:** Rust-driven top-level REPL loop (`mohabbat/node/src/repl.rs`) so both synchronous I/O (`fs.readFileSync`, `child_process.spawnSync`) and asynchronous `await` expressions execute cleanly at the prompt without hitting `ERR_SYNC_IO_IN_REENTRANT_CALLBACK`. Includes:
  - Raw-mode line editing (`Left`/`Right`, `Home`/`End`, `Ctrl-A`/`E`/`K`/`U`/`W`/`L`, word jumps, `Backspace`/`Delete`, bracketed paste) and multi-row wrapped-line cursor reflow via `tty_get_size` + `SIGWINCH`.
  - History (`Up`/`Down`, `Ctrl-R` incremental reverse search, deduplication, and async `.node_repl_history` persistence via `fs/promises`).
  - Multiline continuation (`... ` prompt on incomplete input), `.editor` mode, object-literal `{ a: 1 }` disambiguation, top-level `await` wrapping, magic `_`/`_error` variables, and ANSI-colored `util.inspect` output.
  - Dot-commands (`.help`, `.break`, `.clear`, `.exit`, `.load`, `.save`, `.editor`, and custom `defineCommand()`), plus Tab completion (globals, prototype-chain properties, dot-commands, and `require()`/`import()` specifiers).
  - `node:repl` module exporting `REPLServer`, `repl.start(options)`, `Recoverable`, `REPL_MODE_SLOPPY`, `REPL_MODE_STRICT`, and default `writer`/`completer`.
  - Known Boa v0.21.1 gaps intentionally deferred: V8 `throwOnSideEffect` inspector-backed live eager previews and isolated `node:vm` contexts for `useGlobal: false`.
- **`node:child_process`:** `spawn`, `spawnSync`, `exec`, `execSync`, `execFile`, `execFileSync` over `std::process`, returning `ChildProcess` with `stdin`/`stdout`/`stderr` streams, `kill()`, `'exit'`/`'close'`/`'error'` events—automatically inheriting Mohabbat’s `\x00asm` and `kwemu` dispatch.

### Networking, TLS, HTTP, Crypto & Compression
- **`node:dns` & `node:dns/promises`:** `lookup` and `resolve4`/`resolve6` over Rusticated `net_lookup`.
- **`node:net`:** `Socket` (`Duplex`), `Server` (`EventEmitter`), `createConnection`/`connect`, `createServer`, `isIP`/`isIPv4`/`isIPv6` over `std::net`.
- **`node:tls`:** `connect`, `TLSSocket` over pure-Rust `rustls` (TLS 1.3 and TLS 1.2 with zero C/assembly crypto dependencies, RNG backed by `"env".get_random`). Certificate chain validation uses a two-stage sans-I/O async handshake: `rustls` validates TLS handshake signatures synchronously and captures the peer DER chain, then the async Rust driver `.await`s `"env".net_cert_verify` (little-endian `[count: u32][len_0..: u32][der_0...]`) before flushing client `Finished` or any application bytes—staying strictly non-blocking across native PALs, the Node host, and the browser host's MITM proxy.
- **`node:http` & `node:https`:** HTTP/1.1 `IncomingMessage`, `ServerResponse`, `ClientRequest`, `Server`, `createServer`, `request`, `get`, chunked transfer encoding, keep-alive, and HTTP `CONNECT` proxy tunneling when `HTTPS_PROXY`/`HTTP_PROXY` applies (respecting `NO_PROXY`, so the browser host's default `http://10.0.0.2:8080` proxy works automatically). Running `http.createServer(...).listen(port)` in a browser vegetable automatically exposes `https://<port>.kabi.bi/` over Mohabbat’s [Browser Virtual Network](browser-net.md).
- **Global `fetch`:** Full HTTP/HTTPS client over `node:http`/`node:https` supporting `Request`, `Response`, `Headers`, `AbortSignal`, redirect following (`301`/`302`/`303`/`307`/`308`), automatic `gzip`/`deflate` response decompression, streaming bodies, `.text()`, `.json()`, `.arrayBuffer()`, `.bytes()`.
- **`node:crypto` & `globalThis.crypto`:** `randomBytes`, `randomFillSync`, `randomInt`, `randomUUID`, `createHash` (`sha256`, `sha512`, `sha1`, `md5`, `sha384`), `createHmac`, `createCipheriv`/`createDecipheriv` (`aes-128/256-gcm/cbc/ctr`), `pbkdf2`/`pbkdf2Sync`, `scrypt`/`scryptSync`, `timingSafeEqual`, plus WebCrypto `crypto.getRandomValues` and `crypto.subtle` (`digest`, `sign`/`verify`, `encrypt`/`decrypt`, `importKey`/`deriveBits`).
- **`node:zlib`:** `gzip`/`gzipSync`, `gunzip`/`gunzipSync`, `deflate`/`deflateSync`, `inflate`/`inflateSync`, `deflateRaw`/`deflateRawSync`, `inflateRaw`/`inflateRawSync`, `unzip`/`unzipSync`, and streaming `createGzip`/`createGunzip`/`createDeflate`/`createInflate`.

---

## Embedded `npm` & `npx` CLI

`node.wasm` embeds a lightweight, 100% async `npm` and `npx` implementation (`mohabbat/node/src/npm_cli.js`) dispatched automatically when `argv[0]` resolves to `npm` or `npx`. Because `npm` and `npx` share the cached `node.wasm` module across all three hosts, they add zero extra WASM binaries and zero extra module compilation time.

### Commands & Registry Support
- **`npm init [-y|--yes]`:** Scaffolds a `package.json` in the current working directory.
- **`npm install` / `npm i [pkg[@range] ...]`:** Resolves and installs pure-JS packages from the registry (`https://registry.npmjs.org` by default, overridable via `--registry`, `NPM_CONFIG_REGISTRY`, or `.npmrc` with optional bearer auth). Supports `-D`/`--save-dev`, `-P`/`--save-prod`, `-O`/`--save-optional`, `-E`/`--save-exact`, `--no-save`, `--omit=dev`, `--ignore-scripts`, scoped packages (`@scope/name`), abbreviated packuments (`application/vnd.npm.install-v1+json`), SemVer 2.0 range resolution (`^`, `~`, comparators, hyphen/X-ranges, `||`, dist-tags, `npm:` aliases), hoisted + nested conflict placement in `node_modules/`, `package-lock.json` (lockfileVersion 3), SRI (`sha512`/`sha256`/`sha1`) verification, pure-JS POSIX `ustar`/PAX/GNU-LongName `.tgz` extraction with path-traversal guards, and executable `node_modules/.bin` shims.
- **`npm uninstall` / `npm rm` `<pkg...>`:** Runs package uninstall lifecycle hooks, removes packages from `node_modules/`, and updates `package.json` and `package-lock.json`.
- **`npm run [script] [-- args...]` & Shorthands (`start`, `test`, `stop`, `restart`):** Lists or runs scripts from `package.json` with automatic `pre<name>` and `post<name>` hooks and `--` argument forwarding.
- **`npm ls` / `npm list` & `npm view` / `npm info`:** Inspects the installed dependency tree or remote registry metadata.
- **`npm exec` / `npx` `[-y] <cmd> [args...]`:** Executes local `node_modules/.bin/<cmd>` binaries or downloads and caches packages on demand under `$HOME/.npm/_npx/`.

### Lifecycle & User Script Execution
- **Execution order:** Unless `--ignore-scripts` is passed, `npm install` runs dependency lifecycle scripts in leaf-first topological order (`preinstall` → `install` → `postinstall`), followed on bare `npm install` by root `preinstall` → `install` → `postinstall` → `prepare`. `npm uninstall` runs `preuninstall` → `uninstall` → `postuninstall` before removal.
- **Script environment:** Every script runs asynchronously via `child_process.spawn` (`sh -c <script>`) in the package directory with live inherited/streamed stdio, `PATH` prepended with `<pkgDir>/node_modules/.bin` and ancestor `node_modules/.bin` directories, and standard `npm_lifecycle_event`, `npm_lifecycle_script`, `npm_package_name`, `npm_package_version`, `npm_package_json`, `npm_execpath`, `npm_node_execpath`, `npm_config_registry`, and `INIT_CWD`.
- **Native addon diagnostics:** Packages requiring `binding.gyp` / `node-gyp` native C/C++ compilation cannot build `.node` binaries in WASM; optional dependencies that fail native build steps are skipped gracefully, while required packages report a clear diagnostic.

---

## Conformance Testing Strategy

Following Deno’s `node_compat` model—adapted to Mohabbat’s zero-vendoring JIT-fetch convention—`node.wasm` is verified by two complementary suites:

### Upstream Node.js `test/parallel` Conformance Harness
- **On-demand sparse fetch:** A Go test harness (`mohabbat/node_compat_test.go`) shallow sparse-clones `nodejs/node` (`v22` tag) `test/parallel/` and `test/common/` into gitignored `target/node-compat-upstream` (never checked into git).
- **Checked-in compatibility manifest (`mohabbat/node/compat/manifest.json`):** Explicitly lists the upstream `test/parallel/test-*.js` tests enabled per module (`buffer`, `path`, `events`, `assert`, `util`, `timers`, `url`, `querystring`, `string_decoder`, `fs`, `stream`, `process`, `child_process`, `net`, `http`, `crypto`, `zlib`).
- **Execution:** Each enabled test runs inside `node.wasm` via `mohabbat-runner.exe` (with a minimal `common/` compatibility shim only for V8-internal flags). As each module is implemented, its upstream Node.js tests are added to `manifest.json` and gated in CI.

### Mohabbat-Specific Runtime Suite (`mohabbat/node/tests/`)
- Tests invariants unique to Mohabbat’s architecture:
  - Linear-memory sync I/O suspension inside self-hosted higher-order builtins (`files.map(fs.readFileSync)`).
  - Reentrant native boundary guard (`ERR_SYNC_IO_IN_REENTRANT_CALLBACK` inside `JSON.parse` revivers).
  - Zero non-`"env"` imports (strict zero-WASI verification).
  - Cross-host parity (`zwasm` native runner, Node host, and browser `<port>.kabi.bi` virtual net).

---

## Delivery Milestones

- **Boa Sysroot Bring-Up:** *(Done)* Compile `boa_engine` via `ApplyBoaOverlay` (`mohabbat/rusticated-jit/boa`) against `rusticated-rust` (`wasm32-rusticated-unknown-unknown`).
- **Suspendable Sync I/O Bridge:** *(Done)* `PendingSyncIo` / `suspend_sync_io` in Boa’s `run_async_with_budget` + self-hosted higher-order builtins (`self_hosted.js`).
- **Vegetable Packaging & Generic Dispatch:** *(Done)* Pack `node.wasm` in `MHBTPOOL`, expose `/.mohabbat/bin/node`, `/usr/bin/node`, `/bin/node`, cache compiled modules across all three hosts, and drop the Alpine `kwemu` `node` toolchain.
- **Conformance Harness Setup:** Add `mohabbat/node/tests/` and the JIT-fetched `nodejs/node` `test/parallel/` conformance runner (`mohabbat/node/compat/manifest.json` + Go test).
- **Core Runtime & Error Semantics:** CLI flags (`-p`, `-r`, `-c`, `--`, stdin), `Timeout`/`Immediate` handles, `process.nextTick`, error `.code` properties, uncaught exception reporting, full `Buffer`, `EventEmitter`, `node:path` (`posix`/`win32`), `console`, `node:util`, `node:assert`.
- **Complete Filesystem & Streams:** Full `node:fs` / `node:fs/promises` (`lstat`, recursive `rm`, `readdir` `withFileTypes`, `realpath`, symlinks, `chmod`, `copyFile`, FD APIs, `watch`), buffered `node:stream` with backpressure/`pipeline`/`for await`, `node:string_decoder`.
- **Web Standards & ESM Loader:** `URL`/`URLSearchParams`/`node:url`, `node:querystring`, `AbortController`/`AbortSignal`, `structuredClone`, `Blob`/`File`/`FormData`/`Headers`/`Request`/`Response`, Web Streams, `node:perf_hooks`, `node:test`, and ESM `ModuleLoader` + `package.json` `exports`.
- **Process, TTY & Child Processes:** `process.stdin`, real `Writable` `stdout`/`stderr` with `fd_isatty`/`tty_get_size`, `node:tty`, `node:readline`, signals via `signal_wait`, and `node:child_process`.
- **Networking, HTTP, Crypto & Compression:** `node:dns`, `node:net`, `node:tls` (`rustls` + `net_cert_verify`), `node:http`/`node:https`, global `fetch`, `node:crypto` + `crypto.subtle`, and `node:zlib`.
- **Interactive REPL & Output Formatting:** *(Done)* Rust-driven interactive REPL (`mohabbat/node/src/repl.rs`), `node:repl` module, `-i`/`--interactive` & `--no-experimental-repl-await` flags, native `Promise` state inspection helper, and full `util.inspect` formatting (options object, colors, multi-line wrapping, truncation, richer types, custom inspect hooks).
- **Pure-Rust TLS/HTTPS & Embedded `npm`/`npx`:** *(Done)* Added pure-Rust `rustls` + `"env".net_cert_verify` async TLS (`node:tls`, `node:https`, HTTPS `fetch` with HTTP `CONNECT` proxy tunneling), exposed zero-copy `npm`/`npx` binaries across all three hosts, implemented the embedded `npm`/`npx` CLI with full lifecycle and user script execution, and aligned browser VFS `path_remove` directory flags.
- **Flat Register-VM Wasm JIT:** Profile CPU-bound JS workloads and implement the optional `kwemu`-style hot-loop WASM emitter over `kw_host_jit_*`.
