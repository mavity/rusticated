# 12 `--mount` Archive, Toolchain & Micro-Git Mounting Specification

**Related:** [11 `kwemu` in `washmhost`](./11-kwemu.md) · [11.1 `kwemu` in `mohabbat-next`](./11.1-kwemu-mohabbat-next.md) · [10.4 `zwasm`](./10.4-zwasm.md) · [10.9 PAL Async Uplift](./10.9-pal-async-uplift.md)

---

## 1. Goal & Scope

Add a repeatable `--mount <parameter>` CLI option for Kabibi when run as a WebAssembly vegetable (not via web, and not as a native binary).

`--mount` lets a user attach compressed archives, remote URLs, Git HTTP repositories, or built-in AArch64 Linux toolchains (`go`/`golang`, `rust`, `c`, `zig`) as directories inside the loaded WASM guest's filesystem—visible to both the root guest (`kabibi.wasm`) and any child `kwemu.wasm` processes it spawns.

This document specifies the shared contract and how to implement it in:
1. **`mohabbat-next` / `zwasm` runtime** (implemented first).
2. **Legacy `mohabbat/washmhost`** (Go host).

All runtime I/O in `mohabbat-next` MUST remain asynchronous (driven by PAL `Overlapped` completions, never blocking I/O).

---

## 2. CLI Contract & Parameter Parsing

### 2.1 Flag & Environment Guard

* **Flag:** `--mount <parameter>` (and `--mount=<parameter>`), repeatable any number of times.
* **WASM vegetable only:** Intercepted and consumed by the host runtime (`mohabbat-next/runtime` or `washmhost`) before forwarding remaining arguments to the guest via `get_args`.
* **Native `kabibi` guard:** In `kabibi/main.go`, register `--mount` on `pflag` (so it does not fall through to `aiFallback`). When invoked on a native build, print a clear error (`--mount is only supported when running kabibi as a WASM vegetable`) and exit non-zero. Document `--mount` in `cliHelp` as WASM-only.

### 2.2 `<mount-path>:<source>` Disambiguation

Because sources can themselves contain colons (Windows drive letters and URL schemes), splitting `<parameter>` into `(mountPath, source)` uses the following rule:

1. If `<parameter>` matches a **Windows drive path** (`^[A-Za-z]:[\\/]`, e.g. `C:\foo.zip`, `D:/data.tar.gz`) or a **URL scheme** (`^[A-Za-z][A-Za-z0-9+.-]*://`, e.g. `https://example.com/a.tgz`), treat the entire string as `<source>` with no explicit `<mount-path>`.
2. Otherwise, if `<parameter>` contains `:`, split on the **first `:`**:
   * Left side = `<mount-path>` (normalized to a clean POSIX absolute path starting with `/`; reject empty or traversal `..` escaping `/`).
   * Right side = `<source>` (may itself be a Windows drive path, URL, local path, or toolchain name).
3. Otherwise, the entire string is `<source>` and `<mount-path>` uses the default for that source kind.

Examples:
* `go` → mount `/opt/go`, source `go`
* `/tools/go:go` → mount `/tools/go`, source `go`
* `C:\archives\foo.tar.gz` → mount `/opt/foo`, source `C:\archives\foo.tar.gz`
* `/data:C:\archives\foo.tar.gz` → mount `/data`, source `C:\archives\foo.tar.gz`
* `https://github.com/org/repo` → mount `/opt/repo`, source `https://github.com/org/repo`
* `/src/app:https://github.com/org/repo` → mount `/src/app`, source `https://github.com/org/repo`

### 2.3 Default Mount Paths

* **Toolchain presets:**
  * `go`, `golang` → `/opt/go`
  * `zig` → `/opt/zig`
  * `rust` → `/opt/rust` (plus dependency `c` / `crt-musl` at `/`)
  * `c` → `/`
* **Archives (local file or URL):** `/opt/<basename-without-compression-extension>`
  * Strip compound extensions first (case-insensitive): `.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar.bz2`, then single extensions: `.tgz`, `.txz`, `.tzst`, `.tbz2`, `.zip`, `.apk`, `.tar`, `.gz`, `.xz`, `.zst`, `.bz2`.
* **Git HTTP repositories:** `/opt/<repo-name>` (last non-empty URL path segment with trailing `.git` stripped).

