package shell

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
)

func TestRunGitSubShellUsesInProcessShell(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code, err := runGitSubShell(
		context.Background(),
		t.TempDir(),
		map[string]string{"BISECT_VALUE": "value with spaces"},
		`printf '%s' "$BISECT_VALUE"`,
		nil,
		&stdout,
		&stderr,
	)
	if err != nil {
		t.Fatalf("run shell command: %v", err)
	}
	if code != 0 || stdout.String() != "value with spaces" {
		t.Fatalf("shell result = (exit %d, stdout %q, stderr %q)", code, stdout.String(), stderr.String())
	}
}

func TestRunGitSubShellPreservesExitStatus(t *testing.T) {
	code, err := runGitSubShell(context.Background(), t.TempDir(), nil, "exit 7", nil, nil, nil)
	if err != nil {
		t.Fatalf("run exit command: %v", err)
	}
	if code != 7 {
		t.Fatalf("exit status = %d, want 7", code)
	}
}

func TestJoinShellArgumentsPreservesArgumentBoundaries(t *testing.T) {
	command := joinShellArguments([]string{"test-script", "a value", "it's fine"})
	var stdout bytes.Buffer
	code, err := runGitSubShell(context.Background(), t.TempDir(), nil,
		"printf '%s|' "+command, nil, &stdout, nil)
	if err != nil {
		t.Fatalf("run quoted command: %v", err)
	}
	if code != 0 || stdout.String() != "test-script|a value|it's fine|" {
		t.Fatalf("quoted command result = (exit %d, stdout %q), want preserved arguments", code, stdout.String())
	}
}

func TestBisectTermReadsConfiguredTerms(t *testing.T) {
	gitDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(gitDir, "BISECT_TERMS"), []byte("regression\nfixed\n"), 0o600); err != nil {
		t.Fatalf("write custom bisect terms: %v", err)
	}
	for _, test := range []struct {
		code int
		want string
	}{
		{code: 0, want: "fixed"},
		{code: 1, want: "regression"},
		{code: 125, want: "skip"},
	} {
		if got := bisectTerm(gitDir, test.code); got != test.want {
			t.Errorf("bisectTerm(%d) = %q, want %q", test.code, got, test.want)
		}
	}
}

func TestGitBisectRunMarksEachCommitInProcess(t *testing.T) {
	root := t.TempDir()
	repo, err := git.PlainInit(root, false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}
	worktree, err := repo.Worktree()
	if err != nil {
		t.Fatalf("open worktree: %v", err)
	}
	author := &object.Signature{Name: "Kabibi Test", Email: "test@example.test"}
	var commits []string
	for i, content := range []string{"good\n", "middle\n", "bad\n"} {
		if err := os.WriteFile(filepath.Join(root, "state.txt"), []byte(content), 0o644); err != nil {
			t.Fatalf("write commit %d: %v", i, err)
		}
		if _, err := worktree.Add("state.txt"); err != nil {
			t.Fatalf("stage commit %d: %v", i, err)
		}
		hash, err := worktree.Commit("commit "+content, &git.CommitOptions{Author: author})
		if err != nil {
			t.Fatalf("create commit %d: %v", i, err)
		}
		commits = append(commits, hash.String())
	}

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create execution session: %v", err)
	}
	start, err := session.RunCommand(context.Background(),
		"git bisect start "+commits[2]+" "+commits[0], nil, SourceUserShell, nil)
	if err != nil || start.ExitCode != 0 {
		t.Fatalf("start bisect: (exit %d, err %v, output %q)", start.ExitCode, err, start.Output)
	}
	result, err := session.RunCommand(context.Background(), "git bisect run true", nil, SourceUserShell, nil)
	if err != nil || result.ExitCode != 0 {
		t.Fatalf("run bisect: (exit %d, err %v, output %q)", result.ExitCode, err, result.Output)
	}
	if !strings.Contains(result.Output, "bisect run success") {
		t.Fatalf("bisect output %q does not report successful completion", result.Output)
	}
}

