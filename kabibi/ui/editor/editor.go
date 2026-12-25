package editor

import (
	"os"
	"path/filepath"
	"strings"

	"github.com/alecthomas/chroma/v2"
	"github.com/alecthomas/chroma/v2/lexers"
	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"golang.org/x/text/message"
)

const editorTabWidth = 4

func expandTabs(s string, tabWidth int) string {
	var b strings.Builder
	column := 0
	for _, sp := range splitGraphemeSpans(s) {
		if sp.text == "\t" {
			spaces := tabWidth - (column % tabWidth)
			for i := 0; i < spaces; i++ {
				b.WriteByte(' ')
				column++
			}
		} else {
			b.WriteString(sp.text)
			column += sp.width
		}
	}
	return b.String()
}

// Style identifiers for highlighted spans. Kept as small ints so runs of the
// same colour can be grouped when rendering a row.
const (
	sidDefault = iota
	sidKeyword
	sidString
	sidNumber
	sidComment
	sidFunc
	sidType
	sidOperator
)

type styledSpan struct {
	text string
	sid  int
}

type editorModel struct {
	path     string
	eol      string
	lines    []string
	rawBytes []byte
	rawDirty bool
	encoding EncodingSpec

	cx, cy  int // cursor rune column (snapped to grapheme boundaries), row
	prefCol int // preferred visual column for vertical moves
	top     int // first visible logical line (unwrapped) or visual row (wrapped)
	left    int // horizontal scroll in visual columns

	width, height int
	dirty         bool
	readOnly      bool
	isBinary      bool
	status        string
	confirmQuit   bool
	wrapMode      bool

	roPromptActive bool
	roPromptInput  string
	roPromptMsg    string

	instantSearch  bool
	instantQuery   string
	instantOrigY   int
	instantOrigX   int
	instantOrigHex int

	hexMode       bool
	hexReadOnly   bool
	hexCursor     int
	hexAnchor     int
	hexSel        bool
	hexNibble     int
	hexAsciiFocus bool
	hexTopRow     int

	sel    bool
	ax, ay int // selection anchor

	search        searchState
	scrollFindDir int // +1 forward, -1 backward pending scroll margin for findNext
	modal         *editorModal

	ctx ui.RenderContext

	lexer         chroma.Lexer
	hl            [][]styledSpan
	hlValid       bool
	numberPrinter *message.Printer

	diffHasBase      bool
	diffBaseRaw      []byte
	diffBaseLines    []string
	diffBaseHL       [][]styledSpan
	diffLabel        string
	diffRightLabel   string
	diffDirty        bool
	diffCache        diffComputed
	diffMode         bool
	diffSideBySide   bool
	diffLayoutChosen bool
	diffRow          int
	diffTop          int
	diffLeft         int

	OnCloseFunc func()

	// SaveOnExit saves dirty changes instead of showing the interactive
	// save/discard confirmation when closing.
	SaveOnExit bool
}

type EditorWidget = editorModel

func NewEditor(path string) (*editorModel, error) {
	return newEditor(path)
}

// NewReadOnlyEditor opens a file from disk strictly in read-only mode.
func NewReadOnlyEditor(path string) (*editorModel, error) {
	ed, err := newEditor(path)
	if err != nil {
		return nil, err
	}
	ed.readOnly = true
	return ed, nil
}

// NewReadOnlyContentEditor opens in-memory bytes in read-only mode with syntax
// highlighting derived from displayPath.
func NewReadOnlyContentEditor(displayPath string, data []byte) *editorModel {
	spec, isBinary := detectEncoding(data)
	content := decodeBytes(data, spec)
	eol := "\n"
	if strings.Contains(content, "\r\n") {
		eol = "\r\n"
		content = strings.ReplaceAll(content, "\r\n", "\n")
	}
	lines := strings.Split(content, "\n")
	if len(lines) == 0 {
		lines = []string{""}
	}
	lx := lexers.Match(filepath.Base(displayPath))
	if lx == nil {
		lx = lexers.Fallback
	}
	lx = chroma.Coalesce(lx)
	ed := &editorModel{
		path:          displayPath,
		eol:           eol,
		lines:         lines,
		rawBytes:      append([]byte(nil), data...),
		encoding:      spec,
		lexer:         lx,
		readOnly:      true,
		isBinary:      isBinary,
		hexReadOnly:   true,
		wrapMode:      true,
		numberPrinter: numberPrinterFromEnv(),
	}
	if isBinary {
		ed.hexMode = true
	}
	return ed
}

