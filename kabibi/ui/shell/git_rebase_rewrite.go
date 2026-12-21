package shell

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
	"mvdan.cc/sh/v3/interp"
)

const (
	kabibiRebaseDirName = "rebase-merge"
	kabibiRebaseMarker  = "kabibi-rewrite"
)

type kabibiRebaseState struct {
	headName   string // "refs/heads/<name>" or "detached HEAD"
	onto       plumbing.Hash
	origHead   plumbing.Hash
	done       []string
	todo       []string
	stoppedSHA plumbing.Hash
	stoppedCmd string
}

type kabibiRebaseOpts struct {
	interactive  bool
	autosquash   bool
	noAutosquash bool
	quiet        bool
	cont         bool
	abort        bool
	skip         bool
	onto         string
	execCmds     []string
	rest         []string
}

func runGitRebase(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) (bool, error) {
	opts, needsRewrite, err := parseKabibiRebaseOpts(invocation.args[1:])
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
		return true, interp.ExitStatus(2)
	}
	gitDir := invocation.gitDir
	if gitDir == "" {
		if resolved, resolveErr := resolveGitDir(invocation.effectiveDir); resolveErr == nil {
			gitDir = resolved
		}
	}
	hasKabibiState := false
	if gitDir != "" {
		if _, statErr := os.Stat(filepath.Join(gitDir, kabibiRebaseDirName, kabibiRebaseMarker)); statErr == nil {
			hasKabibiState = true
		}
	}
	if !needsRewrite && !((opts.cont || opts.abort || opts.skip) && hasKabibiState) {
		return false, nil
	}
	if gitDir == "" {
		fmt.Fprintln(hc.Stderr, "git rebase: not a git repository")
		return true, interp.ExitStatus(128)
	}

	env, err := prepareGitRewriteEnv(ctx, hc, invocation)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
		return true, interp.ExitStatus(1)
	}
	repo, err := openGitRepoForRewrite(invocation)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
		return true, interp.ExitStatus(128)
	}

	if opts.cont || opts.abort || opts.skip {
		st, loadErr := loadKabibiRebaseState(gitDir)
		if loadErr != nil {
			fmt.Fprintf(hc.Stderr, "git rebase: %v\n", loadErr)
			return true, interp.ExitStatus(1)
		}
		if st == nil {
			fmt.Fprintln(hc.Stderr, "git rebase: no rebase in progress")
			return true, interp.ExitStatus(128)
		}
		if opts.abort {
			return true, abortKabibiRebase(ctx, hc, invocation, repo, gitDir, st)
		}
		if opts.skip {
			return true, skipKabibiRebase(ctx, hc, invocation, repo, gitDir, env, st, opts.quiet)
		}
		return true, continueKabibiRebase(ctx, hc, invocation, repo, gitDir, env, st, opts.quiet)
	}

	if _, statErr := os.Stat(filepath.Join(gitDir, kabibiRebaseDirName)); statErr == nil {
		fmt.Fprintln(hc.Stderr, "git rebase: rebase-merge directory already exists; use --continue, --skip, or --abort")
		return true, interp.ExitStatus(128)
	}

	return true, startKabibiRebase(ctx, hc, invocation, repo, gitDir, env, opts)
}

