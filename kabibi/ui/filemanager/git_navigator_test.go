package filemanager

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/input"
	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func TestGitNavigatorAndSnapshotModes(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}

	writeCommit := func(rel, content, msg string, when time.Time) string {
		t.Helper()
		full := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := wt.Add(rel); err != nil {
			t.Fatalf("Add: %v", err)
		}
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author: &object.Signature{Name: "Alice", Email: "alice@example.com", When: when},
		})
		if err != nil {
			t.Fatalf("Commit: %v", err)
		}
		return h.String()
	}

	base := time.Date(2026, 12, 15, 9, 30, 0, 0, time.UTC)
	rootHash := writeCommit("README.md", "hello\n", "Initial commit", base)
	topHash := writeCommit("src/sub/main.go", "package main\n", "Add main\n\nSecond line explaining the change in detail so it wraps cleanly inside the snapshot header view.\nThird line.\nFourth line should be truncated.", base.Add(time.Hour))

	pane := NewFilePaneWidget("test")
	defer pane.Close()

	if err := pane.EnterGitNavigator(dir, ""); err != nil {
		t.Fatalf("EnterGitNavigator: %v", err)
	}
	if err := pane.Navigator().WaitDetail(context.Background()); err != nil {
		t.Fatalf("WaitDetail: %v", err)
	}
	if pane.Mode() != GitNavMode {
		t.Fatalf("Mode = %v, want GitNavMode", pane.Mode())
	}

	// Render both wide (vertical split) and narrow (horizontal split).
	for _, sz := range [][2]int{{100, 20}, {52, 26}} {
		pane.Layout(Rect{W: sz[0], H: sz[1]})
		buf := pane.renderBuf(true)
		var b strings.Builder
		for y := 0; y < buf.Height; y++ {
			for x := 0; x < buf.Width; x++ {
				b.WriteString(buf.Get(x, y).Grapheme)
			}
			b.WriteByte('\n')
		}
		text := b.String()
		if !strings.Contains(text, topHash[:7]) {
			t.Fatalf("size %v missing top commit hash %s:\n%s", sz, topHash[:7], text)
		}
		if !strings.Contains(text, "✚1 added") {
			t.Fatalf("size %v missing inspector ✚1 added:\n%s", sz, text)
		}
		if !strings.Contains(text, "src/sub/main.go") {
			t.Fatalf("size %v missing changed file src/sub/main.go:\n%s", sz, text)
		}
	}

	// Verify snapshot header (1-3 rows, message only, truncated) and title highlight.
	repo, err := gitcore.Open(dir)
	if err != nil {
		t.Fatalf("gitcore.Open: %v", err)
	}
	topTFS, err := gitcore.OpenTreeFS(repo, topHash)
	if err != nil {
		t.Fatalf("OpenTreeFS(top): %v", err)
	}
	if err := pane.EnterGitSnapshot(dir, topHash, nil, topTFS, ""); err != nil {
		t.Fatalf("EnterGitSnapshot(top): %v", err)
	}
	pane.Layout(Rect{W: 60, H: 16})
	topSnapBuf := pane.renderBuf(true)
	var topRow0 strings.Builder
	for x := 0; x < topSnapBuf.Width; x++ {
		topRow0.WriteString(topSnapBuf.Get(x, 0).Grapheme)
	}
	row0 := topRow0.String()
	tsStr := topTFS.ModTime().Local().Format("2006-01-02 15:04")
	if !strings.Contains(row0, tsStr) || !strings.Contains(row0, topHash[:7]) {
		t.Fatalf("expected timestamp %q and hash %q in title row %q", tsStr, topHash[:7], row0)
	}
	tsX := -1
	hashX := -1
	for x := 0; x < topSnapBuf.Width; x++ {
		if tsX == -1 && strings.HasPrefix(rowFrom(topSnapBuf, x), tsStr) {
			tsX = x
		}
		if hashX == -1 && strings.HasPrefix(rowFrom(topSnapBuf, x), topHash[:7]) {
			hashX = x
		}
	}
	if tsX < 0 || hashX < 0 {
		t.Fatalf("expected timestamp %q and hash %q in title row %q", tsStr, topHash[:7], row0)
	}
	if got := topSnapBuf.Get(tsX, 0).Style.Background(); got != colorBlue {
		t.Fatalf("timestamp bg = %v, want colorBlue (%v) when focused", got, colorBlue)
	}
	if got := topSnapBuf.Get(hashX, 0).Style.Background(); got != colorYellow {
		t.Fatalf("hash bg = %v, want colorYellow (%v) when focused", got, colorYellow)
	}

	var topText strings.Builder
	for y := 0; y < topSnapBuf.Height; y++ {
		for x := 0; x < topSnapBuf.Width; x++ {
			topText.WriteString(topSnapBuf.Get(x, y).Grapheme)
		}
		topText.WriteByte('\n')
	}
	if strings.Contains(topText.String(), "SNAPSHOT ") {
		t.Fatalf("snapshot header should only show commit message, got:\n%s", topText.String())
	}
	if !strings.Contains(topText.String(), "Add main") || !strings.Contains(topText.String(), "…") {
		t.Fatalf("expected wrapped+truncated commit message in snapshot header, got:\n%s", topText.String())
	}

	// Verify 1-level (<hash>/src) and 2-level (<hash>/.../sub) snapshot titles.
	pane.SelectByName("src")
	pane.ActivateSelected()
	if want := topHash[:7] + "/src"; pane.Title != want {
		t.Fatalf("1-level title = %q, want %q", pane.Title, want)
	}
	pane.SelectByName("sub")
	pane.ActivateSelected()
	if want := topHash[:7] + "/.../sub"; pane.Title != want {
		t.Fatalf("2-level title = %q, want %q", pane.Title, want)
	}

	// Ascend back to snapshot root and exit to GitNavMode.
	pane.SelectByName("..")
	pane.ActivateSelected()
	pane.SelectByName("..")
	pane.ActivateSelected()
	pane.SelectByName("..")
	pane.ActivateSelected()
	if pane.Mode() != GitNavMode {
		t.Fatalf("Mode after exiting top snapshot = %v, want GitNavMode", pane.Mode())
	}

	// Move down to root commit and verify snapshot round-trip.
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyDown})
	row, ok := pane.Navigator().SelectedRow()
	if !ok || row.Hash != rootHash {
		t.Fatalf("expected root commit selected after Down, got %+v", row)
	}

	tfs, err := gitcore.OpenTreeFS(repo, rootHash)
	if err != nil {
		t.Fatalf("OpenTreeFS: %v", err)
	}
	if err := pane.EnterGitSnapshot(dir, rootHash, nil, tfs, ""); err != nil {
		t.Fatalf("EnterGitSnapshot: %v", err)
	}
	if pane.Mode() != GitSnapshotMode {
		t.Fatalf("Mode = %v, want GitSnapshotMode", pane.Mode())
	}

	pane.Layout(Rect{W: 60, H: 16})
	snapBuf := pane.renderBuf(true)
	var sb strings.Builder
	for y := 0; y < snapBuf.Height; y++ {
		for x := 0; x < snapBuf.Width; x++ {
			sb.WriteString(snapBuf.Get(x, y).Grapheme)
		}
		sb.WriteByte('\n')
	}
	if !strings.Contains(sb.String(), "Initial commit") {
		t.Fatalf("expected commit message in snapshot header, got:\n%s", sb.String())
	}

	// Activating ".." at snapshot root returns to GitNavMode with rootHash selected.
	pane.SelectByName("..")
	pane.ActivateSelected()
	if pane.Mode() != GitNavMode {
		t.Fatalf("Mode after exiting snapshot = %v, want GitNavMode", pane.Mode())
	}
	row, ok = pane.Navigator().SelectedRow()
	if !ok || row.Hash != rootHash {
		t.Fatalf("expected root commit still selected after exiting snapshot, got %+v", row)
	}

	// Verify Left arrow also jumps to synthetic ".." at top of Git Navigator.
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft})
	if !pane.Navigator().IsParentSelected() {
		t.Fatal("expected Left arrow to select synthetic '..' row at top of Git Navigator")
	}
	pane.ActivateSelected()
	if pane.Mode() != DirMode {
		t.Fatalf("Mode after activating '..' = %v, want DirMode", pane.Mode())
	}
	if sel, ok := pane.SelectedItem(); !ok || sel.Name() != ".git" {
		t.Fatalf("expected .git focused after exiting GitNavMode via '..', got %+v", sel)
	}

	// Re-enter and verify Esc also exits GitNavMode back to DirMode focusing .git.
	if err := pane.EnterGitNavigator(dir, ""); err != nil {
		t.Fatalf("re-EnterGitNavigator: %v", err)
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyEscape})
	if pane.Mode() != DirMode {
		t.Fatalf("Mode after Esc = %v, want DirMode", pane.Mode())
	}
	sel, ok := pane.SelectedItem()
	if !ok || sel.Name() != ".git" {
		t.Fatalf("expected .git focused after exiting GitNavMode, got %+v", sel)
	}
}

