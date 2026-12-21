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
	envFilter          string
	msgFilter          string
	treeFilter         string
	indexFilter        string
	parentFilter       string
	commitFilter       string
	subdirectoryFilter string
	tagNameFilter      string
	original           string
	tempDir            string
	pruneEmpty         bool
	force              bool
	all                bool
	revs               []string
}

func runGitFilterBranch(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) error {
	opts, err := parseFilterBranchOpts(invocation.args[1:])
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
		return interp.ExitStatus(2)
	}
	if opts.envFilter == "" &&
		opts.msgFilter == "" &&
		opts.treeFilter == "" &&
		opts.indexFilter == "" &&
		opts.parentFilter == "" &&
		opts.commitFilter == "" &&
		opts.subdirectoryFilter == "" &&
		opts.tagNameFilter == "" &&
		!opts.pruneEmpty {
		fmt.Fprintln(hc.Stderr, "usage: git filter-branch [-f] [-d <dir>] [--original <ns>] [--env-filter <cmd>] [--msg-filter <cmd>] [--tree-filter <cmd>] [--index-filter <cmd>] [--parent-filter <cmd>] [--commit-filter <cmd>] [--subdirectory-filter <dir>] [--tag-name-filter <cmd>] [--prune-empty] [--all | <rev>...]")
		return interp.ExitStatus(2)
	}
	if opts.original == "" {
		opts.original = "refs/original"
	}
	if opts.subdirectoryFilter != "" {
		opts.pruneEmpty = true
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

	// Save and restore .git/index around --index-filter since adrianliechti/go-git
	// does not honor GIT_INDEX_FILE.
	if opts.indexFilter != "" {
		gitDir := invocation.gitDir
		if gitDir == "" {
			gitDir, err = resolveGitDir(invocation.effectiveDir)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: %v\n", err)
				return interp.ExitStatus(128)
			}
		}
		indexPath := filepath.Join(gitDir, "index")
		origIndex, readErr := os.ReadFile(indexPath)
		hadIndex := readErr == nil
		if readErr != nil && !os.IsNotExist(readErr) {
			fmt.Fprintf(hc.Stderr, "git filter-branch: backup index: %v\n", readErr)
			return interp.ExitStatus(1)
		}
		defer func() {
			if hadIndex {
				_ = os.WriteFile(indexPath, origIndex, 0o644)
			} else {
				_ = os.Remove(indexPath)
			}
		}()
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
		backupName := filterBranchBackupRef(opts.original, ref.Name())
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

	emptyTree, err := getOrCreateEmptyTree(repo)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git filter-branch: empty tree: %v\n", err)
		return interp.ExitStatus(1)
	}
	subdir := strings.Trim(filepath.ToSlash(opts.subdirectoryFilter), "/")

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
			commitEnv["GIT_AUTHOR_NAME"] = author.Name
			commitEnv["GIT_AUTHOR_EMAIL"] = author.Email
			commitEnv["GIT_AUTHOR_DATE"] = formatFilterBranchDate(author.When)
			commitEnv["GIT_COMMITTER_NAME"] = committer.Name
			commitEnv["GIT_COMMITTER_EMAIL"] = committer.Email
			commitEnv["GIT_COMMITTER_DATE"] = formatFilterBranchDate(committer.When)
		}

		if subdir != "" {
			tree, err := repo.TreeObject(treeHash)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: load tree %s: %v\n", shortHash(treeHash), err)
				return interp.ExitStatus(1)
			}
			if sub, err := tree.Tree(subdir); err == nil {
				treeHash = sub.Hash
			} else {
				treeHash = emptyTree
			}
		}

		if opts.indexFilter != "" {
			newTree, err := runIndexFilter(ctx, hc, invocation, treeHash, commitEnv, opts.indexFilter)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: index-filter failed on %s: %v\n", shortHash(c.Hash), err)
				return interp.ExitStatus(1)
			}
			treeHash = newTree
		}

		if opts.treeFilter != "" {
			newTree, err := runTreeFilter(ctx, repo, treeHash, opts.tempDir, commitEnv, opts.treeFilter, hc.Stdout, hc.Stderr)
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

		if opts.parentFilter != "" {
			rewrittenParents, err := runParentFilter(ctx, invocation.effectiveDir, commitEnv, opts.parentFilter, newParents, hc.Stderr)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: parent-filter failed on %s: %v\n", shortHash(c.Hash), err)
				return interp.ExitStatus(1)
			}
			newParents = rewrittenParents
		}

		if opts.commitFilter != "" {
			emitted, err := runCommitFilter(ctx, invocation.effectiveDir, commitEnv, opts.commitFilter, treeHash, newParents, message, emptyTree, hc.Stderr)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git filter-branch: commit-filter failed on %s: %v\n", shortHash(c.Hash), err)
				return interp.ExitStatus(1)
			}
			if len(emitted) == 0 {
				commitMap[c.Hash] = plumbing.ZeroHash
			} else {
				commitMap[c.Hash] = emitted[0]
			}
			continue
		}

		if opts.pruneEmpty {
			if len(newParents) == 1 {
				if parentCommit, pErr := repo.CommitObject(newParents[0]); pErr == nil && parentCommit.TreeHash == treeHash {
					commitMap[c.Hash] = newParents[0]
					continue
				}
			} else if len(newParents) == 0 && treeHash == emptyTree {
				commitMap[c.Hash] = plumbing.ZeroHash
				continue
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
		if ref.Name().IsTag() && opts.tagNameFilter != "" {
			continue
		}
		oldHash := ref.Hash()
		if ref.Name().IsTag() {
			if tagObj, err := repo.TagObject(oldHash); err == nil {
				newTarget, ok := commitMap[tagObj.Target]
				if !ok || newTarget == plumbing.ZeroHash || newTarget == tagObj.Target {
					continue
				}
				backupName := filterBranchBackupRef(opts.original, ref.Name())
				if err := repo.Storer.SetReference(plumbing.NewHashReference(backupName, oldHash)); err != nil {
					fmt.Fprintf(hc.Stderr, "git filter-branch: backup %s: %v\n", backupName, err)
					return interp.ExitStatus(1)
				}
				newTagHash, err := rewriteAnnotatedTag(repo, tagObj, tagObj.Name, newTarget)
				if err != nil {
					fmt.Fprintf(hc.Stderr, "git filter-branch: rewrite tag %s: %v\n", ref.Name(), err)
					return interp.ExitStatus(1)
				}
				if err := repo.Storer.SetReference(plumbing.NewHashReference(ref.Name(), newTagHash)); err != nil {
					fmt.Fprintf(hc.Stderr, "git filter-branch: update %s: %v\n", ref.Name(), err)
					return interp.ExitStatus(1)
				}
				fmt.Fprintf(hc.Stdout, "Ref '%s' was rewritten\n", ref.Name())
				rewritten++
				continue
			}
		}
		newHash, ok := commitMap[oldHash]
		if !ok || newHash == plumbing.ZeroHash || newHash == oldHash {
			continue
		}
		backupName := filterBranchBackupRef(opts.original, ref.Name())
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

	if opts.tagNameFilter != "" {
		tagRewritten, err := applyTagNameFilter(ctx, repo, invocation.effectiveDir, env, opts, commitMap, hc.Stdout, hc.Stderr)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git filter-branch: tag-name-filter: %v\n", err)
			return interp.ExitStatus(1)
		}
		rewritten += tagRewritten
	}

	if rewritten == 0 {
		fmt.Fprintln(hc.Stdout, "WARNING: Ref was unchanged")
	}
	return nil
}

