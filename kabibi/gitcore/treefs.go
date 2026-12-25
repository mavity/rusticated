package gitcore

import (
	"context"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/mavity/rusticated/kabibi/usermount"
)

type treeHandle struct {
	isDir   bool
	relPath string
	data    []byte
}

// TreeFS exposes a single Git commit tree as a read-only filesystem implementing
// usermount.FS as well as direct ReadDir/Stat/Open helpers for native desktop UI.
type TreeFS struct {
	mu      sync.Mutex
	repo    *Repository
	commit  *object.Commit
	root    *object.Tree
	modTime time.Time
	trees   map[string]*object.Tree
	changes map[string]byte
	nextFID uint64
	handles map[uint64]treeHandle
}

// OpenTreeFS creates a read-only TreeFS rooted at commitHash in repo.
func OpenTreeFS(repo *Repository, commitHash string) (*TreeFS, error) {
	if repo == nil || repo.repo == nil {
		return nil, ErrRepositoryNotFound
	}
	h := plumbing.NewHash(commitHash)
	c, err := repo.repo.CommitObject(h)
	if err != nil {
		return nil, err
	}
	root, err := c.Tree()
	if err != nil {
		return nil, err
	}
	return &TreeFS{
		repo:    repo,
		commit:  c,
		root:    root,
		modTime: c.Author.When,
		trees:   map[string]*object.Tree{"": root},
		nextFID: 1,
		handles: make(map[uint64]treeHandle),
	}, nil
}

// CommitHash returns the full hex hash of the snapshot commit.
func (t *TreeFS) CommitHash() string {
	return t.commit.Hash.String()
}

// ShortHash returns the 7-character short hash of the snapshot commit.
func (t *TreeFS) ShortHash() string {
	h := t.commit.Hash.String()
	if len(h) > 7 {
		return h[:7]
	}
	return h
}

// ModTime returns the snapshot commit's author timestamp.
func (t *TreeFS) ModTime() time.Time {
	return t.modTime
}

// AuthorName returns the snapshot commit's author name.
func (t *TreeFS) AuthorName() string {
	if t == nil || t.commit == nil {
		return ""
	}
	return t.commit.Author.Name
}

// Message returns the snapshot commit's message with trailing newlines trimmed.
func (t *TreeFS) Message() string {
	return strings.TrimRight(t.commit.Message, "\r\n")
}

// ChangeStatus returns 'A' (added), 'M' (modified), 'R' (renamed), or 0 for
// relPath relative to the commit's first parent (or empty tree for root commits).
// Directories follow:
//   - 'R' if the directory is new and all its files came from a single removed directory
//   - 'A' if the directory is new (did not exist in parent)
//   - 'M' if the directory existed in parent and has any change inside it
func (t *TreeFS) ChangeStatus(relPath string) byte {
	changes, err := t.ComputeChanges(context.Background())
	if err != nil {
		return 0
	}
	return changes[cleanTreeRelPath(relPath)]
}

// ComputeChanges computes (or returns the cached) map of relative path -> change
// status ('A', 'M', 'R') for the snapshot commit relative to its first parent.
// It checks ctx for cancellation and does not hold t.mu during tree diffing.
func (t *TreeFS) ComputeChanges(ctx context.Context) (map[string]byte, error) {
	t.mu.Lock()
	if t.changes != nil {
		cached := t.changes
		t.mu.Unlock()
		return cached, nil
	}
	commit := t.commit
	root := t.root
	repo := t.repo.repo
	t.mu.Unlock()

	if err := ctx.Err(); err != nil {
		return nil, err
	}
	computed, err := computeTreeChanges(ctx, repo, commit, root)
	if err != nil {
		return nil, err
	}

	t.mu.Lock()
	if t.changes == nil {
		t.changes = computed
	}
	result := t.changes
	t.mu.Unlock()
	return result, nil
}