func TestGitReplaceCreatesListsAndDeletesReplacementRef(t *testing.T) {
	root := t.TempDir()
	repo, err := git.PlainInit(root, false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}
	worktree, err := repo.Worktree()
	if err != nil {
		t.Fatalf("open worktree: %v", err)
	}
	author := &object.Signature{Name: "Kabibi Test", Email: "test@example.test"}
	var commits []string
	for _, content := range []string{"first\n", "second\n"} {
		if err := os.WriteFile(filepath.Join(root, "state.txt"), []byte(content), 0o644); err != nil {
			t.Fatalf("write commit content: %v", err)
		}
		if _, err := worktree.Add("state.txt"); err != nil {
			t.Fatalf("stage commit content: %v", err)
		}
		hash, err := worktree.Commit("commit "+content, &git.CommitOptions{Author: author})
		if err != nil {
			t.Fatalf("create commit: %v", err)
		}
		commits = append(commits, hash.String())
	}
	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create execution session: %v", err)
	}
	create, err := session.RunCommand(context.Background(),
		"git replace "+commits[0]+" "+commits[1], nil, SourceUserShell, nil)
	if err != nil || create.ExitCode != 0 {
		t.Fatalf("create replacement: (exit %d, err %v, output %q)", create.ExitCode, err, create.Output)
	}
	list, err := session.RunCommand(context.Background(), "git replace --list", nil, SourceUserShell, nil)
	if err != nil || list.ExitCode != 0 || !strings.Contains(list.Output, commits[0]) {
		t.Fatalf("list replacements: (exit %d, err %v, output %q)", list.ExitCode, err, list.Output)
	}
	remove, err := session.RunCommand(context.Background(),
		"git replace --delete "+commits[0], nil, SourceUserShell, nil)
	if err != nil || remove.ExitCode != 0 {
		t.Fatalf("delete replacement: (exit %d, err %v, output %q)", remove.ExitCode, err, remove.Output)
	}
	list, err = session.RunCommand(context.Background(), "git replace --list", nil, SourceUserShell, nil)
	if err != nil || list.ExitCode != 0 || strings.Contains(list.Output, commits[0]) {
		t.Fatalf("list after deletion: (exit %d, err %v, output %q)", list.ExitCode, err, list.Output)
	}
	graft, err := session.RunCommand(context.Background(),
		"git replace --graft "+commits[1], nil, SourceUserShell, nil)
	if err != nil || graft.ExitCode != 0 {
		t.Fatalf("graft commit: (exit %d, err %v, output %q)", graft.ExitCode, err, graft.Output)
	}
	replacementRef := plumbing.ReferenceName("refs/replace/" + commits[1])
	replacement, err := repo.Reference(replacementRef, false)
	if err != nil {
		t.Fatalf("read graft replacement ref: %v", err)
	}
	originalCommit, err := repo.CommitObject(plumbing.NewHash(commits[1]))
	if err != nil {
		t.Fatalf("read original commit: %v", err)
	}
	graftedCommit, err := repo.CommitObject(replacement.Hash())
	if err != nil {
		t.Fatalf("read grafted commit: %v", err)
	}
	if len(graftedCommit.ParentHashes) != 0 || graftedCommit.TreeHash != originalCommit.TreeHash ||
		graftedCommit.Message != originalCommit.Message {
		t.Fatalf("grafted commit = %#v, want same tree/message and no parents", graftedCommit)
	}
}

