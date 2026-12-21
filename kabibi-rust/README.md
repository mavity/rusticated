# `kabibi-rust`

Experimental Rust port of Kabibi targeting the custom async Rusticated sysroot (`rusticated-rust`) with `ratatui` (`default-features = false`).

## Mandated Constraints

- **Strictly asynchronous I/O:** No blocking `Read`/`Write`, no `block_on`, no busy-polling loops, no synchronous thread sleep, no Tokio, and no `reedline`.
- **Entry & TTY loop (`src/main.rs`):** `fn main()` spawns `async_main()` via `std::spawn!(async_main())`, manages raw mode via `RawModeGuard` (`std::tty::enable_raw_mode` / `disable_raw_mode`), and races `size().next()` against `stdin().read(...)` with `std::rt::select`.
- **Rendering (`src/truant.rs`):** In-memory `ratatui::backend::Backend` (`TruantBackend`) flushed asynchronously to `std::tty::stdout`.
