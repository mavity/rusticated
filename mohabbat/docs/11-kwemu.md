# 11 `kwemu` AArch64 Process Emulation in `washmhost` Specification

**Related:** [1 PTY](./1-pty.md) · [9 Positioned Read](./9-positioned-read.md) · [kabibi/docs/19-unkernel.md](../../kabibi/docs/19-unkernel.md)

---

## 1. Motivation & Architectural Decision

To let `kabibi` (and any other Rusticated guest) run unmodified `aarch64` Linux toolchains (`sh`, `go`, `cargo`, `rustc`, `zig`, `gcc`, `apk`/`apt`) without relying on native OS binaries or browser JSPI, we integrate **`kwemu`** (the freestanding AArch64 CPU + Sv48 MMU library from `pithings/unkernel`) directly against the **Rusticated WASM ABI**.

### Why `kwemu` + Rusticated Instead of `unkernel`'s Linux Kernel
* **No JSPI and no Asyncify**: `unkernel`'s compiled C Linux kernel (`arch/wasm`) holds live synchronous C call stacks across `schedule()` (`TASK_UNINTERRUPTIBLE` disk/mutex waits, mid-uaccess page faults, mid-work kthreads, `__cond_resched()`), forcing either JSPI (`WebAssembly.Suspending`) or Binaryen `--asyncify` stack-spilling. By contrast, `kwemu` already keeps all `aarch64` userland registers (`struct kw_regs`) and guest RAM in linear memory. Driving `kwemu` from a Zig shim written directly against Rusticated's `Overlapped` + `run()` ABI requires **zero JSPI and zero Asyncify**.
* **No double-translation tax**: Browsers, Node.js, and `washmhost` already expose high-level filesystems and stream sockets. Running `ext4`, `jbd2`, `blk-mq`, `overlayfs`, `9p`, `kwvsock`, and a guest TCP/IP stack over mock block sectors and Ethernet frames only to translate them back into host files and sockets on the host side is pure ballast. Fusing `kwemu` directly to Rusticated maps Linux file, directory, TTY, timer, and TCP/DNS syscalls straight onto existing Rusticated `env.*` imports.

---

## 2. High-Level Architecture

* **`kabibi` stays unchanged** as a `rusticated-go` WASM guest running in its own `wazero.Runtime`.
* **`kwemu.wasm` runs as a single secondary `wazero.Runtime`** inside `washmhost`, acting as an optional execution target for external processes launched via `process_spawn`.
* **All spawned `aarch64` processes share one `kwemu` runtime**: `sh`, `go`, `cargo`, `rustc`, `zig`, and all of their `fork`/`clone` children live inside that single `kwemu` runtime and share one `env.memory`, isolated from each other by `kwemu`'s 4-level Sv48 page tables (`pgd`).
* **Standard Rusticated ABI**: `kwemu.wasm` is compiled against the existing Rusticated `env.*` `Overlapped` + `run()` ABI. No new Rusticated ABI imports are required for interpreter mode.

---

## 3. Executable Dispatch & `execve` Routing

Process dispatch is driven by the resolved executable format rather than per-command flags or environment variables (per `AGENTS.md`, no new environment variables are introduced for customization).

### Host-Side Dispatch (`washmhost` `sys_process_spawn`)
When `kabibi` invokes `os/exec` or `pty.Start` (`sys_process_spawn` in `mohabbat/washmhost/env_proc.go`):
1. **Resolve the executable** via `$PATH` and follow `#!` shebangs (including `#!/usr/bin/env <prog>`) to the target binary.
2. **Inspect the binary header**:
   * **ARM64 ELF** (`\x7fELF`, `EI_CLASS == 2`, `e_machine == 0x00B7` little-endian) → dispatch to `kwemu.wasm`.
   * **Anything else** → fork to native `os/exec` / `pty.Start`.
3. **Windows `PATHEXT` compatibility**: When `--kwemu` is active on Windows hosts, `LookPath` / `resolvePlatformExecutable` must accept extensionless ARM64 ELF binaries (not only `PATHEXT` extensions) so they reach `sys_process_spawn`.

### Guest-Side `fork` and Symmetric `execve` Inside `kwemu.wasm`
* **`fork()` / `vfork()` / `clone()`**: Clones the process inside `kwemu.wasm`'s Sv48 memory so the child can perform `dup2`, `close`, `chdir`, and pipe setup before `execve()`.
* **`execve()` / `execveat()`**:
  * **Target is an ARM64 ELF**: Handled internally inside `kwemu.wasm` (preserving arbitrary inherited FDs `> 2` and `fork`-based IPC), or optionally routed through `env.process_spawn` when only `fd 0/1/2` stdio/pipes are required.
  * **Target is *not* an ARM64 ELF** (e.g. a native host binary, `.exe`, or `.bat`): `kwemu.wasm` fires `env.process_spawn` across the Rusticated WASM ABI—passing `argv`, `envp`, `cwd`, and the child's redirected `fd 0/1/2` handles—and awaits completion via `env.process_wait`.

---

## 4. Memory, Table, `wasm32`, and JIT Wiring on Stock Wazero

### 32-Bit Linear Memory (`wasm32`)
* `kwemu` does not require `wasm64` linear memory: 48-bit `aarch64` guest virtual addresses (`u64`) are translated through Sv48 page tables into `< 4 GiB` guest physical RAM.
* `kwemu.wasm` targets `wasm32`—either compiled as `wasm64` and lowered via Binaryen `wasm-opt --memory64-lowering --table64-lowering` (keeping `kwemu` unmodified in Phase 1, with `i32` pointer casts at the Rusticated `env.*` boundary), or compiled directly to `wasm32-freestanding`.

### Shared `memory` in `kwemu`'s `wazero.Runtime`
* In `wazero v1.12.0`, `HostModuleBuilder` only exports functions (not memories or tables), so `kwemu.wasm` (instantiated under module name `"kwemu"`) exports both its own `memory` and `__indirect_function_table` directly—and ephemeral JIT modules import both `"kwemu"."memory"` and `"kwemu"."__indirect_function_table"` from `"kwemu"`.

