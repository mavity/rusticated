package shell

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/object"
	"mvdan.cc/sh/v3/interp"
)

type filterBranchOpts struct {
	envFilter  string
	msgFilter  string
	treeFilter string
	pruneEmpty bool
	force      bool
	all        bool
	revs       []string
}

func runGitFilterBranch(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) error {
	opts, err := parseFilterBranchOpts(invocation.args[1:])
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(2)
	}
	if opts.envFilter == "" && opts.msgFilter == "" && opts.treeFilter == "" && !opts.pruneEmpty {
		fmt.Fprintln(hc.Stderr, "usage: git filter-branch [-f] [--env-filter <cmd>] [--msg-filter <cmd>] [--tree-filter <cmd>] [--prune-empty] [--all | <rev>...]")
		return interp.ExitStatus(2)
	}

	env, err := prepareGitRewriteEnv(ctx, hc, invocation)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(1)
	}
	repo, err := openGitRepoForRewrite(invocation)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(128)
	}

	targets, err := resolveFilterBranchTargets(repo, opts)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(128)
	}
	if len(targets) == 0 {
		fmt.Fprintln(hc.Stderr, "git filter-branch: no refs to rewrite")
		return interp.ExitStatus(128)
	}

	// Refuse to overwrite existing backups unless --force is set.
	for _, ref := range targets {
		backupName := plumbing.ReferenceName("refs/original/" + ref.Name().String())
		if ref.Name() == plumbing.HEAD {
			backupName = "refs/original/HEAD"
		}
		if _, err := repo.Reference(backupName, false); err == nil && !opts.force {
			fmt.Fprintf(hc.Stderr, "git filter-branch: backup %s already exists (use -f to overwrite)\n", backupName)
			return interp.ExitStatus(1)
		}
	}

	commits, err := collectFilterBranchCommits(repo, targets)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(1)
	}

	commitMap := make(map[plumbing.Hash]plumbing.Hash, len(commits))
	for _, c := range commits {
		if err := ctx.Err(); err != nil {
			return err
		}
		author := c.Author
		committer := c.Committer
		message := c.Message
		treeHash := c.TreeHash

		commitEnv := cloneEnvMap(env)
		commitEnv["GIT_COMMIT"] = c.Hash.String()
		commitEnv["GIT_AUTHOR_NAME"] = author.Name
		commitEnv["GIT_AUTHOR_EMAIL"] = author.Email
		commitEnv["GIT_AUTHOR_DATE"] = formatFilterBranchDate(author.When)
		commitEnv["GIT_COMMITTER_NAME"] = committer.Name
		commitEnv["GIT_COMMITTER_EMAIL"] = committer.Email
		commitEnv["GIT_COMMITTER_DATE"] = formatFilterBranchDate(committer.When)

		if opts.envFilter != "" {
			updatedEnv, err := runEnvFilter(ctx, invocation.effectiveDir, commitEnv, opts.envFilter, hc.Stderr)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: env-filter failed on %s: %v\n", shortHash(c.Hash), err)
				return interp.ExitStatus(1)
			}
			applyEnvFilterIdentity(updatedEnv, &author, &committer)
		}

		if opts.treeFilter != "" {
			newTree, err := runTreeFilter(ctx, repo, treeHash, commitEnv, opts.treeFilter, hc.Stdout, hc.Stderr)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: tree-filter failed on %s: %v\n", shortHash(c.Hash), err)
				return interp.ExitStatus(1)
			}
			treeHash = newTree
		}

		if opts.msgFilter != "" {
			var out bytes.Buffer
			code, err := runGitSubShell(ctx, invocation.effectiveDir, commitEnv, opts.msgFilter, strings.NewReader(message), &out, hc.Stderr)
			if err != nil || code != 0 {
				fmt.Fprintf(hc.Stderr, "git filter-branch: msg-filter failed on %s (exit %d)\n", shortHash(c.Hash), code)
				return interp.ExitStatus(1)
			}
			message = out.String()
		}

		newParents := make([]plumbing.Hash, 0, len(c.ParentHashes))
		seenParent := make(map[plumbing.Hash]bool, len(c.ParentHashes))
		for _, p := range c.ParentHashes {
			mapped, ok := commitMap[p]
			if !ok {
				mapped = p
			}
			if mapped == plumbing.ZeroHash || seenParent[mapped] {
				continue
			}
			seenParent[mapped] = true
			newParents = append(newParents, mapped)
		}

		if opts.pruneEmpty {
			if len(newParents) == 1 {
				if parentCommit, pErr := repo.CommitObject(newParents[0]); pErr == nil && parentCommit.TreeHash == treeHash {
					commitMap[c.Hash] = newParents[0]
					continue
				}
			} else if len(newParents) == 0 {
				if tree, tErr := repo.TreeObject(treeHash); tErr == nil && len(tree.Entries) == 0 {
					commitMap[c.Hash] = plumbing.ZeroHash
					continue
				}
			}
		}

		newCommit := &object.Commit{
			Author:       author,
			Committer:    committer,
			Message:      message,
			TreeHash:     treeHash,
			ParentHashes: newParents,
			Encoding:     c.Encoding,
		}
		if newCommit.TreeHash == c.TreeHash &&
			newCommit.Message == c.Message &&
			newCommit.Author == c.Author &&
			newCommit.Committer == c.Committer &&
			sameHashSlice(newCommit.ParentHashes, c.ParentHashes) {
			commitMap[c.Hash] = c.Hash
			continue
		}
		encoded := repo.Storer.NewEncodedObject()
		if err := newCommit.Encode(encoded); err != nil {
			fmt.Fprintf(hc.Stderr, "git filter-branch: encode commit %s: %v\n", shortHash(c.Hash), err)
			return interp.ExitStatus(1)
		}
		newHash, err := repo.Storer.SetEncodedObject(encoded)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git filter-branch: store commit %s: %v\n", shortHash(c.Hash), err)
			return interp.ExitStatus(1)
		}
		commitMap[c.Hash] = newHash
	}

	rewritten := 0
	for _, ref := range targets {
		oldHash := ref.Hash()
		newHash, ok := commitMap[oldHash]
		if !ok || newHash == plumbing.ZeroHash || newHash == oldHash {
			continue
		}
		backupName := plumbing.ReferenceName("refs/original/" + ref.Name().String())
		if ref.Name() == plumbing.HEAD {
			backupName = "refs/original/HEAD"
		}
		if err := repo.Storer.SetReference(plumbing.NewHashReference(backupName, oldHash)); err != nil {
			fmt.Fprintf(hc.Stderr, "git filter-branch: backup %s: %v\n", backupName, err)
			return interp.ExitStatus(1)
		}
		if err := repo.Storer.SetReference(plumbing.NewHashReference(ref.Name(), newHash)); err != nil {
			fmt.Fprintf(hc.Stderr, "git filter-branch: update %s: %v\n", ref.Name(), err)
			return interp.ExitStatus(1)
		}
		fmt.Fprintf(hc.Stdout, "Ref '%s' was rewritten\n", ref.Name())
		rewritten++
	}
	if rewritten == 0 {
		fmt.Fprintln(hc.Stdout, "WARNING: Ref was unchanged")
	}
	return nil
}

