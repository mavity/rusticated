package gitcore

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/format/index"
	"github.com/go-git/go-git/v5/plumbing/object"
)

func TestDirChangeStatusFilesDirsIgnoreAndRename(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	when := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	writeFile := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
	}
	stage := func(rel string) {
		t.Helper()
		if _, err := wt.Add(rel); err != nil {
			t.Fatalf("Add(%s): %v", rel, err)
		}
	}

	writeFile(".gitignore", "ignored.log\nignored_dir/\n")
	writeFile("clean.txt", "clean\n")
	writeFile("mod.txt", "v1\n")
	writeFile("oldname.txt", "unique-rename-payload-12345\n")
	writeFile("pkg/a.go", "package pkg\n")
	stage(".gitignore")
	stage("clean.txt")
	stage("mod.txt")
	stage("oldname.txt")
	stage("pkg/a.go")
	if _, err := wt.Commit("base", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: when},
	}); err != nil {
		t.Fatalf("Commit: %v", err)
	}

	// Modify tracked file in worktree (bump mtime/size).
	writeFile("mod.txt", "v2-modified\n")
	// Modify tracked file inside subdir pkg/.
	writeFile("pkg/a.go", "package pkg // edited\n")
	// Stage a new file in a new directory.
	writeFile("newpkg/b.go", "package newpkg\n")
	stage("newpkg/b.go")
	// Stage a rename at root.
	writeFile("renamed.txt", "unique-rename-payload-12345\n")
	stage("renamed.txt")
	if _, err := wt.Remove("oldname.txt"); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	// Untracked file & dir, plus ignored file & dir.
	writeFile("untracked.txt", "new\n")
	writeFile("untracked_dir/x.txt", "x\n")
	writeFile("ignored.log", "noise\n")
	writeFile("ignored_dir/y.txt", "y\n")

	entries := []string{
		".git", ".gitignore", "clean.txt", "mod.txt", "renamed.txt",
		"pkg", "newpkg", "untracked.txt", "untracked_dir", "ignored.log", "ignored_dir",
	}
	got, err := DirChangeStatus(context.Background(), dir, entries)
	if err != nil {
		t.Fatalf("DirChangeStatus: %v", err)
	}

	want := map[string]byte{
		"clean.txt":     0,
		".gitignore":    0,
		".git":          0,
		"ignored.log":   0,
		"ignored_dir":   0,
		"mod.txt":       'M',
		"renamed.txt":   'R',
		"pkg":           'M',
		"newpkg":        'A',
		"untracked.txt": 'A',
		"untracked_dir": 'A',
	}
	for name, w := range want {
		if got[name] != w {
			t.Errorf("DirChangeStatus[%q] = %q, want %q", name, got[name], w)
		}
	}

	// Subdirectory view inside pkg/.
	subGot, err := DirChangeStatus(context.Background(), filepath.Join(dir, "pkg"), []string{"a.go"})
	if err != nil {
		t.Fatalf("DirChangeStatus(pkg): %v", err)
	}
	if subGot["a.go"] != 'M' {
		t.Fatalf("subGot[a.go] = %q, want 'M'", subGot["a.go"])
	}
}

