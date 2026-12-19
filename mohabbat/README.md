# Mohabbat Next Architecture

This directory contains an isolated implementation of the Mohabbat redesign.
It does not modify or integrate with the existing `mohabbat/` implementation.

## Components

```text
pal/
  abi/                    # Runtime-to-PAL contract
  windows/                # Windows PAL (Zig freestanding)
  unix/                   # Linux and macOS PALs (Zig freestanding)
brot/
  unix/                   # Native Zig launchers
  windows-host/           # AnyCPU CLR host and Zstandard dependency
runtime/                  # Movable zwasm runtime slices (Zig freestanding)
build/                    # Go build and assembly orchestration
```

The Go builder assembles an application-specific vegetable. Each vegetable
contains the platform launchers, OS/architecture-specific PAL and runtime
components, and the target application's `brain.wasm` in one shared compressed
pool. The Windows host reads the pool through the `MHBTTAIL` trailer; Unix
launchers extract and run the matching Brot component.

The production host (`Program.cs`) enters the runtime slice with the embedded
application WASM module and forwards application arguments to the guest. For
standalone WASM execution (`-r` and `-t`), `go run . -runner`
assembles a separate payload-free runner (`Runner.cs`) containing only the
Windows PAL and `zwasm` runtime slices, which accepts `<module.wasm> [args...]`.

## Build and run

From the repository root, provide an application directory as the target:

```text
go run . demo-go
release/dist/demo-go.exe
```

The target must be an application under the repository root. On a fresh
checkout, initialize git submodules first (`git submodule update --init`, which
populates `mohabbat/regast`, `u-root`, and `release/dist`). By default the
builder writes `release/dist/<target>.exe`; `-o <path>` selects another output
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
  - `go.mod`: `// mohabbat:web_default_mounts=zig,go,rust,python,node`
  - `Cargo.toml`: `web_default_mounts = ["zig", "go", "rust", "python", "node"]`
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
both the payload-free Mohabbat-Next runner (`wasm-mohabbat`) and the Node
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
