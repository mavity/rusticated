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
	"github.com/go-git/go-git/v5/plumbing"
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

func TestRenderGraphListPane_ColorsGradientsAndAlignment(t *testing.T) {
	d1 := time.Date(2026, 12, 6, 12, 0, 0, 0, time.UTC)
	d2 := time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC)
	nav := &GitNavigatorState{
		selectedIdx: 0, // highlight ".." so commit rows render unselected with full colors
		rows: []gitcore.GraphRow{
			{
				Hash:       "aaaaaaa1",
				ShortHash:  "aaaaaaa",
				Date:       d1,
				Subject:    "main tip",
				Col:        0,
				ColorIdx:   0,
				Glyph:      gitcore.GlyphRegular,
				Prefix:     "┍",
				PrefixCells: []gitcore.GraphCell{{Rune: '┍', FromColor: 0, ToColor: 0}},
				DateHeader: "6 Dec 2026",
			},
			{
				Hash:      "bbbbbbb2",
				ShortHash: "bbbbbbb",
				Date:      d1.Add(-time.Hour),
				Subject:   "wide offshoot",
				Col:       2,
				ColorIdx:  2,
				Glyph:     gitcore.GlyphOffshootTop,
				Prefix:    "┝━━━┯",
				PrefixCells: []gitcore.GraphCell{
					{Rune: '┝', FromColor: 0, ToColor: 2, BlendT: 0},
					{Rune: '━', FromColor: 0, ToColor: 2, BlendT: 0.25},
					{Rune: '━', FromColor: 0, ToColor: 2, BlendT: 0.5},
					{Rune: '━', FromColor: 0, ToColor: 2, BlendT: 0.75},
					{Rune: '┯', FromColor: 0, ToColor: 2, BlendT: 1},
				},
			},
			{
				Hash:             "ccccccc3",
				ShortHash:        "ccccccc",
				Date:             d2,
				Subject:          "after date",
				Col:              0,
				ColorIdx:         0,
				Glyph:            gitcore.GlyphRegular,
				Prefix:           "┝",
				PrefixCells:      []gitcore.GraphCell{{Rune: '┝', FromColor: 0, ToColor: 0}},
				DateHeader:       "5 Dec 2026",
				DateHeaderPrefix: "│ │ │",
				DateHeaderCells: []gitcore.GraphCell{
					{Rune: '│', FromColor: 0, ToColor: 0},
					{Rune: ' ', FromColor: 0, ToColor: 0},
					{Rune: '│', FromColor: 1, ToColor: 1},
					{Rune: ' ', FromColor: 0, ToColor: 0},
					{Rune: '│', FromColor: 2, ToColor: 2},
				},
				ShowDateSpacer: true,
			},
		},
	}

	buf := NewCellBuf(60, 10)
	renderGraphListPane(&buf, 0, 0, 60, 10, nav, true)

	// Row 2: main tip — gray glyph, cyan hash sitting tight at col 2.
	if got := buf.Get(0, 2).Style.Foreground(); got != colorGray {
		t.Errorf("main tip glyph fg = %#x, want colorGray %#x", got, colorGray)
	}
	if got := buf.Get(2, 2).Grapheme; got != "a" {
		t.Errorf("main tip hash start = %q at col 2, want 'a'", got)
	}
	if got := buf.Get(2, 2).Style.Foreground(); got != colorCyan {
		t.Errorf("main tip hash fg = %#x, want colorCyan %#x", got, colorCyan)
	}

	// Row 3: wide offshoot bridge — verify gradient stops and tight hash at col 6.
	wantBlends := []float64{0, 0.25, 0.5, 0.75, 1}
	for i, wantT := range wantBlends {
		wantFG := blendColor(colorGray, branchLineColor(2), wantT)
		if got := buf.Get(i, 3).Style.Foreground(); got != wantFG {
			t.Errorf("bridge cell %d (%q) fg = %#x, want %#x", i, buf.Get(i, 3).Grapheme, got, wantFG)
		}
	}
	if got := buf.Get(6, 3).Grapheme; got != "b" {
		t.Errorf("offshoot hash start = %q at col 6, want 'b'", got)
	}
	if got := buf.Get(6, 3).Style.Foreground(); got != branchHashColor(2) {
		t.Errorf("offshoot hash fg = %#x, want %#x", got, branchHashColor(2))
	}

	// Row 5: date header — colored rails at cols 0, 2, 4; date bumped right to col 6.
	if got := buf.Get(0, 5).Style.Foreground(); got != colorGray {
		t.Errorf("date rail 0 fg = %#x, want colorGray", got)
	}
	if got := buf.Get(2, 5).Style.Foreground(); got != branchLineColor(1) {
		t.Errorf("date rail 1 fg = %#x, want %#x", got, branchLineColor(1))
	}
	if got := buf.Get(4, 5).Style.Foreground(); got != branchLineColor(2) {
		t.Errorf("date rail 2 fg = %#x, want %#x", got, branchLineColor(2))
	}
	if got := buf.Get(6, 5).Grapheme; got != "5" {
		t.Errorf("date header start = %q at col 6, want '5'", got)
	}

	// Selected commit row must override line/hash colors for contrast on yellow.
	nav.selectedIdx = 2 // "bbbbbbb"
	bufSel := NewCellBuf(60, 10)
	renderGraphListPane(&bufSel, 0, 0, 60, 10, nav, true)
	if got := bufSel.Get(0, 3).Style.Foreground(); got != colorDarkGray {
		t.Errorf("selected bridge fg = %#x, want colorDarkGray", got)
	}
	if got := bufSel.Get(6, 3).Style.Foreground(); got != colorNavy {
		t.Errorf("selected hash fg = %#x, want colorNavy", got)
	}
}

