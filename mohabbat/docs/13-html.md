# 13 HTML Polyglot Vegetables in `mohabbat-next` Specification

**Related:** [2 Browser Host](./2-browser.md) · [2.1 Browser Eval](./2.1-eval.md) · [10 Mohabbat Redesign](./10-mohabbat-redesign.md) · [10.1 Build Orchestrator](./10.1-mohabbat-redesign-build.md) · [14 Browser Network](./14-browser-network.md)

---

## 1. Goal & Scope

Make HTML a full peer in the brotherhood of `mohabbat-next` platforms. Every non-depleted `mohabbat-next` vegetable (every vegetable that carries a WASM runtime; excludes `-runner` / depleted binaries) is an always-on triple polyglot:
1. **Valid Windows PE executable (`.exe`)** — runs natively via the embedded Windows host.
2. **Valid POSIX shell script** — runs directly on Linux, macOS, and Android via `dos_stub.txt.in` → `bootstrap.sh`.
3. **Valid HTML5 document (`.html`)** — opens directly in a web browser (over `http://`, `https://`, or `file://` with zero re-downloads and zero file pickers), decodes the embedded `zstd.wasm` and `MHBTPOOL` straight from the DOM, switches to Standards Mode, boots the loader-owned terminal (3D WebGL2 CRT + on-screen keyboard, or flat 2D `xterm.js`), resolves URL `?mount=...` mounts and URL-to-`argv` parameters, and runs the application WASM.