func rowFrom(buf CellBuf, startX int) string {
	var b strings.Builder
	for x := startX; x < buf.Width; x++ {
		b.WriteString(buf.Get(x, 0).Grapheme)
	}
	return b.String()
}

func TestDotGitBadgeRendersMutedColor(t *testing.T) {
	item := FileItem{
		name:       ".git",
		isDir:      true,
		gitBadge:   "2 main",
		metaLoaded: true,
	}
	buf := NewCellBuf(30, 3)
	renderPaneEntry(&buf, 1, 1, 20, 29, item, false)
	// Badge starts at x = 1 + len(".git") = 5 (' '), then '2' at x = 6.
	c := buf.Get(6, 1)
	if c.Grapheme != "2" {
		t.Fatalf("expected badge rune '2' at x=6, got %q", c.Grapheme)
	}
	if c.Style.Foreground() != colorDimDir {
		t.Fatalf("expected badge fg colorDimDir (%v), got %v", colorDimDir, c.Style.Foreground())
	}
}

func TestSnapshotChangeIndicatorsAndColors(t *testing.T) {
	cases := []struct {
		name      string
		gitChange byte
		wantGlyph string
		wantFG    terminal.Color
	}{
		{"added.go", 'A', "✚", colorGreen},
		{"mod.go", 'M', "◈", colorYellow},
		{"ren.go", 'R', "⇄", colorBrightCyan},
	}
	for _, tc := range cases {
		item := FileItem{name: tc.name, gitChange: tc.gitChange, metaLoaded: true}
		buf := NewCellBuf(30, 3)
		renderPaneEntry(&buf, 1, 1, 20, 29, item, false)
		// Leading space sits at 1+len(name); glyph sits one column after it.
		if sp := buf.Get(1+len(tc.name), 1).Grapheme; sp != " " {
			t.Fatalf("%s: expected separating space before indicator, got %q", tc.name, sp)
		}
		gx := 2 + len(tc.name)
		cell := buf.Get(gx, 1)
		if cell.Grapheme != tc.wantGlyph {
			t.Fatalf("%s: glyph = %q, want %q", tc.name, cell.Grapheme, tc.wantGlyph)
		}
		if cell.Style.Foreground() != tc.wantFG {
			t.Fatalf("%s: fg = %v, want %v", tc.name, cell.Style.Foreground(), tc.wantFG)
		}
		// When selected, indicator uses colorMutedNavy.
		bufSel := NewCellBuf(30, 3)
		renderPaneEntry(&bufSel, 1, 1, 20, 29, item, true)
		if got := bufSel.Get(gx, 1).Style.Foreground(); got != colorMutedNavy {
			t.Fatalf("%s (selected): fg = %v, want colorMutedNavy", tc.name, got)
		}
	}
}

