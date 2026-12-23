# Git Repository Navigator & Snapshot Mounts

Kabibi integrates an interactive Git commit-graph navigator and read-only commit snapshot browser directly inside either pane of the dual-pane file manager (`kabibi/ui/filemanager/`), backed by `kabibi/gitcore` (`go-git/v5`) and `kabibi/usermount` (`mohabbat/docs/mounts.md`).

## 1. Pane Modes & `.git` Gateway

Each `FilePaneWidget` operates independently in one of three modes:

- **Directory mode (default):** Normal filesystem browsing. When the viewed directory is inside a Git repository (including linked worktrees and submodules), files and subdirectories display the same non-emoji 1-cell change markers as snapshot mode (`✚` added/untracked in bright green, `◈` modified in bright yellow, `⇄` renamed in bright cyan), computed asynchronously and cancellably from the repository's `HEAD` tree, per-worktree index, and stat-cache fast path (`os.Lstat` size/mtime check, falling back to content hashing with `core.autocrlf` normalization only when metadata differs) rather than running a full-repo `worktree.Status()` walk. Untracked detection covers entries in the viewed directory (respecting `.gitignore` and `.git/info/exclude`, without recursive untracked disk walks inside subdirectories). Submodule entries (`160000`) are checked against their own `HEAD` hash and tracked/staged dirty state rather than `Lstat`-ed as regular files.
- **Git Navigator mode:** Adaptive split view of the repository's commit graph and selected commit inspector.
- **Git Snapshot mode:** Virtual read-only file panel showing the repository tree at a selected commit.

In directory mode, a `.git` entry (both `.git` directories and `.git` files used by worktrees or submodules) acts as a gateway into the repository:

- Renders a muted suffix showing minimal repository state: the current branch name in a dimmer shade of the directory text color, followed by non-zero counts for added/untracked (`✚`), modified (`◈`), and deleted (`✕`, non-emoji U+2715) entries in matching dull green, yellow, and red (truncated to fit).
- State is resolved asynchronously via the pane's stat worker so directory loads never block.
- Pressing `Enter` on `.git` in the file panel opens Git Navigator mode in that pane while keeping the shell's working directory at the repository root. Running `cd .git` in the shell still enters the real `.git/` subdirectory normally and displays its physical entries in the panel.

## 2. Adaptive Split Git Navigator

When horizontal space suffices, the pane splits **vertically** (commit tree on the left, detail/diff inspector on the right); otherwise it splits **horizontally** (commit tree on top, detail/diff inspector on the bottom).

### Primary Pane: Commit Graph

The commit tree uses compact Unicode lane glyphs and temporal grouping powered by a shared incremental `kabibi/gitcore` graph walker:

- **Glyphs:** `┝` regular commit, `╞` merge commit, `╰` root commit, `├─┮` offshoot top below a merge, `├─┶` offshoot bottom rejoining its parent trunk, `├─━` single-commit side branch, and `│` active vertical rail.
- **Date headers:** First date header flushes at column 0; subsequent headers include a spacer row and active `│ ` rails rendered dim.
- **Incremental topological walk:** A timestamp-ordered priority-queue walker seeded from `HEAD` and local branch/tag tips paginates history lazily as the user scrolls so large repositories open immediately while preserving deterministic topological ordering (newest → oldest, respecting parent order) and lane-state invariants (independent branch tips never produce fake merge glyphs).
- **Row content:** Graph prefix, short hash, timestamp, branch/tag badges, and single-line subject. When the working tree is dirty, an optional synthetic top row represents uncommitted changes.

### Secondary Pane: Commit Inspector

Displays metadata and file changes for the highlighted commit (or working tree):

- **Header:** Full commit hash, author and timestamp, parent hashes (for merges), branch/tag refs, and the full multiline commit message.
- **Body:** Changed files with status markers (`M`, `A`, `D`, `R`).

### Key Bindings

Consistent with the file manager contract, single printable characters always go to the shell prompt:

- `Up`/`Down`, `PgUp`/`PgDn`, `Home`/`End` navigate rows; `Left` and `Home` jump to the synthetic `..` row at index `0`.
- `Tab` switches between the left and right file manager panels.
- `Enter` on a commit opens Git Snapshot mode for that commit; `Enter` on `..` exits back to the repository root with `.git` focused.
- `Esc` exits Git Navigator back to the repository root directory with `.git` focused. Running `cd <path>` in the shell exits Git Navigator or Git Snapshot mode cleanly (releasing any snapshot mount) and loads the target directory.
- `Alt` + type performs instant search/filter across visible entries.

## 3. Read-Only Commit Snapshot View

Opening a commit switches the pane into a virtual read-only `FilePaneWidget` backed by `gitTreeFS` over `go-git`'s `*object.Tree` (with zero disk extraction and thread-safe caching for rapid stat/readdir sweeps):

- **Panel title:** Displays `<timestamp> <hash>` at the snapshot root, `<timestamp> <hash>/<dir>` one level deep, and `<timestamp> <hash>/.../<dir>` when deeper than one level below the root. When the panel is active/focused, the yellow highlight covers only `<hash>...`, leaving `<timestamp>` unhighlighted on the blue border background.
- **Header banner:** One to three wrapped rows directly below the pane frame showing only the commit message (truncated with `…` if longer than three rows).
- **Change markers:** Files changed in the commit (relative to its first parent) display non-emoji 1-cell indicators separated by one space (matching the `✓` checkbox): `✚` added (bright green), `◈` modified (bright yellow), and `⇄` renamed (bright cyan). Directories follow the same rules: `⇄` if the directory is new and all of its files came from a single removed directory, `✚` if the directory is new, and `◈` if the directory existed in the parent and contains any change.
- **Navigation:** Full subdirectory browsing inside the commit tree. Activating `..` at the snapshot root returns to Git Navigator with that exact commit still selected.
- **Read & copy:** `F4` opens the selected file in the built-in editor in read-only mode (`[RO]` status indicator, mutating edits and saves blocked, full syntax highlighting). `F5` copies selected files or directories out to the opposite pane's real directory using the standard progress dialog.
- **Mutation guards:** `F2` rename, `F6` move, `F7` mkdir, and `F8` delete are disabled in snapshot mode and report a read-only status message.

## 4. Userland Mounts & Native Parity

- **On Rusticated/WASM hosts:** `gitTreeFS` implements `usermount.FS` and registers via `usermount.Start("/.git/<short-hash>", treeFS, true)` (`FlagReadOnly`, refcounted per `(repoRoot, hash)` so both panels can inspect the same commit cleanly). Because the runtime's mutable overlay `MountTable` is shared between `brain.wasm` and spawned `kwemu.wasm` children, the file panel, `F4` editor, `F5` copy-out, shell commands (`cd` synced to `/.git/<short-hash>/<subdir>`), and child binaries all read snapshot files directly from memory. Leaving snapshot mode restores the shell's working directory to the repository root before calling `Mount.Close()` when the last reference drops.
- **On native desktop builds (`!wasip1`):** `usermount.Start` returns `ErrHostUnsupported`. `gitTreeFS` additionally implements `filemanager.FSService` and blob streaming so the snapshot file panel, `F4` read-only editor, and `F5` copy-out work with full parity while keeping the shell's working directory at the repository root. Running external OS tools against a snapshot uses explicit `F5` copy-out to a real directory.