func parseKabibiRebaseOpts(args []string) (kabibiRebaseOpts, bool, error) {
	var opts kabibiRebaseOpts
	needsRewrite := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			opts.rest = append(opts.rest, args[i+1:]...)
			return opts, needsRewrite, nil
		case a == "-i" || a == "--interactive":
			opts.interactive = true
			needsRewrite = true
		case a == "--autosquash":
			opts.autosquash = true
			needsRewrite = true
		case a == "--no-autosquash":
			opts.noAutosquash = true
		case a == "-x" || a == "--exec":
			if i+1 >= len(args) {
				return opts, false, fmt.Errorf("%s requires a command", a)
			}
			i++
			opts.execCmds = append(opts.execCmds, args[i])
			needsRewrite = true
		case strings.HasPrefix(a, "--exec="):
			opts.execCmds = append(opts.execCmds, strings.TrimPrefix(a, "--exec="))
			needsRewrite = true
		case a == "--onto":
			if i+1 >= len(args) {
				return opts, false, fmt.Errorf("--onto requires a revision")
			}
			i++
			opts.onto = args[i]
		case strings.HasPrefix(a, "--onto="):
			opts.onto = strings.TrimPrefix(a, "--onto=")
		case a == "--continue":
			opts.cont = true
		case a == "--abort" || a == "--quit":
			opts.abort = true
		case a == "--skip":
			opts.skip = true
		case a == "-q" || a == "--quiet":
			opts.quiet = true
		case a == "-m" || a == "--merge" || a == "--no-fork-point":
		case strings.HasPrefix(a, "-"):
			if !needsRewrite {
				// Let upstream validate/handle unknown non-interactive flags.
				return opts, false, nil
			}
			return opts, true, fmt.Errorf("unknown option %q", a)
		default:
			opts.rest = append(opts.rest, a)
		}
	}
	return opts, needsRewrite, nil
}

func prepareGitRewriteEnv(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) (map[string]string, error) {
	execSess, _ := execSessionFromContext(ctx)
	fsys, _, err := newHostFS(invocation.effectiveDir)
	if err != nil {
		return nil, err
	}
	env, err := buildGitEnv(execSess, hc, fsys, invocation.config)
	if err != nil {
		return nil, err
	}
	if home := env["HOME"]; home != "" {
		env["HOME"] = fsys.toOSPath(home)
	}
	if invocation.gitDir != "" {
		env["GIT_DIR"] = invocation.gitDir
	}
	if invocation.workTree != "" {
		env["GIT_WORK_TREE"] = invocation.workTree
	}
	return env, nil
}

func openGitRepoForRewrite(invocation gitInvocation) (*git.Repository, error) {
	path := invocation.effectiveDir
	if invocation.gitDir != "" {
		path = invocation.gitDir
	}
	return git.PlainOpenWithOptions(path, &git.PlainOpenOptions{
		DetectDotGit: true,
	})
}

