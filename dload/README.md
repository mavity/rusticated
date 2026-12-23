# `dload`

`dload` is a self-contained **Zig + Go** package that provides out-of-process dynamic library loading (`dlopen` / `LoadLibraryW`, symbol lookup, C ABI calls, remote memory access, and re-entrant C-to-Go callbacks) over `stdin`/`stdout` pipes.

It keeps the Mohabbat runtime and Rusticated WASM host ABI **100% DLL-free and `purego`-free** — Linux host binaries stay static ELF executables with zero `PT_INTERP` and zero `DT_NEEDED`, and native FFI crashes/ABI differences are isolated in a satellite worker process.

## Architecture

```text
Go guest / caller (package dload)
   │  13-byte framed binary IPC over stdin/stdout pipes
   ▼
Native Zig worker (dload-<flavour>[.exe])
   │  dlopen / LoadLibraryW / dlsym / GetProcAddress
   ▼
Target native shared library (.dll / .so / .dylib)
```

- **Zig satellite worker (`build.zig`, `src/`):** Compiled with `ReleaseSmall` for each platform/ABI flavour (~13–20 KB on Linux/Windows, ~50 KB on macOS ARM64). Owns OS dynamic loading, per-architecture C ABI call dispatch, heap allocation, and dynamically allocated `RW -> RX` callback trampolines.
- **Go client package (`client.go`, `dload.go`, `detect.go`, `embed.go`):** Embeds built workers via `//go:embed embedded/*`, picks the matching flavour by inspecting the target library header (PE machine type, Mach-O magic, ELF `e_machine`) and host environment (Android `/system/bin/linker*` vs. glibc), extracts it to `os.TempDir()` under a content-hashed name (`dload-<flavour>-<hash>[.exe]`, `0o755`), validates the startup `Handshake`, and multiplexes responses and callback invocations over a background reader goroutine.

## Supported Worker Flavours

| Flavour | OS / ABI | `PT_INTERP` | Dynamic Imports | Target Environment |
|---|---|---|---|---|
| `windows-amd64` | Windows x86_64 | PE | `kernel32.dll` | Windows x64 (and ARM64 x64-emulation) |
| `windows-arm64` | Windows aarch64 | PE | `kernel32.dll` | Windows ARM64 |
| `darwin-arm64` | macOS aarch64 | Mach-O | `/usr/lib/libSystem.B.dylib` | macOS Apple Silicon |
| `linux-gnu-amd64` | Linux x86_64 (glibc) | `/lib64/ld-linux-x86-64.so.2` | `libdl.so.2`, `libc.so.6` | Desktop/Server Linux x86_64 |
| `linux-gnu-arm64` | Linux aarch64 (glibc) | `/lib/ld-linux-aarch64.so.1` | `libdl.so.2`, `libc.so.6` | Desktop/Server Linux ARM64 |
| `linux-gnu-arm32` | Linux armv7hf (glibc) | `/lib/ld-linux-armhf.so.3` | `libdl.so.2`, `libc.so.6` | Desktop/Embedded Linux ARMv7 |
| `linux-android-arm64` | Android aarch64 (Bionic) | `/system/bin/linker64` | `libdl.so`, `libc.so` | Android / Termux 64-bit |
| `linux-android-arm32` | Android armv7 (Bionic) | `/system/bin/linker` | `libdl.so`, `libc.so` | Android / Termux 32-bit |

Minimal ELF dynamic-linker stubs (`libdl.so`, `libc.so`) supply exact `PT_INTERP`/`DT_NEEDED` entries during cross-compilation without an external NDK or Linux sysroot.

## Worker Internals

### OS Primitives

- **Windows:** `SetDllDirectoryW(parent_dir(path))` before `LoadLibraryW` (so sibling DLLs resolve), `GetProcAddress`, `FreeLibrary`, `GetLastError`, `GetProcessHeap`, `HeapAlloc`, `HeapFree`, `GetStdHandle`, `ReadFile`, `WriteFile`, `ExitProcess`, `GetCurrentThreadId`.
- **Unix / Darwin / Android:** Dynamic loader symbols from `libSystem.B.dylib`, `libdl.so.2`+`libc.so.6`, or Bionic `libdl.so`+`libc.so`, with `read`/`write` over `fd 0` (`stdin`) and `fd 1` (`stdout`).

### Dynamic C ABI Call Dispatch

Decodes the canonical WASM functype signature `[0x60, param_count, params..., result_count, results...]` (`0x7F`=`i32`, `0x7E`=`i64`, `0x7D`=`f32`, `0x7C`=`f64`):

