# Mounts (`--mount` & `?mount`)

Implemented under `mohabbat/runtime/src/` (`mount_args.zig`, `mount_fs.zig`, `mount_archive.zig`, `mount_git.zig`, `mount_loader.zig`, `pal_http.zig`) and `mohabbat/build/templates/browser-mount.js`.

Repeatable read-only in-memory mounts (`--mount <spec>` on native/Node vegetables, `?mount=<spec>` in HTML vegetables) attach compressed archives, remote URLs, Git HTTP repositories, or built-in AArch64 Linux toolchains into the WASM guest's VFS—visible to both `brain.wasm` and spawned `kwemu.wasm` children. All native runtime network/filesystem I/O is driven asynchronously by PAL `Overlapped` completions.

## 1. CLI Contract & `<mount-path>:<source>` Disambiguation

- `--mount <spec>` / `--mount=<spec>` is intercepted by the host runtime before forwarding remaining args via `get_args`. Native non-WASM Kabibi builds register `--mount` on `pflag` and reject it explicitly.
- Splitting `<spec>` into `(mountPath, source)`:
  1. If `<spec>` matches a Windows drive path (`^[A-Za-z]:[\\/]`) or URL scheme (`^[A-Za-z][A-Za-z0-9+.-]*://`), treat the entire string as `<source>` with its default mount path.
  2. Otherwise, if `<spec>` contains `:`, split on the **first `:`**: left = `<mount-path>` (normalized POSIX absolute path; reject empty or traversal escaping `/`), right = `<source>`.
  3. Otherwise, entire string is `<source>` with its default mount path:
     - Archives & generic Git HTTP repos: `/opt/<name>` (last URL segment with compression/archive or `.git` extensions stripped).
     - Browser `?mount=` GitHub repos (`github.com/<owner>/<repo>[/tree/<ref>]`): `/home/user/<repo>` so mounted repos appear directly in the browser shell's default home directory (explicit `<mount-path>:<source>` overrides this; native `--mount` continues to use `/opt/<repo>`).

## 2. Built-in AArch64 Toolchains & Caching

| Preset | Upstream Resolver (`mount_loader.zig`) | Strip | Default Mount | Auto-Injected Env / `PATH` |
| --- | --- | --- | --- | --- |
| `c` / `crt-musl` | Alpine `latest-stable` aarch64 `APKINDEX.tar.gz` (`musl`, `musl-dev`, `libgcc`, `binutils`, `gcc`, `ca-certificates-bundle` + transitive deps) | `0` | `/` | `PATH+=/usr/bin` |
| `zig` | `ziglang.org/download/index.json` → latest stable `aarch64-linux` (+ `shasum`) | `1` | `/opt/zig` | `PATH+=/opt/zig`, `ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache` |
| `go` / `golang` | `go.dev/dl/?mode=json` → first stable `linux` + `arm64` `.tar.gz` (+ `sha256`) | `1` | `/opt/go` | `PATH+=/opt/go/bin`, `GOROOT=/opt/go`, `CGO_ENABLED=0`, `GOCACHE=/tmp/go-cache`, `GOPATH=/home/user/go` |
| `rust` | `static.rust-lang.org/dist/channel-rust-stable.toml` (`rustc`, `rust-std`, `cargo` for `aarch64-unknown-linux-musl` + `xz_hash`) + implicit `c` | `2` | `/opt/rust` (+ `/`) | `PATH+=/opt/rust/bin`, `CARGO_HOME=/home/user/.cargo`, `LD_LIBRARY_PATH=/lib:/usr/lib:/opt/rust/lib` |
| `python` | Alpine `latest-stable` aarch64 `python3` + deps + implicit `c` | `0` | `/` | `PATH+=/usr/bin`, `PYTHONDONTWRITEBYTECODE=1`, `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`, `LD_LIBRARY_PATH=/lib:/usr/lib` |

> **Note:** `node` is no longer an Alpine AArch64 toolchain mount; it is provided natively as the embedded `node.wasm` runtime inside `MHBTPOOL` (exposed at `/.mohabbat/bin/node`, `/usr/bin/node`, and `/bin/node`; see [node.md](node.md)).

