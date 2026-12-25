package editor

import (
	"bytes"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"golang.org/x/text/language"
	"golang.org/x/text/message"
)

func renderEditorToBuf(t *testing.T, ed *editorModel, w, h int) (terminal.CellBuf, ui.CursorPos) {
	t.Helper()
	ansiOut := ed.Render(terminal.Rect{W: w, H: h}, ui.RenderContext{Focused: true})
	frame, cursor, extent, err := terminal.NewTerminal(w, h).RenderANSIForComposition(ansiOut, w, h)
	if err != nil {
		t.Fatalf("RenderANSIForComposition: %v", err)
	}
	buf := terminal.NewCellBuf(w, extent)
	copy(buf.Cells(), frame.Cells()[:extent*w])
	return buf, cursor
}

func rowText(buf terminal.CellBuf, y int) string {
	var b strings.Builder
	for x := 0; x < buf.Width; x++ {
		g := buf.Get(x, y).Grapheme
		if g == "" {
			continue
		}
		b.WriteString(g)
	}
	return b.String()
}

func TestEditorNaturalAndMacOSShortcuts(t *testing.T) {
	ed := &editorModel{lines: []string{"alpha beta gamma", "second line"}, encoding: defaultUTF8Encoding()}
	ed.width, ed.height = 40, 10
	ed.cx = len([]rune(ed.lines[0]))

	// Ctrl+Shift+Left selects "gamma"
	editorKey(ed, input.KeyLeft, input.ModCtrl|input.ModShift, "")
	if got, want := ed.selectionText(), "gamma"; got != want {
		t.Fatalf("Ctrl+Shift+Left selection = %q, want %q", got, want)
	}
	// Ctrl+Backspace deletes selection, then deletes previous word "beta "
	editorKey(ed, input.KeyBackspace, input.ModCtrl, "")
	if got, want := ed.lines[0], "alpha beta "; got != want {
		t.Fatalf("after 1st Ctrl+Backspace = %q, want %q", got, want)
	}
	editorKey(ed, input.KeyBackspace, input.ModCtrl, "")
	if got, want := ed.lines[0], "alpha "; got != want {
		t.Fatalf("after 2nd Ctrl+Backspace = %q, want %q", got, want)
	}

	// Option+Left (macOS) jumps to start of "alpha" and Ctrl+Delete deletes it
	editorKey(ed, input.KeyLeft, input.ModAlt, "")
	if ed.cx != 0 {
		t.Fatalf("Alt+Left cx = %d, want 0", ed.cx)
	}
	editorKey(ed, input.KeyDelete, input.ModCtrl, "")
	if got, want := ed.lines[0], " "; got != want {
		t.Fatalf("after Ctrl+Delete = %q, want %q", got, want)
	}

	// Shift+PgDown selects to bottom line
	ed.lines = []string{"line1", "line2", "line3", "line4"}
	ed.cy, ed.cx, ed.sel = 0, 0, false
	editorKey(ed, input.KeyPgDown, input.ModShift, "")
	if !ed.sel || ed.cy != 3 {
		t.Fatalf("Shift+PgDown sel=%v cy=%d, want sel=true cy=3", ed.sel, ed.cy)
	}

	// Cmd+Right / Cmd+Backspace (macOS)
	ed.lines = []string{"hello world"}
	ed.cy, ed.cx, ed.sel = 0, 0, false
	editorKey(ed, input.KeyRight, input.ModSuper, "")
	if ed.cx != len([]rune("hello world")) {
		t.Fatalf("Cmd+Right cx = %d, want end", ed.cx)
	}
	editorKey(ed, input.KeyBackspace, input.ModSuper, "")
	if ed.lines[0] != "" {
		t.Fatalf("Cmd+Backspace line = %q, want empty", ed.lines[0])
	}
}