- **Win64 (`x86_64` Windows):** `rcx`/`xmm0`, `rdx`/`xmm1`, `r8`/`xmm2`, `r9`/`xmm3`, 32-byte shadow space, 16-byte aligned stack overflow.
- **SysV AMD64 (`x86_64` Linux):** `rdi, rsi, rdx, rcx, r8, r9` and `xmm0..xmm7`, 16-byte aligned stack overflow.
- **AAPCS64 (`aarch64`):** `x0..x7` and `d0..d7` (`v0..v7`), 16-byte aligned stack overflow.
- **AAPCS-VFP (`arm` Linux/Android hard-float):** `r0..r3` (even-aligned pairs for `i64`), `s0..s15`/`d0..d7`, stack overflow.

### Callback Trampolines & Thread-Affiliated Re-entrancy

- Allocates `RW -> RX` executable trampoline pages dynamically so callbacks scale beyond a fixed slot table.
- Each trampoline captures its `cb_id` and incoming C ABI registers, sends `OP_CB_INVOKE` with a unique `inv_id`, and waits for `OP_CB_RETURN`.
- Outer calls (`parent_inv_id == 0`) run on the worker's persistent reader thread and are serialized on the Go client behind active callbacks (`waitNoActiveCallback`) so `OP_CB_RETURN` is never starved.
- Re-entrant calls carrying a matching `parent_inv_id` execute on the originating C/C++ callback OS thread, preserving TLS and thread-affinity invariants.

## Binary Wire Protocol (`stdin`/`stdout` IPC)

Every frame in either direction uses a 13-byte little-endian header:

```text
Offset  Size  Type   Description
0       4     u32    payload_len (byte length following header)
4       1     u8     opcode
5       8     u64    id (req_id for RPCs, inv_id for callback events/returns)
13      N     [u8]   payload
```

| Opcode | Name | Direction | Payload Layout (Little-Endian) |
|---|---|---|---|
| `0x01` | `Handshake` | Worker → Go | `[u8 os_kind][u8 arch_kind][u16 version]` |
| `0x10` | `OpenReq` | Go → Worker | `[i32 flags][u32 path_len][path_utf8...]` |
| `0x11` | `OpenResp` | Worker → Go | `[u8 status][u64 lib_handle][u32 err_len][err_utf8...]` |
| `0x12` | `SymReq` | Go → Worker | `[u64 lib_handle][u32 name_len][name_utf8...]` |
| `0x13` | `SymResp` | Worker → Go | `[u8 status][u64 sym_addr][u32 err_len][err_utf8...]` |
| `0x14` | `CloseReq` | Go → Worker | `[u64 lib_handle]` |
| `0x15` | `CloseResp` | Go → Worker | `[u8 status][u32 err_len][err_utf8...]` |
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

## Go API (`dload.go`)

- **Constants:** `RTLD_LAZY` (`0x1`), `RTLD_NOW` (`0x2`), `RTLD_GLOBAL` (`0x100`), `RTLD_LOCAL` (`0x0`), `WasmTypeI32` (`0x7F`), `WasmTypeI64` (`0x7E`), `WasmTypeF32` (`0x7D`), `WasmTypeF64` (`0x7C`).
- **Lifecycle:** `DylibOpen`, `DylibSym`, `DylibClose`.
- **Calls & callbacks:** `DylibCall(sym, sig, args, parentInvID)`, `DylibRegisterCallback`, `DylibRegisterCallbackWithContext`, `DylibUnregisterCallback`.
- **Remote memory & helpers:** `DylibAlloc`/`Alloc`, `DylibFree`/`Free`, `DylibReadMem`/`ReadMem`, `DylibWriteMem`/`WriteMem`, `CString`/`DylibCString`, `GoString`/`DylibGoString`, `GoStringN`/`DylibGoStringN`, `GoBytes`/`DylibGoBytes`, `RemoteReader`/`NewRemoteReader`, `RemoteWriter`/`NewRemoteWriter`.

Never pass guest Go pointers across `dload`; allocate native out-parameters and buffers with `DylibAlloc` and transfer bytes with `DylibReadMem`/`DylibWriteMem`.

## Build & Testing

- `mohabbat/prebuild.go` (`buildDloadWorkers`) runs `zig build workers` once to build all 8 flavours in parallel into `dload/zig-out/workers/dload-<flavour>[.exe]` and stages them into `dload/embedded/dload-<flavour>[.exe]` only when changed.
- Native tests: `go -C dload test ./...`; Rusticated WASM tests: `go run . -t dload`.
- Browser JS evaluation is separate from `dload` and uses `/dev/eval` in the browser host (see [mohabbat/docs/html.md](../mohabbat/docs/html.md)).