func TestRenderGraphListPane_EndToEndRealRepoVisual(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatal(err)
	}
	wt, _ := r.Worktree()
	base := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
		t.Helper()
		_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
		_, _ = wt.Add(name)
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author:    &object.Signature{Name: "T", Email: "t@e.com", When: when},
			Committer: &object.Signature{Name: "T", Email: "t@e.com", When: when},
			Parents:   parents,
		})
		if err != nil {
			t.Fatalf("commit %s: %v", msg, err)
		}
		return h
	}

	root := commit("r.txt", "r", "root", base)
	main1 := commit("m1.txt", "m1", "main1", base.Add(24*time.Hour), root)
	side1 := commit("s1.txt", "s1", "side1", base.Add(48*time.Hour), root)
	merge := commit("mg.txt", "mg", "merge", base.Add(72*time.Hour), main1, side1)

	nav, err := NewGitNavigator(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer nav.Close()
	nav.selectedIdx = 0 // select ".." so all commit rows render unselected with full branch colors

	buf := NewCellBuf(72, 16)
	renderGraphListPane(&buf, 0, 0, 72, 16, nav, true)

	// Find rows by short hash and check exact visual glyph + color + hash alignment.
	findRow := func(substr string) (int, string) {
		for y := 0; y < buf.Height; y++ {
			var b strings.Builder
			for x := 0; x < buf.Width; x++ {
				g := buf.Get(x, y).Grapheme
				if g == "" {
					g = " "
				}
				b.WriteString(g)
			}
			line := b.String()
			if strings.Contains(line, substr) {
				return y, line
			}
		}
		t.Fatalf("rendered buffer missing %q", substr)
		return -1, ""
	}

	mgY, mgLine := findRow(merge.String()[:7])
	if !strings.HasPrefix(mgLine, "╒ master  "+merge.String()[:7]) {
		t.Errorf("merge tip line = %q, want prefix '╒ master  %s'", mgLine, merge.String()[:7])
	}
	if got := buf.Get(0, mgY).Style.Foreground(); got != colorGray {
		t.Errorf("merge tip glyph fg = %#x, want colorGray", got)
	}
	wantMainBadgeBG := branchBadgeColor(0, false)
	if got := buf.Get(1, mgY).Style.Background(); got != wantMainBadgeBG {
		t.Errorf("merge tip badge leading pad bg = %#x, want %#x", got, wantMainBadgeBG)
	}
	if got := buf.Get(2, mgY).Style.Foreground(); got != 0x000000 {
		t.Errorf("merge tip badge fg = %#x, want black 0x000000", got)
	}
	if got := buf.Get(8, mgY).Style.Background(); got != wantMainBadgeBG {
		t.Errorf("merge tip badge trailing pad bg = %#x, want %#x", got, wantMainBadgeBG)
	}
	if got := buf.Get(9, mgY).Style.Background(); got != colorBlue {
		t.Errorf("space after badge bg = %#x, want colorBlue", got)
	}
	if got := buf.Get(10, mgY).Style.Foreground(); got != colorCyan {
		t.Errorf("merge tip hash fg = %#x, want colorCyan", got)
	}

	s1Y, s1Line := findRow(side1.String()[:7])
	if !strings.HasPrefix(s1Line, "┝━┯ "+side1.String()[:7]) {
		t.Errorf("side1 line = %q, want prefix '┝━┯ %s'", s1Line, side1.String()[:7])
	}
	wantMid := blendColor(colorGray, branchLineColor(1), 0.5)
	if got := buf.Get(1, s1Y).Style.Foreground(); got != wantMid {
		t.Errorf("side1 bridge mid fg = %#x, want blended %#x", got, wantMid)
	}
	if got := buf.Get(4, s1Y).Style.Foreground(); got != branchHashColor(1) {
		t.Errorf("side1 hash fg = %#x, want %#x", got, branchHashColor(1))
	}

	rootY, rootLine := findRow(root.String()[:7])
	if !strings.HasPrefix(rootLine, "╰ "+root.String()[:7]) {
		t.Errorf("root line = %q, want prefix '╰ %s'", rootLine, root.String()[:7])
	}
	if got := buf.Get(0, rootY).Style.Foreground(); got != colorGray {
		t.Errorf("root glyph fg = %#x, want colorGray", got)
	}
}

