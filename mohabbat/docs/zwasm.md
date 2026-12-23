# `zwasm` Freestanding Movable Runtime

Mohabbat embeds `zwasm` (`-O ReleaseFast`, `-Dwasi=none`, `-Dengine=jit`) as OS-blind movable machine-code slices (`runtime-x86_64`, `runtime-aarch64`).

## 1. Freestanding Mandate & Platform Bridge

- **Zero external dependencies, no WASI:** WASI (`-Dwasi=none`) and the Component Model are excluded. Guests import only the Rusticated `"env"` namespace; any module importing `wasi_snapshot_preview1` or non-`"env"` modules is rejected at instantiation.
- **No OS signal/VEH trap handlers:** `guarded_mem.supported = false` and `signal.enabled = false`. `zwasm` emits explicit software bounds checks and routes all allocations through `runtime/src/pal_bridge.zig` (`std.mem.Allocator` backed by `PalAbiTable` arenas + word/SIMD `memcpy`/`memset`/`memmove`/`memcmp`).
- **W^X JIT code emission:** `JitBlock` routes `alloc`, `free`, `setWritable`, and `setExecutable` through `PalAbiTable.{alloc_mem, protect_mem, free_mem, flush_icache}` (`MEM_CODE_JIT_RW` → `MEM_CODE_EXEC_RX`).

## 2. Movable Code & Relocation Rules

Under `-fPIC` on `x86_64` and `aarch64`, direct calls, `switch` tables, and `const` byte arrays compile PC-relatively with zero relocations. Relocations (`.data.rel.ro` `ABS64` entries) are emitted only when static `const` structs/arrays store pointers or slices:

- **~1% (~144 B):** Five Zig `std` `VTable` structs (`std.mem.Allocator.VTable`, `std.Io.Writer.VTable`).
- **~99% (~9.5–19 KiB):** Compiler-generated `@errorName` lookup table (`[]const []const u8` slice table lowered in LLVM codegen).
- **~33 B of `.bss`:** Two small globals.

To avoid maintaining custom Zig/LLVM/`zwasm` forks while keeping `[0x00000 .. +N)` strictly immutable `RX`:

- **Our own Zig code** (`pal`, `brot`, `runtime`) avoids `const` slice tables and static vtables, emitting zero relocations natively.
- **For `zwasm` + `std`**, `runtime.ld` places `.data.rel.ro` and `.bss` into the `-0x10000` 64 KiB RW prefix. The Go builder validates **0** `.got`/`.plt`/`.data`/TLS/undef, **0** text relocations, and enforces the RW-prefix size gate (`<= 32 KiB`), extracting a compact relocation-offset table patched once on cold boot relative to the runtime's load base.

## 3. `Overlapped` Memory Stability Invariant

Because the PAL retains native pointers into guest linear memory across async waits while other goroutines may call `memory.grow`, **`guest_mem_base` must never move**. Freestanding `memory_backing` reserves a fixed-base linear memory span upfront (`max_guest_linear_bytes` in `mohabbat/build/zwasm_overlay.go`) so `memory.grow` expands active length in place without relocating the base pointer (returning OOM if the cap is exceeded).

## 4. Guest `"env"` Adapter & Multi-Instance Lifecycle

`runtime/src/wasm_env.zig` (`registerForContext`) binds all **46** Rusticated `"env"` imports (`host_panic` through `system_info_wait`, `watch_read`, and the runtime-only userland mount trio `mount_open`, `mount_read`, `mount_reply` documented in [mounts.md](mounts.md)), and `registerKwJit` binds `kw_host_jit_{caps,compile,free}` per instance via `zwasm.Linker.defineFuncCtx`:

- **Span validation (`runtime/src/guest_memory.zig`):** Checked addition against `guest_mem_len` on every `(offset, len)` pair before translating to `guest_mem_base + offset`; out-of-bounds spans trap or call `host_panic`.
- **Cold boot vs. warm re-entry (`runtime/src/main.zig`):**
  - Call #1 compiles `abi().wasm_bytes[..abi().wasm_len]`, instantiates root entry `0`, caches `Instance` and entrypoint (`run` / `_initialize` / `_start`) in `RuntimeGlobals`, and invokes it.
  - Call #2..N cooperatively steps all runnable instances (entry `0` + spawned `kwemu.wasm` children) until quiescence, delivers in-memory virtual pipe and child-exit completions, tears down exited children, and returns to the PAL event loop. *(Hot-reload quirk: when the root guest requests reload via `process_exit`, the runtime stops stepping immediately and returns so PAL teardown runs with an empty WASM stack.)*
- **Per-instance handle table (`runtime/src/virtual_io.zig`):** Maps dense 64-bit guest handles (`0`, `1`, `2` pre-populated for stdio) to a tagged union of `HostHandle` (refcounted `HostRef`), virtual pipe ring buffer (`PendingPipeOp`), virtual PTY, virtual `kwemu` child process, or null stream.