**Scope boundaries:**
* **Targets `mohabbat-next` only.** Legacy `mohabbat/washmhost` packaging is out of scope, though `mohabbat-next` bundles `mohabbat/washmhost/js/browser/index.js` into `MHBTPOOL` in the same way Node mode already bundles `mohabbat/washmhost/js/node/index.js`.
* **Loader-owned browser runtime (application-agnostic).** Terminal rendering (`xterm.js`, 3D WebGL2 CRT, on-screen keyboard), interactive browser directory mounting, URL `?mount=...` mounting, and URL-to-`argv` parameter translation live in the `mohabbat-next` loader inside the compressed `MHBTPOOL` — **not** in Kabibi userland. Any vegetable (`kabibi`, `demo-go`, or future Rusticated WASM apps) gets the full browser experience automatically when renamed to `*.html`.
* **No duplicate terminal or handoff dance.** There is exactly one terminal stack, owned and attached by the loader before `brain.wasm` starts. Applications like Kabibi bind to the loader's exposed JS API (`globalThis.MohabbatBrowser`) for `/mount`, artifact download, and optional UI branding.
* **Self-contained versioning.** Every vegetable carries its own loaders (`Program.cs`, Unix Brot, `starter.js`, `zstd.wasm`, and browser loader modules in `MHBTPOOL`), so old and new vegetables never need to decode each other's pools.
* **Out of scope for this spec:** Windows `.bat` polyglot (unavoidable line-1 stdout echo because byte `0x00` must be `M` rather than `@`, plus `.bat` cannot directly `exec` itself as a PE without copying/hardlinking) and direct `node vegetable.js` execution (blocked by V8's full-file parser + 2-byte `*/` comment terminator colliding with raw binary PE/zstd bytes; Node mode remains available via `--platform=node`).

---

## 2. Polyglot Binary Layout

The Windows PE header leaves two small regions before `PE\0\0` (at offset `0x80` in the compiled .NET host PE):
* `0x00..0x3B` (60 bytes; capped at 59 bytes in `mohabbat-next/build/assemble.go`): holds the `MZ` magic and the POSIX shell trampoline.
* `0x3C..0x3F` (4 bytes): `e_lfanew` (`0x80 0x00 0x00 0x00`).
* `0x40..0x7F` (64 bytes): DOS stub slack before `PE\0\0`, **well inside HTML5's 1024-byte encoding prescan window**.

| Offset | Size / region | Content | PE / shell / HTML behavior |
|---|---|---|---|
| `0x00..0x3B` | Up to 59 bytes | `MZ=1;eval "$(tail -c +OFF "$0")";exit\n` | **PE:** MZ magic. **sh:** evaluates `bootstrap.sh` and exits. **HTML:** brief text node, removed during takeover. |
| `0x3C..0x3F` | 4 bytes | `e_lfanew` (`0x80 0x00 0x00 0x00`) | **PE:** offset to `PE\0\0`. **sh:** never reached. **HTML:** four bytes before `<meta>`. |
| `0x40..0x7C` | 61 bytes | `<meta charset=utf-8><body bgcolor=#000 text=#000><noembed>` | **PE:** unused DOS stub bytes. **sh:** never reached. **HTML:** locks UTF-8 encoding, paints the initial `MZ=` dump black-on-black, and enters hidden RAWTEXT mode (not CSS). |
| `0x80..` | PE + native payloads | Windows host PE, five raw Brot launchers (Linux/Android/Darwin), and Node `starter.js` | **PE:** mapped by Windows loader. **sh:** payloads extracted by offset/length. **HTML:** swallowed inside `<noembed>`. |
| `<zstd_tag>` | Base64 | `</noembed><noembed id=z>Base64(zstd.wasm)</noembed>` | **PE:** overlay, ignored. **sh:** before `bootstrapOffset`, unseen. **HTML/Node:** zstd WASM payload. |
| `<pool_tag>` | Base122h | `<noembed id=p>Base122h(zstd(MHBTPOOL))</noembed>` | **PE/sh/Node/HTML:** single shared pool. |
| `<html_tail>` | Boot script | `<script>/* ~15-line DOM loader */</script><plaintext hidden>` | **sh:** before `bootstrapOffset`, unseen. **HTML:** runs the loader; `<plaintext>` hides the rest of the file without a closing tag. |
| `<bootstrap>` | `bootstrapOffset` | `bootstrap.sh` | **sh:** read with `tail -c +BootstrapOffset "$0"`. **HTML:** swallowed by `<plaintext hidden>`. |
| `EOF - 64` | 40 bytes | Optional `MHBTNODE` trailer | **Windows host:** read by `RunNodeMode()`. **HTML:** swallowed by `<plaintext hidden>`. |
| `EOF - 24` | 24 bytes | `MHBTTAIL` trailer (exact EOF) | **Windows host:** shared pool locator. **HTML:** swallowed by `<plaintext hidden>`. |

### Key Layout Invariants

1. **HTML tags and `<script>` MUST precede `bootstrapOffset`.**
   `dos_stub.txt.in` runs `eval "$(tail -c +{{.BootstrapOffset}} "$0")"`. POSIX `sh`/`bash` parses the entire string passed to `eval` for syntax before executing line 1. Placing `</noembed>...<script>...</script><plaintext hidden>` *before* `bootstrapOffset` guarantees `sh` never sees HTML/JS syntax.
2. **EOF trailers remain untouched.**
   `Program.cs` reads `MHBTTAIL` at `EOF - 24` and `MHBTNODE` at `EOF - 64`. `<plaintext hidden>` swallows everything to EOF without a closing tag (unlike `<!--`, which can be closed prematurely by `-->` or `--!>`), keeping both `bootstrap.sh` and the binary trailers hidden from the browser.
3. **Why `<noembed>` instead of `<style>` or `<script type=x>`.**
   * `<noembed>` switches the HTML5 parser into `RAWTEXT` state, is hidden by default (`display: none` / not rendered), and **never triggers CSS parsing** on multi-MB binary payloads (unlike `<style>`).
   * `<script type=x>` is unsafe for payloads because HTML5 script tokenization still tracks `<!--` + `<script` escaping rules.
4. **Payload offsets point to encoded inner text.**
   `MHBTTAIL`, `MHBTNODE`, and `bootstrap.sh` (`PoolOffset`, `PoolLength`, `NodeZstdWasmOffset`, `NodeZstdWasmLength`) point directly to the encoded inner text between `<noembed id=…>` and `</noembed>`, not to the HTML tags themselves.
5. **HTML5 RAWTEXT collision and prescan checks.**
   * `assembleVegetable()` MUST verify `peOffset >= 0x7D` (`0x40 + len("<meta charset=utf-8><body bgcolor=#000 text=#000><noembed>")`).
   * `assembleVegetable()` MUST reject any `<` byte (`0x3C`) in `0x00..0x3F` so the HTML5 encoding prescan cleanly reaches `<meta charset=utf-8>` at `0x40`.
   * `assembleVegetable()` MUST assert that the raw binary span `0x5D..<zstd_tag>` contains no case-insensitive `</noembed` followed by `\t`, `\n`, `\f`, ` `, `/`, or `>` (the exact HTML5 RAWTEXT end-tag condition).
   * Neither Base64 (`<noembed id=z>`) nor Base122h (`<noembed id=p>`) can ever emit `<`, so their `<noembed>` containers cannot close prematurely.

---

## 3. Base122h Pool Encoding (`+14.3%`)

All non-depleted vegetables encode the single compressed `MHBTPOOL` blob with **Base122h** (an HTML-safe Base122 variant) so the browser can read `p.textContent` straight from the already-loaded DOM on both `http://` and `file://` without re-downloading. Note: the separate `Runner.cs` / `assembleRunner` depleted binary is not a polyglot vegetable and keeps its raw `MHBTPOOL`.

### 3.1 Encoding Rules

* **Why Base122h instead of standard Base122:** Standard Base122 forbids `0x00`, `\n`, `\r`, `"`, `&`, `\`, which **does not forbid `<`**. Inside `<noembed>` with `<meta charset=utf-8>`, only **3** ASCII bytes are unsafe:
  1. `0x00` (NUL — HTML5 replaces with `U+FFFD`)
  2. `0x0D` (`\r` — HTML5 normalizes `\r` to `\n`)
  3. `0x3C` (`<` — prevents `</noembed` end-tag close)
* **Bit stream (MSB-first):** Read the compressed `MHBTPOOL` bytes as a big-endian stream of 7-bit chunks (`0..127`), padding any trailing `1..6` bits at EOF on the right (LSB) with zeros:
  * If a 7-bit chunk `v` is **not** in `{0x00, 0x0D, 0x3C}` (~97.7% of chunks): emit `v` directly as a 1-byte UTF-8 character (`0x00..0x7F`).
  * If `v` **is** one of the 3 forbidden values (`k` in `0, 1, 2`) and a next 7-bit chunk `v_next` exists: emit the 2-byte UTF-8 sequence for code point `0x100 + (k << 7) + v_next` (`U+0100..U+027F`).
  * If `v` **is** one of the 3 forbidden values and it is the **final** 7-bit chunk at EOF (`k = 3`): emit the 2-byte UTF-8 sequence for code point `0x100 + (3 << 7) + v` (`0x280 + v`), storing the forbidden chunk itself in the low 7 bits.
  * When decoding, accumulate 7-bit chunks into 8-bit bytes; any trailing `< 8` bits in the accumulator at EOF are padding and are discarded, recovering the exact original byte length.
* **Zero extra escaping bloat:** Each 2-byte UTF-8 escape encodes 14 input bits (`7 + 7`), keeping the exact **8/7 (`+14.3%`)** UTF-8 density floor.

### 3.2 Shared Decoder & Performance

* **Shared Zig decoder:** `mohabbat-next/brot/unix/src/base122.zig` is shared by `zstd.wasm` and the Unix Brot launchers (`linux.zig` and `darwin.zig`).
* **In-place decode in `zstd.wasm`:** Because Base122h output is strictly smaller than its input and the decoder reads ahead by at most 1 byte, `zstd.wasm` decodes Base122h **in-place** inside the input buffer before `decompressZstd`.
* **Windows host:** `mohabbat-next/brot/windows-host/Program.cs` implements the matching C# decoder, pinned against `base122.zig` via Go-generated test vectors (`Runner.cs` remains unchanged).

---

## 4. Shared `zstd.wasm` & Browser Boot Sequence

`mohabbat-next` compiles `zstd.wasm` (`mohabbat-next/brot/node/zstd_wasm.zig`, defined in `mohabbat-next/build.zig` and staged by `mohabbat-next/build/steps_zig.go`).

### 4.1 WASM Interface

* **Imports:**
  * `env.js_eval(ptr: [*]const u8, len: usize) -> void`: evaluates a UTF-8 JS snippet from WASM linear memory.
  * **Node compatibility:** `mohabbat-next/brot/node/starter.js` decodes Base64 `zstd.wasm` with `Buffer.from(..., 'base64')` and passes `{ env: { js_eval() {} } }` at instantiation.
* **Exports:**
  * `zstd_alloc(len: usize) -> ?[*]u8` (shared)
  * `b122_decode_inplace(ptr: [*]u8, len: usize) -> usize` (shared; decodes Base122h in-place, returning the decoded byte length or `0` on error)
  * `zstd_decompress(in_ptr: [*]const u8, in_len: usize) -> u64` (shared; decompresses raw zstd bytes — also reused by the browser `?mount=` loader to unpack `.tar.zst` / `.tzst` archives)
  * `browser_boot(pool_ptr: [*]u8, pool_len: usize) -> u32` (Browser-only entry point)
  * `pool_ptr() -> ?[*]const u8` and `pool_len() -> usize` (expose the decompressed `MHBTPOOL` slice in WASM linear memory so `browser-boot.js` can read all pool entries cleanly)

### 4.2 Keeping JS Out of `zstd.wasm` & Awaitable Boot Contract

`zstd.wasm` stays purely a decoder/extractor:
1. `browser_boot` calls `b122_decode_inplace`, decompresses via `decompressZstd`, stores the decompressed pool slice for `pool_ptr()`/`pool_len()`, and parses the `MHBTPOOL` TOC (`"MHBTPOOL"`, version `1`, 40-byte entries) in Zig to locate `browser-boot.js`.
2. It passes `browser-boot.js` to `env.js_eval`, which defines an explicit async entry function (e.g. `globalThis.__mhbtBoot(exports)`).
3. `html_tail.html.in` awaits `globalThis.__mhbtBoot(inst.exports)` directly after `browser_boot` returns `0` — no fire-and-forget anonymous async IIFEs whose rejections disappear silently.
4. `browser-boot.js` extracts the remaining browser runtime assets from `MHBTPOOL`:
   * `washmhost-browser.js` (`mohabbat/washmhost/js/browser/index.js`)
   * `browser-terminal.js` (loader-owned terminal, clipboard, context menu, interactive directory mount)
   * `browser-crt.js` (loader-owned 3D WebGL2 CRT pipeline + sculpted on-screen keyboard)
   * `browser-mount.js` (URL `?mount=...` parser, archive/toolchain/git-smart-HTTP loader, and URL-to-`argv` translator)
   * Pinned `xterm.js` + `FitAddon` + `UnicodeGraphemesAddon` + `WebglAddon` + `xterm.css` (compressed inside `MHBTPOOL` so `file://` works 100% offline with zero CDN dependency)
   * `brain.wasm` (and `kwemu.wasm` if present)

### 4.3 Takeover Timing & Quirks-Mode Fix

Because byte `0x00` is `MZ`, the browser initially parses the page in **Quirks Mode** (`document.compatMode === "BackCompat"`), and the `MZ=1;eval...` text node briefly flashes on screen until the takeover runs.

* **Critical HTML5 constraint:** Calling `document.open()` synchronously from an inline `<script>` during parsing (`script nesting level > 0`) is **silently ignored** per step 5 of the HTML `document.open()` algorithm, which would leave the page stuck in Quirks Mode with the multi-MB `<noembed>` nodes still in DOM memory.
* **Fix:** The inline `<script>` schedules the boot/takeover in a **separate task** (`setTimeout(..., 0)`), reads `z.textContent` (`atob` → `zstd.wasm`) and `p.textContent` (`TextEncoder.encodeInto` into `zstd_alloc`), invokes `browser_boot`, and awaits `__mhbtBoot`.
* `browser-boot.js` then executes `document.open(); document.write('<!DOCTYPE html>...'); document.close();` in that non-parser task, resetting `document.compatMode` to `"CSS1Compat"` (Standards Mode, step 16) and discarding the `MZ=` text node and `<noembed>` DOM blobs. All application, terminal, and keyboard listeners are registered **after** `document.close()`.

---

## 5. Loader-Owned Browser Terminal, 3D CRT, and On-Screen Keyboard

The browser terminal stack previously living in `kabibi/browser/main.js` and `kabibi/browser/super-demo.js` moves into the `mohabbat-next` loader (`MHBTPOOL`) so **every** non-depleted vegetable automatically gets the complete terminal experience.

### 5.1 Single Terminal Ownership & Async I/O

* **Browser host:** Reuse `mohabbat/washmhost/js/browser/index.js` (`globalThis.washmhostExports`), preserving the project's **async I/O** contract with no `SharedArrayBuffer` requirement (works on `file://` and plain static HTTP hosts without `COOP`/`COEP` headers).
* **Single attach:** The loader mounts the terminal once and attaches it to `washmhost` before `brain.wasm` begins executing. Guest applications never load their own `xterm.js` or perform a terminal handoff.
* **Cooked-by-default terminal discipline (Linux boot parity):**
  * `washmhost` starts every vegetable in **cooked mode** (`rawTtyMode === 0`, matching a normal Linux terminal after boot): `ICANON` line buffering with `ERASE` (`0x7F`/`0x08`) editing and `Ctrl-D` (`0x04`) EOF, `ECHO` of typed input, `ICRNL` (`\r` -> `\n` on Enter), `ISIG` (`Ctrl-C` `0x03` -> `SIGINT`), and `OPOST`/`ONLCR` (`\n` -> `\r\n` on stdout/stderr so line-oriented CLI vegetables render cleanly without staircase output).
  * Interactive TUI vegetables (such as Kabibi) explicitly opt into **raw mode** via `tty_set_mode(0, 1)` (e.g., `term.MakeRaw` / `TCSETS` / `std::tty::enable_raw_mode()`), bypassing cooked input/output translation so bytes pass through verbatim in both directions.
* **Core terminal capabilities (both modes):**
  * `Terminal` + `FitAddon` + `UnicodeGraphemesAddon` (`allowProposedApi: true`, `customGlyphs: true`, `rescaleOverlappingGlyphs: true`, native emoji font fallbacks, `term.unicode.activeVersion = '15-graphemes'`).
  * Right-click context menu (`Copy`, `Paste`, `Select all`, `Mount directory...`) and `Ctrl+V`/`Cmd+V` browser clipboard paste.
  * Visual viewport tracking and safe-area insets for fullscreen mobile/desktop hosts.

### 5.2 3D WebGL2 CRT Mode, On-Screen Keyboard, and `?flat`

* **Default mode:** 3D WebGL2 CRT + sculpted IBM-PC-inspired on-screen keyboard (`Ctrl` sticky toggle, `Esc`, `Tab`, arrows, `F1–F12`, with physical key depression feedback and adaptive 1-row / 2-row narrow layout).
* **Automatic fallback:** If WebGL2 or the `WebglAddon` is unavailable, the loader falls back cleanly to the flat 2D `xterm.js` renderer using the same terminal instance.
* **`?flat` option:** Passing `?flat` (valueless or `?flat=1`; `?super_demo=0` also accepted as a compatible alias) disables the 3D CRT mode and boots directly into the flat 2D `xterm.js` terminal without WebGL2 CRT rendering or CRT animations.
* **Power-on & conditional turn-off animation:**
  * In 3D CRT mode, power-on plays after the terminal host is ready (curved phosphor glow + vertical flare reveal).
  * **No turn-off animation when no stdio input was consumed:** The loader tracks whether the guest process ever consumed stdin (i.e. read/received interactive stdio input). If a vegetable process exits completely without ever consuming any stdin (for example, a one-shot CLI run such as `demo-go.html`, `kabibi.html?version`, or `kabibi.html?c=ls`), the CRT **must not** play the turn-off collapse animation — the display stays lit so the user can read the program's output. The turn-off collapse animation plays only when an interactive process that consumed stdin exits (or on explicit `dispose()`).

### 5.3 Loader JS Binding (`globalThis.MohabbatBrowser`)

The loader exposes a small, stable JS API on `globalThis.MohabbatBrowser` for guest WASM programs (via `ai.EvalJS` / `eval_js`):
* **Interactive directory mounting:**
  * `selectMountDirectory() -> Promise<string>`
  * `selectedMountDirectoryName() -> string`
  * `mountSelectedDirectory(guestPath: string) -> Promise<string>`
  * `cancelMountSelection() -> void`
* **Artifact download:**
  * `downloadLoadedArtifact() -> string`: works both when opened from a URL and when opened as a self-contained `.html` file. Derives the base filename from the loaded artifact or document URL (stripping `.html`/`.htm`/`.exe`/`.sh`/`.bat`) and triggers a browser download as `<name>.exe` on Windows (detected via `navigator.userAgentData.platform`, `navigator.platform`, or `navigator.userAgent`) or `<name>.sh` on Linux, macOS, and other POSIX platforms.
* **Optional UI customization (`configureUI(opts)`):**
  * Defaults are neutral and vegetable-agnostic (plain keycaps, generic title derived from filename).
  * Guest apps like Kabibi may optionally call `MohabbatBrowser.configureUI(...)` to supply app-specific polish such as keycap mini-captions (`Esc Panel`, `F2 Rename`, `F4 Edit`, `F5 Copy`, `F6 Move`, `F7 Mkdir`, `F8 Delete`), `Ctrl` key logo, `🐚︎` vector glyph substitution, and startup-banner title updates — without owning or re-mounting the terminal.

---

## 6. Unified Browser Mounting (`?mount=...` & Interactive Web Mount)

### 6.1 Interactive Browser Directory Mount (`/mount` & `Ctrl+M`/`Cmd+M`)

* The File System Access API directory picker and VFS directory mount adapter (previously in `kabibi/browser/main.js`) live in the loader (`browser-terminal.js`).
* `Ctrl+M`/`Cmd+M` and the right-click context menu trigger directory selection; on selection, the loader sends the mount request key (`\uE000`) to stdin (or lets a guest call `MohabbatBrowser.selectMountDirectory()` / `mountSelectedDirectory(path)` directly).
* Kabibi's `kabibi/browser/install_wasip1.go` becomes a thin wrapper delegating `/mount` directly to `globalThis.MohabbatBrowser`.

### 6.2 URL `?mount=...` with Native `--mount` Parity

The loader implements repeatable `?mount=<spec>` query parameters matching the native `mohabbat-next` runtime (`runtime/src/mount_args.zig`, `mount_loader.zig`, `mount_archive.zig`, `mount_git.zig`):

* **Syntax & mount points:**
  * `?mount=<source>` or `?mount=<mount_path>:<source>` (preserving `http://` and `https://` URL schemes).
  * POSIX mount-path normalization (`normalizePosixMountPath`, rejecting traversal above `/`).
  * Default mount points matching native `defaultMountPath`:
    * `go` / `golang` → `/opt/go`
    * `rust` → `/opt/rust`
    * `zig` → `/opt/zig`
    * `c` → `/`
    * URL/archive/git → `/opt/<stripped-basename>` (stripping `.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar.bz2`, `.tgz`, `.txz`, `.tzst`, `.tbz2`, `.zip`, `.apk`, `.tar`, `.gz`, `.xz`, `.zst`, `.bz2`, `.git`).
* **Supported sources:**
  1. **Toolchains (`go`/`golang`, `rust`, `zig`, `c`):** Mounted via `washmhost`'s toolchain/archive pipeline into the browser VFS before `brain.wasm` starts.
  2. **Archives (`.zip`, `.tar`, `.tar.gz`/`.tgz`, `.tar.zst`/`.tzst`, `.tar.xz`/`.txz`):** Fetched asynchronously via `fetch()`, decompressed (using `DecompressionStream('gzip')` for gzip, the already-instantiated `zstd.wasm` `zstd_decompress` for zstd, and a compact JS/WASM decoder for xz/zip/tar), and mounted into the browser VFS at `<mount_path>`.
  3. **Git repositories (Smart HTTP shallow clone):** Probes `GET <url>/info/refs?service=git-upload-pack` (with automatic `.git` suffix fallback if the first probe does not return `application/x-git-upload-pack-advertisement`), parses `HEAD` / first `refs/heads/*`, posts a shallow depth-1 `want ... side-band-64k ofs-delta shallow no-progress` request to `<url>/git-upload-pack`, demuxes sideband-64k, unpacks the packfile (including `OFS_DELTA` and `REF_DELTA` objects), and populates the tree into the browser VFS at `<mount_path>`.
* **Lifecycle & browser boundaries:**
  * All `?mount=...` specs resolve asynchronously **before** `brain.wasm` starts (matching native `MountBootstrap`), printing concise progress/errors to the terminal.
  * Remote `fetch()` requests are subject to standard browser CORS rules.
  * Arbitrary local OS filesystem paths cannot be silently read from a URL query parameter in a browser; interactive File System Access API mounting (`/mount` / `Ctrl+M`) is the browser-native counterpart for local directories.

### 6.3 App-Specific Default Mounts in Project Metadata

Applications can declare built-in default mounts (such as `python`, `node`, `crt-musl`, `go`, `rust`, `zig`, or `c`) directly in their existing language-specific project descriptor without creating extra manifest files:

* **Go projects (`<projectDir>/go.mod`):**
  ```go
  // mohabbat:default_mounts=python,node
  ```
* **Rust projects (`<projectDir>/Cargo.toml`):**
  ```toml
  [package.metadata.mohabbat]
  default_mounts = ["python", "node"]
  ```

When `mohabbat-next/build` compiles a target, it inspects `<projectDir>/go.mod` or `<projectDir>/Cargo.toml` (only in the target directory itself, so subpackages do not inherit unrelated workspace defaults). If `default_mounts` is non-empty, the assembler captures a **shallow `PATH`-aware registry** (top-level root entries, ancestor dirs to `PATH`, and `PATH` directory entries with mode/size/mtime/symlink targets) and embeds it in both:
* `app-config.json` inside `MHBTPOOL` (for browser/Node)
* The `mohabbat.config` WASM custom section inside `brain.wasm` (for native `mohabbat-next/runtime`)

At runtime:
* **Startup is instant (`<100ms`) with zero upfront toolchain downloads or decompression:**
  * On native (`mohabbat-next/runtime`), `MountTable` is populated from the shallow registry so `stat`, `readdir`, `readlink`, and `PATH` probes (`which`, `CanResolveCommand`) work immediately; each toolchain is only fetched/unpacked asynchronously on demand when a file under it is opened or executed (see [12-zip-mount.md](./12-zip-mount.md) §5.1).
  * In the browser (`browser-boot.js`), `defaultMounts` are passed to `washmhost` with `backgroundToolchains: true` so they load asynchronously in the background via `washmhost`'s offline-capable `washmhost-toolchains-v1` Cache Storage pipeline (triggering the CRT `Ctrl` keycap loading pulse while fetching), never blocking startup or offline `file://` launches.
* Explicit `?mount=...` URL parameters (browser) and `--mount=...` CLI flags (native) are merged and resolve before `brain.wasm` starts.

---

## 7. Release Distribution (`./release`)

`release/main.go` builds all workspace vegetables as `*.html` (`mohab.html`, `kabibi.html`, `demo.html`, `loch.html`, `kabibi-rust.html`, `demo-go.html`, `trivial.html`, `curl.html`, `server.html`, `ocr4.html`, `pope.html`) rather than `*.sh`, `*.bat`, or `*.exe`. Because every vegetable is a triple polyglot, the same `*.html` file opens directly in a browser, executes as a shell script on Linux/macOS, and runs as a Windows PE when renamed to `.exe` (or downloaded via `/download` as `<name>.exe` on Windows and `<name>.sh` on Linux/macOS).

---

## 8. URL Query Parameters → Rusticated ABI `argv`

To make every CLI parameter work naturally on the HTML platform, `browser-mount.js` translates `window.location.search` (`URLSearchParams`) into `argv` passed to `washmhost({ args })` and exposed to the guest via Rusticated ABI `get_args`:

1. **`argv[0]`:** Derived from the document filename (e.g., `kabibi.html`, falling back to `vegetable.html`).
2. **Loader-consumed parameters (stripped from guest `argv`, matching how native strips `--platform` and `--mount`):**
   * `mount` (repeatable) — handled by the loader's mount bootstrap (§6.2).
   * `flat` — disables 3D CRT mode and uses flat 2D `xterm.js` (§5.2).
   * `super_demo` — compatible alias for CRT enable/disable (`?super_demo=0` ≡ `?flat`).
3. **Guest CLI parameters (forwarded in query order):**
   * **Positional arguments:** `?_=value` or `?arg=value` (repeatable) → pushed verbatim as `value` (no leading dashes).
   * **Valueless boolean flags:**
     * Single-character key (`?v`) → `-v`
     * Multi-character key (`?verbose`, `?version`, `?help`, `?disable-ai`) → `--verbose`, `--version`, `--help`, `--disable-ai`
   * **Key-value flags:**
     * Single-character key (`?c=ls -la`) → `-c`, `ls -la`
     * Multi-character key (`?model=gpt-5`, `?prompt=hello`) → `--model=gpt-5`, `--prompt=hello`
   * Repeatable keys preserve all occurrences in URL order.
   * Example: `kabibi.html?verbose&mount=go&flat&c=go+version`
     * Loader consumes `mount=go` and `flat`.
     * Guest receives `argv = ["kabibi.html", "--verbose", "-c", "go version"]`.

---

## 9. Affected Files

| File | Responsibility |
|---|---|
| `mohabbat-next/brot/unix/src/base122.zig` | Shared Base122h decoder (used by `zstd.wasm` and Unix Brot). |
| `mohabbat-next/brot/unix/src/linux.zig` & `darwin.zig` | Decode Base122h in-place on `MHBTPOOL` before `decompressZstd`. |
| `mohabbat-next/brot/node/zstd_wasm.zig` | `env.js_eval` import, `b122_decode_inplace`, `zstd_decompress`, `browser_boot`, `pool_ptr`, `pool_len` exports, and `MHBTPOOL` TOC lookup. |
| `mohabbat-next/build.zig` & `steps_zig.go` | Export `b122_decode_inplace`, `browser_boot`, `pool_ptr`, `pool_len` in the `zstd.wasm` target. |
| `mohabbat-next/brot/node/starter.js` | Decode Base64 `zstd.wasm`, pass `{ env: { js_eval() {} } }`, and call `b122_decode_inplace` before `zstd_decompress`. |
| `mohabbat-next/brot/windows-host/Program.cs` | Decode Base122h `MHBTPOOL` (`Runner.cs` remains raw). |
| `mohabbat-next/build/assemble.go` & `main.go` | Encode `zstd.wasm` (Base64) and `MHBTPOOL` (Base122h), patch `<meta charset=utf-8><noembed>` at `0x40`, run `validatePolyglot(bytes)`, bundle loader JS modules + vendored `xterm.js`/addons/`xterm.css` into `MHBTPOOL`, emit HTML tail + `<plaintext hidden>` before `bootstrapOffset`. |
| `mohabbat-next/build/templates/html_tail.html.in` | Minimal deferred DOM loader that awaits `globalThis.__mhbtBoot(inst.exports)` + `<plaintext hidden>`. |
| `mohabbat-next/build/templates/browser-boot.js` | DOM takeover (`CSS1Compat`), pool extraction, URL param parsing, `?mount=` bootstrap, terminal mount, `washmhost` launch, and stdin-consumption tracking for conditional CRT turn-off. |
| `mohabbat-next/build/templates/browser-terminal.js` | Loader-owned `xterm.js` terminal, clipboard, context menu, File System Access API directory mount adapter, and `globalThis.MohabbatBrowser` API (migrated from `kabibi/browser/main.js`). |
| `mohabbat-next/build/templates/browser-crt.js` | Loader-owned 3D WebGL2 CRT pipeline + sculpted on-screen keyboard with optional branding hooks (migrated from `kabibi/browser/super-demo.js`). |
| `mohabbat-next/build/templates/browser-mount.js` | URL-to-`argv` translator + `?mount=` parser, archive unpackers (zip/tar/gz/zst/xz), toolchain resolver, and Git smart-HTTP shallow pack unpacker. |
| `mohabbat/washmhost/js/browser/index.js` | Expose stdin-consumed tracking, clean VFS mount hooks, and cooked-by-default TTY discipline (`ICANON`/`ECHO`/`ICRNL`/`ISIG`/`ONLCR`) with raw-mode bypass via `tty_set_mode`. |
| `kabibi/browser/install_wasip1.go` & `kabibi/browser/` | Strip embedded duplicate terminal runtime; delegate `/mount`, artifact download, and optional `configureUI` branding to `globalThis.MohabbatBrowser`. |
| `mohabbat-next/build/build_test.go` & JS test files | Base122h vectors, HTML tokenizer tests, JS unit tests (`node --test`), and real CDP browser E2E tests. |

---

## 10. Verification & Test Plan

1. **Go assembly & decoder tests (`mohabbat-next/build/build_test.go`)**:
   * `validatePolyglot()` passes after patching `<meta charset=utf-8><noembed>` at `0x40`, and rejects `peOffset < 0x5D`, `<` in `0x00..0x3F`, or `</noembed[\t\n\f />]` in the raw binary span.
   * Real HTML5 tokenizer check (`golang.org/x/net/html`) asserting the exact expected `<meta>`, `<noembed>`, `<script>`, and `<plaintext>` structure.
   * Cross-implementation Base122h test vectors covering `0x00`, `0x0D`, `0x3C`, and EOF padding across Go encoder, Zig decoder, and C# decoder.
   * `MHBTNODE` (`EOF - 64`) and `MHBTTAIL` (`EOF - 24`) remain at exact EOF.
2. **Browser loader unit tests (`node --test`)**:
   * URL-to-`argv` translation (valueless flags, single-char flags, key-value flags, repeatable keys, positional args, loader-param stripping).
   * `?mount=` spec parsing (matching `mount_args.zig` test cases), archive unpacking (zip, tar, tar.gz, tar.zst), and Git smart-HTTP advertisement/sideband/pack unpacking.
   * Terminal, on-screen keyboard, `?flat` mode, stdin-consumption turn-off suppression, and interactive directory mount adapter tests (migrated & expanded from `kabibi/browser/main.test.cjs`).
   * Browser `washmhost` cooked-default TTY tests (`mohabbat/washmhost/js/browser/index.test.js`): canonical line buffering, backspace editing, `ICRNL`, `ECHO`, `Ctrl-D` EOF, `Ctrl-C` `SIGINT`, `ONLCR` (`\n` -> `\r\n`), and raw-mode passthrough via `tty_set_mode(0, 1)`.
3. **Real CDP headless browser E2E tests (`go test`)**:
   * **Minimal vegetable (`demo-go.html`) over `file://` (100% offline):**
     * `document.compatMode === "CSS1Compat"`, zero `Runtime.exceptionThrown` / `console.error`.
     * No `MZ=` text node or `<noembed>` blobs remain in the DOM.
     * `.xterm` mounts and renders expected stdout (`hello`) with clean `\r\n` line breaks under default cooked `ONLCR`.
     * Because `demo-go` exits without consuming stdin, CRT turn-off animation is **not** played and output remains visible.
   * **Cooked-mode interactive vegetable:**
     * Verify line-buffered input, local echo, backspace editing, and Enter (`\r` -> `\n`) without enabling raw mode.
   * **URL parameters & `?flat`:**
     * Open with `?flat&verbose&name=world&_=pos1`: verify flat 2D xterm mode (no WebGL2 CRT stage), loader params stripped, and guest receives `["--verbose", "--name=world", "pos1"]` via Rusticated ABI `get_args`.
   * **URL `?mount=` against local HTTP test server:**
     * Serve a test `.tar.gz`/`.tar.zst`/`.zip` archive and a minimal Git smart-HTTP fixture; open `vegetable.html?mount=/work:<url>` and assert the guest reads the mounted files from `/work`.
   * **Real Kabibi vegetable (`release/dist/kabibi.html`):**
     * Boots cleanly in 3D CRT mode and `?flat` mode with zero uncaught exceptions, `.xterm` mounted, raw-mode TUI intact via `tty_set_mode(0, 1)`, no raw ANSI escape leakage, `?verbose` forwarded to Kabibi, and `globalThis.MohabbatBrowser` bound for `/mount`.
4. **Native & Node regressions**:
   * Windows `.exe` native launch, Linux/macOS shell launch (and cross-compilation), and `--platform=node` launch succeed.


