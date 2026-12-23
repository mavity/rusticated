# Self-Update & In-Process Reload

> **Status:** Design specification (planned; not yet implemented in `kabibi/`, `mohabbat/`, or `release/main.go`).

Kabibi vegetables are single-file polyglots published to `https://kabi.bi/kabibi.html`. This document specifies how a local Kabibi binary checks for newer releases, notifies the user, replaces itself safely on disk, and performs an in-process live reload (PAL → PAL chain loading) without restarting the OS process or disrupting the terminal.

---

## 1. Scope & Host Applicability

| Host / Mode | Background Check | `--update` / `--force-update` | In-Process Live Reload |
| --- | --- | --- | --- |
| Windows vegetable (`.exe` / `.html`) | Yes (interactive TTY) | Yes (`.old` rename + swap) | Yes (when PAL advertises capability) |
| Unix vegetable (Linux, Android, macOS) | Yes (interactive TTY) | Yes (atomic `rename`) | Yes (when PAL advertises capability) |
| Browser (`kabi.bi`) | No (served live) | No-op (prompt to refresh page) | No |
| VS Code (`--vscode-tool-server`) | No | No | No |
| Piped / one-shot (`-c`, `-p`, script) | No | Explicit CLI flags only | No |
| Native Go build (`go -C kabibi run .`) | Skipped by default | Not applicable unless targeting a vegetable | No (no PAL) |

---

## 2. Fast Update Check & Golden Version Source

### Embedded Top-of-Stream Marker (Right After Windows PE)

To check whether `kabi.bi/kabibi.html` is newer without downloading a 3–20 MB vegetable, rewriting the `.NET` PE header, or maintaining a separate sidecar manifest:

- Leave the Windows host PE structure (`e_lfanew = 0x80` and `0x40..0x7C` `htmlMetaNoembed`) completely untouched.
- `mohabbat/build/assemble.go` emits a compact UTF-8 marker immediately after the Windows PE bytes (before the Unix Brot launchers, still hidden inside `<noembed>`), e.g.:
  ```text
  <!--मोहब्बत:v=0.9.24;t=2026-12-22T16:30Z;p=<pool_sha256>-->
  ```
  - **No circular hash:** `p` is `sha256(MHBTPOOL)` (compressed or raw), not the hash of the whole file, avoiding self-referential hashing while still authenticating the entire payload pool.
  - **Golden source of truth:** The builder stamps the exact same `version`, `build_time`, and `pool_sha256` into `brain.wasm`'s `mohabbat.config` custom section (already injected by `assemble.go`) and/or `AbiPlatformInfo.build_version` / `build_time`, so the embedded marker, running binary, and `--version` never drift.
- **Fast check:** Asynchronous HTTPS `GET https://kabi.bi/kabibi.html` (verified against OS trust roots via `net_cert_verify`, following redirects such as `/kabibi.html` → `/kabibi`). Stream from byte `0`, scan for `<!--मोहब्बत:` ... `-->` within a hard cap (`MaxScanBytes = 2 MiB`, since the AnyCPU Windows CLR host is ~785 KiB), and immediately close/abort the response body as soon as the marker is parsed. (A `Range` header may be sent as an optimization, but correctness does not depend on the server honoring it.)
- **Throttling & persistence:**
  - Persist last-check metadata (timestamp, last-seen version, `pool_sha256`, opt-out preference) in the user cache/config directory—never via environment variables.
  - Automatic background checks run at most once per 24 hours on interactive TTY startup inside a cancellable goroutine (`context.Context`), never blocking startup. Network/offline errors fail silently (logged only under `-v` / `--verbose`).

---

## 3. User Notification & Triggers

### In-TUI Notification

- When the background check detects `remote > local`, it posts a UI update via `Host.Dispatch` ([ui/host.go](../ui/host.go))—never mutating widget state from a background goroutine.
- The hint renders non-intrusively in the reserved footer row (`H_footer = 1`, [ui.md](ui.md)) or banner (e.g. `Update available: v0.9.24 → v0.9.25 (run /update)`), never interrupting active typing, running commands, or modal dialogs.

