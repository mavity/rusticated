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
