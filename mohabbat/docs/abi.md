# Native Rusticated ABI

Source of truth: `mohabbat/pal/abi/guest.zig`.

## 1. Execution Chain & Boundaries

```text
Vegetable (polyglot PE / POSIX shell / HTML5 with Zstd MHBTPOOL)
  ▼
Brot (OS-native bootstrapper: Windows CLR, Unix static-PIE / Mach-O)
  │  Private per-OS Brot -> PAL prefix
  ▼
PAL (OS + ISA movable machine code: syscalls, memory protection, event loop)
  │  Canonical Native ABI (PalAbiTable at [-0x20000 .. -0x10000))
  ▼
Runtime (OS-blind, ISA-specific movable zwasm engine)
  │  Rusticated WASM ABI ("env" imports over 32-bit guest linear memory)
  ▼
WASM Brain (portable application module)
```

- **Brot → PAL** is private and per-OS; Brot passes only bootstrap data the PAL cannot discover itself (arguments, env, PID, pool/WASM slices, macOS `libSystem` entry points). *(Note: for in-process hot reload, `old_pal` forwards this prefix verbatim to `new_pal` without restarting Brot, placing reload handoff metadata in the zero-initialized prefix slack at `+0x0900`.)*
- **PAL → Runtime** is the canonical 64-bit native ABI (`PalAbiTable`). Calling convention is Win64 (`callconv(.{ .x86_64_win = .{} })`) on `x86_64` across all OSes and AAPCS64 (`callconv(.c)`) on `aarch64`.
- **Runtime → WASM Brain** validates every `(offset, len)` 32-bit guest span against `guest_mem_len` before translating to 64-bit host pointers. Mohabbat does not implement or depend on WASI.

## 2. Control Inversion & Memory Layout

The Runtime never blocks on I/O or polls OS event loops:

1. PAL maps the Runtime and calls byte offset `0` with zero arguments and no return value.
2. Synchronous `PalAbiTable` calls return inline; async calls complete inline without blocking or queue an `Overlapped` operation and return immediately.
3. When no guest work is runnable, the Runtime unwinds its stack completely and returns to the PAL.
4. If the PAL's operation queue is non-empty, it blocks in its OS demultiplexer (IOCP on Windows, `io_uring` with `ppoll` fallback on Linux/Android, `kqueue` on macOS), publishes completions, and re-enters byte offset `0`. When empty, the process exits cleanly.

```text
[-0x20000 .. -0x10000)  Host ABI & boot parameters (64 KiB, RW)
[-0x10000 ..  0x00000)  Movable binary private globals (64 KiB, RW, zero-init)
[ 0x00000 .. +N      )  Movable machine code slice (RX, strict W^X; entry at +0)
```

## 3. Verified Struct Sizes (`mohabbat/pal/abi/guest.zig`)

| Struct | Size (bytes) | Notes |
| --- | ---: | --- |
| `Overlapped` | 24 | `flags: u32`, `@"error": u32`, `continued: u64`, `result_ext: u64` |
| `ProcessSpawnOverlapped` | 64 | `header: Overlapped` + `child_handle`, `pty_handle`, `in_handle`, `out_handle`, `err_handle` (`u64` each) |
| `AbiStat` | 112 | Filesystem metadata |
| `AbiMemorySlot` | 16 | Entry in `AbiPlatformInfo.memory_slots[16]` |
| `AbiPlatformInfo` | 1328 | OS/arch/runtime/home/temp/memory_slots/locale/time_zone/keyboard_layout_id/appearance/power_source/hostname |
| `AbiWatchEvent` | 16 | Filesystem watch event payload for `watch_read` |
| `PalAbiTable` | 408 | **51 × 8-byte slots** |

```zig
pub const Overlapped = extern struct {
    flags:      u32 = 0, // Input flags on submit; overwritten with FLAG_COMPLETED on completion
    @"error":   u32 = 0, // 0 on success, or errno code on failure
    continued:  u64 = 0, // Auxiliary output (e.g. effective bound port for net_open; 0 otherwise)
    result_ext: u64 = 0, // Primary result (bytes transferred, handle, exit code)
};
```