func parseFilterBranchOpts(args []string) (filterBranchOpts, error) {
	var opts filterBranchOpts
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			opts.revs = append(opts.revs, args[i+1:]...)
			return opts, nil
		case a == "-f" || a == "--force":
			opts.force = true
		case a == "--prune-empty":
			opts.pruneEmpty = true
		case a == "--all":
			opts.all = true
		case a == "--env-filter":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--env-filter requires a command")
			}
			i++
			opts.envFilter = args[i]
		case strings.HasPrefix(a, "--env-filter="):
			opts.envFilter = strings.TrimPrefix(a, "--env-filter=")
		case a == "--msg-filter":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--msg-filter requires a command")
			}
			i++
			opts.msgFilter = args[i]
		case strings.HasPrefix(a, "--msg-filter="):
			opts.msgFilter = strings.TrimPrefix(a, "--msg-filter=")
		case a == "--tree-filter":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--tree-filter requires a command")
			}
			i++
			opts.treeFilter = args[i]
		case strings.HasPrefix(a, "--tree-filter="):
			opts.treeFilter = strings.TrimPrefix(a, "--tree-filter=")
		case strings.HasPrefix(a, "-"):
			return opts, fmt.Errorf("unsupported option %q", a)
		default:
			opts.revs = append(opts.revs, a)
		}
	}
	return opts, nil
}

func resolveFilterBranchTargets(repo *git.Repository, opts filterBranchOpts) ([]*plumbing.Reference, error) {
	if opts.all {
		iter, err := repo.References()
		if err != nil {
			return nil, err
		}
		var refs []*plumbing.Reference
		_ = iter.ForEach(func(r *plumbing.Reference) error {
			if r.Type() == plumbing.HashReference &&
				(r.Name().IsBranch() || r.Name().IsTag()) {
				refs = append(refs, r)
			}
			return nil
		})
		return refs, nil
	}
	revs := opts.revs
	if len(revs) == 0 {
		revs = []string{"HEAD"}
	}
	var refs []*plumbing.Reference
	for _, rev := range revs {
		if rev == "HEAD" {
			head, err := repo.Head()
			if err != nil {
				return nil, err
			}
			refs = append(refs, head)
			continue
		}
		if r, err := repo.Reference(plumbing.ReferenceName(rev), true); err == nil {
			refs = append(refs, r)
			continue
		}
		if r, err := repo.Reference(plumbing.NewBranchReferenceName(rev), true); err == nil {
			refs = append(refs, r)
			continue
		}
		if r, err := repo.Reference(plumbing.NewTagReferenceName(rev), true); err == nil {
			refs = append(refs, r)
			continue
		}
		return nil, fmt.Errorf("cannot resolve ref %q", rev)
	}
	return refs, nil
}