func TestDirModeAsyncGitChangeMarkers(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "tracked.txt"), []byte("v1\n"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if _, err := wt.Add("tracked.txt"); err != nil {
		t.Fatalf("Add: %v", err)
	}
	if _, err := wt.Commit("init", &git.CommitOptions{
		Author: &object.Signature{Name: "Alice", Email: "a@b.c", When: time.Now()},
	}); err != nil {
		t.Fatalf("Commit: %v", err)
	}

	if err := os.WriteFile(filepath.Join(dir, "tracked.txt"), []byte("v2-edited\n"), 0o644); err != nil {
		t.Fatalf("WriteFile mod: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "new.txt"), []byte("brand new\n"), 0o644); err != nil {
		t.Fatalf("WriteFile new: %v", err)
	}

	pane := NewFilePaneWidget("dir")
	defer pane.Close()
	if err := pane.LoadDir(dir); err != nil {
		t.Fatalf("LoadDir: %v", err)
	}
	if err := pane.WaitGitChanges(context.Background()); err != nil {
		t.Fatalf("WaitGitChanges: %v", err)
	}

	got := make(map[string]byte)
	for _, it := range pane.Items() {
		got[it.Name()] = it.GitChange()
	}
	if got["tracked.txt"] != 'M' {
		t.Fatalf("tracked.txt GitChange = %q, want 'M'", got["tracked.txt"])
	}
	if got["new.txt"] != 'A' {
		t.Fatalf("new.txt GitChange = %q, want 'A'", got["new.txt"])
	}
}

func TestFormatGitBadgeAndDullColors(t *testing.T) {
	badge := formatGitBadge(gitcore.RepoBadgeInfo{
		Branch:   "main",
		Added:    2,
		Modified: 3,
		Deleted:  1,
	})
	want := "main ✚2 ◈3 ✕1"
	if badge != want {
		t.Fatalf("formatGitBadge() = %q, want %q", badge, want)
	}
	if clean := formatGitBadge(gitcore.RepoBadgeInfo{Branch: "main"}); clean != "main" {
		t.Fatalf("formatGitBadge(clean) = %q, want %q", clean, "main")
	}

	item := FileItem{
		name:       ".git",
		isDir:      true,
		gitBadge:   badge,
		metaLoaded: true,
	}
	buf := NewCellBuf(30, 3)
	renderPaneEntry(&buf, 1, 1, 24, 29, item, false)
	// ".git" is at x=1..4, ' ' at 5, "main" at 6..9, ' ' at 10, "✚2" at 11..12, ' ' at 13, "◈3" at 14..15, ' ' at 16, "✕1" at 17..18.
	checks := []struct {
		x    int
		want string
		fg   terminal.Color
	}{
		{6, "m", colorDimDir},
		{11, "✚", colorFadedGreen},
		{12, "2", colorMutedGreen},
		{14, "◈", colorFadedYellow},
		{15, "3", colorMutedYellow},
		{17, "✕", colorFadedRed},
		{18, "1", colorMutedRed},
	}
	for _, ch := range checks {
		cell := buf.Get(ch.x, 1)
		if cell.Grapheme != ch.want || cell.Style.Foreground() != ch.fg {
			t.Fatalf("x=%d: got (%q, %#x), want (%q, %#x)", ch.x, cell.Grapheme, cell.Style.Foreground(), ch.want, ch.fg)
		}
	}

	// Verify placeholder badge while stats are loading.
	placeholder := formatGitBadgePlaceholder("main")
	if placeholder != "main   ✚   ◈   ✕  " {
		t.Fatalf("formatGitBadgePlaceholder() = %q, want %q", placeholder, "main   ✚   ◈   ✕  ")
	}
	pItem := FileItem{name: ".git", isDir: true, gitBadge: placeholder, metaLoaded: true}
	pBuf := NewCellBuf(30, 3)
	renderPaneEntry(&pBuf, 1, 1, 26, 29, pItem, false)
	for _, ch := range []struct {
		x    int
		want string
		fg   terminal.Color
	}{
		{6, "m", colorDimDir},
		{13, "✚", colorGhostNavy},
		{17, "◈", colorGhostNavy},
		{21, "✕", colorGhostNavy},
	} {
		cell := pBuf.Get(ch.x, 1)
		if cell.Grapheme != ch.want || cell.Style.Foreground() != ch.fg {
			t.Fatalf("placeholder x=%d: got (%q, %#x), want (%q, %#x)", ch.x, cell.Grapheme, cell.Style.Foreground(), ch.want, ch.fg)
		}
	}
}

func TestCommitInspectorGroupedColumns(t *testing.T) {
	nav := &GitNavigatorState{
		selectedIdx: 1,
		detail: gitcore.CommitDetail{
			Hash:        "abc1234",
			FullMessage: "Test commit",
			Files: []gitcore.CommitFileChange{
				{Path: "a.go", Status: 'A'},
				{Path: "b.go", Status: 'M'},
				{Path: "c.go", Status: 'D'},
			},
		},
	}
	buf := NewCellBuf(62, 8)
	renderCommitInspectorPane(&buf, 0, 0, 62, 8, nav)
	var rows []string
	for y := 0; y < buf.Height; y++ {
		var line strings.Builder
		for x := 0; x < buf.Width; x++ {
			g := buf.Get(x, y).Grapheme
			if g == "" {
				g = " "
			}
			line.WriteString(g)
		}
		rows = append(rows, line.String())
	}
	full := strings.Join(rows, "\n")
	for _, want := range []string{"✚1 added", "◈1 updated", "✕1 deleted", "a.go", "b.go", "c.go"} {
		if !strings.Contains(full, want) {
			t.Fatalf("inspector missing %q:\n%s", want, full)
		}
	}
	// All three headers should appear on the same row.
	hdrRow := ""
	for _, r := range rows {
		if strings.Contains(r, "✚1 added") {
			hdrRow = r
			break
		}
	}
	if !strings.Contains(hdrRow, "◈1 updated") || !strings.Contains(hdrRow, "✕1 deleted") {
		t.Fatalf("expected all three column headers on one row, got %q", hdrRow)
	}
}