func newEditor(path string) (*editorModel, error) {
	b, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	fileReadOnly := false
	if err == nil {
		if info, statErr := os.Stat(path); statErr == nil && info.Mode()&0o222 == 0 {
			fileReadOnly = true
		}
	}
	spec, isBinary := detectEncoding(b)
	content := decodeBytes(b, spec)
	eol := "\n"
	if strings.Contains(content, "\r\n") {
		eol = "\r\n"
		content = strings.ReplaceAll(content, "\r\n", "\n")
	}
	lines := strings.Split(content, "\n")
	if len(lines) == 0 {
		lines = []string{""}
	}

	lx := lexers.Match(filepath.Base(path))
	if lx == nil {
		lx = lexers.Fallback
	}
	lx = chroma.Coalesce(lx)

	ed := &editorModel{
		path:          path,
		eol:           eol,
		lines:         lines,
		rawBytes:      append([]byte(nil), b...),
		encoding:      spec,
		lexer:         lx,
		readOnly:      fileReadOnly,
		isBinary:      isBinary,
		hexReadOnly:   true,
		wrapMode:      true,
		numberPrinter: numberPrinterFromEnv(),
	}
	if isBinary {
		ed.hexMode = true
		ed.readOnly = true
	}
	return ed, nil
}

func (e *editorModel) save() error {
	var data []byte
	if e.hexMode && e.rawDirty {
		data = e.rawBytes
	} else {
		content := strings.Join(e.lines, "\n")
		if e.eol == "\r\n" {
			content = strings.ReplaceAll(content, "\n", "\r\n")
		}
		encoded, err := encodeText(content, e.encoding)
		if err != nil {
			return err
		}
		data = encoded
		e.rawBytes = append([]byte(nil), encoded...)
		e.rawDirty = false
	}
	if err := os.WriteFile(e.path, data, 0o644); err != nil {
		return err
	}
	e.dirty = false
	return nil
}

// invalidate marks buffer content as changed for highlighting and dirty state.
func (e *editorModel) invalidate() {
	e.dirty = true
	e.hlValid = false
	e.diffDirty = true
	e.confirmQuit = false
	if e.search.query != "" {
		e.recomputeMatches()
	}
}

// SetDiffBase attaches a comparison base to the editor. Diff mode becomes
// available whenever the buffer differs from this base in Text mode.
func (e *editorModel) SetDiffBase(base []byte, label string) {
	e.SetDiffSides(base, label, "")
}

// SetDiffSides attaches a comparison base with explicit human-readable labels
// for both the left (base) and right (current) sides shown in the diff header bar.
func (e *editorModel) SetDiffSides(base []byte, leftLabel, rightLabel string) {
	if e == nil {
		return
	}
	e.diffHasBase = true
	e.diffBaseRaw = append([]byte(nil), base...)
	e.diffLabel = leftLabel
	e.diffRightLabel = rightLabel
	e.decodeDiffBase()
	e.diffDirty = true
	e.ensureDiff()
}

func (e *editorModel) decodeDiffBase() {
	if !e.diffHasBase {
		e.diffBaseLines = nil
		e.diffBaseHL = nil
		return
	}
	if len(e.diffBaseRaw) == 0 {
		e.diffBaseLines = nil
		e.diffBaseHL = nil
		return
	}
	content := decodeBytes(e.diffBaseRaw, e.encoding)
	content = strings.ReplaceAll(content, "\r\n", "\n")
	e.diffBaseLines = strings.Split(content, "\n")
	e.diffBaseHL = tokenizeLines(e.lexer, e.diffBaseLines)
}