- Every concurrent async operation requires a distinct `Overlapped` address until completion is published.
- `cancel(ov)` is synchronous; if cancellation wins, the original operation completes once with `ECANCELED`.
- `handle_close(h)` invalidates the public handle immediately (`0`, `1`, `2` and unknown handles are no-ops); underlying OS handles and guest buffers stay retained until in-flight operations complete.

## 4. `PalAbiTable` Dispatch Table (51 Slots, 408 Bytes)

| Slot | Name | Model | Purpose |
| --- | --- | --- | --- |
| `0..1` | `wasm_bytes`, `wasm_len` | Boot Data | Raw application WASM slice in decompressed pool |
| `2..3` | `kwemu_bytes`, `kwemu_len` | Boot Data | Optional embedded `kwemu.wasm` slice from `MHBTPOOL` |
| `4..7` | `alloc_mem`, `protect_mem`, `free_mem`, `flush_icache` | Sync | Virtual memory, W^X transitions (`MAP_JIT` on Darwin ARM64), I-cache maintenance |
| `8..10` | `host_panic`, `rusticated_debug`, `process_exit` | Sync | Fatal abort, unbuffered telemetry, immediate exit restoring TTY |
| `11..17` | `get_time`, `get_random`, `get_args`, `get_env`, `get_cwd`, `set_cwd`, `get_platform_info` | Sync | Clock (ns), CSPRNG, NUL-delimited argv/env, CWD, 1328-byte `AbiPlatformInfo` |
| `18..19` | `timer_set`, `cancel` | Async / Sync | Millisecond timer, synchronous cancel request |
| `20..24` | `read`, `write`, `seek`, `handle_truncate`, `handle_close` | Async / Sync | Stream I/O and positional `read`/`write` |
| `25..35` | `path_open`, `dir_read`, `path_stat`, `path_link`, `path_symlink`, `path_readlink`, `path_chmod`, `path_set_times`, `path_remove`, `path_mkdir`, `path_rename` | Async | Filesystem namespace, 112-byte `AbiStat`, dir entries |
| `36..39` | `net_open`, `net_accept`, `net_lookup`, `net_cert_verify` | Async | Non-blocking TCP/UDP, DNS, X.509 verification against OS trust roots |
| `40..44` | `process_spawn`, `process_pipe`, `process_wait`, `process_signal`, `signal_wait` | Async / Sync | Subprocesses (`ProcessSpawnOverlapped`), pipes, exit wait, signals |
| `45..48` | `tty_set_mode`, `tty_get_size`, `tty_set_size`, `fd_isatty` | Sync | Raw/cooked TTY mode, `(cols << 16) \| rows`, TTY detection |
| `49` (`0x188`) | `system_info_wait` | Async | Host system-context change notification |
| `50` (`0x190`) | `watch_read` | Async | Filesystem watch events (16-byte `AbiWatchEvent`) |

Runtime-only guest `"env"` imports `mount_open`, `mount_read`, and `mount_reply` extend the WASM `"env"` surface to 46 imports without adding `PalAbiTable` slots; see [mounts.md](mounts.md).

*(Planned hot-reload quirks: `process_exit` accepts an optional `*const ReloadRequest` that stages new slices and defers teardown until the runtime unwinds to the PAL event loop; `get_platform_info` carries reload capability/status flags and optional trailing state bytes beyond 1328 B.)*

## 5. Platform Realizations

- **Windows (`pal/windows/`):** Single IOCP harvested in batches on the PAL owner thread; blocking console/filesystem/cert ops execute on `PacedScalingPolicy` workers posting via `PostQueuedCompletionStatus`. `path_remove` retries after clearing `FILE_ATTRIBUTE_READONLY` to match Unix unlink semantics.
- **Linux & Android (`pal/unix/platform_linux.zig`):** Data-only Brot → PAL boundary; raw syscalls with no libc, an `io_uring` event loop (`pal/unix/io_uring.zig`) with `ppoll` fallback woken by `eventfd2`, and `PacedScalingPolicy` workers for blocking syscalls.
- **macOS (`pal/unix/platform_darwin.zig`):** `kqueue` paired with worker threads for blocking disk/stdio I/O.