### Phase 1 (Interpreter-Only) vs. Phase 2 (JIT Tier)
* **Phase 1 (`-Dkwemu-jit=false`, stock unmodified `kwemu`)**:
  * Import/link stock `kwemu` unmodified into a new Zig project binding `include/kw_emu.h` to the Rusticated ABI.
  * Zero `kwemu` modifications, zero Wazero modifications, and zero JIT host imports.
* **Phase 2 (`-Dkwemu-jit=true` on stock Wazero `v1.12.0`)**:
  * Stock Wazero has no public `Table.Set` or `HostModuleBuilder.ExportTable` API, so stock `jitcore.zig` (which exports `"f"` and relies on host `Table.set(slot, f)`) cannot run unchanged on stock Wazero.
  * To enable the JIT **without forking Wazero**:
    1. Instantiate `kwemu.wasm` in its `wazero.Runtime` under module name `"kwemu"`, exporting `__indirect_function_table` (1024 pre-allocated stub slots).
    2. Make a targeted edit to `src/emu/jitcore.zig` so ephemeral JIT modules import `"env"."memory"` (from `HostModuleBuilder("env")`) and `"kwemu"."__indirect_function_table"` (directly from `"kwemu"`), and emit an **active `elem` segment** at `(i32.const <slot>)` referencing `f`.
    3. On `kw_host_jit_compile(ptr, len, slot, flags)`, `washmhost` calls stock Wazero `CompileModule` + `InstantiateModule`, which links the table directly and populates `slot` via Wasm 1.0 Core `elem` initialization.
    4. On `kw_host_jit_free(slot)`, `washmhost` calls `jitMod.Close(ctx)` to release native compiled code memory.
  * *(Note: On JS hosts such as Browser/Node `washmhost`, `WebAssembly.Table.set` is available natively, so stock `jitcore.zig` works unmodified there too.)*

---

## 5. `washmhost` Changes

1. **CLI flag (`mohabbat/washmhost/main.go`)**: Extend `splitWashmhostArgs` with `--kwemu <sysroot>` (specifying the `aarch64` sysroot root/overlay for `/lib/ld-musl-aarch64.so.1`, `/usr`, `/etc`, etc., and path to `kwemu.wasm` if not embedded).
2. **Process & PTY routing (`mohabbat/washmhost/env_proc.go`)**:
   * In `sys_process_spawn`, perform the `$PATH` + `#!` + ARM64 ELF check and route ARM64 ELFs to the `kwemu` runtime.
   * Wire `argv`, `env`, `cwd`, `stdin`/`stdout`/`stderr`, and `pty:<cols>,<rows>,<term>` (`PtySession`) into `ProcessSpawnOverlapped`, and connect `sys_process_wait` / `process_signal` to the `kwemu` process handle.
3. **JIT host functions (Phase 2)**: Register `kw_host_jit_caps`, `kw_host_jit_compile`, and `kw_host_jit_free` on `kwemu`'s `HostModuleBuilder("env")`.

---

## 6. `kwemu.wasm` Zig Translation Layer

A new Zig project imports `kwemu`'s 10-function C API (`include/kw_emu.h`: `kw_cpu_init`, `kw_run`, `kw_set_pgd`, `kw_flush_tlb_all`, `kw_flush_tlb_range`, `kw_clear_reservation`, `kw_abi_version`, `kw_isa_supported`, `kw_set_isa`, `kw_host_reset`) and implements five subsystems against Rusticated `env.*`:

1. **Physical Page Allocator & Sv48 MMU (`KW_EV_FAULT`)**:
   * Manage a 4 KiB page pool in linear memory and 4-level Sv48 page tables (`V|R|W|X|U|A|D`).
   * Track per-process VMAs (range, prot, COW refcounts, file backing) to handle A/D updates, demand-zero (`brk`/`mmap`/stack), copy-on-write (`fork`), file-backed `mmap` (via positional `env.read`), and `SIGSEGV`.
2. **ELF64 `aarch64` Loader**:
   * Load `ET_EXEC` and `ET_DYN` (`PT_LOAD`, `PT_INTERP` e.g. `/lib/ld-musl-aarch64.so.1`), initialize the user stack with `argv`/`envp` (from `get_args`/`get_env`) and `auxv` (`AT_HWCAP` matching `kw_set_isa()`, `AT_PAGESZ=4096`, `AT_MINSIGSTKSZ=4720`, `AT_PLATFORM="aarch64"`, `AT_RANDOM` from `get_random`, no `AT_SYSINFO_EHDR`), map `[sigpage]` (`mov x8, #139; svc #0`), and zero `kw_regs`.
3. **Cooperative Thread Scheduler & `Overlapped` Loop (`run()`)**:
   * Maintain a table of emulated Linux threads (each holding `kw_regs`, `pgd`, signal mask, and an optional pending `Overlapped` struct).
   * Loop `kw_run(cpu, &thread.regs)`, rotating runnable threads on `KW_EV_BUDGET` (`kw_set_pgd` + `kw_clear_reservation`).
   * Park individual threads on pending `Overlapped` ops while other threads run; return from `run()` only when all threads are parked, and wake matching threads on re-entry when `Overlapped.flags & 1` is set.
