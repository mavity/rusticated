package shell

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/config"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/platform"
	"mvdan.cc/sh/v3/interp"
)

func runGitHubRESTRemoteBuiltin(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) (bool, error) {
	if platform.HostOS() != "browser" || len(invocation.args) == 0 {
		return false, nil
	}
	return dispatchGitHubRESTRemote(ctx, hc, invocation, "")
}

func dispatchGitHubRESTRemote(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation, apiBaseURL string) (bool, error) {
	if len(invocation.args) == 0 {
		return false, nil
	}
	switch invocation.args[0] {
	case "ls-remote":
		remoteURL, headsOnly, tagsOnly, ok := parseSSHListArgs(invocation.args[1:])
		if !ok {
			return false, nil
		}
		if _, _, isGH := gitcore.ParseGitHubHTTPSURL(remoteURL); !isGH {
			repo, err := openRepoForGitHubREST(invocation)
			if err != nil {
				return false, nil
			}
			resolved, found := resolveRemoteURL(repo, remoteURL)
			if !found {
				return false, nil
			}
			remoteURL = resolved
		}
		owner, repoName, ok := gitcore.ParseGitHubHTTPSURL(remoteURL)
		if !ok {
			return false, nil
		}
		client, err := newGitHubRESTClientForInvocation(ctx, hc, invocation, remoteURL, apiBaseURL)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git ls-remote: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		refs, _, err := client.ListRefs(ctx, owner, repoName)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git ls-remote: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		for _, ref := range refs {
			if headsOnly || tagsOnly {
				isHead := strings.HasPrefix(string(ref.Name), "refs/heads/")
				isTag := strings.HasPrefix(string(ref.Name), "refs/tags/")
				if !(headsOnly && isHead) && !(tagsOnly && isTag) {
					continue
				}
			}
			fmt.Fprintf(hc.Stdout, "%s\t%s\n", ref.Hash, ref.Name)
		}
		return true, nil

	case "clone":
		remoteURL, destination, bare, branch, depth, singleBranch, ok := parseSSHCloneArgs(invocation)
		if !ok {
			return false, nil
		}
		owner, repoName, ok := gitcore.ParseGitHubHTTPSURL(remoteURL)
		if !ok {
			return false, nil
		}
		client, err := newGitHubRESTClientForInvocation(ctx, hc, invocation, remoteURL, apiBaseURL)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		refs, defaultBranch, err := client.ListRefs(ctx, owner, repoName)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		if err := os.MkdirAll(destination, 0o755); err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		repo, err := git.PlainInit(destination, bare)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		if _, err := repo.CreateRemote(&config.RemoteConfig{
			Name: "origin",
			URLs: []string{remoteURL},
		}); err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		targetBranch := strings.TrimPrefix(branch, "refs/heads/")
		if targetBranch == "" {
			targetBranch = defaultBranch
		}
		targetRef := plumbing.NewBranchReferenceName(targetBranch)
		var tips []plumbing.Hash
		var headHash plumbing.Hash
		for _, ref := range refs {
			if singleBranch && ref.Name != targetRef {
				continue
			}
			if strings.HasPrefix(string(ref.Name), "refs/heads/") || strings.HasPrefix(string(ref.Name), "refs/tags/") {
				tips = append(tips, ref.Hash)
				if ref.Name == targetRef {
					headHash = ref.Hash
				}
			}
		}
		if err := client.FetchCommitsIntoStorer(ctx, repo.Storer, owner, repoName, tips, depth); err != nil {
			fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		for _, ref := range refs {
			if singleBranch && ref.Name != targetRef {
				continue
			}
			if strings.HasPrefix(string(ref.Name), "refs/heads/") {
				short := strings.TrimPrefix(string(ref.Name), "refs/heads/")
				_ = repo.Storer.SetReference(plumbing.NewHashReference(plumbing.NewRemoteReferenceName("origin", short), ref.Hash))
			} else if strings.HasPrefix(string(ref.Name), "refs/tags/") {
				_ = repo.Storer.SetReference(plumbing.NewHashReference(ref.Name, ref.Hash))
			}
		}
		if !headHash.IsZero() {
			if err := repo.Storer.SetReference(plumbing.NewHashReference(targetRef, headHash)); err != nil {
				fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
				return true, interp.ExitStatus(128)
			}
			if err := repo.Storer.SetReference(plumbing.NewSymbolicReference(plumbing.HEAD, targetRef)); err != nil {
				fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
				return true, interp.ExitStatus(128)
			}
			if !bare {
				wt, err := repo.Worktree()
				if err != nil {
					fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
					return true, interp.ExitStatus(128)
				}
				if err := wt.Checkout(&git.CheckoutOptions{Hash: headHash, Branch: targetRef, Force: true}); err != nil {
					fmt.Fprintf(hc.Stderr, "git clone: %v\n", err)
					return true, interp.ExitStatus(128)
				}
			}
		}
		fmt.Fprintf(hc.Stdout, "Cloning into '%s'...\n", filepath.Base(destination))
		return true, nil

	case "fetch", "pull":
		repo, err := openRepoForGitHubREST(invocation)
		if err != nil {
			return false, nil
		}
		remoteName := "origin"
		if len(invocation.args) > 1 && !strings.HasPrefix(invocation.args[1], "-") {
			remoteName = invocation.args[1]
		}
		remoteURL, found := resolveRemoteURL(repo, remoteName)
		if !found {
			return false, nil
		}
		owner, repoName, ok := gitcore.ParseGitHubHTTPSURL(remoteURL)
		if !ok {
			return false, nil
		}
		client, err := newGitHubRESTClientForInvocation(ctx, hc, invocation, remoteURL, apiBaseURL)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git %s: %v\n", invocation.args[0], err)
			return true, interp.ExitStatus(128)
		}
		refs, _, err := client.ListRefs(ctx, owner, repoName)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git %s: %v\n", invocation.args[0], err)
			return true, interp.ExitStatus(128)
		}
		var tips []plumbing.Hash
		for _, ref := range refs {
			if strings.HasPrefix(string(ref.Name), "refs/heads/") || strings.HasPrefix(string(ref.Name), "refs/tags/") {
				tips = append(tips, ref.Hash)
			}
		}
		if err := client.FetchCommitsIntoStorer(ctx, repo.Storer, owner, repoName, tips, 0); err != nil {
			fmt.Fprintf(hc.Stderr, "git %s: %v\n", invocation.args[0], err)
			return true, interp.ExitStatus(128)
		}
		for _, ref := range refs {
			if strings.HasPrefix(string(ref.Name), "refs/heads/") {
				short := strings.TrimPrefix(string(ref.Name), "refs/heads/")
				_ = repo.Storer.SetReference(plumbing.NewHashReference(plumbing.NewRemoteReferenceName(remoteName, short), ref.Hash))
			} else if strings.HasPrefix(string(ref.Name), "refs/tags/") {
				_ = repo.Storer.SetReference(plumbing.NewHashReference(ref.Name, ref.Hash))
			}
		}
		if invocation.args[0] == "pull" {
			head, headErr := repo.Head()
			if headErr == nil && head.Name().IsBranch() {
				remoteRefName := plumbing.NewRemoteReferenceName(remoteName, head.Name().Short())
				if remoteRef, refErr := repo.Reference(remoteRefName, true); refErr == nil {
					wt, wtErr := repo.Worktree()
					if wtErr != nil {
						fmt.Fprintf(hc.Stderr, "git pull: %v\n", wtErr)
						return true, interp.ExitStatus(128)
					}
					if err := wt.Checkout(&git.CheckoutOptions{Hash: remoteRef.Hash(), Branch: head.Name(), Force: false}); err != nil {
						fmt.Fprintf(hc.Stderr, "git pull: %v\n", err)
						return true, interp.ExitStatus(1)
					}
				}
			}
		}
		return true, nil

	case "push":
		repo, err := openRepoForGitHubREST(invocation)
		if err != nil {
			return false, nil
		}
		remoteName := "origin"
		force := false
		var refArgs []string
		for _, arg := range invocation.args[1:] {
			switch arg {
			case "-f", "--force":
				force = true
			default:
				if !strings.HasPrefix(arg, "-") {
					refArgs = append(refArgs, arg)
				}
			}
		}
		if len(refArgs) > 0 {
			remoteName = refArgs[0]
		}
		remoteURL, found := resolveRemoteURL(repo, remoteName)
		if !found {
			return false, nil
		}
		owner, repoName, ok := gitcore.ParseGitHubHTTPSURL(remoteURL)
		if !ok {
			return false, nil
		}
		client, err := newGitHubRESTClientForInvocation(ctx, hc, invocation, remoteURL, apiBaseURL)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git push: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		refs, _, err := client.ListRefs(ctx, owner, repoName)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git push: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		remoteByName := make(map[plumbing.ReferenceName]plumbing.Hash, len(refs))
		for _, ref := range refs {
			remoteByName[ref.Name] = ref.Hash
		}
		head, err := repo.Head()
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git push: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		targetRef := head.Name()
		if len(refArgs) > 1 {
			spec := refArgs[1]
			if !strings.HasPrefix(spec, "refs/") {
				spec = "refs/heads/" + spec
			}
			targetRef = plumbing.ReferenceName(spec)
		}
		localRef, err := repo.Reference(targetRef, true)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git push: %v\n", err)
			return true, interp.ExitStatus(128)
		}
		finalHash, drifted, err := client.PushRef(ctx, repo.Storer, owner, repoName, targetRef, localRef.Hash(), remoteByName[targetRef], force)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git push: %v\n", err)
			return true, interp.ExitStatus(1)
		}
		if drifted {
			fmt.Fprintf(hc.Stderr, "warning: GitHub recorded commit %s instead of local %s\n", finalHash, localRef.Hash())
		}
		if targetRef.IsBranch() {
			_ = repo.Storer.SetReference(plumbing.NewHashReference(plumbing.NewRemoteReferenceName(remoteName, targetRef.Short()), finalHash))
		}
		fmt.Fprintf(hc.Stdout, "To %s\n   %s -> %s\n", remoteURL, localRef.Hash().String()[:7], targetRef.Short())
		return true, nil
	}
	return false, nil
}

