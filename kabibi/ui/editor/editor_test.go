package editor

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/alecthomas/chroma/v2"
	"github.com/alecthomas/chroma/v2/lexers"
	"github.com/atotto/clipboard"
	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func editorKey(e *editorModel, code rune, mod input.KeyMod, text string) {
	e.HandleEvent(input.KeyPressEvent{Code: code, Mod: mod, Text: text})
}

func TestNewEditorLFFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "test.txt")

	content := "line1\nline2\nline3"
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("WriteFile error: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor error: %v", err)
	}

	if e.eol != "\n" {
		t.Errorf("newEditor detected eol=%q, want \\n", e.eol)
	}

	if len(e.lines) != 3 {
		t.Errorf("newEditor parsed %d lines, want 3", len(e.lines))
	}

	if e.lines[0] != "line1" {
		t.Errorf("line 0 = %q, want line1", e.lines[0])
	}
}

func TestNewEditorCRLFFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "test.txt")

	content := "line1\r\nline2\r\nline3"
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("WriteFile error: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor error: %v", err)
	}

	if e.eol != "\r\n" {
		t.Errorf("newEditor detected eol=%q, want \\r\\n", e.eol)
	}

	if len(e.lines) != 3 {
		t.Errorf("newEditor parsed %d lines, want 3", len(e.lines))
	}

	if strings.Contains(e.lines[0], "\r") {
		t.Errorf("line 0 contains CR: %q", e.lines[0])
	}
}

func TestNewEditorEmptyFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "empty.txt")

	if err := os.WriteFile(path, []byte(""), 0o644); err != nil {
		t.Fatalf("WriteFile error: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor error: %v", err)
	}

	if len(e.lines) != 1 {
		t.Errorf("newEditor on empty file created %d lines, want 1", len(e.lines))
	}

	if e.lines[0] != "" {
		t.Errorf("first line = %q, want empty string", e.lines[0])
	}
}

func TestChromaStyleID(t *testing.T) {
	tests := []struct {
		name string
		tt   string
		want int
	}{
		{
			name: "comment token",
			tt:   "Comment",
			want: sidComment,
		},
		{
			name: "keyword token",
			tt:   "Keyword",
			want: sidKeyword,
		},
		{
			name: "string literal",
			tt:   "Literal.String",
			want: sidString,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_ = tt.want
		})
	}
}

func TestEditorSave(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "test.txt")

	original := "original content"
	if err := os.WriteFile(path, []byte(original), 0o644); err != nil {
		t.Fatalf("WriteFile error: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor error: %v", err)
	}

	e.lines[0] = "modified content"
	if err := e.save(); err != nil {
		t.Fatalf("save error: %v", err)
	}

	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile error: %v", err)
	}

	if string(b) != "modified content" {
		t.Errorf("saved file = %q, want modified content", string(b))
	}

	if e.dirty {
		t.Errorf("save did not clear dirty flag")
	}
}

func TestEditorSaveCRLF(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "test.txt")

	content := "line1\r\nline2"
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("WriteFile error: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor error: %v", err)
	}

	if e.eol != "\r\n" {
		t.Fatalf("failed to detect CRLF")
	}

	e.lines[0] = "changed"
	if err := e.save(); err != nil {
		t.Fatalf("save error: %v", err)
	}

	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile error: %v", err)
	}

	if !strings.Contains(string(b), "\r\n") {
		t.Errorf("saved file should preserve CRLF, got %q", string(b))
	}
}

func TestEditorInvalidate(t *testing.T) {
	e := &editorModel{dirty: false, hlValid: true}

	e.invalidate()

	if !e.dirty {
		t.Errorf("invalidate did not set dirty flag")
	}
	if e.hlValid {
		t.Errorf("invalidate did not clear hlValid flag")
	}
}

