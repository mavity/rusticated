package gitcore

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/mavity/rusticated/kabibi/usermount"
)

func initTestRepoWithBranches(t *testing.T) (string, *Repository, map[string]plumbing.Hash) {
	t.Helper()
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}

	baseTime := time.Date(2026, 12, 10, 10, 0, 0, 0, time.UTC)
	commit := func(file, content, msg string, when time.Time) plumbing.Hash {
		t.Helper()
		full := filepath.Join(dir, file)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := wt.Add(file); err != nil {
			t.Fatalf("Add: %v", err)
		}
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author: &object.Signature{Name: "Test", Email: "test@example.com", When: when},
		})
		if err != nil {
			t.Fatalf("Commit: %v", err)
		}
		return h
	}

	hashes := make(map[string]plumbing.Hash)
	hashes["root"] = commit("README.md", "hello\n", "Initial commit", baseTime)
	hashes["c1"] = commit("sub/a.txt", "alpha\n", "Add a.txt", baseTime.Add(time.Hour))

	// Create side branch from c1.
	if err := wt.Checkout(&git.CheckoutOptions{
		Branch: plumbing.NewBranchReferenceName("feat/side"),
		Create: true,
		Hash:   hashes["c1"],
	}); err != nil {
		t.Fatalf("Checkout side: %v", err)
	}
	hashes["side"] = commit("side.txt", "side content\n", "Side commit", baseTime.Add(2*time.Hour))

	// Back to master/main default branch and commit independent tip.
	headRef, _ := r.Reference(plumbing.NewBranchReferenceName("master"), true)
	mainBranch := plumbing.NewBranchReferenceName("master")
	if headRef == nil {
		mainBranch = plumbing.NewBranchReferenceName("main")
	}
	if err := wt.Checkout(&git.CheckoutOptions{Branch: mainBranch}); err != nil {
		t.Fatalf("Checkout main: %v", err)
	}
	hashes["main"] = commit("main.txt", "main content\n", "Main commit", baseTime.Add(3*time.Hour))

	// Leave one untracked file so Working tree row appears.
	if err := os.WriteFile(filepath.Join(dir, "dirty.txt"), []byte("dirty\n"), 0o644); err != nil {
		t.Fatalf("WriteFile dirty: %v", err)
	}

	repo, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	return dir, repo, hashes
}

func TestGraphWalkerIncrementalAndIndependentTips(t *testing.T) {
	dir, _, hashes := initTestRepoWithBranches(t)

	badge, ok := RepoBadge(dir)
	if !ok {
		t.Fatal("expected RepoBadge to succeed")
	}
	if badge.Branch == "" {
		t.Fatal("expected non-empty branch name")
	}

	walker, err := OpenGraphWalker(dir)
	if err != nil {
		t.Fatalf("OpenGraphWalker: %v", err)
	}

	// Page 2 rows at a time to exercise incremental loading.
	var rows []GraphRow
	for walker.HasMore() {
		page := walker.LoadNext(2)
		if len(page) == 0 {
			break
		}
		rows = append(rows, page...)
	}

	if len(rows) != 4 {
		t.Fatalf("got %d rows (want 4 commits)", len(rows))
	}
	if rows[0].Hash != hashes["main"].String() || !rows[0].IsHead {
		t.Fatalf("expected HEAD main commit first, got %+v", rows[0])
	}
	if rows[1].Hash != hashes["side"].String() {
		t.Fatalf("expected side commit second, got %+v", rows[1])
	}
	if rows[1].Glyph == GlyphOffshootTop {
		t.Fatalf("independent branch tip must not render fake merge glyph ├─┮, got %q", rows[1].Prefix)
	}
	if rows[3].Glyph != GlyphRoot || rows[3].Hash != hashes["root"].String() {
		t.Fatalf("expected root commit last with GlyphRoot, got %+v", rows[3])
	}
	if rows[0].DateHeader == "" {
		t.Fatal("expected first commit row to carry DateHeader")
	}

	detail, err := walker.Detail(rows[1])
	if err != nil {
		t.Fatalf("Detail(side): %v", err)
	}
	if len(detail.Files) != 1 || detail.Files[0].Path != "side.txt" || detail.Files[0].Status != 'A' {
		t.Fatalf("unexpected detail files: %+v", detail.Files)
	}
}

