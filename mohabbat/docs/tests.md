# Unified Test Launcher

Invoked via `go run . -t [filters...] [flags]` (or `go run ./release --test-all`), implemented in `mohabbat/test/`.

## 1. Domain Model: Sparse `Runner × Target` Matrix

- **Flags (from `main.go`):**
  - `--test-platform`: comma-separated or repeated (`native`, `x64-emulated`, `wasm`, `wasm-mohabbat`, `wasm-node`, `rust`, `zig`, `node`; defaults to all).
  - `--stdio-idle-timeout`: default `3m0s`.
  - `--suite-timeout`: default `30m0s`.
- **Explicit `disabled` sentinels:** Unavailable `(Runner, Target)` cells (missing toolchain, unsupported host OS/arch such as `u-root` native tests on Windows) emit a `disabled` event with the exact probe command and verbatim symptom—never silent omission.
- **Exit rules:** Exits non-zero if any runner fails or if the filter selection executes zero test cases.

## 2. Common Event Sink, Run Artifacts & Watchdog

Every adapter translates native runtime output into a single `TestEvent` stream (`Kind`: `run | output | pass | fail | skip | disabled | suite_end | infra_error`, plus `Runner`, `Target`, `Suite`, `Name`, `Duration`, `Detail`, `Time`) fanned out simultaneously to the live terminal (compact lines + final matrix summary) and `target/test-runs/<run-id>/`:

- `events.jsonl` — append-only NDJSON event stream (`mohabbat/test/events.go`).
- `summary.json` — per-runner/target counts.
- `manifest.json` — host OS/arch, filters, toolchain probes, aggregate counts.
- Per-suite stdout/stderr logs.

Every runner subprocess executes under a stdio idle watchdog (`--stdio-idle-timeout`) and suite timeout (`--suite-timeout`). On timeout, the launcher kills the process tree, emits one `infra_error` event, and preserves all partial events already flushed to `events.jsonl`.

## 3. Runner Adapters

| Runner | Target(s) | Execution & Event Source |
| --- | --- | --- |
| **Go** | `native`, `x64-emulated` | `go test -json ./...` |
| **Go** | `wasm-mohabbat`, `wasm-node` | Builds Rusticated WASM test binary (`-overlay`, dep patches, `_initialize` → `run`) and runs via `go tool test2json -p <pkg> -t <host> ... -- -test.v=test2json` |
| **Zig** | `native` (`pal`, `brot/unix`, `runtime`) | `zig test --test-runner <zig_test_runner.zig> [--test-filter <pat>]` iterating `builtin.test_functions` (avoids `std.zig.Server`) |
| **Rust** | `wasm32-rusticated-unknown-unknown` | `cargo test` against `rusticated-test` and the payload-free runner using a fresh per-run Cargo target directory; parses libtest output |
| **Node** | `native` (`mohabbat/js/node`, `mohabbat/js/browser`, `mohabbat/build/templates`, `kabibi/vscode`) | `node --test --test-reporter=tap` |

## 4. ABI Suite & Build Artifact Gates

- **WASM ABI regression suite (`mohabbat/wasm-abi-test/`):** Runs on both `wasm-mohabbat` and `wasm-node`, covering platform info, args/env, random, CWD, FDs, timestamps, directory ops, hard/soft links, chmod, errno mapping, timers, DNS, TCP/UDP loopback, TTY ioctls, child-process pipes/exit status, and userland mount round-trips (`mount_open`/`mount_read`/`mount_reply`, `EMSGSIZE`, caller cancellation, and `handle_close` unmount).
- **ABI coverage:** The 46 guest `"env"` imports exercised by the suite are listed in [abi.md](abi.md) and [mounts.md](mounts.md).
- **Build artifact gates (`mohabbat/build/build_test.go`):** MZ/PE validation, DOS stub (`<= 59` B, LF-only), `MHBTPOOL` Zstd round-trip, `MHBTTAIL`/`MHBTNODE` trailers, HTML5 RAWTEXT/prescan checks, zero-relocation PAL slices, and zero-text-relocation `zwasm` runtime slices (`<= 32 KiB` RW prefix).
