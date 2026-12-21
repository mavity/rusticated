# `loch`

Async dual-panel terminal UI showcase written in Rust against the custom Rusticated sysroot (`rusticated-rust`) with `ratatui` (`default-features = false`).

## Mechanics

- **Raw TTY lifecycle:** `RawModeGuard` enables `std::tty::enable_raw_mode()` at entry and restores cooked mode on drop.
- **In-memory `ratatui` backend (`src/truant.rs`):** `TruantBackend` implements `ratatui::backend::Backend` by buffering ANSI diff frames into memory, flushed asynchronously to `std::tty::stdout` via `AsyncWrite::write`.
- **Single-threaded async event loop (`src/main.rs`):** Races terminal resize notifications (`std::tty::size().next()`) against async `stdin().read(...)` using `std::rt::select` with zero blocking calls.