func TestGitNotesAddAppendListShowAndRemove(t *testing.T) {
	root := t.TempDir()
	repo, err := git.PlainInit(root, false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}

	config, err := repo.Config()
	if err != nil {
		t.Fatalf("read repository config: %v", err)
	}
	config.User.Name = "Kabibi Test"
	config.User.Email = "test@example.test"
	if err := repo.Storer.SetConfig(config); err != nil {
		t.Fatalf("configure repository identity: %v", err)
	}
	worktree, err := repo.Worktree()
	if err != nil {
		t.Fatalf("open worktree: %v", err)
	}
	if err := os.WriteFile(filepath.Join(root, "tracked.txt"), []byte("content\n"), 0o644); err != nil {
		t.Fatalf("write tracked file: %v", err)
	}
	if _, err := worktree.Add("tracked.txt"); err != nil {
		t.Fatalf("stage tracked file: %v", err)
	}
	commitHash, err := worktree.Commit("initial", &git.CommitOptions{
		Author: &object.Signature{Name: "Kabibi Test", Email: "test@example.test"},
	})
	if err != nil {
		t.Fatalf("create commit: %v", err)
	}
	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create execution session: %v", err)
	}
	add, err := session.RunCommand(context.Background(),
		"git notes add -m first "+commitHash.String(), nil, SourceUserShell, nil)
	if err != nil || add.ExitCode != 0 {
		t.Fatalf("add note: (exit %d, err %v, output %q)", add.ExitCode, err, add.Output)
	}
	appendNote, err := session.RunCommand(context.Background(),
		"git notes append -m second "+commitHash.String(), nil, SourceUserShell, nil)
	if err != nil || appendNote.ExitCode != 0 {
		t.Fatalf("append note: (exit %d, err %v, output %q)", appendNote.ExitCode, err, appendNote.Output)
	}
	custom, err := session.RunCommand(context.Background(),
		"git notes --ref=refs/notes/custom add --message=custom "+commitHash.String(),
		nil, SourceUserShell, nil)
	if err != nil || custom.ExitCode != 0 {
		t.Fatalf("add custom-ref note: (exit %d, err %v, output %q)", custom.ExitCode, err, custom.Output)
	}
	customList, err := session.RunCommand(context.Background(),
		"git notes list --ref refs/notes/custom", nil, SourceUserShell, nil)
	if err != nil || customList.ExitCode != 0 || !strings.Contains(customList.Output, " "+commitHash.String()) {
		t.Fatalf("list custom-ref notes: (exit %d, err %v, output %q)", customList.ExitCode, err, customList.Output)
	}
	show, err := session.RunCommand(context.Background(),
		"git notes show "+commitHash.String(), nil, SourceUserShell, nil)
	if err != nil || show.ExitCode != 0 || show.Output != "first\nsecond" {
		t.Fatalf("show note: (exit %d, err %v, output %q)", show.ExitCode, err, show.Output)
	}
	list, err := session.RunCommand(context.Background(), "git notes list", nil, SourceUserShell, nil)
	if err != nil || list.ExitCode != 0 || !strings.Contains(list.Output, " "+commitHash.String()) {
		t.Fatalf("list notes: (exit %d, err %v, output %q)", list.ExitCode, err, list.Output)
	}
	remove, err := session.RunCommand(context.Background(),
		"git notes remove "+commitHash.String(), nil, SourceUserShell, nil)
	if err != nil || remove.ExitCode != 0 {
		t.Fatalf("remove note: (exit %d, err %v, output %q)", remove.ExitCode, err, remove.Output)
	}
}

func TestEncodeGitNotesTreeSortsEntries(t *testing.T) {
	repo, err := git.PlainInit(t.TempDir(), false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}
	root := &noteTreeNode{
		files: make(map[string]plumbing.Hash),
		dirs: map[string]*noteTreeNode{
			"bb": {
				files: map[string]plumbing.Hash{
					"z": plumbing.NewHash(strings.Repeat("2", 40)),
					"a": plumbing.NewHash(strings.Repeat("1", 40)),
				},
				dirs: make(map[string]*noteTreeNode),
			},
			"aa": {
				files: map[string]plumbing.Hash{
					"z": plumbing.NewHash(strings.Repeat("4", 40)),
					"a": plumbing.NewHash(strings.Repeat("3", 40)),
				},
				dirs: make(map[string]*noteTreeNode),
			},
		},
	}
	if _, err := encodeNoteTree(repo, root); err != nil {
		t.Fatalf("encode notes tree: %v", err)
	}
}

