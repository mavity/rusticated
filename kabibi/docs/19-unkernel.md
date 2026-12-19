# Integrating `kwemu` into `washmhost` for `aarch64` Process Emulation

### 1. Core Architecture: One `kwemu` Runtime Alongside `kabibi`
* **`kabibi` stays unchanged** as a `rusticated-go` WASM guest in its own `wazero.Runtime`.
* **`kwemu.wasm`** (the `kwemu` AArch64 CPU+MMU library wrapped in a Zig Rusticated-ABI shim) runs in a **single secondary `wazero.Runtime`** inside `washmhost`, acting as an optional execution target for external processes.
* **All spawned `aarch64` processes live in that one `kwemu` runtime**: `sh`, `go`, `cargo`, `rustc`, `zig`, and their `fork`/`clone` children share one `env.memory`, isolated from each other by `kwemu`'s 4-level Sv48 page tables (`pgd`).
* **Zero JSPI, zero Asyncify, zero Linux-kernel ballast**: Dropping `unkernel`'s C Linux kernel (`ext4`, `jbd2`, `9p`, `kwnet`) eliminates opaque WASM kernel stacks and double-translation overhead. Because the Zig shim itself is written against Rusticated's `Overlapped` + `run()` ABI, blocked `aarch64` threads simply park their `kw_regs` in linear memory while other threads run, returning from `run()` only when all emulated threads are waiting.

---

### 2. Memory, Table & JIT Wiring on Stock Wazero (`v1.12.0`)
With `kwemu` running in its own `wazero.Runtime`:
* **Shared `memory`**: `washmhost`'s `HostModuleBuilder("env")` exports `memory` via `.ExportMemory(...)` alongside the Rusticated `env.*` host functions. `kwemu.wasm` (instantiated under module name `"kwemu"`) imports `"env"."memory"`.
* **Direct table sharing for JIT (no Wazero fork required)**:
  1. `kwemu.wasm` exports `__indirect_function_table` (1024 pre-allocated stub slots).
  2. In `src/emu/jitcore.zig`, ephemeral JIT modules import `"env"."memory"` (from `HostModuleBuilder("env")`) and `"kwemu"."__indirect_function_table"` (directly from `"kwemu"`), and emit an **active `elem` segment** at `(i32.const <slot>)` referencing `f`.
  3. On `kw_host_jit_compile`, stock Wazero `InstantiateModule` links the table directly and populates `slot` at instantiation (no `Table.Set` needed). On `kw_host_jit_free(slot)`, `washmhost` calls `jitMod.Close(ctx)` to release native compiled code.
* **32-bit linear memory (`wasm32`)**: `kwemu.wasm` targets `wasm32` (either compiled directly for `wasm32-freestanding` or lowered from `wasm64` via `wasm-opt --memory64-lowering --table64-lowering`), keeping 64-bit `aarch64` virtual addresses (`u64`) inside `< 4 GiB` linear memory.

---

### 3. Changes in `washmhost` (Small Plumbing)
* **CLI switch**: Add a flag in `splitWashmhostArgs` ([main.go](file:///c:/Users/mihai/rustic/mohabbat/washmhost/main.go#L64)) to select the `kwemu` process backend and specify/mount the `aarch64` sysroot (`/lib/ld-musl-aarch64.so.1`, `/usr`, etc.).
* **Process & PTY routing**: In [env_proc.go](file:///c:/Users/mihai/rustic/mohabbat/washmhost/env_proc.go#L16), route `sys_process_spawn`, `sys_process_wait`, `process_signal`, and `pty:<cols>,<rows>,<term>` to the `kwemu` runtime—passing `argv`/`env`/`cwd` and wiring stdio/PTY handles into `ProcessSpawnOverlapped`.
* **JIT host hooks** (if JIT is enabled): Implement `kw_host_jit_caps`, `kw_host_jit_compile`, and `kw_host_jit_free` on `HostModuleBuilder("env")` using stock Wazero `CompileModule`/`InstantiateModule`/`Close`.

---

### 4. What Needs to Be Built in `kwemu.wasm` (Zig)
Wrapping `kwemu`'s 10-function C API ([include/kw_emu.h](file:///C:/Users/mihai/.gemini/antigravity/brain/15227b6f-5660-422d-9614-60ddd724f0fe/scratch/unkernel/include/kw_emu.h)) against the existing Rusticated `env.*` ABI requires:
1. **Physical page allocator & Sv48 MMU (`KW_EV_FAULT`)**: 4 KiB page pool, 4-level Sv48 page tables, VMA tracking, demand-zero, COW `fork`, and file-backed `mmap` via positional `read`.
2. **ELF64 `aarch64` loader**: `PT_LOAD`, `PT_INTERP`, `argv`/`envp`/`auxv` (`AT_HWCAP`, `AT_PLATFORM="aarch64"`, `AT_MINSIGSTKSZ=4720`, no vDSO), and `[sigpage]` (`mov x8, #139; svc #0`).
3. **Thread scheduler & `Overlapped` loop (`run()`)**: Per-thread `kw_regs` + `pgd` + pending `Overlapped` state, rotating on `KW_EV_BUDGET` (`kw_set_pgd`, `kw_clear_reservation`).
4. **`arm64` `KW_EV_SYSCALL` dispatcher**:
   * **Direct to existing Rusticated `env.*`**: files/dirs (`path_open`, `read`, `write`, `path_stat`, `dir_read`, etc.), TCP/DNS (`net_open`, `net_accept`, `net_lookup`), TTY/stdio (`fd_isatty`, `tty_get_size`), and timers (`timer_set`). *(No new Rusticated ABI imports needed, except `watch_read(ov, handle, buf, len)` on handles opened with `path_open`—draining coalesced `AbiWatchEvent` records via `Overlapped`—for `inotify_*`, and raw UDP `SOCK_DGRAM` if required later.)*
   * **In-memory OS primitives**: `clone`/`fork`/`execve`/`wait4`, `pipe2`, `epoll`, `futex`, `rt_sigaction`/`rt_sigreturn` (`rt_sigframe`), and minimal `/proc/self/*` + `/dev/{null,zero,urandom}`.