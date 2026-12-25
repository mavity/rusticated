package editor

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/input"
	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func renderToBuf(t *testing.T, ed *editorModel, w, h int) *terminal.CellBuf {
	t.Helper()
	ansi := ed.Render(ui.Rect{W: w, H: h}, ui.RenderContext{Focused: true})
	term := terminal.NewTerminal(w, h)
	buf, _, _, err := term.RenderANSIForComposition(ansi, w, h)
	if err != nil {
		t.Fatalf("RenderANSIForComposition failed: %v", err)
	}
	return &buf
}

func diffRowText(buf *terminal.CellBuf, y int) string {
	var b strings.Builder
	for x := 0; x < buf.Width; x++ {
		g := buf.Get(x, y).Grapheme
		if g == "" {
			b.WriteByte(' ')
		} else {
			b.WriteString(g)
		}
	}
	return b.String()
}

func TestComputeDiffLineAndIntraline(t *testing.T) {
	oldLines := []string{
		"package main",
		"func greet(name string) string {",
		`    return "hello " + name`,
		"}",
	}
	newLines := []string{
		"package main",
		"func greet(user string) string {",
		`    return "hello, " + user`,
		"    // trailing comment",
		"}",
	}

	d := computeDiff(oldLines, newLines)
	if !d.hasDiff {
		t.Fatal("expected hasDiff = true")
	}
	if d.deleted != 2 || d.added != 3 {
		t.Fatalf("counts = +%d -%d, want +3 -2", d.added, d.deleted)
	}
	if len(d.hunksUni) != 1 || len(d.hunksSBS) != 1 {
		t.Fatalf("hunks = uni:%v sbs:%v, want 1 hunk each", d.hunksUni, d.hunksSBS)
	}

	// Paired modified line in Side-by-Side should have intraline ranges on "name" -> "user".
	sr := d.sideBySide[1]
	if sr.leftKind != diffDeleted || sr.rightKind != diffAdded {
		t.Fatalf("sideBySide[1] kinds = (%v, %v), want (deleted, added)", sr.leftKind, sr.rightKind)
	}
	if len(sr.leftIntra) == 0 || len(sr.rightIntra) == 0 {
		t.Fatalf("expected non-empty intraline ranges for paired modified line, got left=%v right=%v", sr.leftIntra, sr.rightIntra)
	}
	// Third line in block has no deleted counterpart -> left side is diffFiller.
	sr2 := d.sideBySide[3]
	if sr2.leftKind != diffFiller || sr2.rightKind != diffAdded {
		t.Fatalf("sideBySide[3] kinds = (%v, %v), want (filler, added)", sr2.leftKind, sr2.rightKind)
	}
}

func TestComputeDiffIdenticalAndEmptyBase(t *testing.T) {
	same := []string{"a", "b", "c"}
	if d := computeDiff(same, same); d.hasDiff {
		t.Fatalf("identical slices should have hasDiff=false, got +%d -%d", d.added, d.deleted)
	}

	d := computeDiff(nil, []string{"line1", "line2"})
	if !d.hasDiff || d.added != 2 || d.deleted != 0 {
		t.Fatalf("empty base diff = +%d -%d hasDiff=%v, want +2 -0 true", d.added, d.deleted, d.hasDiff)
	}
}