func TestGitNotesPruneRemovesNotesForUnreachableObjects(t *testing.T) {
	root := t.TempDir()
	repo, err := git.PlainInit(root, false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}
	config, err := repo.Config()
	if err != nil {
		t.Fatalf("read repository config: %v", err)
	}
	config.User.Name = "Kabibi Test"
	config.User.Email = "test@example.test"
	if err := repo.Storer.SetConfig(config); err != nil {
		t.Fatalf("configure repository identity: %v", err)
	}
	worktree, err := repo.Worktree()
	if err != nil {
		t.Fatalf("open worktree: %v", err)
	}
	author := &object.Signature{Name: "Kabibi Test", Email: "test@example.test"}
	var commits []plumbing.Hash
	for _, content := range []string{"reachable\n", "unreachable\n"} {
		if err := os.WriteFile(filepath.Join(root, "state.txt"), []byte(content), 0o644); err != nil {
			t.Fatalf("write commit content: %v", err)
		}
		if _, err := worktree.Add("state.txt"); err != nil {
			t.Fatalf("stage commit content: %v", err)
		}
		hash, err := worktree.Commit("commit "+content, &git.CommitOptions{Author: author})
		if err != nil {
			t.Fatalf("create commit: %v", err)
		}
		commits = append(commits, hash)
	}
	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create execution session: %v", err)
	}
	for _, hash := range commits {
		add, err := session.RunCommand(context.Background(),
			"git notes add -m note "+hash.String(), nil, SourceUserShell, nil)
		if err != nil || add.ExitCode != 0 {
			t.Fatalf("add note for %s: (exit %d, err %v, output %q)", hash, add.ExitCode, err, add.Output)
		}
	}
	head, err := repo.Reference(plumbing.HEAD, false)
	if err != nil || head.Type() != plumbing.SymbolicReference {
		t.Fatalf("read symbolic HEAD: (%v, err %v)", head, err)
	}
	if err := repo.Storer.SetReference(plumbing.NewHashReference(head.Target(), commits[0])); err != nil {
		t.Fatalf("move branch back to reachable commit: %v", err)
	}
	prune, err := session.RunCommand(context.Background(), "git notes prune", nil, SourceUserShell, nil)
	if err != nil || prune.ExitCode != 0 {
		t.Fatalf("prune notes: (exit %d, err %v, output %q)", prune.ExitCode, err, prune.Output)
	}
	list, err := session.RunCommand(context.Background(), "git notes list", nil, SourceUserShell, nil)
	if err != nil || list.ExitCode != 0 {
		t.Fatalf("list notes after prune: (exit %d, err %v, output %q)", list.ExitCode, err, list.Output)
	}
	if !strings.Contains(list.Output, " "+commits[0].String()) ||
		strings.Contains(list.Output, " "+commits[1].String()) {
		t.Fatalf("notes after prune = %q, want only reachable target %s", list.Output, commits[0])
	}
}

func initRewriteTestRepo(t *testing.T) (string, *git.Repository, *git.Worktree) {
	t.Helper()
	root := t.TempDir()
	repo, err := git.PlainInit(root, false)
	if err != nil {
		t.Fatalf("initialize repository: %v", err)
	}
	cfg, err := repo.Config()
	if err != nil {
		t.Fatalf("read config: %v", err)
	}
	cfg.User.Name = "Kabibi Test"
	cfg.User.Email = "test@example.test"
	if err := repo.Storer.SetConfig(cfg); err != nil {
		t.Fatalf("set config: %v", err)
	}
	wt, err := repo.Worktree()
	if err != nil {
		t.Fatalf("open worktree: %v", err)
	}
	return root, repo, wt
}

func commitFile(t *testing.T, root string, wt *git.Worktree, name, content, msg string) plumbing.Hash {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
	if _, err := wt.Add(name); err != nil {
		t.Fatalf("stage %s: %v", name, err)
	}
	hash, err := wt.Commit(msg, &git.CommitOptions{
		Author: &object.Signature{Name: "Kabibi Test", Email: "test@example.test"},
	})
	if err != nil {
		t.Fatalf("commit %q: %v", msg, err)
	}
	return hash
}

func TestAutosquashTodoLinesReordersFixupAndSquash(t *testing.T) {
	in := []string{
		"pick 1111111 first feature",
		"pick 2222222 second feature",
		"pick 3333333 fixup! first feature",
		"pick 4444444 squash! first feature",
	}
	got := autosquashTodoLines(in)
	want := []string{
		"pick 1111111 first feature",
		"fixup 3333333 fixup! first feature",
		"squash 4444444 squash! first feature",
		"pick 2222222 second feature",
	}
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("index %d: got %q, want %q (all: %v)", i, got[i], want[i], got)
		}
	}
}

