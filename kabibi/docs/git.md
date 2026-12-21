# In-Process Git Architecture

Kabibi embeds pure-Go Git (`github.com/adrianliechti/go-git` on top of `github.com/go-git/go-git/v5`, wired through `kabibi/gitcore` and `kabibi/ui/shell/git_builtin.go`) so Git works identically on native desktops and Rusticated WASM vegetables without a host `git` binary.

## 1. Settled Policies

- **No silent host fallback:** Unsupported built-in Git commands return explicit errors.
- **Unified AI surface:** Separate `git_inspect`/`git_mutate` tool schemas are retired; users and the AI agent both invoke the in-process `git` builtin (via `run` for AI).
- **Commit identity precedence:** `GIT_*` environment variables → repository config → global config. If name/email remain unavailable, return an actionable error rather than fabricating an identity.
- **Direct AI mutations:** Staging and committing execute directly without confirmation prompts.

## 2. Routing (`runGitBuiltin` in `kabibi/ui/shell/git_builtin.go`)

`gitBuiltinMiddleware` intercepts `git` in the shell and routes each invocation in this order:

1. **Global options** (`parseGitInvocation`): leading `-C <dir>`, `-c <key>=<val>`, `--no-pager`, and pass-through flags are consumed and the effective directory is resolved. Bare `git` or `git -h`/`--help` prints help; `git -v`/`--version` prints `git version <gitcore.LibraryVersion()> (go-git)`.
2. **SSH remotes** (`runSSHRemoteBuiltin`): clone/fetch/pull/push/ls-remote against `ssh://` or SCP-style remotes via `go-git/v5` SSH transport.
3. **`git log`** (`runStreamedGitLog`, `runBufferedGitLogWithPager`): streams commits incrementally so the first page appears before the history walk completes; paged when stdout is the shell terminal.
4. **`git diff`** (`runBufferedGitDiffWithPager`): paged diff output.
5. **Local implementations:** `replace` (`runGitReplace`), `notes` (`runGitNotes`), and `bisect run <cmd>` (`runGitBisectRun`).
6. **Everything else** (`runGoGit`): delegated to `adrianliechti/go-git`'s `git.Run` over a volume-rooted `osFS`, including commands that run outside a repository (`init`, `clone`, `config --global`, `ls-remote`). Because the engine reads and writes standard `.git/` state (`HEAD`, `MERGE_HEAD`, `.git/rebase-merge/`, `.git/BISECT_*`, `refs/stash`), Kabibi's local paths and the upstream engine share one repository view.

## 3. Filesystem & Rusticated Compatibility

- **Volume-rooted `osFS` (`kabibi/ui/shell/git_fs.go`):** Roots `Options.FS` at the host volume/filesystem root (`/` on POSIX/WASI; volume root such as `C:\` on Windows, converting slash-separated virtual `Options.Dir` back to native paths) instead of the repository root so `$HOME/.gitconfig`, sibling worktrees, `git clone ../other`, and `git init sub` resolve properly. Implements `fs.StatFS` and `fs.ReadDirFS` fast paths so directory walks do not open/close full file descriptors per entry.
- **`git bisect run` (`kabibi/ui/shell/git_rewrite.go`):** Runs the user's test command through Kabibi's own `mvdan/sh` runner, maps its exit status to the repository's bisect terms (`good`/`bad`/`skip`), and feeds each step back to the upstream engine until bisection stops advancing. `rebase` and `filter-branch` go to the upstream engine unchanged, so features it rejects (such as interactive rebase) remain unsupported.
- **Authenticated HTTP (`kabibi/gitcore/remote.go`):** `NewAuthenticatedHTTPClient` injects credentials from `GIT_HTTP_TOKEN`/`GITHUB_TOKEN`/`GH_TOKEN`, then `~/.git-credentials`, then `~/.netrc` when a request carries none.
- **Rusticated WASM patches:** Mohabbat patches `x/sys/cpu` exclusion on `wasip1`, `filepath-securejoin`'s separator scan, and `go-git`'s `wasip1` symlink helper.