func openRepoForGitHubREST(invocation gitInvocation) (*git.Repository, error) {
	repoPath := invocation.effectiveDir
	if invocation.gitDir != "" {
		repoPath = invocation.gitDir
	}
	return git.PlainOpenWithOptions(repoPath, &git.PlainOpenOptions{DetectDotGit: true})
}

func resolveRemoteURL(repo *git.Repository, nameOrURL string) (string, bool) {
	if _, _, ok := gitcore.ParseGitHubHTTPSURL(nameOrURL); ok {
		return nameOrURL, true
	}
	cfg, err := repo.Config()
	if err != nil {
		return "", false
	}
	remote, exists := cfg.Remotes[nameOrURL]
	if !exists || len(remote.URLs) == 0 {
		return "", false
	}
	return remote.URLs[0], true
}

func newGitHubRESTClientForInvocation(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation, remoteURL, apiBaseURL string) (*gitcore.GitHubRESTClient, error) {
	fsys, _, err := newHostFS(invocation.effectiveDir)
	if err != nil {
		return nil, err
	}
	execSess, _ := execSessionFromContext(ctx)
	env, err := buildGitEnv(execSess, hc, fsys, invocation.config)
	if err != nil {
		return nil, err
	}
	authEnv := make(map[string]string, len(env))
	for k, v := range env {
		authEnv[k] = v
	}
	if env["HOME"] != "" {
		authEnv["HOME"] = fsys.toOSPath(env["HOME"])
	}
	parsed, err := url.Parse(remoteURL)
	if err != nil {
		return nil, err
	}
	cred, found, err := resolveGitHTTPCredential(ctx, authEnv, parsed)
	if err != nil {
		return nil, err
	}
	token := ""
	if found {
		token = cred.Password
	}
	return &gitcore.GitHubRESTClient{
		BaseURL:    apiBaseURL,
		HTTPClient: http.DefaultClient,
		Token:      token,
	}, nil
}
