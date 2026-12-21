# Kabibi Shell for VS Code

Kabibi provides an interactive shell in VS Code's integrated terminal and
separate terminal tools for Copilot Agent mode. The extension does not attach
Copilot to a visible Kabibi, CMD, or Bash terminal.

## Features

- Open **🐚︎ Kabibi** from the terminal profile picker or with
  **🐚︎ Kabibi: Open Shell**. Running terminal tabs use the short label
  **🐚︎ Kb**.
- Use `kabibi_run` to run a command in a fresh shell execution session.
- Use `kabibi_run_read` and `kabibi_run_send` only with a job ID returned by `kabibi_run`.
- Read and write the browser workspace at `/workspace`; Desktop and remote
  Node hosts use the workspace's actual filesystem paths.
- Run ARM64 Linux ELF binaries via the embedded `kwemu` emulator on both Web
  and Desktop hosts (always enabled, no extra download required).
- Opt in to read-only toolchain and archive mounts via VS Code settings
  (`kabibi.toolchains`, `kabibi.toolchainBaseUrl`, `kabibi.mounts`).

## Settings

| Setting | Default | Scope | Description |
| --- | --- | --- | --- |
| `kabibi.toolchains` | `[]` | Web (`vscode.dev`) | Opt-in ARM64 toolchains (`zig`, `go`, `rust`, `python`, `node`, `crt-musl`) mounted in the background and shared across terminals and Copilot tools. |
| `kabibi.toolchainBaseUrl` | `https://assets.kabi.bi/` | Web & Desktop | Base URL for downloading opt-in toolchain ZIP archives. |
| `kabibi.mounts` | `[]` | Desktop / Remote Node | Opt-in read-only mounts (toolchain names or `/mount/path:source` specs) loaded before shell boot and shared across terminals and Copilot tools. |

Normally completed `kabibi_run` calls discard their shell session. A command that
outlives its foreground timeout is ejected into a managed background job; its
ID remains valid until it exits, is terminated, or the extension's idle lease
expires.

Kabibi's own AI assistant and AI fallback are disabled in extension-launched
shells. This does not disable Copilot's separate Kabibi tools.

## Requirements

- Visual Studio Code 1.99 or newer.
- Copilot Chat in Agent mode to use the contributed language model tools.
- Workspace Trust for shell execution. Kabibi does not run in untrusted
  workspaces because shell commands can modify files and start processes.

Browser-only VS Code hosts use Kabibi's browser washmhost and virtual
filesystem. Desktop and remote Node extension hosts instantiate Node washmhost
directly in the extension-host process and use real workspace paths. The
Rusticated `process_spawn` ABI remains responsible for guest-requested command
processes. The available native PTY addon depends on host platform and
architecture.

## Development and packaging

Run the extension's Node tests with `npm test`. Runtime assets, native PTY
addons, and the 128px Marketplace PNG generated from the repository's
`kabibi.svg` are staged by the repository release builder before `vsce package`
is run. Manual acceptance fixtures and screenshots are excluded from the VSIX.

From the repository root, rebuild the vegetable and launch a separate VS Code
instance with the source extension:

```powershell
$repo = (Get-Location).Path
<<<<<<< HEAD
go run . kabibi -o dist\kabibi.bat
=======
go run . -o release\dist\kabibi.html kabibi
>>>>>>> 88cfd308 (Docs and iourgin changes.)
$userData = Join-Path $repo 'target\vscode-ext\user'
$extensions = Join-Path $repo 'target\vscode-ext\extensions'
$extension = Join-Path $repo 'kabibi\vscode'
code "--user-data-dir=$userData" "--extensions-dir=$extensions" "--extensionDevelopmentPath=$extension" "$repo"
```

<<<<<<< HEAD
The extension detects the repository's `../../dist/kabibi.bat` at
=======
The extension detects the repository's `../../release/dist/kabibi.html` at
>>>>>>> 88cfd308 (Docs and iourgin changes.)
startup and uses it instead of the staged vegetable. Pass an absolute
`--extensionDevelopmentPath`; the isolated extensions directory is intentionally
not where the source extension is installed. Installed extensions continue to
use their packaged `kabibi.html`.

See the repository's [VS Code extension contract](../docs/vscode.md)
for the host matrix and product boundary details.