func (e *editorModel) ensureDiff() {
	if !e.diffHasBase {
		e.diffCache = diffComputed{}
		e.diffDirty = false
		return
	}
	if !e.diffDirty {
		return
	}
	e.diffCache = computeDiff(e.diffBaseLines, e.lines)
	e.diffDirty = false
}

// DiffAvailable reports whether Git diff view can be toggled for the current buffer.
func (e *editorModel) DiffAvailable() bool {
	if e == nil || e.hexMode || e.isBinary || !e.diffHasBase {
		return false
	}
	e.ensureDiff()
	return e.diffCache.hasDiff
}

// DiffMode reports whether the editor is currently displaying the Git diff view.
func (e *editorModel) DiffMode() bool {
	return e != nil && e.diffMode && !e.hexMode
}

// EnterDiffMode activates Diff mode when Git diff data is available in Text mode.
func (e *editorModel) EnterDiffMode() bool {
	if e == nil || e.hexMode || e.isBinary || !e.diffHasBase {
		return false
	}
	e.ensureDiff()
	if !e.diffCache.hasDiff {
		return false
	}
	if !e.diffMode {
		e.diffMode = true
		e.diffLeft = 0
		e.diffTop = 0
		e.syncDiffRowFromCursor()
		e.status = ""
	}
	return true
}

// ExitDiffMode leaves Diff mode and restores the cursor line in Text mode.
func (e *editorModel) ExitDiffMode() {
	if e == nil || !e.diffMode {
		return
	}
	e.syncCursorFromDiffRow()
	e.diffMode = false
	e.status = ""
}

func (e *editorModel) useSideBySideDiff() bool {
	if e.diffLayoutChosen {
		return e.diffSideBySide
	}
	return e.width >= 100
}

func (e *editorModel) diffRowCount() int {
	if e.useSideBySideDiff() {
		return len(e.diffCache.sideBySide)
	}
	return len(e.diffCache.unified)
}

func (e *editorModel) syncDiffRowFromCursor() {
	if e.useSideBySideDiff() {
		for i, r := range e.diffCache.sideBySide {
			if r.rightLine == e.cy {
				e.diffRow = i
				return
			}
		}
		for i, r := range e.diffCache.sideBySide {
			if r.rightLine >= e.cy {
				e.diffRow = i
				return
			}
		}
	} else {
		for i, r := range e.diffCache.unified {
			if r.newLine == e.cy {
				e.diffRow = i
				return
			}
		}
		for i, r := range e.diffCache.unified {
			if r.newLine >= e.cy {
				e.diffRow = i
				return
			}
		}
	}
	e.diffRow = 0
}

func (e *editorModel) syncCursorFromDiffRow() {
	if len(e.lines) == 0 {
		return
	}
	target := -1
	if e.useSideBySideDiff() {
		rows := e.diffCache.sideBySide
		if len(rows) > 0 {
			idx := clampInt(e.diffRow, 0, len(rows)-1)
			if rows[idx].rightLine >= 0 {
				target = rows[idx].rightLine
			} else {
				for d := 1; idx-d >= 0 || idx+d < len(rows); d++ {
					if idx+d < len(rows) && rows[idx+d].rightLine >= 0 {
						target = rows[idx+d].rightLine
						break
					}
					if idx-d >= 0 && rows[idx-d].rightLine >= 0 {
						target = rows[idx-d].rightLine
						break
					}
				}
			}
		}
	} else {
		rows := e.diffCache.unified
		if len(rows) > 0 {
			idx := clampInt(e.diffRow, 0, len(rows)-1)
			if rows[idx].newLine >= 0 {
				target = rows[idx].newLine
			} else {
				for d := 1; idx-d >= 0 || idx+d < len(rows); d++ {
					if idx+d < len(rows) && rows[idx+d].newLine >= 0 {
						target = rows[idx+d].newLine
						break
					}
					if idx-d >= 0 && rows[idx-d].newLine >= 0 {
						target = rows[idx-d].newLine
						break
					}
				}
			}
		}
	}
	if target >= 0 {
		e.cy = clampInt(target, 0, len(e.lines)-1)
		e.clampCursor()
	}
}

