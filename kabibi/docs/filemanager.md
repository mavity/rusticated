# File Manager & Built-in Editor

Kabibi's dual-pane file manager (`kabibi/ui/filemanager/`) and syntax-highlighted editor (`kabibi/ui/editor/`) render through the native `ui.Host` / `CellBuf` pipeline.

## 1. Dual-Pane File Manager

Toggle visibility with `Ctrl+O`. Because single printable characters go straight to the shell prompt, panel actions use function keys, `Insert`, and modified keys:

- **Operations:** `F2` rename, `F4` edit, `F5` copy, `F6` move, `F7` mkdir, `F8` delete. Copy/move default to the opposite pane's directory and operate on marked items (or the highlighted item if none are marked). Guards block `..` and copy-into-own-subtree; cross-volume moves fall back to copy + delete.
- **Navigation & selection:** Arrows, `PgUp`/`PgDn`, `Home`/`End`, `Tab` (switch panes), `Insert` (toggle mark and advance), `+`/`-` (select/deselect by glob mask). `Enter` opens directories, executes executable files, or opens other files in the editor.
- **Prompt insertion:** `Ctrl+Enter` inserts the selected filename at the shell prompt cursor; `Ctrl+Shift+Enter` inserts its absolute path; `Ctrl+[` and `Ctrl+]` insert the left and right pane directory paths.
- **Instant search (`Alt` + type):** Prefix match first, then start-anchored subsequence. `Left`/`Right` edit the query; `Up`/`Down` close search and navigate; clearing the query restores original selection; `Esc` closes search; `Enter` closes and activates the match.
- **Footer layout:** Bottom border shows entry count (excluding `..`) and combined non-recursive file size (including symlinks) formatted via `platform.SystemLocale()` (fallback commas/ISO; size omitted when there are no files; hidden during instant search). Selected-item line left-aligns name (showing actual parent name for `..`) and right-aligns attributes/timestamp/size (dropping whole chunks in order: attributes, time, size when narrow; muted punctuation, cyan size digits).
- **Git Repository Navigator & Snapshots:** `.git` entries show muted branch badges computed asynchronously; pressing `Enter` on `.git` opens the adaptive split commit-graph navigator and read-only commit snapshot browser inside the pane (`cd .git` in the shell still visits the real `.git/` directory). Inside any Git repository (including linked worktrees and submodules), directory mode also displays the same async `✚`/`◈`/`⇄` change markers for files, directories, and submodules. In snapshot mode, `F2`/`F6`/`F7`/`F8` are disabled. See [git-navigator.md](git-navigator.md).

### Keyboard Protocol & macOS `Option` Handling

Kabibi enables and restores Kitty keyboard reporting (`KittyDisambiguateEscapeCodes`, `KittyReportAllKeysAsEscapeCodes`, `KittyReportAssociatedKeys`, and `KittyReportAlternateKeys`).

- Both `BeginSearch` and `HandleSearchEvent` prioritize `ev.Code` (falling back to `ev.BaseCode` when `ev.Code` holds a non-ASCII composed character from `Option`) over `ev.Text` when `ev.Mod.Contains(input.ModAlt)`.
- Navigation/editing keys in search (`Backspace`, `Left`, `Right`) match by `ev.Code` rather than bare `ev.String()` so holding `Alt`/`Option` does not fail with `"alt+backspace"` and prematurely close search.
- Browser xterm instances configure `macOptionIsMeta: true`. Non-Kitty macOS terminals may require configuring `Option` as Meta/Esc.

## 2. Built-in Text Editor (`kabibi/ui/editor/`)

- **Highlighting:** `chroma/v2` whole-buffer tokenization, cached (skipped for buffers > 400 KB).
- **Clipboard:** `atotto/clipboard` with an in-app register fallback.
- **Key bindings:** `F2` or `Ctrl+S` save, `Esc` quit (prompts if unsaved), `Ctrl+C`/`X`/`V` copy/cut/paste, `Ctrl+A` select all, `Arrows` move, `Shift+Arrows` extend selection, `Ctrl+Left`/`Right` word move, `Home`/`End`, `Ctrl+Home`/`End`, `PgUp`/`PgDn`.
- **Read-only mode:** Supports a read-only mode (`[RO]` status indicator, blocking edits and saves) used when inspecting Git commit snapshots (`F4`).
- **Note:** Wide runes are treated as one cell for editor cursor math.
