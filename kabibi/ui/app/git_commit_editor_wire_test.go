package app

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
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/filemanager"
)

func initTwoCommitAppRepo(t *testing.T) (dir, c1Hash, c2Hash string) {
	t.Helper()
	dir = t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	sig := &object.Signature{Name: "Alice", Email: "alice@example.com", When: time.Date(2026, 11, 20, 10, 0, 0, 0, time.UTC)}
	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte("package main\nfunc main() { println(1) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("main.go"); err != nil {
		t.Fatal(err)
	}
	c1, err := wt.Commit("First commit", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}

	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte("package main\nfunc main() { println(2) }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("main.go"); err != nil {
		t.Fatal(err)
	}
	c2, err := wt.Commit("Second commit", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}
	return dir, c1.String(), c2.String()
}

func TestAppWidgetSnapshotHeaderEnterAndF4OpenCommitEditor(t *testing.T) {
	dir, _, c2 := initTwoCommitAppRepo(t)
	w := NewWidget(AppWidgetOptions{
		WorkingDir:    dir,
		PanelsVisible: true,
		DisableAI:     true,
	})
	defer w.Close()

	pane := w.Panels().ActivePane()
	repo, err := gitcore.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	tfs, err := gitcore.OpenTreeFS(repo, c2)
	if err != nil {
		t.Fatal(err)
	}
	if err := pane.EnterGitSnapshot(dir, c2, []string{"master"}, tfs, ""); err != nil {
		t.Fatalf("EnterGitSnapshot: %v", err)
	}
	w.Render(ui.Rect{W: 120, H: 30}, ui.RenderContext{Focused: true})

	// Up selects the 2-3 line commit header; Enter MUST go through AppWidget.HandleEvent
	// and open w.commitEditor.
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyUp})
	if !pane.SnapshotHeaderSelected() {
		t.Fatal("Up via AppWidget did not select snapshot commit header")
	}
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	w.mu.Lock()
	ced := w.commitEditor
	w.mu.Unlock()
	if ced == nil {
		t.Fatalf("Enter on snapshot commit header via AppWidget.HandleEvent did not open commit metadata editor (dialog=%v)", w.Dialog())
	}
	rendered := w.Render(ui.Rect{W: 120, H: 30}, ui.RenderContext{Focused: true})
	if !strings.Contains(rendered, "Second commit") {
		t.Fatal("rendered commit editor does not contain commit message")
	}

	// Esc closes commit metadata editor.
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyEscape})
	w.mu.Lock()
	ced = w.commitEditor
	w.mu.Unlock()
	if ced != nil {
		t.Fatal("Esc did not close clean commit metadata editor")
	}

	// F4 on selected snapshot header also opens commit metadata editor.
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyF4})
	w.mu.Lock()
	ced = w.commitEditor
	w.mu.Unlock()
	if ced == nil {
		t.Fatal("F4 on snapshot commit header via AppWidget.HandleEvent did not open commit metadata editor")
	}
}

func TestAppWidgetGitNavRightSplitEnterOpensDiffAndF4Edits(t *testing.T) {
	dir, _, c2 := initTwoCommitAppRepo(t)
	w := NewWidget(AppWidgetOptions{
		WorkingDir:    dir,
		PanelsVisible: true,
		DisableAI:     true,
	})
	defer w.Close()

	pane := w.Panels().ActivePane()
	if err := pane.EnterGitNavigator(dir, c2); err != nil {
		t.Fatalf("EnterGitNavigator: %v", err)
	}
	_ = pane.Navigator().WaitDetail(context.Background())

	// Render wide so commit inspector is on the right (vertical split).
	w.Render(ui.Rect{W: 220, H: 30}, ui.RenderContext{Focused: true})
	if pane.Mode() != filemanager.GitNavMode {
		t.Fatal("expected GitNavMode")
	}
	if !pane.Navigator().IsRightSplit() {
		t.Fatal("expected right split at width 220")
	}

	// Right enters right-hand inspector; Down moves to main.go; Enter opens diff editor.
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyRight})
	if !pane.Navigator().InspectorFocused() {
		t.Fatal("Right via AppWidget did not focus inspector")
	}
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyDown})
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	ed := w.Editor()
	if ed == nil {
		t.Fatal("Enter on inspector changed file via AppWidget did not open editor")
	}
	if !ed.DiffMode() {
		t.Fatal("expected modified commit file opened from inspector to default to Diff mode")
	}

	// Esc closes diff editor; F4 opens commit metadata editor.
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyEscape})
	if w.Editor() != nil {
		t.Fatal("Esc did not close read-only diff editor")
	}
	w.HandleEvent(input.KeyPressEvent{Code: input.KeyF4})
	w.mu.Lock()
	ced := w.commitEditor
	w.mu.Unlock()
	if ced == nil {
		t.Fatal("F4 in GitNavMode via AppWidget did not open commit metadata editor")
	}
}