func (e *editorModel) toggleDiffMode() {
	if e.hexMode || e.isBinary {
		e.status = "Diff mode is not available in Hex mode"
		return
	}
	if !e.diffHasBase {
		e.status = "No Git diff available"
		return
	}
	e.ensureDiff()
	if !e.diffMode {
		if !e.diffCache.hasDiff {
			e.status = "No Git changes to diff"
			return
		}
		e.diffMode = true
		e.diffLeft = 0
		e.diffTop = 0
		e.syncDiffRowFromCursor()
		e.status = ""
		return
	}
	e.syncCursorFromDiffRow()
	e.diffMode = false
	e.status = ""
}

func (e *editorModel) toggleDiffLayout() {
	if !e.diffMode {
		return
	}
	e.syncCursorFromDiffRow()
	cur := e.useSideBySideDiff()
	e.diffLayoutChosen = true
	e.diffSideBySide = !cur
	e.diffLeft = 0
	e.diffTop = 0
	e.syncDiffRowFromCursor()
	if e.diffSideBySide {
		e.status = "Diff layout: Side-by-Side"
	} else {
		e.status = "Diff layout: Unified"
	}
}

func (e *editorModel) jumpDiffHunk(dir int) {
	if !e.diffMode {
		return
	}
	e.ensureDiff()
	hunks := e.diffCache.hunksUni
	if e.useSideBySideDiff() {
		hunks = e.diffCache.hunksSBS
	}
	if len(hunks) == 0 {
		return
	}
	target := hunks[0]
	if dir >= 0 {
		found := false
		for _, h := range hunks {
			if h > e.diffRow {
				target = h
				found = true
				break
			}
		}
		if !found {
			target = hunks[0]
		}
	} else {
		found := false
		for i := len(hunks) - 1; i >= 0; i-- {
			if hunks[i] < e.diffRow {
				target = hunks[i]
				found = true
				break
			}
		}
		if !found {
			target = hunks[len(hunks)-1]
		}
	}
	e.diffRow = target
	e.syncCursorFromDiffRow()
}

func chromaStyleID(tt chroma.TokenType) int {
	switch {
	case tt.InCategory(chroma.Comment):
		return sidComment
	case tt.InCategory(chroma.Keyword):
		return sidKeyword
	case tt.InSubCategory(chroma.LiteralString):
		return sidString
	case tt.InSubCategory(chroma.LiteralNumber):
		return sidNumber
	case tt.InCategory(chroma.Literal):
		return sidString
	case tt == chroma.NameFunction || tt == chroma.NameFunctionMagic:
		return sidFunc
	case tt == chroma.NameClass || tt == chroma.NameNamespace || tt == chroma.KeywordType || tt == chroma.NameBuiltin:
		return sidType
	case tt.InCategory(chroma.Operator):
		return sidOperator
	default:
		return sidDefault
	}
}

func (e *editorModel) ensureHighlight() {
	if e.hlValid {
		return
	}
	e.hl = tokenizeLines(e.lexer, e.lines)
	e.hlValid = true
}

// styleIDsForLine returns a per-rune style-id slice for the given line.
func (e *editorModel) styleIDsForLine(y int) []int {
	return styleIDsForHL(e.lines, e.hl, y)
}

// ---- selection helpers ----

func (e *editorModel) selBounds() (sy, sx, ey, ex int) {
	sy, sx, ey, ex = e.ay, e.ax, e.cy, e.cx
	if sy > ey || (sy == ey && sx > ex) {
		sy, sx, ey, ex = ey, ex, sy, sx
	}
	return
}