func startKabibiRebase(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	env map[string]string,
	opts kabibiRebaseOpts,
) error {
	if len(opts.rest) > 2 {
		fmt.Fprintln(hc.Stderr, "usage: git rebase [-i] [--autosquash] [-x <cmd>] [--onto <newbase>] [<upstream> [<branch>]]")
		return interp.ExitStatus(2)
	}
	if len(opts.rest) == 2 {
		if err := runGoGitQuiet(ctx, hc, invocation, "checkout", opts.rest[1]); err != nil {
			return err
		}
	}

	upstreamName := ""
	if len(opts.rest) >= 1 {
		upstreamName = opts.rest[0]
	} else {
		headRef, err := repo.Head()
		if err != nil || !headRef.Name().IsBranch() {
			fmt.Fprintln(hc.Stderr, "git rebase: no tracking information for the current branch")
			return interp.ExitStatus(128)
		}
		cfg, err := repo.Config()
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
			return interp.ExitStatus(128)
		}
		branchCfg, ok := cfg.Branches[headRef.Name().Short()]
		if !ok || branchCfg.Merge == "" {
			fmt.Fprintln(hc.Stderr, "git rebase: no tracking information for the current branch")
			return interp.ExitStatus(128)
		}
		upstreamName = branchCfg.Merge.Short()
		if branchCfg.Remote != "" && branchCfg.Remote != "." {
			upstreamName = branchCfg.Remote + "/" + upstreamName
		}
	}

	upstreamHash, err := repo.ResolveRevision(plumbing.Revision(upstreamName))
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: invalid upstream %q: %v\n", upstreamName, err)
		return interp.ExitStatus(128)
	}
	ontoName := upstreamName
	ontoHash := *upstreamHash
	if opts.onto != "" {
		ontoName = opts.onto
		resolved, err := repo.ResolveRevision(plumbing.Revision(opts.onto))
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git rebase: invalid --onto %q: %v\n", opts.onto, err)
			return interp.ExitStatus(128)
		}
		ontoHash = *resolved
	}

	headRef, err := repo.Head()
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
		return interp.ExitStatus(128)
	}
	headName := "detached HEAD"
	if headRef.Name().IsBranch() {
		headName = headRef.Name().String()
	}

	commits, err := collectRebaseCommits(repo, *upstreamHash, headRef.Hash())
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: %v\n", err)
		return interp.ExitStatus(128)
	}

	todo := make([]string, 0, len(commits))
	for _, c := range commits {
		todo = append(todo, fmt.Sprintf("pick %s %s", c.Hash.String(), commitSubject(c.Message)))
	}

	useAutosquash := opts.autosquash
	if !useAutosquash && !opts.noAutosquash && opts.interactive {
		if cfg, cfgErr := repo.Config(); cfgErr == nil {
			raw := cfg.Raw.Section("rebase").Option("autosquash")
			if strings.EqualFold(strings.TrimSpace(raw), "true") {
				useAutosquash = true
			}
		}
	}
	if useAutosquash {
		todo = autosquashTodoLines(todo)
	}
	if len(opts.execCmds) > 0 {
		todo = injectExecTodoLines(todo, opts.execCmds)
	}

	st := &kabibiRebaseState{
		headName: headName,
		onto:     ontoHash,
		origHead: headRef.Hash(),
		todo:     todo,
	}
	if err := saveKabibiRebaseState(gitDir, st); err != nil {
		fmt.Fprintf(hc.Stderr, "git rebase: save state: %v\n", err)
		return interp.ExitStatus(1)
	}

	if opts.interactive {
		editor := resolveGitSequenceEditor(repo, env)
		builtinEditor := openBuiltinEditor(ctx)
		if editor == "" && builtinEditor == nil {
			if !opts.autosquash && len(opts.execCmds) == 0 {
				clearKabibiRebaseState(gitDir)
				fmt.Fprintln(hc.Stderr, "git rebase: interactive rebase requires Kabibi editor, GIT_SEQUENCE_EDITOR, or GIT_EDITOR (or --autosquash / -x)")
				return interp.ExitStatus(1)
			}
		} else {
			todoPath := filepath.Join(gitDir, kabibiRebaseDirName, "git-rebase-todo")
			if editor != "" {
				cmd := editor + " " + joinShellArguments([]string{todoPath})
				code, runErr := runGitSubShell(ctx, invocation.effectiveDir, env, cmd, hc.Stdin, hc.Stdout, hc.Stderr)
				if runErr != nil || code != 0 {
					clearKabibiRebaseState(gitDir)
					fmt.Fprintln(hc.Stderr, "git rebase: sequence editor exited with non-zero status; aborting")
					return interp.ExitStatus(1)
				}
			} else if err := builtinEditor(ctx, todoPath); err != nil {
				clearKabibiRebaseState(gitDir)
				fmt.Fprintf(hc.Stderr, "git rebase: built-in editor failed: %v\n", err)
				return interp.ExitStatus(1)
			}
			edited, err := os.ReadFile(todoPath)
			if err != nil {
				clearKabibiRebaseState(gitDir)
				fmt.Fprintf(hc.Stderr, "git rebase: read edited todo: %v\n", err)
				return interp.ExitStatus(1)
			}
			st.todo = parseTodoLines(string(edited))
			if err := saveKabibiRebaseState(gitDir, st); err != nil {
				fmt.Fprintf(hc.Stderr, "git rebase: save edited todo: %v\n", err)
				return interp.ExitStatus(1)
			}
		}
	}

	if len(st.todo) == 0 {
		clearKabibiRebaseState(gitDir)
		if !opts.quiet {
			fmt.Fprintf(hc.Stdout, "Nothing to rebase onto %s.\n", ontoName)
		}
		return nil
	}

	if err := runGoGitQuiet(ctx, hc, invocation, "checkout", "--detach", ontoHash.String()); err != nil {
		clearKabibiRebaseState(gitDir)
		return err
	}
	return runKabibiRebaseLoop(ctx, hc, invocation, repo, gitDir, env, st, opts.quiet)
}