func collectFilterBranchCommits(repo *git.Repository, targets []*plumbing.Reference) ([]*object.Commit, error) {
	all := make(map[plumbing.Hash]*object.Commit)
	stack := make([]plumbing.Hash, 0, len(targets))
	for _, ref := range targets {
		stack = append(stack, ref.Hash())
	}
	for len(stack) > 0 {
		h := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		if _, seen := all[h]; seen {
			continue
		}
		c, err := repo.CommitObject(h)
		if err != nil {
			return nil, err
		}
		all[h] = c
		stack = append(stack, c.ParentHashes...)
	}

	// Post-order DFS guarantees every parent appears before its children.
	state := make(map[plumbing.Hash]uint8, len(all))
	ordered := make([]*object.Commit, 0, len(all))
	var visit func(h plumbing.Hash)
	visit = func(h plumbing.Hash) {
		if state[h] != 0 {
			return
		}
		state[h] = 1
		c := all[h]
		for _, p := range c.ParentHashes {
			if _, ok := all[p]; ok {
				visit(p)
			}
		}
		state[h] = 2
		ordered = append(ordered, c)
	}
	keys := make([]plumbing.Hash, 0, len(all))
	for h := range all {
		keys = append(keys, h)
	}
	sort.Slice(keys, func(i, j int) bool { return keys[i].String() < keys[j].String() })
	for _, h := range keys {
		visit(h)
	}
	return ordered, nil
}

func runEnvFilter(ctx context.Context, dir string, env map[string]string, cmd string, stderr io.Writer) (map[string]string, error) {
	const sentinel = "__KABIBI_ENV_FILTER__"
	script := cmd + "\n" +
		"printf '\\n" + sentinel + "\\n'\n" +
		"printf 'GIT_AUTHOR_NAME=%s\\0' \"$GIT_AUTHOR_NAME\"\n" +
		"printf 'GIT_AUTHOR_EMAIL=%s\\0' \"$GIT_AUTHOR_EMAIL\"\n" +
		"printf 'GIT_AUTHOR_DATE=%s\\0' \"$GIT_AUTHOR_DATE\"\n" +
		"printf 'GIT_COMMITTER_NAME=%s\\0' \"$GIT_COMMITTER_NAME\"\n" +
		"printf 'GIT_COMMITTER_EMAIL=%s\\0' \"$GIT_COMMITTER_EMAIL\"\n" +
		"printf 'GIT_COMMITTER_DATE=%s\\0' \"$GIT_COMMITTER_DATE\"\n"
	var out bytes.Buffer
	code, err := runGitSubShell(ctx, dir, env, script, nil, &out, stderr)
	if err != nil {
		return nil, err
	}
	if code != 0 {
		return nil, fmt.Errorf("exit status %d", code)
	}
	idx := bytes.LastIndex(out.Bytes(), []byte("\n"+sentinel+"\n"))
	if idx < 0 {
		return nil, fmt.Errorf("missing env-filter output sentinel")
	}
	payload := out.Bytes()[idx+len(sentinel)+2:]
	result := make(map[string]string, 6)
	for _, entry := range bytes.Split(payload, []byte{0}) {
		if len(entry) == 0 {
			continue
		}
		k, v, ok := strings.Cut(string(entry), "=")
		if ok {
			result[k] = v
		}
	}
	return result, nil
}

func applyEnvFilterIdentity(env map[string]string, author, committer *object.Signature) {
	if v, ok := env["GIT_AUTHOR_NAME"]; ok {
		author.Name = v
	}
	if v, ok := env["GIT_AUTHOR_EMAIL"]; ok {
		author.Email = v
	}
	if v, ok := env["GIT_AUTHOR_DATE"]; ok && v != "" {
		if t, ok := parseFilterBranchDate(v); ok {
			author.When = t
		}
	}
	if v, ok := env["GIT_COMMITTER_NAME"]; ok {
		committer.Name = v
	}
	if v, ok := env["GIT_COMMITTER_EMAIL"]; ok {
		committer.Email = v
	}
	if v, ok := env["GIT_COMMITTER_DATE"]; ok && v != "" {
		if t, ok := parseFilterBranchDate(v); ok {
			committer.When = t
		}
	}
}