---

## 3. Source Types, Caching & Unpacking (v1)

### 3.1 Built-in Toolchains (`go`/`golang`, `rust`, `c`, `zig`)

Resolve upstream AArch64 Linux archives using the same mirror logic as `mohabbat/cmd/pack-toolchains/main.go`:

| Preset | Upstream Resolver | Strip Components | Default Mount | Auto-Injected Env / `PATH` |
|---|---|---|---|---|
| `c` / `crt-musl` | Alpine `latest-stable` `main` + `community` aarch64 `APKINDEX.tar.gz` (`musl`, `musl-dev`, `libgcc`, `binutils`, `gcc`, `ca-certificates-bundle` + transitive deps) | `0` | `/` | `PATH+=/usr/bin` |
| `zig` | `https://ziglang.org/download/index.json` → latest stable `aarch64-linux` tarball (+ `shasum`) | `1` | `/opt/zig` | `PATH+=/opt/zig`, `ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache` |
| `go` / `golang` | `https://go.dev/dl/?mode=json` → first stable `linux` + `arm64` `.tar.gz` (+ `sha256`) | `1` | `/opt/go` | `PATH+=/opt/go/bin`, `GOROOT=/opt/go`, `CGO_ENABLED=0`, `GOCACHE=/tmp/go-cache`, `GOPATH=/home/user/go` |
| `rust` | `https://static.rust-lang.org/dist/channel-rust-stable.toml` → `rustc`, `rust-std`, `cargo` for `aarch64-unknown-linux-musl` (+ `xz_hash`), plus implicit `c` (`crt-musl`) dependency | `2` | `/opt/rust` (and `/` for `c`) | `PATH+=/opt/rust/bin`, `CARGO_HOME=/home/user/.cargo`, `LD_LIBRARY_PATH=/lib:/usr/lib:/opt/rust/lib` |
| `python` | Alpine `latest-stable` `main` + `community` aarch64 `APKINDEX.tar.gz` (`python3`, `ca-certificates-bundle` + transitive deps), plus implicit `c` (`crt-musl`) dependency | `0` | `/` | `PATH+=/usr/bin`, `PYTHONDONTWRITEBYTECODE=1`, `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`, `LD_LIBRARY_PATH=/lib:/usr/lib` |
| `node` | Alpine `latest-stable` `main` + `community` aarch64 `APKINDEX.tar.gz` (`nodejs`, `npm`, `ca-certificates-bundle` + transitive deps), plus implicit `c` (`crt-musl`) dependency | `0` | `/` | `PATH+=/usr/bin`, `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`, `LD_LIBRARY_PATH=/lib:/usr/lib` |

