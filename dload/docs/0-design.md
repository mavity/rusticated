# `dload` Design: Out-of-Process Dynamic Library Satellite (`0-design.md`)

## 1. Objective & Architectural Ground Truth

Dynamic library loading (`dylib_*`) lives completely in userland rather than in the Rusticated kernel/WASM host ABI:

1. **Keeps `washmhost` 100% DLL-free and `purego`-free:** Every Linux `washmhost` binary (`linux-amd64`, `linux-arm64`, `linux-arm32`) is a **100% static ELF with zero `PT_INTERP` and zero `DT_NEEDED`**, so it executes directly on Linux, musl/distroless, and Android/Termux without `/lib/ld-linux*` or `/system/bin/linker*`.
2. **Isolates native FFI crashes and ABI differences:** Only userland packages (such as `/ai`) load native shared libraries. Running native calls in a dedicated satellite process over `stdin`/`stdout` pipes (`process_spawn`) keeps the WASM host and guest ABI clean.
3. **`/dload` is a self-contained hybrid Zig + Go package:**
   - **Zig satellite worker (`dload/build.zig`, `dload/src/`):** A tiny freestanding/minimal native worker compiled into platform/ABI-specific flavours (Windows x64/ARM64, macOS ARM64, Linux glibc x64/ARM64/ARM32, Android Bionic ARM64/ARM32).
   - **Prebuild integration (`mohabbat/prebuild.go`):** Treated as a universal build dependency alongside the `rusticated-go` overlay. Builder invocations trigger the Zig `dload` build and stage stripped binaries into `dload/embedded/` only when changed.
   - **Go package (`package dload` in `/dload`):** Embeds all built worker flavours via `//go:embed`, extracts the matching worker on demand into `os.TempDir()`, spawns it over `stdin`/`stdout` pipes, and exposes the dynamic-library API used by `/ai` and other callers.
4. **Browser JS evaluation uses `/dev/eval`:** In browser hosts, JavaScript evaluation goes through the virtual filesystem device `/dev/eval` backed by an async proxy handle (`path_open` + `write` + `read`) rather than `dylib_*`.

---

## 2. Zig Worker Flavours & Cross-Compilation

### 2.1 Why a Zig Worker?

Compiling the worker in Zig (`ReleaseSmall`) produces compact native binaries (~13–20 KB on Linux/Windows, ~50 KB on macOS ARM64 due to Mach-O segment alignment; ~162 KB total before zstd compression) without the `#![no_std]` boilerplate required in Rust:
- No hand-rolled `memcpy`/`memset`/`memmove`/`memcmp`/`strlen`, `_Unwind_Resume`, `rust_eh_personality`, `__main`, or `_fltused` intrinsics.
- Built-in allocators (`page_allocator` / `c_allocator`) and typed OS bindings instead of a custom `GlobalAlloc` over raw inline-asm `mmap`/`munmap`.
- `comptime` generation for the static callback trampoline dispatch slots.
- First-class cross-compilation targets for Windows, macOS, and Linux from a single toolchain.

### 2.2 Supported Worker Flavours

Each flavour is built into `dload/embedded/dload-<flavour>` (with `.exe` on Windows):

| Flavour ID | OS / ABI | Interpreter (`PT_INTERP`) | Dynamic Imports (`DT_NEEDED` / DLL) | Target Environment |
|---|---|---|---|---|
| `windows-amd64` | Windows x86_64 | PE | `kernel32.dll` | Windows x64 (and ARM64 x64-emulation) |
| `windows-arm64` | Windows aarch64 | PE | `kernel32.dll` | Windows ARM64 |
| `darwin-arm64` | macOS aarch64 | Mach-O | `/usr/lib/libSystem.B.dylib` | macOS Apple Silicon |
| `linux-gnu-amd64` | Linux x86_64 (glibc) | `/lib64/ld-linux-x86-64.so.2` | `libdl.so.2`, `libc.so.6` | Desktop/Server Linux x86_64 (glibc) |
| `linux-gnu-arm64` | Linux aarch64 (glibc) | `/lib/ld-linux-aarch64.so.1` | `libdl.so.2`, `libc.so.6` | Desktop/Server Linux ARM64 (glibc) |
| `linux-gnu-arm32` | Linux armv7hf (glibc) | `/lib/ld-linux-armhf.so.3` | `libdl.so.2`, `libc.so.6` | Desktop/Embedded Linux ARMv7 (glibc) |
| `linux-android-arm64` | Android aarch64 (Bionic) | `/system/bin/linker64` | `libdl.so`, `libc.so` | Android / Termux 64-bit (`aarch64`) |
| `linux-android-arm32` | Android armv7 (Bionic) | `/system/bin/linker` | `libdl.so`, `libc.so` | Android / Termux 32-bit (`armv8l` / `armv7l`) |

### 2.3 Worker Internal Architecture