func runTreeFilter(
	ctx context.Context,
	repo *git.Repository,
	treeHash plumbing.Hash,
	env map[string]string,
	cmd string,
	stdout, stderr io.Writer,
) (plumbing.Hash, error) {
	tmpDir, err := os.MkdirTemp("", "kabibi-filter-branch-*")
	if err != nil {
		return plumbing.ZeroHash, err
	}
	defer func() { _ = os.RemoveAll(tmpDir) }()

	tree, err := repo.TreeObject(treeHash)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	if err := extractTreeToDir(tree, tmpDir); err != nil {
		return plumbing.ZeroHash, err
	}

	code, err := runGitSubShell(ctx, tmpDir, env, cmd, nil, stdout, stderr)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	if code != 0 {
		return plumbing.ZeroHash, fmt.Errorf("exit status %d", code)
	}
	hash, err := buildTreeFromDir(repo, tmpDir)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	if hash == plumbing.ZeroHash {
		empty := &object.Tree{}
		obj := repo.Storer.NewEncodedObject()
		if err := empty.Encode(obj); err != nil {
			return plumbing.ZeroHash, err
		}
		return repo.Storer.SetEncodedObject(obj)
	}
	return hash, nil
}

func extractTreeToDir(tree *object.Tree, dir string) error {
	return tree.Files().ForEach(func(f *object.File) error {
		dst := filepath.Join(dir, filepath.FromSlash(f.Name))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		reader, err := f.Reader()
		if err != nil {
			return err
		}
		data, readErr := io.ReadAll(reader)
		_ = reader.Close()
		if readErr != nil {
			return readErr
		}
		perm := os.FileMode(0o644)
		if f.Mode == filemode.Executable {
			perm = 0o755
		}
		return os.WriteFile(dst, data, perm)
	})
}

func buildTreeFromDir(repo *git.Repository, dir string) (plumbing.Hash, error) {
	dirEntries, err := os.ReadDir(dir)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	entries := make([]object.TreeEntry, 0, len(dirEntries))
	for _, de := range dirEntries {
		full := filepath.Join(dir, de.Name())
		if de.IsDir() {
			subHash, err := buildTreeFromDir(repo, full)
			if err != nil {
				return plumbing.ZeroHash, err
			}
			if subHash == plumbing.ZeroHash {
				continue
			}
			entries = append(entries, object.TreeEntry{
				Name: de.Name(),
				Mode: filemode.Dir,
				Hash: subHash,
			})
			continue
		}
		info, err := de.Info()
		if err != nil {
			return plumbing.ZeroHash, err
		}
		data, err := os.ReadFile(full)
		if err != nil {
			return plumbing.ZeroHash, err
		}
		obj := repo.Storer.NewEncodedObject()
		obj.SetType(plumbing.BlobObject)
		obj.SetSize(int64(len(data)))
		w, err := obj.Writer()
		if err != nil {
			return plumbing.ZeroHash, err
		}
		if _, err := w.Write(data); err != nil {
			_ = w.Close()
			return plumbing.ZeroHash, err
		}
		if err := w.Close(); err != nil {
			return plumbing.ZeroHash, err
		}
		blobHash, err := repo.Storer.SetEncodedObject(obj)
		if err != nil {
			return plumbing.ZeroHash, err
		}
		mode := filemode.Regular
		if info.Mode()&0o111 != 0 {
			mode = filemode.Executable
		}
		entries = append(entries, object.TreeEntry{
			Name: de.Name(),
			Mode: mode,
			Hash: blobHash,
		})
	}
	if len(entries) == 0 {
		return plumbing.ZeroHash, nil
	}
	sort.Slice(entries, func(i, j int) bool {
		ni := entries[i].Name
		if entries[i].Mode == filemode.Dir {
			ni += "/"
		}
		nj := entries[j].Name
		if entries[j].Mode == filemode.Dir {
			nj += "/"
		}
		return ni < nj
	})
	tree := &object.Tree{Entries: entries}
	obj := repo.Storer.NewEncodedObject()
	if err := tree.Encode(obj); err != nil {
		return plumbing.ZeroHash, err
	}
	return repo.Storer.SetEncodedObject(obj)
}

func cloneEnvMap(src map[string]string) map[string]string {
	dst := make(map[string]string, len(src)+8)
	for k, v := range src {
		dst[k] = v
	}
	return dst
}

func formatFilterBranchDate(t time.Time) string {
	return t.Format(time.RFC3339)
}

func parseFilterBranchDate(raw string) (time.Time, bool) {
	raw = strings.TrimSpace(raw)
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t, true
	}
	if strings.HasPrefix(raw, "@") {
		if sec, err := strconv.ParseInt(strings.TrimPrefix(raw, "@"), 10, 64); err == nil {
			return time.Unix(sec, 0).UTC(), true
		}
	}
	if sec, err := strconv.ParseInt(raw, 10, 64); err == nil {
		return time.Unix(sec, 0).UTC(), true
	}
	return time.Time{}, false
}

func sameHashSlice(a, b []plumbing.Hash) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
