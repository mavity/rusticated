# Built-in Editor (`kabibi/ui/editor/`)

Kabibi's full-screen text, hex, and diff editor renders through the native `ui.Host` / `CellBuf` pipeline. It is launched from the file manager (`F4` or `Enter` on non-executable files), from Git commit snapshots (`Enter` / `F4`), or directly from the CLI.

---

## 1. Screen Layout & Chrome

The editor occupies the full terminal rectangle and consists of three vertical regions:

1. **Title bar (row `0`)** — gold background (`#FFD700`) with dark navy text (`#000080`):
   - **Left:** display path (or `[untitled]`), suffixed with ` *` when the buffer has unsaved changes.
   - **Right badges** (omitted if width is too narrow):
     - ` RO ` (white on `#B91C1C`) whenever the current mode is read-only.
     - Non-UTF-8 encoding short name (white on `#B91C1C`, e.g. ` WIN-1252 `, ` UTF-16LE `).
     - Active Chroma syntax language name (in Text mode).
2. **Editor area (rows `1 .. H-2`)** — deep navy canvas (`#000078`) with:
   - **Line-number gutter** (`#00004E` background, `#94A3B8` numbers, `#FFD700` for the current line) in Text mode, or **8-digit hex address column** (`%08X: `) in Hex mode.
   - **Syntax-highlighted text** via `chroma/v2` whole-buffer tokenization (cached, skipped for buffers > 400 KB) with 24-bit RGB foreground colors.
   - **Grapheme-cluster cursor math** so combining marks and wide runes snap cleanly to grapheme boundaries.
   - **Word wrap (`Alt+Z`, on by default):** toggles line wrapping on/off in Text mode and in both Unified and Side-by-Side Diff modes. When enabled, horizontal scrolling resets to column 0, long lines wrap at the viewport width without splitting multi-column grapheme clusters, and continuation rows leave the line-number gutter blank while keeping left/right sides aligned in Side-by-Side mode.
   - **Right-edge scrollbar** column and **clipboard** integration via `atotto/clipboard` with an in-app register fallback.
3. **Status bar (row `H-1`)** — 1-row footer that adapts its color and content to the active state:
   - **Left:** cursor coordinates formatted with locale-aware grouping as `line:col - charOff[byteOff]`, followed by instant-search input or transient status messages.
   - **Right:** encoding short name (bold gold `#FFD700` when non-UTF-8), buffer size (`<bytes>B/<chars>c`), and syntax language (dropped first on narrow terminals).
   - **Background color semantics:**
     - `#3A3A3A` (neutral dark gray): normal editing/viewing without Git diff data.
     - `#8B1A1A` (firebrick red, bold white text): read-only unlock prompt.
     - `#1B4332` (deep teal-green): Git diff is available for the current file (diff view off).
     - `#14532D` (active green-teal): Git diff view is active.

---

## 2. Read-Only & Editable Modes

Files open in **editable** mode by default when opened from the working filesystem, and in **read-only** mode when:
- Opened from a read-only source (such as a Git commit snapshot in `GitSnapshotMode`),
- Detected as a binary file on load,
- Switched into Hex mode (which always starts read-only to prevent accidental byte corruption), or
- Explicitly constructed via `NewReadOnlyEditor` / `NewReadOnlyContentEditor`.

### Unlocking Read-Only Mode (Red Status-Bar Prompt)

When the user attempts any mutating action while read-only, the edit is blocked and the bottom status bar turns **firebrick red (`#8B1A1A`)** with a right-aligned inline prompt:

- Text mode: `File is read-only — type 'edit' + Enter to unlock: `
- Binary / Hex mode: `Binary file is read-only — type 'edit' + Enter to unlock: `

The terminal cursor moves directly into the red status bar:
- Typing **`edit`** and pressing **`Enter`** unlocks both text and hex editing (`readOnly = false`, `hexReadOnly = false`) and clears the prompt.
- Pressing **`Esc`** (or `Enter` with any other text) cancels the prompt and remains read-only.

### Closing & Unsaved Changes

Closing (`Esc`, `F10`, `Ctrl+W`, `Ctrl+Q`, or `Alt+X`) exits immediately when clean. When dirty:
- If `SaveOnExit` is set, the buffer is saved automatically before closing.
- Otherwise, an **Unsaved Changes** modal opens with `Save` (`y` / `F2`), `Discard` (`n`), and `Cancel` (`c` / `Esc`).

---

## 3. Hex Mode (`F4` / `Ctrl+H`)

Pressing `F4` or `Ctrl+H` toggles between **Text** and **Hex** views, synchronizing `lines` and `rawBytes` across mode switches. Entering Hex mode always enables `hexReadOnly = true`; unlocking uses the red status-bar `edit` + `Enter` flow.

