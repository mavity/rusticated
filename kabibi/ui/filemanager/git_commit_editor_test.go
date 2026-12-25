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
	"github.com/mavity/rusticated/kabibi/ui"
)

func initTestRepoForEditor(t *testing.T) (dir string, hash string) {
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
	if err := os.WriteFile(filepath.Join(dir, "hello.go"), []byte("package main\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("hello.go"); err != nil {
		t.Fatal(err)
	}
	c, err := wt.Commit("Initial commit subject", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}
	return dir, c.String()
}

func TestGitNavRightSplitInspectorFocusAndSnapshotHeaderSelect(t *testing.T) {
	dir, hash := initTestRepoForEditor(t)
	pane := NewFilePaneWidget("test")
	if err := pane.EnterGitNavigator(dir, hash); err != nil {
		t.Fatalf("EnterGitNavigator: %v", err)
	}
	_ = pane.Navigator().WaitDetail(context.Background())

	// Narrow horizontal split (inspector on bottom): Right must NOT focus inspector.
	pane.Render(ui.Rect{W: 50, H: 24}, ui.RenderContext{Focused: true})
	if pane.Navigator().IsRightSplit() {
		t.Fatal("expected horizontal split on width 50")
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyRight})
	if pane.Navigator().InspectorFocused() {
		t.Fatal("Right must not enter inspector when inspector is on the bottom")
	}

	// Wide vertical split (inspector on right): Right focuses inspector, Left returns.
	pane.Render(ui.Rect{W: 110, H: 24}, ui.RenderContext{Focused: true})
	if !pane.Navigator().IsRightSplit() {
		t.Fatal("expected vertical right split on width 110")
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyRight})
	if !pane.Navigator().InspectorFocused() {
		t.Fatal("Right should focus right-hand inspector")
	}

	var openedFile string
	pane.OnOpenCommitFile = func(repoRoot, commitHash, relPath string, status byte) {
		openedFile = relPath
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyDown})
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	if openedFile != "hello.go" {
		t.Fatalf("Enter on inspector file opened %q, want %q", openedFile, "hello.go")
	}

	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft})
	if pane.Navigator().InspectorFocused() {
		t.Fatal("Left should return focus to commit graph")
	}

	// Enter GitSnapshotMode and verify Up from index 0 selects the 2-3 line commit header.
	repo, err := gitcore.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	tfs, err := gitcore.OpenTreeFS(repo, hash)
	if err != nil {
		t.Fatal(err)
	}
	if err := pane.EnterGitSnapshot(dir, hash, []string{"master"}, tfs, ""); err != nil {
		t.Fatalf("EnterGitSnapshot: %v", err)
	}
	if pane.SnapshotHeaderSelected() {
		t.Fatal("snapshot header should not be selected initially")
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyUp})
	if !pane.SnapshotHeaderSelected() {
		t.Fatal("Up from top entry should select snapshot commit header")
	}

	var editedHash string
	pane.OnEditCommit = func(repoRoot, commitHash string) {
		editedHash = commitHash
	}
	pane.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	if editedHash != hash {
		t.Fatalf("Enter on snapshot header edited %q, want %q", editedHash, hash)
	}
}

func TestGitCommitEditorEditMessageAndAddTag(t *testing.T) {
	dir, hash := initTestRepoForEditor(t)
	ced, err := NewGitCommitEditor(nil, dir, hash)
	if err != nil {
		t.Fatalf("NewGitCommitEditor: %v", err)
	}

	// Render full screen to verify no panic and expected sections.
	out := ced.Render(ui.Rect{W: 100, H: 30}, ui.RenderContext{Focused: true})
	if !strings.Contains(out, "Initial commit subject") {
		t.Fatal("expected commit subject in rendered metadata editor")
	}

	// Append "!" to message.
	ced.HandleEvent(input.KeyPressEvent{Code: input.KeyEnd})
	ced.HandleEvent(input.KeyPressEvent{Code: '!', Text: "!"})

	// Tab to refs, move right to [+ tag], add tag "v1.0".
	ced.HandleEvent(input.KeyPressEvent{Code: input.KeyTab})
	for i := 0; i < len(ced.chips)+1; i++ {
		ced.HandleEvent(input.KeyPressEvent{Code: input.KeyRight})
	}
	ced.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	for _, r := range "v1.0" {
		ced.HandleEvent(input.KeyPressEvent{Code: r, Text: string(r)})
	}
	ced.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})

	var savedHash string
	var closed bool
	ced.OnSaved = func(nh string) { savedHash = nh }
	ced.OnClose = func() { closed = true }

	// Save with F2.
	ced.HandleEvent(input.KeyPressEvent{Code: input.KeyF2})
	if !closed || savedHash == "" || savedHash == hash {
		t.Fatalf("expected save + close with new hash, got closed=%v savedHash=%q", closed, savedHash)
	}

	// Verify commit message and tag were persisted in Git.
	r, err := git.PlainOpen(dir)
	if err != nil {
		t.Fatal(err)
	}
	head, err := r.Head()
	if err != nil {
		t.Fatal(err)
	}
	c, err := r.CommitObject(head.Hash())
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(c.Message) != "Initial commit subject!" {
		t.Fatalf("persisted commit message = %q, want %q", c.Message, "Initial commit subject!")
	}
	if _, err := r.Tag("v1.0"); err != nil {
		t.Fatalf("expected tag v1.0 to exist: %v", err)
	}
}
