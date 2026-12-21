# VS Code Extension Contract

For user setup, settings, and local development launch commands, see [vscode/README.md](../vscode/README.md).

## 1. API Target & Product Boundary

- **Target:** Stable VS Code `^1.99.0` public APIs only (no proposed/private chat APIs, no Copilot session IDs).
- **Separated concerns:**
  - **Visible Kabibi terminal (`kabibi_terminalProfile`, `🐚︎ Kabibi` / `🐚︎ Kb` tabs):** Backed by `vscode.Pseudoterminal` and `washmhost`. VS Code owns terminal rendering (never bundling xterm.js or WebGL2 in a webview). Each visible terminal is an independent persistent shell retaining normal shell behavior and `Ctrl+O` panels.
  - **Copilot Agent tools (`kabibi_run`, `kabibi_run_read`, `kabibi_run_send` in `kabibi/vscode/package.json`):** Aligned with `kabibi/ui/shell/tools_exec.go`. Each `kabibi_run` starts a fresh, independent shell session discarded on normal completion. Copilot never attaches to a visible terminal.
  - **Ejected jobs & unique ID registry:** A `kabibi_run` exceeding its foreground timeout is ejected into a managed background job. Because local job IDs are scoped per `ExecutionSession`, the extension maps each execution to a globally unique tool-visible integer `id` for `kabibi_run_read` and `kabibi_run_send` until exit, termination, or idle-lease expiry.
- **Kabibi AI disabled:** Every extension-launched shell (visible terminals and Copilot tool sessions) starts with `--disable-ai` — no AI parse-error fallback, no `ai` middleware, no AI slash commands (`/model`).

## 2. Host Matrix & Filesystem Semantics

| Host | Runtime | Filesystem | Toolchains & Mounts |
| --- | --- | --- | --- |
| **Desktop / Remote Node** | Node `washmhost` directly in the extension-host process (no child-process wrapper or env-var protocols) | Real OS filesystem and workspace paths directly (no projected workspace mapping or symlink mount) | Embedded `kwemu.wasm` always enabled; opt-in `kabibi.mounts` (`[]`) loaded before boot and shared across terminals and tools |
| **Web (`vscode.dev`)** | Browser `washmhost` + VFS adapter (`vfs.js`) | Sandboxed virtual workspace at `/workspace` | Embedded `kwemu.wasm` always enabled; opt-in `kabibi.toolchains` (`[]`) mounted in background from `kabibi.toolchainBaseUrl` (`https://assets.kabi.bi/`) |

- **Workspace Trust:** `capabilities.untrustedWorkspaces.supported` is `false`. Kabibi does not execute in untrusted workspaces.
- **Source-checkout dev loading:** `extension.js` detects `../../release/dist/kabibi.html` at startup (fallback `kabibi.sh`, `kabibi.exe`, `kabibi.wasm`) and uses it instead of the packaged vegetable.

## 3. Cancellation, Errors & Packaging

- **Cancellation & timeouts:** `extension.js` honours the tool `CancellationToken` (`isCancellationRequested`, `onCancellationRequested`). A foreground timeout ejects the command into the background job registry instead of killing it and returns its tool-visible `id`.
- **Tool server:** Copilot tools talk to a `kabibi --disable-ai --vscode-tool-server` process (`kabibi/ui/shell/vscode_tool_server.go`), which owns the ejected-job registry and its idle lease.
- **Packaging (`kabibi/vscode/`):** `go run ./release` stages runtime assets, native Node PTY addons, and the 128 px Marketplace PNG rendered from `kabibi/kabibi.svg` before `vsce package`. Manual acceptance fixtures (`.manual-acceptance/`) and screenshots are excluded from the VSIX.
- **Tests:** `npm test` inside `kabibi/vscode/` (also run by `go run . -t kabibi --test-platform node`).