- **Adaptive row width:** chooses the widest step from `{256, 192, 128, 96, 64, 48, 32, 24, 16, 8}` bytes per row that fits the terminal width (including address column, separators, ASCII pane, and scrollbar).
- **Group separators:** subtle spacing every 4 bytes, `│` every 8 bytes, wider gap every 16 bytes, `┃` every 32 bytes, bright `┃` every 64 bytes, and bright `█` every 128 bytes.
- **Dual-column focus:** `Tab` switches focus between the **Hex** pane (nibble-level editing of `0-9`, `A-F`) and the **ASCII** pane (printable byte entry). The corresponding byte in the opposite pane is highlighted (`#38BDF8`).
- **Selection & clipboard:** `Shift+Arrows` / `Home` / `End` / `PgUp` / `PgDn` and `Ctrl+A` select byte ranges. `Ctrl+C` copies space-separated uppercase hex (`DE AD BE EF`) when focused on Hex, or raw text when focused on ASCII.
- **Diff exclusion:** Diff mode is not available in Hex mode; binary diffs are outside the editor's diff scope.

---

## 4. Search, Instant Search, and Find & Replace

### Find & Replace Modal (`F7` / `Ctrl+F`, `Shift+F7` / `Ctrl+R`)
- Opens a centered modal pre-populated with the current single-line selection (if any) or the last query.
- Supports **Case sensitive**, **Whole word**, and **Regex** options.
- In Text mode, a **Replace** checkbox toggles the `Replace with:` field and exposes **Find**, **Replace**, and **Replace All** buttons.
- **`F3`** / **`Shift+F3`** jump to the next / previous match (wrapping around the buffer).
- In Hex mode, queries prefixed with `0x` (e.g. `0x4D5A` or `0x4D 5A`) search raw hex byte sequences; all other queries search literal byte strings.

### Instant Search
- Pressing `F7` / `Ctrl+F` while the Find modal is already open switches to incremental search right inside the status bar (`Find: <query>`). (Lonely `Alt` is intentionally left unbound so it does not conflict with macOS `Option` Unicode input or other shortcuts.)
- Each keystroke updates the match from the starting position; `Enter`, `F3`, or `Down` advances to the next match; `Shift+F3` or `Up` moves to the previous match; `Esc` cancels and restores the original cursor (or hex byte) position.
- When `F3` / `Shift+F3` scrolls a match into view, the viewport keeps a directional margin of roughly 1/4 of the screen height from the edge (clamped at the very start or end of the file).

---

## 5. Go To (`Ctrl+G`)

Pressing `Ctrl+G` opens the **Go To** modal, accepting four target formats:

| Format | Meaning | Example |
|---|---|---|
| `line` | 1-based line number (column 1) | `42` |
| `line:col` | 1-based line and grapheme column | `42:12` |
| `@char` or `c<char>` | 0-based linear character (grapheme) offset | `@1200`, `c1200` |
| `0x<hex>` or `b<byte>` | 0-based linear byte offset (encoding-aware) | `0x1A0`, `b416`, `b:0x1A0` |

In Hex mode, byte/character offsets jump directly to that byte index, while `row:col` jumps relative to the current bytes-per-row layout.

---

## 6. Encodings (`F8` / `Alt+E`)

On load, `detectEncoding` inspects BOMs and byte distributions to detect UTF-8, UTF-8 with BOM, UTF-16LE/BE (with or without BOM), ISO-2022-JP, Shift-JIS, GBK, Big5, EUC-KR, CP437, and Windows-1252, while flagging binary content (NUL bytes or >15% control bytes).

Pressing `F8` or `Alt+E` opens a filterable encoding picker supporting 35+ encodings (Unicode, Windows-125x, IBM DOS code pages, ISO-8859, KOI8-R/U, Mac OS, and CJK):
- **Reopen (`r`):** re-decodes `rawBytes` under the chosen encoding without modifying the file on disk.
- **Save As (`s`):** keeps the current text, sets the target save encoding, and marks the buffer dirty.

---

## 7. Diff Mode (`F6` / `Alt+D`)

Diff mode is an integrated view inside the Text editor rather than a separate viewer. It preserves full **Chroma** syntax highlighting on top of diff background tints, matching VS Code's visual model.

### Availability & Git Wiring
Diff mode is available whenever the editor has a Git comparison base that differs from the current buffer:
1. **Working-tree file with uncommitted changes:** the editor receives the file's `HEAD` blob as its base (`label: "HEAD"`). As the user edits the buffer, the diff recomputes lazily so additions, deletions, and intraline highlights update live.
2. **Git commit snapshot file (`GitSnapshotMode`) that changed in that commit:** the editor receives the parent commit's blob as its base (or an empty base for newly added files), labeled with the parent's short hash. For modified files (`M`), the editor opens directly in Diff mode by default (toggle back to Text with `F6`/`Alt+D`).

