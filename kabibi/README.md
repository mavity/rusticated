# Kabibi

Kabibi is a portable terminal shell, dual-pane file manager, syntax-highlighted editor, and AI assistant written in Go. It runs natively on desktop OSes and as a single-file Mohabbat vegetable across Windows, Linux, macOS, Android, web browsers, and VS Code.

## Architecture

- **Composite TUI (`ui/app`, `ui/widgets`, `ui/dialog`, `ui/terminal`):** Native `ui.Host` + `terminal.CellBuf` diff renderer with bottom-gravity scrollback ejection, recursive `Grid`/`Frame` modal dialogs, and a stateful `charmbracelet/x/vt` terminal backend.
- **Shell (`ui/shell`, `piped.go`):** Persistent `mvdan.cc/sh/v3` interpreter with a three-way pre-execution classifier (shell / incomplete / AI), embedded reentrant `u-root` coreutils, pure-Go Git (`gitcore`), syntax-aware completions, background command ejection, and headless piped mode.
- **File Manager & Editor (`ui/filemanager`, `ui/editor`):** `Ctrl+O` dual-pane browser with progress/collision dialogs, instant search, and a `chroma/v2`-highlighted text editor.
- **AI & Tools (`ui/shell/ai_*.go`, `tools/`):** Direct 5-tool agent surface (`run`, `run_read`, `run_send`, `file_read`, `file_write`), semantic file search (`search` / `ai find-files`), hashlines, TFLite OCR, `/model` / `ai setup` over `ai.TerminalSession`, and CDP browser automation (`web` / `cdp`).

## Native Build & Test

```text
go -C kabibi run .
go -C kabibi test -v ./...
go run . -t kabibi
```

## Command-Line Usage

Verified against `kabibi/main.go`:

- `kabibi --help` / `kabibi help` — print CLI help.
- `kabibi -c "command"` / `--command "command"` — execute a command or AI prompt in batch mode and exit.
- `kabibi -p "prompt"` / `--prompt "prompt"` — execute a one-shot prompt and exit.
- `kabibi --edit <file>` / `kabibi edit <file>` — open a file in the editor, save on exit, and close Kabibi.
- `kabibi --mount <spec>` — mount a toolchain, archive, URL, or Git repo (WASM vegetable only, repeatable).
- `kabibi --disable-ai` — disable Kabibi AI behavior in this shell process.
- `kabibi --vscode-tool-server` — run the VS Code terminal-tool protocol over stdio.
- `kabibi -v` / `--verbose` — verbose diagnostics (prompts and tool I/O; `find-files` progress goes to stderr).
- `kabibi --version` — print the Kabibi version.
- A single positional file path runs as a shell script; other positional words are joined with spaces and sent directly to AI as a one-shot prompt.
- With no command-line input, Kabibi starts its TUI when stdin is a terminal, or headless piped mode when stdin is redirected.

## Documentation

- [Shell Widget & Session](ui/shell/README.md) — split between `Shell` widget and `ExecutionSession`, concurrency, and PTY strategy.
- [Browser Terminal](browser/README.md) — `KabibiBrowser.mount`, directory mounting (`/mount`), and browser tests.
- [VS Code Extension](vscode/README.md) — terminal profile, Copilot tools, settings, and packaging.
- [Composite TUI & Bottom Gravity](docs/ui.md) — unified `CellBuf`, bottom-gravity equations, slack-gap state machine, and blue-panel visibility.
- [Shared Widgets & Modal Dialogs](docs/widgets.md) — `TextInput`, `Checkbox`, `ButtonRow`, `ProgressBar`, recursive `Grid`/`Frame`, and in-place progress collision handling.
- [`CellBuf` & Terminal Backend](docs/cellbuf.md) — `FromANSI`/`ToANSI`, soft-wrap rules, stateful `Terminal`, LNM, concurrency, and command framing.
- [File Manager & Editor](docs/filemanager.md) — dual-pane key bindings, footer formatting, Kitty/macOS `Option` handling, and editor bindings.
- [Git Repository Navigator & Snapshots](docs/git-navigator.md) — `.git` gateway badge, adaptive split commit tree, read-only `gitTreeFS` snapshots, and `usermount` integration.
- [Shell Classifier, Ejection & Completions](docs/shell.md) — pre-execution classifier, piped mode, `Subshell()` command ejection, and syntax-aware completion.
- [Embedded `u-root` Reentrancy](docs/uroot.md) — `core.IO` contract, 7 reentrancy rules, platform matrix, and package naming exceptions.
- [In-Process Git](docs/git.md) — pre-routed `adrianliechti/go-git` middleware, volume-rooted `osFS`, global flags, shell rewriters, and auth/SSH transport.
- [Built-in `sed`, `grep` & `rg`](docs/builtins.md) — shared byte-preserving `regast` sentinel/dialect engine and compatibility contract.
- [AI Agent Tools & File Search](docs/agent-tools.md) — 5-tool surface, `search`/`ai find-files`, binary embedding cache, and 4:1 interactive progress scheduler.
- [CDP Browser Automation](docs/cdp-browser.md) — detached Chrome/Edge management, `DevToolsActivePort`, tab registry, and AX/network delta transactions.
- [AI Model Onboarding](docs/onboarding.md) — `/model` menu, searchable picker, download consent, and custom endpoints.
- [Self-Update & In-Process Reload](docs/self-update.md) — update checks against `kabi.bi/kabibi.html`, `--update`/`--force-update`, atomic replacement, and parked-state live reload (planned).
- [HTML Hosting & WebGL2 Display](docs/web-host.md) — mount contract, naked WebGL2 thick-glass optics, dual pendulum light rig, ray-paraboloid math, and DoF blur.
- [VS Code Extension Contract](docs/vscode.md) — API target, AI-disabled shell mode, Desktop vs. Web host matrix, and job-registry invariants.
