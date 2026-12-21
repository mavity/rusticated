# Composite TUI & Bottom Gravity

There is **no separate "inline mode"** in Kabibi. From the initial startup prompt through full-screen dual blue file panels, modal dialogs, and the syntax-highlighted editor, `ui.Host` uses one rendering engine over `terminal.CellBuf`.

## 1. Core Widget Contract (`kabibi/ui/widget.go`)

Every widget implements:

- `Measure(c Constraints) Size` — returns desired dimensions for the given constraints.
- `Render(r Rect, ctx RenderContext) (CellBuf, CursorPos)` — renders content and cursor position inside `r`.
- `HandleEvent(ev input.Event) bool` — processes keyboard, mouse, or paste events.

## 2. Initial Humble Stack & Bottom Gravity

Kabibi does **not** switch to the alternate screen (`\x1b[?1049h`), emit padding newlines, or jump to absolute screen coordinates at startup. It anchors where the terminal cursor sits with three vertical regions:

1. **`BlockBanner`** ($H_{\text{banner}}$ rows) — startup diagnostic banner.
2. **`PromptInput`** ($H_{\text{input}} \ge 1$ rows) — default prompt template `\w፧` (fallback `፧`).
3. **Reserved Footer Row** ($H_{\text{footer}} = 1$ row) — reused for completion choices/hints.

### The Three Equations of Bottom Gravity

Let:

- $H_{\text{blocks}}$ = total visual rows of all `s.blocks` at terminal width $W$.
- $E$ (`previouslyEjected`) = monotonic watermark of visual block rows already ejected into native terminal scrollback.
- $H_{\text{chrome}} = H_{\text{input}} + H_{\text{footer}}$ = height of bottom-pinned interactive chrome.
- $H_{\text{budget}} = \max(0, H_{\text{term}} - H_{\text{chrome}})$ = maximum block rows fitting alongside `PromptInput` and the footer.

On every frame, unconditionally:

1. **Watermark advance (eject only when overflowing $H_{\text{term}}$):**
   $$E_{\text{next}} = \max(E,\ H_{\text{blocks}} - H_{\text{budget}})$$
   If $E_{\text{next}} > E$, rows $[E : E_{\text{next}})$ are emitted once via `WriteToScrollback` and $E \leftarrow E_{\text{next}}$. If $H_{\text{blocks}} - E \le H_{\text{budget}}$, nothing is ejected.
2. **Occupied vs. allocated canvas height (gap-first downward gravity):**
   $$H_{\text{unejected}} = H_{\text{blocks}} - E_{\text{next}} \le H_{\text{budget}}$$
   $$H_{\text{occ}} = H_{\text{unejected}} + H_{\text{chrome}} \le H_{\text{term}}$$
   $$H_{\text{alloc}} = \min(H_{\text{term}},\ \max(H_{\text{alloc\_prev}},\ H_{\text{occ}}))$$
   - If `PromptInput` wraps taller and later shrinks (opening a slack gap $G = H_{\text{alloc}} - H_{\text{occ}}$ of blank rows at the bottom), rows `[H_occ : H_alloc)` are cleared incrementally. Subsequent output increases $H_{\text{unejected}}$ and fills $G$ **downward first** with zero scrollback ejection until $H_{\text{occ}}$ reaches $H_{\text{alloc}}$ (and $H_{\text{term}}$) again.
3. **Single-pass span diff (`spanDetect` + `ToANSI(subBuf)`):**
   `ui.Host` copies the rendered `CellBuf` into `currBuf` ($W \times H_{\text{alloc}}$), diffs against `prevBuf` to find the single dirty row span `[lineMin, lineMax]`, moves strictly via relative vertical cursor motion (`\x1b[nA` / `\x1b[nB` / `\r`) from `prevCursorY`, serializes `terminal.NewSubBuf(currBuf, lineMin, lineMax-lineMin+1)` once via `terminal.ToANSI`, positions `(cursorX, cursorY)`, and swaps `currBuf`/`prevBuf` in $O(1)$.

## 3. Animated Artifacts & Blue-Panel Visibility

- **Animated artifacts** (AI tickers, tool spinners, progress bars, live PTY updates) render inside the active block within the diffed `CellBuf`, avoiding intermediate scrollback frames; settled rows eject once when pushed off the top.
- **Blue panels (`Ctrl+O`):** Summoning the dual-pane file manager expands $H_{\text{buf}} = H_{\text{term}}$. Ordinary submitted shell/AI commands hide visible blue panels while running; modal dialogs opened from the inline shell overlay the current viewport without forcing full-screen panel mode after close.