func (e *editorModel) lineSelection(y int) (start, end int, has bool) {
	if !e.sel {
		return 0, 0, false
	}
	sy, sx, ey, ex := e.selBounds()
	if sy == ey && sx == ex {
		return 0, 0, false
	}
	if y < sy || y > ey {
		return 0, 0, false
	}
	runes := []rune(e.lines[y])
	start = 0
	if y == sy {
		start = sx
	}
	end = len(runes)
	if y == ey {
		end = ex
	}
	if start < 0 {
		start = 0
	}
	if end > len(runes) {
		end = len(runes)
	}
	return start, end, end > start
}

func (e *editorModel) selectionText() string {
	if e.hexMode {
		return e.hexSelectionText()
	}
	if !e.sel {
		return ""
	}
	sy, sx, ey, ex := e.selBounds()
	if sy == ey {
		runes := []rune(e.lines[sy])
		return string(clampSlice(runes, sx, ex))
	}
	var b strings.Builder
	first := []rune(e.lines[sy])
	b.WriteString(string(clampSlice(first, sx, len(first))))
	b.WriteString("\n")
	for y := sy + 1; y < ey; y++ {
		b.WriteString(e.lines[y])
		b.WriteString("\n")
	}
	last := []rune(e.lines[ey])
	b.WriteString(string(clampSlice(last, 0, ex)))
	return b.String()
}

func clampSlice(r []rune, a, b int) []rune {
	if a < 0 {
		a = 0
	}
	if b > len(r) {
		b = len(r)
	}
	if a > b {
		a = b
	}
	return r[a:b]
}

func (e *editorModel) deleteSelection() {
	if !e.sel {
		return
	}
	sy, sx, ey, ex := e.selBounds()
	firstRunes := []rune(e.lines[sy])
	lastRunes := []rune(e.lines[ey])
	newLine := string(clampSlice(firstRunes, 0, sx)) + string(clampSlice(lastRunes, ex, len(lastRunes)))
	e.lines[sy] = newLine
	if ey > sy {
		e.lines = append(e.lines[:sy+1], e.lines[ey+1:]...)
	}
	e.cy, e.cx = sy, sx
	e.sel = false
	e.invalidate()
}

func (e *editorModel) deleteSelectionIfAny() bool {
	if e.sel {
		sy, sx, ey, ex := e.selBounds()
		if sy != ey || sx != ex {
			e.deleteSelection()
			return true
		}
	}
	e.sel = false
	return false
}

// ---- editing primitives ----

func (e *editorModel) curRunes() []rune { return []rune(e.lines[e.cy]) }

func (e *editorModel) insertRune(r rune) {
	runes := e.curRunes()
	if e.cx > len(runes) {
		e.cx = len(runes)
	}
	runes = append(runes[:e.cx], append([]rune{r}, runes[e.cx:]...)...)
	e.lines[e.cy] = string(runes)
	e.cx++
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
	e.invalidate()
}

func (e *editorModel) insertText(s string) {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	parts := strings.Split(s, "\n")
	for i, part := range parts {
		for _, r := range part {
			e.insertRuneNoHL(r)
		}
		if i < len(parts)-1 {
			e.newlineNoHL()
		}
	}
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
	e.invalidate()
}

func (e *editorModel) insertRuneNoHL(r rune) {
	runes := e.curRunes()
	if e.cx > len(runes) {
		e.cx = len(runes)
	}
	runes = append(runes[:e.cx], append([]rune{r}, runes[e.cx:]...)...)
	e.lines[e.cy] = string(runes)
	e.cx++
}

func (e *editorModel) newlineNoHL() {
	runes := e.curRunes()
	if e.cx > len(runes) {
		e.cx = len(runes)
	}
	left := string(runes[:e.cx])
	right := string(runes[e.cx:])
	e.lines[e.cy] = left
	rest := append([]string{right}, e.lines[e.cy+1:]...)
	e.lines = append(e.lines[:e.cy+1], rest...)
	e.cy++
	e.cx = 0
}