func TestEditorSelectionTextAndDeleteSelection(t *testing.T) {
	e := &editorModel{
		lines: []string{"abcd", "efgh"},
		sel:   true,
		ay:    0,
		ax:    1,
		cy:    1,
		cx:    2,
	}

	if got := e.selectionText(); got != "bcd\nef" {
		t.Fatalf("selectionText() = %q, want %q", got, "bcd\nef")
	}

	e.deleteSelection()
	if got := strings.Join(e.lines, "\n"); got != "agh" {
		t.Fatalf("after deleteSelection lines = %q, want %q", got, "agh")
	}
	if e.sel {
		t.Fatal("deleteSelection did not clear selection")
	}
}

func TestEditorInsertAndDeletePrimitives(t *testing.T) {
	e := &editorModel{lines: []string{"ab"}}
	e.cy, e.cx = 0, 1
	e.insertRune('X')
	if got := strings.Join(e.lines, "\n"); got != "aXb" {
		t.Fatalf("insertRune result = %q, want %q", got, "aXb")
	}

	e = &editorModel{lines: []string{"abc"}}
	e.cy, e.cx = 0, 2
	e.newline()
	if got := strings.Join(e.lines, "\n"); got != "ab\nc" {
		t.Fatalf("newline() result = %q, want %q", got, "ab\nc")
	}
	if e.cy != 1 || e.cx != 0 {
		t.Fatalf("newline() cursor = (%d, %d), want (1, 0)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc"}}
	e.cy, e.cx = 0, 1
	e.deleteForward()
	if got := strings.Join(e.lines, "\n"); got != "ac" {
		t.Fatalf("deleteForward result = %q, want %q", got, "ac")
	}

	e = &editorModel{lines: []string{"ab", "cd"}}
	e.cy, e.cx = 1, 0
	e.backspace()
	if got := strings.Join(e.lines, "\n"); got != "abcd" {
		t.Fatalf("backspace merge result = %q, want %q", got, "abcd")
	}
}

func TestEditorMovementAndSelectionState(t *testing.T) {
	e := &editorModel{lines: []string{"alpha beta", "gamma"}, cy: 0, cx: 0, prefCol: 0}
	e.startSelectIfNeeded(true)
	e.moveWord(1, true)
	if !e.sel {
		t.Fatal("moveWord(1, true) did not start a selection")
	}
	if e.cx != 5 {
		t.Fatalf("moveWord() cursor = %d, want 5", e.cx)
	}
	if got := e.selectionText(); got != "alpha" {
		t.Fatalf("selectionText() = %q, want %q", got, "alpha")
	}

	e = &editorModel{lines: []string{"abc", "def"}, cy: 0, cx: 1, prefCol: 1}
	e.moveVertical(1, false)
	if e.cy != 1 || e.cx != 1 {
		t.Fatalf("moveVertical() cursor = (%d, %d), want (1, 1)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 10}
	e.clampCursor()
	if e.cx != 3 {
		t.Fatalf("clampCursor() cx = %d, want 3", e.cx)
	}

	e = &editorModel{lines: []string{"one", "two"}}
	e.selectAll()
	if !e.sel {
		t.Fatal("selectAll() did not enable selection")
	}
	if e.cy != 1 || e.cx != 3 {
		t.Fatalf("selectAll() cursor = (%d, %d), want (1, 3)", e.cy, e.cx)
	}
}

func TestEditorKeyCommands(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "save.txt")
	if err := os.WriteFile(path, []byte("old"), 0o644); err != nil {
		t.Fatalf("write initial file: %v", err)
	}

	ed := &editorModel{path: path, lines: []string{"new"}, eol: "\n", dirty: true}
	editorKey(ed, input.KeyF2, 0, "")
	if content, err := os.ReadFile(path); err != nil || string(content) != "new" {
		t.Fatalf("save on F2 wrote %q, err=%v", string(content), err)
	}

	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0, dirty: true}
	editorKey(ed, input.KeyEscape, 0, "")
	if !ed.confirmQuit {
		t.Fatal("Esc with dirty editor did not open save confirmation")
	}

	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0, dirty: false}
	restore := ui.SetClipboardHooksForTest(func(string) error { return nil }, func() (string, error) { return "", nil })
	ui.SetClipboard("clip", nil)
	editorKey(ed, 'v', input.ModCtrl, "")
	restore()
	if got := strings.Join(ed.lines, "\n"); got != "clipabc" {
		t.Fatalf("ctrl+v fallback result = %q, want %q", got, "clipabc")
	}

	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0}
	editorKey(ed, 'a', input.ModCtrl, "")
	if !ed.sel || ed.cy != 0 || ed.cx != 3 {
		t.Fatalf("ctrl+a selection = (%d, %d), sel=%v; want sel=true and (0, 3)", ed.cy, ed.cx, ed.sel)
	}

	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyEnter, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "a\nbc" {
		t.Fatalf("enter split result = %q, want %q", got, "a\nbc")
	}
}

