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

That custom set of low-level APIs (rusticated platform) can be loosely considered analogoous to WASI but asynchronous and richer. Unlike WASI, for rusticated the sandboxing is explicitly **not** a goal in itself.

# Building and running

Starting from v0.9 building is a Golang script:

```bash
go run ./mohabbat/build <project>
```

This dumps a built 🍆vegetable into the **release/dist**.

```bash
go run ./release
```

This rebuilds all the 🍆vegetables into the **release/dist**.

Those are 3-20Mb in size.

## Node.js fallback

Every 🍆vegetable also contains a fallback to run on an unsupported platforms — if Node.js ≥ 18 is found, it is used as a host to run WASM, and Rusticated ABI is then implemented in JavaScript against node APIs.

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

The beauty of Go on rusticated is that its *green threads* (goroutines) are perfectly fit to the rusticated WASM async model. That means while one goroutine is waiting for a file or network read, another goroutine can run and do something else. This is a very important feature of Go that makes WASM hosting very efficient and viable.

### Example projects

[demo-go](demo-go) — a simple Go project that runs on rusticated, demonstrating file I/O, network and timeouts showing cancelling io tasks.

[demo-go/trivial](demo-go/trivial) — a very trivial Go project that's barely hello world.

[kabibi](kabibi) — a flagship project that fuses Bash shell (mvdan.cc/sh) file manager and AI chat bot. It the best illustration for Mohabbat rusticated platform.

## Rusticated Rust sysroot

For Rust to have the same freedom as Go on rusticated, sacrifices have to be made.

Unlike Go, many Rust's system APIs are synchoronous and blocking. The language supports async/await, but it's still not a default for I/O APIs.

The Rust may eventually convert to fully async model, but that may take years. Our rusticated sysroot jumps the gun now, rewriting system libraries in a way that completely removes blocking APIs and replaces them with asynchronous. It's much more drastic than what Compio does: normal file I/O and stdio is completely absent on rusticated and replaced with async.

### Expample projects

That means many third-party libraries will fail to build. But the project contains a set of demos for at least few basic examples. A simple one is:

[demo](demo) — reading and writing files, reading/writing from terminal, using timeouts and concurrency to cancel io.

# Online presence

[@Was.hm](https://bsky.app/profile/was.hm) is Rusticated Mohabbat Kabibi prophet on BLueSky, especially look for the [v9.0 announcement](https://bsky.app/profile/was.hm/post/3n4nutdym6k2a) and its [QTs describing hot new features](https://bsky.app/profile/was.hm/post/3n4nutdym6k2a/quotes)

[🐚︎ Kabi.bi](https://kabi.bi/) is a web version of the Kabibi shell, try it out online, and /download to get a local copy.

<!--
*/ }
-->