func (e *editorModel) newline() {
	e.newlineNoHL()
	e.prefCol = 0
	e.invalidate()
}

func (e *editorModel) backspace() {
	if e.cx > 0 {
		prev := prevGraphemeRuneIndex(e.lines[e.cy], e.cx)
		runes := e.curRunes()
		runes = append(runes[:prev], runes[e.cx:]...)
		e.lines[e.cy] = string(runes)
		e.cx = prev
	} else if e.cy > 0 {
		prev := []rune(e.lines[e.cy-1])
		e.cx = len(prev)
		e.lines[e.cy-1] = string(prev) + e.lines[e.cy]
		e.lines = append(e.lines[:e.cy], e.lines[e.cy+1:]...)
		e.cy--
	}
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
	e.invalidate()
}

func (e *editorModel) deleteForward() {
	runes := e.curRunes()
	if e.cx < len(runes) {
		next := nextGraphemeRuneIndex(e.lines[e.cy], e.cx)
		runes = append(runes[:e.cx], runes[next:]...)
		e.lines[e.cy] = string(runes)
	} else if e.cy < len(e.lines)-1 {
		e.lines[e.cy] = e.lines[e.cy] + e.lines[e.cy+1]
		e.lines = append(e.lines[:e.cy+1], e.lines[e.cy+2:]...)
	}
	e.invalidate()
}

// ---- movement ----

func (e *editorModel) clampCursor() {
	if len(e.lines) == 0 {
		e.lines = []string{""}
	}
	if e.cy < 0 {
		e.cy = 0
	}
	if e.cy > len(e.lines)-1 {
		e.cy = len(e.lines) - 1
	}
	n := len([]rune(e.lines[e.cy]))
	if e.cx < 0 {
		e.cx = 0
	}
	if e.cx > n {
		e.cx = n
	}
	e.cx = snapRuneIndexToGrapheme(e.lines[e.cy], e.cx)
}

func (e *editorModel) startSelectIfNeeded(extend bool) {
	if extend {
		if !e.sel {
			e.sel = true
			e.ay, e.ax = e.cy, e.cx
		}
	} else {
		e.sel = false
	}
}

func (e *editorModel) moveLeft(extend bool) {
	e.startSelectIfNeeded(extend)
	if e.cx > 0 {
		e.cx = prevGraphemeRuneIndex(e.lines[e.cy], e.cx)
	} else if e.cy > 0 {
		e.cy--
		e.cx = len([]rune(e.lines[e.cy]))
	}
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
}

func (e *editorModel) moveRight(extend bool) {
	e.startSelectIfNeeded(extend)
	n := len(e.curRunes())
	if e.cx < n {
		e.cx = nextGraphemeRuneIndex(e.lines[e.cy], e.cx)
	} else if e.cy < len(e.lines)-1 {
		e.cy++
		e.cx = 0
	}
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
}

func (e *editorModel) moveVertical(delta int, extend bool) {
	e.startSelectIfNeeded(extend)
	if e.wrapMode && e.width > 0 {
		_, textW, _, _ := e.prepareView()
		rows, _, curRow, curCol := e.buildWrappedRows(textW)
		if len(rows) > 0 {
			targetRow := curRow + delta
			if targetRow < 0 {
				targetRow = 0
			}
			if targetRow >= len(rows) {
				targetRow = len(rows) - 1
			}
			vr := rows[targetRow]
			e.cy = vr.lineIdx
			targetVis := vr.cellStart + curCol
			if e.prefCol >= 0 {
				targetVis = vr.cellStart + min(e.prefCol, max(0, vr.cellEnd-vr.cellStart))
			}
			e.cx = runeIndexForVisualCol(e.lines[e.cy], targetVis)
			return
		}
	}
	e.cy += delta
	if e.cy < 0 {
		e.cy = 0
	}
	if e.cy > len(e.lines)-1 {
		e.cy = len(e.lines) - 1
	}
	e.cx = runeIndexForVisualCol(e.lines[e.cy], e.prefCol)
}

