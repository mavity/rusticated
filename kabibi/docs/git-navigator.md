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

When horizontal space suffices, the pane splits **vertically** (commit tree on the left, detail/diff inspector on the right, joined by `┬`/`┴`); otherwise it splits **horizontally** (~70% commit tree on top, ~30% detail/diff inspector on the bottom, joined by `├`/`┤`).

### Primary Pane: Commit Graph

The commit tree uses compact Unicode lane glyphs, per-branch colors, and temporal grouping powered by a streaming `kabibi/gitcore` graph walker:

- **Streaming startup & `O(K · (log F + L))` walk:** A timestamp-ordered priority-queue walker reads only commit objects on demand via `go-git/v5` (never trees, blobs, or full history) and paginates lazily as the user scrolls. Startup seeds `HEAD` and local branch tips immediately, while tag ref peeling is bounded/deferred on repositories with large tag sets so the first page renders without stalling.
- **Single-pass lane topology (`before → after`):** Each commit row computes its transition from the active frontier (`O(L)` per row):
  - Lanes track their expected parent hash, a stable color index (`0` for the main trunk in lane `0`, positive indices for side branches), and the originating `parentCol` when opened from a merge.
  - Fork rendering always happens on the **founding commit** of the side branch above its parent commit; the parent commit on the trunk is never modified by fork connectors. To detect forks whose parent lies a few commits further down an earlier active lane, `GraphWalker` checks a short, breadth-first, memoized first-parent lookahead (`maxForkLookahead = 4`) on earlier lanes—keeping per-commit cost `O(1)` amortized while letting distant branches form their own vertical rails and letting nearby forks draw `┝━━` / `┝━┷` on their own founding commit.
  - Vertical continuity (`hasUp`, `hasDown`) and horizontal bridges (`bridgeFrom → col`) are derived directly from the `before` and `after` lane snapshots.
- **Structured `[]GraphCell` output & glyphs:** `gitcore` emits flat `[]GraphCell` slices (`Rune`, `FromColor`, `ToColor`, `BlendT`) for both commit prefixes and date rails so the UI renders them in a single pass without re-parsing strings:
  - Without a left bridge: `─` (single-commit root tip), `╰` (root), `┍` / `╒` (regular / merge branch tip without an upward extension), `┝` / `╞` (regular / merge continuing commit), and `│` (active vertical rail).
  - With a horizontal offshoot bridge (`bridgeFrom → col`): `┝` at the takeoff lane, heavy `━` across intermediate columns (`┿` when crossing an active vertical rail), and `━` (single/tip-closing), `┯` (offshoot top), or `┷` (offshoot bottom) at `col`.
  - When one or more active lanes `li > col` converge onto a commit `c` at `col`, a non-selectable join row is inserted immediately above `c` bending each converging lane into `col` (`┝━…━┙`, with `┷` for intermediate converging lanes, `┿` when crossing continuing rails, and `│` for outer continuing rails), keeping `c`'s hash tight next to `col`.
- **Branch colors & gradients:** The main trunk (`colorIdx == 0`) uses gray rails and cyan hashes; non-main branches use a distinct palette for their vertical rails, commit glyphs, and commit hashes. Multi-cell horizontal bridges interpolate linearly in RGB between the parent lane's color and the branch's color across intermediate `━` cells.
- **Date headers & alignment:** First date header flushes at column 0; subsequent headers include a spacer row and draw all active non-`justOpened` rails in their branch colors, bumping the dim date label to the right of active rails. On commit rows, hashes sit tight immediately after each commit's own glyph.
- **Row content:** Graph prefix, optional branch/tag badges rendered as black text padded with one space on each side on a bright desaturated shade of the branch line's color (alternating slightly darker for adjacent labels) flush against the commit glyph followed by one space, then short hash, timestamp, and single-line subject. When the working tree is dirty, an optional synthetic top row represents uncommitted changes.

### Secondary Pane: Commit Inspector

Displays metadata and file changes for the highlighted commit (or working tree):

- **Header:** Full commit hash, author/committer (`ᵃ`/`ᶜ` when they differ) with underlined email and pinned full timestamp, parent hashes (for merges), branch/tag refs, and the wrapped multiline commit message.
- **Body:** Changed files grouped into side-by-side columns (`✚<n> added`, `◈<n> updated`, `✕<n> deleted`) separated by a single space.
- **Right-split focus (`Right` / `Left`):** When the inspector sits on the **right** (vertical split), pressing `Right` moves focus from the commit graph into the inspector panel and `Left` (or `Esc`) returns focus to the graph. When the inspector sits on the **bottom** (horizontal split), `Left`/`Right` do not enter it. While focused in the inspector, `Up`/`Down` move across interactive rows (commit metadata + changed files): `Enter` on a changed file opens it in the built-in editor (in Diff mode by default for modified files), and `Enter` on metadata or `F4` opens the full-screen **Git Metadata Editor**.

### Key Bindings

Consistent with the file manager contract, single printable characters always go to the shell prompt:

- `Up`/`Down`, `PgUp`/`PgDn`, `Home`/`End` navigate rows; `Left` and `Home` jump to the synthetic `..` row at index `0` (when focused in the graph list).
- `Right` enters the commit inspector when the split is vertical (inspector on the right); `Left` returns to the graph list.
- `F4` on a commit opens the full-screen **Git Metadata Editor** for that commit.
- `Tab` switches between the left and right file manager panels.
- `Enter` on a commit opens Git Snapshot mode for that commit; `Enter` on `..` exits back to the repository root with `.git` focused.
- `Esc` exits Git Navigator back to the repository root directory with `.git` focused (or returns focus from the right-hand inspector to the graph list first). Running `cd <path>` in the shell exits Git Navigator or Git Snapshot mode cleanly (releasing any snapshot mount) and loads the target directory.
- `Alt` + type performs instant search/filter across visible entries.

## 3. Read-Only Commit Snapshot View

Opening a commit switches the pane into a virtual read-only `FilePaneWidget` backed by `gitTreeFS` over `go-git`'s `*object.Tree` (with zero disk extraction and thread-safe caching for rapid stat/readdir sweeps):

- **Panel title:** Displays `<timestamp> <hash>` at the snapshot root, `<timestamp> <hash>/<dir>` one level deep, and `<timestamp> <hash>/.../<dir>` when deeper than one level below the root. When the panel is active/focused, the yellow highlight covers only `<hash>...`, leaving `<timestamp>` unhighlighted on the blue border background.
- **Selectable 2–3 line commit header:** Directly below the pane frame, displays a 2–3 row commit summary (commit message preview plus compact author/timestamp/refs line). Pressing `Up` above `..` selects this header; pressing `Enter` or `F4` while selected opens the full-screen **Git Metadata Editor** for the commit.
- **Change markers:** Files changed in the commit (relative to its first parent) display non-emoji 1-cell indicators separated by one space (matching the `✓` checkbox): `✚` added (bright green), `◈` modified (bright yellow), and `⇄` renamed (bright cyan). Directories follow the same rules: `⇄` if the directory is new and all of its files came from a single removed directory, `✚` if the directory is new, and `◈` if the directory existed in the parent and contains any change.
- **Navigation:** Full subdirectory browsing inside the commit tree. Activating `..` at the snapshot root returns to Git Navigator with that exact commit still selected.
- **Read & copy:** `F4` (or `Enter`) opens the selected file in the built-in editor in read-only mode (`[RO]` status indicator, full syntax highlighting; modified files open directly in Diff mode). `F5` copies selected files or directories out to the opposite pane's real directory using the standard progress dialog.
- **Mutation guards:** `F2` rename, `F6` move, `F7` mkdir, and `F8` delete are disabled in snapshot mode and report a read-only status message.

## 4. Full-Screen Git Metadata Editor

Opened via `F4` on a commit in Git Navigator mode, `Enter`/`F4` on the selectable commit header in Git Snapshot mode, or `Enter` on the metadata row inside the right-hand Commit Inspector.

- **Editable fields:** multiline commit **Message** (subject + body), **Branches & Tags** (add/delete local branches and tags on that commit), **Author** (name, email, timestamp), and **Committer** (name, email, timestamp, with optional sync-with-author toggle).
- **Read-only context:** full commit hash, parent hashes, safety indicator (`HEAD` / `rewrites N commits` / `on remote`), and the changed-files list (`Enter` opens any changed file in the diff editor; per-commit file editing is deferred until merge/rebase integration).
- **Save semantics (`F2` / `Ctrl+S`):** ref-only edits (adding/deleting branches or tags) apply directly without changing commit hashes; metadata edits on `HEAD` amend in place; metadata edits on older commits show a confirmation summarizing affected descendant commits/branches before rewriting. `Esc` / `F10` closes (prompting if unsaved).

## 4. Userland Mounts & Native Parity

- **On Rusticated/WASM hosts:** `gitTreeFS` implements `usermount.FS` and registers via `usermount.Start("/.git/<short-hash>", treeFS, true)` (`FlagReadOnly`, refcounted per `(repoRoot, hash)` so both panels can inspect the same commit cleanly). Because the runtime's mutable overlay `MountTable` is shared between `brain.wasm` and spawned `kwemu.wasm` children, the file panel, `F4` editor, `F5` copy-out, shell commands (`cd` synced to `/.git/<short-hash>/<subdir>`), and child binaries all read snapshot files directly from memory. Leaving snapshot mode restores the shell's working directory to the repository root before calling `Mount.Close()` when the last reference drops.
- **On native desktop builds (`!wasip1`):** `usermount.Start` returns `ErrHostUnsupported`. `gitTreeFS` additionally implements `filemanager.FSService` and blob streaming so the snapshot file panel, `F4` read-only editor, and `F5` copy-out work with full parity while keeping the shell's working directory at the repository root. Running external OS tools against a snapshot uses explicit `F5` copy-out to a real directory.
