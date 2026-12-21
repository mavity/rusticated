# `CellBuf` & Stateful Terminal Backend

`kabibi/ui/terminal` owns the canonical 2D visual grid (`CellBuf`), minimal ANSI serializer (`ToANSI`), and stateful VT ingestion backend (`Terminal`) built on `github.com/charmbracelet/x/vt`.

## 1. `CellBuf` Model & Double-Wide Runes

- **Canonical visual grid:** Bounded flat slice (`make([]Cell, width * H)`) of `Cell` (`Rune` + 64-bit packed `Style` carrying RGB/default reset flags `CharResetForegroundDefault`/`CharResetBackgroundDefault`, Bold/Dim/Italic/Underline/Blink, `CharWideContinuation`, and `CharSoftWrap`).
- **Double-wide runes (width 2):** Primary cell at column $x$ stores the full-width rune and `Style`; continuation cell at $x+1$ stores rune `0` with `CharWideContinuation` and matching `Style`, and is skipped during `ToANSI` emission to avoid double printing.
- **Visual idempotency:** `ToANSI` guarantees rendering over dirty terminal lines wipes stale trailing characters and style artifacts without emitting redundant whitespace.

## 2. Stateful `Terminal` & Ingestion (`FromANSI`)

- **Single-owner `Terminal`:** Wraps one `vt.Emulator` (not goroutine-safe; callers synchronize externally). `NewTerminal(width, height)` clamps each dimension to $\ge 1$, enables Unicode-core mode, and enables ANSI Line Feed/New Line Mode (`ansi.ModeLineFeedNewLine`, mode 20).
- **Unmodified raw ingestion:** `Write` and `WriteString` pass bytes unchanged so split CSI/OSC sequences, multi-byte UTF-8 graphemes, and in-band mode changes (including `CSI 20 l` resetting LNM) persist across calls. No LF-to-CRLF rewriting or `lastByteWasCR` preprocessor exists.
- **In-place resize:** `Resize(width, height)` resizes the active emulator grid without replaying historical transcripts.
- **Snapshots & alt-screen:** `Snapshot()` returns retained scrollback followed by the active screen with cursor position and `DECTCEM` (`\x1b[?25l`/`\x1b[?25h`) visibility. `IsAltScreen()` lets `Shell` keep transient alt-screen redraws out of scrollback.
- **One-shot helpers:** `FromANSIStringWithCursor` (24-row `Terminal`), `FromANSIString`, and `FromANSI([]string, width)` (CRLF-joined) wrap `Terminal` with single-allocation height calculation ($H = S + 24$ when scrollback count $S > 0$; otherwise scan `Touched()` rows in reverse from 23 to 0).

### Soft-Wrap Classification (`CharSoftWrap`)

Evaluated across row boundaries $Row_N \to Row_{N+1}$; sets `CharSoftWrap` on cell `y * width + (width - 1)`.

- **Character classes:**
  - $\mathcal{S}_{\text{inline}}$: `' '`, `0`, or non-printable inline whitespace (excluding `\r`, `\n`).
  - $\mathcal{C}_{\text{text}}$: Letters ($\mathcal{L}$), Numbers ($\mathcal{N}$), Emoji symbols/modifiers ($\mathcal{S}_o, \mathcal{S}_k$ excluding Box Drawing), and paragraph punctuation `{ ',', '-', '–', '—', '"', '\'', '(', ')', '[', ']', ':', ';', '/', '\\' }`.
- **Hard-break exclusions (if any match → `false`):**
  1. Box Drawing (`U+2500`–`U+257F`) or Block Elements (`U+2580`–`U+259F`) on boundary cells.
  2. Bullet-list prefix on $Row_{N+1}$: $S_0 \in \{ \text{'-'}, \text{'*'}, \text{'•'}, \text{'+'}, \text{'–'}, \text{'—'} \}$, $S_1 \in \mathcal{S}_{\text{inline}}$, $S_2 \notin \mathcal{S}_{\text{inline}}$.
  3. Line divider on $Row_{N+1}$ ($\ge 3$ repeated divider symbols such as `***`, `---`, `===`).
  4. Multi-space indentation or completely blank $Row_{N+1}$.
  5. Sentence-ending `.` on $Row_N$, **unless** flanked by digits ($E_1 \in \text{Digits} \land S_0 \in \text{Digits}$, e.g. `3.` → `1415`).
- **Soft-wrap affirmations (if no exclusion triggered → `true`):**
  - **P1:** $E_0 \in \mathcal{C}_{\text{text}} \land S_0 \in \mathcal{C}_{\text{text}}$.
  - **P2a:** $E_1 \in \mathcal{C}_{\text{text}} \land E_0 \in \mathcal{S}_{\text{inline}} \land S_0 \in \mathcal{C}_{\text{text}}$.
  - **P2b:** $E_0 \in \mathcal{C}_{\text{text}} \land S_0 \in \mathcal{S}_{\text{inline}} \land S_1 \in \mathcal{C}_{\text{text}}$.

## 3. Serialization (`ToANSI`)

Single-pass forward sweep per row $y$ with integer accumulator `pendingSpaces = 0`:

1. **Defer spaces:** If rune is `' '` or `0` and style matches the active style context, increment `pendingSpaces`.
2. **Skip continuations:** Cells flagged `CharWideContinuation` emit nothing.
3. **Flush on token/style transition:** Emit `pendingSpaces` literal `' '` under the preceding active style, reset `pendingSpaces = 0`, emit minimal delta SGR, emit UTF-8 rune bytes, update `currentStyle`.
4. **Row end ($x = W - 1$):**

| Row End Condition | `pendingSpaces` | `\x1b[K` (Clear EOL) | Terminator |
| --- | --- | --- | --- |
| `CharSoftWrap == true` | Flush under active style | Omitted | Omitted (no `\r\n`) |
| `CharSoftWrap == false` (`pendingSpaces > 0`) | Discard | Emitted | `\r\n` |
| `CharSoftWrap == false` (`pendingSpaces == 0`) | N/A | Emitted if style reset needed | `\r\n` |
| Empty row | Discard | Emitted | `\r\n` |

## 4. Live Command Framing & Concurrency

- **Worker-to-UI handoff:** Reader goroutines append raw bytes to a pointer-backed pending buffer (never embedding a mutex inside copied-by-value `CommandBlock`), release the short lock, and call `Host.Invalidate()`. The UI goroutine drains, feeds `Terminal.Write`, resizes, and snapshots.
- **Framing profiles:**
  - *Foreground shell command:* `cols = width`, `rows = max(height - 1, 1)` (preserving 1 reserved footer row).
  - *AI `run` command:* `cols = max(width - 2, 1)`, `rows = min(max(height - 1, 1), 20)` (2-column gutter stripe `┃ `).
- **Logical command terminal:** Built-ins consume TTY status, dimensions, and controlling-terminal input (for cases like `producer | more`) through the execution context without allocating an OS PTY. External executables attach an OS PTY adapter to the same logical session; piped/redirected streams are never promoted to TTYs.