func TestDiffStatusBarColorsAndLiveEditActivation(t *testing.T) {
	ed := NewReadOnlyContentEditor("demo.go", []byte("package main\nvar x = 1\n"))
	ed.readOnly = false

	// Without diff base: neutral dark gray status bar.
	buf := renderToBuf(t, ed, 80, 12)
	if got := buf.Get(0, 11).Style.Background(); got != colorStatusBg {
		t.Fatalf("status bg without diff base = %06X, want %06X", got, colorStatusBg)
	}

	// Attach identical base: still neutral dark gray (no changes yet).
	ed.SetDiffSides([]byte("package main\nvar x = 1\n"), `main: "Initial commit"`, "uncommitted")
	if ed.DiffAvailable() {
		t.Fatal("DiffAvailable should be false when buffer matches base")
	}
	buf = renderToBuf(t, ed, 80, 12)
	if got := buf.Get(0, 11).Style.Background(); got != colorStatusBg {
		t.Fatalf("status bg with identical base = %06X, want %06X", got, colorStatusBg)
	}

	// Edit line 0 -> diff becomes available automatically and status bar turns teal-green.
	ed.HandleEvent(input.KeyPressEvent{Code: 'x', Text: "x"})
	if !ed.DiffAvailable() {
		t.Fatal("DiffAvailable should become true after live edit")
	}
	buf = renderToBuf(t, ed, 80, 12)
	if got := buf.Get(0, 11).Style.Background(); got != colorStatusDiffAvailBg {
		t.Fatalf("status bg with diff available = %06X, want %06X", got, colorStatusDiffAvailBg)
	}
	if !strings.Contains(diffRowText(buf, 11), "F6:Diff") {
		t.Fatalf("expected F6:Diff hint in status bar, got %q", diffRowText(buf, 11))
	}

	// Press F6 -> enters diff mode and status bar turns active green-teal,
	// with a dedicated comparison bar on row 1 showing both human-readable labels.
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyF6})
	if !ed.DiffMode() {
		t.Fatal("F6 should enable diff mode")
	}
	buf = renderToBuf(t, ed, 80, 12)
	if got := buf.Get(0, 11).Style.Background(); got != colorStatusDiffActiveBg {
		t.Fatalf("status bg with diff active = %06X, want %06X", got, colorStatusDiffActiveBg)
	}
	if !strings.Contains(diffRowText(buf, 11), "DIFF +") {
		t.Fatalf("expected DIFF badge in status bar, got %q", diffRowText(buf, 11))
	}
	hdrRow := diffRowText(buf, 1)
	if !strings.Contains(hdrRow, `main: "Initial commit"`) || !strings.Contains(hdrRow, "uncommitted") {
		t.Fatalf("expected comparison bar on row 1 with branch/commit and uncommitted, got %q", hdrRow)
	}

	// Press Alt+D -> exits diff mode.
	ed.HandleEvent(input.KeyPressEvent{Code: 'd', Mod: input.ModAlt})
	if ed.DiffMode() {
		t.Fatal("Alt+D should exit diff mode")
	}
}

func TestDiffSyntaxHighlightingPreservedOnDiffBackgrounds(t *testing.T) {
	base := "package main\nfunc oldName() int { return 1 }\n"
	curr := "package main\nfunc newName() int { return 2 }\n"
	ed := NewReadOnlyContentEditor("sample.go", []byte(curr))
	ed.SetDiffBase([]byte(base), "HEAD")
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyF6})

	// Unified layout (width 80 < 100)
	buf := renderToBuf(t, ed, 80, 12)

	// Row 1: diff comparison header bar
	// Row 2: "package main" (context)
	// Row 3: deleted line "func oldName() int { return 1 }"
	// Row 4: added line   "func newName() int { return 2 }"
	foundKeywordOnDel := false
	foundIntraDel := false
	for x := 0; x < buf.Width-1; x++ {
		c := buf.Get(x, 3)
		if c.Style.Background() == colorDiffDelBg && c.Style.Foreground() == editorForeground[sidKeyword] {
			foundKeywordOnDel = true
		}
		if c.Style.Background() == colorDiffDelIntraBg {
			foundIntraDel = true
		}
	}
	if !foundKeywordOnDel {
		t.Fatalf("expected Chroma keyword fg (%06X) layered over deleted line bg (%06X) on row 3: %q",
			editorForeground[sidKeyword], colorDiffDelBg, diffRowText(buf, 3))
	}
	if !foundIntraDel {
		t.Fatalf("expected intraline deleted bg (%06X) on row 3: %q", colorDiffDelIntraBg, diffRowText(buf, 3))
	}

	foundKeywordOnAdd := false
	foundIntraAdd := false
	for x := 0; x < buf.Width-1; x++ {
		c := buf.Get(x, 4)
		if c.Style.Background() == colorDiffAddBg && c.Style.Foreground() == editorForeground[sidKeyword] {
			foundKeywordOnAdd = true
		}
		if c.Style.Background() == colorDiffAddIntraBg {
			foundIntraAdd = true
		}
	}
	if !foundKeywordOnAdd {
		t.Fatalf("expected Chroma keyword fg (%06X) layered over added line bg (%06X) on row 4: %q",
			editorForeground[sidKeyword], colorDiffAddBg, diffRowText(buf, 4))
	}
	if !foundIntraAdd {
		t.Fatalf("expected intraline added bg (%06X) on row 4: %q", colorDiffAddIntraBg, diffRowText(buf, 4))
	}
}