func TestDirChangeStatusLinkedWorktree(t *testing.T) {
	mainDir := t.TempDir()
	r, err := git.PlainInit(mainDir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	if err := os.WriteFile(filepath.Join(mainDir, "file.txt"), []byte("hello\n"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if _, err := wt.Add("file.txt"); err != nil {
		t.Fatalf("Add: %v", err)
	}
	h, err := wt.Commit("init", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
	})
	if err != nil {
		t.Fatalf("Commit: %v", err)
	}

	// Create a linked worktree directory with .git file + commondir pointing back to mainDir/.git.
	wtGitDir := filepath.Join(mainDir, ".git", "worktrees", "wt1")
	if err := os.MkdirAll(wtGitDir, 0o755); err != nil {
		t.Fatalf("MkdirAll wtGitDir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wtGitDir, "commondir"), []byte("../..\n"), 0o644); err != nil {
		t.Fatalf("write commondir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wtGitDir, "HEAD"), []byte(h.String()+"\n"), 0o644); err != nil {
		t.Fatalf("write HEAD: %v", err)
	}
	// Copy main index into worktree git dir.
	idxBytes, err := os.ReadFile(filepath.Join(mainDir, ".git", "index"))
	if err != nil {
		t.Fatalf("read main index: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wtGitDir, "index"), idxBytes, 0o644); err != nil {
		t.Fatalf("write wt index: %v", err)
	}

	wtDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(wtDir, ".git"), []byte("gitdir: "+wtGitDir+"\n"), 0o644); err != nil {
		t.Fatalf("write .git file: %v", err)
	}
	// Put modified file.txt and an untracked file in the linked worktree.
	if err := os.WriteFile(filepath.Join(wtDir, "file.txt"), []byte("hello from worktree\n"), 0o644); err != nil {
		t.Fatalf("WriteFile wt: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wtDir, "extra.txt"), []byte("extra\n"), 0o644); err != nil {
		t.Fatalf("WriteFile extra: %v", err)
	}

	got, err := DirChangeStatus(context.Background(), wtDir, []string{".git", "file.txt", "extra.txt"})
	if err != nil {
		t.Fatalf("DirChangeStatus(worktree): %v", err)
	}
	if got["file.txt"] != 'M' {
		t.Errorf("worktree file.txt = %q, want 'M'", got["file.txt"])
	}
	if got["extra.txt"] != 'A' {
		t.Errorf("worktree extra.txt = %q, want 'A'", got["extra.txt"])
	}
}

func TestDirChangeStatusSubmodule(t *testing.T) {
	parentDir := t.TempDir()
	parentRepo, err := git.PlainInit(parentDir, false)
	if err != nil {
		t.Fatalf("PlainInit parent: %v", err)
	}
	subDir := filepath.Join(parentDir, "submod")
	subRepo, err := git.PlainInit(subDir, false)
	if err != nil {
		t.Fatalf("PlainInit sub: %v", err)
	}
	subWT, err := subRepo.Worktree()
	if err != nil {
		t.Fatalf("sub Worktree: %v", err)
	}
	if err := os.WriteFile(filepath.Join(subDir, "s.txt"), []byte("v1\n"), 0o644); err != nil {
		t.Fatalf("WriteFile sub: %v", err)
	}
	if _, err := subWT.Add("s.txt"); err != nil {
		t.Fatalf("sub Add: %v", err)
	}
	subH1, err := subWT.Commit("sub init", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
	})
	if err != nil {
		t.Fatalf("sub Commit: %v", err)
	}

	// Record a 160000 submodule entry pointing to subH1 in parent's HEAD and index.
	treeObj := &object.Tree{
		Entries: []object.TreeEntry{{Name: "submod", Mode: filemode.Submodule, Hash: subH1}},
	}
	encTree := parentRepo.Storer.NewEncodedObject()
	if err := treeObj.Encode(encTree); err != nil {
		t.Fatalf("Encode tree: %v", err)
	}
	treeHash, err := parentRepo.Storer.SetEncodedObject(encTree)
	if err != nil {
		t.Fatalf("SetEncodedObject tree: %v", err)
	}
	commitObj := &object.Commit{
		Author:    object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
		Committer: object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
		Message:   "add submod",
		TreeHash:  treeHash,
	}
	encCommit := parentRepo.Storer.NewEncodedObject()
	if err := commitObj.Encode(encCommit); err != nil {
		t.Fatalf("Encode commit: %v", err)
	}
	commitHash, err := parentRepo.Storer.SetEncodedObject(encCommit)
	if err != nil {
		t.Fatalf("SetEncodedObject commit: %v", err)
	}
	if err := parentRepo.Storer.SetReference(plumbing.NewHashReference(plumbing.Master, commitHash)); err != nil {
		t.Fatalf("SetReference: %v", err)
	}
	idx := &index.Index{
		Version: 2,
		Entries: []*index.Entry{{Name: "submod", Mode: filemode.Submodule, Hash: subH1}},
	}
	if err := parentRepo.Storer.SetIndex(idx); err != nil {
		t.Fatalf("SetIndex: %v", err)
	}

	// 1. Clean submodule matching subH1 -> no marker.
	got, err := DirChangeStatus(context.Background(), parentDir, []string{"submod"})
	if err != nil {
		t.Fatalf("DirChangeStatus(clean submod): %v", err)
	}
	if got["submod"] != 0 {
		t.Fatalf("clean submod = %q, want 0", got["submod"])
	}

	// 2. Dirty file inside submodule -> 'M'.
	if err := os.WriteFile(filepath.Join(subDir, "s.txt"), []byte("v2-dirty\n"), 0o644); err != nil {
		t.Fatalf("WriteFile dirty sub: %v", err)
	}
	got, err = DirChangeStatus(context.Background(), parentDir, []string{"submod"})
	if err != nil {
		t.Fatalf("DirChangeStatus(dirty submod): %v", err)
	}
	if got["submod"] != 'M' {
		t.Fatalf("dirty submod = %q, want 'M'", got["submod"])
	}

	// 3. Commit inside submodule (HEAD != subH1) -> still 'M'.
	if _, err := subWT.Add("s.txt"); err != nil {
		t.Fatalf("sub Add 2: %v", err)
	}
	if _, err := subWT.Commit("sub v2", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
	}); err != nil {
		t.Fatalf("sub Commit 2: %v", err)
	}
	got, err = DirChangeStatus(context.Background(), parentDir, []string{"submod"})
	if err != nil {
		t.Fatalf("DirChangeStatus(head mismatch submod): %v", err)
	}
	if got["submod"] != 'M' {
		t.Fatalf("head-mismatch submod = %q, want 'M'", got["submod"])
	}
}

func TestDirChangeStatusRespectsCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err := DirChangeStatus(ctx, t.TempDir(), []string{"a.txt"})
	if err == nil {
		t.Fatal("expected context.Canceled error")
	}
}

func TestDirChangeStatusUntrackedDirsAndNestedGitignore(t *testing.T) {
	dir := t.TempDir()
	repo, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := repo.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "tracked.txt"), []byte("ok\n"), 0o644); err != nil {
		t.Fatalf("WriteFile tracked: %v", err)
	}
	if _, err := wt.Add("tracked.txt"); err != nil {
		t.Fatalf("Add: %v", err)
	}
	if _, err := wt.Commit("init", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
	}); err != nil {
		t.Fatalf("Commit: %v", err)
	}

	// 1. Empty untracked directory -> no marker.
	emptyDir := filepath.Join(dir, "empty-dir")
	if err := os.Mkdir(emptyDir, 0o755); err != nil {
		t.Fatalf("Mkdir empty: %v", err)
	}

	// 2. Self-ignoring directory using "/**/*" (matches .playwright-mcp/.vscode/external).
	globSelfDir := filepath.Join(dir, "self-glob")
	if err := os.Mkdir(globSelfDir, 0o755); err != nil {
		t.Fatalf("Mkdir self-glob: %v", err)
	}
	if err := os.WriteFile(filepath.Join(globSelfDir, ".gitignore"), []byte("/**/*"), 0o644); err != nil {
		t.Fatalf("WriteFile self-glob .gitignore: %v", err)
	}
	if err := os.WriteFile(filepath.Join(globSelfDir, "ignored.json"), []byte("{}"), 0o644); err != nil {
		t.Fatalf("WriteFile ignored.json: %v", err)
	}

	// 3. Self-ignoring directory using "*".
	starSelfDir := filepath.Join(dir, "self-star")
	if err := os.Mkdir(starSelfDir, 0o755); err != nil {
		t.Fatalf("Mkdir self-star: %v", err)
	}
	if err := os.WriteFile(filepath.Join(starSelfDir, ".gitignore"), []byte("*\n"), 0o644); err != nil {
		t.Fatalf("WriteFile self-star .gitignore: %v", err)
	}
	if err := os.WriteFile(filepath.Join(starSelfDir, "ignored.log"), []byte("x"), 0o644); err != nil {
		t.Fatalf("WriteFile ignored.log: %v", err)
	}

	// 4. Directory with nested .gitignore ignoring *.log but leaving keep.txt -> 'A'.
	mixedDir := filepath.Join(dir, "mixed")
	if err := os.Mkdir(mixedDir, 0o755); err != nil {
		t.Fatalf("Mkdir mixed: %v", err)
	}
	if err := os.WriteFile(filepath.Join(mixedDir, ".gitignore"), []byte("*.log\n"), 0o644); err != nil {
		t.Fatalf("WriteFile mixed .gitignore: %v", err)
	}
	if err := os.WriteFile(filepath.Join(mixedDir, "skip.log"), []byte("x"), 0o644); err != nil {
		t.Fatalf("WriteFile skip.log: %v", err)
	}
	if err := os.WriteFile(filepath.Join(mixedDir, "keep.txt"), []byte("hello"), 0o644); err != nil {
		t.Fatalf("WriteFile keep.txt: %v", err)
	}

	got, err := DirChangeStatus(context.Background(), dir, []string{"tracked.txt", "empty-dir", "self-glob", "self-star", "mixed"})
	if err != nil {
		t.Fatalf("DirChangeStatus: %v", err)
	}
	for _, clean := range []string{"tracked.txt", "empty-dir", "self-glob", "self-star"} {
		if got[clean] != 0 {
			t.Errorf("%s = %q, want 0", clean, got[clean])
		}
	}
	if got["mixed"] != 'A' {
		t.Errorf("mixed = %q, want 'A'", got["mixed"])
	}
}

