# Mohabbat

Mohabbat builds self-contained, single-file polyglot executables (**vegetables**) that run unmodified Rust and Go applications across Windows, Linux, macOS, Android, Node.js, and web browsers using a single asynchronous Rusticated ABI.

## Components

```text
pal/
  abi/                    # Canonical Runtime-to-PAL contract (PalAbiTable)
  windows/                # Windows PAL (Zig freestanding, IOCP + worker pool)
  unix/                   # Linux/Android and macOS PALs (Zig freestanding)
brot/
  unix/                   # Native Zig micro-launchers (static-PIE / Mach-O)
  windows-host/           # AnyCPU CLR host (Program.cs) and payload-free runner (Runner.cs)
  node/                   # Node starter and zstd.wasm decoder
runtime/                  # OS-blind movable zwasm runtime slices (Zig freestanding)
kwemu/                    # Embedded AArch64 Linux ELF emulator (kwemu.wasm)
js/                       # Browser and Node.js WASM host implementations
build/                    # Go build, validation, and polyglot assembly orchestration
test/                     # Unified multi-language, multi-target test launcher
wasm-abi-test/            # Go WASM ABI regression suite
e2e/                      # Windows ConPTY interactive performance harness
```

The Go builder assembles an application-specific vegetable containing the platform launchers, OS/architecture-specific PAL and `zwasm` runtime slices, `brain.wasm`, optional `kwemu.wasm`, and browser/Node host assets in one shared Zstandard-compressed `MHBTPOOL`. Windows reads the pool via the `MHBTTAIL` EOF trailer; Unix bootstraps extract and run the matching Brot micro-launcher; browsers decode the Base122h-encoded pool directly from `<noembed id=p>`.

For standalone WASM execution (`-r` and `-t`), `go run . --runner` assembles a payload-free runner (`Runner.cs`) containing only the Windows PAL and `zwasm` runtime slices, accepting `<module.wasm> [args...]`.

## Documentation

- [Native Rusticated ABI](docs/abi.md) — execution chain, movable memory layout, `Overlapped` lifetimes, and 51-slot `PalAbiTable`.
- [Async PAL & Worker Pool](docs/async-pal.md) — two-tier async execution and `PacedScalingPolicy` scaling/retirement.
- [Builder, Brot & Pool Format](docs/build.md) — toolchain pipeline, `MHBTPOOL`/`MHBTTAIL`/`MHBTNODE`, and Unix handshake.
- [`zwasm` Movable Runtime](docs/zwasm.md) — freestanding JIT configuration, RW-prefix relocations, fixed-base linear memory, and `"env"` adapter.
- [Unified Test Launcher](docs/tests.md) — sparse `Runner × Target` matrix, event sink, runner adapters, and artifact gates.
- [Mounts (`--mount` & `?mount`)](docs/mounts.md) — archives, built-in AArch64 toolchains, micro-Git shallow fetch, and overlay VFS.
- [`kwemu` AArch64 Emulation](docs/kwemu.md) — embedded `kwemu.wasm`, async ELF dispatch, virtual I/O, and syscall translation.
- [Embedded Node.js WASM Runtime](docs/node.md) — planned `node.wasm` (Boa on `rusticated-rust`), `\x00asm` dispatch, suspendable sync/async I/O, and Node.js stdlib.
- [HTML Polyglot & Browser Host](docs/html.md) — PE/shell/HTML5 layout, Base122h, `zstd.wasm` takeover, loader-owned terminal, and `/dev/eval`.
- [Browser Virtual Network](docs/browser-net.md) — cross-tab TCP over `BroadcastChannel` and `<port>.kabi.bi` HTTP exposure.
- [Windows E2E Harness](e2e/README.md) — ConPTY typing and process-counter diagnostic runner.

## Build and run

From the repository root, provide an application directory as the target:

```text
go run . -r demo-go
go run . demo-go
dist/demo-go.exe
```