func collectRebaseCommits(repo *git.Repository, upstream, head plumbing.Hash) ([]*object.Commit, error) {
	upstreamSet := make(map[plumbing.Hash]bool)
	var walkErr error
	iter, err := repo.Log(&git.LogOptions{From: upstream})
	if err == nil {
		_ = iter.ForEach(func(c *object.Commit) error {
			upstreamSet[c.Hash] = true
			return nil
		})
	}
	var commits []*object.Commit
	visited := make(map[plumbing.Hash]bool)
	cur := head
	for cur != plumbing.ZeroHash && !upstreamSet[cur] && !visited[cur] {
		visited[cur] = true
		c, err := repo.CommitObject(cur)
		if err != nil {
			walkErr = err
			break
		}
		if len(c.ParentHashes) <= 1 {
			commits = append(commits, c)
		}
		if len(c.ParentHashes) == 0 {
			break
		}
		cur = c.ParentHashes[0]
	}
	if walkErr != nil {
		return nil, walkErr
	}
	for i, j := 0, len(commits)-1; i < j; i, j = i+1, j-1 {
		commits[i], commits[j] = commits[j], commits[i]
	}
	return commits, nil
}

func autosquashTodoLines(lines []string) []string {
	type entry struct {
		line    string
		action  string
		hash    string
		subject string
	}
	entries := make([]entry, 0, len(lines))
	for _, line := range lines {
		action, rest := splitTodoLine(line)
		hash, subj := splitHashAndSubject(rest)
		entries = append(entries, entry{line: line, action: action, hash: hash, subject: subj})
	}

	result := make([]entry, 0, len(entries))
	for _, e := range entries {
		kind := ""
		target := ""
		switch {
		case strings.HasPrefix(e.subject, "fixup! "):
			kind = "fixup"
			target = strings.TrimSpace(strings.TrimPrefix(e.subject, "fixup! "))
		case strings.HasPrefix(e.subject, "squash! "):
			kind = "squash"
			target = strings.TrimSpace(strings.TrimPrefix(e.subject, "squash! "))
		}
		if kind == "" || target == "" {
			result = append(result, e)
			continue
		}
		insertIdx := -1
		for i, cand := range result {
			if cand.action == "exec" || cand.action == "drop" {
				continue
			}
			if cand.subject == target ||
				strings.HasPrefix(cand.subject, target) ||
				(len(target) >= 4 && strings.HasPrefix(cand.hash, target)) {
				insertIdx = i + 1
				// Place after any existing fixup/squash already attached to this target.
				for insertIdx < len(result) && (result[insertIdx].action == "fixup" || result[insertIdx].action == "squash") {
					insertIdx++
				}
				break
			}
		}
		if insertIdx < 0 {
			result = append(result, e)
			continue
		}
		rewritten := entry{
			line:    fmt.Sprintf("%s %s %s", kind, e.hash, e.subject),
			action:  kind,
			hash:    e.hash,
			subject: e.subject,
		}
		result = append(result, entry{})
		copy(result[insertIdx+1:], result[insertIdx:])
		result[insertIdx] = rewritten
	}

	out := make([]string, len(result))
	for i, e := range result {
		out[i] = e.line
	}
	return out
}