4. **`arm64` Syscall Dispatcher (`KW_EV_SYSCALL`)**:
   * **Direct to existing Rusticated `env.*`**:
     * Files & directories (`openat`, `read`, `write`, `pread64`/`pwrite64`, `readv`/`writev`, `lseek`, `fstat`/`newfstatat`/`statx`, `getdents64`, `mkdirat`, `unlinkat`, `renameat2`, `linkat`, `symlinkat`, `readlinkat`, `fchmodat`, `utimensat`, `ftruncate`, `dup`/`dup3`, `fcntl`, `getcwd`/`chdir`) → `path_open`, `read`, `write`, `seek`, `handle_truncate`, `handle_close`, `dir_read`, `path_stat`, `path_link`, `path_symlink`, `path_readlink`, `path_chmod`, `path_set_times`, `path_remove`, `path_mkdir`, `path_rename`, `get_cwd`, `set_cwd`.
     * TCP & DNS (`socket`, `bind`, `listen`, `accept4`, `connect`, `sendto`/`recvfrom`, `shutdown`, `getsockname`/`getpeername`) → `net_open`, `net_accept`, `net_lookup`, `read`, `write`. *(Raw UDP `SOCK_DGRAM` is deferred until `net_open` supports UDP.)*
     * TTY, clocks & random (`ioctl` `TCGETS`/`TIOCGWINSZ`, `nanosleep`, `clock_gettime`, `getrandom`) → `fd_isatty`, `tty_get_size`, `tty_set_size`, `tty_set_mode`, `timer_set`, `cancel`, `get_time`, `get_random`.
   * **In-memory OS primitives**: `clone`/`clone3`, `execve`/`execveat`, `exit`/`exit_group` (`process_exit`), `wait4`/`waitid`, `pipe2`, `epoll_*`, `ppoll`/`pselect6`, `futex`, `eventfd2`, `timerfd_*`, `memfd_create`, `AF_UNIX` socketpairs, `rt_sigaction`/`rt_sigprocmask`/`rt_sigreturn` (`rt_sigframe` + `fpsimd_context`), and synthetic `/proc/self/{exe,maps,stat,fd/*,cmdline}`, `/proc/cpuinfo`, `/dev/{null,zero,urandom,tty}`.
   * **Traps & EL0 `MRS`/`MSR`**: `KW_EV_ILLEGAL` → `SIGILL`, `KW_EV_BREAKPOINT` → `SIGTRAP`, `KW_EV_MISALIGNED` → `SIGBUS`. Standard EL0 system registers (`tpidr_el0`, `nzcv`, `fpcr`, `fpsr`, `cntvct_el0`, `cntfrq_el0`, `midr_el1`, `ID_AA64*`) are already handled internally by `kwemu`.

---

## 7. Rollout & Verification

1. **Phase 1 — Standalone `kwemu.wasm` (Interpreter, Unmodified `kwemu`)**:
   * Create the Zig Rusticated-ABI wrapper importing stock `kwemu` (`-Dkwemu-jit=false`).
   * Verify static `aarch64` ELF execution (`hello`, `abitest` register/auxv/signal/clone checks) directly on `washmhost`.
2. **Phase 2 — `washmhost` Auto-Dispatch & Dynamic Toolchains**:
   * Add `--kwemu` in `main.go` and `$PATH` + `#!` + ARM64 ELF auto-dispatch in `env_proc.go` (including Windows extensionless ELF lookup).
   * Verify `kabibi` launching `aarch64` Alpine `sh`, `go`, `cargo`/`rustc`, and `zig`, plus symmetric `execve` of native host tools from inside `kwemu`.
3. **Phase 3 — JIT Tier & Cross-Host Reuse**:
   * Apply the `jitcore.zig` active `elem` + `"kwemu"."__indirect_function_table"` patch and wire `kw_host_jit_*` in `washmhost`.
   * Reuse the same `kwemu.wasm` binary in Browser/Node `washmhost` and `mohabbat-next` (`zwasm`).

---

## Full Linux Support Delivery Plan

With the multi-process Sv48 MMU (`PhysAlloc` + `AddressSpace` + `PTE_COW`), refcounted `OpenFile` / `Process` tables, streaming ELF + `PT_INTERP` + `#!` loader, and initial toolchain syscalls landed in the `~/rustica` JIT overlay, the remaining work to deliver full Linux userland support is organized as one holistic delivery spanning **`mohabbat-next`**, **`mohabbat/washmhost`** (Go/Wazero), and **`washmhost/browser`** (JS). **Toolchain Parity** is tracked separately as a follow-up.

Because all three hosts expose the same Rusticated WASM ABI (`env.*`) to `kwemu.wasm`, every guest change in `kwemu` applies uniformly across all three environments, while host-side changes close the exact ABI divergences between native and browser.

### ABI Parity

Close existing cross-host ABI bugs and mismatches before expanding guest syscall coverage:

* **Positional Writes in `washmhost/browser` and `mohabbat-next`:**
  * `mohabbat/washmhost/env_fs.go` honors `WRITE_FLAG_POSITIONAL` (`1 << 25`) by reading the `u64` offset at `ovPtr + 24` and dispatching to `io.WriterAt` without advancing the file's stream cursor.
  * `mohabbat/washmhost/js/browser/index.js` currently honors `READ_FLAG_POSITIONAL` (`1 << 24`) in `read()`, but ignores `WRITE_FLAG_POSITIONAL` in `write()` and always writes at `h.offset || 0`.
  * Update `write()` in `washmhost/browser` (and verify `mohabbat-next` PAL/runtime) to decode `WRITE_FLAG_POSITIONAL` and `ovPtr + 24` so `SYS_pwrite64`, `SYS_pwritev`, and `SYS_copy_file_range` with `off_out` never corrupt files.
* **TCP `net_open` Connect vs. Listen Flag:**
  * `mohabbat/washmhost/env_net.go` defines `flags` bit 0 as `connect` (`1`) vs. `listen` (`0`), and bit 2 (`1 << 2`) as `UDP`.
  * Update `kwemu`'s `SYS_connect` to pass `flags = 1` (currently passes `0`), and verify `washmhost/browser` and `mohabbat-next` interpret `flags` bit 0 and bit 2 identically.