1. **OS Primitives (`dlopen`, `dlsym`, `dlclose`, `malloc`, `free`, `read`, `write`):**
   - **Windows:** `SetDllDirectoryW`, `LoadLibraryW`, `GetProcAddress`, `FreeLibrary`, `GetLastError`, `GetProcessHeap`, `HeapAlloc`, `HeapFree`, `GetStdHandle`, `ReadFile`, `WriteFile`, `ExitProcess`, `GetCurrentThreadId`. Calling `SetDllDirectoryW(parent_dir(path))` before `LoadLibraryW` ensures sibling DLLs are found.
   - **Unix / Darwin / Android:** Dynamic loader symbols from `libSystem.B.dylib`, `libdl.so.2`+`libc.so.6`, or Bionic `libdl.so`+`libc.so`, with `read`/`write` over `fd 0` (`stdin`) and `fd 1` (`stdout`).
2. **Dynamic Call Dispatch:**
   - Decodes the canonical WASM functype signature `[0x60, param_count, params..., result_count, results...]` (`0x7F`=`i32`, `0x7E`=`i64`, `0x7D`=`f32`, `0x7C`=`f64`).
   - Dispatches calls using the target platform ABI:
     - **`x86_64` Windows (Win64):** `rcx`/`xmm0`, `rdx`/`xmm1`, `r8`/`xmm2`, `r9`/`xmm3`, plus 32-byte shadow space and 16-byte aligned stack overflow.
     - **`x86_64` Linux (SysV AMD64):** `rdi, rsi, rdx, rcx, r8, r9` and `xmm0..xmm7`, overflow on 16-byte aligned stack.
     - **`aarch64` (AAPCS64):** `x0..x7` and `d0..d7` (`v0..v7`), overflow on 16-byte aligned stack.
     - **`arm` (Linux/Android ARMv7 hard-float, AAPCS-VFP):** `r0..r3` (even-aligned pairs for `i64`), `s0..s15`/`d0..d7`, overflow on stack.
3. **C-to-Go Callback Trampolines & Thread-Affiliated Re-entrancy:**
   - Dynamically allocates `RW -> RX` executable trampoline pages so callbacks can scale beyond a small fixed slot count.
   - Each trampoline captures its `cb_id` and incoming C ABI registers, sends `OP_CB_INVOKE` with a unique `inv_id`, and waits for `OP_CB_RETURN`.
   - Re-entrant calls carrying a matching `parent_inv_id` are routed back to the originating C/C++ callback OS thread so TLS and thread-affinity checks behave identically to in-process calls.
   - Outer calls (`parent_inv_id == 0`) run on the persistent reader thread and are serialized behind active Go callbacks on the client side (`waitNoActiveCallback`) so `OP_CB_RETURN` is never starved.

---

## 3. Binary Wire Protocol (`stdin` / `stdout` Pipe IPC)

Every message in either direction (Go → Worker on `stdin`, Worker → Go on `stdout`) uses a fixed 13-byte little-endian header followed by `payload_len` bytes:

```text
Offset  Size  Type   Description
0       4     u32    payload_len (byte length of payload following header)
4       1     u8     opcode
5       8     u64    id (req_id for RPCs, inv_id for callback events/returns)
13      N     [u8]   payload
```

### Opcodes & Payloads

| Opcode | Name | Direction | Payload Layout (Little-Endian) |
|---|---|---|---|
| `0x01` | `Handshake` | Worker → Go | `[u8 os_kind][u8 arch_kind][u16 version]` (sent on startup) |
| `0x10` | `OpenReq` | Go → Worker | `[i32 flags][u32 path_len][path_utf8...]` |
| `0x11` | `OpenResp` | Worker → Go | `[u8 status][u64 lib_handle][u32 err_len][err_utf8...]` |
| `0x12` | `SymReq` | Go → Worker | `[u64 lib_handle][u32 name_len][name_utf8...]` |
| `0x13` | `SymResp` | Worker → Go | `[u8 status][u64 sym_addr][u32 err_len][err_utf8...]` |
| `0x14` | `CloseReq` | Go → Worker | `[u64 lib_handle]` |
| `0x15` | `CloseResp` | Worker → Go | `[u8 status][u32 err_len][err_utf8...]` |
| `0x20` | `CallReq` | Go → Worker | `[u64 sym_addr][u64 parent_inv_id][u32 sig_len][sig...][u32 argc][u64 args...]` |
| `0x21` | `CallResp` | Worker → Go | `[u8 status][u32 res_count][u64 results...][u32 err_len][err_utf8...]` |
| `0x30` | `AllocReq` | Go → Worker | `[u64 size][u32 align]` |
| `0x31` | `AllocResp` | Worker → Go | `[u8 status][u64 ptr][u32 err_len][err_utf8...]` |
| `0x32` | `FreeReq` | Go → Worker | `[u64 ptr]` |
| `0x33` | `FreeResp` | Worker → Go | `[u8 status][u32 err_len][err_utf8...]` |
| `0x34` | `ReadMemReq` | Go → Worker | `[u64 ptr][u32 len]` |
| `0x35` | `ReadMemResp` | Worker → Go | `[u8 status][u32 data_len][data...][u32 err_len][err_utf8...]` |
| `0x36` | `WriteMemReq` | Go → Worker | `[u64 ptr][u32 data_len][data...]` |
| `0x37` | `WriteMemResp` | Worker → Go | `[u8 status][u32 err_len][err_utf8...]` |
| `0x40` | `CbRegReq` | Go → Worker | `[u64 cb_id][u32 sig_len][sig...]` |
| `0x41` | `CbRegResp` | Worker → Go | `[u8 status][u64 trampoline_ptr][u32 err_len][err_utf8...]` |
| `0x42` | `CbInvoke` | Worker → Go | `[u64 cb_id][u64 thread_id][u32 argc][u64 args...]` (`id` = `inv_id`) |
| `0x43` | `CbReturn` | Go → Worker | `[u8 status][u32 res_count][u64 results...]` (`id` = `inv_id`) |
| `0x44` | `CbUnregReq` | Go → Worker | `[u64 cb_id]` |
| `0x45` | `CbUnregResp` | Worker → Go | `[u8 status]` |