- **Cache layout (`buildCacheBaseDir`):** `<home>/.cache/mohabbat/mounts` (fallback `<temp>/mohabbat-mounts`). Downloads stay in original compressed format, write atomically via `.tmp` rename, and verify SHA-256.
- **Unique `(dev, ino)`:** `mount_fs.zig` assigns `dev = 0x4d484254` and per-node `ino = @intFromPtr(node)` so musl `dlopen` never deduplicates distinct `.so` files.

## 3. Archives & Micro-Git Smart HTTP (`depth=1`)

- **Archives (`mount_archive.zig`):** Magic-byte detection — ZIP (`50 4B 03 04`/`05 06`), gzip (`1F 8B`), XZ (`FD 37 7A 58 5A 00`), Zstd (`28 B5 2F FD`), bzip2 (`42 5A 68`), raw tar (`ustar` at offset 257). Preserves POSIX executable modes and symlinks; non-toolchain archives mount without stripping top-level directories.
- **Micro-Git (`mount_git.zig`):** Probes any HTTP(S) URL with `GET <url>/info/refs?service=git-upload-pack` (retrying once with `.git`), parses pkt-line frames for `HEAD` OID + capabilities (`side-band-64k`, `ofs-delta`, `shallow`, `no-progress`), posts `want <head> ... / deepen 1 / 0000 / done`, demultiplexes side-band channel `1`, decodes `PACK` v2 (`OBJ_COMMIT`, `OBJ_TREE`, `OBJ_BLOB`, `OBJ_TAG`, `OBJ_OFS_DELTA`, `OBJ_REF_DELTA`), and checks out the `HEAD` tree into memory.
- **Browser Lazy GitHub Mount (`browser-mount.js`, `GitHubLazyMount`):** For `github.com/<owner>/<repo>[/tree/<ref>]` URLs in `?mount=`, `bootstrapMounts` uses the GitHub API directly before attempting `git-upload-pack` (avoiding CORS-failing probes on `github.com`):
  - **Surface-level boot:** Resolves `default_branch` (only when `<ref>` is omitted) and fetches only the non-recursive root tree (`GET /repos/{owner}/{repo}/git/trees/{ref}`), avoiding `?recursive=1` truncation and eager blob downloads.
  - **Lazy directory loading:** Subdirectories are fetched on demand via `GET /repos/{owner}/{repo}/git/trees/{tree_sha}` (supporting up to 100,000 entries per directory and preserving `100755` executable modes and `120000` symlinks). Loaded directory metadata is cached in memory with in-flight request deduplication; negative `stat` lookups inside already-loaded directories incur zero network requests.
  - **On-demand file reads:** Metadata entries leave `content` unset; `path_open` / `getEntry` fetches file bytes on demand from `raw.githubusercontent.com/{owner}/{repo}/{ref}/{path}` (not subject to the 60 req/hr unauthenticated `api.github.com` limit) without caching file bytes in `entries`. Symlink targets (`120000`) are resolved lazily on `statEntry` / `readlink`.
  - **Caveats:** Unauthenticated `api.github.com` directory lookups share GitHub's 60 req/hr per-IP limit (so deep recursive walks across many directories can hit rate limits). In the browser overlay VFS (`createBrowserFilesystem`), `baseFS` (IndexedDB) takes precedence over mounts, so a pre-existing `/home/user/<repo>` entry in IndexedDB shadows the mount.

## 4. Overlay VFS Semantics (`mount_fs.zig`)

- Reverse registration lookup (last mount wins); under a `/` overlay, unmounted paths fall through transparently to the host OS filesystem. Windows drive-qualified paths (`isWindowsDrivePath`) always target the host filesystem.
- Synthesizes intermediate directories (e.g. `/opt`) and merges `readdir` listings without duplicates across host + mounts.
- Read-only enforcement returns `EROFS`/`EACCES` on write/create/truncate/remove/rename/mkdir/chmod/set_times/link/symlink targeting mounted paths.
- Follows symlinks up to 40 hops (`ELOOP` on cycles) for `path_open`/`path_stat` (without `NOFOLLOW`); returns raw target for `path_readlink`.
- **Executable resolution (`kwemu_spawn.zig`):** checks the mount table alongside the host filesystem so mounted toolchains execute directly from memory.