func computeTreeChanges(ctx context.Context, repo *git.Repository, commit *object.Commit, root *object.Tree) (map[string]byte, error) {
	changes := make(map[string]byte)

	var parentTree *object.Tree
	if len(commit.ParentHashes) > 0 {
		if parent, err := repo.CommitObject(commit.ParentHashes[0]); err == nil {
			parentTree, _ = parent.Tree()
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	diff, err := object.DiffTreeWithOptions(ctx, parentTree, root, nil)
	if err != nil {
		return nil, err
	}

	changedDirs := make(map[string]bool)
	markAncestors := func(rel string) {
		dir := path.Dir(rel)
		for dir != "." && dir != "/" && dir != "" {
			changedDirs[dir] = true
			dir = path.Dir(dir)
		}
	}

	// Track per-directory file origins for rename detection.
	type dirRenameInfo struct {
		fileCount int
		fromDirs  map[string]bool
	}
	dirRenames := make(map[string]*dirRenameInfo)

	// go-git's object.DiffTree emits separate delete/insert pairs without rename
	// detection; pair exact blob hashes to detect renames cleanly.
	deletedByHash := make(map[plumbing.Hash][]string)
	addedList := make([]struct {
		name string
		hash plumbing.Hash
	}, 0)

	for _, ch := range diff {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		fromName := cleanTreeRelPath(ch.From.Name)
		toName := cleanTreeRelPath(ch.To.Name)
		switch {
		case fromName == "" && toName != "":
			addedList = append(addedList, struct {
				name string
				hash plumbing.Hash
			}{name: toName, hash: ch.To.TreeEntry.Hash})
			markAncestors(toName)
		case fromName != "" && toName == "":
			deletedByHash[ch.From.TreeEntry.Hash] = append(deletedByHash[ch.From.TreeEntry.Hash], fromName)
			markAncestors(fromName)
		case fromName != toName:
			changes[toName] = 'R'
			markAncestors(toName)
			markAncestors(fromName)
			toDir := path.Dir(toName)
			fromDir := path.Dir(fromName)
			if toDir != "." && fromDir != "." && toDir != fromDir {
				info := dirRenames[toDir]
				if info == nil {
					info = &dirRenameInfo{fromDirs: make(map[string]bool)}
					dirRenames[toDir] = info
				}
				info.fileCount++
				info.fromDirs[fromDir] = true
			}
		default:
			changes[toName] = 'M'
			markAncestors(toName)
		}
	}

	for _, a := range addedList {
		if delPaths := deletedByHash[a.hash]; len(delPaths) > 0 {
			fromName := delPaths[0]
			deletedByHash[a.hash] = delPaths[1:]
			changes[a.name] = 'R'
			toDir := path.Dir(a.name)
			fromDir := path.Dir(fromName)
			if toDir != "." && fromDir != "." && toDir != fromDir {
				info := dirRenames[toDir]
				if info == nil {
					info = &dirRenameInfo{fromDirs: make(map[string]bool)}
					dirRenames[toDir] = info
				}
				info.fileCount++
				info.fromDirs[fromDir] = true
			}
		} else {
			changes[a.name] = 'A'
		}
	}

	for dir := range changedDirs {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		// If directory does not exist in this commit (deleted dir), skip it.
		newTree, err := root.Tree(dir)
		if err != nil {
			continue
		}
		existedInParent := false
		if parentTree != nil {
			if _, err := parentTree.Tree(dir); err == nil {
				existedInParent = true
			}
		}
		if existedInParent {
			changes[dir] = 'M'
			continue
		}
		// New directory: check if all files in it came from a single removed directory.
		if info := dirRenames[dir]; info != nil && len(info.fromDirs) == 1 {
			var srcDir string
			for d := range info.fromDirs {
				srcDir = d
			}
			_, stillExists := root.Tree(srcDir)
			if stillExists != nil {
				totalFiles := 0
				_ = newTree.Files().ForEach(func(_ *object.File) error {
					totalFiles++
					return nil
				})
				if totalFiles > 0 && totalFiles == info.fileCount {
					changes[dir] = 'R'
					continue
				}
			}
		}
		changes[dir] = 'A'
	}
	return changes, nil
}

func cleanTreeRelPath(p string) string {
	p = strings.ReplaceAll(p, `\`, "/")
	p = path.Clean("/" + strings.TrimPrefix(p, "/"))
	p = strings.TrimPrefix(p, "/")
	if p == "." {
		return ""
	}
	return p
}

func (t *TreeFS) lookupTreeLocked(rel string) (*object.Tree, bool) {
	if cached, ok := t.trees[rel]; ok {
		return cached, true
	}
	tr, err := t.root.Tree(rel)
	if err != nil {
		return nil, false
	}
	t.trees[rel] = tr
	return tr, true
}

func (t *TreeFS) lookupEntryLocked(rel string) (object.TreeEntry, bool) {
	dir, name := path.Split(rel)
	dir = strings.TrimSuffix(dir, "/")
	tr, ok := t.lookupTreeLocked(dir)
	if !ok {
		return object.TreeEntry{}, false
	}
	for _, e := range tr.Entries {
		if e.Name == name {
			return e, true
		}
	}
	return object.TreeEntry{}, false
}

func modeFromGit(fm filemode.FileMode) (kind uint32, mode uint32, osMode os.FileMode) {
	switch fm {
	case filemode.Dir:
		return usermount.StatKindDir, 0o040555, os.ModeDir | 0o555
	case filemode.Symlink:
		return usermount.StatKindSymlink, 0o120777, os.ModeSymlink | 0o777
	case filemode.Executable:
		return usermount.StatKindFile, 0o100555, 0o555
	default:
		return usermount.StatKindFile, 0o100444, 0o444
	}
}

func (t *TreeFS) fileSizeLocked(entry object.TreeEntry) uint64 {
	if entry.Mode == filemode.Dir || entry.Mode == filemode.Submodule {
		return 0
	}
	b, err := t.repo.repo.BlobObject(entry.Hash)
	if err != nil || b.Size < 0 {
		return 0
	}
	return uint64(b.Size)
}

func (t *TreeFS) readBlobLocked(entry object.TreeEntry) ([]byte, uint32) {
	f, err := t.repo.repo.BlobObject(entry.Hash)
	if err != nil {
		return nil, usermount.ErrIO
	}
	r, err := f.Reader()
	if err != nil {
		return nil, usermount.ErrIO
	}
	defer r.Close()
	data, err := io.ReadAll(r)
	if err != nil {
		return nil, usermount.ErrIO
	}
	return data, 0
}

// ── usermount.FS implementation ───────────────────────────────────────────────

func (t *TreeFS) Stat(relPath string, _ uint32) (usermount.Stat, uint32) {
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	ns := t.modTime.UnixNano()
	if rel == "" {
		return usermount.Stat{
			Kind:      usermount.StatKindDir,
			Mode:      0o040555,
			MtimeNS:   ns,
			AtimeNS:   ns,
			CtimeNS:   ns,
			Nlink:     1,
			Blksize:   4096,
			ValidMask: usermount.StatValidMtime | usermount.StatValidNlink | usermount.StatValidBlksize,
		}, 0
	}

	entry, ok := t.lookupEntryLocked(rel)
	if !ok {
		return usermount.Stat{}, usermount.ErrNoEnt
	}
	kind, mode, _ := modeFromGit(entry.Mode)
	sz := t.fileSizeLocked(entry)
	return usermount.Stat{
		Kind:      kind,
		Mode:      mode,
		Size:      sz,
		MtimeNS:   ns,
		AtimeNS:   ns,
		CtimeNS:   ns,
		Nlink:     1,
		Blksize:   4096,
		Blocks:    int64((sz + 511) / 512),
		ValidMask: usermount.StatValidMtime | usermount.StatValidNlink | usermount.StatValidBlksize,
	}, 0
}

func (t *TreeFS) Open(relPath string, flags uint32) (uint64, uint32, uint32) {
	if flags&(usermount.OpenFlagCreate|usermount.OpenFlagTrunc|usermount.OpenFlagAppend) != 0 {
		return 0, 0, usermount.ErrROFS
	}
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	if rel == "" {
		fid := t.nextFID
		t.nextFID++
		t.handles[fid] = treeHandle{isDir: true, relPath: ""}
		return fid, usermount.StatKindDir, 0
	}

	entry, ok := t.lookupEntryLocked(rel)
	if !ok {
		return 0, 0, usermount.ErrNoEnt
	}
	if entry.Mode == filemode.Dir {
		fid := t.nextFID
		t.nextFID++
		t.handles[fid] = treeHandle{isDir: true, relPath: rel}
		return fid, usermount.StatKindDir, 0
	}
	if flags&usermount.OpenFlagDirectory != 0 {
		return 0, 0, usermount.ErrNotDir
	}
	data, errno := t.readBlobLocked(entry)
	if errno != 0 {
		return 0, 0, errno
	}
	kind, _, _ := modeFromGit(entry.Mode)
	fid := t.nextFID
	t.nextFID++
	t.handles[fid] = treeHandle{isDir: false, relPath: rel, data: data}
	return fid, kind, 0
}

func (t *TreeFS) Read(fid uint64, offset uint64, maxLen uint32) ([]byte, uint32) {
	t.mu.Lock()
	defer t.mu.Unlock()

	h, ok := t.handles[fid]
	if !ok {
		return nil, usermount.ErrBadF
	}
	if h.isDir {
		return nil, usermount.ErrIsDir
	}
	if offset >= uint64(len(h.data)) || maxLen == 0 {
		return nil, 0
	}
	end := offset + uint64(maxLen)
	if end > uint64(len(h.data)) {
		end = uint64(len(h.data))
	}
	return h.data[offset:end], 0
}

func (t *TreeFS) ReadDir(fid uint64) ([]usermount.DirEntry, uint32) {
	t.mu.Lock()
	defer t.mu.Unlock()

	h, ok := t.handles[fid]
	if !ok {
		return nil, usermount.ErrBadF
	}
	if !h.isDir {
		return nil, usermount.ErrNotDir
	}
	return t.readDirLocked(h.relPath)
}

func (t *TreeFS) readDirLocked(rel string) ([]usermount.DirEntry, uint32) {
	tr, ok := t.lookupTreeLocked(rel)
	if !ok {
		return nil, usermount.ErrNoEnt
	}
	entries := make([]usermount.DirEntry, 0, len(tr.Entries))
	for _, e := range tr.Entries {
		kind, _, _ := modeFromGit(e.Mode)
		entries = append(entries, usermount.DirEntry{Kind: kind, Name: e.Name})
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })
	return entries, 0
}

func (t *TreeFS) ReadLink(relPath string) (string, uint32) {
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	entry, ok := t.lookupEntryLocked(rel)
	if !ok {
		return "", usermount.ErrNoEnt
	}
	if entry.Mode != filemode.Symlink {
		return "", usermount.ErrInvalid
	}
	data, errno := t.readBlobLocked(entry)
	if errno != 0 {
		return "", errno
	}
	return string(data), 0
}

func (t *TreeFS) Write(uint64, uint64, []byte) (uint64, uint32) { return 0, usermount.ErrROFS }
func (t *TreeFS) Truncate(uint64, uint64) uint32                { return usermount.ErrROFS }
func (t *TreeFS) Mkdir(string, uint32) uint32                   { return usermount.ErrROFS }
func (t *TreeFS) Remove(string, uint32) uint32                  { return usermount.ErrROFS }
func (t *TreeFS) Rename(string, string) uint32                  { return usermount.ErrROFS }

func (t *TreeFS) Close(fid uint64) {
	t.mu.Lock()
	defer t.mu.Unlock()
	delete(t.handles, fid)
}

// ── Native helpers for direct UI reading & copying ────────────────────────────

// TreeEntryInfo describes a single entry for native FSService browsing.
type TreeEntryInfo struct {
	Name    string
	IsDir   bool
	IsExec  bool
	Size    int64
	Mode    os.FileMode
	ModTime time.Time
}

// ListDir returns sorted entries inside relPath (empty string for repo root).
func (t *TreeFS) ListDir(relPath string) ([]TreeEntryInfo, error) {
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	tr, ok := t.lookupTreeLocked(rel)
	if !ok {
		return nil, fs.ErrNotExist
	}
	out := make([]TreeEntryInfo, 0, len(tr.Entries))
	for _, e := range tr.Entries {
		_, _, osMode := modeFromGit(e.Mode)
		out = append(out, TreeEntryInfo{
			Name:    e.Name,
			IsDir:   e.Mode == filemode.Dir,
			IsExec:  e.Mode == filemode.Executable,
			Size:    int64(t.fileSizeLocked(e)),
			Mode:    osMode,
			ModTime: t.modTime,
		})
	}
	return out, nil
}

// StatInfo returns metadata for relPath (empty string for repo root).
func (t *TreeFS) StatInfo(relPath string) (TreeEntryInfo, error) {
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	if rel == "" {
		return TreeEntryInfo{
			Name:    ".",
			IsDir:   true,
			Mode:    os.ModeDir | 0o555,
			ModTime: t.modTime,
		}, nil
	}
	entry, ok := t.lookupEntryLocked(rel)
	if !ok {
		return TreeEntryInfo{}, fs.ErrNotExist
	}
	_, _, osMode := modeFromGit(entry.Mode)
	return TreeEntryInfo{
		Name:    entry.Name,
		IsDir:   entry.Mode == filemode.Dir,
		IsExec:  entry.Mode == filemode.Executable,
		Size:    int64(t.fileSizeLocked(entry)),
		Mode:    osMode,
		ModTime: t.modTime,
	}, nil
}

// ReadFile returns the full contents of the file at relPath inside the snapshot.
func (t *TreeFS) ReadFile(relPath string) ([]byte, error) {
	t.mu.Lock()
	defer t.mu.Unlock()

	rel := cleanTreeRelPath(relPath)
	entry, ok := t.lookupEntryLocked(rel)
	if !ok {
		return nil, fs.ErrNotExist
	}
	if entry.Mode == filemode.Dir {
		return nil, fs.ErrInvalid
	}
	data, errno := t.readBlobLocked(entry)
	if errno != 0 {
		return nil, os.ErrInvalid
	}
	return data, nil
}

// ── Refcounted snapshot mount manager ─────────────────────────────────────────

type snapshotMountKey struct {
	repoRoot string
	hash     string
}

type snapshotMountEntry struct {
	treeFS *TreeFS
	mount  *usermount.Mount
	path   string
	refs   int
}

// SnapshotMountManager refcounts active read-only commit snapshot mounts so both
// file manager panels can view the same commit simultaneously without colliding.
type SnapshotMountManager struct {
	mu      sync.Mutex
	entries map[snapshotMountKey]*snapshotMountEntry
}

func NewSnapshotMountManager() *SnapshotMountManager {
	return &SnapshotMountManager{
		entries: make(map[snapshotMountKey]*snapshotMountEntry),
	}
}

// Acquire opens (or reuses) a TreeFS for commitHash and attempts to register it
// via usermount.Start("/.git/<short-hash>", ...). On non-WASM hosts mountPath is
// empty and treeFS still serves the UI directly.
func (m *SnapshotMountManager) Acquire(repo *Repository, commitHash string) (treeFS *TreeFS, mountPath string, err error) {
	key := snapshotMountKey{repoRoot: repo.Root(), hash: commitHash}
	m.mu.Lock()
	defer m.mu.Unlock()

	if existing, ok := m.entries[key]; ok {
		existing.refs++
		return existing.treeFS, existing.path, nil
	}

	tfs, err := OpenTreeFS(repo, commitHash)
	if err != nil {
		return nil, "", err
	}

	var mt *usermount.Mount
	var mp string
	candidate := "/.git/" + tfs.ShortHash()
	if started, startErr := usermount.Start(candidate, tfs, true); startErr == nil {
		mt = started
		mp = started.Path()
	}

	m.entries[key] = &snapshotMountEntry{
		treeFS: tfs,
		mount:  mt,
		path:   mp,
		refs:   1,
	}
	return tfs, mp, nil
}

// Release decrements the refcount for (repoRoot, commitHash) and unmounts when it hits zero.
func (m *SnapshotMountManager) Release(repoRoot, commitHash string) error {
	key := snapshotMountKey{repoRoot: repoRoot, hash: commitHash}
	m.mu.Lock()
	entry, ok := m.entries[key]
	if !ok {
		m.mu.Unlock()
		return nil
	}
	entry.refs--
	if entry.refs > 0 {
		m.mu.Unlock()
		return nil
	}
	delete(m.entries, key)
	m.mu.Unlock()

	if entry.mount != nil {
		return entry.mount.Close()
	}
	return nil
}

func formatCommitDiffLabel(branch, hash, message string) string {
	subj := strings.TrimSpace(message)
	if nl := strings.IndexAny(subj, "\r\n"); nl >= 0 {
		subj = strings.TrimSpace(subj[:nl])
	}
	if len(subj) > 48 {
		subj = subj[:47] + "…"
	}
	short := hash
	if len(short) > 7 {
		short = short[:7]
	}
	if branch != "" {
		if subj != "" {
			return branch + `: "` + subj + `"`
		}
		return branch
	}
	if short != "" && subj != "" {
		return short + ` "` + subj + `"`
	}
	if short != "" {
		return short
	}
	return subj
}

// DiffBase returns the parent blob bytes plus human-readable left/right labels
// (commit hash + subject, or "(new file)") for relPath when it changed in this commit.
func (t *TreeFS) DiffBase(relPath string) (data []byte, leftLabel, rightLabel string, changed bool) {
	if t == nil || t.commit == nil || t.repo == nil || t.repo.repo == nil {
		return nil, "", "", false
	}
	clean := cleanTreeRelPath(relPath)
	if clean == "" {
		return nil, "", "", false
	}
	if t.ChangeStatus(clean) == 0 {
		return nil, "", "", false
	}
	rightLabel = formatCommitDiffLabel("", t.commit.Hash.String(), t.commit.Message)
	if len(t.commit.ParentHashes) == 0 {
		return []byte{}, "(new file)", rightLabel, true
	}
	parentHash := t.commit.ParentHashes[0]
	parentCommit, err := t.repo.repo.CommitObject(parentHash)
	if err != nil {
		return []byte{}, "(new file)", rightLabel, true
	}
	leftLabel = formatCommitDiffLabel("", parentHash.String(), parentCommit.Message)
	parentTree, err := parentCommit.Tree()
	if err != nil {
		return []byte{}, "(new file)", rightLabel, true
	}
	f, err := parentTree.File(clean)
	if err != nil {
		return []byte{}, "(new file)", rightLabel, true
	}
	r, err := f.Reader()
	if err != nil {
		return []byte{}, "(new file)", rightLabel, true
	}
	defer r.Close()
	b, err := io.ReadAll(r)
	if err != nil {
		return []byte{}, "(new file)", rightLabel, true
	}
	return b, leftLabel, rightLabel, true
}

// ParentBlob returns the file content from the snapshot commit's first parent
// whenever relPath changed in this commit. For newly added files or root
// commits, data is empty and changed is true so the entire file diffs as added.
func (t *TreeFS) ParentBlob(relPath string) (data []byte, label string, changed bool) {
	data, leftLabel, _, changed := t.DiffBase(relPath)
	if !changed {
		return nil, "", false
	}
	if len(t.commit.ParentHashes) == 0 {
		return data, "root", true
	}
	parentHash := t.commit.ParentHashes[0].String()
	if len(parentHash) > 7 {
		parentHash = parentHash[:7]
	}
	_ = leftLabel
	return data, parentHash, true
}

// HeadDiffBaseForFile returns the tracked blob bytes plus human-readable labels
// (branch + commit message vs "uncommitted") for absPath inside a Git repository.
func HeadDiffBaseForFile(absPath string) (data []byte, leftLabel, rightLabel string, ok bool) {
	if absPath == "" {
		return nil, "", "", false
	}
	cleanAbs, err := filepath.Abs(absPath)
	if err != nil {
		return nil, "", "", false
	}
	repo, err := Open(filepath.Dir(cleanAbs))
	if err != nil || repo == nil || repo.repo == nil {
		return nil, "", "", false
	}
	rel, err := filepath.Rel(repo.Root(), cleanAbs)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
		return nil, "", "", false
	}
	relSlash := filepath.ToSlash(rel)
	if relSlash == ".git" || strings.HasPrefix(relSlash, ".git/") {
		return nil, "", "", false
	}
	headRef, err := repo.repo.Head()
	if err != nil {
		return nil, "", "", false
	}
	headCommit, err := repo.repo.CommitObject(headRef.Hash())
	if err != nil {
		return nil, "", "", false
	}
	headTree, err := headCommit.Tree()
	if err != nil {
		return nil, "", "", false
	}
	f, err := headTree.File(relSlash)
	if err != nil {
		return nil, "", "", false
	}
	r, err := f.Reader()
	if err != nil {
		return nil, "", "", false
	}
	defer r.Close()
	b, err := io.ReadAll(r)
	if err != nil {
		return nil, "", "", false
	}
	branch := ""
	if headRef.Name().IsBranch() {
		branch = headRef.Name().Short()
	}
	leftLabel = formatCommitDiffLabel(branch, headCommit.Hash.String(), headCommit.Message)
	return b, leftLabel, "uncommitted", true
}

// HeadBlobForFile returns the HEAD commit's blob bytes for absPath if absPath
// is a tracked file inside a Git repository.
func HeadBlobForFile(absPath string) ([]byte, bool) {
	b, _, _, ok := HeadDiffBaseForFile(absPath)
	return b, ok
}