**Caching & verification:**
* Cache each downloaded compressed archive in its **original compressed format** (no repacking to local ZIPs in v1) under `<user-home>/.cache/mohabbat/mounts/<toolchain>/` (falling back to `$TMPDIR/mohabbat-mounts/` if home is unavailable).
  * Windows: `%USERPROFILE%\.cache\mohabbat\mounts\`
  * macOS / Linux / Android: `$HOME/.cache/mohabbat/mounts/` (or `$XDG_CACHE_HOME/mohabbat/mounts/` in Node).
* Write downloads atomically to `<file>.tmp` and rename on completion.
* Store a sidecar `<file>.sha256` (or verify against upstream SHA-256 when provided by `go.dev`, `ziglang.org`, `channel-rust-stable.toml`).
* On subsequent runs, if the cached file exists and its SHA-256 matches, skip downloading.
* Unpack directly from the cached compressed archive into raw in-memory VFS nodes.
* `MountTable.fillStat` assigns a unique `(dev, ino)` pair (`dev = 0x4d484254`, `ino = @intFromPtr(node)`) so musl's `dlopen` does not deduplicate distinct `.so` files to the same handle.

### 3.2 Local Compressed Files & Remote Archive URLs

* **No root stripping (v1):** Apart from built-in toolchains above, mount the archive's root directly at `<mount-path>` without stripping top-level directories.
* **No local repacking (v1):** Read local files or downloaded URL bytes and unpack directly into raw memory.
* **Format detection by magic bytes** (with filename/Content-Type only as tie-breaker for plain `.tar`):
  * ZIP: `50 4B 03 04` (or `50 4B 05 06`)
  * Gzip: `1F 8B` → decompress, then inspect inner stream for tar (`ustar` at offset 257)
  * XZ: `FD 37 7A 58 5A 00` → decompress, then tar
  * Zstd: `28 B5 2F FD` → decompress, then tar
  * Bzip2: `42 5A 68` → decompress, then tar
  * Raw Tar: `ustar` at offset 257
* Preserve POSIX file modes (executable bits `0o755` are required for binaries) and Unix symlinks. Convert tar hardlinks (`TypeLink`) into symlinks or shared byte slices.

### 3.3 Micro-Git Smart HTTP Shallow Receiver (`depth=1`)

Instead of pattern-matching hostnames like `github.com`, detect any HTTP(S) Git repository via the Git Smart HTTP protocol:

1. **Protocol probe (for any HTTP(S) URL):**
   * Send `GET <url>/info/refs?service=git-upload-pack` with `Accept: application/x-git-upload-pack-advertisement`.
   * If the response is not `200 OK` with `Content-Type: application/x-git-upload-pack-advertisement` and `<url>` does not end in `.git`, retry once with `<url>.git/info/refs?service=git-upload-pack`.
   * If neither responds as a Smart HTTP Git endpoint, fall back to normal archive download + magic-byte detection.
2. **Ref discovery:**
   * Parse pkt-line frames (`4-hex-len` + payload, `0000` flush) from the advertisement.
   * Identify the `HEAD` OID (and its `symref=HEAD:refs/heads/...` target if present) and server capabilities (`side-band-64k`, `ofs-delta`, `shallow`, `no-progress`).
3. **Shallow packfile fetch (`depth 1`):**
   * Send `POST <base>/git-upload-pack` with `Content-Type: application/x-git-upload-pack-request`:
     ```
     want <head-oid> side-band-64k ofs-delta shallow no-progress\n
     deepen 1\n
     0000
     done\n
     ```
   * Demultiplex side-band-64k packets (channel `1` = raw `PACK` bytes, channel `2` = progress, channel `3` = fatal error).
4. **In-memory `PACK` v2 decoding & tree checkout:**
   * Verify `PACK` header (`PACK`, version 2, object count).
   * Decode each object: `OBJ_COMMIT (1)`, `OBJ_TREE (2)`, `OBJ_BLOB (3)`, `OBJ_TAG (4)`, `OBJ_OFS_DELTA (6)`, `OBJ_REF_DELTA (7)` (zlib-inflated payloads; apply Git delta instructions `copy`/`insert` recursively against base objects).
   * Compute SHA-1 of `<type> <size>\0<data>` for `REF_DELTA` lookup and tree traversal.
   * Locate the root tree OID from the `HEAD` commit object, recursively walk tree entries (`100644` file, `100755` executable, `120000` symlink, `040000` directory), and populate the in-memory mount directory at `<mount-path>`.

---

## 4. In-Memory Mount Table & Overlay VFS Semantics

Both runtimes implement the same logical VFS overlay:

* **Data model:** Each mount owns an in-memory tree of nodes (`file { data: []const u8, mode: u32, mtime_ns: i64 }`, `dir { children, mode }`, `symlink { target: []const u8, mode }`), indexed by normalized POSIX path.
* **Lookup order:**
  * Check mounts in reverse registration order (last mount wins for identical paths).
  * For a `/` overlay mount (e.g. `c` / `crt-musl`): if a path is not present in the mount, fall through transparently to the host OS filesystem.
  * Synthesize ancestor directories (e.g. `/opt` when `/opt/go` is mounted) so `stat("/opt")` and `readdir("/")` / `readdir("/opt")` succeed even on Windows where `/opt` does not exist on disk.
  * When `readdir` targets a directory that exists in both the host filesystem and one or more mounts (e.g. `/` or `/usr`), merge entries without duplicates.
* **Read-only enforcement:**
  * Opening a mounted file with write/create/truncate flags, or calling `path_remove`, `path_rename`, `path_mkdir`, `path_chmod`, `path_set_times`, `path_link`, `path_symlink` on a mounted read-only path returns `EROFS` / `EACCES` (unless the target is in an unmounted host path under a `/` overlay, e.g. `/tmp` or user CWD).
* **Symlink resolution:** Follow symlinks within mounts (up to 40 hops, returning `ELOOP` on cycles) for `path_open` and `path_stat` (without `NOFOLLOW`), and return the raw target for `path_readlink` and `path_stat(NOFOLLOW)`.
* **`kwemu` executable dispatch:**
  * Executable resolution (`resolveExecutableForKwemu` / `kwemu_spawn.zig`) MUST check the mount table before/alongside the host filesystem when resolving `program` (explicit path or via `PATH`), reading `#!` shebangs, and inspecting the 64-byte ELF64 AArch64 header.
  * Mounted `kwemu` children inherit the same mount table and augmented `PATH`/env so `/opt/go/bin/go`, `/opt/zig/zig`, `/opt/rust/bin/rustc`, `/usr/bin/gcc` execute directly from memory.