### CLI & In-Session Commands

| Invocation | Behavior |
| --- | --- |
| `kabibi --check-update` | Immediate unthrottled `Range` check; prints current vs. remote version and exits. |
| `kabibi --update` | Checks for a newer version; if newer, downloads, verifies, and replaces the binary on disk, then exits. |
| `kabibi --force-update` | Bypasses version comparison and throttle; re-downloads, verifies, and replaces the binary on disk even if versions match. |
| `/update` (in-session `slashcmd`) | Checks, downloads, verifies, and replaces the binary on disk; if idle and supported by PAL, performs an in-process live reload. |
| `/update --force` (in-session) | Same as `/update`, bypassing the version check. |

---

## 4. Target Path Resolution, Verification & Disk Replacement

### Resolving the Installed Vegetable Path

- **Windows vegetable:** Use `os.Args[0]` (populated by `Program.cs` from `s_poolHostPath` when emulated, or `Environment.GetCommandLineArgs()[0]`).
- **Unix vegetable (Linux / Android / macOS):** Use `os.Args[0]`. Both `brot/unix/src/linux.zig` and `brot/unix/src/darwin.zig` immediately unlink their `mktemp` launcher and set `user_argv[0] = me_path_z` (`$ME`). **Do not** use `/proc/self/exe` or `_NSGetExecutablePath`, which point to the unlinked launcher.
- Resolve symlinks (`filepath.EvalSymlinks`) so the real target is updated and the temporary staging file is created in the **same directory** (required for atomic same-filesystem rename). Fail early with a clear permission error if the target directory is not writable.

### Verification Before Swapping

Before modifying the existing binary, the downloaded `<dir>/.kabibi.update.<rand>.tmp` must pass:

1. **Transport:** HTTPS with OS trust-root verification (`net_cert_verify`).
2. **Header & pool digest:** Valid `<meta name=mhbt ...>` tag whose `pool_sha256` matches the downloaded `MHBTPOOL` bytes.
3. **Polyglot structure:**
   - Valid `MZ` + `PE\0\0` header (`e_lfanew` in bounds).
   - Valid 24-byte `MHBTTAIL` magic at EOF (`[16:24]`).
   - Successful Base122h + Zstd decompression of `MHBTPOOL` (magic `"MHBTPOOL"`, version `1`) containing `platform-<os>-<arch>`, `runtime-<arch>`, `brain.wasm`, and `kwemu.wasm`.

### Atomic Replacement Strategy

- **Windows:**
  1. Rename running `<target>` → `<target>.old` (permitted on Windows while the PE image is mapped).
  2. Rename `<tmp>` → `<target>`. On failure, roll back `<target>.old` → `<target>` and remove `<tmp>`.
  3. On normal startup, perform best-effort cleanup of any leftover `<target>.old`.
- **Unix (Linux / Android / macOS):**
  1. Preserve executable mode bits (`0o755` or existing mode) on `<tmp>`.
  2. Atomic `os.Rename(tmp, target)` directly over the existing file (no `.old` rename needed).

---

## 5. In-Process Live Reload (PAL → PAL Chain Loading)

When triggered interactively (`/update` or `/update --force`) and `AbiPlatformInfo.flags` advertises `PLATFORM_FLAG_IN_PROCESS_RELOAD`, Kabibi reloads the new `PAL + zwasm runtime + brain.wasm + kwemu.wasm` inside the existing OS process. **Brot (`Program.cs`, `brot/unix`) is not modified and remains alive across reloads.**

### 1. Idle Guard Rails

Live reload is permitted **only** when back at the idle shell prompt or dual-pane file manager:

- **Foreground command running:** Refuse and report that the active command must finish first.
- **Unsaved editor buffer:** Refuse and prompt the user to save or close the editor first.
- **Ejected background jobs / active PTYs:** Warn that residual OS handles will be forcefully closed and require explicit confirmation.

### 2. Observable State Parking (`ParkedState`)