func TestRenderGraphListPane_EndToEndNetworks(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatal(err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 11, 20, 10, 0, 0, 0, time.UTC)
	commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := wt.Add(name); err != nil {
			t.Fatal(err)
		}
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author:  &object.Signature{Name: "Dev", Email: "dev@example.com", When: when},
			Parents: parents,
		})
		if err != nil {
			t.Fatalf("commit %s: %v", msg, err)
		}
		return h
	}

	// Trunk: c0 <- c1 <- c2 <- c3 (across separate days)
	// Single-commit side branch: side1 forks from c0 (2 commits down trunk)
	// Multi-commit side branch: side2a <- side2b forks from c1
	c0 := commit("a.txt", "0", "trunk-root", base)
	c1 := commit("b.txt", "1", "trunk-c1", base.Add(24*time.Hour), c0)
	side2a := commit("s2a.txt", "a", "side2-base", base.Add(26*time.Hour), c1)
	side2b := commit("s2b.txt", "b", "side2-tip", base.Add(27*time.Hour), side2a)
	c2 := commit("c.txt", "2", "trunk-c2", base.Add(48*time.Hour), c1)
	side1 := commit("s1.txt", "1", "side1-single", base.Add(72*time.Hour), c0)
	c3 := commit("d.txt", "3", "trunk-tip", base.Add(96*time.Hour), c2)

	if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("master"), c3)); err != nil {
		t.Fatal(err)
	}
	if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("side1"), side1)); err != nil {
		t.Fatal(err)
	}
	if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("side2"), side2b)); err != nil {
		t.Fatal(err)
	}

	nav, err := NewGitNavigator(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer nav.Close()
	nav.Select(0) // select ".." so all commit rows render with full branch colors

	buf := NewCellBuf(72, 24)
	renderGraphListPane(&buf, 0, 0, 72, 24, nav, true)

	findRow := func(substr string) (int, string) {
		t.Helper()
		for y := 0; y < buf.Height; y++ {
			var sb strings.Builder
			for x := 0; x < buf.Width; x++ {
				g := buf.Get(x, y).Grapheme
				if g == "" {
					g = " "
				}
				sb.WriteString(g)
			}
			line := sb.String()
			if strings.Contains(line, substr) {
				return y, line
			}
		}
		t.Fatalf("rendered graph missing %q", substr)
		return -1, ""
	}

	// 1. Trunk tip has no upward line, flush padded black-on-desaturated-gray ' master ' badge, then space + cyan hash.
	yC3, lineC3 := findRow("trunk-tip")
	if !strings.HasPrefix(lineC3, "┍ master  "+c3.String()[:7]) {
		t.Fatalf("trunk-tip row = %q, want prefix '┍ master  %s'", lineC3, c3.String()[:7])
	}
	if got := buf.Get(2, yC3).Style.Foreground(); got != 0x000000 {
		t.Errorf("trunk-tip badge fg = %#x, want black", got)
	}
	if got := buf.Get(1, yC3).Style.Background(); got != branchBadgeColor(0, false) {
		t.Errorf("trunk-tip badge bg = %#x, want %#x", got, branchBadgeColor(0, false))
	}
	if got := buf.Get(10, yC3).Style.Foreground(); got != colorCyan {
		t.Errorf("trunk-tip hash fg = %#x, want colorCyan", got)
	}

	// 2. side1 opens honestly as '│ ┍ side1  <hash>' with padded desaturated badge.
	yS1, lineS1 := findRow("side1-single")
	if !strings.HasPrefix(lineS1, "│ ┍ side1  "+side1.String()[:7]) {
		t.Fatalf("side1 row = %q, want prefix '│ ┍ side1  %s'", lineS1, side1.String()[:7])
	}
	s1Color := buf.Get(2, yS1).Style.Foreground()
	if s1Color == colorCyan || s1Color == colorGray {
		t.Errorf("side1 glyph fg = %#x, want non-main branch palette color", s1Color)
	}
	if got := buf.Get(0, yS1).Style.Foreground(); got != colorGray {
		t.Errorf("side1 lead pipe fg = %#x, want colorGray", got)
	}
	if got := buf.Get(4, yS1).Style.Foreground(); got != 0x000000 {
		t.Errorf("side1 badge fg = %#x, want black", got)
	}
	wantS1Badge := blendColor(s1Color, 0xE8E8E8, 0.30)
	if got := buf.Get(3, yS1).Style.Background(); got != wantS1Badge {
		t.Errorf("side1 badge bg = %#x, want %#x", got, wantS1Badge)
	}
	if got := buf.Get(11, yS1).Style.Foreground(); got != s1Color {
		t.Errorf("side1 hash fg = %#x, want %#x", got, s1Color)
	}

	// 3. side2 tip ('│ │ ┍ side2  ') and side2 founding commit ('┝━┿━┷ ' crossing lane 1
	//    with gradient), while trunk-c1 and trunk-root remain clean '┝' / '╰'.
	_, lineS2B := findRow("side2-tip")
	if !strings.HasPrefix(lineS2B, "│ │ ┍ side2  "+side2b.String()[:7]) {
		t.Fatalf("side2-tip row = %q, want prefix '│ │ ┍ side2  %s'", lineS2B, side2b.String()[:7])
	}
	yS2A, lineS2A := findRow("side2-base")
	if !strings.HasPrefix(lineS2A, "┝━┿━┷ "+side2a.String()[:7]) {
		t.Fatalf("side2-base row = %q, want prefix '┝━┿━┷ %s'", lineS2A, side2a.String()[:7])
	}
	s2Color := buf.Get(6, yS2A).Style.Foreground()
	if got, want := buf.Get(2, yS2A).Style.Foreground(), blendColor(colorGray, s2Color, 0.5); got != want {
		t.Errorf("side2-base crossing '┿' fg = %#x, want blended %#x", got, want)
	}

	_, lineC1 := findRow("trunk-c1")
	if !strings.HasPrefix(lineC1, "┝ "+c1.String()[:7]) {
		t.Fatalf("trunk-c1 row = %q, want clean '┝ %s'", lineC1, c1.String()[:7])
	}
	yC0, lineC0 := findRow("trunk-root")
	if !strings.HasPrefix(lineC0, "╰ "+c0.String()[:7]) {
		t.Fatalf("trunk-root row = %q, want clean '╰ %s'", lineC0, c0.String()[:7])
	}
	// Verify the non-selectable join row directly above trunk-root bends side1 into lane 0.
	if yC0 <= 0 {
		t.Fatalf("expected join row above trunk-root, got yC0=%d", yC0)
	}
	var joinLine strings.Builder
	for x := 0; x < 5; x++ {
		g := buf.Get(x, yC0-1).Grapheme
		if g == "" {
			g = " "
		}
		joinLine.WriteString(g)
	}
	if got := strings.TrimRight(joinLine.String(), " "); got != "┝━┙" {
		t.Fatalf("row above trunk-root = %q, want join row '┝━┙'", got)
	}
	if got := buf.Get(0, yC0-1).Style.Foreground(); got != colorGray {
		t.Errorf("join row '┝' fg = %#x, want colorGray", got)
	}
	if got, want := buf.Get(1, yC0-1).Style.Foreground(), blendColor(colorGray, s1Color, 0.5); got != want {
		t.Errorf("join row '━' fg = %#x, want blended %#x", got, want)
	}
	if got := buf.Get(2, yC0-1).Style.Foreground(); got != s1Color {
		t.Errorf("join row '┙' fg = %#x, want %#x", got, s1Color)
	}
}