func injectExecTodoLines(lines []string, execCmds []string) []string {
	out := make([]string, 0, len(lines)*(len(execCmds)+1))
	for _, line := range lines {
		out = append(out, line)
		action, _ := splitTodoLine(line)
		switch action {
		case "pick", "p", "reword", "r", "edit", "e", "squash", "s", "fixup", "f":
			for _, cmd := range execCmds {
				out = append(out, "exec "+cmd)
			}
		}
	}
	return out
}

func runKabibiRebaseLoop(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	env map[string]string,
	st *kabibiRebaseState,
	quiet bool,
) error {
	for len(st.todo) > 0 {
		if err := ctx.Err(); err != nil {
			return err
		}
		line := st.todo[0]
		st.todo = st.todo[1:]
		st.done = append(st.done, line)
		action, rest := splitTodoLine(line)

		switch action {
		case "drop", "d":
			if err := saveKabibiRebaseState(gitDir, st); err != nil {
				return err
			}
			continue

		case "exec", "x":
			st.stoppedCmd = "exec"
			st.stoppedSHA = plumbing.ZeroHash
			if err := saveKabibiRebaseState(gitDir, st); err != nil {
				return err
			}
			if !quiet {
				fmt.Fprintf(hc.Stderr, "Executing: %s\n", rest)
			}
			code, runErr := runGitSubShell(ctx, invocation.effectiveDir, env, rest, hc.Stdin, hc.Stdout, hc.Stderr)
			if runErr != nil {
				return runErr
			}
			if code != 0 {
				fmt.Fprintf(hc.Stderr, "warning: execution failed: %s\nYou can fix the problem, and then run\n\tgit rebase --continue\n", rest)
				return interp.ExitStatus(uint8(code))
			}
			st.stoppedCmd = ""
			continue

		case "pick", "p", "reword", "r", "edit", "e", "squash", "s", "fixup", "f":
			hashStr, _ := splitHashAndSubject(rest)
			hash, err := repo.ResolveRevision(plumbing.Revision(hashStr))
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git rebase: invalid commit %q: %v\n", hashStr, err)
				return interp.ExitStatus(1)
			}
			c, err := repo.CommitObject(*hash)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git rebase: load commit %s: %v\n", hashStr, err)
				return interp.ExitStatus(1)
			}
			st.stoppedSHA = *hash
			st.stoppedCmd = normalizeTodoAction(action)
			if err := saveKabibiRebaseState(gitDir, st); err != nil {
				return err
			}

			if err := runGoGitWithHC(ctx, hc, invocation, "cherry-pick", "--no-commit", hash.String()); err != nil {
				fmt.Fprintf(hc.Stderr, "error: could not apply %s... %s\nhint: Resolve conflicts, stage them, then run \"git rebase --continue\".\n", shortHash(c.Hash), commitSubject(c.Message))
				return err
			}

			if st.stoppedCmd == "squash" || st.stoppedCmd == "fixup" {
				if err := applySquashOrFixup(ctx, hc, invocation, repo, gitDir, env, st, c, st.stoppedCmd == "squash"); err != nil {
					return err
				}
				st.stoppedCmd = ""
				st.stoppedSHA = plumbing.ZeroHash
				continue
			}

			msg := c.Message
			if st.stoppedCmd == "reword" {
				editor := resolveGitEditor(repo, env)
				if editor != "" || openBuiltinEditor(ctx) != nil {
					edited, editErr := editCommitMessage(ctx, hc, invocation.effectiveDir, env, gitDir, editor, msg)
					if editErr != nil {
						fmt.Fprintf(hc.Stderr, "git rebase: reword failed: %v\n", editErr)
						return interp.ExitStatus(1)
					}
					msg = edited
				}
			}
			if err := commitWithAuthor(ctx, hc, invocation, msg, c.Author); err != nil {
				return err
			}
			if st.stoppedCmd == "edit" {
				if err := saveKabibiRebaseState(gitDir, st); err != nil {
					return err
				}
				fmt.Fprintf(hc.Stdout, "Stopped at %s... %s\nYou can amend the commit now, then run \"git rebase --continue\".\n", shortHash(c.Hash), commitSubject(c.Message))
				return nil
			}
			st.stoppedCmd = ""
			st.stoppedSHA = plumbing.ZeroHash

		default:
			fmt.Fprintf(hc.Stderr, "git rebase: unknown todo command %q\n", action)
			return interp.ExitStatus(1)
		}
	}

	return finishKabibiRebase(ctx, hc, invocation, repo, gitDir, st, quiet)
}

