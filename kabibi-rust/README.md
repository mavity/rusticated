# `kabibi-rust`

Async Rust port of Kabibi targeting the custom async Rusticated sysroot (`rusticated-rust`), rendered with the unified `ui::Host` + `ui::CellBuf` engine (no `ratatui`, no alternate screen), and backed by Mohabbat Hourglass's in-engine Zig Bash frontend (`/bin/sh`) over strictly asynchronous `VirtualPipe` IPC.

## Mandated Constraints

- **Strictly asynchronous I/O:** No blocking `Read`/`Write`, no `block_on`, no busy-polling loops, no synchronous thread sleep, no Tokio, and no `reedline`.
- **Entry & TTY loop (`src/main.rs`):** `fn main()` spawns `async_main()` via `std::spawn!(async_main())`, dispatches CLI/batch/piped modes (`src/cli.rs`), manages raw mode via `RawModeGuard` (`std::tty::enable_raw_mode` / `disable_raw_mode`), and races `size().next()`, `stdin().read(...)`, and live `/bin/sh` output (`src/shell.rs`) with `std::rt::select`.
- **Rendering (`src/ui/`):** Unified `ui::Host` + `ui::CellBuf` bottom-gravity compositor (monotonic scrollback ejection, gap-first gravity, relative-cursor span diff) driving inline shell, dual-pane file panels, AI chat sidebar, `F5`–`F8` modals, and the `F4` editor with zero alternate-screen switching.

## CLI Usage

- `kabibi-rust --version` / `-V` — print version and exit.
- `kabibi-rust --help` / `-h` — print CLI usage and exit.
- `kabibi-rust -c <CMD>` / `--command <CMD>` — execute `<CMD>` via Hourglass `/bin/sh -c` and exit with its status.
- `kabibi-rust --edit <FILE>` — open `<FILE>` directly in the built-in async editor and exit on close.
- `kabibi-rust --disable-ai` — disable AI chat panel toggling.
- `kabibi-rust -v` / `--verbose` — write CLI diagnostics to stderr.
- Piped stdin (non-TTY) runs asynchronously through `/bin/sh` in headless mode.

## TUI Keybindings

- `Ctrl+O` — toggle dual-pane file manager overlay to view full scrollback plume.
- `Tab` / double-`Tab` — switch active file pane / toggle AI sidebar.
- `F4` — open selected file in built-in async editor (`^S` save, `^F` find, `^G` next, `^Q`/`Esc` quit with unsaved prompt).
- `F5` / `F6` / `F7` / `F8` — async copy, move/rename, mkdir, delete with modal dialogs (`src/file_ops.rs`).
- `Left`/`Right`, `Home`/`End`/`Ctrl+A`/`Ctrl+E`, `Ctrl+U`/`Ctrl+K`, `Delete` — prompt cursor editing.
- `Ctrl+P`/`Ctrl+N` (or `Up`/`Down` when panels hidden) — command history.
- `PgUp`/`PgDn` — scroll command output plume.
- `Ctrl+C` — interrupt running command (live cancellation), clear non-empty prompt, or quit when idle; `Ctrl+Q` quits immediately.

## Build & E2E Smoke Test

```text
go run . kabibi-rust
go run . -t kabibi-rust
```
