# Embedded `u-root` Reentrancy Contract

Kabibi embeds `u-root/cmds/core/*` in-process inside `mvdan.cc/sh/v3/interp` so Unix utilities run identically across Windows, Linux, macOS, and Rusticated WASM without spawning external binaries.

## 1. Package Naming & `core.IO` Contract

Each `u-root/cmds/core/<cmd>/` directory is modified minimally in-place from `package main` to `package <cmd>`, with exceptions for Go keywords and punctuation:

- `false` → `falsecmd`, `true` → `truecmd`, `init` → `initcmd`, `io` → `iocmd`
- `strings` → `stringscmd`, `time` → `timecmd`, `sync` → `synccmd`
- `switch_root` → `switchroot`, `update-rc.d` → `updatercd`

Entry point: `func Main(ctx context.Context, ioEnv core.IO, args ...string) int`.

```go
type LookupEnvFunc func(key string) (string, bool)

type IO struct {
    Stdin     io.Reader
    Stdout    io.Writer
    Stderr    io.Writer
    Dir       string
    LookupEnv LookupEnvFunc
}
```

- `ioEnv.ResolvePath(p)` resolves relative paths against `ioEnv.Dir` without mutating process CWD.
- `ioEnv.Getenv(key)` delegates to `ioEnv.LookupEnv`.

## 2. The 7 Mandatory Reentrancy & Safety Rules

1. **Zero panic guarantee:** Every `Main` opens with a `defer recover()` writing `<cmd>: internal panic: %v\n` to `ioEnv.Stderr` and returning `1`.
2. **Local `flag.FlagSet` only:** Allocate `flag.NewFlagSet("<cmd>", flag.ContinueOnError)` with `fs.SetOutput(ioEnv.Stderr)` inside `Main`. Never use `flag.CommandLine`, package-level flags, or package-level `flag.Usage`. Return `0` on `flag.ErrHelp`, `2` (or `1` per command convention) on parse errors.
3. **No unguarded global mutable caches:** Protect shared caches (e.g. `uidCache`/`gidCache` in `u-root/pkg/ls/lookup.go`) with `sync.RWMutex` or move them to per-invocation state so concurrent pipelines never race.
4. **Return-based exit control:** Replace `os.Exit(code)` with `return code`, and `log.Fatal*` with `fmt.Fprintf(ioEnv.Stderr, ...)` + `return 1`.
5. **Stream decoupling:** Use `ioEnv.Stdin`, `ioEnv.Stdout`, and `ioEnv.Stderr` exclusively (never `os.Stdin`/`Stdout`/`Stderr` or `fmt.Print*`).
6. **Virtual working directory & environment:** Never call `os.Chdir`. Resolve paths via `ioEnv.ResolvePath` and read environment via `ioEnv.Getenv`/`ioEnv.LookupEnv`.
7. **Context cancellation:** Loops, walks, `sleep` waits, `tail -f` pollers, and infinite emitters select on `ctx.Done()` and exit immediately with `130` (or non-zero status).

## 3. Target Platform Matrix & Allowed Relaxations

| Target | Implementation Mechanism |
| --- | --- |
| **Linux (native)** | Native Linux syscalls (`unix.Mount`, `unix.Reboot`, `unix.Unshare`, `unix.KexecLoad`, `ioctl`), Netlink, `/proc`, `/sys`, `/dev`. |
| **macOS (native)** | Darwin `golang.org/x/sys/unix`, `sysctl`, Mach VM (`host_statistics64`), routing sockets, IOKit via `purego`. |
| **Windows (native)** | Portable utilities plus Win32 inspection APIs (`kernel32.dll`, `iphlpapi.dll`). |
| **Rusticated (`wasip1`)** | Portable and `/proc`/`/sys` tools over `path_open`/`dir_read`/`read`/`write`; networking (`netcat`, `wget`) over `net_open`/`net_accept`; host-specific syscalls routed through the host OS. |

Where a command targets a kernel subsystem absent on the host OS (e.g. `kexec`, `insmod`, `rmmod`, `unshare`, `switch_root` on macOS/Windows, or `mount` on Windows), it fails gracefully with a clear diagnostic to `ioEnv.Stderr` and exit code `1`—never panicking or breaking compilation.

## 4. Per-Command Definition of Done

1. In-place edit in `u-root/cmds/core/<cmd>/` to `package <cmd>` + `Main(ctx, ioEnv, args...) int`.
2. Reentrancy verified (local `FlagSet`, no `os.Exit`/`log.Fatal`, `ioEnv` I/O and paths, `ctx.Done()`).
3. Compiles across Linux, macOS, Windows, and `GOOS=wasip1 GOARCH=wasm`.
4. Upstream unit tests in `u-root/cmds/core/<cmd>/*_test.go` passing.
5. Wired in `kabibi/ui/shell/uroot.go` and verified in `kabibi/ui/shell/uroot_test.go` (including double-invocation flag collision check).