func (e *editorModel) moveHome(extend bool) {
	e.startSelectIfNeeded(extend)
	e.cx = 0
	e.prefCol = 0
}

func (e *editorModel) moveEnd(extend bool) {
	e.startSelectIfNeeded(extend)
	e.cx = len(e.curRunes())
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
}

func isWordRune(r rune) bool {
	return r == '_' || (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r > 127
}

func (e *editorModel) moveWord(dir int, extend bool) {
	e.startSelectIfNeeded(extend)
	runes := e.curRunes()
	if dir > 0 {
		for e.cx < len(runes) && !isWordRune(runes[e.cx]) {
			e.cx++
		}
		for e.cx < len(runes) && isWordRune(runes[e.cx]) {
			e.cx++
		}
	} else {
		for e.cx > 0 && !isWordRune(runes[e.cx-1]) {
			e.cx--
		}
		for e.cx > 0 && isWordRune(runes[e.cx-1]) {
			e.cx--
		}
	}
	e.cx = snapRuneIndexToGrapheme(e.lines[e.cy], e.cx)
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
}

func (e *editorModel) selectAll() {
	e.sel = true
	e.ay, e.ax = 0, 0
	e.cy = len(e.lines) - 1
	e.cx = len([]rune(e.lines[e.cy]))
}

func (e *editorModel) triggerClose() {
	if e.OnCloseFunc != nil {
		e.OnCloseFunc()
	}
}

// Measure implements ui.Widget.
func (e *editorModel) Measure(c ui.Constraints) ui.Size {
	w := c.MaxW
	if w <= 0 {
		w = e.width
	}
	if w <= 0 {
		w = 80
	}
	h := c.MaxH
	if h <= 0 {
		h = e.height
	}
	if h <= 0 {
		h = 24
	}
	return ui.Size{W: w, H: h}
}

// Render implements ui.Widget by rendering the editor view as ANSI text.
func (e *editorModel) Render(r terminal.Rect, ctx ui.RenderContext) string {
	e.ctx = ctx
	if r.W > 0 {
		e.width = r.W
	}
	if r.H > 0 {
		e.height = r.H
	}
	if e.width <= 0 || e.height <= 0 {
		return ui.ANSIFrame(terminal.NewCellBuf(0, 0), ui.CursorPos{})
	}
	if len(e.lines) == 0 {
		e.lines = []string{""}
	}

	out := terminal.NewCellBuf(e.width, e.height)
	bgStyle := terminal.NewStyle(colorWhite, editorBgColor, 0)
	out.Fill(terminal.Rect{X: 0, Y: 0, W: e.width, H: e.height}, terminal.Cell{Grapheme: " ", Style: bgStyle})

	e.renderTitleBar(&out)

	contentRows := max(0, e.height-2)
	var cursor ui.CursorPos
	docFocused := ctx.Focused && e.modal == nil

	if e.hexMode {
		cursor = e.renderHex(&out, contentRows, docFocused)
	} else if e.diffMode {
		e.ensureHighlight()
		e.ensureDiff()
		e.renderDiffHeaderBar(&out)
		diffRows := max(0, contentRows-1)
		cursor = e.renderDiff(&out, diffRows, docFocused)
	} else {
		e.ensureHighlight()
		gutterW, textW, contentRows, curVis := e.prepareView()
		if e.wrapMode {
			cursor = e.renderWrappedText(&out, gutterW, textW, contentRows, docFocused)
		} else {
			gutterBgStyle := terminal.NewStyle(colorGutterFg, colorGutterBg, 0)
			gutterCurStyle := terminal.NewStyle(colorGutterCurFg, colorGutterBg, terminal.CharBold)
			scrollStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
			thumbStart, thumbEnd := scrollbarThumb(len(e.lines), contentRows, e.top)
			for row := 0; row < contentRows && row+1 < e.height-1; row++ {
				out.Fill(terminal.Rect{X: 0, Y: row + 1, W: gutterW, H: 1}, terminal.Cell{Grapheme: " ", Style: gutterBgStyle})
				lineIndex := e.top + row
				if lineIndex < len(e.lines) {
					lineNumber := e.formatNumber(lineIndex + 1)
					lnStyle := gutterBgStyle
					if lineIndex == e.cy {
						lnStyle = gutterCurStyle
					}
					drawEditorText(&out, gutterW-stringDisplayWidth(lineNumber)-1, row+1, lineNumber, gutterW, lnStyle)
					e.drawDocumentRow(&out, row+1, lineIndex, textW, curVis)
				}
				scroll := "│"
				if row >= thumbStart && row < thumbEnd {
					scroll = "█"
				}
				drawEditorText(&out, e.width-1, row+1, scroll, 1, scrollStyle)
			}
			cursorY := e.cy - e.top + 1
			cursorX := gutterW + curVis - e.left
			if docFocused && cursorX >= gutterW && cursorX < e.width-1 && cursorY > 0 && cursorY < e.height-1 {
				cursor = ui.CursorPos{X: cursorX, Y: cursorY, Visible: true}
			}
		}
	}

	e.renderStatusBar(&out)
	if sbCur, ok := e.statusBarCursorPos(); ok && docFocused {
		cursor = sbCur
	}

	if e.confirmQuit && e.modal == nil {
		e.openSaveConfirmModal()
	}
	if e.modal != nil {
		modalCursor := e.modal.renderOverlay(&out, ctx)
		if modalCursor.Visible {
			cursor = modalCursor
		} else {
			cursor = ui.CursorPos{}
		}
	}
	return ui.ANSIFrame(out, cursor)
}

// HandleEvent implements ui.Widget.
func (e *editorModel) HandleEvent(ev input.Event) bool {
	if e == nil {
		return false
	}
	switch k := ev.(type) {
	case input.KeyPressEvent:
		e.handleKeyEvent(k)
		return true
	case *input.KeyPressEvent:
		if k == nil {
			return false
		}
		return e.HandleEvent(*k)
	case input.PasteEvent:
		if e.modal != nil {
			return e.modal.handleEvent(k)
		}
		if !e.ensureWritable() {
			return true
		}
		if e.hexMode || e.diffMode {
			return true
		}
		e.deleteSelectionIfAny()
		e.insertText(string(k))
		e.clampCursor()
		return true
	case *input.PasteEvent:
		if k == nil {
			return false
		}
		return e.HandleEvent(*k)
	}
	return false
}

var _ ui.Widget = (*editorModel)(nil)

func (e *editorModel) pageRows() int {
	r := e.height - 2
	if r < 1 {
		r = 1
	}
	return r
}

func (e *editorModel) View() string {
	e.ensureHighlight()
	w, h := e.width, e.height
	if w <= 0 || h <= 0 {
		return ""
	}
	_, textW, contentRows, curVis := e.prepareView()
	rows := []string{e.titleText(w)}
	for r := 0; r < contentRows; r++ {
		y := e.top + r
		line := strings.Repeat(" ", w)
		if y < len(e.lines) {
			line = e.renderRow(y, textW, curVis)
		}
		rows = append(rows, line)
	}
	if h > 1 {
		rows = append(rows, e.statusText(w))
	}
	return strings.Join(rows, "\n")
}

func (e *editorModel) renderRow(y, textW, curVis int) string {
	cells := e.visualLine(y)
	var b strings.Builder
	for col := 0; col < textW; col++ {
		idx := e.left + col
		if idx >= 0 && idx < len(cells) {
			if cells[idx].cont {
				continue
			}
			if cells[idx].grapheme != "" {
				b.WriteString(cells[idx].grapheme)
				continue
			}
		}
		b.WriteByte(' ')
	}
	return b.String()
}