func applySquashOrFixup(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	env map[string]string,
	st *kabibiRebaseState,
	c *object.Commit,
	combineMsg bool,
) error {
	headRef, err := repo.Head()
	if err != nil {
		return err
	}
	headCommit, err := repo.CommitObject(headRef.Hash())
	if err != nil {
		return err
	}
	msg := headCommit.Message
	if combineMsg {
		msg = strings.TrimRight(msg, "\n") + "\n\n" + strings.TrimRight(c.Message, "\n") + "\n"
		if editor := resolveGitEditor(repo, env); editor != "" || openBuiltinEditor(ctx) != nil {
			if edited, editErr := editCommitMessage(ctx, hc, invocation.effectiveDir, env, gitDir, editor, msg); editErr == nil {
				msg = edited
			}
		}
	}
	return runGoGitQuiet(ctx, hc, invocation, "commit", "--amend", "-m", msg)
}

func continueKabibiRebase(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	env map[string]string,
	st *kabibiRebaseState,
	quiet bool,
) error {
	if st.stoppedCmd != "exec" && st.stoppedCmd != "edit" && st.stoppedSHA != plumbing.ZeroHash {
		c, err := repo.CommitObject(st.stoppedSHA)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git rebase: load stopped commit: %v\n", err)
			return interp.ExitStatus(1)
		}
		if st.stoppedCmd == "squash" || st.stoppedCmd == "fixup" {
			if err := applySquashOrFixup(ctx, hc, invocation, repo, gitDir, env, st, c, st.stoppedCmd == "squash"); err != nil {
				return err
			}
		} else {
			if err := commitWithAuthor(ctx, hc, invocation, c.Message, c.Author); err != nil {
				return err
			}
		}
	}
	st.stoppedCmd = ""
	st.stoppedSHA = plumbing.ZeroHash
	if err := saveKabibiRebaseState(gitDir, st); err != nil {
		return err
	}
	return runKabibiRebaseLoop(ctx, hc, invocation, repo, gitDir, env, st, quiet)
}

func skipKabibiRebase(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	env map[string]string,
	st *kabibiRebaseState,
	quiet bool,
) error {
	if err := runGoGitQuiet(ctx, hc, invocation, "reset", "--hard", "HEAD"); err != nil {
		return err
	}
	st.stoppedCmd = ""
	st.stoppedSHA = plumbing.ZeroHash
	if err := saveKabibiRebaseState(gitDir, st); err != nil {
		return err
	}
	return runKabibiRebaseLoop(ctx, hc, invocation, repo, gitDir, env, st, quiet)
}

func abortKabibiRebase(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	st *kabibiRebaseState,
) error {
	if strings.HasPrefix(st.headName, "refs/heads/") {
		branch := strings.TrimPrefix(st.headName, "refs/heads/")
		if err := repo.Storer.SetReference(plumbing.NewHashReference(plumbing.ReferenceName(st.headName), st.origHead)); err != nil {
			return err
		}
		if err := runGoGitQuiet(ctx, hc, invocation, "checkout", "-f", branch); err != nil {
			return err
		}
	} else {
		if err := runGoGitQuiet(ctx, hc, invocation, "checkout", "-f", "--detach", st.origHead.String()); err != nil {
			return err
		}
	}
	clearKabibiRebaseState(gitDir)
	return nil
}

