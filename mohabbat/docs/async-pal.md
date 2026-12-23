# Asynchronous PAL & Paced Worker Pool

Every `PalAbiTable` entry point accepting `*Overlapped` must return without blocking the Runtime thread. Blocking on slow storage or network filesystems (such as WSL2 9P, NFS, FUSE, or CA bundle reads) starves cooperative guest goroutines and causes terminal OSC replies to time out.

## 1. Two-Tier Async Execution Model

### Tier A: Event-Loop Multiplexed I/O (Zero Worker Threads)

Operations whose OS descriptors support non-blocking readiness never consume worker threads:

- **Windows (`IOCP`):** Native overlapped `ReadFile`/`WriteFile`, `WSARecv`/`WSASend`, `ConnectEx`/`AcceptEx`, and threadpool timers harvested in batches via `GetQueuedCompletionStatusEx` exclusively on the PAL owner thread (no APC callbacks).
- **Linux (`io_uring` with `ppoll` fallback):** Pipes, PTYs (`/dev/ptmx`), and sockets are non-blocking; operations that hit `EAGAIN`/`EINPROGRESS` register `POLLIN`/`POLLOUT` interest in the PAL's event loop (non-blocking `connect` reads `SO_ERROR` on wakeup). At startup, `IoUring.init` (`pal/unix/io_uring.zig`) probes `io_uring_setup` (256 entries), maps the SQ/CQ rings (single mmap when `IORING_FEAT_SINGLE_MMAP` is present), and verifies an `IORING_OP_NOP` round-trip through `io_uring_enter`. Each wait submits `IORING_OP_POLL_ADD` SQEs with a generation-tagged `user_data`, waits using `IORING_ENTER_EXT_ARG` (or an `IORING_OP_TIMEOUT` SQE on older kernels), and cancels unfired polls/timeouts via `IORING_OP_POLL_REMOVE` / `IORING_OP_TIMEOUT_REMOVE`. On legacy kernels, disabled sysctl, restricted seccomp policies, or batches larger than the ring (`> 256`), it falls back to `ppoll`.
- **macOS (`kqueue`):** Multiplexes `EVFILT_READ`, `EVFILT_WRITE`, `EVFILT_TIMER`, and `NOTE_EXIT`.

### Tier B: Paced Worker Pool for Inherently Blocking Syscalls

Syscalls that ignore `O_NONBLOCK` or can stall on storage/OS services—`path_open`, `dir_read`, `path_stat`, `path_link`, `path_symlink`, `path_readlink`, `path_chmod`, `path_set_times`, `path_remove`, `path_mkdir`, `path_rename`, `handle_truncate`, `net_cert_verify`, blocking stdio/PTY handles, and regular-file fallback I/O—execute on `PacedScalingPolicy` worker pools (`mohabbat/pal/windows/worker_pool.zig`, `mohabbat/pal/unix/worker_pool.zig`).

## 2. `PacedScalingPolicy` Constants, Scaling & Retirement

Verified against `pal/unix/worker_pool.zig` and `pal/windows/worker_pool.zig`:

- `DEFAULT_T_READY_NS = 50_000` (50 µs initial smoothed readiness estimate).
- `DEFAULT_T_IDLE_NS = 5_000_000_000` (5 s linear retirement step).
- **Unix (`pal/unix/worker_pool.zig`):** `WORKER_STACK_BYTES = 256 * 1024`, `GUARD_PAGE_BYTES = 4096` (`PROT_NONE` guard page via `mmap`), `MAX_POOL_WORKERS = 64`.
- **Windows (`pal/windows/worker_pool.zig`):** `INITIAL_POOL_SLOTS = 64`, `INITIAL_QUEUE_CAP = 256`, `MAX_POOL_WORKERS = std.math.maxInt(usize)` (no fixed ceiling; pacing law governs growth automatically).
- **Per-handle ordering:** Operations targeting the same `PalHandle` execute sequentially in submission order; operations on distinct handles or paths run concurrently.

### Thread-Spawn Pacing Law

At most one worker spawn is permitted in flight at a time (`!spawning`). A new worker spawns at time $t$ if and only if:

1. `queued_items > 0`, `!spawning`, and `active_workers < max_workers`.
2. Either `active_workers == 0` (cold start, spawn immediately) or all active workers are busy (`busy_workers == active_workers`) and elapsed time $\Delta t = t - t_{\text{last\_spawn}}$ satisfies:

$$\Delta t \ge T_{\text{ready}} \cdot \frac{B}{Q}$$

where $B$ = `busy_workers` and $Q$ = `queued_items` (targeting ~1 queued runnable operation per busy worker at steady state). When the newly spawned worker enters its loop and reports ready at $t_{\text{ready}}$:

- `spawning` clears and `active_workers += 1`.
- Measured spawn latency is clamped to $[1\,\mu\text{s}, 10\,\text{ms}]$ and updates $T_{\text{ready}}$ via EMA:

$$T_{\text{ready}} \leftarrow \frac{3 \cdot T_{\text{ready}} + \text{measured}}{4}$$

### Linear Time-Based Retirement

Idle workers wait on `futex` with a timeout of $T_{\text{idle}} + (\text{slot} \mathbin{\&} 7) \cdot 50\,\text{ms}$ so retirement checks do not wake together. On timeout with `queued_items == 0` and `active_workers > min_workers`, a worker retires only if $t - t_{\text{last\_retire}} \ge T_{\text{idle}}$, so the pool shrinks by at most one thread per 5 s while warm workers stay available for bursts.

## 3. Wakeup & Cancellation

- **Linux:** Workers spawn via raw `clone(CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD)`, park on `futex(FUTEX_WAIT)`, and wake the `io_uring`/`ppoll` owner thread via `eventfd2` (`EFD_NONBLOCK | EFD_CLOEXEC`).
- **Windows:** Workers post synthetic completions to the PAL's IOCP via `PostQueuedCompletionStatus` without touching guest ABI memory directly.
- **Cancellation (`cancel`):** Atomically marks the operation canceled; the worker or event loop discards the underlying result and completes `Overlapped` once with `ECANCELED`.
- **Worker-pool draining (hot-reload quirk):** Because in-process hot reload frees `guest_mem_base` and `PalState` without exiting the OS process, all pools (`WinWorkerPool` ×2 + `stdin_thread`, `LinuxWorkerPool`, and `DarwinWorkerPool`—which must avoid `pthread_detach`) must support deterministic stop-and-join before memory release.