func TestEditorSelectionHelpersAndDeleteIfAny(t *testing.T) {
	e := &editorModel{lines: []string{"abcd", "efgh"}, sel: true, ay: 0, ax: 1, cy: 1, cx: 2}

	sy, sx, ey, ex := e.selBounds()
	if sy != 0 || sx != 1 || ey != 1 || ex != 2 {
		t.Fatalf("selBounds() = (%d,%d,%d,%d), want (0,1,1,2)", sy, sx, ey, ex)
	}

	start, end, has := e.lineSelection(0)
	if !has || start != 1 || end != 4 {
		t.Fatalf("lineSelection(0) = (%d,%d,%v), want (1,4,true)", start, end, has)
	}

	if got := e.selectionText(); got != "bcd\nef" {
		t.Fatalf("selectionText() = %q, want %q", got, "bcd\nef")
	}

	if !e.deleteSelectionIfAny() {
		t.Fatal("deleteSelectionIfAny() returned false when selection existed")
	}
	if got := strings.Join(e.lines, "\n"); got != "agh" {
		t.Fatalf("after deleteSelectionIfAny() lines = %q, want %q", got, "agh")
	}

	e = &editorModel{lines: []string{"abc"}, sel: true, ay: 0, ax: 1, cy: 0, cx: 1}
	if e.deleteSelectionIfAny() {
		t.Fatal("deleteSelectionIfAny() should return false when selection is empty")
	}
	if e.sel {
		t.Fatal("empty selection should be cleared")
	}
}

func TestEditorVisualColumnAndWordHelpers(t *testing.T) {
	runes := []rune("a\tc")
	if got := visualColumn(runes, 2); got != 4 {
		t.Fatalf("visualColumn(...,2) = %d, want 4", got)
	}
	if got := runeCellWidth('中'); got != 2 {
		t.Fatalf("runeCellWidth('中') = %d, want 2", got)
	}
	if got := runeCellWidth('\t'); got != 1 {
		t.Fatalf("runeCellWidth('\t') = %d, want 1", got)
	}
	if !isWordRune('_') || !isWordRune('9') || isWordRune('-') {
		t.Fatal("isWordRune() failed for word/non-word classification")
	}

	e := &editorModel{lines: []string{"foo_bar baz"}, cy: 0, cx: 0}
	e.moveWord(1, false)
	if e.cx != 7 {
		t.Fatalf("moveWord(1) cx = %d, want 7", e.cx)
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: -1}
	e.clampCursor()
	if e.cx != 0 {
		t.Fatalf("clampCursor negative cx = %d, want 0", e.cx)
	}
}

