# Builder, Brot Launchers & Pool Format

Orchestrated by `mohabbat/build/` (`go run . [flags] <target>`, default output `release/dist/<target>.exe`).

## Toolchains & Components

- **Go** — builds Go WASM guests (`wasip1` + `rusticated-go` overlays), validates/extracts ELFs, and assembles vegetables.
- **Zig (`0.17.1`)** — builds freestanding `zwasm` runtimes (`x86_64`/`aarch64`, `-O ReleaseFast`), OS PALs (`windows`/`linux`/`darwin` × `x86_64`/`aarch64`), Unix Brot micro-launchers (`linux-{x86_64,aarch64}`, `android-aarch64`, `darwin-{x86_64,aarch64}`, `-O ReleaseSmall`), `zstd.wasm`, `kwemu.wasm`, `dload` workers, and `nodepty`.
- **.NET SDK (`dotnet`)** — builds AnyCPU `net462` Windows CLR host (`Program.cs`) and payload-free runner (`Runner.cs`).

## JIT Dependency Patching (`mohabbat/patch_go_deps.go`)

`build_go_project.go` calls `applyWasip1DepPatches` before compiling or testing a Go project. It scans the project's `go.mod` for `replace ... => ../mohabbat/rusticated-jit/...` directives, loads each target module from `GOMODCACHE` into memory, applies patches, and flushes only changed files into the gitignored `mohabbat/rusticated-jit/` tree:

- **Generic `wasip1` gate flips (`applyGateFlipsInMemory`):** Broadens Unix-like build tags and emits `_wasip1.go` overlay aliases where needed. Modules that already handle `wasip1` or only need targeted edits (`go-git/v5`, `adrianliechti/go-git`, `go-billy/v5`, `go-isatty`, `mvdan.cc/sh/v3`) are excluded from generic gate flips.
- **Targeted in-memory patches:** `regast` API rewrites (`u-root`), `filepath-securejoin`, `go-billy/v5`, `go-git/v5` (`worktree_rusticated_wasip1.go`), `adrianliechti/go-git` (`git rm --ignore-unmatch`), `mvdan.cc/sh/v3` (ejection, `kill`, `umask`), `atotto/clipboard`, `go-isatty`, and `termenv`.

On a fresh clone, plain `go test` inside a project whose `go.mod` references `mohabbat/rusticated-jit/` requires a prior build/test run through `mohabbat` to hydrate that directory.

## `MHBTPOOL` & Polyglot Layout (`mohabbat/build/assemble.go`)

```text
[Pool Header — 16 bytes]   Magic: "MHBTPOOL" | Version: u32 LE = 1 | Entry Count: u32 LE
[TOC Entries — N × 40 B]   Name: [u8; 32] (UTF-8 NUL-padded) | Offset: u32 LE | Length: u32 LE
[Raw Blobs]                PALs, runtime slices, brain.wasm, kwemu.wasm, JS/browser assets
```

Vegetable byte layout:
1. Windows AnyCPU PE host at offset `0`.
2. DOS stub (`0x00..0x3B`, ≤59 B, preserving `e_lfanew` at `0x3C`): `MZ=1;eval "$(tail -c +<BootstrapOffset> "$0")";exit\n`.
3. HTML5 header slack (`0x40..0x7C`): `<meta charset=utf-8><body bgcolor=#000 text=#000><noembed>`.
4. Unix Brot launchers and Node `starter.js`.
5. `<noembed id=z>` (`Base64(zstd.wasm)`) and `<noembed id=p>` (`Base122h(zstd(MHBTPOOL))`).
6. HTML boot tail (`templates/html_tail.html.in` + `<plaintext hidden>`) placed strictly *before* `BootstrapOffset`.
7. Unix `bootstrap.sh` at `BootstrapOffset`.
8. Optional 40-byte `MHBTNODE` trailer at `EOF - 64` (magic at `[32:40]`).
9. 24-byte `MHBTTAIL` trailer at exact `EOF` (magic at `[16:24]`).

On Unix, `bootstrap.sh` extracts the matching Brot launcher to a random `mktemp` path (`🐚︎XXXXXXXXXXXX`), invokes `exec "$tmp_exe" "$ME" "$POOL_OFFSET" "$POOL_LENGTH" "$@"`, and Brot queries `/proc/self/exe` (Linux/Android) or `_NSGetExecutablePath` (macOS), unlinks itself immediately, and scans `argv` for the **last** matching basename to defeat wrapper injections (e.g. Termux `libtermux-exec.so`).