When a file has no Git changes (or is in Hex mode), diff mode is unavailable and the status bar remains neutral `#3A3A3A`.

### Diff Comparison Bar & Status-Bar Affordance
- **Diff comparison bar (row `1`, directly below the title bar, shown when Diff mode is active):** clearly states what is being compared against what using human-readable labels rather than Git jargon (`HEAD`, `parent`, `ours`, `theirs`):
  - Working-tree file: e.g. `main: "Fix graph join rows"  ↔  uncommitted` (or `<short-hash> "<subject>"  ↔  uncommitted` on detached HEAD).
  - Commit snapshot file: e.g. `<old-hash> "<old subject>"  ↔  <new-hash> "<new subject>"` (or `(new file)` on the left when newly added).
  - Explicit file diff (`edit a.go --diff b.go`): e.g. `b.go  ↔  a.go`.
  - In Side-by-Side layout, the left and right labels align above their respective panes separated by `│`; in Unified layout, both labels appear together across the bar.
- **Diff available (off):** the status bar shifts to **deep teal-green (`#1B4332`)** and displays a compact diff summary and toggle hint (`F6:Diff +A -D`).
- **Diff mode active:** the status bar shifts to **active green-teal (`#14532D`)** and displays `DIFF +A -D` alongside the active layout badge (`SBS` or `UNI`).
- **Toggle:** **`F6`** or **`Alt+D`** enters/exits diff mode (`F5` is intentionally avoided because browsers bind it to page refresh).
- **Shell `edit` flag:** `edit --diff <file>` opens directly in Diff mode over the current branch/commit; accepts boolean values (`--diff=true|false|on|off|1|0|yes|no` or `--diff true|false|on|off|1|0|yes|no`). Passing any other value (e.g. `edit <file> --diff <other>` or `edit <file> --diff=<other>`) diffs `<file>` against `<other>`, returning an error if `<other>` is not found.
- **Layout switch:** **`Alt+S`** toggles between **Side-by-Side** (`SBS`) and **Unified** (`UNI`). Wide terminals default to Side-by-Side; narrow terminals default to Unified.
- **Hunk navigation:** **`Alt+Down`** / **`Alt+Up`** (and **`Alt+N`** / **`Alt+P`**) jump to the next / previous change hunk.

### Syntax + Diff Layering
Both the base file and the current buffer are tokenized independently with Chroma so multi-line comments, strings, and indentation stay accurate. Diff cues are applied strictly to the cell background and gutter underneath Chroma's foreground syntax colors:

| Line / Span Type | Background | Gutter Sign |
|---|---|---|
| Context (unchanged) | `#000078` (standard navy) | *(blank)* |
| Added line | `#0E3A2A` (blended dark green) | green `+` |
| Deleted line | `#3E1620` (blended dark red) | red `-` |
| Intraline added word/token | `#1A6B44` (brighter green) | — |
| Intraline deleted word/token | `#752635` (brighter red) | — |
| Side-by-side alignment filler | `#000058` (muted dark navy) | *(blank)* |

---

## 8. Keyboard Shortcuts Summary (`F1`)

| Shortcut | Action |
|---|---|
| `F1` | Open keyboard shortcuts help modal |
| `F2` / `Ctrl+S` | Save file |
| `Esc` / `F10` / `Ctrl+W` / `Ctrl+Q` / `Alt+X` | Close editor (prompts if dirty) |
| `F4` / `Ctrl+H` | Toggle Hex / Text mode |
| `F6` / `Alt+D` | Toggle Diff view (when Git changes are available in Text mode) |
| `Alt+S` | Toggle Side-by-Side / Unified layout (in Diff mode) |
| `Alt+Down` / `Alt+Up` (`Alt+N` / `Alt+P`) | Jump to next / previous diff hunk (in Diff mode) |
| `F7` / `Ctrl+F` | Find modal (press again inside modal for instant search) |
| `Shift+F7` / `Ctrl+R` | Find & Replace modal |
| `F3` / `Shift+F3` | Find next / previous match (scrolls with ~1/4 screen directional margin) |
| `Ctrl+G` | Go To (`line`, `line:col`, `@char`, `0xhex`, `b<byte>`) |
| `F8` / `Alt+E` | Encoding picker (Reopen / Save As) |
| `Alt+Z` | Toggle word wrap |
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` / `Ctrl+A` | Copy / Cut / Paste / Select all |
| `Tab` (Hex mode) | Switch focus between Hex and ASCII columns |
