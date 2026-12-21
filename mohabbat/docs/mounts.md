# Mounts (`--mount` & `?mount`)

Implemented under `mohabbat/runtime/src/` (`mount_args.zig`, `mount_fs.zig`, `mount_archive.zig`, `mount_git.zig`, `mount_loader.zig`, `pal_http.zig`) and `mohabbat/build/templates/browser-mount.js`.

Repeatable read-only in-memory mounts (`--mount <spec>` on native/Node vegetables, `?mount=<spec>` in HTML vegetables) attach compressed archives, remote URLs, Git HTTP repositories, or built-in AArch64 Linux toolchains into the WASM guest's VFS—visible to both `brain.wasm` and spawned `kwemu.wasm` children. All native runtime network/filesystem I/O is driven asynchronously by PAL `Overlapped` completions.

## 1. CLI Contract & `<mount-path>:<source>` Disambiguation

- `--mount <spec>` / `--mount=<spec>` is intercepted by the host runtime before forwarding remaining args via `get_args`. Native non-WASM Kabibi builds register `--mount` on `pflag` and reject it explicitly.
- Splitting `<spec>` into `(mountPath, source)`:
  1. If `<spec>` matches a Windows drive path (`^[A-Za-z]:[\\/]`) or URL scheme (`^[A-Za-z][A-Za-z0-9+.-]*://`), treat the entire string as `<source>` with its default mount path.
  2. Otherwise, if `<spec>` contains `:`, split on the **first `:`**: left = `<mount-path>` (normalized POSIX absolute path; reject empty or traversal escaping `/`), right = `<source>`.
  3. Otherwise, entire string is `<source>` with its default mount path:
     - Archives: `/opt/<basename>` stripping compound (`.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar.bz2`) then single (`.tgz`, `.txz`, `.tzst`, `.tbz2`, `.zip`, `.apk`, `.tar`, `.gz`, `.xz`, `.zst`, `.bz2`) extensions.
     - Git HTTP repos: `/opt/<repo-name>` (last URL segment with `.git` stripped).

## 2. Built-in AArch64 Toolchains & Caching

| Preset | Upstream Resolver (`mount_loader.zig`) | Strip | Default Mount | Auto-Injected Env / `PATH` |
| --- | --- | --- | --- | --- |
| `c` / `crt-musl` | Alpine `latest-stable` aarch64 `APKINDEX.tar.gz` (`musl`, `musl-dev`, `libgcc`, `binutils`, `gcc`, `ca-certificates-bundle` + transitive deps) | `0` | `/` | `PATH+=/usr/bin` |
| `zig` | `ziglang.org/download/index.json` → latest stable `aarch64-linux` (+ `shasum`) | `1` | `/opt/zig` | `PATH+=/opt/zig`, `ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache` |
| `go` / `golang` | `go.dev/dl/?mode=json` → first stable `linux` + `arm64` `.tar.gz` (+ `sha256`) | `1` | `/opt/go` | `PATH+=/opt/go/bin`, `GOROOT=/opt/go`, `CGO_ENABLED=0`, `GOCACHE=/tmp/go-cache`, `GOPATH=/home/user/go` |
| `rust` | `static.rust-lang.org/dist/channel-rust-stable.toml` (`rustc`, `rust-std`, `cargo` for `aarch64-unknown-linux-musl` + `xz_hash`) + implicit `c` | `2` | `/opt/rust` (+ `/`) | `PATH+=/opt/rust/bin`, `CARGO_HOME=/home/user/.cargo`, `LD_LIBRARY_PATH=/lib:/usr/lib:/opt/rust/lib` |
| `python` | Alpine `latest-stable` aarch64 `python3` + deps + implicit `c` | `0` | `/` | `PATH+=/usr/bin`, `PYTHONDONTWRITEBYTECODE=1`, `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`, `LD_LIBRARY_PATH=/lib:/usr/lib` |
| `node` | Alpine `latest-stable` aarch64 `nodejs`, `npm` + deps + implicit `c` | `0` | `/` | `PATH+=/usr/bin`, `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`, `LD_LIBRARY_PATH=/lib:/usr/lib` |

- **Cache layout (`buildCacheBaseDir`):** `<home>/.cache/mohabbat/mounts` (fallback `<temp>/mohabbat-mounts`). Downloads stay in original compressed format, write atomically via `.tmp` rename, and verify SHA-256.
- **Unique `(dev, ino)`:** `mount_fs.zig` assigns `dev = 0x4d484254` and per-node `ino = @intFromPtr(node)` so musl `dlopen` never deduplicates distinct `.so` files.

## 3. Archives & Micro-Git Smart HTTP (`depth=1`)

- **Archives (`mount_archive.zig`):** Magic-byte detection — ZIP (`50 4B 03 04`/`05 06`), gzip (`1F 8B`), XZ (`FD 37 7A 58 5A 00`), Zstd (`28 B5 2F FD`), bzip2 (`42 5A 68`), raw tar (`ustar` at offset 257). Preserves POSIX executable modes and symlinks; non-toolchain archives mount without stripping top-level directories.
- **Micro-Git (`mount_git.zig`):** Probes any HTTP(S) URL with `GET <url>/info/refs?service=git-upload-pack` (retrying once with `.git`), parses pkt-line frames for `HEAD` OID + capabilities (`side-band-64k`, `ofs-delta`, `shallow`, `no-progress`), posts `want <head> ... / deepen 1 / 0000 / done`, demultiplexes side-band channel `1`, decodes `PACK` v2 (`OBJ_COMMIT`, `OBJ_TREE`, `OBJ_BLOB`, `OBJ_TAG`, `OBJ_OFS_DELTA`, `OBJ_REF_DELTA`), and checks out the `HEAD` tree into memory.

## 4. Overlay VFS Semantics (`mount_fs.zig`)

- Reverse registration lookup (last mount wins); under a `/` overlay, unmounted paths fall through transparently to the host OS filesystem. Windows drive-qualified paths (`isWindowsDrivePath`) always target the host filesystem.
- Synthesizes intermediate directories (e.g. `/opt`) and merges `readdir` listings without duplicates across host + mounts.
- Read-only enforcement returns `EROFS`/`EACCES` on write/create/truncate/remove/rename/mkdir/chmod/set_times/link/symlink targeting mounted paths.
- Follows symlinks up to 40 hops (`ELOOP` on cycles) for `path_open`/`path_stat` (without `NOFOLLOW`); returns raw target for `path_readlink`.
- Executable resolution (`kwemu_spawn.zig`) checks the mount table alongside the host filesystem so mounted toolchains execute directly from memory.