* **TTY Window Size Bit-Packing:**
  * `washmhost/browser` returns `((cols & 0xffff) << 16) | (rows & 0xffff)` from `tty_get_size`, whereas `kwemu`'s `TIOCGWINSZ` handler unpacks `cols` from the low 16 bits and `rows` from the high 16 bits.
  * Audit `mohabbat/washmhost` and `mohabbat-next`, freeze one canonical packing across all three hosts, and align `kwemu` `TIOCGWINSZ`.
* **Guest Syscall Correctness Fixes:**
  * **`SYS_readv`:** Replace the single-`iovec` implementation with an async loop over all `iovcnt` entries (matching `SYS_writev` and `SYS_preadv`) so multi-buffer scatter reads on pipes, files, and sockets work properly.
  * **`SYS_waitid`:** Persist `wait_idtype` (`P_ALL`, `P_PID`, `P_PGID`) on `Thread` when parking in `.wait_child` instead of hardcoding `P_PID` on resume.
  * **Browser host cleanup:** Remove the duplicate `if (params.kwemuHost)` registration block in `mohabbat/washmhost/js/browser/index.js`.

**Verification:** `hello-a64.elf`, `go-probe-a64.elf`, and targeted `pwrite64`/`pwritev`/`readv`/`waitid`/`TIOCGWINSZ` ELFs produce identical results on `mohabbat-next`, `mohabbat/washmhost`, and `washmhost/browser`.

### Process & Dynamic Linking

Lock in multi-process memory safety, frame reclamation, and dynamic ELF loading (`ld.so`):

* **Cross-Host AArch64 Lifecycle Suite:** Build and run a repeatable AArch64 ELF test suite on `mohabbat-next`, `mohabbat/washmhost`, and `washmhost/browser` covering:
  * `fork()` + COW heap and stack mutation + `wait4()` status & zeroed `rusage` verification.
  * `vfork()` + `pipe2()` + `dup3()` + `execve()` of a dynamically linked `PT_INTERP` child with stdout/stderr capture.
  * `clone3()` (`sp = stack + stack_size`) and multi-threaded `futex` isolation across two processes sharing virtual addresses.
  * Repeated `fork` + `execve` + `exit` loop confirming flat `PhysAlloc.usedFrames()` (zero physical frame or page-table leaks).
  * Concurrent `execve` across sibling processes and multi-hop `#!` shebang execution.
  * `flock` and `fcntl(F_SETLKW)` / `F_OFD_SETLKW` cross-process lock contention, wakeup, and automatic release on `close` / process exit.
* **Dynamic Linker (`ld.so`) Hardening:**
  * Exercise both `ld-linux-aarch64.so.1` (glibc) and `ld-musl-aarch64.so.1` (musl) via the streaming `PT_INTERP` loader.
  * Verify `AT_PHDR`, `AT_BASE`, `AT_ENTRY`, `AT_RANDOM`, `AT_EXECFN`, `rseq` (`-ENOSYS` clean fallback), `membarrier`, `mprotect` on `RELRO` / `PTE_COW` pages, and `MAP_FIXED` replacement over existing mappings.
* **Demand-Paged File `mmap`:**
  * Replace eager full-file `WaitKind.mmap_read` with a lightweight per-process VMA table for file-backed mappings that faults in 64 KiB chunks on demand via positional `env.read`.
  * Prevents startup stalls and wasm32 memory pressure when `dlopen` or `ld.so` maps large shared objects (such as `libLLVM.so` or `libc.so.6`).

**Verification:** Static and dynamic glibc/musl AArch64 test binaries pass on all three hosts with zero leaked frames or open handles.

### Networking & Async Readiness

Bring TCP servers, non-blocking clients, DNS, and event loops (`epoll`/`poll`/`select`) to full parity for `go` netpoller, `tokio`/`mio`, `curl`, and `git`:

* **TCP Server & Non-Blocking Client:**
  * Wire `SYS_bind`, `SYS_listen`, and `SYS_accept` / `SYS_accept4` to `env.net_open` (`flags = 0`) and `env.net_accept`, recording ephemeral bound ports returned in `ov.continued`.
  * Support non-blocking `SYS_connect` (`O_NONBLOCK`): start `env.net_open` asynchronously, return `-EINPROGRESS` immediately, track completion state on `OpenFile`, and report the final status via `SYS_getsockopt(SOL_SOCKET, SO_ERROR)` and `EPOLLOUT` readiness.
* **Direct DNS via `env.net_lookup`:**
  * Allow `SYS_socket(AF_INET, SOCK_DGRAM, ...)` for UDP port 53.
  * Intercept DNS query packets sent to port 53, resolve the queried hostname via `env.net_lookup` (which already shares the same packed `[u32 total_size][u32 count][af_array][addr_data]` wire format in `mohabbat/washmhost/env_net.go` and `washmhost/browser`), and synthesize valid DNS A/AAAA response packets for `SYS_recvfrom`.
  * Preserve `HTTP_PROXY` / `HTTPS_PROXY` (`http://10.0.0.2:8080`) routing in `washmhost/browser`.
* **True Async Readiness (`epoll_pwait`, `ppoll`, `pselect6`):**
  * Replace the always-ready `EPOLLIN | EPOLLOUT` stub in `checkOpenFileReady` for `socket_tcp` and `stdin`, and implement `SYS_pselect6` on top of the same readiness state.
  * When a `socket_tcp` or `stdin` `OpenFile` is monitored for read readiness (`EPOLLIN` / `POLLIN`), arm a single background `env.read` into a per-`OpenFile` read-ahead buffer (canceled on `close` or `EPOLL_CTL_DEL`). Subsequent `read`/`recvfrom` drains the buffer first; `epoll_pwait`/`ppoll`/`pselect6` blocks cleanly until data arrives, EOF/error occurs, or the timer fires—requiring zero busy-spinning and zero new host ABI imports across all three hosts.

**Verification:** Go `net/http` client and server, Rust `tokio` TCP echo, and `curl` / `git clone` over HTTPS succeed on `mohabbat-next`, `mohabbat/washmhost`, and `washmhost/browser`.