---

## 4. Prebuild Integration (`mohabbat/prebuild.go`)

`dload` is built as a universal prebuild dependency alongside the `rusticated-go` overlay:
- Whenever `runPrebuild` runs for Go projects/tests/packages, it builds the Zig worker flavours into `target/dload-build/` and stages them into `dload/embedded/dload-<flavour>` (using `writeFileIfChanged` so Go's `//go:embed` cache is only invalidated when worker output actually changes).
- Minimal ELF dynamic-linker stubs (`libdl.so`, `libc.so`) are used where required so glibc and Android Bionic flavours get the exact `PT_INTERP` and `DT_NEEDED` entries without requiring an external NDK or Linux sysroot.

---

## 5. Go `dload` Package (`/dload`)

### 5.1 Embedded Binaries & On-Demand Extraction

- `dload/embed.go` embeds `embedded/*` via `embed.FS`.
- `dload/detect.go` inspects the target library's binary header (PE machine type, Mach-O magic, ELF `e_machine`) and host environment (Android `/system/bin/linker*` vs. glibc) to pick the right worker flavour.
- `dload/client.go` extracts the chosen worker into `os.TempDir()` using a content-hash filename (`dload-<flavour>-<hash>[.exe]`), marks it executable (`0o755`), launches it with `stdin`/`stdout` pipes, validates the initial `Handshake` frame, and runs a background reader goroutine that multiplexes responses and callback invocations.

### 5.2 Exported Go API (`dload/dload.go`)

- **Constants:** `RTLD_LAZY`, `RTLD_NOW`, `RTLD_GLOBAL`, `RTLD_LOCAL`, `WasmTypeI32` (`0x7F`), `WasmTypeI64` (`0x7E`), `WasmTypeF32` (`0x7D`), `WasmTypeF64` (`0x7C`).
- **Library & Symbol Lifecycle:** `DylibOpen`, `DylibSym`, `DylibClose`.
- **Calls & Callbacks:** `DylibCall(sym, sig, args, parentInvID)`, `DylibRegisterCallback`, `DylibRegisterCallbackWithContext`, `DylibUnregisterCallback`.
- **Remote Memory & Helpers:** `DylibAlloc`/`Alloc`, `DylibFree`/`Free`, `DylibReadMem`/`ReadMem`, `DylibWriteMem`/`WriteMem`, `CString`/`DylibCString`, `GoString`/`DylibGoString`, `GoStringN`/`DylibGoStringN`, `GoBytes`/`DylibGoBytes`, `RemoteReader`/`NewRemoteReader`, `RemoteWriter`/`NewRemoteWriter`.

No guest Go pointers are passed across `dload`: out-parameters and buffers shared with native code must be allocated in the worker's address space via `DylibAlloc` and read/written with `DylibReadMem`/`DylibWriteMem`.

---

## 6. Browser `eval` (`/dev/eval`)

Browser guest-to-host JavaScript evaluation is completely separate from `dload` and uses the virtual filesystem device `/dev/eval`:
- `mohabbat/washmhost/js/browser/index.js` intercepts `path_open("/dev/eval")` and returns an async proxy handle.
- `write(chunk)` buffers UTF-8 JS source; the first `read(maxLen)` executes `(0, eval)(code)`, awaits `Promise.resolve(result)`, and streams back `[0x00 | utf8_result]` on success or `[0x01 | utf8_error]` on exception/rejection.
- `ai/eval_bridge_rusticated.go` and `ai/assets/eval_bridge_rusticated.go` use standard `os.OpenFile("/dev/eval", os.O_RDWR, 0)`, `Write`, and `io.ReadAll`.