---

## 5. Implementation Plan: `mohabbat-next` / `zwasm` (Stage 1)

### 5.1 Module Layout (`mohabbat-next/runtime/src/`)

Add focused freestanding Zig modules to `mohabbat-next/runtime/src/`:

1. **`mount_args.zig`**
   * Parse `--mount` / `--mount=<spec>` out of the raw NUL-delimited buffer returned by `pal_bridge.abi().get_args`.
   * Implement the Windows drive-letter / URL-scheme / first-`:` splitter and default mount-path derivation.
   * Produce a filtered `root_args_packed` + `root_args_count` for `root_ctx` (so `kabibi.wasm` never sees `--mount` in `os.Args`) and a list of `MountSpec` items.
2. **`mount_fs.zig`**
   * In-memory VFS tree (`MountTable`, `MountEntry`, `VfsNode`) backed by `g.alloc()` (the TLSF + direct OS page allocator in `pal_bridge.zig`, which already allocates chunks `>= 32 KiB` directly via `pal_abi.alloc_mem` so multi-hundred-MB unpacked toolchains scale cleanly).
   * Path normalization, symlink resolution, `stat`, `readlink`, `open` (returning in-memory file/dir cursor state), `readdir` (packing `AbiDirEntryHeader` + name bytes), and synthetic ancestor directory generation.
   * Environment merge helper producing `root_env_packed` + `root_env_count` with toolchain `PATH` entries prepended/appended and default env vars (`GOROOT`, `LD_LIBRARY_PATH`, etc.) added if not already set.
3. **`pal_http.zig`**
   * Freestanding asynchronous HTTP/1.1 + HTTPS client built strictly on PAL `Overlapped` ops (`net_lookup`, `net_open`, `net_cert_verify`, `read`, `write`, `handle_close`).
   * TLS 1.3 / 1.2 handshake and record framing using Zig's `std.crypto.tls.Client` (feeding PAL async socket buffers and validating peer certificates via `pal_bridge.abi().net_cert_verify`).
   * Supports `GET`, `POST`, redirect following (301/302/303/307/308), `Content-Length`, and `Transfer-Encoding: chunked`.
4. **`mount_archive.zig`**
   * Magic-byte format sniffer.
   * Unpackers populating a `MountEntry` directly in memory:
     * **ZIP:** central directory parser + `STORE` / `DEFLATE` (`std.compress.flate`), Unix external attributes for mode/symlink.
     * **Tar:** POSIX ustar / PAX / GNU longname/longlink reader (`std.tar` or minimal freestanding reader) with configurable `strip_components`.
     * **Gzip / XZ / Zstd / Bzip2:** `std.compress.gzip`, `std.compress.xz`, `std.compress.zstd`, and a compact bzip2 decoder (or `std.compress` equivalent for the pinned Zig version).
5. **`mount_git.zig`**
   * Micro-git Smart HTTP receiver driven by `pal_http.zig`:
     * Probes `/info/refs?service=git-upload-pack` (with `.git` fallback).
     * Sends `POST /git-upload-pack` with `deepen 1`.
     * Demuxes side-band-64k, inflates `PACK` v2 objects, resolves `OFS_DELTA` and `REF_DELTA`, walks the `HEAD` commit's root tree, and populates `MountEntry`.
