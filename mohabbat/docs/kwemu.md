# `kwemu` AArch64 Process Emulation

Mohabbat embeds **`kwemu.wasm`** (built from `mohabbat/kwemu/`) once inside `MHBTPOOL` and passes `kwemu_bytes`/`kwemu_len` in `PalAbiTable` (slots `2..3`). It translates Linux `arm64` syscalls directly onto the Rusticated `"env"` `Overlapped` + `run()` ABI so Rusticated WASM applications can execute unmodified `aarch64` Linux ELF binaries and `#!` scripts (`sh`, `go`, `cargo`, `rustc`, `zig`, `gcc`, `python3`, `node`) with zero JSPI, zero Asyncify, and no guest Linux kernel.

## 1. Multi-Instance Runtime & Virtual I/O

- **Isolated instances (`runtime/src/main.zig`, `runtime/src/wasm_env.zig`):** Entry `0` is the root application (`brain.wasm`); entries `1..` are spawned in-process `kwemu.wasm` children compiled lazily on first ARM64 ELF spawn (no working-directory probing). Each child has isolated `argv`, `env`, `cwd`, handle table, and JIT slot map (`registerKwJit`: `kw_host_jit_{caps,compile,free}`). Child `process_exit(code)` terminates only that child and completes the parent's `process_wait` with `(exitCode << 32) | (exitCode & 0xFFFF_FFFF)`.
- **Growable guarded-memory table (`mohabbat/build/zwasm_overlay.go`):** Replaces fixed 4-entry limits so arbitrary concurrent and nested `kwemu` instances can run simultaneously.
- **Per-instance handle table (`runtime/src/virtual_io.zig`):** Dense 64-bit guest handles (`0`, `1`, `2` pre-populated for stdio) mapped to a tagged union of five kinds (no magic bit patterns on handles):
  1. `HostHandle` (refcounted `HostRef` wrapping a PAL handle)
  2. Virtual pipe (async in-memory ring buffer with `PendingPipeOp`)
  3. Virtual PTY (`pty[:cols,rows[,term]]`, default `80x24`, wired into `tty_get_size`/`tty_set_size`/`fd_isatty`)
  4. Virtual child process (wired into `process_wait` and `process_signal` for `SIGINT(2)`, `SIGKILL(9)`, `SIGTERM(15)`)
  5. Null stream (reads return 0 bytes EOF; writes discard bytes)

## 2. Asynchronous Executable Dispatch (`runtime/src/kwemu_spawn.zig`)

Process dispatch is driven solely by executable format (no env vars or per-command flags):

1. Parses NUL-delimited `SpawnConfig` (`program`, `args`, `env_vars`, `cwd`, `stdio[3]` supporting `inherit`, `pipe`, `null`, `fd:<h>`, `pty[:cols,rows[,term]]`).
2. Runs an async `Overlapped`-driven state machine: resolves `program` via `PATH` (checking both `MountTable` and host filesystem), follows up to 4 `#!` / `#!/usr/bin/env` headers, and reads the first 64 bytes.
3. **ARM64 ELF match** (`\x7fELF`, `EI_CLASS == 2`, `EI_DATA == 1`, `e_machine == 183`): instantiates an isolated `kwemu.wasm` child wired via virtual pipes/PTY and completes `ProcessSpawnOverlapped`.
4. **Non-ARM64-ELF:** Forwards the original spawn request unchanged to `PalAbiTable.process_spawn`.
5. **Symmetric `execve` inside `kwemu.wasm`:** `fork`/`vfork`/`clone` and ARM64 ELF `execve` stay inside `kwemu.wasm`'s Sv48 address spaces; non-ARM64-ELF targets delegate out via `env.process_spawn` + `env.process_wait`.

## 3. `kwemu.wasm` Subsystems

- **Sv48 MMU & Page Allocator (`KW_EV_FAULT`):** 4 KiB physical page pool in 32-bit linear memory, 4-level Sv48 page tables (`V|R|W|X|U|A|D`), per-process VMAs, demand-zero, COW on `fork`, file-backed `mmap` via positional `env.read`, and `SIGSEGV`.
- **ELF64 AArch64 Loader:** Loads `ET_EXEC`/`ET_DYN` (`PT_LOAD`, `PT_INTERP` e.g. `/lib/ld-musl-aarch64.so.1`), populates `argv`/`envp`/`auxv` (`AT_HWCAP`, `AT_PAGESZ=4096`, `AT_PLATFORM="aarch64"`, `AT_RANDOM`), and maps `[sigpage]`.
- **Cooperative Scheduler:** Rotates runnable threads on `KW_EV_BUDGET` (`kw_set_pgd` + `kw_clear_reservation`), parks individual threads on pending `Overlapped` ops, and returns from `run()` only when all threads are parked.
- **Syscall Dispatcher (`KW_EV_SYSCALL`):** Maps file, dir, `pread64`/`pwrite64`, TCP/DNS, TTY (`TCGETS`/`TIOCGWINSZ`), clock, random, and timer syscalls directly to `"env"` imports; emulates `clone`/`clone3`, `wait4`/`waitid`, `pipe2`, `epoll_*`, `ppoll`/`pselect6`, `futex`, `eventfd2`, `timerfd_*`, `memfd_create`, `AF_UNIX` socketpairs, signals, and synthetic `/proc` + `/dev/{null,zero,urandom,tty}` in memory.
- **JIT Tier (`kw_host_jit_{caps,compile,free}`):** Ephemeral JIT modules import `"kwemu"."memory"` and `"kwemu"."__indirect_function_table"` and install compiled blocks via active `elem` segments (or `WebAssembly.Table.set` on JS hosts).