func TestRenderGraphListPane_InterleavedMultiBadges(t *testing.T) {
	nav := &GitNavigatorState{
		selectedIdx: 0,
		rows: []gitcore.GraphRow{
			{
				Hash:        "abc12340",
				ShortHash:   "abc1234",
				Subject:     "multi ref commit",
				Branches:    []string{"main", "release"},
				Tags:        []string{"v1"},
				Col:         1,
				ColorIdx:    1,
				Prefix:      "│ ┍",
				PrefixCells: []gitcore.GraphCell{
					{Rune: '│', FromColor: 0, ToColor: 0},
					{Rune: ' ', FromColor: 0, ToColor: 0},
					{Rune: '┍', FromColor: 1, ToColor: 1},
				},
			},
		},
	}
	buf := NewCellBuf(60, 4)
	renderGraphListPane(&buf, 0, 0, 60, 4, nav, true)
	// Row 1: "│ ┍ main  release  tag:v1  abc1234 multi ref commit"
	// Badge 0 (" main "): cols 3..8 -> primary desaturated color
	// Badge 1 (" release "): cols 9..17 -> slightly darker alternating color
	// Badge 2 (" tag:v1 "): cols 18..25 -> primary desaturated color
	// Col 26: normal blue separator space; Col 27: 'a' of abc1234
	bg0 := branchBadgeColor(1, false)
	bg1 := branchBadgeColor(1, true)
	if bg0 == bg1 {
		t.Fatalf("expected alternating badge shades to differ, both %#x", bg0)
	}
	if got := buf.Get(3, 1).Style.Background(); got != bg0 {
		t.Errorf("badge 0 bg = %#x, want %#x", got, bg0)
	}
	if got := buf.Get(9, 1).Style.Background(); got != bg1 {
		t.Errorf("badge 1 bg = %#x, want %#x", got, bg1)
	}
	if got := buf.Get(18, 1).Style.Background(); got != bg0 {
		t.Errorf("badge 2 bg = %#x, want %#x", got, bg0)
	}
	wantTagPrefixFG := blendColor(0x000000, bg0, 0.58)
	for x := 19; x < 23; x++ { // "tag:"
		if got := buf.Get(x, 1).Style.Foreground(); got != wantTagPrefixFG {
			t.Errorf("tag prefix cell %d (%q) fg = %#x, want %#x", x, buf.Get(x, 1).Grapheme, got, wantTagPrefixFG)
		}
	}
	if got := buf.Get(23, 1).Style.Foreground(); got != 0x000000 { // 'v' of "v1"
		t.Errorf("tag name fg = %#x, want black 0x000000", got)
	}
	if got := buf.Get(26, 1).Style.Background(); got != colorBlue {
		t.Errorf("separator space bg = %#x, want colorBlue", got)
	}
	if got := buf.Get(27, 1).Grapheme; got != "a" {
		t.Errorf("hash start = %q at col 27, want 'a'", got)
	}
}

