<!--
function __README__() { /*
-->
# Mohabbat

मोहब्बत &mdash; love.

Mohabbat is a platform for building a single binary and running it everywhere: Windows, Linux, macOS, Android, or in browser.

We call such binaries **🍆vegetables** and Mohabbat comes with Rust and Go build support.


## Terminology

- **🍆vegetable** — a polyglot file produced by Mohabbat.
- **Mohabbat** — the platform itself.
- **rusticated** — a narrow set of low-level platform APIs akin to syscalls.
- **brot** — a small loader that unpacks the WASM runtime and the payload.
- **PAL** — Platform Abstraction Layer, a minimal OS/CPU-specific layer exposing exact same Rusticated APIs to the runtime above.
- **washmhost** — a WASM runtime (formerly Wazero, now ZWASM), exposing the rusticated ABI to a guest WASM module, and running it.
- **brain** — WASM module compressed and embedded in a 🍆vegetable.

## What it is and how it works

Mohabbat platform is implemented in Zig code, supporting Rust and Go guests.

At launch time a vegetable is at the same time:
- Windows EXE,
- Unix shell script,
- HTML file.

Depends on what it is running as, that bootstrap code extracts and decompresses PAL, washmhost and the brain, then sets them in motion.

Bootstrapping in HTML is an odd case: WASM runtime is already present, but the rusticated ABIs need to be laid on top of JavaScript and DOM APIs (which Mohabbat successfully does).

That custom set of low-level APIs (rusticated platform) can be loosely considered analogous to WASI but asynchronous and richer. Unlike WASI, for rusticated the sandboxing is explicitly **not** a goal in itself.

# Building and running

Build and run projects from the repository root with the Go builder (`go run . -h` for all flags):

```bash
go run . [flags] <target>                      # Build a vegetable (default: release/dist/<target>.exe)
go run . -r [flags] <target> [guest args...]   # Build and run a target (or .wasm file)
go run . <target> -r [guest args...]           # Build and run a target (post-positional form)
go run . -t [filters...] [flags]               # Run the unified test launcher
go run . --runner [-o <out.exe>]               # Build the payload-free Windows WASM runner
go run ./release                               # Rebuild all vegetables into release/dist/
```

<<<<<<< HEAD
This dumps a built 🍆vegetable into the **dist** directory.

```bash
go run ./release
```

This rebuilds all the 🍆vegetables into the **dist** directory.

Those are 3-20Mb in size.

=======
>>>>>>> 88cfd308 (Docs and iourgin changes.)
## Node.js fallback

Every 🍆vegetable also contains a fallback to run on less supported platforms — if Node.js ≥ 18 is found, it is used as a host to run WASM, and Rusticated ABI is then implemented in JavaScript against node APIs.

The fallback activates **automatically** when no native brot matches the current OS/CPU. It can also be **forced** on any platform with the parameter:

```bash
./demo-go.sh --platform node
```

And you can override the auto-detected platform by providing the `--platform` argument to any vegetable. This is useful for exploiting emulation environments (like running `x64` binaries on `ARM64` host or vice-versa):

```bash
./demo-go.sh --platform linux-amd64
```


# Washmhost runtime and PAL

The beauty of single rusticated ABI means that the a 🍆vegetable only need to embed 2 instances of Washmhost: for ARM64 and AMD64.

The exact same ARM64 Washmhost runtime runs on Linux, Android, MacOS and Windows/ARM. Each OS/CPU combination does require an own PAL, Platform Abstraction Layer.

# Rusticated

## Overlapped/async architecture

The rusticated ABI exposes every long-running I/O operation in a fashion similar to Windows OVERLAPPED: the caller hands a small structure over to the host and expects to be called later with completion bits set in that structure.

Whenever the guest exhausts its things to do, it completely returns from the entry point and leaves to the host to re-enter later. There is no guest code on the stack during those waits.

## Rusticated Go

In order for Go code to run on rusticated WASM ABI, the standard library needs to be adjusted on top of that rusticated WASM ABI.

This is what rusticated-go does. Go allows 'overlaying' or swapping system libraries with custom implementations. Our **rusticated-go** was carefully designed to fit with **Go 1.27.1** and makes normal unmodified Go code to run inside that WASM with no changes at all.

The beauty of Go on rusticated is that its *green threads* (goroutines) are a perfect fit to the rusticated WASM async model. That means while one goroutine is waiting for a file or network read, another goroutine can run and do something else. This is a very important feature of Go that makes WASM hosting very efficient and viable.

### Example projects

[demo-go](demo-go) — a simple Go project that runs on rusticated, demonstrating file I/O, network and timeouts showing cancelling io tasks.

[demo-go/trivial](demo-go/trivial) — a very trivial Go project that's barely hello world.

[kabibi](kabibi) — a flagship project that fuses Bash shell (mvdan.cc/sh) file manager and AI chat bot. It the best illustration for Mohabbat rusticated platform.

## Rusticated Rust sysroot

For Rust to have the same freedom as Go on rusticated, sacrifices had to be made.

Unlike Go, many of Rust's system APIs are synchronous and blocking. The language supports async/await, but it's still not the default for I/O APIs.

Rust may eventually convert to a fully async model, but that may take years. Our rusticated sysroot jumps the gun now, rewriting system libraries in a way that completely removes blocking APIs and replaces them with asynchronous ones. It's much more drastic than what Compio does: normal file I/O and stdio are completely absent on rusticated and replaced with async.

### Example projects

- [demo](demo/src/main.rs) — async file I/O, terminal I/O, timeouts, and concurrent cancellation (`--help` for details).
- [demo/loch](demo/loch/README.md) — async `ratatui` TUI with raw TTY mode and resize streams.
- [kabibi-rust](kabibi-rust/README.md) — experimental Rust port of Kabibi on the async sysroot.

## Modules & Projects

- [mohabbat](mohabbat/README.md) — platform architecture, PALs, `zwasm` runtime, builder, HTML polyglots, mounts, `kwemu`, and test launcher.
- [kabibi](kabibi/README.md) — flagship shell, dual-pane file manager, editor, AI agent tools, browser host, and VS Code extension.
- [ai](ai/README.md) — Go LiteRT-LM / WebGPU / cloud inference, `ai.Session`, context compaction, auth, and asset management.
- [dload](dload/README.md) — out-of-process Zig + Go dynamic library satellite over `stdin`/`stdout` pipes.
- [demo-go](demo-go/main.go) — Go showcases ([trivial](demo-go/trivial/main.go), [curl](demo-go/curl/main.go), [server](demo-go/server/main.go); pass `--help` for details).
- [pope](pope/README.md) — standalone CLI AI harness demo.
- [ocr4](ocr4/README.md) — two-phase CRAFT + EasyOCR + Gemma 4 OCR pipeline.

# Online presence

[@Was.hm](https://bsky.app/profile/was.hm) is Rusticated Mohabbat Kabibi prophet on BLueSky, especially look for the [v9.0 announcement](https://bsky.app/profile/was.hm/post/3n4nutdym6k2a) and its [QTs describing hot new features](https://bsky.app/profile/was.hm/post/3n4nutdym6k2a/quotes)

[🐚︎ Kabi.bi](https://kabi.bi/) is a web version of the Kabibi shell, try it out online, and /download to get a local copy.

<!--
*/ }
-->