func TestGitRebaseAutosquashAndExec(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	base := commitFile(t, root, wt, "base.txt", "base\n", "base commit")
	commitFile(t, root, wt, "a.txt", "a1\n", "add a")
	commitFile(t, root, wt, "b.txt", "b1\n", "add b")
	commitFile(t, root, wt, "a.txt", "a2\n", "fixup! add a")

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	markerPath := filepath.ToSlash(filepath.Join(root, "exec-count.txt"))
	res, err := session.RunCommand(
		context.Background(),
		"git rebase --autosquash -x 'printf x >> \""+markerPath+"\"' "+base.String(),
		nil, SourceUserShell, nil,
	)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("rebase failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}

	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	iter, err := repo.Log(&git.LogOptions{From: head.Hash()})
	if err != nil {
		t.Fatalf("log: %v", err)
	}
	var msgs []string
	_ = iter.ForEach(func(c *object.Commit) error {
		msgs = append(msgs, commitSubject(c.Message))
		return nil
	})
	if len(msgs) != 3 || msgs[0] != "add b" || msgs[1] != "add a" || msgs[2] != "base commit" {
		t.Fatalf("commits after autosquash = %v, want [add b, add a, base commit]", msgs)
	}
	data, err := os.ReadFile(filepath.Join(root, "a.txt"))
	if err != nil || string(data) != "a2\n" {
		t.Fatalf("a.txt = %q (err %v), want %q", string(data), err, "a2\n")
	}
	execCount, err := os.ReadFile(filepath.Join(root, "exec-count.txt"))
	if err != nil || string(execCount) != "xxx" {
		t.Fatalf("exec-count.txt = %q (err %v), want %q (one exec per todo commit)", string(execCount), err, "xxx")
	}
}

func TestGitRebaseInteractiveDropWithSequenceEditor(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	base := commitFile(t, root, wt, "base.txt", "base\n", "base commit")
	commitFile(t, root, wt, "keep.txt", "keep\n", "keep me")
	commitFile(t, root, wt, "drop.txt", "drop\n", "drop me")

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	scriptPath := filepath.ToSlash(filepath.Join(t.TempDir(), "seq-editor.sh"))
	script := "sed 's/^pick \\(.*drop me\\)/drop \\1/' \"$1\" > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"\n"
	if err := os.WriteFile(filepath.FromSlash(scriptPath), []byte(script), 0o755); err != nil {
		t.Fatalf("write sequence editor script: %v", err)
	}
	res, err := session.RunCommand(
		context.Background(),
		"GIT_SEQUENCE_EDITOR='sh \""+scriptPath+"\"' git rebase -i "+base.String(),
		nil, SourceUserShell, nil,
	)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("interactive rebase failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	iter, err := repo.Log(&git.LogOptions{From: head.Hash()})
	if err != nil {
		t.Fatalf("log: %v", err)
	}
	var msgs []string
	_ = iter.ForEach(func(c *object.Commit) error {
		msgs = append(msgs, commitSubject(c.Message))
		return nil
	})
	if len(msgs) != 2 || msgs[0] != "keep me" || msgs[1] != "base commit" {
		t.Fatalf("commits after drop = %v, want [keep me, base commit]", msgs)
	}
	if _, err := os.Stat(filepath.Join(root, "drop.txt")); !os.IsNotExist(err) {
		t.Fatalf("drop.txt still exists after drop")
	}
}

func TestGitFilterBranchEnvMsgTreeAndPruneEmpty(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	commitFile(t, root, wt, "secret.txt", "password\n", "add secret")
	commitFile(t, root, wt, "keep.txt", "hello\n", "add keep")
	origHead, err := repo.Head()
	if err != nil {
		t.Fatalf("read orig HEAD: %v", err)
	}

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	cmd := "git filter-branch " +
		`--env-filter 'GIT_AUTHOR_NAME="Rewritten"; GIT_AUTHOR_EMAIL="rewritten@example.test"' ` +
		`--msg-filter 'printf "[rw] "; cat' ` +
		`--tree-filter 'rm -f secret.txt' ` +
		"--prune-empty HEAD"
	res, err := session.RunCommand(context.Background(), cmd, nil, SourceUserShell, nil)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("filter-branch failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}

	newHead, err := repo.Head()
	if err != nil {
		t.Fatalf("read new HEAD: %v", err)
	}
	if newHead.Hash() == origHead.Hash() {
		t.Fatalf("HEAD was not rewritten")
	}
	backupRef, err := repo.Reference(plumbing.ReferenceName("refs/original/"+origHead.Name().String()), false)
	if err != nil || backupRef.Hash() != origHead.Hash() {
		t.Fatalf("backup ref = %v (err %v), want %s", backupRef, err, origHead.Hash())
	}

	// Because secret.txt was removed from the root commit, it becomes empty and pruned.
	iter, err := repo.Log(&git.LogOptions{From: newHead.Hash()})
	if err != nil {
		t.Fatalf("log: %v", err)
	}
	var commits []*object.Commit
	_ = iter.ForEach(func(c *object.Commit) error {
		commits = append(commits, c)
		return nil
	})
	if len(commits) != 1 {
		t.Fatalf("got %d commits after prune-empty, want 1", len(commits))
	}
	c := commits[0]
	if c.Author.Name != "Rewritten" || c.Author.Email != "rewritten@example.test" {
		t.Fatalf("rewritten author = %#v", c.Author)
	}
	if commitSubject(c.Message) != "[rw] add keep" {
		t.Fatalf("rewritten message = %q, want %q", c.Message, "[rw] add keep")
	}
	if _, err := c.File("secret.txt"); err == nil {
		t.Fatalf("secret.txt still present in rewritten commit")
	}
	if _, err := c.File("keep.txt"); err != nil {
		t.Fatalf("keep.txt missing from rewritten commit: %v", err)
	}

	// Refuses to overwrite existing backup without -f.
	res2, err := session.RunCommand(context.Background(), `git filter-branch --msg-filter 'cat' HEAD`, nil, SourceUserShell, nil)
	if err == nil && res2.ExitCode == 0 {
		t.Fatalf("expected second filter-branch without -f to fail due to existing backup")
	}
}

func TestGitRebaseInteractiveUsesBuiltinEditorHook(t *testing.T) {
	t.Setenv("GIT_SEQUENCE_EDITOR", "")
	t.Setenv("GIT_EDITOR", "")
	t.Setenv("VISUAL", "")
	t.Setenv("EDITOR", "")
	root, repo, wt := initRewriteTestRepo(t)
	base := commitFile(t, root, wt, "base.txt", "base\n", "base commit")
	commitFile(t, root, wt, "a.txt", "a\n", "original message")

	var opened []string
	hooks := &DirectPromptHooks{
		OpenEditor: func(ctx context.Context, path string) error {
			opened = append(opened, filepath.Base(path))
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			switch filepath.Base(path) {
			case "git-rebase-todo":
				updated := strings.Replace(string(data), "pick ", "reword ", 1)
				return os.WriteFile(path, []byte(updated), 0o600)
			case "COMMIT_EDITMSG":
				return os.WriteFile(path, []byte("reworded by kabibi\n"), 0o600)
			}
			return nil
		},
	}

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	ctx := withDirectPrompt(context.Background(), 4, hooks)
	res, err := session.RunCommand(ctx, "git rebase -i "+base.String(), nil, SourceUserShell, nil)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("interactive rebase with built-in editor failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	if len(opened) != 2 || opened[0] != "git-rebase-todo" || opened[1] != "COMMIT_EDITMSG" {
		t.Fatalf("opened files = %v, want [git-rebase-todo COMMIT_EDITMSG]", opened)
	}
	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	c, err := repo.CommitObject(head.Hash())
	if err != nil {
		t.Fatalf("load HEAD commit: %v", err)
	}
	if commitSubject(c.Message) != "reworded by kabibi" {
		t.Fatalf("HEAD message = %q, want %q", c.Message, "reworded by kabibi")
	}
}

func TestGitFilterBranchSubdirectoryFilter(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	commitFile(t, root, wt, "other.txt", "ignore\n", "only other")
	commitFile(t, root, wt, "pkg/a.txt", "one\n", "add pkg/a")
	commitFile(t, root, wt, "other2.txt", "ignore2\n", "touch other again")
	commitFile(t, root, wt, "pkg/b.txt", "two\n", "add pkg/b")

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	res, err := session.RunCommand(context.Background(), "git filter-branch --subdirectory-filter pkg --original refs/backup HEAD", nil, SourceUserShell, nil)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("subdirectory-filter failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	if _, err := repo.Reference(plumbing.ReferenceName("refs/backup/"+head.Name().String()), false); err != nil {
		t.Fatalf("expected custom --original backup ref: %v", err)
	}
	iter, err := repo.Log(&git.LogOptions{From: head.Hash()})
	if err != nil {
		t.Fatalf("log: %v", err)
	}
	var msgs []string
	var headCommit *object.Commit
	_ = iter.ForEach(func(c *object.Commit) error {
		if headCommit == nil {
			headCommit = c
		}
		msgs = append(msgs, commitSubject(c.Message))
		return nil
	})
	if len(msgs) != 2 || msgs[0] != "add pkg/b" || msgs[1] != "add pkg/a" {
		t.Fatalf("commits = %v, want [add pkg/b, add pkg/a]", msgs)
	}
	if _, err := headCommit.File("a.txt"); err != nil {
		t.Fatalf("expected flattened a.txt: %v", err)
	}
	if _, err := headCommit.File("b.txt"); err != nil {
		t.Fatalf("expected flattened b.txt: %v", err)
	}
}

func TestGitFilterBranchIndexFilterRestoresIndex(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	commitFile(t, root, wt, "secret.txt", "pw\n", "add secret")
	commitFile(t, root, wt, "keep.txt", "ok\n", "add keep")

	indexPath := filepath.Join(root, ".git", "index")
	origIndex, err := os.ReadFile(indexPath)
	if err != nil {
		t.Fatalf("read original index: %v", err)
	}

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	res, err := session.RunCommand(
		context.Background(),
		`git filter-branch --index-filter 'git rm --cached --ignore-unmatch secret.txt' --prune-empty HEAD`,
		nil, SourceUserShell, nil,
	)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("index-filter failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}

	afterIndex, err := os.ReadFile(indexPath)
	if err != nil || !bytes.Equal(origIndex, afterIndex) {
		t.Fatalf("original .git/index was not restored (err %v)", err)
	}

	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	c, err := repo.CommitObject(head.Hash())
	if err != nil {
		t.Fatalf("load HEAD commit: %v", err)
	}
	if _, err := c.File("secret.txt"); err == nil {
		t.Fatalf("secret.txt still present after index-filter")
	}
	if _, err := c.File("keep.txt"); err != nil {
		t.Fatalf("keep.txt missing after index-filter: %v", err)
	}
	if len(c.ParentHashes) != 0 {
		t.Fatalf("expected pruned empty root commit, got parents %v", c.ParentHashes)
	}
}

func TestGitFilterBranchParentAndCommitAndTagNameFilters(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	commitFile(t, root, wt, "a.txt", "1\n", "first")
	h2 := commitFile(t, root, wt, "b.txt", "2\n", "second")
	h3 := commitFile(t, root, wt, "c.txt", "3\n", "third")

	// Lightweight tag on h2, annotated tag on h3.
	if err := repo.Storer.SetReference(plumbing.NewHashReference(plumbing.NewTagReferenceName("v1"), h2)); err != nil {
		t.Fatalf("create lightweight tag: %v", err)
	}
	if _, err := repo.CreateTag("v2", h3, &git.CreateTagOptions{
		Tagger:  &object.Signature{Name: "Kabibi Test", Email: "test@example.test"},
		Message: "release v2\n",
	}); err != nil {
		t.Fatalf("create annotated tag: %v", err)
	}

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	// Parent-filter drops all parents so HEAD becomes a single root commit; tag-name-filter adds prefix.
	res, err := session.RunCommand(
		context.Background(),
		`git filter-branch --parent-filter 'cat >/dev/null' --tag-name-filter 'printf "rw-"; cat' -- --all`,
		nil, SourceUserShell, nil,
	)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("parent/tag-name filter failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	head, err := repo.Head()
	if err != nil {
		t.Fatalf("read HEAD: %v", err)
	}
	hc, err := repo.CommitObject(head.Hash())
	if err != nil {
		t.Fatalf("load HEAD: %v", err)
	}
	if len(hc.ParentHashes) != 0 {
		t.Fatalf("expected root commit after parent-filter, got parents %v", hc.ParentHashes)
	}
	if _, err := repo.Reference(plumbing.NewTagReferenceName("rw-v1"), false); err != nil {
		t.Fatalf("expected rewritten lightweight tag rw-v1: %v", err)
	}
	annRef, err := repo.Reference(plumbing.NewTagReferenceName("rw-v2"), false)
	if err != nil {
		t.Fatalf("expected rewritten annotated tag rw-v2: %v", err)
	}
	tagObj, err := repo.TagObject(annRef.Hash())
	if err != nil {
		t.Fatalf("expected annotated tag object for rw-v2: %v", err)
	}
	if tagObj.Target != head.Hash() || tagObj.Message != "release v2\n" {
		t.Fatalf("rw-v2 = (target %s, msg %q), want (%s, %q)", tagObj.Target, tagObj.Message, head.Hash(), "release v2\n")
	}

	// Commit-filter skips the commit whose subject is "skip-me".
	root2, repo2, wt2 := initRewriteTestRepo(t)
	commitFile(t, root2, wt2, "f1.txt", "1\n", "keep-one")
	skipHash := commitFile(t, root2, wt2, "f2.txt", "2\n", "skip-me")
	commitFile(t, root2, wt2, "f3.txt", "3\n", "keep-two")

	session2, err := NewExecutionSession(root2)
	if err != nil {
		t.Fatalf("create session2: %v", err)
	}
	cmd := `git filter-branch --commit-filter 'if [ "$GIT_COMMIT" = "` + skipHash.String() + `" ]; then skip_commit "$@"; else git_commit_non_empty_tree "$@"; fi' HEAD`
	res2, err := session2.RunCommand(context.Background(), cmd, nil, SourceUserShell, nil)
	if err != nil || res2.ExitCode != 0 {
		t.Fatalf("commit-filter failed: (exit %d, err %v, output %q)", res2.ExitCode, err, res2.Output)
	}
	head2, err := repo2.Head()
	if err != nil {
		t.Fatalf("read head2: %v", err)
	}
	iter2, err := repo2.Log(&git.LogOptions{From: head2.Hash()})
	if err != nil {
		t.Fatalf("log2: %v", err)
	}
	var msgs2 []string
	_ = iter2.ForEach(func(c *object.Commit) error {
		msgs2 = append(msgs2, commitSubject(c.Message))
		return nil
	})
	if len(msgs2) != 2 || msgs2[0] != "keep-two" || msgs2[1] != "keep-one" {
		t.Fatalf("commits after commit-filter = %v, want [keep-two, keep-one]", msgs2)
	}
}

func TestGitRmIgnoreUnmatch(t *testing.T) {
	root, repo, wt := initRewriteTestRepo(t)
	commitFile(t, root, wt, "existing.txt", "keep\n", "add existing")

	session, err := NewExecutionSession(root)
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	res, err := session.RunCommand(context.Background(), "git rm --cached --ignore-unmatch missing.txt", nil, SourceUserShell, nil)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("git rm --ignore-unmatch missing failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	res, err = session.RunCommand(context.Background(), "git rm --cached --ignore-unmatch missing.txt existing.txt", nil, SourceUserShell, nil)
	if err != nil || res.ExitCode != 0 {
		t.Fatalf("git rm --ignore-unmatch mixed failed: (exit %d, err %v, output %q)", res.ExitCode, err, res.Output)
	}
	idx, err := repo.Storer.Index()
	if err != nil {
		t.Fatalf("read index: %v", err)
	}
	if len(idx.Entries) != 0 {
		t.Fatalf("expected existing.txt removed from index, got %d entries", len(idx.Entries))
	}
}