func finishKabibiRebase(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	repo *git.Repository,
	gitDir string,
	st *kabibiRebaseState,
	quiet bool,
) error {
	headRef, err := repo.Head()
	if err != nil {
		return err
	}
	if strings.HasPrefix(st.headName, "refs/heads/") {
		branch := strings.TrimPrefix(st.headName, "refs/heads/")
		if err := repo.Storer.SetReference(plumbing.NewHashReference(plumbing.ReferenceName(st.headName), headRef.Hash())); err != nil {
			return err
		}
		if err := runGoGitQuiet(ctx, hc, invocation, "checkout", branch); err != nil {
			return err
		}
	}
	clearKabibiRebaseState(gitDir)
	if !quiet {
		fmt.Fprintf(hc.Stdout, "Successfully rebased and updated %s.\n", st.headName)
	}
	return nil
}

func commitWithAuthor(
	ctx context.Context,
	hc interp.HandlerContext,
	invocation gitInvocation,
	msg string,
	author object.Signature,
) error {
	authorStr := fmt.Sprintf("%s <%s>", author.Name, author.Email)
	return runGoGitQuiet(ctx, hc, invocation, "commit", "--allow-empty", "--author", authorStr, "-m", msg)
}

func runGoGitQuiet(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation, args ...string) error {
	sub := invocation
	sub.args = args
	subHC := hc
	subHC.Stdout = io.Discard
	var stderr bytes.Buffer
	subHC.Stderr = &stderr
	if err := runGoGit(ctx, subHC, sub); err != nil {
		if stderr.Len() > 0 {
			_, _ = hc.Stderr.Write(stderr.Bytes())
		}
		return err
	}
	return nil
}

func runGoGitWithHC(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation, args ...string) error {
	sub := invocation
	sub.args = args
	return runGoGit(ctx, hc, sub)
}

func resolveGitSequenceEditor(repo *git.Repository, env map[string]string) string {
	if v := strings.TrimSpace(env["GIT_SEQUENCE_EDITOR"]); v != "" {
		return v
	}
	if cfg, err := repo.Config(); err == nil {
		if v := strings.TrimSpace(cfg.Raw.Section("core").Option("sequenceEditor")); v != "" {
			return v
		}
	}
	return resolveGitEditor(repo, env)
}

func resolveGitEditor(repo *git.Repository, env map[string]string) string {
	if v := strings.TrimSpace(env["GIT_EDITOR"]); v != "" {
		return v
	}
	if cfg, err := repo.Config(); err == nil {
		if v := strings.TrimSpace(cfg.Raw.Section("core").Option("editor")); v != "" {
			return v
		}
	}
	if v := strings.TrimSpace(env["VISUAL"]); v != "" {
		return v
	}
	return strings.TrimSpace(env["EDITOR"])
}

func openBuiltinEditor(ctx context.Context) func(context.Context, string) error {
	if st, ok := directPromptFromContext(ctx); ok && st.hooks != nil && st.hooks.OpenEditor != nil {
		return st.hooks.OpenEditor
	}
	return nil
}

func editCommitMessage(
	ctx context.Context,
	hc interp.HandlerContext,
	dir string,
	env map[string]string,
	gitDir string,
	editor string,
	initial string,
) (string, error) {
	msgPath := filepath.Join(gitDir, kabibiRebaseDirName, "COMMIT_EDITMSG")
	if err := os.WriteFile(msgPath, []byte(initial), 0o600); err != nil {
		return "", err
	}
	if editor != "" {
		cmd := editor + " " + joinShellArguments([]string{msgPath})
		code, err := runGitSubShell(ctx, dir, env, cmd, hc.Stdin, hc.Stdout, hc.Stderr)
		if err != nil {
			return "", err
		}
		if code != 0 {
			return "", fmt.Errorf("editor exited with status %d", code)
		}
	} else if builtin := openBuiltinEditor(ctx); builtin != nil {
		if err := builtin(ctx, msgPath); err != nil {
			return "", err
		}
	}
	data, err := os.ReadFile(msgPath)
	if err != nil {
		return "", err
	}
	return string(data), nil
}