func TestEditorInsertTextAndNewlineInternal(t *testing.T) {
	e := &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	e.insertText("XY")
	if got := strings.Join(e.lines, "\n"); got != "aXYbc" {
		t.Fatalf("insertText result = %q, want %q", got, "aXYbc")
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	e.newlineNoHL()
	if got := strings.Join(e.lines, "\n"); got != "a\nbc" {
		t.Fatalf("newlineNoHL result = %q, want %q", got, "a\nbc")
	}
	if e.cy != 1 || e.cx != 0 {
		t.Fatalf("newlineNoHL cursor = (%d,%d), want (1,0)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0}
	e.insertRuneNoHL('Z')
	if got := strings.Join(e.lines, "\n"); got != "Zabc" {
		t.Fatalf("insertRuneNoHL result = %q, want %q", got, "Zabc")
	}
}

func TestEditorMovementAndSelectionState2(t *testing.T) {
	e := &editorModel{lines: []string{"abc", "def"}, cy: 0, cx: 0, prefCol: 0}
	e.startSelectIfNeeded(true)
	if !e.sel || e.ay != 0 || e.ax != 0 {
		t.Fatalf("startSelectIfNeeded(true) = sel=%v, anchor=(%d,%d), want sel=true anchor=(0,0)", e.sel, e.ay, e.ax)
	}

	e.moveLeft(false)
	if e.cy != 0 || e.cx != 0 {
		t.Fatalf("moveLeft false at start = (%d,%d), want (0,0)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc", "def"}, cy: 1, cx: 1, prefCol: 1}
	e.moveVertical(-1, false)
	if e.cy != 0 || e.cx != 1 {
		t.Fatalf("moveVertical(-1) = (%d,%d), want (0,1)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	e.moveHome(false)
	if e.cx != 0 {
		t.Fatalf("moveHome() cx = %d, want 0", e.cx)
	}
	e.moveEnd(false)
	if e.cx != 3 {
		t.Fatalf("moveEnd() cx = %d, want 3", e.cx)
	}
}

func TestEditorRenderRowBarsAndScrollbar(t *testing.T) {
	e := &editorModel{
		lines:  []string{"hello world", "second line"},
		eol:    "\n",
		cy:     0,
		cx:     5,
		left:   0,
		top:    0,
		width:  30,
		height: 8,
		lexer:  nil,
	}

	row := e.renderRow(0, 12, 5)
	if row == "" {
		t.Fatal("renderRow() returned empty string")
	}
	if got := e.titleBar(20); got == "" {
		t.Fatal("titleBar() returned empty string")
	}
	if got := e.statusBar(30); got == "" {
		t.Fatal("statusBar() returned empty string")
	}
	if got := e.pageRows(); got != 6 {
		t.Fatalf("pageRows() = %d, want 6", got)
	}
	start, end := scrollbarThumb(10, 6, 0)
	if start < 0 || end <= start || end > 6 {
		t.Fatalf("scrollbarThumb(10, 6, 0) = (%d,%d), invalid range", start, end)
	}
}

func TestEditorExtraUpdateKeys(t *testing.T) {
	e := &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(e, input.KeyTab, 0, "")
	if got := strings.Join(e.lines, "\n"); got != "a\tbc" {
		t.Fatalf("tab insertion result = %q, want %q", got, "a\tbc")
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0}
	editorKey(e, input.KeyHome, input.ModCtrl, "")
	if e.cy != 0 || e.cx != 0 {
		t.Fatalf("ctrl+home = (%d,%d), want (0,0)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(e, input.KeyDelete, 0, "")
	if got := strings.Join(e.lines, "\n"); got != "ac" {
		t.Fatalf("delete key result = %q, want %q", got, "ac")
	}
}

func TestEditorCloseEditorAndModelState(t *testing.T) {
	closed := false
	e := &editorModel{
		path:        "x.txt",
		lines:       []string{"abc"},
		cy:          0,
		cx:          0,
		dirty:       false,
		OnCloseFunc: func() { closed = true },
	}
	editorKey(e, input.KeyEscape, 0, "")
	if !closed {
		t.Fatal("Esc on clean editor did not invoke OnCloseFunc")
	}
}

func TestEditorSelectionDeleteEdgeCases(t *testing.T) {
	e := &editorModel{lines: []string{"abc", "def", "ghi"}, sel: true, ay: 2, ax: 2, cy: 0, cx: 1}
	if got := e.selectionText(); got != "bc\ndef\ngh" {
		t.Fatalf("selectionText reverse-range = %q, want %q", got, "bc\ndef\ngh")
	}

	e.deleteSelection()
	if got := strings.Join(e.lines, "\n"); got != "ai" {
		t.Fatalf("deleteSelection multi-line result = %q, want %q", got, "ai")
	}
	if e.sel {
		t.Fatal("deleteSelection did not clear selection")
	}

	e = &editorModel{lines: []string{"abc"}, sel: true, ay: 0, ax: 1, cy: 0, cx: 1}
	if e.deleteSelectionIfAny() {
		t.Fatal("deleteSelectionIfAny should return false for empty selection")
	}
	if e.sel {
		t.Fatal("empty selection should be cleared")
	}
}

func TestEditorMovementAndViewSafety(t *testing.T) {
	e := &editorModel{lines: []string{"foo_bar"}, cy: 0, cx: 7}
	e.moveWord(-1, false)
	if e.cx != 0 {
		t.Fatalf("moveWord(-1) cx = %d, want 0", e.cx)
	}

	e = &editorModel{lines: []string{"abc", "de"}, cy: 1, cx: 0}
	e.moveLeft(false)
	if e.cy != 0 || e.cx != 3 {
		t.Fatalf("moveLeft across line = (%d,%d), want (0,3)", e.cy, e.cx)
	}

	e = &editorModel{lines: []string{"abc", "de"}, cy: 0, cx: 3}
	e.moveRight(false)
	if e.cy != 1 || e.cx != 0 {
		t.Fatalf("moveRight across line = (%d,%d), want (1,0)", e.cy, e.cx)
	}

	for _, tc := range []struct {
		name   string
		width  int
		height int
	}{
		{name: "zero width", width: 0, height: 10},
		{name: "tiny window", width: 4, height: 1},
		{name: "tiny height", width: 10, height: 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := &editorModel{lines: []string{"hello", "world"}, width: tc.width, height: tc.height, cy: 1, cx: 2, top: 99, left: 99, status: "tiny"}
			if got := e.View(); got == "" && tc.width > 0 && tc.height > 0 {
				t.Fatalf("View() unexpectedly returned empty string for width=%d height=%d", tc.width, tc.height)
			}
		})
	}

	e = &editorModel{lines: []string{"abc"}, lexer: nil}
	e.ensureHighlight()
	if !e.hlValid {
		t.Fatal("ensureHighlight on nil lexer did not mark content valid")
	}

	e = &editorModel{lines: []string{"abc"}, lexer: lexers.Go, hlValid: false}
	e.ensureHighlight()
	if !e.hlValid || len(e.styleIDsForLine(0)) == 0 {
		t.Fatal("ensureHighlight failed to populate highlight metadata for a Go line")
	}

	e = &editorModel{path: "really-long-file-name-to-truncate.txt", lines: []string{"abc"}, dirty: true, lexer: lexers.Go}
	if got := e.titleBar(12); got == "" {
		t.Fatal("titleBar() returned empty string for narrow width")
	}
	if got := e.statusBar(10); got == "" {
		t.Fatal("statusBar() returned empty string for narrow width")
	}
}

func TestEditorTinyWindowSnapshot(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "tiny.go")
	src := strings.Join([]string{
		"package main",
		"",
		"func main() {",
		"\tprintln(\"tiny\")",
		"}",
	}, "\n")
	if err := os.WriteFile(path, []byte(src), 0o644); err != nil {
		t.Fatalf("write tiny source: %v", err)
	}

	e, err := newEditor(path)
	if err != nil {
		t.Fatalf("newEditor: %v", err)
	}
	e.path = "tiny.go"
	e.width = 18
	e.height = 5
	e.status = "tiny window"
	e.cy = 2
	e.cx = 1
	e.top = 0
	e.left = 0

	if strings.TrimSpace(e.View()) == "" {
		t.Fatal("View() for tiny window returned empty string")
	}
}

func TestEditorUpdateKeyCoverage(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "update.txt")
	if err := os.WriteFile(path, []byte("abcd\nxyz"), 0o644); err != nil {
		t.Fatalf("write update source: %v", err)
	}

	ed, err := NewEditor(path)
	if err != nil {
		t.Fatalf("NewEditor: %v", err)
	}
	ed.lines = []string{"abcd", "xyz"}
	ed.cy, ed.cx = 0, 1
	ed.dirty = true
	editorKey(ed, 's', input.ModCtrl, "")
	if ed.dirty {
		t.Fatal("ctrl+s should clear dirty state")
	}

	closed := false
	ed = &editorModel{path: path, lines: []string{"ab"}, eol: "\n", dirty: true, status: "dirty", OnCloseFunc: func() { closed = true }}
	editorKey(ed, input.KeyEscape, 0, "")
	if !ed.confirmQuit {
		t.Fatal("Esc on dirty buffer did not open confirmation")
	}
	editorKey(ed, 'y', 0, "y")
	if !closed {
		t.Fatal("confirm-yes path should close the editor")
	}

	ed2 := &editorModel{path: path, lines: []string{"abc"}, cy: 0, cx: 3, sel: true, ay: 0, ax: 0}
	if err := clipboard.WriteAll(""); err != nil {
		t.Skipf("clipboard unavailable in this environment: %v", err)
	}
	editorKey(ed2, 'c', input.ModCtrl, "")
	if got := ed2.status; got != "Copied" {
		t.Fatalf("ctrl+c status = %q, want %q", got, "Copied")
	}
	ed = &editorModel{path: path, lines: []string{"abc"}, cy: 0, cx: 3, sel: true, ay: 0, ax: 0}
	editorKey(ed, 'x', input.ModCtrl, "")
	if got := strings.Join(ed.lines, "\n"); got != "" {
		t.Fatalf("ctrl+x result = %q, want %q", got, "")
	}
	restore2 := ui.SetClipboardHooksForTest(func(string) error { return os.ErrNotExist }, func() (string, error) { return "stale", nil })
	defer restore2()
	var osc52 []string
	ed = &editorModel{path: path, lines: []string{"XYZabc"}, cy: 0, cx: 3, sel: true, ay: 0, ax: 0}
	ed.Render(terminal.Rect{W: 40, H: 10}, ui.RenderContext{CopyToClipboard: func(s string) { osc52 = append(osc52, s) }})
	editorKey(ed, 'x', input.ModCtrl, "")
	if len(osc52) != 1 || osc52[0] != "XYZ" {
		t.Fatalf("editor ctrl+x OSC 52 = %#v, want [\"XYZ\"]", osc52)
	}
	editorKey(ed, 'v', input.ModCtrl, "")
	if got := strings.Join(ed.lines, "\n"); got != "XYZabc" {
		t.Fatalf("ctrl+v fallback result = %q, want %q", got, "XYZabc")
	}

	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 0}
	editorKey(ed, 'a', input.ModCtrl, "")
	if !ed.sel || ed.cy != 0 || ed.cx != 3 {
		t.Fatalf("ctrl+a selection = (%d,%d), sel=%v; want sel=true and (0,3)", ed.cy, ed.cx, ed.sel)
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyEnter, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "a\nbc" {
		t.Fatalf("enter split result = %q, want %q", got, "a\nbc")
	}
	ed = &editorModel{lines: []string{"ab", "cd"}, cy: 1, cx: 0}
	editorKey(ed, input.KeyBackspace, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "abcd" {
		t.Fatalf("backspace merge result = %q, want %q", got, "abcd")
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyDelete, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "ac" {
		t.Fatalf("delete result = %q, want %q", got, "ac")
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyTab, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "a\tbc" {
		t.Fatalf("tab insertion result = %q, want %q", got, "a\tbc")
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeySpace, 0, "")
	if got := strings.Join(ed.lines, "\n"); got != "a bc" {
		t.Fatalf("space insertion result = %q, want %q", got, "a bc")
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, 'Z', 0, "Z")
	if got := strings.Join(ed.lines, "\n"); got != "aZbc" {
		t.Fatalf("default insertion result = %q, want %q", got, "aZbc")
	}

	ed = &editorModel{lines: []string{"abc", "def"}, cy: 1, cx: 1, prefCol: 1}
	editorKey(ed, input.KeyLeft, 0, "")
	if ed.cy != 1 || ed.cx != 0 {
		t.Fatalf("left key = (%d,%d), want (1,0)", ed.cy, ed.cx)
	}
	editorKey(ed, input.KeyRight, 0, "")
	if ed.cy != 1 || ed.cx != 1 {
		t.Fatalf("right key = (%d,%d), want (1,1)", ed.cy, ed.cx)
	}
	editorKey(ed, input.KeyUp, 0, "")
	if ed.cy != 0 || ed.cx != 1 {
		t.Fatalf("up key = (%d,%d), want (0,1)", ed.cy, ed.cx)
	}
	editorKey(ed, input.KeyDown, 0, "")
	if ed.cy != 1 || ed.cx != 1 {
		t.Fatalf("down key = (%d,%d), want (1,1)", ed.cy, ed.cx)
	}
	editorKey(ed, input.KeyLeft, input.ModShift, "")
	if !ed.sel {
		t.Fatal("shift+left did not start a selection")
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1, prefCol: 1}
	editorKey(ed, input.KeyPgUp, 0, "")
	if ed.cy != 0 {
		t.Fatalf("pgup from start = %d, want 0", ed.cy)
	}
	ed = &editorModel{lines: []string{"a", "b", "c"}, cy: 2, cx: 0, prefCol: 0, height: 5}
	editorKey(ed, input.KeyPgDown, 0, "")
	if ed.cy != 2 {
		t.Fatalf("pgdown result = %d, want 2", ed.cy)
	}
	ed = &editorModel{lines: []string{"abc", "def"}, cy: 1, cx: 1, prefCol: 1}
	editorKey(ed, input.KeyLeft, input.ModCtrl, "")
	if ed.cx != 0 {
		t.Fatalf("ctrl+left result = %d, want 0", ed.cx)
	}
	editorKey(ed, input.KeyRight, input.ModCtrl, "")
	if ed.cx != 3 {
		t.Fatalf("ctrl+right result = %d, want 3", ed.cx)
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1, prefCol: 1}
	editorKey(ed, input.KeyHome, 0, "")
	if ed.cx != 0 {
		t.Fatalf("home result = %d, want 0", ed.cx)
	}
	editorKey(ed, input.KeyEnd, 0, "")
	if ed.cx != 3 {
		t.Fatalf("end result = %d, want 3", ed.cx)
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyHome, input.ModCtrl, "")
	if ed.cy != 0 || ed.cx != 0 {
		t.Fatalf("ctrl+home = (%d,%d), want (0,0)", ed.cy, ed.cx)
	}
	ed = &editorModel{lines: []string{"abc"}, cy: 0, cx: 1}
	editorKey(ed, input.KeyEnd, input.ModCtrl, "")
	if ed.cy != 0 || ed.cx != 3 {
		t.Fatalf("ctrl+end = (%d,%d), want (0,3)", ed.cy, ed.cx)
	}
}

type errorLexer struct{}

func (errorLexer) Config() *chroma.Config { return &chroma.Config{Name: "error"} }
func (errorLexer) Tokenise(*chroma.TokeniseOptions, string) (chroma.Iterator, error) {
	return nil, errors.New("tokenise failed")
}
func (errorLexer) SetRegistry(*chroma.LexerRegistry) chroma.Lexer { return errorLexer{} }
func (errorLexer) SetAnalyser(func(string) float32) chroma.Lexer  { return errorLexer{} }
func (errorLexer) AnalyseText(string) float32                     { return 0 }

func TestEditorCoverageBoosters(t *testing.T) {
	if got := chromaStyleID(chroma.Comment); got != sidComment {
		t.Fatalf("chromaStyleID(comment) = %d, want %d", got, sidComment)
	}
	if got := chromaStyleID(chroma.Keyword); got != sidKeyword {
		t.Fatalf("chromaStyleID(keyword) = %d, want %d", got, sidKeyword)
	}
	if got := chromaStyleID(chroma.LiteralString); got != sidString {
		t.Fatalf("chromaStyleID(string) = %d, want %d", got, sidString)
	}
	if got := chromaStyleID(chroma.LiteralNumber); got != sidNumber {
		t.Fatalf("chromaStyleID(number) = %d, want %d", got, sidNumber)
	}
	if got := chromaStyleID(chroma.Literal); got != sidString {
		t.Fatalf("chromaStyleID(literal) = %d, want %d", got, sidString)
	}
	if got := chromaStyleID(chroma.NameFunction); got != sidFunc {
		t.Fatalf("chromaStyleID(name function) = %d, want %d", got, sidFunc)
	}
	if got := chromaStyleID(chroma.NameClass); got != sidType {
		t.Fatalf("chromaStyleID(name class) = %d, want %d", got, sidType)
	}
	if got := chromaStyleID(chroma.NameBuiltin); got != sidType {
		t.Fatalf("chromaStyleID(name builtin) = %d, want %d", got, sidType)
	}
	if got := chromaStyleID(chroma.Operator); got != sidOperator {
		t.Fatalf("chromaStyleID(operator) = %d, want %d", got, sidOperator)
	}
	if got := chromaStyleID(chroma.Name); got != sidDefault {
		t.Fatalf("chromaStyleID(default) = %d, want %d", got, sidDefault)
	}

	t.Run("highlight skip paths", func(t *testing.T) {
		e := &editorModel{lines: []string{"abc"}, lexer: nil}
		e.ensureHighlight()
		if !e.hlValid {
			t.Fatal("ensureHighlight on nil lexer did not set hlValid")
		}

		big := strings.Repeat("x", 400_001)
		e = &editorModel{lines: []string{big}, lexer: lexers.Go}
		e.ensureHighlight()
		if !e.hlValid {
			t.Fatal("ensureHighlight on very large content did not skip highlighting")
		}

		e = &editorModel{lines: []string{"abc"}, lexer: errorLexer{}}
		e.ensureHighlight()
		if !e.hlValid {
			t.Fatal("ensureHighlight on tokenise error did not set hlValid")
		}
	})

	t.Run("cursor clamp and word movement edges", func(t *testing.T) {
		e := &editorModel{lines: []string{"abc"}, cy: -2, cx: -4}
		e.clampCursor()
		if e.cy != 0 || e.cx != 0 {
			t.Fatalf("clampCursor negative values = (%d,%d), want (0,0)", e.cy, e.cx)
		}

		e = &editorModel{lines: []string{"abc"}, cy: 99, cx: 17}
		e.clampCursor()
		if e.cy != 0 || e.cx != 3 {
			t.Fatalf("clampCursor max values = (%d,%d), want (0,3)", e.cy, e.cx)
		}

		e = &editorModel{lines: []string{"  hello world"}, cy: 0, cx: 1}
		e.moveWord(1, false)
		if e.cx != 7 {
			t.Fatalf("moveWord(1) after leading spaces = %d, want 7", e.cx)
		}

		e = &editorModel{lines: []string{"hello world"}, cy: 0, cx: 8}
		e.moveWord(-1, false)
		if e.cx != 6 {
			t.Fatalf("moveWord(-1) before space = %d, want 6", e.cx)
		}
	})

	t.Run("backspace no-op and confirm-close keys", func(t *testing.T) {
		e := &editorModel{lines: []string{"abc"}, cy: 0, cx: 0}
		e.backspace()
		if got := strings.Join(e.lines, "\n"); got != "abc" {
			t.Fatalf("backspace at start should be no-op, got %q", got)
		}

		dir := t.TempDir()
		path := filepath.Join(dir, "confirm.txt")
		if err := os.WriteFile(path, []byte("saved"), 0o644); err != nil {
			t.Fatalf("write confirm file: %v", err)
		}
		closed := false
		ed := &editorModel{path: path, lines: []string{"save me"}, dirty: true, confirmQuit: true, OnCloseFunc: func() { closed = true }}
		editorKey(ed, 'Y', 0, "Y")
		if !closed {
			t.Fatal("confirm-yes path with uppercase Y did not close editor")
		}

		ed = &editorModel{path: path, lines: []string{"save me"}, dirty: true, confirmQuit: true}
		editorKey(ed, input.KeyEscape, 0, "")
		if ed.confirmQuit {
			t.Fatal("confirm-esc path should cancel the confirmation prompt")
		}

		closed = false
		ed = &editorModel{path: path, lines: []string{"save me"}, dirty: true, confirmQuit: true, OnCloseFunc: func() { closed = true }}
		editorKey(ed, 'N', 0, "N")
		if !closed {
			t.Fatal("confirm-n uppercase path did not close editor")
		}
	})
}
