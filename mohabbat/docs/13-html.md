# 13 HTML Polyglot Vegetables in `mohabbat-next` Specification

**Related:** [2 Browser Host](./2-browser.md) · [2.1 Browser Eval](./2.1-eval.md) · [10 Mohabbat Redesign](./10-mohabbat-redesign.md) · [10.1 Build Orchestrator](./10.1-mohabbat-redesign-build.md)

---

## 1. Goal & Scope

Make every `mohabbat-next` vegetable an always-on triple polyglot:
1. **Valid Windows PE executable (`.exe`)** — runs natively via the embedded Windows host.
2. **Valid POSIX shell script** — runs directly on Linux, macOS, and Android via `dos_stub.txt.in` → `bootstrap.sh`.
3. **Valid HTML5 document (`.html`)** — opens directly in a web browser (over `http://`, `https://`, or `file://` with zero re-downloads and zero file pickers), decodes the embedded `zstd.wasm` and `MHBTPOOL` straight from the DOM, switches to Standards Mode, mounts `xterm.js` + browser host, and runs the application WASM.

**Scope boundaries:**
* **Targets `mohabbat-next` only.** Legacy `mohabbat/washmhost` packaging is out of scope, though `mohabbat-next` bundles `mohabbat/washmhost/js/browser/index.js` into the pool in the same way Node mode already bundles `mohabbat/washmhost/js/node/index.js`.
* **Application-agnostic.** Works for any `mohabbat-next` vegetable (`kabibi`, demos, or other Rusticated WASM apps) — the HTML boot path is generic, not Kabibi-specific.
* **Self-contained versioning.** Every vegetable carries its own loaders (`Program.cs`, Unix Brot, `starter.js`, `zstd.wasm`), so old and new vegetables never need to decode each other's pools.
* **Out of scope for this spec:** Windows `.bat` polyglot (unavoidable line-1 stdout echo because byte `0x00` must be `M` rather than `@`, plus `.bat` cannot directly `exec` itself as a PE without copying/hardlinking) and direct `node vegetable.js` execution (blocked by V8's full-file parser + 2-byte `*/` comment terminator colliding with raw binary PE/zstd bytes; Node mode remains available via `--platform=node`).

---

## 2. Polyglot Binary Layout

The Windows PE header leaves two small regions before `PE\0\0` (at offset `0x80` in `csc.exe` output):
* `0x00..0x3B` (60 bytes; capped at 59 bytes in `mohabbat-next/build/assemble.go`): holds the `MZ` magic and the POSIX shell trampoline.
* `0x3C..0x3F` (4 bytes): `e_lfanew` (`0x80 0x00 0x00 0x00`).
* `0x40..0x7F` (64 bytes): DOS stub slack before `PE\0\0`, **well inside HTML5's 1024-byte encoding prescan window**.

```text
Offset        Size / Region    Content                                       Seen by
------------  ---------------  --------------------------------------------  ----------------------------------
0x00..0x3B    <= 59 bytes      MZ=1;eval "$(tail -c +OFF "$0")";exit\n       PE: MZ magic
                                                                             sh: evaluates bootstrap.sh & exits
                                                                             HTML: brief text node (wiped on takeover)

0x3C..0x3F    4 bytes          e_lfanew (0x80, 0x00, 0x00, 0x00)             PE: offset to PE\0\0
                                                                             sh: never reached
                                                                             HTML: 4 bytes before <meta>

0x40..0x5C    29 bytes         <meta charset=utf-8><noembed>                 PE: unused DOS stub bytes
                                                                             sh: never reached
                                                                             HTML: locks UTF-8 encoding & enters
                                                                                   RAWTEXT mode (hidden, not CSS)

0x80..        PE + native      Windows host PE (.exe)                        PE: mapped by Windows loader
                               5 raw Brot launchers (Linux/Android/Darwin)   sh: extracted by offset/length
                               Node starter.js                               HTML: swallowed inside <noembed>

<zstd_tag>    Base64           </noembed><noembed id=z>Base64(zstd.wasm)</noembed>
                                                                             PE: overlay (ignored)
                                                                             sh: before bootstrapOffset (unseen)
                                                                             HTML/Node: zstd.wasm payload

<pool_tag>    Base122h         <noembed id=p>Base122h(zstd(MHBTPOOL))</noembed>
                                                                             PE/sh/Node/HTML: single shared pool

<html_tail>   Boot script      <script>/* ~15-line DOM loader */</script><plaintext hidden>
                                                                             sh: before bootstrapOffset (unseen)
                                                                             HTML: runs loader; <plaintext> hides
                                                                                   everything to EOF with no close tag

<bootstrap>   bootstrapOffset  bootstrap.sh                                  sh: tail -c +BootstrapOffset "$0"
                                                                             HTML: swallowed by <plaintext hidden>

EOF - 64      40 bytes         MHBTNODE trailer (optional)                   Windows host: RunNodeMode()
                                                                             HTML: swallowed by <plaintext hidden>

EOF - 24      24 bytes         MHBTTAIL trailer (exact EOF)                  Windows host: shared pool locator
                                                                             HTML: swallowed by <plaintext hidden>
```

### Key Layout Invariants

1. **HTML tags and `<script>` MUST precede `bootstrapOffset`.**
   `dos_stub.txt.in` runs `eval "$(tail -c +{{.BootstrapOffset}} "$0")"`. POSIX `sh`/`bash` parses the entire string passed to `eval` for syntax before executing line 1. Placing `</noembed>...<script>...</script><plaintext hidden>` *before* `bootstrapOffset` guarantees `sh` never sees HTML/JS syntax.
2. **EOF trailers remain untouched.**
   `Program.cs` reads `MHBTTAIL` at `EOF - 24` and `MHBTNODE` at `EOF - 64`. `<plaintext hidden>` swallows everything to EOF without a closing tag (unlike `<!--`, which can be closed prematurely by `-->` or `--!>`), keeping both `bootstrap.sh` and the binary trailers hidden from the browser.
3. **Why `<noembed>` instead of `<style>` or `<script type=x>`.**
   * `<noembed>` switches the HTML5 parser into `RAWTEXT` state when scripting is enabled, is hidden by default (`display: none` / not rendered), and **never triggers CSS parsing** on multi-MB binary payloads (unlike `<style>`).
   * `<script type=x>` is unsafe for payloads because HTML5 script tokenization still tracks `<!--` + `<script` escaping rules.
4. **HTML5 RAWTEXT collision and prescan checks.**
   * `assembleVegetable()` MUST verify `peOffset >= 0x5D` (`0x40 + len("<meta charset=utf-8><noembed>")`).
   * `assembleVegetable()` MUST reject any `<` byte (`0x3C`) in `0x00..0x3F` so the HTML5 encoding prescan cleanly reaches `<meta charset=utf-8>` at `0x40`.
   * `assembleVegetable()` MUST assert that the raw binary span `0x5D..<zstd_tag>` contains no case-insensitive `</noembed` followed by `\t`, `\n`, `\f`, ` `, `/`, or `>` (the exact HTML5 RAWTEXT end-tag condition).
   * Neither Base64 (`<noembed id=z>`) nor Base122h (`<noembed id=p>`) can ever emit `<`, so their `<noembed>` containers cannot close prematurely.

---

## 3. Base122h Pool Encoding (`+14.3%`)

All vegetables encode the single compressed `MHBTPOOL` blob with **Base122h** (an HTML-safe Base122 variant) so the browser can read `p.textContent` straight from the already-loaded DOM on both `http://` and `file://` without re-downloading. For a ~14 MB compressed `kabibi` pool, Base122h adds ~2.0 MB (**~16.1–16.2 MB** total including compressed browser assets).

### 3.1 Encoding Rules

* **Why Base122h instead of standard Base122:** Standard Base122 forbids `0x00`, `\n`, `\r`, `"`, `&`, `\`, which **does not forbid `<`**. Inside `<noembed>` with `<meta charset=utf-8>`, only **3** ASCII bytes are unsafe:
  1. `0x00` (NUL — HTML5 replaces with `U+FFFD`)
  2. `0x0D` (`\r` — HTML5 normalizes `\r` to `\n`)
  3. `0x3C` (`<` — prevents `</noembed` end-tag close)
* **Bit stream:** Read the compressed `MHBTPOOL` bytes as a stream of 7-bit chunks (`0..127`):
  * If a 7-bit chunk `v` is **not** in `{0x00, 0x0D, 0x3C}` (~97.7% of chunks): emit `v` directly as a 1-byte UTF-8 character (`0x00..0x7F`).
  * If `v` **is** one of the 3 forbidden values (`k` in `0, 1, 2`): pair it with the next 7-bit chunk `v_next` (or `k = 3` as an EOF sentinel if no next chunk exists) and emit the 2-byte UTF-8 sequence for code point `0x100 + (k << 7) + v_next` (`U+0100..U+02FF`, Latin Extended-A/B — valid UTF-8, no C1 controls, no surrogate pairs, no `<`).
* **Zero extra escaping bloat:** Each 2-byte UTF-8 escape encodes 14 input bits (`7 + 7`), keeping the exact **8/7 (`+14.3%`)** UTF-8 density floor.

### 3.2 Shared Decoder & Performance

* **Shared Zig decoder:** Implement `base122.zig` once next to `mohabbat-next/brot/unix/src/decompress.zig`, shared by both `zstd.wasm` and the Unix Brot launcher.
* **In-place decode in `zstd.wasm`:** Because Base122h output is strictly smaller than its input and the decoder reads ahead by at most 1 byte, `zstd.wasm` decodes Base122h **in-place** inside the input buffer before `decompressZstd`.
* **Windows host:** `mohabbat-next/brot/windows-host/Program.cs` implements the matching ~25-line C# decoder, pinned against `base122.zig` via Go-generated test vectors.
* **Startup cost:** ~8–15 ms scalar on native (~2–4 ms with a `u64` `0x80`-mask fast path) and ~25–50 ms in browser WASM (including `TextEncoder.encodeInto` directly into `zstd_alloc` linear memory).

---

## 4. Shared `zstd.wasm` & Browser Boot Sequence

`mohabbat-next` already compiles `zstd.wasm` (`mohabbat-next/brot/node/zstd_wasm.zig`, built by `buildZigZstdWasm` in `mohabbat-next/build/steps_zig.go`) exporting `zstd_alloc` and `zstd_decompress`.

### 4.1 WASM Interface

* **Imports:**
  * `env.js_eval(ptr: [*]const u8, len: usize) -> void`: evaluates a UTF-8 JS snippet from WASM linear memory.
  * **Node compatibility:** `mohabbat-next/brot/node/starter.js` decodes Base64 `zstd.wasm` with `Buffer.from(..., 'base64')` and passes `{ env: { js_eval() {} } }` at instantiation.
* **Exports:**
  * `zstd_alloc(len: usize) -> ?[*]u8` (shared)
  * `zstd_decompress(in_ptr: [*]const u8, in_len: usize) -> u64` (shared; decodes Base122h in-place if needed or via `browser_boot`)
  * `browser_boot(pool_ptr: [*]const u8, pool_len: usize) -> u32` (Browser-only entry point)

### 4.2 Keeping JS Out of `zstd.wasm`

`zstd.wasm` stays purely a decoder/extractor:
1. `browser_boot` decodes Base122h in-place, calls `decompressZstd`, and parses the `MHBTPOOL` TOC (`"MHBTPOOL"`, version `1`, 40-byte entries) in Zig.
2. It looks up `browser-boot.js` inside `MHBTPOOL` and passes it to `env.js_eval`.
3. `browser-boot.js` (an ordinary lintable/testable JS file stored in `MHBTPOOL`) handles the DOM takeover, mounts `xterm.js` + `xterm.css`, loads `washmhost-browser.js` (`mohabbat/washmhost/js/browser/index.js`), and instantiates `brain.wasm` (and `kwemu.wasm` if present). Editing UI/host boot logic never requires rebuilding `zstd.wasm`.

### 4.3 Takeover Timing & Quirks-Mode Fix

Because byte `0x00` is `MZ`, the browser initially parses the page in **Quirks Mode** (`document.compatMode === "BackCompat"`), and the `MZ=1;eval...` text node briefly flashes on screen until the takeover runs.

* **Critical HTML5 constraint:** Calling `document.open()` synchronously from an inline `<script>` during parsing (`script nesting level > 0`) is **silently ignored** per step 5 of the HTML `document.open()` algorithm, which would leave the page stuck in Quirks Mode with the multi-MB `<noembed>` nodes still in DOM memory.
* **Fix:** The tiny inline `<script>` schedules the boot/takeover in a **separate task** (e.g., `setTimeout(boot, 0)` or `DOMContentLoaded`), reads `z.textContent` (`atob` → `zstd.wasm`) and `p.textContent` (`TextEncoder.encodeInto` into `zstd_alloc`), and invokes `browser_boot`.
* `browser-boot.js` then executes:
  ```js
  document.open();
  document.write('<!DOCTYPE html>...');
  document.close();
  ```
  Running in a non-parser task causes `document.open()` to reset `document.compatMode` to `"CSS1Compat"` (Standards Mode, step 16) and discard the `MZ=` text node and `<noembed>` DOM nodes. Because `document.open()` also erases all existing `window`/`document` event listeners (steps 9–10), `browser-boot.js` registers all application/terminal listeners **after** `document.close()`.

---

## 5. Browser Host, `xterm.js`, and Async I/O

* **Browser host:** Reuse `mohabbat/washmhost/js/browser/index.js` (`globalThis.washmhostExports`), preserving the project's **async I/O** contract with no `SharedArrayBuffer` requirement (works on `file://` and plain static HTTP hosts without `COOP`/`COEP` headers).
  * *Open verification item:* confirm `mohabbat/washmhost/js/browser/index.js` covers the full ABI expected by `mohabbat-next` WASM guests.
* **`xterm.js` / `xterm.css`:** Must be sourced (e.g., pinned vendor copy or build-time fetch) and bundled into `MHBTPOOL` alongside `browser-boot.js` and `washmhost-browser.js`.

---

## 6. Affected Files (`mohabbat-next`)

| File | Responsibility |
|---|---|
| `mohabbat-next/brot/unix/src/base122.zig` | New shared Base122h decoder (used by `zstd.wasm` and Unix Brot). |
| `mohabbat-next/brot/node/zstd_wasm.zig` | Add `env.js_eval` import, `browser_boot` export, Base122h decode, and `MHBTPOOL` TOC lookup. |
| `mohabbat-next/build/steps_zig.go` | Export `browser_boot` in `buildZigZstdWasm()`. |
| `mohabbat-next/brot/node/starter.js` | Decode Base64 `zstd.wasm` and pass `{ env: { js_eval() {} } }`. |
| `mohabbat-next/brot/windows-host/Program.cs` | Decode Base122h `MHBTPOOL` (and `zstd.wasm` Base64 in Node mode). |
| `mohabbat-next/build/assemble.go` | Encode `zstd.wasm` (Base64) and `MHBTPOOL` (Base122h), patch `<meta charset=utf-8><noembed>` at `0x40`, run `validatePolyglot(bytes)` (PE + shell stub + `<` prescan + `</noembed` RAWTEXT check), emit HTML tail + `<plaintext hidden>` before `bootstrapOffset`. |
| `mohabbat-next/build/templates/` | Add HTML tail template (`<script>` deferred loader + `<plaintext hidden>`) and `browser-boot.js`. `dos_stub.txt.in` remains within 59 bytes. |
| `mohabbat-next/build/build_test.go` | Add `base122.zig` vs C# test vectors, polyglot HTML tokenizer tests (`golang.org/x/net/html`), and negative collision tests. |

---

## 7. Verification & Test Plan

1. **Go assembly & decoder tests (`mohabbat-next/build/build_test.go`)**:
   * `validatePolyglot()` passes after patching `<meta charset=utf-8><noembed>` at `0x40`, and rejects `peOffset < 0x5D`, `<` in `0x00..0x3F`, or `</noembed[\t\n\f />]` in the raw binary span.
   * Real HTML5 tokenizer check asserting the exact expected `<meta>`, `<noembed>`, `<script>`, and `<plaintext>` structure.
   * Cross-implementation Base122h test vectors covering `0x00`, `0x0D`, `0x3C`, and EOF padding across Go encoder, Zig decoder, and C# decoder.
   * `TestAssembleVegetableBashHandoff` passes unchanged; `MHBTNODE` (`EOF - 64`) and `MHBTTAIL` (`EOF - 24`) remain at exact EOF.
2. **Native & Node regressions**:
   * Windows `.exe` native launch, Linux/macOS shell launch, and `--platform=node` launch succeed.
3. **Browser E2E test (headless Chromium over `file://`)**:
   * Open a small assembled vegetable (`wasm-brain.zst`) renamed to `.html` directly via `file://`:
     * `document.compatMode === "CSS1Compat"` (Standards Mode).
     * No `MZ=` text node or `<noembed>` binary blobs remain in the DOM.
     * `xterm.js` mounts and renders expected output from `brain.wasm`.