## 5. Userland-Served Mounts (`mount_open`, `mount_read`, `mount_reply`)

The runtime exposes three record-oriented `"env"` imports across native (`zwasm`), Node, and browser hosts (implemented in `mohabbat/runtime/src/wasm_env.zig`, `mount_fs.zig`, and the JS host adapters, requiring zero `PalAbiTable`, PAL, or Brot changes and keeping the single `run` guest export intact):

| Import | Model | Purpose |
| --- | --- | --- |
| `mount_open(ov, path_ptr, path_len, flags)` | Sync / `Overlapped` | Registers a userland mount at the normalized POSIX `path` and returns `mount_handle` in `result_ext` (or errno on invalid/conflicting path). `MOUNT_READONLY` restricts the mount to read-only operations. |
| `mount_read(ov, mount_handle, buf_ptr, buf_len)` | Async (`Overlapped`) | Delivers **one complete request frame** from any guest process (`brain.wasm` or `kwemu.wasm` child). If `buf_len` is smaller than the queued frame, completes with `EMSGSIZE` and stores the required length in `continued`, leaving the request intact at the head of the queue. |
| `mount_reply(ov, mount_handle, buf_ptr, buf_len)` | Async / Sync | Submits **one complete reply frame** keyed by `req_id`. The runtime copies results into the waiting caller's guest memory (or allocates a served handle in the caller's `HandleTable` for `OPEN`), completes the caller's `Overlapped`, and wakes it. |

Generic `read` and `write` calls targeting a `mount_handle` fail explicitly with `EINVAL`, ensuring byte-stream helpers (`bufio`, `io.Copy`, `ReadFull`/`write_all`) in Go, Zig, or Rust can never split, coalesce, or misalign mount frames. Multiple concurrent `mount_read` waiters are safe because each call receives an atomic frame.

### Wire Framing & Operations

- **Request frame (`mount_read`):** fixed 40-byte header (`req_id: u64`, `fid: u64`, `offset: u64`, `flags: u32`, `max_len: u32`, `payload_len: u32`, `op: u8`, `_pad: [3]u8`) followed by `payload` (relative path or write data).
- **Reply frame (`mount_reply`):** fixed 24-byte header (`req_id: u64`, `aux: u64`, `errno: u32`, `payload_len: u32`) followed by `payload` (`AbiStat`, packed `dir_read` entries, file bytes, or symlink target).
- **Operations (`op`):**
  - Read-only: `STAT`, `OPEN`, `READ`, `READDIR`, `READLINK`, `CLOSE` (fire-and-forget notification when a served handle is closed).
  - Read/write (rejected with `EROFS` when `MOUNT_READONLY` is set): `WRITE`, `TRUNCATE`, `MKDIR`, `REMOVE`, `RENAME`.

### Lifecycle, Cancellation & Integration

- **Shared mutable `MountTable`:** `g_mounts` is mutable and refcounted/generation-guarded so dynamic mount and unmount operations are immediately visible to both `brain.wasm` and spawned `kwemu.wasm` children without dangling open handles.
- **Unmounting (`handle_close`):** Closing `mount_handle` removes the `MountEntry`, completes all still-pending caller `Overlapped`s with `ENOENT`/`EIO`, wakes their owners, and releases server resources.
- **Caller cancellation (`cancel`):** Canceling a parked caller `Overlapped` removes/abandons its `req_id` entry so a late `mount_reply` is safely ignored without touching reused guest memory.
- **Windows drive paths:** Drive-qualified paths (`isWindowsDrivePath`) continue to target the host filesystem directly; userland mounts attach under normalized POSIX paths.
- **Browser `/mount` integration:** Browser `/mount` keeps JavaScript strictly for the File System Access API picker and underlying directory handle access, while Kabibi's Go userland owns the mount lifecycle and serves read/write VFS requests over `mount_open`/`mount_read`/`mount_reply`/`handle_close`.
- **Dynamic `--mount` / `?mount` integration:** `--mount` and `?mount` sources (toolchains, archives, remote URLs, Git HTTP repositories) integrate through the same `mount_open`/`mount_read`/`mount_reply` userland mount API and shared `MountTable`. Payloads remain **completely dynamic, downloading on the fly into the cache on first access** rather than downloading up front at startup.