func saveKabibiRebaseState(gitDir string, st *kabibiRebaseState) error {
	dir := filepath.Join(gitDir, kabibiRebaseDirName)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	joinLines := func(ls []string) string {
		if len(ls) == 0 {
			return ""
		}
		return strings.Join(ls, "\n") + "\n"
	}
	files := map[string]string{
		kabibiRebaseMarker: "1\n",
		"head-name":        st.headName + "\n",
		"onto":             st.onto.String() + "\n",
		"orig-head":        st.origHead.String() + "\n",
		"done":             joinLines(st.done),
		"git-rebase-todo":  joinLines(st.todo),
		"interactive":      "",
		"msgnum":           strconv.Itoa(len(st.done)) + "\n",
		"end":              strconv.Itoa(len(st.done)+len(st.todo)) + "\n",
		"stopped-cmd":      st.stoppedCmd,
	}
	if st.stoppedSHA != plumbing.ZeroHash {
		files["stopped-sha"] = st.stoppedSHA.String() + "\n"
	} else {
		_ = os.Remove(filepath.Join(dir, "stopped-sha"))
	}
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
			return err
		}
	}
	return nil
}

func loadKabibiRebaseState(gitDir string) (*kabibiRebaseState, error) {
	dir := filepath.Join(gitDir, kabibiRebaseDirName)
	read := func(name string) string {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return ""
		}
		return string(b)
	}
	headName := strings.TrimSpace(read("head-name"))
	if headName == "" {
		return nil, errors.New("corrupt rebase-merge state: missing head-name")
	}
	return &kabibiRebaseState{
		headName:   headName,
		onto:       plumbing.NewHash(strings.TrimSpace(read("onto"))),
		origHead:   plumbing.NewHash(strings.TrimSpace(read("orig-head"))),
		done:       parseTodoLines(read("done")),
		todo:       parseTodoLines(read("git-rebase-todo")),
		stoppedSHA: plumbing.NewHash(strings.TrimSpace(read("stopped-sha"))),
		stoppedCmd: strings.TrimSpace(read("stopped-cmd")),
	}, nil
}

func clearKabibiRebaseState(gitDir string) {
	_ = os.RemoveAll(filepath.Join(gitDir, kabibiRebaseDirName))
}

func parseTodoLines(content string) []string {
	var out []string
	for _, line := range strings.Split(content, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		out = append(out, trimmed)
	}
	return out
}

func splitTodoLine(line string) (string, string) {
	trimmed := strings.TrimSpace(line)
	idx := strings.IndexAny(trimmed, " \t")
	if idx < 0 {
		return trimmed, ""
	}
	return trimmed[:idx], strings.TrimSpace(trimmed[idx+1:])
}

func splitHashAndSubject(rest string) (string, string) {
	idx := strings.IndexAny(rest, " \t")
	if idx < 0 {
		return rest, ""
	}
	return rest[:idx], strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(rest[idx+1:]), "#"))
}

func normalizeTodoAction(action string) string {
	switch action {
	case "p", "pick":
		return "pick"
	case "r", "reword":
		return "reword"
	case "e", "edit":
		return "edit"
	case "s", "squash":
		return "squash"
	case "f", "fixup":
		return "fixup"
	case "d", "drop":
		return "drop"
	case "x", "exec":
		return "exec"
	default:
		return action
	}
}

func commitSubject(msg string) string {
	line, _, _ := strings.Cut(strings.TrimSpace(msg), "\n")
	return strings.TrimSpace(line)
}

func shortHash(h plumbing.Hash) string {
	s := h.String()
	if len(s) > 7 {
		return s[:7]
	}
	return s
}