func TestEditorGraphemeClusterMovementAndDeletion(t *testing.T) {
	// Combining mark "e\u0301" (2 runes, 1 grapheme) + ZWJ family emoji (7 runes, 1 grapheme)
	family := "👨‍👩‍👧‍👦"
	combining := "e\u0301"
	line := "a" + combining + family + "z"
	ed := &editorModel{lines: []string{line}, encoding: defaultUTF8Encoding()}

	editorKey(ed, input.KeyRight, 0, "") // past 'a'
	editorKey(ed, input.KeyRight, 0, "") // past 'e\u0301'
	wantAfterCombining := len([]rune("a" + combining))
	if ed.cx != wantAfterCombining {
		t.Fatalf("after moving right past combining mark cx = %d, want %d", ed.cx, wantAfterCombining)
	}
	editorKey(ed, input.KeyRight, 0, "") // past family ZWJ
	wantAfterFamily := len([]rune("a" + combining + family))
	if ed.cx != wantAfterFamily {
		t.Fatalf("after moving right past ZWJ emoji cx = %d, want %d", ed.cx, wantAfterFamily)
	}
	// Backspace deletes the entire ZWJ emoji cluster in one keypress
	editorKey(ed, input.KeyBackspace, 0, "")
	if got, want := ed.lines[0], "a"+combining+"z"; got != want {
		t.Fatalf("after Backspace on ZWJ emoji = %q, want %q", got, want)
	}
	// visualLine stores combining cluster in one cell
	cells := ed.visualLine(0)
	if len(cells) != 3 || cells[1].grapheme != combining {
		t.Fatalf("visualLine cells = %+v, want 3 cells with combining cluster at index 1", cells)
	}
}

func TestEditorWrapModeToggleAndVisualNavigation(t *testing.T) {
	ed := &editorModel{
		lines:    []string{"abcdefghij1234567890", "second"},
		encoding: defaultUTF8Encoding(),
		width:    16,
		height:   8,
	}
	// Toggle wrap mode with Alt+Z
	editorKey(ed, 'z', input.ModAlt, "")
	if !ed.wrapMode {
		t.Fatal("Alt+Z did not enable wrapMode")
	}
	_, textW, _, _ := ed.prepareView()
	rows, _, _, _ := ed.buildWrappedRows(textW)
	if len(rows) < 3 {
		t.Fatalf("expected wrapped rows >= 3 for narrow width, got %d", len(rows))
	}
	// Down moves to second sub-row of line 0 rather than jumping to line 1
	editorKey(ed, input.KeyDown, 0, "")
	if ed.cy != 0 || ed.cx == 0 {
		t.Fatalf("Down in wrapMode moved to cy=%d cx=%d, want cy=0 cx>0", ed.cy, ed.cx)
	}
	buf, _ := renderEditorToBuf(t, ed, 16, 8)
	if !strings.Contains(rowText(buf, 1), "abcd") {
		t.Fatalf("wrapped row 1 = %q, want prefix of line 0", rowText(buf, 1))
	}
}