Kabibi serializes its observable state as an opaque byte blob (versioned JSON in practice, passed strictly in RAM—never via environment variables or temp files):

```json
{
  "schema_version": 1,
  "updated_from": "0.9.24",
  "updated_to": "0.9.25",
  "cwd": "/path/to/workdir",
  "env": { "KEY": "VALUE" },
  "mounts": ["..."],
  "cli_flags": { "disable_ai": false, "verbose": false },
  "file_manager": {
    "visible": true,
    "active_pane": "left",
    "left_path": "/path/a",
    "right_path": "/path/b",
    "left_selected": "file.go",
    "right_selected": "README.md"
  },
  "prompt_input": "",
  "history": ["..."]
}
```

- Unknown fields are ignored on decode for cross-version compatibility.
- PAL and the runtime treat the blob as opaque `(ptr, len)` bytes and never parse it.

### 3. Guest-Side Unpack & Deferred Unwind Handoff

Neither Windows nor Unix PAL embeds a Zstd decoder, whereas Kabibi already depends on `github.com/klauspost/compress/zstd` (`kabibi/go.mod`). Passing already-decompressed slices also avoids userland-mount path ambiguity and TOCTOU races on disk.

1. **Stage in `process_exit` (amended ABI):**
   - Kabibi extracts raw slices (`pal`, `runtime`, `wasm`, `kwemu`) from the verified `MHBTPOOL` and packs a `ReloadRequest` (`pal_ptr/len`, `runtime_ptr/len`, `wasm_ptr/len`, `kwemu_ptr/len`, `state_ptr/len`) in guest linear memory.
   - Kabibi invokes `process_exit(0, &req)` (`reload == null` preserves normal exit).
   - `runtime/src/wasm_env.zig` validates all 5 `(offset, len)` spans against `guest_mem_len` and forwards to PAL.
   - PAL copies all 5 payloads into a single fresh OS staging allocation (*outside* the runtime's tracked `alloc_mem` registry) and allocates the `new_pal` mapping (`PREFIX_ABI_OFFSET + pageAlign(pal_len)`).
   - **Pre-teardown rollback:** If staging fails, PAL frees any partial staging buffers and returns `ERROR_NOMEM`—old Kabibi continues running untouched.
   - On success, PAL sets `s.reload_pending = true` and returns `0`; `wasm_env.zig` sets `g.reload_requested = true` on `RuntimeGlobals`.
2. **Unwind WASM cleanly (`runtime/src/main.zig`):**
   - Kabibi yields/returns immediately without calling `os.Exit`.
   - Seeing `g.reload_requested == true`, `runtime/src/main.zig` stops stepping any remaining contexts (including `kwemu` children) and returns from byte offset `0` to PAL.
   - Teardown therefore executes at the top of the PAL event loop with **zero** Go, `zwasm`, or `wasm_env.zig` frames on the stack.

### 4. Cooperative PAL Teardown & Chain Jump

Right after the runtime call returns (before waiting on IOCP / `io_uring` / `kqueue`, and without waiting for `pending_count == 0`), `old_pal` sees `s.reload_pending == true` and executes in strict order:

1. **Enter shutdown:** Reject new `Overlapped` submissions; workers check `stopping != 0` before touching guest memory.
2. **Force-close non-stdio OS handles:** Walk the handle table and close every guest-owned file, directory, socket, listener, pipe, PTY, watch, and child process handle. Leave stdio (`0`, `1`, `2`) and the controlling terminal/console open so the terminal session remains unbroken.
3. **Stop & join all background threads (must complete before freeing `guest_mem_base`):**
   - **Windows (`pal/windows/`):**
     - Stop and join **both** `pool_ptr` (FS/blocking) and `net_pool_ptr` (DNS/`net_open`) via `WorkerSlot.thread_h` (`WaitForSingleObject`/`WaitForMultipleObjects` + `CloseHandle`, including closing handles on self-retired slots).
     - Signal `stdin_req_event` and join `stdin_thread`.
     - Unregister all active `PendingOp.wait_reg_handle` via `UnregisterWaitEx(..., INVALID_HANDLE_VALUE)`.
     - Unregister `guardVehHandler` via `RemoveVectoredExceptionHandler` using the saved VEH handle in `PalState` (currently discarded at `platform.zig:1657`).
     - Close `iocp`, destroy `pal_heap`, and free the runtime `mem_base` allocated in `windowsPlatformMain`.
     - *(Note: uninterruptible Win32 calls like `GetAddrInfoW` or `CertGetCertificateChain` use a bounded join wait with shutdown-flag guards.)*
   - **Linux & Android (`pal/unix/platform_linux.zig`, `worker_pool.zig`):**
     - Set `LinuxWorkerPool.stopping = 1`, futex-wake all workers, wait for all active `slot.tid == 0` (`CLONE_CHILD_CLEARTID`), and `munmap` stacks via `reclaimRetired()`.
     - Close `signal_fd`, `event_fd`, `uring` ring; unmap `pool`, `mem_base`, and `poll_pfds`/`poll_ops`.
   - **macOS (`pal/unix/platform_darwin.zig`, `darwin_pool.zig`):**
     - Prerequisite: update `DarwinWorkerPool` (which currently calls `pthread_detach` without storing `pthread_t`) to track joinable threads or an atomic live-worker countdown barrier.
     - Join all workers; close `kq_fd`, `wake_rd_fd`, `wake_wr_fd`, and open `dir_ptr`s (`closedir`); unmap `mem_base`.
4. **Bulk-free all runtime & WASM memory:** Free every live entry in PAL's `alloc_mem` tracking registry (`guest_mem_base`, `zwasm` JIT `MEM_CODE_EXEC_RX` slabs, runtime RW prefix, `kwemu` memory).
5. **Map & jump to `new_pal`:**
   - Copy the forwarded Brot `Host` struct verbatim to `new_pal_base` (preserving Brot callbacks and `argv`/`envp`), updating `runtime_slice`, `wasm_bytes`/`wasm_payload`, and `kwemu_bytes`/`kwemu_payload` to the fresh staging buffer.
   - Write `ReloadSharedHeader` (`magic = 'RLOD'`, `version = 1`, `parked_state_ptr/len`, optional `prev_pal_base/len` & `prev_payload_base/len` when generation ≥ 1) at `new_pal_base + 0x0900` (right after `ProfileSharedHeader` at `0x0800`; zeroed on cold boot from Brot).
   - Copy `new_pal` code to `new_pal_base + PREFIX_ABI_OFFSET`, apply `RX` protection (non-`MAP_JIT` on macOS matching `darwin.zig`), flush I-cache, and tail-call/jump to `new_pal`.
   - Once executing from its own `RX` pages, `new_pal` may unmap `prev_pal_base` / `prev_payload_base` (generation ≥ 2 only, never freeing Brot's cold-boot buffers) provided it commits to exiting via `process_exit` rather than returning.

*(Trade-off: Brot's cold-boot pinned pool in `Program.cs` / initial `raw_pool` in `brot/unix` and generation-0 `old_pal` remain mapped once for the lifetime of the process; all large guest/runtime/JIT allocations and subsequent reload generations are reclaimed.)*

### 5. Post-Reload Resume (`get_platform_info`)

1. Early in `kabibi/main.go` / `app.BootWithOptions`, Kabibi queries `get_platform_info`.
2. If `AbiPlatformInfo.flags` has `PLATFORM_FLAG_RELOADED` set, Kabibi reads the opaque `ParkedState` bytes from the trailing state region beyond the fixed 1328-byte `AbiPlatformInfo` header (where PAL zeroes and releases the `parked_state` buffer once copied so env secrets do not linger).
3. Kabibi restores `cwd`, shell env, `--mount` specs, and file manager panel paths/visibility/selection, and displays a concise status hint (e.g. `Updated in place: v0.9.24 → v0.9.25`).
4. If `PLATFORM_FLAG_IN_PROCESS_RELOAD` is absent (older PAL), `/update` still replaces the binary on disk and informs the user to restart.