func TestRenderGraphListPane_VerticallyStackedSameBranchBadgesAlternate(t *testing.T) {
	prefix := []gitcore.GraphCell{
		{Rune: '│', FromColor: 0, ToColor: 0},
		{Rune: ' ', FromColor: 0, ToColor: 0},
		{Rune: '┝', FromColor: 1, ToColor: 1},
	}
	nav := &GitNavigatorState{
		selectedIdx: 0,
		rows: []gitcore.GraphRow{
			{Hash: "11111110", ShortHash: "1111111", IsHead: true, Subject: "top", Branches: []string{"b1"}, Col: 1, ColorIdx: 1, Prefix: "│ ┝", PrefixCells: prefix},
			{Hash: "22222220", ShortHash: "2222222", Subject: "mid", Branches: []string{"b2"}, Col: 1, ColorIdx: 1, Prefix: "│ ┝", PrefixCells: prefix},
			{Hash: "33333330", ShortHash: "3333333", Subject: "bot", Branches: []string{"b3"}, Col: 1, ColorIdx: 1, Prefix: "│ ┝", PrefixCells: prefix},
		},
	}
	buf := NewCellBuf(40, 5)
	renderGraphListPane(&buf, 0, 0, 40, 5, nav, true)
	bg0 := branchBadgeColor(1, false)
	bg1 := branchBadgeColor(1, true)
	if got := buf.Get(3, 1).Style.Background(); got != bg0 {
		t.Errorf("row 1 badge bg = %#x, want primary %#x", got, bg0)
	}
	if buf.Get(4, 1).Style.HasAttribute(terminal.CharBold) {
		t.Errorf("HEAD badge should not be bold (avoids terminal bold-is-bright turning black text gray)")
	}
	if got := buf.Get(3, 2).Style.Background(); got != bg1 {
		t.Errorf("row 2 (middle) badge bg = %#x, want darker %#x", got, bg1)
	}
	if got := buf.Get(3, 3).Style.Background(); got != bg0 {
		t.Errorf("row 3 badge bg = %#x, want primary %#x", got, bg0)
	}
}