func TestEditorHexModeReadOnlyAndOverwrite(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "data.bin")
	orig := []byte{0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0x01, 0x02}
	if err := os.WriteFile(path, orig, 0o644); err != nil {
		t.Fatal(err)
	}
	ed, err := NewEditor(path)
	if err != nil {
		t.Fatal(err)
	}
	if !ed.hexMode || !ed.hexReadOnly {
		t.Fatalf("binary file opened with hexMode=%v hexReadOnly=%v, want true/true", ed.hexMode, ed.hexReadOnly)
	}

	// Editing while read-only triggers firebrick red prompt; typing wrong text + Enter keeps R/O
	editorKey(ed, '4', 0, "4")
	if ed.rawBytes[0] != 0x48 || ed.dirty || !ed.roPromptActive {
		t.Fatalf("read-only hex mode state: byte=0x%02X dirty=%v roPromptActive=%v", ed.rawBytes[0], ed.dirty, ed.roPromptActive)
	}
	roBuf, roCur := renderEditorToBuf(t, ed, 80, 10)
	if roBuf.Get(0, 9).Style.Background() != colorFirebrickBg {
		t.Fatalf("read-only prompt status bar bg = #%06X, want #%06X", roBuf.Get(0, 9).Style.Background(), colorFirebrickBg)
	}
	if !strings.Contains(rowText(roBuf, 9), "type 'edit' + Enter to unlock:") {
		t.Fatalf("read-only prompt = %q, want \"type 'edit' + Enter to unlock:\"", rowText(roBuf, 9))
	}
	if !roCur.Visible || roCur.Y != 9 {
		t.Fatalf("read-only prompt cursor = %+v, want visible on status row 9", roCur)
	}
	editorKey(ed, 'n', 0, "n")
	editorKey(ed, 'o', 0, "o")
	editorKey(ed, input.KeyEnter, 0, "")
	if !ed.hexReadOnly || ed.roPromptActive {
		t.Fatalf("wrong unlock text changed hexReadOnly=%v roPromptActive=%v", ed.hexReadOnly, ed.roPromptActive)
	}

	// Trigger prompt again and type "edit" + Enter to unlock overwrite mode
	editorKey(ed, '4', 0, "4")
	for _, r := range "edit" {
		editorKey(ed, r, 0, string(r))
	}
	roBuf2, roCur2 := renderEditorToBuf(t, ed, 80, 10)
	if !strings.HasSuffix(strings.TrimRight(rowText(roBuf2, 9), " "), "type 'edit' + Enter to unlock: edit") {
		t.Fatalf("status bar while typing edit = %q, want right-aligned unlock prompt", rowText(roBuf2, 9))
	}
	if !roCur2.Visible || roCur2.Y != 9 {
		t.Fatalf("cursor while typing edit = %+v, want visible on status row 9", roCur2)
	}
	editorKey(ed, input.KeyEnter, 0, "")
	if ed.hexReadOnly {
		t.Fatal("typing 'edit' + Enter did not unlock hex overwrite mode")
	}
	editorKey(ed, '4', 0, "4")
	editorKey(ed, '1', 0, "1")
	if ed.rawBytes[0] != 0x41 || len(ed.rawBytes) != len(orig) {
		t.Fatalf("hex overwrite produced byte=0x%02X len=%d, want 0x41 len=%d", ed.rawBytes[0], len(ed.rawBytes), len(orig))
	}
	if ed.hexCursor != 1 {
		t.Fatalf("hexCursor = %d, want 1 after two nibbles", ed.hexCursor)
	}

	// Tab to ASCII pane and overwrite byte 1 ('e' -> 'Z')
	editorKey(ed, input.KeyTab, 0, "")
	editorKey(ed, 'Z', 0, "Z")
	if ed.rawBytes[1] != 'Z' {
		t.Fatalf("ASCII overwrite byte 1 = 0x%02X, want 'Z'", ed.rawBytes[1])
	}

	// Save writes exact raw bytes
	if err := ed.save(); err != nil {
		t.Fatal(err)
	}
	saved, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if saved[0] != 'A' || saved[1] != 'Z' || len(saved) != len(orig) {
		t.Fatalf("saved hex bytes = %x, want prefix 415a len %d", saved, len(orig))
	}

	buf, _ := renderEditorToBuf(t, ed, 80, 10)
	if !strings.Contains(rowText(buf, 1), "00000000:") {
		t.Fatalf("hex render row 1 = %q, want address prefix", rowText(buf, 1))
	}
}

func TestEditorFindReplaceAndJumpTargets(t *testing.T) {
	ed := &editorModel{
		lines:    []string{"foo bar foo", "hello world", "foo_bar baz"},
		eol:      "\n",
		encoding: defaultUTF8Encoding(),
		width:    60,
		height:   12,
	}

	// Find with whole word
	ed.search = searchState{query: "foo", wholeWord: true}
	if !ed.findNext(1) {
		t.Fatal("findNext did not find whole-word match")
	}
	if len(ed.search.matches) != 2 {
		t.Fatalf("whole-word matches = %d, want 2 (excluding foo_bar)", len(ed.search.matches))
	}

	// Replace all
	ed.search.replace = "qux"
	if n := ed.replaceAll(); n != 2 {
		t.Fatalf("replaceAll = %d, want 2", n)
	}
	if ed.lines[0] != "qux bar qux" || ed.lines[2] != "foo_bar baz" {
		t.Fatalf("lines after replaceAll = %#v", ed.lines)
	}

	// Jump to line:col
	if err := ed.jumpTo("2:7"); err != nil {
		t.Fatalf("jumpTo(2:7): %v", err)
	}
	if ed.cy != 1 || ed.cx != 6 {
		t.Fatalf("jumpTo(2:7) -> (%d,%d), want (1,6)", ed.cy, ed.cx)
	}

	// Jump to linear character offset (@12 -> start of line 2 "hello world")
	if err := ed.jumpTo("@12"); err != nil {
		t.Fatalf("jumpTo(@12): %v", err)
	}
	if ed.cy != 1 || ed.cx != 0 {
		t.Fatalf("jumpTo(@12) -> (%d,%d), want (1,0)", ed.cy, ed.cx)
	}

	// Jump to linear byte offset (0x0C == 12)
	if err := ed.jumpTo("0x0C"); err != nil {
		t.Fatalf("jumpTo(0x0C): %v", err)
	}
	if ed.cy != 1 || ed.cx != 0 {
		t.Fatalf("jumpTo(0x0C) -> (%d,%d), want (1,0)", ed.cy, ed.cx)
	}
}