func filterBranchBackupRef(original string, refName plumbing.ReferenceName) plumbing.ReferenceName {
	if refName == plumbing.HEAD {
		return plumbing.ReferenceName(original + "/HEAD")
	}
	return plumbing.ReferenceName(original + "/" + refName.String())
}

func parseFilterBranchOpts(args []string) (filterBranchOpts, error) {
	var opts filterBranchOpts
	for i := 0; i < len(args); i++ {
		a := args[i]
		takeVal := func(name string) (string, error) {
			if i+1 >= len(args) {
				return "", fmt.Errorf("%s requires a value", name)
			}
			i++
			return args[i], nil
		}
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
		case a == "-d":
			v, err := takeVal("-d")
			if err != nil {
				return opts, err
			}
			opts.tempDir = v
		case strings.HasPrefix(a, "-d="):
			opts.tempDir = strings.TrimPrefix(a, "-d=")
		case a == "--original":
			v, err := takeVal("--original")
			if err != nil {
				return opts, err
			}
			opts.original = strings.TrimRight(v, "/")
		case strings.HasPrefix(a, "--original="):
			opts.original = strings.TrimRight(strings.TrimPrefix(a, "--original="), "/")
		case a == "--env-filter":
			v, err := takeVal("--env-filter")
			if err != nil {
				return opts, err
			}
			opts.envFilter = v
		case strings.HasPrefix(a, "--env-filter="):
			opts.envFilter = strings.TrimPrefix(a, "--env-filter=")
		case a == "--msg-filter":
			v, err := takeVal("--msg-filter")
			if err != nil {
				return opts, err
			}
			opts.msgFilter = v
		case strings.HasPrefix(a, "--msg-filter="):
			opts.msgFilter = strings.TrimPrefix(a, "--msg-filter=")
		case a == "--tree-filter":
			v, err := takeVal("--tree-filter")
			if err != nil {
				return opts, err
			}
			opts.treeFilter = v
		case strings.HasPrefix(a, "--tree-filter="):
			opts.treeFilter = strings.TrimPrefix(a, "--tree-filter=")
		case a == "--index-filter":
			v, err := takeVal("--index-filter")
			if err != nil {
				return opts, err
			}
			opts.indexFilter = v
		case strings.HasPrefix(a, "--index-filter="):
			opts.indexFilter = strings.TrimPrefix(a, "--index-filter=")
		case a == "--parent-filter":
			v, err := takeVal("--parent-filter")
			if err != nil {
				return opts, err
			}
			opts.parentFilter = v
		case strings.HasPrefix(a, "--parent-filter="):
			opts.parentFilter = strings.TrimPrefix(a, "--parent-filter=")
		case a == "--commit-filter":
			v, err := takeVal("--commit-filter")
			if err != nil {
				return opts, err
			}
			opts.commitFilter = v
		case strings.HasPrefix(a, "--commit-filter="):
			opts.commitFilter = strings.TrimPrefix(a, "--commit-filter=")
		case a == "--subdirectory-filter":
			v, err := takeVal("--subdirectory-filter")
			if err != nil {
				return opts, err
			}
			opts.subdirectoryFilter = v
		case strings.HasPrefix(a, "--subdirectory-filter="):
			opts.subdirectoryFilter = strings.TrimPrefix(a, "--subdirectory-filter=")
		case a == "--tag-name-filter":
			v, err := takeVal("--tag-name-filter")
			if err != nil {
				return opts, err
			}
			opts.tagNameFilter = v
		case strings.HasPrefix(a, "--tag-name-filter="):
			opts.tagNameFilter = strings.TrimPrefix(a, "--tag-name-filter=")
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
		if rev == "--all" {
			opts.all = true
			return resolveFilterBranchTargets(repo, opts)
		}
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
		h := ref.Hash()
		if ref.Name().IsTag() {
			if tagObj, err := repo.TagObject(h); err == nil {
				h = tagObj.Target
			}
		}
		stack = append(stack, h)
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

func getOrCreateEmptyTree(repo *git.Repository) (plumbing.Hash, error) {
	empty := &object.Tree{}
	obj := repo.Storer.NewEncodedObject()
	if err := empty.Encode(obj); err != nil {
		return plumbing.ZeroHash, err
	}
	return repo.Storer.SetEncodedObject(obj)
}

func runIndexFilter(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	treeHash plumbing.Hash,
	env map[string]string,
	cmd string,
) (plumbing.Hash, error) {
	if err := runGoGitQuiet(ctx, hc, invocation, "read-tree", treeHash.String()); err != nil {
		return plumbing.ZeroHash, fmt.Errorf("read-tree %s: %w", shortHash(treeHash), err)
	}
	code, err := runGitSubShell(ctx, invocation.effectiveDir, env, cmd, nil, hc.Stdout, hc.Stderr)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	if code != 0 {
		return plumbing.ZeroHash, fmt.Errorf("exit status %d", code)
	}
	var out bytes.Buffer
	sub := invocation
	sub.args = []string{"write-tree"}
	subHC := hc
	subHC.Stdout = &out
	if err := runGoGit(ctx, subHC, sub); err != nil {
		return plumbing.ZeroHash, fmt.Errorf("write-tree: %w", err)
	}
	h := plumbing.NewHash(strings.TrimSpace(out.String()))
	if h == plumbing.ZeroHash {
		return plumbing.ZeroHash, fmt.Errorf("write-tree produced invalid hash %q", out.String())
	}
	return h, nil
}

func runParentFilter(
	ctx context.Context,
	dir string,
	env map[string]string,
	cmd string,
	parents []plumbing.Hash,
	stderr io.Writer,
) ([]plumbing.Hash, error) {
	var in strings.Builder
	for i, p := range parents {
		if i > 0 {
			in.WriteByte(' ')
		}
		in.WriteString("-p ")
		in.WriteString(p.String())
	}
	var out bytes.Buffer
	code, err := runGitSubShell(ctx, dir, env, cmd, strings.NewReader(in.String()), &out, stderr)
	if err != nil {
		return nil, err
	}
	if code != 0 {
		return nil, fmt.Errorf("exit status %d", code)
	}
	fields := strings.Fields(out.String())
	var result []plumbing.Hash
	seen := make(map[plumbing.Hash]bool, len(fields))
	for i := 0; i < len(fields); i++ {
		if fields[i] == "-p" {
			if i+1 >= len(fields) {
				return nil, fmt.Errorf("dangling -p in parent-filter output")
			}
			i++
			h := plumbing.NewHash(fields[i])
			if h == plumbing.ZeroHash {
				return nil, fmt.Errorf("invalid parent hash %q", fields[i])
			}
			if !seen[h] {
				seen[h] = true
				result = append(result, h)
			}
			continue
		}
		h := plumbing.NewHash(fields[i])
		if h == plumbing.ZeroHash {
			return nil, fmt.Errorf("unexpected token %q in parent-filter output", fields[i])
		}
		if !seen[h] {
			seen[h] = true
			result = append(result, h)
		}
	}
	return result, nil
}

func runCommitFilter(
	ctx context.Context,
	dir string,
	env map[string]string,
	cmd string,
	treeHash plumbing.Hash,
	parents []plumbing.Hash,
	message string,
	emptyTree plumbing.Hash,
	stderr io.Writer,
) ([]plumbing.Hash, error) {
	args := make([]string, 0, 1+len(parents)*2)
	args = append(args, treeHash.String())
	for _, p := range parents {
		args = append(args, "-p", p.String())
	}
	script := `skip_commit() {
	shift
	while [ $# -gt 0 ]; do
		case "$1" in
		-p)
			shift
			;;
		*)
			printf '%s\n' "$1"
			shift
			;;
		esac
	done
}
git_commit_non_empty_tree() {
	if [ "$1" = "` + emptyTree.String() + `" ] && [ $# -eq 1 ]; then
		return 0
	fi
	if [ $# -eq 3 ]; then
		case "$2" in
		-p)
			_fb_pt=$(git rev-parse "$3^{tree}" 2>/dev/null)
			if [ "$_fb_pt" = "$1" ]; then
				printf '%s\n' "$3"
				return 0
			fi
			;;
		esac
	fi
	git commit-tree "$@"
}
set -- ` + joinShellArguments(args) + "\n" + cmd + "\n"

	var out bytes.Buffer
	code, err := runGitSubShell(ctx, dir, env, script, strings.NewReader(message), &out, stderr)
	if err != nil {
		return nil, err
	}
	if code != 0 {
		return nil, fmt.Errorf("exit status %d", code)
	}
	var emitted []plumbing.Hash
	for _, line := range strings.Split(out.String(), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		h := plumbing.NewHash(trimmed)
		if h == plumbing.ZeroHash {
			return nil, fmt.Errorf("invalid commit hash %q", trimmed)
		}
		emitted = append(emitted, h)
	}
	return emitted, nil
}

func rewriteAnnotatedTag(repo *git.Repository, orig *object.Tag, newName string, newTarget plumbing.Hash) (plumbing.Hash, error) {
	updated := &object.Tag{
		Name:       newName,
		Tagger:     orig.Tagger,
		Message:    orig.Message,
		TargetType: orig.TargetType,
		Target:     newTarget,
	}
	obj := repo.Storer.NewEncodedObject()
	if err := updated.Encode(obj); err != nil {
		return plumbing.ZeroHash, err
	}
	return repo.Storer.SetEncodedObject(obj)
}

func applyTagNameFilter(
	ctx context.Context,
	repo *git.Repository,
	dir string,
	env map[string]string,
	opts filterBranchOpts,
	commitMap map[plumbing.Hash]plumbing.Hash,
	stdout, stderr io.Writer,
) (int, error) {
	iter, err := repo.Tags()
	if err != nil {
		return 0, err
	}
	var tagRefs []*plumbing.Reference
	_ = iter.ForEach(func(r *plumbing.Reference) error {
		if r.Type() == plumbing.HashReference {
			tagRefs = append(tagRefs, r)
		}
		return nil
	})
	sort.Slice(tagRefs, func(i, j int) bool { return tagRefs[i].Name() < tagRefs[j].Name() })

	rewritten := 0
	for _, ref := range tagRefs {
		oldName := ref.Name().Short()
		oldHash := ref.Hash()

		var targetCommit plumbing.Hash
		var tagObj *object.Tag
		if t, err := repo.TagObject(oldHash); err == nil {
			tagObj = t
			targetCommit = t.Target
		} else {
			targetCommit = oldHash
		}
		newTarget, ok := commitMap[targetCommit]
		if !ok || newTarget == plumbing.ZeroHash {
			continue
		}

		var out bytes.Buffer
		code, err := runGitSubShell(ctx, dir, env, opts.tagNameFilter, strings.NewReader(oldName), &out, stderr)
		if err != nil {
			return rewritten, err
		}
		if code != 0 {
			return rewritten, fmt.Errorf("exit status %d on tag %s", code, oldName)
		}
		newName := strings.TrimRight(out.String(), "\r\n")
		if newName == "" || (newName == oldName && newTarget == targetCommit) {
			continue
		}

		newRefName := plumbing.NewTagReferenceName(newName)
		newHash := newTarget
		if tagObj != nil {
			newHash, err = rewriteAnnotatedTag(repo, tagObj, newName, newTarget)
			if err != nil {
				return rewritten, err
			}
		}
		backupName := filterBranchBackupRef(opts.original, ref.Name())
		if _, bErr := repo.Reference(backupName, false); bErr != nil || opts.force {
			if err := repo.Storer.SetReference(plumbing.NewHashReference(backupName, oldHash)); err != nil {
				return rewritten, err
			}
		}
		if err := repo.Storer.SetReference(plumbing.NewHashReference(newRefName, newHash)); err != nil {
			return rewritten, err
		}
		fmt.Fprintf(stdout, "Ref '%s' was rewritten to '%s'\n", ref.Name(), newRefName)
		rewritten++
	}
	return rewritten, nil
}

func runTreeFilter(
	ctx context.Context,
	repo *git.Repository,
	treeHash plumbing.Hash,
	tempDir string,
	env map[string]string,
	cmd string,
	stdout, stderr io.Writer,
) (plumbing.Hash, error) {
	if tempDir != "" {
		if err := os.MkdirAll(tempDir, 0o755); err != nil {
			return plumbing.ZeroHash, err
		}
	}
	tmpDir, err := os.MkdirTemp(tempDir, "kabibi-filter-branch-*")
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
		return getOrCreateEmptyTree(repo)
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
		if f.Mode == filemode.Symlink {
			_ = os.Remove(dst)
			return os.Symlink(string(data), dst)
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
		if de.Type()&os.ModeSymlink != 0 {
			target, err := os.Readlink(full)
			if err != nil {
				return plumbing.ZeroHash, err
			}
			blobHash, err := storeBlob(repo, []byte(target))
			if err != nil {
				return plumbing.ZeroHash, err
			}
			entries = append(entries, object.TreeEntry{
				Name: de.Name(),
				Mode: filemode.Symlink,
				Hash: blobHash,
			})
			continue
		}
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
		blobHash, err := storeBlob(repo, data)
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

func storeBlob(repo *git.Repository, data []byte) (plumbing.Hash, error) {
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
