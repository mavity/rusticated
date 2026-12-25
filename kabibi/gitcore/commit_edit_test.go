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
)

func initTwoCommitRepo(t *testing.T) (dir string, c1, c2 plumbing.Hash) {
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

	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("one\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("a.txt"); err != nil {
		t.Fatal(err)
	}
	c1, err = wt.Commit("first commit", &git.CommitOptions{Author: sig, Committer: sig})
	if err != nil {
		t.Fatal(err)
	}

	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("two\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := wt.Add("a.txt"); err != nil {
		t.Fatal(err)
	}
	sig2 := &object.Signature{Name: "Alice", Email: "alice@example.com", When: time.Date(2026, 11, 21, 10, 0, 0, 0, time.UTC)}
	c2, err = wt.Commit("second commit", &git.CommitOptions{Author: sig2, Committer: sig2})
	if err != nil {
		t.Fatal(err)
	}
	return dir, c1, c2
}

func TestCommitRefAddDelete(t *testing.T) {
	dir, c1, c2 := initTwoCommitRepo(t)
	repo, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}

	if err := repo.AddLocalBranch("side", c1.String()); err != nil {
		t.Fatalf("AddLocalBranch: %v", err)
	}
	if err := repo.AddLightweightTag("v0.1", c2.String()); err != nil {
		t.Fatalf("AddLightweightTag: %v", err)
	}

	// Deleting checked-out HEAD branch must be refused.
	headRef, err := repo.repo.Head()
	if err != nil {
		t.Fatal(err)
	}
	if err := repo.DeleteLocalBranch(headRef.Name().Short()); err == nil {
		t.Fatal("expected error when deleting checked-out branch")
	}

	if err := repo.DeleteLocalBranch("side"); err != nil {
		t.Fatalf("DeleteLocalBranch: %v", err)
	}
	if err := repo.DeleteTag("v0.1"); err != nil {
		t.Fatalf("DeleteTag: %v", err)
	}
}

func TestCommitMetadataAmendAndDescendantRewrite(t *testing.T) {
	dir, c1, c2 := initTwoCommitRepo(t)
	repo, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}

	// Inspect impact on HEAD (c2) vs older commit (c1).
	impHead, err := repo.InspectRewriteImpact(c2.String())
	if err != nil {
		t.Fatal(err)
	}
	if !impHead.IsHead || impHead.DescendantCommits != 0 {
		t.Fatalf("impact on HEAD = %+v, want IsHead=true DescendantCommits=0", impHead)
	}
	impOld, err := repo.InspectRewriteImpact(c1.String())
	if err != nil {
		t.Fatal(err)
	}
	if impOld.IsHead || impOld.DescendantCommits != 1 || len(impOld.AffectedBranches) != 1 {
		t.Fatalf("impact on c1 = %+v, want IsHead=false DescendantCommits=1 AffectedBranches=1", impOld)
	}

	// Rewrite c1's message and author -> c2 must be rewritten on top of new c1.
	newTime := time.Date(2026, 11, 20, 12, 30, 0, 0, time.UTC)
	newC1, err := repo.UpdateCommitMetadata(c1.String(), CommitMetadataEdit{
		Message:        "first commit (edited)\n",
		AuthorName:     "Bob",
		AuthorEmail:    "bob@example.com",
		AuthorTime:     newTime,
		CommitterName:  "Bob",
		CommitterEmail: "bob@example.com",
		CommitterTime:  newTime,
	})
	if err != nil {
		t.Fatalf("UpdateCommitMetadata(c1): %v", err)
	}
	if newC1 == c1.String() {
		t.Fatal("expected new commit hash after metadata edit")
	}

	headRef, err := repo.repo.Head()
	if err != nil {
		t.Fatal(err)
	}
	headCommit, err := repo.repo.CommitObject(headRef.Hash())
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(headCommit.Message) != "second commit" {
		t.Fatalf("rewritten HEAD message = %q, want %q", headCommit.Message, "second commit")
	}
	if len(headCommit.ParentHashes) != 1 || headCommit.ParentHashes[0].String() != newC1 {
		t.Fatalf("rewritten HEAD parent = %v, want %s", headCommit.ParentHashes, newC1)
	}
	parentCommit, err := repo.repo.CommitObject(headCommit.ParentHashes[0])
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(parentCommit.Message) != "first commit (edited)" || parentCommit.Author.Name != "Bob" {
		t.Fatalf("rewritten c1 = msg:%q author:%q", parentCommit.Message, parentCommit.Author.Name)
	}
}