func TestEditorEncodingAutoDetectReopenAndBadge(t *testing.T) {
	// UTF-16LE with BOM
	utf16Spec, _ := findEncodingByID("utf-16le")
	utf16Bytes, err := encodeText("héllo\nworld", utf16Spec)
	if err != nil {
		t.Fatal(err)
	}
	// Prepend UTF-16LE BOM
	withBOM := append([]byte{0xFF, 0xFE}, utf16Bytes...)
	dir := t.TempDir()
	path := filepath.Join(dir, "u16.txt")
	if err := os.WriteFile(path, withBOM, 0o644); err != nil {
		t.Fatal(err)
	}
	ed, err := NewEditor(path)
	if err != nil {
		t.Fatal(err)
	}
	if ed.encoding.ID != "utf-16le" {
		t.Fatalf("detected encoding = %q, want utf-16le", ed.encoding.ID)
	}
	if ed.lines[0] != "héllo" {
		t.Fatalf("decoded line 0 = %q, want %q", ed.lines[0], "héllo")
	}

	// Prominent non-UTF-8 badge appears in title bar & status bar
	buf, _ := renderEditorToBuf(t, ed, 80, 10)
	if !strings.Contains(rowText(buf, 0), "UTF-16LE") {
		t.Fatalf("title bar %q missing prominent UTF-16LE badge", rowText(buf, 0))
	}
	if !strings.Contains(rowText(buf, 9), "UTF-16LE") {
		t.Fatalf("status bar %q missing UTF-16LE indicator", rowText(buf, 9))
	}

	// CP437 reopen
	cp437Spec, _ := findEncodingByID("cp437")
	cpBytes, err := encodeText("╔══╗", cp437Spec)
	if err != nil {
		t.Fatal(err)
	}
	ed2 := &editorModel{rawBytes: cpBytes, lines: []string{""}, encoding: defaultUTF8Encoding()}
	ed2.reopenWithEncoding(cp437Spec)
	if ed2.lines[0] != "╔══╗" {
		t.Fatalf("reopenWithEncoding(cp437) = %q, want %q", ed2.lines[0], "╔══╗")
	}
	if bytes.Equal(cpBytes, []byte("╔══╗")) {
		t.Fatal("expected CP437 bytes to differ from UTF-8")
	}
}

func TestEditorCloseShortcutsAndSavePopupModal(t *testing.T) {
	for _, tc := range []struct {
		name string
		code rune
		mod  input.KeyMod
	}{
		{name: "ctrl+w", code: 'w', mod: input.ModCtrl},
		{name: "ctrl+q", code: 'q', mod: input.ModCtrl},
		{name: "f10", code: input.KeyF10},
		{name: "alt+x", code: 'x', mod: input.ModAlt},
	} {
		t.Run(tc.name, func(t *testing.T) {
			closed := false
			ed := &editorModel{lines: []string{"clean"}, encoding: defaultUTF8Encoding(), OnCloseFunc: func() { closed = true }}
			editorKey(ed, tc.code, tc.mod, "")
			if !closed {
				t.Fatalf("%s did not close clean editor", tc.name)
			}
		})
	}

	// Dirty editor opens a centered popup modal instead of a status-bar prompt
	ed := &editorModel{lines: []string{"unsaved"}, dirty: true, encoding: defaultUTF8Encoding()}
	editorKey(ed, 'w', input.ModCtrl, "")
	if ed.modal == nil || !ed.confirmQuit {
		t.Fatal("Ctrl+W on dirty editor did not open save confirmation modal")
	}
	buf, _ := renderEditorToBuf(t, ed, 70, 14)
	var all strings.Builder
	for y := 0; y < buf.Height; y++ {
		all.WriteString(rowText(buf, y))
		all.WriteByte('\n')
	}
	if !strings.Contains(all.String(), "Unsaved Changes") {
		t.Fatalf("rendered modal missing title:\n%s", all.String())
	}
}