6. **`mount_loader.zig` & Shallow `PATH`-Aware Lazy Registry**
   * **Explicit `--mount=<spec>` CLI flags:** Driven to completion at startup before `root_ctx` starts (preserving fail-fast CLI diagnostics for invalid/missing explicit mounts).
   * **App `default_mounts` (build-time shallow registry + on-demand per-toolchain loading):**
     * At build time (`mohabbat-next/build`), for each declared `default_mounts` toolchain, capture a **shallow `PATH`-aware index** embedded in the `mohabbat.config` WASM custom section (and `app-config.json`):
       * The toolchain's mount root (e.g. `/opt/go`, `/opt/zig`, `/opt/rust`, `/`), top-level directory entries, ancestor directories down to each exported `PATH` directory, and all entries (files, dirs, symlinks, POSIX mode, size, mtime, symlink target) directly inside those `PATH` directories (e.g. `/opt/go/bin/*`, `/opt/zig/*`, `/opt/rust/bin/*`, `/usr/bin/*`).
       * Deep subdirectories not on `PATH` (`lib/`, `src/`, `doc/`, etc.) are **not** included in the shallow index.
     * At runtime startup, `MountTable` is populated from this shallow registry with **zero network fetches and zero archive decompression** (`<100ms` startup), and `buildMergedEnv` injects `PATH` and toolchain env vars as usual.
     * `path_stat`, `path_readlink`, `dir_read`, and directory `path_open` (including Kabibi's `CanResolveCommand` and `LookPathDir` `PATH` probes, which only `stat`) are served immediately from the shallow registry without triggering any download.
     * Each `default_mounts` toolchain starts in `.unloaded` state. When `path_open` (targeting a regular file, not a directory) or `kwemu_spawn` (`SpawnProbe`) hits a shallow placeholder belonging to an `.unloaded` toolchain (e.g. `/opt/go/bin/go` or `/usr/bin/python3`), `runtime` triggers an asynchronous `MountBootstrap` **only for that toolchain** (plus `c`/`crt-musl` if `rust`, `python`, or `node`), parks all concurrent Overlapped callers waiting on that toolchain, materializes the full `MountEntry` into `g.mounts`, and replays the parked operations. Other toolchains remain unloaded until touched.

### 5.2 Runtime & ABI Integration Points

* **`mohabbat-next/runtime/src/main.zig`:**
  * Add `mounts: mount_fs.MountTable` and `mount_loader: ?*mount_loader.MountBootstrap` to `RuntimeGlobals`.
  * In `runtimeActivation()`:
    * On first activation, parse args via `mount_args.zig`. If `--mount` specs exist, start `MountBootstrap` and return control to the PAL event loop after submitting initial async PAL ops.
    * On subsequent activations while `mount_loader != null`, poll `mount_loader.poll()`. Only once all mounts succeed (or fail with a diagnostic panic/exit) instantiate and invoke `root_ctx` with the filtered `root_args_packed` and merged `root_env_packed`.
* **`mohabbat-next/runtime/src/virtual_io.zig`:**
  * Extend `HandleEntry` union with:
    * `mem_file: *mount_fs.OpenMemFile` (tracks `node`, `offset`)
    * `mem_dir: *mount_fs.OpenMemDir` (tracks pre-merged entry list and cursor)
  * Handle `read` (including `READ_FLAG_POSITIONAL`), `seek`, `dir_read`, and `handle_close` in `wasm_env.zig` with immediate completion (`completeGuestOverlapped`).
* **`mohabbat-next/runtime/src/wasm_env.zig`:**
  * In `envPathOpen`, `envPathStat`, `envPathReadlink`, `envSetCwd`, and mutating path ops (`path_remove`, `path_mkdir`, `path_rename`, `path_chmod`, `path_set_times`, `path_link`, `path_symlink`), consult `g_mounts` first.
  * For `envGetArgs` and `envGetEnv` on `root_ctx`, serve `root_args_packed` and `root_env_packed` when populated.
* **`mohabbat-next/runtime/src/kwemu_spawn.zig`:**
  * Before issuing async host `path_open` probes on `candidates`, check `g_mounts` synchronously for an in-memory match: read `#!` shebangs or the 64-byte ELF64 AArch64 header directly from the `VfsNode` bytes and dispatch immediately to `spawn_kwemu_fn`.

---

## 6. Implementation Plan: Legacy `mohabbat/washmhost` (Stage 2)

### 6.1 Module Layout (`mohabbat/washmhost/`)

1. **`mount_args.go`**
   * Extend `splitWashmhostArgs` in `mohabbat/washmhost/main.go` to collect repeatable `--mount` / `--mount=<spec>` flags.
   * Implement the identical `<mount-path>:<source>` parser and default mount-path rules.
2. **`mount_fs.go`**
   * Thread-safe `MountTable` attached to `HostEnv` (`mounts *MountTable`), shared across the root guest and any `RunKwemuWasm` child instances.
   * In-memory `memFileHandle` and `memDirHandle` stored in `HostEnv.handles`.
   * Wire into `env_fs.go` (`path_open`, `path_stat`, `path_readlink`, `dir_read`, `read`, `seek`, `handle_close`, and write/mutate `EROFS` guards) and `env_impl.go` (`setCwd`).
   * Wire into `kwemu.go` (`lookupExecutablePath`, `isArm64ElfFile`, `parseShebang`) so AArch64 ELFs and `#!` scripts inside mounts dispatch to `kwemu.wasm`.
   * Merge toolchain `PATH` and default env vars in `guestEnvForWasm` (`runtime.go`).
3. **`mount_loader.go` & `mount_git.go`**
   * Reuse upstream resolver logic from `mohabbat/cmd/pack-toolchains/main.go` (ideally factored into a small shared package or kept in sync).
   * Disk cache under `os.UserCacheDir()/kabibi/mounts/` with atomic write + `.sha256` verification.
   * Unpack using Go's `archive/zip`, `archive/tar`, `compress/gzip`, `compress/bzip2`, `github.com/ulikunitz/xz`, and `github.com/klauspost/compress/zstd`.
   * Micro-git Smart HTTP `depth=1` receiver using `net/http`, `compress/zlib`, and `crypto/sha1` (no `go-git` dependency).

### 6.2 Native `kabibi` CLI Guard (`kabibi/main.go`)

* Add a repeatable `StringArrayVar` for `--mount` in `parseCLI`.
* When running natively (`runtime.GOOS != "wasip1"`), if `len(opts.mounts) > 0`, write `kabibi: --mount is only supported when running as a WASM vegetable` to stderr and return exit code `2`.

---

## 7. Verification Plan

### 7.1 Unit Tests
* **Argument & spec parsing** (both Zig and Go):
  * `C:\path\a.zip`, `D:/path/b.tgz`, `https://host/a.tar.gz`, `/m:C:\a.zip`, `/m:https://host/repo`, `go`, `golang`, `/custom:rust`, invalid empty mount path.
  * Compound extension stripping for default `/opt/<name>` paths.
* **Archive unpacking & magic detection:**
  * Synthetic `.zip`, `.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar.bz2`, `.tar` with nested dirs, `0o755` modes, and symlinks; verify no root stripping for non-toolchain archives and expected stripping for toolchains.
* **VFS overlay semantics:**
  * `stat`, `open`/`read`/`seek`/`pread`, `readdir` (including merged `/` and synthetic `/opt`), `readlink`, symlink following, `EROFS` on writes to mounted files, host passthrough for unmounted paths under `/` overlay.
* **Micro-git receiver:**
  * Mock HTTP server serving `/info/refs?service=git-upload-pack` + `POST /git-upload-pack` with side-band-64k `PACK` v2 containing `OBJ_COMMIT`, `OBJ_TREE`, `OBJ_BLOB`, `OBJ_OFS_DELTA`, and `OBJ_REF_DELTA`; verify non-git URLs fall back cleanly to archive detection.

### 7.2 Integration & End-to-End Tests
* **Local archive mount:** Run `kabibi.exe --mount <tmp.tar.gz> -c "ls /opt/<name>"` on `mohabbat-next` (and `kabibi.bat` on `washmhost`).
* **Custom mount path:** Run with `--mount /custom:<tmp.zip>` and verify contents at `/custom`.
* **Toolchain execution under `kwemu`:** Run with `--mount zig` (or `--mount go`) and verify `zig version` / `go version` executes via `kwemu.wasm`, and that a second run hits the verified disk cache without network fetches.
* **Native guard:** Run native `kabibi --mount go` and verify non-zero exit with the WASM-only error message.