func TestCommitInspectorWrapsAndCapsMessageAtHalfHeight(t *testing.T) {
	longSubject := "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda"
	body := strings.Repeat("word ", 40)
	nav := &GitNavigatorState{
		selectedIdx: 1,
		detail: gitcore.CommitDetail{
			Hash:        "abc1234",
			FullMessage: longSubject + "\n\n" + body,
			Files:       []gitcore.CommitFileChange{{Path: "x.go", Status: 'M'}},
		},
	}
	// Width 28 forces wrapping; height 10 caps message to 5 lines (h/2).
	buf := NewCellBuf(28, 10)
	renderCommitInspectorPane(&buf, 0, 0, 28, 10, nav)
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
	if !strings.Contains(full, "gamma") || !strings.Contains(full, "delta") {
		t.Fatalf("expected long commit subject to wrap and show later words:\n%s", full)
	}
	if !strings.Contains(full, "…") {
		t.Fatalf("expected excessive wrapped message to be truncated with '…':\n%s", full)
	}
	if !strings.Contains(full, "◈1 updated") || !strings.Contains(full, "x.go") {
		t.Fatalf("expected files section to remain visible below capped message:\n%s", full)
	}
}

func TestCommitInspectorLoadingStates(t *testing.T) {
	t.Run("first_load_shows_ghost_icons", func(t *testing.T) {
		nav := &GitNavigatorState{
			selectedIdx:   1,
			detailLoading: true,
			detail: gitcore.CommitDetail{
				Hash:        "abc1234",
				FullMessage: "Initial",
			},
		}
		buf := NewCellBuf(40, 8)
		renderCommitInspectorPane(&buf, 0, 0, 40, 8, nav)
		var lines []string
		for y := 0; y < buf.Height; y++ {
			var b strings.Builder
			for x := 0; x < buf.Width; x++ {
				g := buf.Get(x, y).Grapheme
				if g == "" {
					g = " "
				}
				b.WriteString(g)
			}
			lines = append(lines, b.String())
		}
		full := strings.Join(lines, "\n")
		if strings.Contains(full, "loading") {
			t.Fatalf("must not show 'loading' placeholder:\n%s", full)
		}
		wantPlaceholder := "✚   ◈   ✕"
		foundY := -1
		for y, l := range lines {
			if strings.Contains(l, wantPlaceholder) {
				foundY = y
				break
			}
		}
		if foundY < 0 {
			t.Fatalf("expected ghost icons %q:\n%s", wantPlaceholder, full)
		}
		if got := buf.Get(0, foundY).Style.Foreground(); got != colorGhostNavy {
			t.Errorf("ghost icon fg = %#x, want colorGhostNavy %#x", got, colorGhostNavy)
		}
	})

	t.Run("switching_retains_previous_files_duller", func(t *testing.T) {
		nav := &GitNavigatorState{
			selectedIdx:   1,
			detailLoading: true,
			detail: gitcore.CommitDetail{
				Hash:        "def5678",
				FullMessage: "Next commit",
				Files: []gitcore.CommitFileChange{
					{Path: "a.go", Status: 'A'},
					{Path: "m.go", Status: 'M'},
					{Path: "d.go", Status: 'D'},
				},
			},
		}
		buf := NewCellBuf(60, 8)
		renderCommitInspectorPane(&buf, 0, 0, 60, 8, nav)
		hdrY := -1
		for y := 0; y < buf.Height; y++ {
			if buf.Get(0, y).Grapheme == string(glyphAdded) {
				hdrY = y
				break
			}
		}
		if hdrY < 0 {
			t.Fatal("expected retained '✚1 added' header row while loading")
		}
		if got := buf.Get(0, hdrY).Style.Foreground(); got != colorGhostNavy {
			t.Errorf("stale icon fg = %#x, want colorGhostNavy %#x", got, colorGhostNavy)
		}
		if got := buf.Get(1, hdrY).Style.Foreground(); got != colorFadedGreen {
			t.Errorf("stale added header fg = %#x, want colorFadedGreen %#x", got, colorFadedGreen)
		}
		if buf.Get(1, hdrY).Style.HasAttribute(terminal.CharBold) {
			t.Errorf("stale header should not be bold")
		}
		if got := buf.Get(0, hdrY+1).Style.Foreground(); got != colorFadedMeta {
			t.Errorf("stale file path fg = %#x, want colorFadedMeta %#x", got, colorFadedMeta)
		}
	})
}