func TestEditorPaletteWCAGContrast(t *testing.T) {
	contrast := func(fg, bg terminal.Color) float64 {
		lum := func(c terminal.Color) float64 {
			ch := func(shift uint) float64 {
				v := float64((uint32(c)>>shift)&0xFF) / 255.0
				if v <= 0.04045 {
					return v / 12.92
				}
				return math.Pow((v+0.055)/1.055, 2.4)
			}
			return 0.2126*ch(16) + 0.7152*ch(8) + 0.0722*ch(0)
		}
		l1, l2 := lum(fg), lum(bg)
		if l1 < l2 {
			l1, l2 = l2, l1
		}
		return (l1 + 0.05) / (l2 + 0.05)
	}

	pairs := []struct {
		name string
		fg   terminal.Color
		bg   terminal.Color
	}{
		{"title", colorTitleFg, colorTitleBg},
		{"status", colorStatusFg, colorStatusBg},
		{"status-hint", colorStatusHint, colorStatusBg},
		{"status-gold", colorStatusGold, colorStatusBg},
		{"firebrick-ro", colorFirebrickFg, colorFirebrickBg},
		{"gutter", colorGutterFg, colorGutterBg},
		{"gutter-current", colorGutterCurFg, colorGutterBg},
		{"comment", editorForeground[sidComment], editorBgColor},
		{"default", editorForeground[sidDefault], editorBgColor},
		{"keyword", editorForeground[sidKeyword], editorBgColor},
		{"string", editorForeground[sidString], editorBgColor},
		{"number", editorForeground[sidNumber], editorBgColor},
		{"func", editorForeground[sidFunc], editorBgColor},
		{"type", editorForeground[sidType], editorBgColor},
		{"operator", editorForeground[sidOperator], editorBgColor},
		{"selection", editorSelFg, editorSelBg},
		{"match", colorMatchFg, colorMatchBg},
		{"active-match", colorMatchFg, colorActiveMatBg},
		{"warn-badge", colorBadgeWarnFg, colorBadgeWarnBg},
		{"info-badge", colorBadgeInfoFg, colorBadgeInfoBg},
		{"modal", colorModalText, colorModalBg},
	}

	for _, p := range pairs {
		if r := contrast(p.fg, p.bg); r < 4.5 {
			t.Errorf("%s contrast ratio = %.2f (fg=#%06X bg=#%06X), want >= 4.5", p.name, r, uint32(p.fg), uint32(p.bg))
		}
	}
}

