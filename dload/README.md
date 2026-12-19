# `dload`

`dload` is a self-contained **Zig + Go** package that provides out-of-process dynamic library loading (`dlopen` / `LoadLibraryW`, symbol lookup, C ABI calls, remote memory access, and re-entrant C-to-Go callbacks) over `stdin`/`stdout` pipes.

It exists so `mohabbat/washmhost` and the Rusticated WASM host ABI stay **100% DLL-free and `purego`-free**, keeping Linux `washmhost` binaries fully static (no `PT_INTERP`, no `DT_NEEDED`).

For the full design specification, wire format, and ABI details, see [docs/0-design.md](docs/0-design.md).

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

- **Zig satellite worker** (post-migration target: `build.zig` + `src/`): Small native executable compiled with `ReleaseSmall` for each supported platform/ABI flavour. Owns OS dynamic loading, per-architecture C ABI call dispatch, heap allocation, and `RW -> RX` callback trampolines.
- **Go client package** (`client.go`, `dload.go`, `detect.go`, `embed.go`): Embeds the built workers via `//go:embed embedded/*`, selects the matching flavour by inspecting the target binary header (PE/ELF/Mach-O) and host runtime (glibc vs. Android Bionic), extracts it to `os.TempDir()` under a content-hashed name, and multiplexes requests and reverse callback invocations over a background reader goroutine.

## Supported Worker Flavours

| Flavour | Target | Dynamic Linker / Imports |
|---|---|---|
| `windows-amd64` | Windows x86_64 | PE, `kernel32.dll` |
| `windows-arm64` | Windows aarch64 | PE, `kernel32.dll` |
| `darwin-arm64` | macOS Apple Silicon | Mach-O, `/usr/lib/libSystem.B.dylib` |
| `linux-gnu-amd64` | Linux x86_64 (glibc) | `/lib64/ld-linux-x86-64.so.2`, `libdl.so.2`, `libc.so.6` |
| `linux-gnu-arm64` | Linux aarch64 (glibc) | `/lib/ld-linux-aarch64.so.1`, `libdl.so.2`, `libc.so.6` |
| `linux-gnu-arm32` | Linux armv7hf (glibc) | `/lib/ld-linux-armhf.so.3`, `libdl.so.2`, `libc.so.6` |
| `linux-android-arm64` | Android / Termux aarch64 | `/system/bin/linker64`, `libdl.so`, `libc.so` |
| `linux-android-arm32` | Android / Termux armv7 | `/system/bin/linker`, `libdl.so`, `libc.so` |

## Wire Protocol

Every frame in either direction uses a 13-byte little-endian header:

```text
[u32 payload_len][u8 opcode][u64 id][payload bytes...]
```

- `0x01`: `Handshake` (worker startup)
- `0x10`–`0x15`: `Open`, `Sym`, `Close` req/resp
- `0x20`–`0x21`: `Call` req/resp (includes `parent_inv_id` for thread-affiliated re-entrancy)
- `0x30`–`0x37`: `Alloc`, `Free`, `ReadMem`, `WriteMem` req/resp
- `0x40`–`0x45`: `CbReg`, `CbInvoke`, `CbReturn`, `CbUnreg`

## Go API Highlights

- **Lifecycle:** `DylibOpen`, `DylibSym`, `DylibClose`
- **Invocation & callbacks:** `DylibCall`, `DylibRegisterCallback`, `DylibRegisterCallbackWithContext`, `DylibUnregisterCallback`
- **Worker memory & helpers:** `DylibAlloc`/`Alloc`, `DylibFree`/`Free`, `DylibReadMem`/`ReadMem`, `DylibWriteMem`/`WriteMem`, `CString`, `GoString`, `GoStringN`, `GoBytes`, `NewRemoteReader`, `NewRemoteWriter`
- **Constants:** `RTLD_LAZY`, `RTLD_NOW`, `RTLD_GLOBAL`, `RTLD_LOCAL`, `WasmTypeI32`, `WasmTypeI64`, `WasmTypeF32`, `WasmTypeF64`

Never pass guest Go pointers across `dload`; allocate native out-parameters and buffers with `DylibAlloc` and transfer bytes with `DylibReadMem`/`DylibWriteMem`.

## Threading & Callback Contract

- Outer calls (`parentInvID == 0`) execute on the worker's persistent reader thread and are serialized on the Go client behind active callback invocations so `OP_CB_RETURN` is never starved.
- Re-entrant calls made inside a callback should pass the callback's `invID` as `parentInvID` so they execute on the originating C/C++ callback OS thread (preserving TLS and thread-affinity invariants).

## Build & Testing

- Worker binaries are built by `mohabbat/prebuild.go` and staged into `dload/embedded/` only when their bytes change.
- Run native tests with `go test ./...` inside `dload/`, and Rusticated WASM tests via the root runner (`go run . dload -t`).
- Browser JS evaluation is handled separately by the `/dev/eval` virtual file in `mohabbat/washmhost/js/browser/index.js`, not by `dload`.