func TestRenderGitNavigator_DividerDoesNotOverwriteTitle(t *testing.T) {
	nav := &GitNavigatorState{
		selectedIdx: 1,
		rows: []gitcore.GraphRow{
			{Hash: "aaaaaaa1", ShortHash: "aaaaaaa", Subject: "head", Col: 0, Prefix: "─"},
		},
	}
	// At width 90, innerW=88 (vertical split at divX=52), title spans across divX.
	title := "git: rustica"
	buf := renderGitNavigator(90, 20, title, true, nav, false, nil, 0)
	var row0 strings.Builder
	for x := 0; x < buf.Width; x++ {
		g := buf.Get(x, 0).Grapheme
		if g == "" {
			g = " "
		}
		row0.WriteString(g)
	}
	if !strings.Contains(row0.String(), " "+title+" ") {
		t.Fatalf("vertical divider overwrote panel title on row 0: %q", row0.String())
	}
}

func TestCommitInspectorCompactHeaderAndTimestamps(t *testing.T) {
	tz := time.FixedZone("JST", 9*3600)
	t1 := time.Date(2026, 12, 6, 7, 35, 12, 0, tz)
	t2 := time.Date(2026, 12, 6, 8, 10, 45, 0, time.UTC)

	readRow := func(buf CellBuf, y int) string {
		var b strings.Builder
		for x := 0; x < buf.Width; x++ {
			g := buf.Get(x, y).Grapheme
			if g == "" {
				g = " "
			}
			b.WriteString(g)
		}
		return b.String()
	}

	t.Run("matching_author_committer_single_line", func(t *testing.T) {
		hash := "034a0ea96e90998ff513fd1006692be50d05417a"
		nav := &GitNavigatorState{
			selectedIdx: 1,
			detail: gitcore.CommitDetail{
				Hash:           hash,
				AuthorName:     "Alice",
				AuthorEmail:    "alice@example.com",
				Date:           t1,
				CommitterName:  "Alice",
				CommitterEmail: "alice@example.com",
				CommitterDate:  t1,
				FullMessage:    "Msg",
			},
		}
		buf := NewCellBuf(60, 6)
		renderCommitInspectorPane(&buf, 0, 0, 60, 6, nav)
		row0 := readRow(buf, 0)
		if !strings.HasPrefix(row0, hash) || strings.Contains(row0, "commit ") {
			t.Fatalf("row 0 = %q, want bare full hash %q", row0, hash)
		}
		row1 := readRow(buf, 1)
		if strings.Contains(row1, "ᵃ") || strings.Contains(row1, "ᶜ") || strings.Contains(row1, "<") || strings.Contains(row1, ">") {
			t.Fatalf("row 1 = %q, expected no ᵃ/ᶜ or <> when author==committer", row1)
		}
		if !strings.Contains(row1, "alice@example.com") || !strings.Contains(row1, "2026-12-06 07:35:12 +0900") {
			t.Fatalf("row 1 = %q, missing email or full timestamp with tz", row1)
		}
		emailX := strings.Index(row1, "alice@example.com")
		if !buf.Get(emailX, 1).Style.HasAttribute(terminal.CharUnderline) {
			t.Errorf("expected email cell at x=%d to be underlined", emailX)
		}
	})

	t.Run("differing_committer_shows_markers_and_pins_timestamp", func(t *testing.T) {
		nav := &GitNavigatorState{
			selectedIdx: 1,
			detail: gitcore.CommitDetail{
				Hash:           "034a0ea96e90998ff513fd1006692be50d05417a",
				AuthorName:     "Junji Takakura",
				AuthorEmail:    "j.takakura@gmail.com",
				Date:           t1,
				CommitterName:  "Junji Takakura",
				CommitterEmail: "j.takakura@gmail.com",
				CommitterDate:  t2,
				FullMessage:    "Msg",
			},
		}
		buf := NewCellBuf(48, 8)
		renderCommitInspectorPane(&buf, 0, 0, 48, 8, nav)
		row1 := readRow(buf, 1)
		row2 := readRow(buf, 2)
		if !strings.HasPrefix(row1, "ᵃ ") || !strings.HasSuffix(row1, "2026-12-06 07:35:12 +0900") {
			t.Fatalf("author row = %q, want 'ᵃ ' prefix and pinned timestamp", row1)
		}
		if !strings.HasPrefix(row2, "ᶜ ") || !strings.HasSuffix(row2, "2026-12-06 08:10:45 +0000") {
			t.Fatalf("committer row = %q, want 'ᶜ ' prefix and pinned timestamp", row2)
		}
		if got := buf.Get(0, 1).Style.Foreground(); got != colorGray {
			t.Errorf("author fg = %#x, want colorGray", got)
		}
		if got := buf.Get(0, 2).Style.Foreground(); got != colorFadedMeta {
			t.Errorf("committer fg = %#x, want colorFadedMeta", got)
		}
	})
}
