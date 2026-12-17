# Kabibi Modal Dialogs & Reusable Micro-Widget Library (`12-dialogs.md`)

## 1. Architectural Vision & Design Philosophy

Kabibi's modal dialogs follow the same core philosophy as the rest of the shell UI: **compact, keyboard-first, zero external TUI framework bloat, and rendered as ANSI text**. `terminal.CellBuf` is an internal composition and host-diff representation, not the widget output contract.

Inspired by FAR Manager's ergonomics while retaining Kabibi's modern dark-gray aesthetic (`#1A1F26` surface, `#FFD700` gold borders/highlights, `#E5E5E5` text), the dialog system is built around four principles:

1. **Start Simple, Intervene Only When Needed:**
   - Upfront operation dialogs (`Copy`, `Move / Rename`, `Mkdir`, `Delete`) ask only for the essential path parameters—no pre-emptive conflict policy matrix (`Ask / Overwrite / Skip`) cluttering the initial form.
   - When `cp`, `mv`, or `rm` runs directly from the shell prompt with complete arguments, it starts headlessly so fast commands finish inline without modal flicker. If the operation runs longer than a brief threshold (~250ms), it escalates into `ProgressDialog`; if a file collision or recoverable conflict occurs mid-operation (without `-f`/`-n`), it escalates immediately into the **active progress dialog expanded in-place** with conflict-resolution controls (`[Overwrite]`, `[Skip]`, `[Overwrite all]`, `[Skip all]`, `[Cancel]`, defaulting focus to `[Skip]`), pausing the worker until resolved and shrinking back to progress view.