### Shells, IPC & `/proc`

Support interactive shells (`sh`, `bash`), terminal UIs, shared-memory IPC, and runtime introspection:

* **TTY / PTY & Job Control:**
  * Implement `SYS_setsid`, `SYS_getsid`, `TIOCGPGRP` / `TIOCSPGRP`, and `TCSETS` / `TCSETSW` / `TCSETSF` (bridging raw vs. canonical mode to `env.tty_set_mode` and tracking `termios` state per TTY `OpenFile`).
  * Subscribe to host signals via `env.signal_wait` and deliver `SIGWINCH`, `SIGINT`, `SIGTSTP`, and `SIGCONT` to the foreground process group across native terminals (`mohabbat-next`, `mohabbat/washmhost`) and the browser xterm bridge (`washmhost/browser`).
* **Shared Memory (`MAP_SHARED`) & Cross-Process Futexes:**
  * Track `MAP_SHARED` ranges in the per-process VMA table so `AddressSpace.clone` shares those physical frames directly (`incRef` without `PTE_COW`) instead of copying on write.
  * Implement `SYS_msync` for `MAP_SHARED` file-backed mappings (flushing dirty pages back via positional `env.write`).
  * Key `wakeFutexWaiters` by physical address `(pa)` when `FUTEX_PRIVATE_FLAG` is unset so cross-process futexes on shared mappings work cleanly.
* **Filesystem Metadata & Virtual `/proc`:**
  * Wire `SYS_fchmod` (via `env.path_chmod` on stored `OpenFile.path`) and `SYS_utimensat` (via `env.path_set_times`), and apply `proc.umask` on `openat(O_CREAT)` and `mkdirat`.
  * Add synthetic read-only `/proc/self/{maps,stat,status,auxv}` (plus `/proc/<pid>/*` aliases for `proc.pid`) and `/proc/{cpuinfo,meminfo}` for runtimes and tools that inspect process memory maps or CPU/RAM limits.
* **Scalability Caps:**
  * Raise fixed kernel limits (`MAX_PROCS`, `MAX_THREADS`, `MAX_OPEN_FILES`) to accommodate deep build process trees.
  * Replace `MemFd`'s fixed frame array with a 2-level `PhysAlloc`-backed frame index so large `memfd_create` / shared-memory objects scale beyond 8 MiB without bloating static `.bss`.

**Verification:** Interactive `sh`/`bash` pipelines (`cmd1 | cmd2`), `#!` scripts, `Ctrl-C` / window resize handling, shared-memory producer/consumer tests, and `git` workflows pass on all three hosts.

### Host–Guest Path & Environment Boundary

