# HTML Polyglot Vegetables & Browser Host

Every full Mohabbat vegetable is a triple polyglot: a Windows PE (`.exe`), a POSIX shell script, and a self-contained HTML5 document (`.html`). Opening it in a browser—over `http://`, `https://`, or `file://` with zero re-downloads and no `SharedArrayBuffer`/`COOP`/`COEP` headers—decodes `zstd.wasm` and `MHBTPOOL` directly from the DOM and boots the guest WASM application.

## 1. Polyglot Binary Layout (`mohabbat/build/assemble.go`)

| Offset / Region | Content | PE / Shell / HTML Behavior |
| --- | --- | --- |
| `0x00..0x3B` (≤59 B) | `MZ=1;eval "$(tail -c +OFF "$0")";exit\n` | PE magic; POSIX shell evaluates `bootstrap.sh` and exits; brief HTML text node discarded during takeover |
| `0x3C..0x3F` (4 B) | `e_lfanew` (`0x80`) | PE header offset |
| `0x40..0x7C` (61 B) | `<meta charset=utf-8><body bgcolor=#000 text=#000><noembed>` | Inside HTML5's 1024-byte encoding prescan; locks UTF-8, paints black-on-black, enters hidden RAWTEXT mode without CSS parsing |
| `0x80..` | Windows PE, 5 Unix Brot launchers, Node `starter.js` | Swallowed inside `<noembed>` |
| `<noembed id=z>` | `Base64(zstd.wasm)` | Embedded Zstd + Base122h decoder |
| `<noembed id=p>` | `Base122h(zstd(MHBTPOOL))` | Single shared compressed pool |
| HTML boot tail | `templates/html_tail.html.in` + `<plaintext hidden>` | Placed strictly *before* `BootstrapOffset` so POSIX `sh` never sees HTML/JS; `<plaintext hidden>` hides everything to EOF |
| `BootstrapOffset..EOF` | `bootstrap.sh`, optional `MHBTNODE` (`EOF-64`), `MHBTTAIL` (`EOF-24`) | Shell/Windows trailers, hidden from browser |

**Build-time HTML5 safety gates (`assemble.go`):**
- Verifies `peOffset >= 0x40 + len(htmlMetaNoembed)`.
- Rejects any `<` (`0x3C`) in `0x00..0x3F` so encoding prescan reaches `<meta charset=utf-8>`.
- Rejects any case-insensitive `</noembed` followed by `\t`, `\n`, `\f`, ` `, `/`, or `>` in the raw binary span before `</noembed>`.
- Uses `<noembed>` (RAWTEXT, no CSS parsing) instead of `<style>` or `<script type=x>` (which still tracks `<!--` + `<script`).

## 2. Base122h Pool Encoding (`+14.3%`)

Inside `<noembed>` with UTF-8, only 3 ASCII bytes are unsafe: `0x00` (NUL → `U+FFFD`), `0x0D` (`\r` → `\n`), and `0x3C` (`<` → premature `</noembed`). Base122h reads the compressed pool as MSB-first 7-bit chunks:

- Safe chunks (`~97.7%`) emit as 1-byte ASCII (`0x00..0x7F`).
- Unsafe chunks (`k ∈ {0,1,2}`) pair with the next 7-bit chunk `v_next` into a 2-byte UTF-8 code point `0x100 + (k << 7) + v_next` (or `0x280 + v` at EOF when `k = 3`).
- Every 2-byte escape carries 14 input bits, preserving the `8/7` (`+14.3%`) size floor. Shared Zig decoder: `mohabbat/brot/unix/src/base122.zig` (in-place decode in `zstd.wasm`, matched in `Program.cs`).

## 3. `zstd.wasm` Interface & Standards-Mode Takeover

- **`zstd.wasm` (`mohabbat/brot/node/zstd_wasm.zig`):**
  - Import: `env.js_eval(ptr, len)`.
  - Exports: `zstd_alloc(len)`, `b122_decode_inplace(ptr, len)`, `zstd_decompress(in_ptr, in_len)`, `browser_boot(pool_ptr, pool_len)`, `pool_ptr()`, `pool_len()`.
- **Takeover (`templates/html_tail.html.in`, `templates/browser-boot.js`):**
  1. Defers via `setTimeout(..., 0)` because `document.open()` called synchronously during HTML parsing is silently ignored by HTML5.
  2. Instantiates `zstd.wasm`, writes `p.textContent` via `TextEncoder.encodeInto` into `zstd_alloc`, calls `browser_boot`, and awaits `globalThis.__mhbtBoot(inst.exports)`.
  3. `browser-boot.js` parses `MHBTPOOL` (magic, version `1`, 40-byte TOC), switches to Standards Mode (`CSS1Compat`) via `document.open(); document.write('<!DOCTYPE html>...'); document.close();` (discarding the `<noembed>` blobs), and boots `washmhost-browser.js`, `browser-terminal.js`, `browser-crt.js`, `browser-mount.js`, pinned `xterm.js` + addons, `brain.wasm`, and `kwemu.wasm`.

## 4. Loader-Owned Browser Runtime & `/dev/eval`

- **Cooked-by-default TTY discipline:** Starts in cooked mode (`ICANON`, `ECHO`, `ICRNL`, `ISIG`, `OPOST`/`ONLCR`); interactive TUIs opt into raw mode via `tty_set_mode(0, 1)`.
- **Display modes:** Defaults to 3D WebGL2 CRT + on-screen keyboard (`browser-crt.js`), falling back to flat 2D `xterm.js` on `?flat`/`?super_demo=0` or WebGL2 failure. Power-off collapse plays only when an interactive process consumed stdin.
- **Host JS API (`globalThis.MohabbatBrowser`):** Exposes interactive File System Access API directory picker and handle RPC (`selectMountDirectory`, `selectedMountDirectoryName`, `takePendingMountDirectoryId`, `mountedDirOp`, `cancelMountSelection`), `downloadLoadedArtifact()` (`.exe` on Windows, `.sh` on POSIX), and optional `configureUI(opts)`.
- **URL `?mount=...` & `?argv`:** Repeatable `?mount=<spec>` matching native `--mount` ([mounts.md](mounts.md))—except GitHub repo URLs default to `/home/user/<repo>` and mount lazily via the GitHub Trees API + `raw.githubusercontent.com`—plus query-to-`argv` forwarding.
- **Browser `/dev/eval` (`mohabbat/js/browser/index.js`):** Separate from `dload`. `path_open("/dev/eval")` returns an async proxy handle; `write(chunk)` buffers UTF-8 JS source and `read(maxLen)` evaluates `(0, eval)(code)`, awaits `Promise.resolve(result)`, and streams `[0x00 | utf8_result]` or `[0x01 | utf8_error]`. Callers passing structured values to Go serialize with `JSON.stringify`.