The target must be an application under the repository root. On a fresh
checkout, initialize git submodules first (`git submodule update --init`, which
<<<<<<< HEAD
populates `mohabbat/regast` and `u-root`). By default the builder writes
`dist/<target>.exe`; `-o <path>` selects another output
=======
populates `mohabbat/regast` and `u-root`). By default the
builder writes `release/dist/<target>.exe`; `-o <path>` selects another output
>>>>>>> 88cfd308 (Docs and iourgin changes.)
path but does not remove the required target. Building requires Go, Zig
`0.17.1` (whose `zig build` and bundled `zig ld.lld` handle compilation and linking while Go's `debug/elf` and
`golang.org/x/arch` handle ELF inspection and validation), and the .NET SDK (`dotnet`).

The Windows executable requires a 64-bit CLR. Its application manifest
advertises AMD64 and ARM64 support, and the CLR selects the matching embedded
components.

## Default toolchain mounts

Target projects can declare default toolchain mounts in their existing
descriptor (`go.mod` comments or `Cargo.toml` `[package.metadata.mohabbat]`):

- **All hosts (native desktop, Node, and browser):**
  - `go.mod`: `// mohabbat:default_mounts=zig,go`
  - `Cargo.toml`: `default_mounts = ["zig", "go"]`
  - Emits `defaultMounts` / `shallowMounts` in `app-config.json` and the
    `mohabbat.config` WASM custom section.
- **Browser only:**
  - `go.mod`: `// mohabbat:web_default_mounts=zig,go,rust,python`
  - `Cargo.toml`: `web_default_mounts = ["zig", "go", "rust", "python"]`
  - Emits `webDefaultMounts` / `webShallowMounts`, which are consumed only by
    the HTML browser loader (`browser-boot.js`). Native desktop (`runtime/src/main.zig`)
    and Node hosts (`brot/node/starter.js`, `js/node/index.js`) ignore these
    fields so they do not register lazy mounts or add toolchain `PATH`/env
    entries unless `--mount=...` is passed explicitly.

## Test launcher

From the repository root, run the unified test launcher:

```text
go run . -t
go run . -t kabibi
go run . -t kabibi --test-platform native,wasm
```

`go run ./release --test-all` delegates to the same launcher before building
release vegetables.

It runs native Go suites, Windows x64-emulated Go suites on Windows ARM64,
Go suites compiled for Rusticated WASM and executed via `go tool test2json` on
both the payload-free Mohabbat runner (`wasm-mohabbat`) and the Node
host (`wasm-node`), Rust tests for `wasm32-rusticated-unknown-unknown` using
the testing-enabled Rusticated sysroot (`rusticated-test`) and the payload-free
runner, native Zig unit suites via `zig_test_runner.zig`, and Node TAP suites in
`mohabbat/js/node` and `kabibi/vscode`. `--test-platform` accepts
comma-separated or repeated values (`native`, `x64-emulated`, `wasm`,
`wasm-mohabbat`, `wasm-node`, `rust`, `zig`, `node`) and defaults to all.
Positional arguments filter by project, package, file, or test name.
The inactivity timeout defaults to three minutes and the per-suite timeout
defaults to thirty minutes. Override them with `--stdio-idle-timeout` and
`--suite-timeout`.

Each invocation creates `target/test-runs/<run-id>/` with streamed
`events.jsonl`, a final `summary.json` (including per-runner/target counts),
`manifest.json` (host, filters, toolchain probes, and aggregate counts), and
per-suite stdout/stderr logs. Unavailable runner/target
combinations are emitted as `disabled` events with probe and symptom. The
launcher exits unsuccessfully if the selection executes no test cases or any
runner fails. Native GOOS support is declared per Go module; for example,
`u-root` runs native tests on Linux only and is reported as disabled on Windows.

Go WASM suites are not silently excluded: unsupported or failing packages
remain visible as failures. Linux/WSL execution is deferred.