func TestDirChangeStatusRusticaRootMatchesCleanMarkers(t *testing.T) {
	rusticaRoot := filepath.Clean(filepath.Join("..", ".."))
	entries, err := os.ReadDir(rusticaRoot)
	if err != nil {
		t.Skipf("cannot read rustica root: %v", err)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	got, err := DirChangeStatus(context.Background(), rusticaRoot, names)
	if err != nil {
		t.Fatalf("DirChangeStatus(rustica): %v", err)
	}
	for _, name := range []string{".playwright-mcp", ".vscode", "external", "u-root", "mohab.bat"} {
		if got[name] != 0 {
			t.Errorf("rustica/%s = %q, want 0", name, got[name])
		}
	}
}

func TestRepoBadgeCountsAddedModifiedDeleted(t *testing.T) {
	dir := t.TempDir()
	repo, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := repo.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	for name, content := range map[string]string{
		"mod.txt":    "v1\n",
		"del.txt":    "gone\n",
		".gitignore": "*.ignored\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatalf("WriteFile %s: %v", name, err)
		}
		if _, err := wt.Add(name); err != nil {
			t.Fatalf("Add %s: %v", name, err)
		}
	}
	if _, err := wt.Commit("init", &git.CommitOptions{
		Author: &object.Signature{Name: "Test", Email: "t@e.com", When: time.Now()},
	}); err != nil {
		t.Fatalf("Commit: %v", err)
	}

	if err := os.WriteFile(filepath.Join(dir, "mod.txt"), []byte("v2-edited\n"), 0o644); err != nil {
		t.Fatalf("WriteFile mod: %v", err)
	}
	if err := os.Remove(filepath.Join(dir, "del.txt")); err != nil {
		t.Fatalf("Remove del: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "new.txt"), []byte("untracked\n"), 0o644); err != nil {
		t.Fatalf("WriteFile new: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "skip.ignored"), []byte("ignored\n"), 0o644); err != nil {
		t.Fatalf("WriteFile skip.ignored: %v", err)
	}

	info, ok := RepoBadge(filepath.Join(dir, ".git"))
	if !ok {
		t.Fatal("RepoBadge returned ok=false")
	}
	if info.Added != 1 || info.Modified != 1 || info.Deleted != 1 || info.Uncommitted != 3 {
		t.Fatalf("RepoBadge = %+v, want Added=1 Modified=1 Deleted=1 Uncommitted=3", info)
	}
}
