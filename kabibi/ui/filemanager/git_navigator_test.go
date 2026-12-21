package filemanager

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
	topHash := writeCommit("src/main.go", "package main\n", "Add main", base.Add(time.Hour))

	pane := NewFilePaneWidget("test")
	defer pane.Close()

	if err := pane.EnterGitNavigator(dir, ""); err != nil {
		t.Fatalf("EnterGitNavigator: %v", err)
	}
	if pane.Mode() != GitNavMode {
		t.Fatalf("Mode = %v, want GitNavMode", pane.Mode())
	}

	// Render both wide (vertical split) and narrow (horizontal split).
	for _, sz := range [][2]int{{100, 20}, {52, 20}} {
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
		if !strings.Contains(text, "Files (1)") {
			t.Fatalf("size %v missing inspector Files (1):\n%s", sz, text)
		}
		if !strings.Contains(text, "src/main.go") {
			t.Fatalf("size %v missing changed file src/main.go:\n%s", sz, text)
		}
	}

	// Move down to root commit and verify snapshot round-trip.
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyDown})
	row, ok := pane.Navigator().SelectedRow()
	if !ok || row.Hash != rootHash {
		t.Fatalf("expected root commit selected after Down, got %+v", row)
	}

	repo, err := gitcore.Open(dir)
	if err != nil {
		t.Fatalf("gitcore.Open: %v", err)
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
	if !strings.Contains(sb.String(), "SNAPSHOT "+rootHash[:7]) {
		t.Fatalf("expected snapshot banner, got:\n%s", sb.String())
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

	// Pressing Esc exits GitNavMode back to DirMode focusing .git.
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyEscape})
	if pane.Mode() != DirMode {
		t.Fatalf("Mode after Esc = %v, want DirMode", pane.Mode())
	}
	sel, ok := pane.SelectedItem()
	if !ok || sel.Name() != ".git" {
		t.Fatalf("expected .git focused after exiting GitNavMode, got %+v", sel)
	}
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
