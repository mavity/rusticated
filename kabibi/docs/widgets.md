# Shared Widgets & Modal Dialogs

Reusable, context-neutral primitives live in `kabibi/ui/widgets` (depending only on `kabibi/ui` and terminal/input primitives—never `dialog`, `app`, `shell`, or `wizard`). Modal dialogs live in `kabibi/ui/dialog`.

## 1. Design Principles

- **Start simple, intervene only when needed:** Upfront operation dialogs (`Copy`, `Move`/`Rename`, `Mkdir`, `Delete`) ask only for essential path fields. Complete `cp`/`mv`/`rm` shell invocations start headlessly; after ~250 ms they escalate into `ProgressDialog`, and mid-operation collisions (without `-f`/`-n`) expand that active `ProgressDialog` **in-place** with `[Overwrite]`, `[Skip]` (default focus), `[Overwrite all]`, `[Skip all]`, `[Cancel]`, pausing the worker until resolved.
- **Self-sufficient without blue panels (smart builtins):** Direct top-level `cp`, `mv` (move + rename), `rm`, `mkdir`, and `edit` entered at the user prompt (never inside loops, pipelines, conditionals, subshells, scripts, or AI tool calls) open inline dialogs over `ModeStack` when required arguments are missing, without force-opening blue panels. `edit <path>` is an all-weather blocking builtin from both the prompt and scripts.
- **Caller-configurable styling:** Default dark-gray theme (`#1A1F26` surface, `#FFD700` gold borders/highlights, `#E5E5E5` text, `#8A95A5` muted); containers own background, border, padding, and title independently.

## 2. `widgets.TextInput` (Unified Editable Input)

Shared by modal dialogs and `shell.PromptInput` (thin compatibility wrapper). No intrinsic single-line vs. multi-line flag—parents own height: dialog `Grid`s pin input rows to `TrackFixed{Value: 1}` (1-row horizontal scrolling with `…` edge indicators), while `Shell` allocates multi-row wrapped height.

- **Callbacks & state:** `Prompt func() string`, `StyleInput func(value string) []terminal.Style`, `Value []rune`, `Cursor`, `Anchor` + `Selecting`, `ScrollCol`/`ScrollRow`, `History` + `HistoryIdx`, `CompleteCandidates func(ctx, CompletionRequest) []CompletionCandidate`, `OnSubmit`, `OnInterrupt`, `AllowNewlines`, `SelectAllOnCtrlA` (`true` in dialogs; `false` in shell where `Ctrl+A` moves to start of line and `Cmd+A`/`Ctrl+Shift+A` select all).
- **Initial default selection:** Dialog fields initialized with defaults pre-select `[0, len(Value))` so typing replaces immediately while `Left`/`Right`/`End` edit in-place.
- **Cross-platform keybindings** (matched on `ev.Code` + `ev.Mod`, never fragile string order):
  - Character & word movement: `Left`/`Right`, `Ctrl+Left`/`Right`, `Alt+Left`/`Right`, `Alt+B`/`F`, `Home`/`End`, `Ctrl+E`, `Super/Meta+Left`/`Right`.
  - Selection: `Shift+Left`/`Right`/`Home`/`End`, `Ctrl+Shift+Left`/`Right`/`Home`/`End`, `Alt+Shift+Left`/`Right`, `Shift+Super/Meta+Left`/`Right`, `Super/Meta+A`, `Ctrl+Shift+A`, `Ctrl+A` (when `SelectAllOnCtrlA`).
  - Clipboard: `github.com/atotto/clipboard` with in-app register fallback; `Ctrl+C`/`X`/`V` and `input.PasteEvent`.

## 3. Other Primitives (`kabibi/ui/widgets`)

- **`Checkbox`** — boolean toggle with label, hotkey, and focus/disabled states.
- **`Button` / `ButtonRow`** — clickable/Enter/hotkey action buttons with clear focused/unfocused/disabled styling.
- **`ProgressBar`** — bounded transfer/progress meter reusing active dialog width.

## 4. Recursive `Grid` & `Frame` Composition

Dialogs own named controls and build explicit layouts using `Grid` and optional `Frame` containers (no CSS parser, no implicit placement, no reflection):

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

- **Ownership:** Each concrete dialog in `kabibi/ui/dialog/dialog.go` (`MkdirDialog`, `RenameDialog`, `CopyDialog`, `MoveDialog`, `DeletePathDialog`, `DeleteConfirmDialog`, `EditDialog`, `MountDialog`, `FindFilesDialog`, `SelectMaskDialog`, `SettingsDialog`, `ErrorDialog`, `ProgressDialog`) constructs its named controls, wires handlers that read sibling controls, then assembles a `Grid`. Generic `Grid`/`Frame`/`Button` carry no operation semantics.
- **Stable dialog width (`stableDialogWidth`):** `availW * 3 / 4`, clamped to `[minWidth, maxWidth]` and to `availW`. Typing never resizes a dialog; it resizes only on terminal resize or an explicit state change (such as `ProgressDialog` expanding for collision controls).
- **Shortage handling:** When fixed tracks plus measured auto tracks exceed the available space, `squeezeAutoTracks` (columns) and `squeezeRowHeights` (rows) shrink the auto tracks to fit.
- **Keyboard routing (`dialogShell`):** A focused `TextInput` receives keys first; otherwise `Tab`/`Down` and `Shift+Tab`/`Up` move focus between controls and `Enter` activates the focused control.
- **Composition:** `Grid`, `Frame`, and each dialog own a reusable `terminal.Terminal` compositor rather than allocating a VT emulator per frame.