func TestEditorStatusBarLayoutGutterF1AndInstantSearch(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "main.go")
	if err := os.WriteFile(path, []byte("package main\nfunc main() {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	ed, err := NewEditor(path)
	if err != nil {
		t.Fatal(err)
	}
	ed.cy = 1
	ed.cx = 5

	buf, _ := renderEditorToBuf(t, ed, 80, 10)
	// Gutter has darker navy background and current line (row 2 -> line 2) is bright yellow
	if buf.Get(0, 1).Style.Background() != colorGutterBg {
		t.Fatalf("gutter bg = #%06X, want #%06X", buf.Get(0, 1).Style.Background(), colorGutterBg)
	}
	if buf.Get(2, 2).Style.Foreground() != colorGutterCurFg {
		t.Fatalf("current line number fg = #%06X, want bright yellow #%06X", buf.Get(2, 2).Style.Foreground(), colorGutterCurFg)
	}

	// Status bar left has "<line>:<col> - <char>[<byte>]" (1-based char, 0-based byte)
	statusLine := rowText(buf, 9)
	if !strings.HasPrefix(statusLine, " 2:6 - 19[18]") {
		t.Fatalf("status bar left = %q, want prefix ' 2:6 - 19[18]'", statusLine)
	}
	if !strings.Contains(statusLine, "UTF-8") || !strings.Contains(statusLine, "28B/28c") || !strings.Contains(statusLine, "Go") {
		t.Fatalf("status bar right = %q, want UTF-8, 28B/28c, Go", statusLine)
	}
	if strings.Contains(statusLine, "F2 save") {
		t.Fatalf("status bar still contains keyboard help: %q", statusLine)
	}

	// F1 opens help modal
	editorKey(ed, input.KeyF1, 0, "")
	if ed.modal == nil || ed.modal.title != "Keyboard Shortcuts (F1)" {
		t.Fatalf("F1 did not open help modal: %+v", ed.modal)
	}
	editorKey(ed, input.KeyEscape, 0, "")
	if ed.modal != nil {
		t.Fatal("Escape did not close help modal")
	}

	// Ctrl+R opens Find & Replace modal directly; Ctrl+F opens Find then F7 switches to instant search
	editorKey(ed, 'r', input.ModCtrl, "")
	if ed.modal == nil || ed.modal.title != "Find & Replace" {
		t.Fatalf("Ctrl+R modal = %+v, want Find & Replace", ed.modal)
	}
	editorKey(ed, input.KeyEscape, 0, "")
	editorKey(ed, input.KeyF7, 0, "")
	if ed.modal == nil || ed.modal.title != "Find" {
		t.Fatalf("F7 modal = %+v, want Find", ed.modal)
	}
	// Pressing F7 while Find modal is visible switches to status-bar instant search
	editorKey(ed, input.KeyF7, 0, "")
	if ed.modal != nil || !ed.instantSearch {
		t.Fatalf("second F7 modal=%v instantSearch=%v, want nil/true", ed.modal, ed.instantSearch)
	}
	for _, r := range "func" {
		editorKey(ed, r, 0, string(r))
	}
	isBuf, isCur := renderEditorToBuf(t, ed, 80, 10)
	if !strings.Contains(rowText(isBuf, 9), "Find: func") {
		t.Fatalf("instant search status bar = %q, want 'Find: func'", rowText(isBuf, 9))
	}
	if !isCur.Visible || isCur.Y != 9 {
		t.Fatalf("instant search cursor = %+v, want visible on status row 9", isCur)
	}
	// Enter in instant search moves to next match; Esc closes instant search
	editorKey(ed, input.KeyEnter, 0, "")
	if !ed.instantSearch {
		t.Fatal("Enter in instant search should stay in instant search and move to next match")
	}
	editorKey(ed, input.KeyEscape, 0, "")
	if ed.instantSearch {
		t.Fatal("Escape did not close instant search")
	}

	// Lonely Alt must NOT hijack editing into instant search (e.g. macOS Option).
	editorKey(ed, input.KeyLeftAlt, 0, "")
	if ed.instantSearch {
		t.Fatal("lonely KeyLeftAlt should not activate instant search")
	}

	// Ctrl+H toggles Hex mode
	editorKey(ed, 'h', input.ModCtrl, "")
	if !ed.hexMode {
		t.Fatal("Ctrl+H did not toggle hex mode on")
	}
	editorKey(ed, 'h', input.ModCtrl, "")
	if ed.hexMode {
		t.Fatal("Ctrl+H did not toggle hex mode off")
	}
}

func TestFindNextDirectionalScrollMargin(t *testing.T) {
	lines := make([]string, 100)
	for i := range lines {
		lines[i] = "filler line"
	}
	lines[2] = "needle near start"
	lines[50] = "needle in middle"
	lines[97] = "needle near end"

	ed := NewReadOnlyContentEditor("scroll.txt", []byte(strings.Join(lines, "\n")))
	ed.wrapMode = false
	ed.width = 80
	ed.height = 22 // contentRows = 20 -> margin = 5 (1/4 of screen)
	ed.top = 0
	ed.cy = 0
	ed.cx = 0
	ed.search.query = "needle"

	// Forward jump to line 50: should appear ~1/4 from bottom edge, not pinned to row 19.
	if !ed.findNext(1) {
		t.Fatal("findNext(1) to line 2 failed")
	}
	ed.Render(ui.Rect{W: 80, H: 22}, ui.RenderContext{Focused: true})
	if !ed.findNext(1) {
		t.Fatal("findNext(1) to line 50 failed")
	}
	ed.Render(ui.Rect{W: 80, H: 22}, ui.RenderContext{Focused: true})
	screenRow := ed.cy - ed.top
	if screenRow != 14 {
		t.Fatalf("forward find screenRow = %d (top=%d, cy=%d), want 14 (5 rows from bottom)", screenRow, ed.top, ed.cy)
	}

	// Backward jump from line 97 back to line 50: should appear ~1/4 from top edge.
	ed.cy = 97
	ed.cx = 0
	ed.top = 80
	if !ed.findNext(-1) {
		t.Fatal("findNext(-1) to line 50 failed")
	}
	ed.Render(ui.Rect{W: 80, H: 22}, ui.RenderContext{Focused: true})
	screenRow = ed.cy - ed.top
	if screenRow != 5 {
		t.Fatalf("backward find screenRow = %d (top=%d, cy=%d), want 5 (5 rows from top)", screenRow, ed.top, ed.cy)
	}

	// Near start of file: clamps cleanly at top = 0.
	ed.cx = 0
	if !ed.findNext(-1) {
		t.Fatal("findNext(-1) to line 2 failed")
	}
	ed.Render(ui.Rect{W: 80, H: 22}, ui.RenderContext{Focused: true})
	if ed.top != 0 {
		t.Fatalf("near start find top = %d, want 0", ed.top)
	}
}

func TestEditorHexDynamicWidthSeparatorsAndReadOnlyHighlight(t *testing.T) {
	if got := hexBytesPerRow(80); got != 16 {
		t.Fatalf("hexBytesPerRow(80) = %d, want 16", got)
	}
	if got := hexBytesPerRow(120); got != 24 {
		t.Fatalf("hexBytesPerRow(120) = %d, want 24", got)
	}
	if got := hexBytesPerRow(160); got != 32 {
		t.Fatalf("hexBytesPerRow(160) = %d, want 32", got)
	}

	layout16 := hexLayoutForBPR(16)
	// Between byte 4 (idx 3) and 5 (idx 4): 2 spaces -> byteX[4] - (byteX[3]+2) == 2
	if gap := layout16.byteX[4] - (layout16.byteX[3] + 2); gap != 2 {
		t.Fatalf("gap between byte 4 and 5 = %d, want 2", gap)
	}
	// Between byte 12 (idx 11) and 13 (idx 12): 2 spaces
	if gap := layout16.byteX[12] - (layout16.byteX[11] + 2); gap != 2 {
		t.Fatalf("gap between byte 12 and 13 = %d, want 2", gap)
	}

	// Read-only hex highlights whole byte (both hex chars) with no nibble cursor
	raw := make([]byte, 32)
	for i := range raw {
		raw[i] = byte(0x41 + i)
	}
	ed := &editorModel{
		rawBytes:    raw,
		hexMode:     true,
		hexReadOnly: true,
		encoding:    defaultUTF8Encoding(),
	}
	buf, cur := renderEditorToBuf(t, ed, 80, 6)
	if cur.Visible {
		t.Fatalf("read-only hex cursor Visible=%v, want false (whole-byte highlight)", cur.Visible)
	}
	bx := layout16.byteX[0]
	if buf.Get(bx, 1).Style.Background() != colorTitleBg || buf.Get(bx+1, 1).Style.Background() != colorTitleBg {
		t.Fatalf("read-only hex byte not highlighted whole: col0=#%06X col1=#%06X",
			buf.Get(bx, 1).Style.Background(), buf.Get(bx+1, 1).Style.Background())
	}
	// ASCII text is cyan (editorForeground[sidType]), not green
	if got := buf.Get(layout16.asciiStart+1, 1).Style.Foreground(); got != editorForeground[sidType] {
		t.Fatalf("hex ASCII fg = #%06X, want cyan #%06X", got, editorForeground[sidType])
	}

	// Shift+Right selects bytes 0..2 and Ctrl+C copies hex bytes (or ASCII text when Tabbed to ASCII)
	editorKey(ed, input.KeyRight, input.ModShift, "")
	editorKey(ed, input.KeyRight, input.ModShift, "")
	if got, want := ed.selectionText(), "41 42 43"; got != want {
		t.Fatalf("hex selectionText = %q, want %q", got, want)
	}
	restore := ui.SetClipboardHooksForTest(func(string) error { return os.ErrNotExist }, nil)
	defer restore()
	editorKey(ed, 'c', input.ModCtrl, "")
	if got, want := ui.GetClipboard(), "41 42 43"; got != want {
		t.Fatalf("copied hex clipboard = %q, want %q", got, want)
	}
	editorKey(ed, input.KeyTab, 0, "")
	editorKey(ed, 'c', input.ModCtrl, "")
	if got, want := ui.GetClipboard(), "ABC"; got != want {
		t.Fatalf("copied ASCII clipboard = %q, want %q", got, want)
	}
}

func TestEditorTitleBarNoBoldNoHexNoOVR(t *testing.T) {
	nonUTF8 := supportedEncodings[2]
	cases := []struct {
		name   string
		ed     *editorModel
		wantRO bool
	}{
		{
			name: "hex read-only",
			ed: &editorModel{
				path:        "/home/user/trivial",
				rawBytes:    []byte{0x7f, 'E', 'L', 'F'},
				hexMode:     true,
				hexReadOnly: true,
				encoding:    nonUTF8,
			},
			wantRO: true,
		},
		{
			name: "hex writable",
			ed: &editorModel{
				path:        "/home/user/trivial",
				rawBytes:    []byte{0x7f, 'E', 'L', 'F'},
				hexMode:     true,
				hexReadOnly: false,
				encoding:    defaultUTF8Encoding(),
			},
			wantRO: false,
		},
		{
			name: "text read-only",
			ed: &editorModel{
				path:     "/home/user/notes.txt",
				lines:    []string{"hello"},
				readOnly: true,
				encoding: defaultUTF8Encoding(),
			},
			wantRO: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			buf, _ := renderEditorToBuf(t, tc.ed, 80, 6)
			title := rowText(buf, 0)
			if strings.Contains(title, "HEX") || strings.Contains(title, "OVR") {
				t.Fatalf("title bar %q must not contain HEX or OVR", title)
			}
			hasRO := strings.Contains(title, " RO ")
			if hasRO != tc.wantRO {
				t.Fatalf("title bar %q RO present = %v, want %v", title, hasRO, tc.wantRO)
			}
			for x := 0; x < buf.Width; x++ {
				if buf.Get(x, 0).Style.HasAttribute(terminal.CharBold) {
					t.Fatalf("title bar col %d (%q) unexpectedly has CharBold", x, buf.Get(x, 0).Grapheme)
				}
			}
		})
	}
}

func TestEditorCulturallyAwareNumberFormatting(t *testing.T) {
	lines := make([]string, 1222)
	for i := range lines {
		lines[i] = "a"
	}
	ed := &editorModel{
		path:          "/tmp/large.txt",
		eol:           "\n",
		lines:         lines,
		encoding:      defaultUTF8Encoding(),
		cy:            1221,
		numberPrinter: message.NewPrinter(language.BritishEnglish),
	}
	buf, _ := renderEditorToBuf(t, ed, 80, 6)

	status := rowText(buf, 5)
	if !strings.Contains(status, "1,222:1") {
		t.Fatalf("status bar %q missing formatted cursor line 1,222:1", status)
	}
	if !strings.Contains(status, "2,443B/2,443c") {
		t.Fatalf("status bar %q missing formatted buffer size 2,443B/2,443c", status)
	}

	foundGutter := false
	for y := 1; y < 5; y++ {
		if strings.Contains(rowText(buf, y), "1,222") {
			foundGutter = true
			break
		}
	}
	if !foundGutter {
		t.Fatalf("expected formatted gutter line number 1,222 in visible rows")
	}
}