2. **Self-Sufficient Without Blue Panels (Smart Shell Builtins):**
   - File operations are triggered through normal shell commands—`cp`, `mv` (conflating move and rename), `rm`, `mkdir`, and `edit`—rather than separate `/copy`, `/move`, `/rename`, `/delete`, `/remove`, `/mkdir`, or `/edit` slash commands.
   - Invoking `cp`, `mv`, `rm`, `mkdir`, or `edit` directly from the shell prompt with incomplete arguments (e.g. bare `rm`, `mkdir`, `edit`, `cp`, `mv`, or `cp <src>` / `mv <src>` missing a destination) when the blue file panels are hidden **must not** force-open the blue panels.
   - Instead, the dialog opens directly over the inline shell stack (`ShellMode = ModeStack`) with editable path inputs (resolved against the shell's current working directory), Tab path auto-completion, and Up/Down history recall of previously used paths.
   - When the blue panels *are* visible, panel selection/marks and opposite-pane directory continue to pre-fill the dialog fields for one-key (`F5`/`F6`/`F2`/`F7`/`F8`/`F4`) and bare-command workflows.
   - **Direct-Prompt Guard:** Smart TUI escalation for `cp`, `mv`, `rm`, and `mkdir` applies **only** to a single top-level simple command entered directly at the user shell prompt—never inside loops, pipelines, conditionals, subshells, multi-statement micro-scripts, nested scripts, or AI tool invocations (which run standard non-interactive `u-root` behavior). By contrast, `edit <path>` is an all-weather blocking builtin that launches the built-in editor from both the prompt and scripts, waiting until the editor closes like `nano`.
3. **Dynamic Layout Across Small and Large Screens:**
   - No hardcoded `54x10` geometry. Every dialog computes its `Measure(c ui.Constraints) ui.Size` from its child controls and current terminal constraints, growing comfortably on wide terminals (up to a sensible max width) and compacting gracefully on narrow/short viewports without clipping essential controls.
   - When a modal dialog is active while blue panels are hidden, `AppWidget` overlays the dialog onto the current viewport without permanently claiming full-screen panel mode after the dialog closes.
4. **Small, Context-Neutral Widget Library:**
   - Reusable primitives—`TextInput`, `Checkbox`, `Button` / `ButtonRow`, and `ProgressBar`—belong in the shared `kabibi/ui/widgets` package, not under `dialog`.
   - They must not depend on dialogs or assume modal focus, layout, colors, or actions. Dialogs, onboarding flows, settings, and other UI surfaces compose and configure the same widgets according to their own needs.
   - Each widget follows the existing `ui.Widget` contract where practical. Parents remain responsible for composition, focus order, and routing; focused controls handle their own editing or activation behavior.

---

## 2. Existing Kabibi Patterns & Codebase Integration Points

Research across the existing `kabibi/ui` packages establishes the following patterns to reuse and unify:

| Area | Current Implementation | What We Reuse / Change |
|---|---|---|
| **Widget Contract** (`kabibi/ui/widget.go`) | `Measure(Constraints) Size`, `Render(Rect, RenderContext) (CellBuf, CursorPos)`, `HandleEvent(input.Event) bool`. | Keep unchanged. Shared widgets and `DialogWidget` both follow this contract without depending on each other. |
| **Unified Text Input** (`kabibi/ui/widgets/text_input.go`, `kabibi/ui/shell/prompt_input.go`) | Previously `PromptInput` (wrapping, prompt prefix, syntax styling, async/speculative completion) and `TextInput` (single-line horizontal scrolling, selection, clipboard) were implemented separately. | Converge both into a single `widgets.TextInput` implementation with optional `Prompt`, `StyleInput`, async/speculative `CompletionCandidate` support, `OnSubmit`/`OnInterrupt` callbacks, and full Windows/Linux/macOS editing shortcuts. `TextInput` measures its natural wrapped height; parents control allocated height (e.g., dialog `Grid`s pin input rows to `TrackFixed{Value: 1}` so `Render` uses 1-row horizontal scrolling with `…`, while `Shell` allocates multi-row height). `shell.PromptInput` becomes a thin compatibility wrapper. |
| **Selection & Clipboard** (`kabibi/ui/editor/editor.go`) | Uses `github.com/atotto/clipboard` with an in-memory fallback string (`clip`), `Shift+Left/Right/Home/End`, `Ctrl+Left/Right` word jumps, `Ctrl+A` select all, `Ctrl+C`/`Ctrl+X`/`Ctrl+V`, plus `input.PasteEvent`. | Extract/share the single-line selection, word-motion, and clipboard fallback mechanics in `TextInput` so pasting paths or editing filenames works identically in dialogs and the editor. |
| **File Operations & Collisions** (`kabibi/ui/filemanager/fileops.go`) | `RunFileOp` emits `FileOpProgress` (throttled to 40ms) and blocks on `resume <-chan CollisionChoice` when `onCollide(dst)` fires. Supports `ColOverwrite`, `ColSkip`, `ColOverwriteAll`, `ColSkipAll`, `ColCancel`. | Keep `RunFileOp` channel protocol intact! Instead of swapping `w.dialog` to a separate `DialogChoice` and losing progress context, `AppWidget` mutates the existing `DialogProgress` into its expanded collision state and exposes `ColSkipAll` alongside `ColOverwriteAll`. |
| **Smart File-Op & Editor Builtins** (`kabibi/ui/shell/uroot.go`, `kabibi/ui/app/app_widget.go`) | `/copy`, `/move`, `/rename`, `/delete`, `/remove`, `/mkdir`, and `/edit` were previously handled in `dispatchSlashCommand` separately from shell `cp`, `mv`, `rm`, `mkdir`. | Retire those file-op slash commands (keeping UI/app slash commands such as `/panels`, `/settings`, `/model`, `/mount`, `/download`). Embed direct-prompt TUI triggers and delayed progress/collision escalation inside `cp`, `mv`, `rm`, and `mkdir`, conflate move/rename into `mv` (`MoveDialog`), and expose `edit` as a blocking shell builtin. |

---

## 3. Shared Reusable Widget Library Specification

To keep the footprint minimal and prevent dialog-specific coupling, reusable controls live in **`kabibi/ui/widgets`**. This package may depend on the core `kabibi/ui` contract and terminal/input primitives, but must not import `dialog`, `app`, `shell`, `wizard`, or feature-specific packages. Feature surfaces may import `ui/widgets` and compose the controls. The initial library is intentionally limited to **four primitives**—`TextInput`, `Checkbox`, `Button` / `ButtonRow`, and `ProgressBar`—plus, only if composition proves it useful, a small generic layout helper.

The package is not a mandate to replace every existing input or UI component at once. In particular, the shell's multiline `PromptInput` and the editor's document editing model have distinct responsibilities. Share well-isolated editing behavior where it reduces duplication, but keep migrations incremental and driven by real reuse. The dialog redesign also introduces a small, generic composition layer consisting of recursive `Grid` and `Frame` widgets; these are layout containers, not dialog implementations.

### 3.1 Caller-Configurable Styling

- Shared widgets expose compact style/options configuration rather than hard-coding the dialog palette or drawing a dialog surface. The default Kabibi theme can use `#1A1F26`, `#FFD700`, `#E5E5E5`, and `#8A95A5`; dialog containers independently own their background, border, padding, title, and spacing.
- Controls distinguish normal, focused, disabled, and (where relevant) selected/error states. A host may use its own theme while retaining the same interaction behavior.
- Focused input fields visibly differ from unfocused fields and expose the terminal cursor when appropriate. Selection and overflow indicators remain legible under configured styles.
- Buttons provide clear focused/unfocused/disabled appearances; labels and hotkeys are data, not embedded assumptions about a particular dialog.

### 3.2 `TextInput` (Unified Editable Text Input)

A single reusable text editor shared by popup dialogs (paths, filenames, search queries, settings values) and the shell command prompt. It is not intrinsically a path or shell field; prompt prefix, per-rune syntax styling, completion, history, and submit/interrupt actions are optional caller-provided callbacks.

- **State & Options:**
  - `Prompt func() string` (optional inline prompt prefix; empty in popups, dynamic path/glyph in shell)
  - `StyleInput func(value string) []terminal.Style` (optional per-rune syntax styling; nil falls back to `Styles.Text` / `Styles.Focused`)
  - `Value []rune`
  - `Cursor int` (rune index `0..len(Value)`)
  - `Anchor int` + `Selecting bool` (selection span `[min(Cursor,Anchor) : max(Cursor,Anchor))`)
  - `ScrollCol int` (horizontal scroll offset when allocated 1 row) / `ScrollRow int` (vertical scroll offset when allocated >1 row)
  - `History []string` + `HistoryIdx int` (Up/Down recall of past entries)
  - `CompleteCandidates func(ctx context.Context, req CompletionRequest) []CompletionCandidate` (pure completion function: receives immutable `CompletionRequest{Value, Cursor, Gen, Speculative}` and a cancellable `ctx`, and returns candidates without mutating widget state; legacy synchronous `Complete` adapter retained for simple callers)
  - `OnSubmit func(value string)` (`Enter`) and `OnInterrupt func()` (`Ctrl+C` when no selection is active); when nil, those keys return `false` so the parent (`dialogShell` or `Shell`) handles them
  - `AllowNewlines bool` (preserves `\n` on paste and `InsertNewline()` in shell; flattens `\r`/`\n` to spaces in single-line dialog fields)
  - `SelectAllOnCtrlA bool` (default `true` in dialogs; `false` in shell where `Ctrl+A` moves to start of line while `Cmd+A` / `Ctrl+Shift+A` select all)
- **Measuring vs. Parent-Controlled Height:**
  - `Measure(c Constraints)` computes the natural wrapped height of `<prompt><value>` (plus 1 row if a completion menu is visible), capped by optional `MaxLines` and `MaxScreenRatio` (and `c.MaxH`).
  - `TextInput` does **not** carry a single-line vs. multi-line layout mode flag. Parents own layout: dialog `Grid`s explicitly set `TrackFixed{Value: 1}` on `TextInput` rows (overriding `Grid`'s default `TrackAuto`) so popup inputs stay 1 row tall, while `Shell` grants multi-row height.
  - `Render(r Rect, ctx RenderContext)` adapts purely to `r.H`:
    - **`r.H == 1` (Horizontal Scrolling & Edge Ellipsis `…`):** computes total visual width and `curCol` via `runewidth.RuneWidth`, maintains `ScrollCol` with 1-column left/right `…` indicators (`hasLeftOverflow = ScrollCol > 0`, `hasRightOverflow = totalVisWidth - ScrollCol > W - (1 if hasLeftOverflow else 0)`), and highlights `[selStart, selEnd)` with `Styles.Selected`.
    - **`r.H > 1` (Multi-Row Wrapped Rendering):** wraps `<prompt><value>` across rows with `CharSoftWrap`, overlays `Styles.Selected` on `[selStart, selEnd)`, maintains vertical `ScrollRow`, and renders the completion menu row when active.
- **Keyboard & Clipboard Handling (Windows/Linux + macOS):**
  - Match on `ev.Code` + `ev.Mod` (not fragile modifier-string ordering, since `charmbracelet/x/input`'s `Key.Keystroke()` prints `ctrl+alt+shift+meta+super+`, e.g. `shift+super+left`).
  - **Character & Word Movement:**
    - `Left`, `Right` (character)
    - `Ctrl+Left`, `Ctrl+Right`, `Alt+Left`, `Alt+Right` (macOS `Option+Arrows`), `Alt+B`, `Alt+F` (word boundaries)
    - `Home`, `End`, `Ctrl+E`, `Super/Meta+Left`, `Super/Meta+Right` (macOS `Cmd+Arrows`); `Ctrl+A` moves to start when `SelectAllOnCtrlA == false`
  - **Selection:**
    - `Shift+Left`, `Shift+Right`, `Shift+Home`, `Shift+End`
    - `Ctrl+Shift+Left`, `Ctrl+Shift+Right`, `Alt+Shift+Left`, `Alt+Shift+Right` (word selection)
    - `Ctrl+Shift+Home`, `Ctrl+Shift+End`, `Shift+Super/Meta+Left`, `Shift+Super/Meta+Right` (line-edge selection)
    - `Super/Meta+A`, `Ctrl+Shift+A` (always select all), `Ctrl+A` (select all when `SelectAllOnCtrlA == true`)
    - Typing any character, Backspace, Delete, word/line deletion, or pasting replaces the active selection.
  - **Initial Selection Convenience:** When a `TextInput` is initialized with a default value (e.g., destination path in `Copy`/`Move` or current filename in `Rename`), its initial content is selected (`Anchor = 0, Cursor = len(Value), Selecting = true`) just like FAR Manager—so typing immediately replaces the default, while pressing `Left`/`Right`/`End` clears selection and edits in-place.
  - **Deletion:**
    - `Backspace`, `Delete` (character, or active selection)
    - `Ctrl+Backspace`, `Ctrl+H` (legacy VT `0x08`), `Ctrl+W`, `Alt+Backspace` (macOS `Option+Backspace`): delete word backward
    - `Ctrl+Delete`, `Alt+Delete`, `Alt+D`: delete word forward
    - `Ctrl+U`, `Super/Meta+Backspace` (macOS `Cmd+Backspace`): kill to start of line
    - `Ctrl+K`: kill to end of line
  - **Copy / Cut / Paste:**
    - `input.PasteEvent` (bracketed paste from terminal/browser, including terminals/browsers that intercept `Cmd+V`): inserts at cursor / replaces selection (flattening `\r`/`\n` to spaces unless `AllowNewlines` is set).
    - `Ctrl+V`, `Super/Meta+V`: reads from `clipboard.ReadAll()` (falling back to shared in-process clipboard string) and inserts.
    - `Ctrl+C` (when selection is non-empty), `Super/Meta+C`: copies selection to clipboard without cancelling the dialog or clearing the shell prompt. When no selection is active, `Ctrl+C` invokes `OnInterrupt` if set or returns `false` for the parent.
    - `Ctrl+X`, `Super/Meta+X`: cuts selection to clipboard.
  - **History & Completion:**
    - History navigation (`Up`/`Down`/`Alt+Up`/`Alt+Down`/`Ctrl+P`/`Ctrl+N`) is active when the caller supplies history.
    - Explicit (`Tab`/`Ctrl+Space`) and speculative (1s idle debounce) completion share `widgets.CompletionCandidate`, ghost-text preview, `Left`/`Right` cycling, and `Esc` dismissal (in dialogs, `Esc` dismisses an active completion menu before cancelling the dialog).
    - **Pure Async Completion & Cancellation:** Background completion goroutines never share or mutate `TextInput` state. Each request increments `completionGen`, cancels any previous in-flight `context.Context`, and passes an immutable `CompletionRequest` snapshot to `CompleteCandidates(ctx, req)`. Results return as an immutable `CompletionResult` delivered to the UI coordinator via `RenderContext.Dispatch` (or a buffered fallback channel drained on `Measure`/`Render`/`HandleEvent` when `Dispatch` is nil). The UI goroutine discards stale results whose `Gen`, `Value`, or `Cursor` no longer match.

### 3.3 `Checkbox`

A 1-row boolean toggle for compact options.

- **Visual:** `[x] Label text` or `[ ] Label text` (when focused, the `[x]` box or row is highlighted in `#FFD700` / `#005F87`, with mnemonic letter highlighted).
- **Interaction:** `Space` toggled when focused; Alt+Hotkey (or direct hotkey when no `TextInput` is focused) toggles from anywhere in the dialog.

### 3.4 `ButtonRow`

A horizontal group of action buttons anchored at the bottom of the dialog.

- **Visual:** Centered row of buttons, e.g. `[  OK  ]  [ Cancel ]` or `[ Overwrite ] [ Skip ] [ All ] [ Skip all ] [ Cancel ]`.
- **Responsive Wrapping:** If the total width of buttons exceeds inner dialog width $W_{\text{inner}}$ on a narrow terminal, buttons tighten padding (`[OK] [Cancel]`) and, if still wider than $W_{\text{inner}}$, wrap across 2 rows automatically during `Measure` and `Render`.
- **Interaction:**
  - `Left` / `Right` cycles the active button within `ButtonRow`.
  - `Enter` or `Space` activates the focused button.
  - Pressing a button's `Hotkey` activates it immediately whenever focus is on `ButtonRow` or a non-text control (Confirmation / Choice / Progress collision state).

### 3.5 `ProgressBar`

A responsive progress indicator for any operation that can report progress. The widget renders supplied progress state; its parent owns the operation lifecycle, surrounding messages, and cancellation actions.

- **Visual:**
  - Row 1: Current file/item name (truncated in the middle ` prefix…suffix ` if longer than $W_{\text{inner}}$ so both directory context and filename remain visible).
  - Row 2: Full-width adaptive bar `████████░░░░░░ 64%` where bar width scales dynamically to $\max(6, W_{\text{inner}} - 6)$.
  - Row 3: Byte counters and throughput `12.4 MB / 19.2 MB  4.1 MB/s` (hidden if vertical space is constrained).

---

## 4. Dynamic Dialog Layout & Focus Architecture

### 4.1 Responsive Sizing (`Measure` & `Render`)

Instead of fixed `Width: 54, Height: 10`, `DialogWidget.Measure(c ui.Constraints)` calculates geometry dynamically:

1. **Width Calculation:**
   - Preferred width $W_{\text{pref}}$ depends on dialog content:
     - Standard forms (`Input`, `Transfer`, `Progress`): target $\min(68, \max(44, \lfloor 0.75 \times c.\text{MaxW} \rfloor))$.
     - Compact confirmations/errors (`Confirm`, `Choice`): target $\min(60, \max(36, \text{contentWidth} + 6))$.
   - Clamp to terminal width:
     - If $c.\text{MaxW} \le 0$, default to $80$.
     - Max allowed width is $\max(16, c.\text{MaxW} - 2)$ (leaving 1 cell margin on left/right when possible, or full $c.\text{MaxW}$ if $c.\text{MaxW} < 24$).
     - Never collapse to `H: 1` on narrow screens (`c.MaxW < 24`); continue rendering the vertical stack within whatever width is available.
2. **Height Calculation (Content-Driven):**
   - Top border (with embedded title): `1` row.
   - Top padding: `1` row (omitted if $c.\text{MaxH} < 10$).
   - Child controls stacked vertically, each measured with `Constraints{MaxW: innerW, MaxH: remainingH}`, with `1` blank spacer row between logical groups (collapsed to `0` spacer rows when $c.\text{MaxH}$ is tight so all controls fit without clipping).
   - Bottom padding + Bottom border: `1–2` rows.
   - Clamped to $\min(\text{desiredH}, c.\text{MaxH})$.

### 4.2 Focus Ring & Keyboard Routing

A `DialogWidget` maintains an ordered slice of focusable items (`focusIndex int`):

- **Focus Traversal:**
  - `Tab` / `Down`: moves focus to the next focusable control in the dialog (`TextInput` $\rightarrow$ next `TextInput` / `Checkbox` $\rightarrow$ `ButtonRow` $\rightarrow$ wraps to first control).
  - `Shift+Tab` / `Up`: moves focus to the previous focusable control.
  - *History vs. Focus in `TextInput`:* Inside a focused `TextInput`, `Alt+Up`/`Alt+Down` (or `Ctrl+P`/`Ctrl+N`, and `Up`/`Down` when the dialog has only a single `TextInput`) recalls input history; `Tab` when a path prefix has completion candidates triggers path auto-completion first, or advances focus when at the end of a completed token / in non-path inputs (with `Shift+Tab` always moving focus backward and `Down` always moving focus to the next field/button).
- **Default Enter & Escape Semantics:**
  - Pressing `Enter` when focused on any `TextInput` or `Checkbox` submits the dialog's primary default action immediately (FAR Manager fast-submit behavior), unless the dialog is in a state where `Cancel` is explicitly focused in `ButtonRow`.
  - Pressing `Enter` or `Space` when focused on `ButtonRow` invokes the currently highlighted button.
  - Pressing `Esc` always cancels/closes the dialog (or triggers cancellation in `DialogProgress`).

---

## 5. Dialog Flows & In-Place Progress Collision Handling

### 5.1 Progress Dialog with Embedded Mid-Operation Confirmations

When `startFileOp` runs `Copy`, `Move`, or `Delete`:

1. **Normal Running State (`ProgressDialog`):**
   - Shows Title (`Copying`, `Moving`, `Deleting`), `ProgressBar` (current path, adaptive bar, throughput), and a bottom `[ Cancel ]` button (`Esc` or `Enter` on Cancel aborts via `opCancel()`).
   - When invoked with complete arguments from the direct shell prompt (e.g., `cp a b`, `mv a b`, `rm -r dir`), execution starts silently and escalates to `ProgressDialog` only if it exceeds the ~250ms threshold or hits a collision.
2. **Collision State (In-Place Expansion):**
   - When `RunFileOp` invokes `onCollide(collidePath)`, `AppWidget` **does not** replace `w.dialog` with a separate `ChoiceDialog` (and if running silently from a direct prompt command, it escalates immediately to `ProgressDialog` in collision state).
   - Instead, `w.dialog.SetCollision(collidePath, resolveFn)` transitions the active `ProgressDialog` into its expanded **Collision Prompt** state:
     - The top half of the dialog continues displaying the `ProgressBar` (frozen at the current percentage and byte count so the user sees how far the batch has progressed).
     - Below a steady-width conflict section, the dialog expands vertically to display:
       - Warning prompt: `File already exists:` with the full (or middle-elided) conflicting destination path so directory context is preserved.
       - Embedded collision action buttons: `[ Skip ]  [ Overwrite ]  [ Skip all ]  [ Overwrite all ]  [ Cancel ]` (hotkeys `S`, `O`, `K`, `A`, `C`).
     - Focus automatically moves to the collision `ButtonRow`, **defaulting to `[ Skip ]`** for safety rather than `[ Overwrite ]`.
   - Once the user picks an option (via `Enter`/`Space` or hotkey `s`/`o`/`k`/`a`/`c` or `Esc` $\rightarrow$ `ColCancel`), `resolveFn(choice)`:
     - Clears the collision state on `ProgressDialog` (shrinking the dialog smoothly back to its compact progress height).
     - Sends `choice` over the `resume` channel to unblock `RunFileOp`.
3. **Mid-Operation Error State:**
   - If a file operation fails (or `Mkdir` returns an OS error), the error is surfaced in a modal error dialog (or inline command error when running headlessly) rather than silently ignored.

### 5.2 Smart Builtin Dialogs (No Forced Blue Panels)

When the user executes `cp`, `mv`, `rm`, `mkdir`, or `edit` **directly at the shell prompt** (not inside a loop, pipeline, subshell, or micro-script) with **incomplete arguments** (or presses the matching panel hotkey):

| Trigger | Panels Visible (`panelsVisible == true`) | Panels Hidden (`panelsVisible == false`) |
|---|---|---|
| `mkdir` (0 args) or `F7` | Opens **Make Directory** dialog with 1 `TextInput` (`Create directory:`). | Opens **Make Directory** dialog over the inline shell stack. Creates dir relative to `w.sh.Dir()`. |
| `mv` (0 args) / `F6` / `F2` | Conflated **Move / Rename** dialog backed by `filemanager.RunFileOp`. `F2` (1 selected item) pre-fills `filepath.Base(src)` (resolved relative to `filepath.Dir(src)`); `F6` or bare `mv` pre-fills `OtherDir()` (or current name if no separate target panel). | Opens 2-field **Move / Rename** dialog (`Source path:` `TextInput` + `Destination:` `TextInput` pre-filled with `.`), focused on `Source`. `mv <src>` (1 arg) pre-fills `Source` and focuses `Destination`. |
| `cp` (0–1 args) or `F5` | Pre-fills sources from selected/marked items and destination from `OtherDir()`. Opens 1-field **Copy** dialog focused on destination. | Opens 2-field **Copy** dialog (`Source path:` `TextInput` + `Destination:` `TextInput` pre-filled with `.`), focused on `Source`. `cp <src>` (1 arg) pre-fills `Source` and focuses `Destination`. |
| `rm` (0 args) or `F8` / `Delete` | Opens **Delete** confirmation dialog for selected/marked panel items (`[ Delete ] [ Cancel ]`, safe default focus on `Cancel` with `Y`/`N` hotkeys). | Opens **Delete** path dialog (`Path to delete:` `TextInput` + `[ Continue ] [ Cancel ]`), followed by confirmation. |
| `edit` (0 args) or `F4` | Opens built-in editor on selected file in active pane. | Opens **Edit File** dialog with 1 `TextInput` (`File path:`) with path completion, then launches the built-in editor on submit. |
| `edit <path>` (prompt or script) | Launches the built-in editor on `<path>` and blocks the calling shell/script until the editor closes (all-weather `nano`-like builtin). | Same—launches the full-screen built-in editor and blocks until closed. |

*Note on Empty-Input Validation:* Pressing `Enter` on an empty required `TextInput` in `MkdirDialog`, `CopyDialog`, `MoveDialog`, `DeletePathDialog`, or `EditDialog` keeps focus on the missing field (with an inline hint) rather than silently cancelling; `Esc` or `[ Cancel ]` explicitly cancels.

*Note on Inline Shell Viewport (`ModeStack`):*
In `AppWidget.Measure`, when `dlg != nil` and `panelsVisible == false`, `AppWidget` ensures the returned `ui.Size` is at least large enough to host the dialog (`max(shellSize.H, dlgSize.H + 2)` capped at `c.MaxH`), rather than forcing `fullScreenClaimed = true`. When the dialog closes, the shell stack remains in its inline height without leaving empty full-screen slack.

---

## 6. Phased Implementation Plan

### Phase 1: Shared Widget Primitives (`kabibi/ui/widgets`)
1. Implement `TextInput` with:
   - Rune-width-aware horizontal scrolling (`ScrollCol`) and left/right `…` overflow indicators.
   - Cursor movement (`Left`/`Right`, `Home`/`End`, `Ctrl+Left`/`Right`, `Ctrl+A`/`E`), selection (`Shift+Arrows`, initial select-all on default value), and clipboard/paste (`input.PasteEvent`, `Ctrl+C`/`X`/`V` with `atotto/clipboard` + in-memory fallback).
   - Optional caller-supplied history and completion behavior; no dependency on filesystem paths or dialogs.
2. Implement `Checkbox`, `ButtonRow` (with hotkey rendering and narrow-width wrapping), and `ProgressBar`.
3. Keep styling configurable and focused behavior independent from any parent layout or modal semantics.
4. Write unit tests in `kabibi/ui/widgets/widgets_test.go` covering:
   - Horizontal scrolling left/right with `…` indicators on both edges, CJK/wide runes, and cursor clamping.
   - `PasteEvent` and `Ctrl+C`/`Ctrl+X`/`Ctrl+V` selection replacement.
   - Button navigation, hotkeys, and narrow-screen button wrapping.

### Phase 2: Dynamic `DialogWidget` Layout & Embedded Progress Collisions
1. Refactor `DialogWidget` in `kabibi/ui/dialog/dialog.go` to compose the micro-widgets and implement dynamic `Measure(Constraints)` and `Render(Rect, RenderContext)` across small (`24x8`) and large (`120x40`) viewports.
2. Add multi-field form support (1 or 2 `TextInput` fields + optional `Checkbox`es + `ButtonRow`) with `Tab` / `Shift+Tab` focus ring traversal.
3. Extend `DialogProgress` with in-place collision state (`SetCollision` / `ClearCollision`) and add `[Skip all]` (`filemanager.ColSkipAll`) support.
4. Update and expand `kabibi/ui/dialog/dialog_test.go` for dynamic layout, multi-field focus traversal, and embedded progress collision resolution. Add focused integration tests showing that the same shared controls can be configured/composed outside dialog styling or behavior; do not force unrelated surfaces to migrate as part of this phase.

### Phase 3: `AppWidget` Integration & Smart File-Op Builtins
1. Update `startFileOp` in `kabibi/ui/app/app_widget.go` so `onCollide` expands the existing `ProgressDialog` in-place instead of replacing it, maps all 5 collision choices (`ColOverwrite`, `ColSkip`, `ColOverwriteAll`, `ColSkipAll`, `ColCancel`) with `Skip` focused by default, and supports delayed progress escalation (~250ms) for direct-prompt invocations.
2. Surface `os.MkdirAll` and file-op errors via `w.showSlashError(err)` (or inline command output) instead of silently dropping them.
3. Retire `/copy`, `/move`, `/rename`, `/delete`, `/remove`, `/mkdir`, and `/edit` from `kabibi/slashcmd/commands.go` and `dispatchSlashCommand`; wire direct-prompt triggers into `cp`, `mv`, `rm`, and `mkdir` in `urootBuiltinMiddleware` (guarded so micro-scripts/loops stay non-interactive), conflate rename into `MoveDialog` (`F2`/`F6`/`mv`), and expose `edit` as a blocking shell builtin.
4. Maintain shared path input history on `AppWidget` so paths entered in dialogs can be recalled across subsequent dialogs.
5. Add integration and snapshot tests in `kabibi/ui/app/app_tui_e2e_test.go` and `kabibi/ui/app/slashcmd_test.go` verifying:
   - Bare `cp`, `mv`, `rm`, `mkdir`, and `edit` from the direct prompt opening dialogs without forcing blue panels visible, while `for ...; do mv; done` stays non-interactive.
   - Mid-operation collision expanding the progress dialog and resuming on choice selection, and long operations escalating to `ProgressDialog`.
   - `edit <file>` blocking a script until the editor closes.
   - Copy-paste and horizontal scrolling inside dialog inputs.

## 7. Implementation Status

The shared controls, responsive dialog composition, collision-in-progress flow, and panel-free dialog forms are implemented. The widget contract now returns ANSI strings from every production `Render` method; parents interpret child frames in an isolated VT and compose the resulting cells internally. The shell prompt, editor, file panes, dialogs, wizard, and `CommandBlock` use this contract.

*Planned amendment:* Migrate file operations from slash commands (`/copy`, `/move`, `/rename`, `/delete`, `/remove`, `/mkdir`, `/edit`) into smart direct-prompt `cp`/`mv`/`rm`/`mkdir` builtins (with move/rename conflation and delayed progress/collision escalation) plus the blocking `edit` builtin, and apply the dialog polish/defaults overhaul.

# Widgets Followups

**We want to redesign Widget system—100%.** Putting those three pieces together turns Kabibi's UI from two parallel rendering worlds (`ui.Widget` building `CellBuf`s vs. `CommandBlock` building ANSI strings) into **one unified, composable widget tree** where every component speaks the exact same language.

> **Implementation update:** The original sketches below are historical where they conflict with the implemented API. The authoritative contract is `Widget.Measure(Constraints) Size`, `Widget.Render(Rect, RenderContext) string`, and `Widget.HandleEvent(input.Event) bool`. Focus and invalidation are supplied through `RenderContext`; `Measure` declares desired size and the parent chooses the allocation. Widgets return ANSI, never `CellBuf` or a separate cursor result.

### Implemented composition model

- Composite parents parse each child ANSI frame in a reusable, resettable `terminal.Terminal`, then blit its exact allocation into an internal `CellBuf`. `RenderContext.CompositeANSI` preserves the cursor only from the focused child and translates it into parent coordinates.
- `CharResetForegroundDefault` and `CharResetBackgroundDefault` are per-channel inheritance markers during composition. They copy the matching destination color and reset marker independently; the child's grapheme and other attributes replace the destination cell. This is reset-as-fallback, not general alpha transparency.
- The host interprets the root ANSI frame into its internal diff buffer. Widget output remains ANSI throughout the public tree; cell buffers are private implementation details of composition and terminal diffing.
- `CommandBlock` implements `ui.Widget` and is rendered through the same ANSI-to-VT boundary as other shell blocks. `Shell` retains command metadata, PTY state, and settled-block cell caches; it remains responsible for routing active PTY input.
- `ANSIFrame` serializes composed rows as positioned ANSI lines and appends cursor visibility/position controls. The composition parser uses a spare margin column to avoid VT wide-glyph-at-margin loss without shifting explicitly positioned widget rows.

The sketches following this update describe the previous proposal and should not be read as the current method signatures or runtime behavior.

Look at how cleanly the three parts of your design click together:

---

### 1. The Redesigned `Widget` Interface (`Render` Deals in Strings)

Instead of widgets importing `terminal.CellBuf`, calculating 2D `(X, Y)` rune offsets, and returning a separate `CursorPos` struct:

```go
type Widget interface {
    Render(w, h int) string
    HandleEvent(e input.Event) bool
}

```

*(Or if a widget only needs width to flow vertically like a block or prompt, `h` is simply its max height budget!)*

* **Text + Styling + Cursor in One String:**
A widget just returns an ANSI string. If the widget wants to place the hardware cursor at an edit point (like `PromptInput`, `Dialog`, `Editor`, or an interactive `CommandBlock`), it emits `\x1b[s` (save cursor) + `\x1b[?25h` (show cursor) right at the cursor position in its text stream, writes the rest of its content, and ends with `\x1b[u` (restore cursor). If it doesn't want the cursor shown, it emits `\x1b[?25l` (or leaves it off).


* **Zero Manual Coordinate Math:**
Line wrapping, wide UTF-8 characters, SGR styling, and cursor `(X, Y)` coordinates are no longer calculated by hand inside `PromptInput` or `CommandBlock`—the parent's terminal emulator computes them automatically when ingesting the string.



---

### 2. `CommandBlock` Becomes a First-Class `Widget`

Turning `CommandBlock` (and `BlockBanner`, or even the AI Onboarding Wizard) from a special-case struct inside `Shell` into a `Widget` removes a ton of special-case plumbing in `Shell`:

* **Unified Stack of Child Widgets in `Shell`:**
Instead of `Shell` managing `s.blocks []CommandBlock` separately from `BlockBanner`, `PromptInput`, or an active onboarding `WizardWidget`, `Shell` simply holds a vertical stack of child `Widget`s!


* **`BannerWidget`**: `Render(w, h) string` returns the pompous retro diagnostic ANSI string.


* **`CommandBlockWidget`** (for both shell commands and AI turns):


* `Render(w, h) string` returns the formatted prompt + input header + `Output.String()` + transient `AnimLine` spinner/ticker (if `Status == StatusActive`).


* While active and running an interactive foreground PTY, `CommandBlockWidget.HandleEvent(e)` handles `Ctrl+C` or forwards keystrokes straight to the PTY!




* **`WizardWidget`** (when AI setup/onboarding runs): Just another block widget in the stack that renders its interactive menu as an ANSI string and handles arrow keys / Enter until completed!


* **`PromptInput`**: Sits at the bottom of the stack and returns the syntax-highlighted `~/path፧ ...` string with `\x1b[s` at the edit cursor.





(And for `shell_history` / `read_command_output` AI tools, `ExecutionSession` already keeps its own clean `CommandRecord` log, or inspects the `CommandBlockWidget` metadata directly!)

---

### 3. Parents Compose Using a Cached, Re-Wiped `terminal` + `CellBuf` Cache

Here is how parent containers (`Shell`, `DualPaneWidget`, `AppWidget`, and `ui.Host`) make this both ergonomic and fast:

1. **One Reusable Stateful `terminal` Per Parent (Wipe & Reuse):**
* Each parent owns a persistent virtual terminal instance (`vt`).
* To render a child widget into a slot of size `(w, h)`, the parent wipes/resets `vt` to `(w, h)`, feeds `child.Render(w, h)` into `vt`, and snapshots the resulting `CellBuf` (which now carries both the rendered `[]Cell` rows and the implicit `CursorX, CursorY, CursorVisible` extracted from `vt`!).


2. **Smart Caching on Settled Block Widgets (`Shell`):**
* Inside `Shell`, completed block widgets (`BannerWidget`, finished `CommandBlockWidget`s) don't even need `Shell` to re-wipe and re-run `vt` on every frame!


* `Shell` caches the resulting `CellBuf` alongside each block widget (keyed by `(width, outputLen, animLine)` or a `dirty` bool).


* On any normal frame (typing in `PromptInput` or streaming into the tail active block), `Shell` only wipes and runs its `vt` on the **changed** child (the active `CommandBlockWidget` and `PromptInput`), and stitches their `CellBuf` rows together with the cached `CellBuf`s of the visible non-ejected blocks!


* If the terminal width `w` changes (`SIGWINCH`), `Shell` simply loops over the non-ejected visible blocks, wiping and reusing that **single** `vt` instance at the new width `w` to refresh their cached `CellBuf`s.




3. **2D Composition in `AppWidget` & `DualPaneWidget`:**
* `DualPaneWidget` wipes its `vt` to `(halfW, h)`, feeds `leftPane.Render(halfW, h)`, blits those cells into columns `0 .. halfW-1`, then wipes `vt` again, feeds `rightPane.Render(halfW, h)`, and blits into columns `halfW .. w-1`.


* `AppWidget` renders `Shell` into its base `CellBuf`, and when `panelsVisible == true` (in native TUI mode), wipes its `vt` to `(w, H_panels)`, feeds `panels.Render(w, H_panels)`, and blits the result right over rows `0 .. H_panels-1` (and same for a centered modal `Dialog`)!





---

### Why This Redesign Is a Clean Sweep

| Aspect | Old Design | New Unified Design |
| --- | --- | --- |
| **`Widget.Render` Signature** | `Render(Rect, RenderContext) (CellBuf, CursorPos)` | `Render(w, h int) string` (carries text, ANSI, and cursor implicitly) |
| **Leaf Widget Code** | Manual `CellBuf` cell indexing + manual `CursorPos` coordinate math | Standard Go `strings.Builder` + ANSI styles + `\x1b[s`/`\x1b[u` for cursor |
| **`CommandBlock` vs `Widget**` | Custom struct with ad-hoc rendering in `Shell` | First-class `Widget` in `Shell`'s widget list (alongside `Banner`, `Wizard`, `PromptInput`) |
| **VT Emulator Overhead** | New emulator allocated on every `terminal.FromANSI` call | **1 cached & re-wiped `terminal` per parent**, plus cached `CellBuf` for settled blocks |
| **2D Composition & Diffing** | `CellBuf` blitting + `ui.Host` `spanDetect()` diffing | **Kept 100% intact!** Parents compose `CellBuf`s extracted from their reusable `terminal`, and `ui.Host` diffs `currBuf` vs `prevBuf` |

## Key principles of Redesign

Here is what the codebase currently does on both points:

---

### 1. Focus State & `Invalidate` on `RenderContext`

Currently, the codebase is **inconsistent**—`RenderContext` exists and carries `Focused` and `Invalidate` (`ui/widget.go:30`), **but** individual widgets also duplicated focus booleans onto their own structs:

* **What `RenderContext` already has (`ui/widget.go:30`):**
  ```go
  type RenderContext struct {
      Focused    bool
      Invalidate InvalidateFunc
  }
  ```
* **Where widgets duplicated focus state on the struct instead of relying purely on `ctx.Focused`:**
  * `PromptInput` has `p.focused bool` on the struct (`Focus()` / `Blur()`), and checks `focused := p.focused && ctx.Focused`.
  * `FilePaneWidget` has `w.active bool` on the struct (`SetActive(bool)`), and `DualPaneWidget` calls `w.Left.RenderBuf()` without even passing `RenderContext`!
  * `widgets.TextInput` and `widgets.ButtonRow` added `focused bool` / `Focused bool` fields on the struct, and `DialogWidget` mutates `field.Input.SetFocused(...)` and `buttons.Focused = ...` before calling `Render(..., ctx)`.
  * Worse, `AppWidget.Render` passes the exact same incoming `ctx` (with `ctx.Focused == true`) down to `w.sh.Render(r, ctx)`, `w.panels.Render(..., ctx)`, and `dlg.Render(..., ctx)`—even when a modal dialog is open and `Shell` and `DualPaneWidget` do **not** have focus!

**Your rule makes this much cleaner:**
* Widgets should **not** store a `focused` / `active` boolean field on themselves.
* Instead, `Render` takes `ctx RenderContext` (e.g. `Render(r Rect, ctx RenderContext) string` or `Render(w, h int, ctx RenderContext) string`), and **only the parent decides who is focused** by passing `ctx.Focused` down to its children:
  * In `AppWidget`, focus in `Shell` reflects whether typing is expected and allowed in the shell prompt. Showing the blue file panels splits navigation keys (`Up`/`Down`/`PgUp`/`PgDn`/`Tab`) to the panels while printable typing continues into the shell prompt, so **both `Shell` and `DualPaneWidget` receive `ctx.Focused = (dlg == nil)`** when the panels are visible. The shell keeps its visible input cursor while the active file pane highlights its selection bar.
  * When a modal popup/dialog (`dlg != nil`) is open, it takes focus away from both the shell and the panels: `AppWidget` passes `ctx.Focused = false` to `Shell` and `DualPaneWidget`, and `ctx.Focused = true` to `dlg`.
  * `DualPaneWidget` passes `ctx.Focused = (ctx.Focused && w.activePane == 0)` to `Left` and `ctx.Focused = (ctx.Focused && w.activePane == 1)` to `Right`.
  * `DialogWidget` passes `ctx.Focused = (ctx.Focused && i == w.focusedField && !w.focusedButton)` to `field.Input.Render(...)`, and `ctx.Focused = (ctx.Focused && w.focusedButton)` to `buttons.Render(...)`.
* And `ctx.Invalidate` stays on `RenderContext` just as it is today.

---

### 2. How `Measure` Works Currently (Parent Queries Desired Size, Then Decides)

Yes—**what you described is the intended contract in `ui/widget.go:45`, and it is already used that way in some places, but bypassed or half-used in others:**

1. **Where parent queries `Measure(c Constraints) Size` and then decides:**
   * **`DialogWidget` inside `AppWidget` (`app_widget.go:473`):**
     `AppWidget` queries `sz := dlg.Measure(ui.Constraints{MaxW: shellBuf.Width, MaxH: r.H})`. Then `AppWidget` decides where to place the dialog (`dx`, `dy`) and what rectangle `ui.Rect{X: dx, Y: dy, W: sz.W, H: sz.H}` to pass into `dlg.Render(...)`.
   * **`ButtonRow` inside `DialogWidget` (`dialog.go:363`, `480`):**
     `DialogWidget` queries `buttons.Measure(Constraints{MaxW: innerW, MaxH: height})` to find out how many rows the buttons want (1 row if they fit, or 2+ rows if they wrap), and then `DialogWidget` decides the rectangle `Rect{X: 2, Y: btnY, W: innerW, H: ...}` to pass to `buttons.Render(...)`.
   * **`AppWidget.Measure` (`app_widget.go:416`):**
     Queries `w.sh.Measure(c)` and `dlg.Measure(...)` to report its desired size upward.

2. **Where `Measure` is currently ignored or duplicated:**
   * **`Host.runFrame` (`ui/host.go:455`):**
     Look at lines 455–459 of `ui/host.go`:
     ```go
     _ = h.root.Measure(Constraints{MaxW: w, MaxH: ht})
     rendered, cursor := h.root.Render(
         terminal.Rect{X: 0, Y: 0, W: w, H: ht},
         RenderContext{Focused: true, Invalidate: h.Invalidate},
     )
     ```
     `Host` calls `h.root.Measure(...)` and **throws away the return value (`_ =`)**, always passing the full terminal `W: w, H: ht` to `h.root.Render(...)`, and then inspects `rendered.Height` afterward!
   * **`Shell.Render` (`shell_widget.go:1285`):**
     In `Shell.Measure`, `Shell` calls `s.input.Measure(...)` (`shell_widget.go:1145`). But in `Shell.Render`, it doesn't call `s.input.Measure(...)`—it passes `inputMaxH` directly to `s.input.Render(...)` and reads `inputBuf.Height` after rendering.
   * **`DualPaneWidget` (`filepane_widget.go:1322`):**
     Doesn't call `Left.Measure` or `Right.Measure`; it splits `w.Width` in half in `Layout` and calls `Left.RenderBuf()` / `Right.RenderBuf()`.

So keeping `Measure(c Constraints) Size` on `Widget`:
```go
type Widget interface {
    Measure(c Constraints) Size
    Render(r Rect, ctx RenderContext) string // or (w, h int, ctx RenderContext) string
    HandleEvent(e input.Event) bool
}
```
preserves the exact two-step layout model you want:
1. **Query:** The parent calls `child.Measure(Constraints{MaxW, MaxH})` to ask the child its desired `Size{W, H}` within those constraints.
2. **Decide & Render:** The parent decides the final `(w, h)` (and position `(x, y)`) to allocate to the child, calls `child.Render(..., ctx)` with that chosen size and child `RenderContext`, feeds the returned ANSI string into its reusable `vt` sized to `(w, h)`, and blits the resulting cells into its own buffer. And in `Host.runFrame`, `Host` can actually use `size := h.root.Measure(...)` instead of discarding it with `_ =`.

## Proposed Alpha Channel (historical review; superseded by implementation update above)

> The child should indeed fill the space, and that's important. But now please review again the suggestion how we should treat reset background/reset foreground bits on composited child widgets in a very different way here: these would mean take background/foreground from corresponding cell of a buffer passed inside. Include the plan to treat resets correctly with this bulletproof two stage.

Treating the foreground and background reset bits (`CharResetForegroundDefault` / `\x1b[39m` and `CharResetBackgroundDefault` / `\x1b[49m`, plus `\x1b[0m`) in a child widget's final VT snapshot as **per-cell fallback/inheritance from a passed-in target `CellBuf**`—while the child fills its rectangular slot with its own characters—is the exact missing piece that makes ANSI-string widgets truly composable.

Below is the complete review of why this works across every layer of Kabibi, followed by the concrete **Two-Stage Reset-as-Fallback Composition Plan** ready to drop directly into `# Widgets Followups` in `12-dialogs.md`.

---

## 1. Architectural Review: Why This Design Works So Well

### A. The Core Problem with Standard ANSI `\x1b[0m` in Nested Widgets

In a traditional terminal stream, `\x1b[0m` (or `\x1b[39m` / `\x1b[49m`) means *"reset to the physical terminal emulator's global default foreground and background"*.

* That works fine at the root `Shell` level where you *want* the user's native terminal background/transparency to show through.


* However, inside a styled container—such as a `DialogWidget` (`#1A1F26` dark-gray surface, `#E5E5E5` text) or a `FilePaneWidget` (`#0000A8` blue panel)—if a child widget like `Checkbox`, `ButtonRow`, `ProgressBar`, or `TextInput` emits `\x1b[38;2;255;215;0m[x]\x1b[0m Label text`, a literal `\x1b[0m` punches a black hole straight through the dialog's `#1A1F26` surface back to the host terminal's default background.


* Without your rule, every child widget would have to be passed its parent's exact background/foreground RGB values and manually re-emit `\x1b[38;2;...;48;2;...m` instead of `\x1b[0m` after every styled span. Worse, a child could never sit over a non-uniform background (like a striped table row, a gradient, or a partially dimmed region).



### B. How "Reset = Inherit from Target Buffer Cell" Solves It

By redefining `CharResetForegroundDefault` and `CharResetBackgroundDefault` in the **final settled VT snapshot** to mean *"take `FG` / `BG` from the corresponding `(x, y)` cell of the destination buffer passed into the compositor"*:

1. **Child Widgets Can Freely Use `\x1b[0m`, `\x1b[39m`, and `\x1b[49m`:**
A `Checkbox` simply outputs `"\x1b[38;2;255;215;0m[x]\x1b[0m " + label`. It does not know or care whether it is being rendered inside a dark-gray `DialogWidget` (`#1A1F26`), a deep-blue `FilePaneWidget` (`#0000A8`), an inline `WizardWidget` on the default terminal surface, or a selected row.


2. **The Child Still Fills Its Rectangular Space `(W × H)`:**
Because the child fills its `(W, H)` slot (any cells not explicitly written by the child's string sit in the VT snapshot as `' '` with `FG: Reset, BG: Reset`), the child's characters (including spaces that clear out old text) completely replace the underlying runes in that rectangle, **while** any cell with a Reset `FG` or Reset `BG` automatically adopts the pre-seeded `FG` and `BG` of that exact cell `(x, y)` in the parent buffer!
3. **Why the Two-Stage Separation is Essential:**
As you pointed out, an ANSI stream inside a widget (especially `CommandBlockWidget` with `\r` tickers like `[goal]…` $\rightarrow$ `\r      \r`, or a widget using `\x1b[2K` / cursor moves) may traverse and overwrite the same cells multiple times during a single render pass.


* **Stage 1 (Isolated VT Interpretation):** The reusable VT starts cleanly wiped to `' '` with `FG: Reset, BG: Reset` across `(w, h)`. Every intermediate overwrite, `\r`, `\x1b[K`, SGR color change, and `\x1b[0m` reset is fully resolved by the VT state machine in isolation.


* **Stage 2 (Post-Snapshot Per-Cell Fallback Blit):** Only after the VT finishes parsing the entire string do we inspect each cell `(x, y)` of the final snapshot. If the final cell's `FG` is `Reset`, it inherits `dstBuf[dstX+x, dstY+y].FG`; if its `BG` is `Reset`, it inherits `dstBuf[dstX+x, dstY+y].BG`.



---

## 2. Updated Plan Section for `12-dialogs.md` (`# Widgets Followups`)

Here is the drop-in replacement/addition for the **Widgets Followups** section of your plan incorporating the Two-Stage Reset-as-Fallback Composition model:

```markdown
### 4. Two-Stage VT Composition & Per-Cell Reset Inheritance ("Alpha" Fallback)

When a parent widget composes a child widget's ANSI string into a target rectangle `r = Rect{X, Y, W, H}` of a parent `CellBuf` (`dstBuf`), **foreground and background reset bits (`CharResetForegroundDefault` / `CharResetBackgroundDefault`) in the child's final VT snapshot do not reset to the physical terminal default—they inherit the `FG` and `BG` of the corresponding underlying cell in `dstBuf`!**

This must be executed in **two strict stages** so that multi-pass ANSI streams (such as `\r` carriage-return overwrites, `\x1b[K` line clears, or color changes followed by `\x1b[0m`) resolve accurately before compositing onto the parent surface:

#### Stage 1: Full VT Interpretation in Isolation
1. The parent takes its cached, reusable virtual terminal (`vt`) and wipes/resizes it to `(r.W, r.H)`.
2. Every cell in `vt` is initialized to the clean VT default state:
   - `Rune: ' '`
   - `FG: CharResetForegroundDefault`
   - `BG: CharResetBackgroundDefault`
   - `Attrs: 0`
3. The parent invokes `ansiStr := child.Render(r, childCtx)` and feeds `ansiStr` completely through `vt`.
4. During this stage, `vt` processes all cursor jumps, line wraps, `\r` overwrites, `\x1b[K` erases, explicit colors, and `\x1b[0m` / `\x1b[39m` / `\x1b[49m` resets purely within its own isolated `(r.W, r.H)` grid.
   - If the stream writes colored text at `(0, 0)` and later overwrites `(0, 0)` after emitting `\x1b[0m` (or clears the line with `\x1b[0m\x1b[2K`), the cell at `(0, 0)` in `vt`'s final state returns to `FG: CharResetForegroundDefault, BG: CharResetBackgroundDefault`.
   - Any cell in `(r.W, r.H)` that the child's stream never touched remains `' '` with `FG: CharResetForegroundDefault, BG: CharResetBackgroundDefault`.

#### Stage 2: Final Snapshot Per-Cell Fallback Blit onto `dstBuf`
Once `vt` has completely finished interpreting the child's ANSI string, the parent snapshots/reads the final settled `(r.W, r.H)` grid from `vt` and composites it into `dstBuf` at `(r.X, r.Y)`:

For every local coordinate `(x, y)` in `0..r.W-1` × `0..r.H-1`:
1. Let `src := vt.Cell(x, y)` and `dst := dstBuf.Cell(r.X + x, r.Y + y)`.
2. **Space-Filling Character Replacement:**
   - The child fills its allocated `(r.W, r.H)` slot: `out.Rune = src.Rune` (where untouched cells in `vt` are `' '`, cleanly wiping any prior runes in `dst` inside the child's rectangle) and `out.Attrs = src.Attrs`.
3. **Per-Cell Foreground Fallback (`FG`):**
   - If `src.FG == CharResetForegroundDefault` (the child left foreground in reset/default state at this cell):
     `out.FG = dst.FG` (inherit the pre-seeded foreground from `dstBuf` at `(r.X + x, r.Y + y)`).
   - Otherwise (the child explicitly set a foreground color at this cell):
     `out.FG = src.FG`.
4. **Per-Cell Background Fallback (`BG`):**
   - If `src.BG == CharResetBackgroundDefault` (the child left background in reset/default state at this cell):
     `out.BG = dst.BG` (inherit the pre-seeded background from `dstBuf` at `(r.X + x, r.Y + y)`).
   - Otherwise (the child explicitly set a background color at this cell):
     `out.BG = src.BG`.
5. Write `out` to `dstBuf.SetCell(r.X + x, r.Y + y, out)`.
6. **Implicit Cursor Extraction:**
   - If `childCtx.Focused` is `true` and `vt.CursorVisible()` is `true` (e.g., the child emitted `\x1b[s` + `\x1b[?25h` ... `\x1b[u`), the parent records the translated cursor position `(r.X + vt.CursorX(), r.Y + vt.CursorY())` as its active cursor.

---

#### How Parents Use Pre-Seeding with Two-Stage Composition

1. **`DialogWidget` (Pre-Seeded Surface `#1A1F26` BG / `#E5E5E5` FG):**
   - `DialogWidget` allocates/wipes its `(W, H)` buffer pre-seeded with `FG: #E5E5E5, BG: #1A1F26` and draws its gold border and title.
   - When `DialogWidget` renders child micro-widgets (`TextInput`, `Checkbox`, `ButtonRow`, `ProgressBar`) into sub-rectangles `r`:
     - Those micro-widgets simply emit standard ANSI strings using `\x1b[0m` / `\x1b[39m` / `\x1b[49m` after any highlighted token, hotkey, or progress bar fill.
     - In Stage 2, every reset FG/BG cell in the child snapshot automatically inherits `#E5E5E5` and `#1A1F26` from the pre-seeded dialog buffer—with zero hardcoded dialog colors inside `kabibi/ui/widgets`!
2. **`FilePaneWidget` / `DualPaneWidget` (Pre-Seeded `#0000A8` Blue Surface or Selection Bar):**
   - A pane or row pre-seeded with `#0000A8` (or `#00AFAF` on the active cursor bar) can compose any child indicator or widget on top of it, and `\x1b[0m` inside the child seamlessly restores the exact per-cell panel or selection bar color underneath.
3. **`Shell` & `ui.Host` (Root Terminal Default Surface):**
   - At the root `Shell` level, the target buffer is pre-seeded with `FG: CharResetForegroundDefault, BG: CharResetBackgroundDefault`.
   - When `BannerWidget`, `CommandBlockWidget`, `WizardWidget`, or `PromptInput` emits `\x1b[0m`, Stage 2 resolves `Reset -> dst.FG (Reset)`, preserving `CharResetForegroundDefault` / `CharResetBackgroundDefault` in the root `CellBuf` so `terminal.ToANSI(subBuf)` emits real terminal resets (`\x1b[0m`) to the user's host terminal!

```

---

## 3. Returning From Composite Parents

Look at how a composite widget like `DialogWidget` or `DualPaneWidget` fits into `Widget`:

* Leaf widgets (`TextInput`, `Checkbox`, `ButtonRow`, `ProgressBar`, `PromptInput`, `BannerWidget`, `CommandBlockWidget`) build a `string` directly and return it from `Render(r Rect, ctx RenderContext) string`.


* A composite parent (`DialogWidget`, `DualPaneWidget`, `Shell`, `AppWidget`) pre-seeds its own `CellBuf`, runs its children's `Render(...) string` through its reusable `vt` (Stage 1), and blits them onto its pre-seeded `CellBuf` with per-cell reset inheritance (Stage 2).



When `DialogWidget.Render(r Rect, ctx RenderContext) string` finishes composing its `CellBuf` and returns a `string` to `AppWidget` (or when `AppWidget` returns to `ui.Host`), `terminal.ToANSI(composedBuf)` serializes that composed `CellBuf` (plus `\x1b[s` / `\x1b[u` for its translated cursor) into an ANSI string—or if `Render` returns a `CellBuf` / writes into a parent-supplied `CellBuf`, it doesn't even need the `ToANSI` step between layers!

Important: since `DialogWidget` fills its entire `(r.W, r.H)` rectangle with explicit `#1A1F26` BG and `#E5E5E5` FG, even if `DialogWidget.Render` returns `terminal.ToANSI(dialogBuf)` as a `string` to `AppWidget`, `AppWidget` will run Stage 1 + Stage 2 on `DialogWidget`'s string over `AppWidget`'s `shellBuf`, and every cell of the dialog has explicit non-reset RGB colors so it paints opaque `#1A1F26` right over the shell, while any deliberately reset border/shadow cell on the outer edge of a widget would inherit the underlying `shellBuf` cell!

## Reset Fg/Bg Assessment

The **core idea is sound**: interpret a child’s ANSI string in isolation, then treat default-color markers in its final cells as “inherit this color channel from the destination cell.” That gives the child an opaque rectangular footprint—its spaces replace underlying text—while allowing reset foreground and background channels to retain the surface beneath it, including a nonuniform surface.

That is a useful compositing rule, but the section needs a few corrections before it is a reliable implementation plan.

### What works

- The two stages correctly separate ANSI interpretation from composition. Carriage returns, erase sequences, SGR resets, and overwrites should be resolved by the VT **before** the final cells are composited.
- Foreground and background inheritance should be independent. A child can specify its text color while inheriting the panel background, or vice versa.
- Preserving reset markers at the root lets the final serialized frame still use the host terminal’s default colors.

### Important corrections

1. **This is default-color fallback, not an alpha channel.**  
   The markers mean “inherit from the destination” during composition; they do not represent arbitrary transparency or opacity. Calling the feature “reset-as-fallback” or “per-channel inheritance” would be more precise.

2. **The document uses the markers as though they were color values.**  
   `CharResetForegroundDefault` and `CharResetBackgroundDefault` are attribute bits in a cell’s style, not values that can be compared to `src.FG` or copied into `out.FG`. The compositor must inspect style attributes, then choose the source or destination color **and carry the corresponding reset flag**. If the destination channel is itself terminal-default, that reset status must remain set.

3. **It removes the ability to request a literal terminal-default color inside a composed widget.**  
   With this rule, a child’s reset foreground always inherits the destination foreground—even if the child intended to use the physical terminal’s default foreground. If that distinction matters, the representation needs separate states for **inherit** and **terminal default**; the current reset bit cannot express both intentions.

4. **The assumed full-size VT snapshot needs to be guaranteed.**  
   `Terminal.Snapshot` returns the emulator’s rendered extent, which can be shorter than the allocated height. The compositor must pad or otherwise normalize snapshots to the child’s allocated rectangle before applying the “child fills the rectangle” rule.

5. **The wide-character case needs explicit handling.**  
   Continuation cells for wide graphemes have empty graphemes, and `CellBuf.Blit` currently skips empty cells. A full-slot replacement must still clear or correctly preserve overlapping wide-character cells at the destination; blindly treating every empty grapheme as a space would also be wrong.

6. **Keep cursor composition separate from color fallback.**  
   The proposal’s cursor step relies on inspecting cursor visibility and coordinates from the isolated VT, not on the `CellBuf` itself; the current API returns those separately. A parent needs to retain the focused child’s translated cursor while it composes subsequent children.

### Assessment Summary

This is a plausible solution to the background-bleed problem **if** the contract is explicitly: “In a child snapshot, reset foreground/background means inherit that channel from the corresponding destination cell; the child replaces the destination’s grapheme throughout its allocated rectangle.” It is not a general alpha model, and the distinction between inheritance and literal terminal-default color must be a conscious choice.

I’d add tests for independent FG/BG fallback, nonuniform destination colors, nested composition, root-default preservation, resets and erase/overwrite sequences, exact rectangle sizing, and wide-character overlap before adopting it. No changes were made.

---

## Performance Update: Cached Terminals & Pre-Seeded Surfaces

The composition path reuses each parent's cached `terminal.Terminal`. `Terminal.Reset(width, height)` resizes the existing emulator only when dimensions change, cancels any incomplete ANSI sequence, performs an in-place RIS reset, restores Unicode-core and line-feed/newline modes, hides the cursor, and clears scrollback. This retains the VT parser and screen allocations between frames while discarding prior frame state.

Parent destination buffers are initialized with the surface colors used by reset-channel inheritance: dialogs use `FG: #E5E5E5, BG: #1A1F26`; file panes and the dual-pane surface use `FG: #FFFFFF, BG: #0000A8`; shell and host surfaces retain terminal-default FG/BG markers. Child VT snapshots begin with blank cells carrying reset-default FG/BG markers, which inherit from the corresponding pre-seeded destination cells during composition.

`CommandBlock` keeps its settled `CellBuf` cache keyed by width and content state (`Prompt`, `Input`, output length, live-output generation, animation state, and status). `Shell.renderStackBlocksLocked` now assembles those cached cells directly, avoiding the previous per-block `CommandBlock.Render` → ANSI serialization → VT parse round-trip on every frame. Dirty blocks and width changes still regenerate the cache; the public widget API remains ANSI-string rendering.

`BenchmarkShellRenderSettledBlocks` compares cached-cell assembly with the previous ANSI/VT round-trip using 100 settled blocks. On the recorded run, cached-cell assembly measured **4.22 µs/op, 5.1 KB/op, 3 allocs/op**, compared with **3.63 ms/op, 2.85 MB/op, 18,502 allocs/op** for the ANSI/VT path. These figures are benchmark-specific, but confirm the avoided work is substantial.

---

## 8. Concrete Dialog Composition Model (Current Design)

The original `DialogWidget` design grouped unrelated operations behind one
`Kind`/`Action` object. That is not the target architecture. The production
surface is a set of concrete widgets—`MkdirDialog`, `RenameDialog`,
`CopyDialog`, `MoveDialog`, `DeletePathDialog`, `DeleteConfirmDialog`,
`EditDialog`, `MountDialog`, `FindFilesDialog`, `SettingsDialog`,
`ErrorDialog`, and `ProgressDialog`—that each own their content, state,
measurement, focus order, and submission behavior.

Small reusable controls remain shared. Layout is shared only through generic
containers that have no knowledge of file operations or dialog actions.
Concrete dialogs must not be reduced to constructors that merely select a
generic kind, populate a string prompt, and provide a variable-length field
array. A compatibility adapter may temporarily expose an old `DialogWidget`
shape, but it is not the implementation boundary.

### 8.1 Widget Ownership and Composition

The ownership hierarchy is:

```text
AppWidget
└── concrete dialog widget
    └── dialog-owned Grid
        ├── controls
        ├── nested Frame
        │   └── frame-owned Grid
        └── other nested containers
```

Each concrete dialog owns named controls that participate in its behavior.
For example, `CopyDialog` owns `Source`, `Destination`, `Copy`, and `Cancel`.
Its layout refers to those controls, and its `submit` method reads their
state. The generic `Grid` and `Frame` do not know that the operation is a
copy, and `Button` does not know what copying means.

`Frame` is a compositional widget for isolating a sub-concern visually and
semantically. It is not a universal dialog shell. A frame may have a title,
border or separator treatment, and frame-specific padding, and contains one
child widget, normally a `Grid`. A dialog may contain no frames, one frame,
or several nested frames according to its own UX.

This supports, for example:

```text
ProgressDialog
└── Grid
    ├── current item
    ├── progress bar
    ├── transfer statistics
    ├── CollisionFrame
    │   └── Grid
    │       ├── collision explanation
    │       ├── conflicting item
    │       └── collision actions
    └── cancel action
```

It also supports settings grouped by concern:

```text
SettingsDialog
└── Grid
    ├── PanelSettingsFrame
    │   └── Grid of panel checkboxes and dependent controls
    ├── DisplaySettingsFrame
    │   └── Grid of display/status checkboxes
    └── action controls
```

Future option groups must be added as frames or child grids, not by adding
more operation branches to a generic dialog renderer.

### 8.2 Grid Data Model

`Grid` is a recursive layout widget. Its rows and columns use the same track
model; a track's axis is determined by whether it appears in `Rows` or
`Columns`.

The minimal model is:

```go
type TrackKind int

const (
    TrackAuto TrackKind = iota
    TrackFixed
    TrackFraction
)

type Track struct {
    Kind  TrackKind
    Value int // cells for TrackFixed; weight for TrackFraction
}

type GridChild struct {
    Row     int
    Column  int
    RowSpan int
    ColSpan int
    Child   Widget
}

type Grid struct {
    Rows     []Track
    Columns  []Track
    Children []GridChild
}
```

`TrackAuto` is measured from the children occupying the track.
`TrackFixed` reserves an exact number of terminal cells.
`TrackFraction` receives a weighted share of the remaining space. Fractional
tracks work identically on both axes: a column can receive remaining width
and a row can receive remaining height.

There is deliberately no CSS parser, implicit placement algorithm, percentage
track syntax, subgrid, or general-purpose browser layout feature. Children
are placed explicitly. `RowSpan` and `ColSpan` default to one; a span greater
than one is used only when a dialog's content genuinely crosses tracks.

The initial dialog layouts mostly use one column. Two-dimensional grids become
useful inside settings and option frames, where a label/control relationship
or a dependent setting needs aligned columns. A one-column grid is still a
real grid and can contain nested grids or frames.

### 8.3 Go Layout Construction

Go keyed composite literals provide the intended declarative syntax. They
allow nested arrays of typed objects while retaining compile-time checking:

```go
root := &Grid{
    Columns: []Track{
        {Kind: TrackFraction, Value: 1},
    },
    Children: []GridChild{
        {Row: 0, Child: &Label{Text: "Source path"}},
        {Row: 1, Child: d.Source},
        {Row: 2, Child: &Label{Text: "Destination"}},
        {Row: 3, Child: d.Destination},
        {Row: 4, Child: &ButtonRow{
            Buttons: []*Button{d.Copy, d.Cancel},
        }},
    },
}
```

Go assignment is a statement, not an expression. A layout literal cannot
simultaneously assign a nested control to a local variable and insert it into
an array. Concrete dialog constructors therefore create controls first, wire
their handlers, and then construct the layout literal:

```go
d := &CopyDialog{}
d.Source = &TextInput{Value: source}
d.Destination = &TextInput{Value: destination}
d.Copy = &Button{Label: "Copy", OnClick: d.submit}
d.Cancel = &Button{Label: "Cancel", OnClick: d.cancel}
d.Layout = &Grid{
    Children: []GridChild{
        {Row: 0, Child: d.Source},
        {Row: 1, Child: d.Destination},
        {Row: 2, Child: &ButtonRow{
            Buttons: []*Button{d.Copy, d.Cancel},
        }},
    },
}
```

Inline callbacks are appropriate for small local behavior. Named controls and
dialog methods are required when a handler reads or modifies sibling controls.
There is no special binding syntax and no reflection-based layout builder.

### 8.4 Stable Dialog Width

A dialog's width is selected from the available window width, not from the
current input value or from a prompt's changing text. Typing into an input
never resizes its dialog. A dialog may change size when the terminal is
resized or when its explicit state changes, such as a progress operation
entering collision resolution.

Each concrete dialog declares a width profile:

```text
width = clamp(floor(availableWidth * 0.75), minWidth, maxWidth)
```

The result is additionally clamped to the available width. Suggested initial
profiles are:

| Dialog | Minimum | Maximum |
|---|---:|---:|
| Mkdir, Edit, Delete path | 36 | 60 |
| Copy, Move / Rename (selected or path-based) | 48 | 72 |
| Find Files | 52 | 76 |
| Mount, Error | 48 | 80 |
| Settings | 36 | 56 |
| Progress (normal and collision) | 56 | 80 |

These are dialog-level policies, not minimum widths imposed on every child.
The dialog keeps its selected width while controls edit their values. A
`TextInput` scrolls horizontally within its allocation; it does not request a
larger dialog because its value is long. A label or text block truncates or
wraps according to its own rendering contract.

### 8.5 Symmetric Track Allocation

`Grid.Measure` and `Grid.Render` must use the same resolved track allocation.
The algorithm is symmetric for rows and columns:

1. Establish the dialog's stable width and available height.
2. Measure children under provisional constraints.
3. Resolve `TrackFixed` tracks exactly.
4. Resolve `TrackAuto` tracks from the measured children occupying them.
5. Distribute remaining width or height among `TrackFraction` tracks by
   weight.
6. If a child spans tracks, measure it against the combined allocation of
   those tracks and include that requirement when resolving the tracks.
7. Remeasure wrapping children using their final width.
8. Resolve row heights using those final child measurements.
9. Render every child into the exact rectangle produced by the resolved grid.

The parent must never measure one geometry and render another. A child that
wraps at its final width must contribute the resulting height before the
parent places later rows.

If a dimension is larger than the content requires and contains fractional
tracks, the fractional tracks consume the remaining space. This allows, for
example, a settings list or explanatory text area to expand vertically while
the action row remains `TrackAuto`.

### 8.6 Squeezing and Overflow

Squeezing applies when the available dimension is smaller than the sum of
fixed and auto requirements:

1. Fractional tracks first receive zero remaining space.
2. Auto tracks are reduced only where their children support reduced
   allocation.
3. Text blocks rewrap at the reduced width.
4. Labels ellipsize according to their own text policy.
5. Text inputs retain their allocation and horizontally scroll.
6. Fixed tracks are not silently changed.
7. If the required fixed tracks alone cannot fit, the dialog uses its
   explicitly designed narrow state or an application-level viewport policy;
   it does not randomly remove controls or switch all dialogs to one compact
   renderer.

Height squeezing follows the same rules. A row is not inherently one terminal
line: a wrapped `TextBlock`, a nested frame, or a child grid may require
multiple rows. A `TrackFraction` row can absorb extra height and an `Auto` row
can remain content-sized.

### 8.7 Concrete Dialog Layouts

Each dialog owns a layout appropriate to its task.

#### `MkdirDialog`

```text
Grid, one fractional column:
  row 0: Label("Create directory:")
  row 1: TextInput(directory)
  row 2: ButtonRow(Create, Cancel)
```

#### Selected `CopyDialog` and `MoveDialog` (Move / Rename)

```text
Grid, one fractional column:
  row 0: Label("<Copy|Move> <source summary> to:")
  row 1: TextInput(destination)
  row 2: ButtonRow(<Copy|Move>, Cancel)
```

`MoveDialog` handles both moving and renaming: `F2` on a single selected item pre-fills `filepath.Base(src)` (selected initially for fast overwrite typing) and resolves relative paths against `filepath.Dir(src)`; `F6` or bare `mv` pre-fills `OtherDir()`.

#### Path-based `CopyDialog` and `MoveDialog` (Move / Rename)

```text
Grid, one fractional column:
  row 0: Label("Source path")
  row 1: TextInput(source)
  row 2: Label("Destination")
  row 3: TextInput(destination)
  row 4: ButtonRow(<Copy|Move>, Cancel)
```

When triggered with a single source argument (`cp <src>` or `mv <src>`), `source` is pre-filled and focus starts on `destination`.

#### `DeletePathDialog`

```text
Grid, one fractional column:
  row 0: Label("Path to delete")
  row 1: TextInput(path)
  row 2: ButtonRow(Continue, Cancel)
```

#### `DeleteConfirmDialog`

```text
Grid, one fractional column:
  row 0: Text("Delete <source summary>?")
  row 1: ButtonRow(Delete, Cancel)
```

Cancel is initially selected. This is a separate widget from path entry.

#### `EditDialog`

```text
Grid, one fractional column:
  row 0: Label("File path")
  row 1: TextInput(path)
  row 2: ButtonRow(Open, Cancel)
```

#### `MountDialog`

```text
Grid, one fractional column:
  row 0: TextBlock(path interpretation)
  row 1: Label("Guest path")
  row 2: TextInput(guest path)
  row 3: ButtonRow(Mount, Cancel)
```

The explanatory text is a real child whose wrapped height is measured; it is
not discarded by a generic short-dialog mode.

#### `FindFilesDialog`

```text
Grid, one fractional column:
  row 0: TextBlock(search explanation)
  row 1: Label("Find paths")
  row 2: TextInput(path pattern)
  row 3: Label("Find content")
  row 4: TextInput(content query)
  row 5: Label("Maximum results")
  row 6: TextInput(maximum results)
  row 7: ButtonRow(Search, Cancel)
```

#### `SettingsDialog`

```text
Grid, one fractional column:
  row 0: Frame("Panel settings", panel settings grid)
  row 1: Frame("Display settings", display settings grid)
  row 2: ButtonRow(OK, Cancel)
```

The panel settings grid may contain checkbox rows and a dependent numeric
input row. The display settings grid contains the display/status checkboxes.
Additional settings categories become additional frames rather than more
branches in a generic choice dialog.

#### `ErrorDialog`

```text
Grid, one fractional column:
  row 0: TextBlock(error message)
  row 1: ButtonRow(OK)
```

The message controls its wrapped height; the dialog is not modeled as a
one-option choice list.

#### `ProgressDialog`

Normal state:

```text
Grid, one fractional column:
  row 0: Text(current item)
  row 1: ProgressBar
  row 2: TransferStats
  row 3: ButtonRow(Cancel)
```

Collision state:

```text
Grid, one fractional column:
  row 0: Text(current item)
  row 1: ProgressBar
  row 2: TransferStats
  row 3: CollisionFrame
           Grid:
             row 0: Text("File already exists:")
             row 1: Text(conflicting path — full or middle-elided)
             row 2: ButtonRow(Skip, Overwrite, Skip all, Overwrite all, Cancel)
```

`Skip` is initially focused for safety. `ButtonRow` wraps responsively if the terminal is narrow, keeping dialog width steady instead of jumping mid-flight. Collision resolution remains part of the same running operation. The `CollisionFrame` is a nested sub-concern, not a replacement generic choice dialog. Future collision options, such as a checkbox applying the decision to remaining conflicts, belong inside this frame.

### 8.8 Control Callbacks and Raw Input Routing

Controls expose callbacks for semantic events that they own:

```go
type Button struct {
    Label   string
    OnClick func()
}

type TextInput struct {
    Value     string
    OnChanged func(string)
}

type Checkbox struct {
    Label     string
    Checked   bool
    OnToggled func(bool)
}
```

The callback is invoked by the control after it handles the relevant input.
`Button` does not know what its click means, `TextInput` does not know what a
path represents, and `Checkbox` does not know which setting it changes.
Concrete dialogs assign callbacks to dialog methods or small closures:

```go
d.Copy = &Button{Label: "Copy", OnClick: d.submit}
d.Cancel = &Button{Label: "Cancel", OnClick: d.cancel}
```

Containers do not translate semantic events. They only route raw
`input.Event` values to the focused descendant:

```text
Grid/Frame       route raw input to the focused child
ButtonRow        manage button focus and invoke the selected Button
Button           invoke OnClick
TextInput        edit text and invoke OnChanged
Checkbox         toggle state and invoke OnToggled
Concrete dialog  implement operation behavior and validation
```

`Frame.HandleEvent` passes input to its child. `Grid.HandleEvent` sends input
to its focused descendant and handles only layout-level navigation such as
focus movement when appropriate. `ButtonRow` handles button navigation and
activation. A concrete dialog owns the focus order and operation-specific
shortcuts; the grid does not infer a copy, delete, or settings workflow from
coordinates.

Focus is therefore stateful and explicit. A dialog may focus a text input,
button row, checkbox, or nested frame child. `RenderContext.Focused` is
derived from that focus state and passed only to the focused branch.
Unfocused inputs may still render their values but must not show the active
cursor.

### 8.9 Migration Boundary

The current generic `DialogWidget` and any compatibility wrappers are
transitional. Migration should proceed by replacing one production flow at a
time:

1. Introduce and test recursive `Grid` and `Frame` measurement/rendering.
2. Implement concrete `MkdirDialog` and `DeleteConfirmDialog`.
3. Implement concrete path forms for Copy, Move / Rename, Edit, Mount, and
   Find Files.
4. Implement grouped `SettingsDialog` frames.
5. Move progress and collision state into the concrete `ProgressDialog`.
6. Update `AppWidget` to store the dialog as a `ui.Widget` plus the concrete
   result/callback contract.
7. Remove `Kind`, operation-wide action switches, positional `Fields`, and
   generic rendering branches once no callers depend on them.

The migration must preserve panel-free direct-prompt builtin behavior (`cp`,
`mv`, `rm`, `mkdir`, `edit`), path completion/history, cancellation, collision
resume channels, and current keyboard semantics. Visual polish such as dialog
shadow gradients is separate from this decomposition and should follow it, not
determine its layout model.