func TestDiffUnifiedAndSideBySideWrapAndHunks(t *testing.T) {
	longOld := "alpha " + strings.Repeat("oldword ", 12) + "end"
	longNew := "alpha " + strings.Repeat("newword ", 12) + "end"
	base := "line1\n" + longOld + "\nline3\nline4\noldTail\n"
	curr := "line1\n" + longNew + "\nline3\nline4\nnewTail\n"

	ed := NewReadOnlyContentEditor("notes.txt", []byte(curr))
	ed.SetDiffBase([]byte(base), "HEAD")
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyF6})

	// Wide terminal defaults to Side-by-Side (SBS).
	buf := renderToBuf(t, ed, 110, 14)
	if !strings.Contains(diffRowText(buf, 13), "SBS") {
		t.Fatalf("expected SBS badge on wide terminal, got %q", diffRowText(buf, 13))
	}

	// Word wrap is enabled by default; verify Alt+Z toggles it off and back on,
	// and continuation rows leave the line-number gutter blank without "↪" markers.
	if !ed.wrapMode {
		t.Fatal("expected wrapMode to be enabled by default")
	}
	buf = renderToBuf(t, ed, 110, 14)
	for y := 1; y < 13; y++ {
		if strings.Contains(diffRowText(buf, y), "↪") {
			t.Fatalf("unexpected ↪ wrap marker in Side-by-Side diff row %d: %q", y, diffRowText(buf, y))
		}
	}
	ed.HandleEvent(input.KeyPressEvent{Code: 'z', Mod: input.ModAlt})
	if ed.wrapMode {
		t.Fatal("Alt+Z should disable wrapMode when enabled")
	}
	ed.HandleEvent(input.KeyPressEvent{Code: 'z', Mod: input.ModAlt})
	if !ed.wrapMode {
		t.Fatal("second Alt+Z should re-enable wrapMode in diff view")
	}

	// Switch to Unified via Alt+S while wrapMode is still ON.
	ed.HandleEvent(input.KeyPressEvent{Code: 's', Mod: input.ModAlt})
	buf = renderToBuf(t, ed, 110, 14)
	if !strings.Contains(diffRowText(buf, 13), "UNI") {
		t.Fatalf("expected UNI badge after Alt+S, got %q", diffRowText(buf, 13))
	}
	for y := 1; y < 13; y++ {
		if strings.Contains(diffRowText(buf, y), "↪") {
			t.Fatalf("unexpected ↪ wrap marker in Unified diff row %d: %q", y, diffRowText(buf, y))
		}
	}

	// Hunk navigation with Alt+Down / Alt+Up.
	startRow := ed.diffRow
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyDown, Mod: input.ModAlt})
	if ed.diffRow == startRow {
		t.Fatal("Alt+Down should jump to next hunk")
	}
	nextRow := ed.diffRow
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyDown, Mod: input.ModAlt})
	if ed.diffRow == nextRow {
		t.Fatal("second Alt+Down should jump to second hunk")
	}
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyUp, Mod: input.ModAlt})
	if ed.diffRow != nextRow {
		t.Fatalf("Alt+Up should jump back to first hunk (%d), got %d", nextRow, ed.diffRow)
	}

	// Switching to Hex mode disables diff mode and blocks F6.
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyF4})
	if !ed.hexMode || ed.DiffMode() {
		t.Fatal("F4 should enter hex mode and leave diff mode")
	}
	ed.HandleEvent(input.KeyPressEvent{Code: input.KeyF6})
	if ed.DiffMode() {
		t.Fatal("F6 must not enable diff mode while in hex mode")
	}
}

func TestGitCoreDiffBlobWiring(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}

	filePath := filepath.Join(dir, "main.go")
	if err := os.WriteFile(filePath, []byte("package main\nfunc main() { println(1) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("main.go"); err != nil {
		t.Fatal(err)
	}
	sig := &object.Signature{Name: "Tester", Email: "t@example.com", When: time.Now()}
	c1, err := wt.Commit("initial", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}

	// Second commit modifies main.go
	if err := os.WriteFile(filePath, []byte("package main\nfunc main() { println(2) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("main.go"); err != nil {
		t.Fatal(err)
	}
	c2, err := wt.Commit("second", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}

	// Modify working tree relative to HEAD (c2)
	if err := os.WriteFile(filePath, []byte("package main\nfunc main() { println(3) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	headBlob, ok := gitcore.HeadBlobForFile(filePath)
	if !ok {
		t.Fatal("HeadBlobForFile returned ok=false")
	}
	if !strings.Contains(string(headBlob), "println(2)") {
		t.Fatalf("HeadBlobForFile = %q, want println(2)", string(headBlob))
	}

	repo, err := gitcore.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	tfs, err := gitcore.OpenTreeFS(repo, c2.String())
	if err != nil {
		t.Fatal(err)
	}
	parentBlob, label, changed := tfs.ParentBlob("main.go")
	if !changed {
		t.Fatal("ParentBlob expected changed=true for modified file")
	}
	if label != c1.String()[:7] {
		t.Fatalf("ParentBlob label = %q, want %q", label, c1.String()[:7])
	}
	if !strings.Contains(string(parentBlob), "println(1)") {
		t.Fatalf("ParentBlob = %q, want println(1)", string(parentBlob))
	}
}