Unmodified `aarch64-linux` ELFs have POSIX path and environment conventions hardcoded at compile time (`/` is the sole path separator, `\` is a literal filename character, `:` is the `PATH` list separator, and absolute paths start with `/`), whereas the Rusticated host ABI operates in the native host OS format and exposes its conventions via `env.get_platform_info()`. Keep guest internals 100% pure POSIX and perform all host adaptation strictly at the `env.*` ABI boundary:

* **Platform Discovery via `env.get_platform_info()`:**
  * Import the existing `env.get_platform_info` ABI call and read `AbiPlatformInfo` once at boot (`path_separator`, `path_list_separator`, `user_home_dir`, `temp_dir`).
  * Drive all translation directly from `path_separator != '/'` and `path_list_separator != ':'` (no ad-hoc OS flags; zero-cost no-op on Linux, macOS, and `washmhost/browser`).
* **Strict POSIX Guest Normalization (`paths.zig`):**
  * `normalizePath(base, rel, out)` splits exclusively on `'/'`, treats `'\\'` as an ordinary filename byte, treats only leading `'/'` as absolute, and always collapses `.`, `..`, and redundant `/` even when `base` is empty.
  * `resolveDirPath` sign-extends `dirfd` as `i32` (`AT_FDCWD = -100`) before resolving relative paths against `proc.cwd` or `open_files[dirfd].path`.
* **Exact ABI Boundary Translation (`fromHostPath` / `toHostPath`):**
  * **Ingress (`fromHostPath`):** When `path_separator != '/'`, map drive-rooted paths (`C:\Users\...` or `C:/Users/...`) to `/<lower_drive>/...` and convert relative host separators to `/`. Applied only to host-provided paths: boot `env.get_cwd()`, boot `argv[0]`, `env.path_readlink` results, and boot path-valued env vars.
  * **Egress (`toHostPath`):** When `path_separator != '/'`, map `/<drive>` and `/<drive>/...` (single ASCII drive letter) back to `<UPPER_DRIVE>:\...` right before `env.path_*` calls (`open`, `stat`, `link`, `symlink`, `readlink`, `chmod`, `remove`, `mkdir`, `rename`). Non-drive `/...` paths (`/lib/...`, `/usr/...`, `/etc/...`, `/tmp/...`) pass through unchanged so `mohabbat-next` sysroot remapping continues to intercept them.
  * Virtual paths (`/dev/*`, `/proc/*`) are handled on pure POSIX paths before egress.
* **Boot Environment Variable Normalization (`parseBootArgsAndEnv`):**
  * Never heuristically rewrite arbitrary env vars (`HTTPS_PROXY`, flags, tokens).
  * When `path_list_separator != ':'`, rewrite `PATH` by splitting on `path_list_separator`, converting each entry with `fromHostPath`, joining with `:`, and ensuring `/usr/local/bin:/usr/bin:/bin` is present.
  * When `path_separator != '/'`, convert an explicit allowlist of directory/toolchain variables (`HOME`, `USERPROFILE`, `TMPDIR`, `TEMP`, `TMP`, `PWD`, `OLDPWD`, `GOPATH`, `GOCACHE`, `GOMODCACHE`, `CARGO_HOME`, `RUSTUP_HOME`, `ZIG_GLOBAL_CACHE_DIR`, `ZIG_LOCAL_CACHE_DIR`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`) via `fromHostPath`, align `PWD` to the normalized `proc.cwd`, and derive missing `HOME`/`TMPDIR` from `AbiPlatformInfo.user_home_dir`/`temp_dir` (falling back to `/tmp`).

**Verification:** Unit tests in `mohabbat/kwemu/src/paths.zig` cover POSIX normalization (including literal `\`), `fromHostPath`/`toHostPath` round-trips, sysroot passthrough, and `PATH`/env normalization; `linux_probe` under `kabibi.exe` ConPTY asserts `/`-rooted `getcwd()` and `:`-separated `PATH`.

### JIT & Sysroot Integration

Ensure consistent execution performance and rootfs deployment across all three hosts:

* **Cross-Host JIT Parity:**
  * Verify `kw_host_jit_caps`, `kw_host_jit_compile`, and `kw_host_jit_free` (plus clean fallback when JIT is disabled or unavailable) across `mohabbat-next` (`zwasm`), `mohabbat/washmhost` (Wazero active-`elem` table wiring), and `washmhost/browser` (`WebAssembly.Table.set`).
  * Confirm staggered `PIE_BASE` (`0x0000_0040_0000 + proc_idx * 0x1000_0000`) avoids JIT block-cache thrashing when alternating processes (such as `sh` → `tool` or `go` → `compile`) run inside one `kwemu.wasm` instance.
* **Unified Sysroot Mounting:**
  * Standardize how the `aarch64` Linux sysroot (`/lib/ld-linux-aarch64.so.1`, `/lib/ld-musl-aarch64.so.1`, `/bin/sh`, `/etc/resolv.conf`, `/etc/ssl/certs`) is exposed to `kwemu.wasm` across native directory/overlay mounts (`mohabbat-next`, `mohabbat/washmhost`) and IndexedDB / virtual FS bundles (`washmhost/browser`).

### Browser Toolchain & CRT ZIP Mounting (`washmhost/browser`)

Enable runtime mounting of `aarch64-linux` toolchains (Zig, Go, Rust) and CRT/dynamic-linker sysroots inside `washmhost/browser` without CORS failures or unpacking tens of thousands of files into IndexedDB. Because `kwemu.wasm` shares the exact same `createBrowserFilesystem` instance as the parent Rusticated WASM guest (`kabibi.wasm`), every mounted ZIP is simultaneously visible to both the Rusticated ABI (`kabibi`, `mvdan/sh`, `u-root`) and `kwemu` Linux processes.

* **Distribution & `kwemu.wasm` Packaging:**
  * Upstream mirrors (`ziglang.org`, `dl.google.com/go`, `static.rust-lang.org`, `dl-cdn.alpinelinux.org`) omit `Access-Control-Allow-Origin` and cannot be fetched directly from a browser.
  * Each toolchain and the musl CRT sysroot is packaged as a single unsplit ZIP (`crt-musl.zip`, `zig.zip`, `go.zip`, `rust.zip`) into gitignored `release/dist/toolchain/` via `go run ./release/toolchain`. Upload the ZIP files to the root of the Cloudflare R2 assets bucket (`https://assets.kabi.bi/<file>`); the local staging directory does not correspond to a remote `toolchain/` prefix. `?toolchain_url=` can override the base URL for local testing. No `manifest.json` is used; toolchain metadata (`file`, `mountPoint`, `binDirs`, `depends`, `env`) is declared statically in `washmhost/browser`.
  * `kwemu.wasm` is embedded directly inside `kabibi.bat` (inside its zstd vegetable pool alongside `brain.wasm`, referenced via `KWEMU_OFF` / `KWEMU_LEN` in Zone A) rather than staged as a separate file in `release/dist/`. `unpackVegetableBundle` extracts both `brain` and `kwemu` at boot and wires `kwemu` into `makeBrowserImports`.
  * **CRT / `.so` Requirements:**
    * **Zig (`aarch64-linux`):** Statically linked with bundled `lld` and musl/glibc headers/CRTs — requires no external `.so` sysroot (`zig.zip` → `/opt/zig`).
    * **Go (`linux-arm64`, `CGO_ENABLED=0`):** `go`, `compile`, `link`, `asm` are statically linked — requires no external `.so` sysroot (`go.zip` → `/opt/go`).
    * **Rust (`aarch64-unknown-linux-musl`):** Dynamically linked against musl + `libgcc_s` (+ bundled `librustc_driver-*.so`) — declares `depends: ["crt-musl"]` to mount `crt-musl.zip` (`/lib/ld-musl-aarch64.so.1`, `/lib/libgcc_s.so.1`, `/usr/lib/crt*.o`, `/usr/lib/libc.a`) at `/` alongside `rust.zip` → `/opt/rust`.
* **Zero-Dependency Lazy `ZipMount` (`mohabbat/washmhost/js/browser/index.js`):**
  * Parses ZIP End-of-Central-Directory (EOCD) and Central Directory (including ZIP64 extended info) directly from an `ArrayBuffer` / `Uint8Array` / `Blob` into an in-memory directory tree.
  * Preserves POSIX mode bits (`externalFileAttributes >>> 16`, including `0o755` execute bits required by `mvdan/sh` and `kwemu`) and Unix symlinks (`(mode & 0o170000) === 0o120000` → `type: 'symlink'`, `target` decoded from entry content).
  * `statEntry` and `readdir` answer straight from the Central Directory with zero decompression; `getEntry` inflates lazily via the browser's built-in `DecompressionStream('deflate-raw')` (method 8) or zero-copy slice (method 0 `STORE`), cached in a bounded byte-budget LRU cache.
* **Offline-First Browser `Cache API` Storage:**
  * Downloads ZIPs through `caches.open('washmhost-toolchains-v1')` (with best-effort `navigator.storage?.persist()`): checks `cache.match(url)` first so previously fetched toolchains mount **100% offline** with zero network requests, and caches fresh downloads (`cache.put(url, response.clone())`) with optional progress callbacks.
  * Supports URL strings, `Blob`/`File`, `ArrayBuffer`/`Uint8Array`, and optional `corsProxy` / `cacheName` / `skipCache` options.
* **Multi-Layer Overlay VFS (`createBrowserFilesystem`):**
  * Writable IndexedDB `baseFS` sits on top of an ordered stack of read-only `ZipMount` layers.
  * Multiple ZIPs can share the same `mountPoint`; `readdir` merges unique entries across `baseFS` and all matching mounts and synthesizes intermediate mount-point directories (e.g., `/opt`).
  * Writes/deletes targeting paths inside read-only mount subtrees return `wasiEROFS`.
* **Host API & Toolchain Environment Wiring:**
  * Startup config: `loadVegetable(candidates, { toolchains: ['zig', 'go', 'rust'], toolchainBaseUrl: 'https://assets.kabi.bi/' })` (or `washmhost({ mounts: [...], toolchainBaseUrl: '...', toolchains: ['zig', 'go', 'rust'] })`).
  * Selected toolchain ZIPs are fetched concurrently, then mounted in stable dependency-first order. A failed ZIP is reported without blocking other successful ZIPs; `strictToolchains` retains fail-fast startup behavior.
  * Runtime controller API: `await controller.mountZip(mountPoint, source, opts)`, `controller.unmount(mountPoint)`, `await controller.mountToolchain(name, opts)`, `controller.listMounts()`.
  * Automatically merges mounted `binDirs` into `PATH` and sets toolchain defaults (`GOROOT=/opt/go`, `CGO_ENABLED=0`, `GOCACHE=/tmp/go-cache`, `GOPATH=/home/user/go`, `CARGO_HOME=/home/user/.cargo`, `ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache`, `LD_LIBRARY_PATH=/lib:/opt/rust/lib`) for both the parent guest and spawned `kwemu` children.
* **Packager CLI (`mohabbat/cmd/pack-toolchains` & `release/toolchain`):**
  * `go run ./release/toolchain` repacks upstream `.tar.gz`/`.tar.xz`/`.apk` archives into single ZIPs (`crt-musl.zip`, `zig.zip`, `go.zip`, `rust.zip`) preserving POSIX permissions and Unix symlinks into `release/dist/toolchain/`.
  * **Automatic / Idempotent Pull (`-ensure`, default when no explicit source flags are given):** Checks whether each expected `<name>.zip` exists in `release/dist/toolchain/`; if missing, automatically resolves the latest `aarch64-linux` upstream URLs (`ziglang.org/download/index.json`, `go.dev/dl/?mode=json`, `static.rust-lang.org/dist/channel-rust-stable.toml`, and Alpine `APKINDEX.tar.gz` for `musl`/`musl-dev`/`libgcc`), downloads only the missing toolchain(s), and writes the single ZIPs. Supports `-force` to rebuild all and `-only` to target specific toolchains.

**Verification:**
* Automated Node tests (`mohabbat/washmhost/js/browser/zip_mount.test.mjs`) verify `ZipMount` (`STORE` + `DEFLATE`, `0o755` mode, Unix symlinks, multi-ZIP same-mountPoint merging, `EROFS`, `Cache API` offline hit) and execute `zig version`, `go version`, `rustc --version`, and `cargo --version` under `kwemu.wasm`.
* Live browser end-to-end verification loads the staged `release/dist/` (`index.html`, `washmhost.js`, `kabibi.bat` with embedded `kwemu.wasm`) and runs `which` and version checks for `zig`, `go`, `rustc`, and `cargo` directly in the Kabibi shell.

---

## Separate Follow-Up: Toolchain Parity

Tracked independently after the holistic Linux delivery above is complete:

* **Compiler & Build-System Matrix:** Benchmark and verify end-to-end builds, wall-clock performance, and peak physical frame usage across `mohabbat-next`, `mohabbat/washmhost`, and `washmhost/browser` for:
  * `zig build-exe` and `zig build`
  * `go build` and `go test`
  * `rustc` and `cargo build` (offline mounted crates and crates.io over proxy/direct TLS)
  * `bash` + `coreutils` + `git` full developer workflows
* **Toolchain-Specific Quirks:** Address any compiler-specific syscall, linker (`lld`), incremental-cache, or memory-budget edge cases uncovered during the matrix run.

---

## Fortifying the Brew: Dynamic Language Runtimes & Hardening

Strengthening `kwemu` and the browser `ZipMount` pipeline lets Kabibi run dynamic language runtimes—specifically **CPython (`aarch64` musl)**, **Edge.js (QuickJS `aarch64` musl)**, and eventually **stock V8 Node.js**—as mounted `aarch64` toolchains without blocking on a Rusticated C/C++ `libc`. In parallel, this keeps the door open to later promote hot-loop runtimes directly to native Rusticated `wasm32` (via a Rusticated `libc` + stack-suspension / `Overlapped` `libuv` backend) while `kwemu` remains the universal Linux execution layer.

*(Note on JIT code coherence: `kwemu`'s AArch64 core already tracks self-modifying stores, retires exec-TLB generations on `IC IVAU`, and revalidates decoded/JIT blocks on `kw_flush_tlb_range()`—which `AddressSpace.protect()` already invokes on `SYS_mprotect`. No additional JIT invalidation mechanism is required for runtime code generation.)*

### Lazy VMA Reservations

Eliminate upfront Sv48 page-table allocation for large virtual reservations (such as V8's multi-GiB `PROT_NONE` pointer-compression cages, Go arenas, and large thread stacks) in `mohabbat/kwemu/src/mmu.zig` and `mohabbat/kwemu/src/main.zig`:

* **Unified VMA Table:** Promote `Process.vmas` from file-backed-only tracking to a unified VMA table covering both anonymous and file-backed mappings, lifting the fixed `MAX_VMAS = 256` ceiling so large runtimes never silently drop mappings.
* **Demand Page-Table Population:** Stop walking every 4 KiB page and allocating L0/L1/L2 page-table frames inside `AddressSpace.reserve()` during `SYS_mmap`. Instead, record the VMA and allocate Sv48 page-table frames lazily on `KW_EV_FAULT` or `userPage()` only when the faulting access matches the VMA's permissions.
* **Page-Table Reclamation:** When `AddressSpace.unmap()` clears entries, reclaim empty L0/L1/L2 page-table frames back to `PhysAlloc` so repeated `mmap`/`munmap` cycles do not leak physical frames.
* **Virtual Address Reuse & Alignment Hints:** Replace the monotonic bump-down `as.mmap_top -= len` allocator in `SYS_mmap` with a free-gap search over the VMA list so unmapped virtual ranges are reused and non-fixed address/alignment hints (`addr != 0` without `MAP_FIXED`) are honored when available.

### Graceful Memory Exhaustion

Prevent guest allocation spikes from aborting the entire `kwemu` runtime in `mohabbat/kwemu/src/mmu.zig`:

* **Fallible Frame Allocation:** Change `PhysAlloc.allocFrame()` to return `?u64` instead of calling `@panic` when `MAX_PHYS_BYTES` is reached or `@wasmMemoryGrow` fails.
* **Clean `-ENOMEM` Propagation:** Propagate allocation failures from `SYS_mmap`, `SYS_brk`, `SYS_mremap`, `SYS_clone`, and page-fault handling back to the guest as `-ENOMEM` (or `SIGSEGV` when a demand fault cannot be satisfied) rather than trapping the host WASM instance.

### Full-Duplex Socketpairs

Bring `SYS_socketpair` in `mohabbat/kwemu/src/main.zig` into compliance with `libuv`, Python `asyncio`, and Unix IPC conventions:

* **Bidirectional Pipe Backing:** Replace the current single unidirectional pipe (`fd0` = `pipe_read`, `fd1` = `pipe_write`) with a matched pair of in-memory pipes (one per direction) so both endpoints support concurrent reads, writes, `shutdown`, and `epoll`/`ppoll` readiness notifications.

### Runtime Table Headroom

Raise tight static table caps in `mohabbat/kwemu/src/main.zig` that heavy dynamic runtimes, package managers, and bundlers can exhaust:

* **Descriptor & Event-Loop Capacity:** Expand `MAX_EPOLL_ITEMS` (currently `64`), `MAX_FDS` (`256`), `MAX_OPEN_FILES` (`1024`), `MAX_EVENTFDS` (`32`), and `MAX_EPOLLS` (`32`) so `libuv` event loops, Python `asyncio` servers, and `npm`/`pip` workloads do not hit `EMFILE` or drop `epoll` registrations.
* **Socket & Watch Compatibility:** Evaluate `AF_INET6` dual-stack / IPv4-mapped fallback in `SYS_socket` (currently returning `-EAFNOSUPPORT`), in-memory `AF_UNIX` stream sockets for local IPC, and `timerfd_*` / `inotify_init1` behavior as required by Python and Node/Edge.js integration tests.

### TLS Trust & Dynamic Runtime ZIPs

Extend `mohabbat/cmd/pack-toolchains/main.go` and `mohabbat/washmhost/js/browser/index.js` (`BUILTIN_TOOLCHAINS`) to deliver Python and Node-compatible runtimes through the existing offline-first `ZipMount` mechanism:

* **Shared CA Trust Bundle:** Include Alpine's `ca-certificates-bundle` (`/etc/ssl/certs/ca-certificates.crt`) in `crt-musl.zip` via `resolveAlpineMuslCRTs()` so Python (`ssl`, `urllib`, `pip`) and Node/Edge.js (`https`, `fetch`, `npm`) can verify TLS certificates out of the box.
* **CPython Toolchain (`python.zip`):** Pack Alpine `aarch64` `python3` with stdlib, `libffi`, `openssl`, `zlib`, and `sqlite-libs`, registered in `BUILTIN_TOOLCHAINS` with `depends: ['crt-musl']`, `PYTHONDONTWRITEBYTECODE=1` (avoiding `EROFS` writes into the read-only `ZipMount`), and `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`.
* **Edge.js & Node.js Toolchains (`edgejs.zip` / `node.zip`):** Pack an `aarch64` musl **Edge.js (QuickJS)** build first as a compact, V8-free Node 24 runtime, and validate stock Alpine `aarch64` `nodejs` once **Lazy VMA Reservations** and **Graceful Memory Exhaustion** are in place.

### Fortification Verification

Validate each area with targeted automated coverage before expanding runtime support further:

* **MMU & Allocator Unit Tests (`mohabbat/kwemu/src/mmu.zig`):** Verify multi-GiB `PROT_NONE` reservations allocate minimal frames under **Lazy VMA Reservations**, confirm VA reuse and empty page-table reclamation after `munmap`, and test **Graceful Memory Exhaustion** returning `null`/`-ENOMEM` without panicking.
* **POSIX & Runtime Integration Tests (`mohabbat/washmhost` & `mohabbat-next`):**
  * Exercise **Full-Duplex Socketpairs** with bidirectional `read`/`write` and `epoll_pwait` round-trips, plus high-FD / high-`epoll`-item stress for **Runtime Table Headroom**.
  * Run `python3 -c` covering `asyncio`, `threading`, `subprocess`, `sqlite3`, `json`, and interactive REPL over PTY.
  * Run Edge.js (QuickJS) and Node.js scripts covering `fs`, `http`, `crypto`, and `child_process`.
* **Browser `ZipMount` Tests (`mohabbat/washmhost/js/browser/zip_mount.test.mjs`):** Verify mounting and executing the runtimes packaged under **TLS Trust & Dynamic Runtime ZIPs** inside `washmhost/browser`.