func TestTreeFSUsermountAndNativeHelpers(t *testing.T) {
	_, repo, hashes := initTestRepoWithBranches(t)

	tfs, err := OpenTreeFS(repo, hashes["side"].String())
	if err != nil {
		t.Fatalf("OpenTreeFS: %v", err)
	}

	st, errno := tfs.Stat("sub/a.txt", 0)
	if errno != 0 || st.Kind != usermount.StatKindFile || st.Size != uint64(len("alpha\n")) {
		t.Fatalf("Stat(sub/a.txt) = %+v, errno=%d", st, errno)
	}

	fid, kind, errno := tfs.Open("side.txt", 0)
	if errno != 0 || kind != usermount.StatKindFile {
		t.Fatalf("Open(side.txt) = fid=%d kind=%d errno=%d", fid, kind, errno)
	}
	data, errno := tfs.Read(fid, 0, 1024)
	if errno != 0 || string(data) != "side content\n" {
		t.Fatalf("Read(side.txt) = %q, errno=%d", string(data), errno)
	}
	tfs.Close(fid)

	// Read-only enforcement.
	if _, errno := tfs.Write(1, 0, []byte("x")); errno != usermount.ErrROFS {
		t.Fatalf("Write errno = %d, want ErrROFS", errno)
	}
	if errno := tfs.Mkdir("newdir", 0o755); errno != usermount.ErrROFS {
		t.Fatalf("Mkdir errno = %d, want ErrROFS", errno)
	}

	// Native helpers.
	entries, err := tfs.ListDir("")
	if err != nil {
		t.Fatalf("ListDir root: %v", err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name)
	}
	joined := strings.Join(names, ",")
	if !strings.Contains(joined, "README.md") || !strings.Contains(joined, "side.txt") || !strings.Contains(joined, "sub") {
		t.Fatalf("unexpected root entries: %s", joined)
	}
	if strings.Contains(joined, "main.txt") {
		t.Fatalf("side commit snapshot must not contain main.txt: %s", joined)
	}

	raw, err := tfs.ReadFile("sub/a.txt")
	if err != nil || string(raw) != "alpha\n" {
		t.Fatalf("ReadFile(sub/a.txt) = %q, err=%v", string(raw), err)
	}
}

func TestTreeFSChangeStatusDirsAndFiles(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	when := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	commit := func(msg string) plumbing.Hash {
		t.Helper()
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author: &object.Signature{Name: "Test", Email: "t@e.com", When: when},
		})
		if err != nil {
			t.Fatalf("Commit: %v", err)
		}
		when = when.Add(time.Minute)
		return h
	}
	write := func(rel, data string) {
		t.Helper()
		full := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(data), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := wt.Add(rel); err != nil {
			t.Fatalf("Add: %v", err)
		}
	}

	write("existing/keep.txt", "keep\n")
	write("olddir/moved.txt", "same-exact-content-for-rename-detection\n")
	commit("base")

	// 1. Modify existing file inside existing dir -> file M, dir M
	write("existing/keep.txt", "keep-modified\n")
	// 2. Add new file inside brand new dir -> file A, dir A
	write("newdir/fresh.txt", "fresh\n")
	// 3. Rename olddir/moved.txt -> renameddir/moved.txt (olddir removed) -> file R, dir R
	write("renameddir/moved.txt", "same-exact-content-for-rename-detection\n")
	if _, err := wt.Remove("olddir/moved.txt"); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	h2 := commit("changes")

	repo, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	tfs, err := OpenTreeFS(repo, h2.String())
	if err != nil {
		t.Fatalf("OpenTreeFS: %v", err)
	}

	cases := map[string]byte{
		"existing/keep.txt":    'M',
		"existing":             'M',
		"newdir/fresh.txt":     'A',
		"newdir":               'A',
		"renameddir/moved.txt": 'R',
		"renameddir":           'R',
	}
	for p, want := range cases {
		if got := tfs.ChangeStatus(p); got != want {
			t.Errorf("ChangeStatus(%q) = %q, want %q", p, got, want)
		}
	}
}
