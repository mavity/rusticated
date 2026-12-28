package gitcore

import (
	"bufio"
	"bytes"
	"context"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/format/gitignore"
	"github.com/go-git/go-git/v5/plumbing/format/index"
	"github.com/go-git/go-git/v5/plumbing/object"
)

// DirChangeStatus computes per-entry Git change markers ('A', 'M', 'R') for the
// immediate entries of dir when dir is inside a Git repository (including linked
// worktrees and submodules). It uses the repository's HEAD tree, per-worktree
// index, and stat-cache fast path rather than a full-repo worktree.Status() walk,
// and honors ctx cancellation throughout.
//
// Returns (nil, nil) when dir is outside a Git repository, inside .git/, or bare.
func DirChangeStatus(ctx context.Context, dir string, entryNames []string) (map[string]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if strings.TrimSpace(dir) == "" {
		return nil, nil
	}

	repo, err := Open(dir)
	if err != nil || repo.IsBare() {
		return nil, nil
	}

	absDir, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	relDir, err := filepath.Rel(repo.Root(), filepath.Clean(absDir))
	if err != nil {
		return nil, nil
	}
	relDir = filepath.ToSlash(relDir)
	if relDir == "." {
		relDir = ""
	}
	if relDir == ".git" || strings.HasPrefix(relDir, ".git/") || strings.HasPrefix(relDir, "../") || relDir == ".." {
		return nil, nil
	}

	idx, err := repo.repo.Storer.Index()
	if err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	var headTree *object.Tree
	if headRef, err := repo.repo.Head(); err == nil {
		if c, err := repo.repo.CommitObject(headRef.Hash()); err == nil {
			headTree, _ = c.Tree()
		}
	}

	autocrlf := repoAutoCRLF(repo)

	// Index entries scoped to relDir.
	prefix := ""
	if relDir != "" {
		prefix = relDir + "/"
	}

	// Build HEAD hashes scoped to relDir (plus full index membership map).
	allIndexPaths := make(map[string]bool, len(idx.Entries))
	for _, e := range idx.Entries {
		allIndexPaths[e.Name] = true
	}

	headEntries := make(map[string]plumbing.Hash)
	if headTree != nil {
		var scopeTree *object.Tree
		if relDir == "" {
			scopeTree = headTree
		} else if sub, err := headTree.Tree(relDir); err == nil {
			scopeTree = sub
		}
		if scopeTree != nil {
			if err := collectTreeHashes(ctx, scopeTree, relDir, headEntries); err != nil {
				return nil, err
			}
		}
	}

	// Track immediate children of dir.
	result := make(map[string]byte)
	trackedChildren := make(map[string]bool)
	dirChanged := make(map[string]bool)
	dirIndexCount := make(map[string]int)

	type addedEntry struct {
		fullPath string
		child    string
		isDirect bool
		hash     plumbing.Hash
	}
	var stagedAdded []addedEntry

	// 1. Walk index entries under relDir: compare against HEAD (staged) and disk (worktree).
	for _, e := range idx.Entries {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if prefix != "" && !strings.HasPrefix(e.Name, prefix) {
			continue
		}
		rest := strings.TrimPrefix(e.Name, prefix)
		if rest == "" {
			continue
		}
		child := rest
		isDirect := true
		if slash := strings.IndexByte(rest, '/'); slash >= 0 {
			child = rest[:slash]
			isDirect = false
			dirIndexCount[child]++
		}
		trackedChildren[child] = true

		headHash, inHead := headEntries[e.Name]
		stagedStatus := byte(0)
		if !inHead {
			stagedStatus = 'A'
			stagedAdded = append(stagedAdded, addedEntry{
				fullPath: e.Name,
				child:    child,
				isDirect: isDirect,
				hash:     e.Hash,
			})
		} else if headHash != e.Hash {
			stagedStatus = 'M'
		}

		// Worktree check (submodule vs. regular file / symlink).
		worktreeChanged := false
		if e.Mode == filemode.Submodule {
			subPath := filepath.Join(repo.Root(), filepath.FromSlash(e.Name))
			worktreeChanged = submoduleIsDirty(ctx, subPath, e.Hash)
		} else {
			fullPath := filepath.Join(repo.Root(), filepath.FromSlash(e.Name))
			changed, err := indexEntryDiffersFromDisk(fullPath, e, autocrlf)
			if err == nil && changed {
				worktreeChanged = true
			}
		}

		if stagedStatus != 0 || worktreeChanged {
			if isDirect {
				if stagedStatus == 'A' {
					result[child] = 'A'
				} else {
					result[child] = 'M'
				}
			} else {
				dirChanged[child] = true
			}
		}
	}

	// 2. Check HEAD entries under relDir that were deleted from the index.
	headDeletedByHash := make(map[plumbing.Hash][]string)
	for hp, hHash := range headEntries {
		if allIndexPaths[hp] {
			continue
		}
		headDeletedByHash[hHash] = append(headDeletedByHash[hHash], hp)
		rest := strings.TrimPrefix(hp, prefix)
		if slash := strings.IndexByte(rest, '/'); slash >= 0 {
			dirChanged[rest[:slash]] = true
		}
	}

	// If there are staged additions and relDir != "", also inspect deleted HEAD
	// entries elsewhere in the repo so cross-directory renames are detected.
	if len(stagedAdded) > 0 && relDir != "" && headTree != nil {
		allHead := make(map[string]plumbing.Hash)
		if err := collectTreeHashes(ctx, headTree, "", allHead); err != nil {
			return nil, err
		}
		for hp, hHash := range allHead {
			if allIndexPaths[hp] {
				continue
			}
			if _, inScope := headEntries[hp]; inScope {
				continue
			}
			headDeletedByHash[hHash] = append(headDeletedByHash[hHash], hp)
		}
	}

	// 3. Upgrade staged additions to 'R' when their blob hash matches a deleted HEAD entry.
	type dirRenameInfo struct {
		fileCount int
		fromDirs  map[string]bool
	}
	dirRenames := make(map[string]*dirRenameInfo)

	for _, a := range stagedAdded {
		delPaths := headDeletedByHash[a.hash]
		if len(delPaths) == 0 {
			continue
		}
		fromName := delPaths[0]
		headDeletedByHash[a.hash] = delPaths[1:]

		if a.isDirect {
			result[a.child] = 'R'
		} else {
			childRel := a.child
			if relDir != "" {
				childRel = relDir + "/" + a.child
			}
			fromDir := path.Dir(fromName)
			if fromDir != "." && fromDir != childRel {
				info := dirRenames[a.child]
				if info == nil {
					info = &dirRenameInfo{fromDirs: make(map[string]bool)}
					dirRenames[a.child] = info
				}
				info.fileCount++
				info.fromDirs[fromDir] = true
			}
		}
	}

	// 4. Classify immediate subdirectories that contain changed descendants.
	for child := range dirChanged {
		if _, already := result[child]; already {
			continue
		}
		childRel := child
		if relDir != "" {
			childRel = relDir + "/" + child
		}
		existedInHead := false
		if headTree != nil {
			if _, err := headTree.Tree(childRel); err == nil {
				existedInHead = true
			}
		}
		if existedInHead {
			result[child] = 'M'
			continue
		}
		if info := dirRenames[child]; info != nil && len(info.fromDirs) == 1 {
			var srcDir string
			for d := range info.fromDirs {
				srcDir = d
			}
			srcStillTracked := false
			srcPrefix := srcDir + "/"
			for p := range allIndexPaths {
				if strings.HasPrefix(p, srcPrefix) {
					srcStillTracked = true
					break
				}
			}
			if !srcStillTracked && dirIndexCount[child] > 0 && info.fileCount == dirIndexCount[child] {
				result[child] = 'R'
				continue
			}
		}
		result[child] = 'A'
	}

	// 5. Check untracked entries in the current directory (respecting .gitignore, info/exclude, and core.excludesFile).
	if len(entryNames) > 0 {
		patterns := loadDirIgnorePatterns(repo, relDir)
		var matcher gitignore.Matcher
		if len(patterns) > 0 {
			matcher = gitignore.NewMatcher(patterns)
		}
		for _, name := range entryNames {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			if name == ".." || name == ".git" || trackedChildren[name] {
				continue
			}
			if _, set := result[name]; set {
				continue
			}
			full := filepath.Join(absDir, name)
			info, err := os.Lstat(full)
			if err != nil {
				continue
			}
			isSymlink := info.Mode()&os.ModeSymlink != 0
			isDir := info.IsDir() && !isSymlink
			relPath := name
			if relDir != "" {
				relPath = relDir + "/" + name
			}
			parts := strings.Split(relPath, "/")
			if matcher != nil && matcher.Match(parts, isDir) {
				continue
			}
			if isDir {
				if _, err := os.Lstat(filepath.Join(full, ".git")); err != nil {
					if !dirHasUntrackedContent(ctx, full, relPath, patterns) {
						continue
					}
				}
			}
			result[name] = 'A'
		}
	}

	return result, nil
}

func collectTreeHashes(ctx context.Context, tree *object.Tree, prefix string, out map[string]plumbing.Hash) error {
	for _, entry := range tree.Entries {
		if err := ctx.Err(); err != nil {
			return err
		}
		full := entry.Name
		if prefix != "" {
			full = prefix + "/" + entry.Name
		}
		if entry.Mode == filemode.Dir {
			sub, err := tree.Tree(entry.Name)
			if err != nil {
				continue
			}
			if err := collectTreeHashes(ctx, sub, full, out); err != nil {
				return err
			}
			continue
		}
		out[full] = entry.Hash
	}
	return nil
}

func repoAutoCRLF(repo *Repository) bool {
	val, found, err := repo.ConfigValue("core", "autocrlf")
	if err != nil || !found {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(val)) {
	case "true", "input":
		return true
	default:
		return false
	}
}

func indexEntryDiffersFromDisk(fullPath string, entry *index.Entry, autocrlf bool) (bool, error) {
	info, err := os.Lstat(fullPath)
	if err != nil {
		if os.IsNotExist(err) {
			return true, nil
		}
		return false, err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		if entry.Mode != filemode.Symlink {
			return true, nil
		}
		target, err := os.Readlink(fullPath)
		if err != nil {
			return false, err
		}
		if os.PathSeparator == '\\' {
			target = filepath.ToSlash(target)
		}
		h := plumbing.ComputeHash(plumbing.BlobObject, []byte(target))
		return h != entry.Hash, nil
	}
	if info.IsDir() {
		return true, nil
	}
	// Stat-cache fast path: matching size and mtime means clean without reading bytes.
	if info.Size() >= 0 && info.Size() < (1<<32) &&
		uint64(info.Size()) == uint64(entry.Size) &&
		!entry.ModifiedAt.IsZero() &&
		info.ModTime().Truncate(time.Second).Equal(entry.ModifiedAt.Truncate(time.Second)) {
		return false, nil
	}

	data, err := os.ReadFile(fullPath)
	if err != nil {
		return false, err
	}
	if entry.Mode != filemode.Symlink && autocrlf && !isBinary(data) {
		data = bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
	}
	h := plumbing.ComputeHash(plumbing.BlobObject, data)
	return h != entry.Hash, nil
}

func submoduleIsDirty(ctx context.Context, subPath string, expectedCommit plumbing.Hash) bool {
	if ctx.Err() != nil {
		return false
	}
	subRepo, err := openWithCacheSize(subPath, 0)
	if err != nil || subRepo.IsBare() {
		return false
	}
	headRef, err := subRepo.repo.Head()
	if err != nil {
		return false
	}
	if headRef.Hash() != expectedCommit {
		return true
	}
	return repoHasTrackedChanges(ctx, subRepo)
}

func repoHasTrackedChanges(ctx context.Context, repo *Repository) bool {
	idx, err := repo.repo.Storer.Index()
	if err != nil {
		return false
	}
	var headTree *object.Tree
	if headRef, err := repo.repo.Head(); err == nil {
		if c, err := repo.repo.CommitObject(headRef.Hash()); err == nil {
			headTree, _ = c.Tree()
		}
	}
	headEntries := make(map[string]plumbing.Hash)
	if headTree != nil {
		if err := collectTreeHashes(ctx, headTree, "", headEntries); err != nil {
			return false
		}
	}
	if len(idx.Entries) != len(headEntries) {
		return true
	}
	autocrlf := repoAutoCRLF(repo)
	for _, e := range idx.Entries {
		if ctx.Err() != nil {
			return false
		}
		if h, ok := headEntries[e.Name]; !ok || h != e.Hash {
			return true
		}
		if e.Mode == filemode.Submodule {
			continue
		}
		full := filepath.Join(repo.Root(), filepath.FromSlash(e.Name))
		changed, err := indexEntryDiffersFromDisk(full, e, autocrlf)
		if err == nil && changed {
			return true
		}
	}
	return false
}

func commonGitDir(repo *Repository) (string, error) {
	gitDir, err := repo.gitDir()
	if err != nil || gitDir == "" {
		return gitDir, err
	}
	data, err := os.ReadFile(filepath.Join(gitDir, "commondir"))
	if err != nil {
		return gitDir, nil
	}
	rel := strings.TrimSpace(string(data))
	if rel == "" {
		return gitDir, nil
	}
	if !filepath.IsAbs(rel) {
		rel = filepath.Join(gitDir, rel)
	}
	return filepath.Clean(rel), nil
}

func resolveExcludesFile(repo *Repository) string {
	val, found, err := repo.ConfigValue("core", "excludesfile")
	if err == nil && found && strings.TrimSpace(val) != "" {
		p := strings.TrimSpace(val)
		if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
			if home, herr := os.UserHomeDir(); herr == nil && home != "" {
				return filepath.Join(home, p[2:])
			}
		}
		return p
	}
	if xdg := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME")); xdg != "" {
		return filepath.Join(xdg, "git", "ignore")
	}
	if home, herr := os.UserHomeDir(); herr == nil && home != "" {
		return filepath.Join(home, ".config", "git", "ignore")
	}
	return ""
}

func loadDirIgnorePatterns(repo *Repository, relDir string) []gitignore.Pattern {
	var patterns []gitignore.Pattern

	// 1. core.excludesFile (lowest priority).
	if ef := resolveExcludesFile(repo); ef != "" {
		patterns = appendIgnoreFile(patterns, ef, nil)
	}

	// 2. .git/info/exclude (from common git dir when in a linked worktree).
	if gitDir, err := commonGitDir(repo); err == nil && gitDir != "" {
		patterns = appendIgnoreFile(patterns, filepath.Join(gitDir, "info", "exclude"), nil)
	}

	// 3. .gitignore along the ancestor chain from repo root down to relDir.
	patterns = appendIgnoreFile(patterns, filepath.Join(repo.Root(), ".gitignore"), nil)
	if relDir != "" {
		parts := strings.Split(relDir, "/")
		cur := repo.Root()
		for i, part := range parts {
			cur = filepath.Join(cur, part)
			patterns = appendIgnoreFile(patterns, filepath.Join(cur, ".gitignore"), parts[:i+1])
		}
	}

	return patterns
}

// repoChangeCounts computes added (including untracked non-ignored files),
// modified, and deleted file counts for repo using the HEAD tree, index, and
// stat-cache fast path (skipping ignored build directories).
func repoChangeCounts(ctx context.Context, repo *Repository) (added, modified, deleted int) {
	if repo == nil || repo.IsBare() || ctx.Err() != nil {
		return 0, 0, 0
	}
	idx, err := repo.repo.Storer.Index()
	if err != nil {
		return 0, 0, 0
	}
	var headTree *object.Tree
	if headRef, err := repo.repo.Head(); err == nil {
		if c, err := repo.repo.CommitObject(headRef.Hash()); err == nil {
			headTree, _ = c.Tree()
		}
	}
	headEntries := make(map[string]plumbing.Hash)
	if headTree != nil {
		if err := collectTreeHashes(ctx, headTree, "", headEntries); err != nil {
			return 0, 0, 0
		}
	}

	indexPaths := make(map[string]bool, len(idx.Entries))
	autocrlf := repoAutoCRLF(repo)
	for _, e := range idx.Entries {
		if ctx.Err() != nil {
			return added, modified, deleted
		}
		indexPaths[e.Name] = true
		headHash, inHead := headEntries[e.Name]
		full := filepath.Join(repo.Root(), filepath.FromSlash(e.Name))
		if e.Mode == filemode.Submodule {
			if !inHead {
				added++
			} else if headHash != e.Hash || submoduleIsDirty(ctx, full, e.Hash) {
				modified++
			}
			continue
		}
		if _, statErr := os.Lstat(full); os.IsNotExist(statErr) {
			if inHead {
				deleted++
			}
			continue
		}
		if !inHead {
			added++
			continue
		}
		if headHash != e.Hash {
			modified++
			continue
		}
		if changed, err := indexEntryDiffersFromDisk(full, e, autocrlf); err == nil && changed {
			modified++
		}
	}
	for p := range headEntries {
		if !indexPaths[p] {
			deleted++
		}
	}

	patterns := loadDirIgnorePatterns(repo, "")
	added += countUntrackedFiles(ctx, repo.Root(), "", indexPaths, patterns)
	return added, modified, deleted
}

func countUntrackedFiles(ctx context.Context, absDir, relDir string, indexPaths map[string]bool, inherited []gitignore.Pattern) int {
	if ctx.Err() != nil {
		return 0
	}
	entries, err := os.ReadDir(absDir)
	if err != nil || len(entries) == 0 {
		return 0
	}
	patterns := inherited
	for _, e := range entries {
		if e.Name() == ".gitignore" && !e.IsDir() {
			next := make([]gitignore.Pattern, len(inherited))
			copy(next, inherited)
			var domain []string
			if relDir != "" {
				domain = strings.Split(relDir, "/")
			}
			patterns = appendIgnoreFile(next, filepath.Join(absDir, ".gitignore"), domain)
			break
		}
	}
	var matcher gitignore.Matcher
	if len(patterns) > 0 {
		matcher = gitignore.NewMatcher(patterns)
	}
	count := 0
	for _, e := range entries {
		if ctx.Err() != nil {
			return count
		}
		name := e.Name()
		if name == ".git" {
			continue
		}
		isSymlink := e.Type()&os.ModeSymlink != 0
		isDir := e.IsDir() && !isSymlink
		entryRel := name
		if relDir != "" {
			entryRel = relDir + "/" + name
		}
		if matcher != nil && matcher.Match(strings.Split(entryRel, "/"), isDir) {
			continue
		}
		if !isDir {
			if !indexPaths[entryRel] {
				count++
			}
			continue
		}
		entryAbs := filepath.Join(absDir, name)
		if _, err := os.Lstat(filepath.Join(entryAbs, ".git")); err == nil {
			if !indexPaths[entryRel] {
				count++
			}
			continue
		}
		count += countUntrackedFiles(ctx, entryAbs, entryRel, indexPaths, patterns)
	}
	return count
}

// dirHasUntrackedContent reports whether an untracked directory contains at
// least one non-ignored regular file, symlink, or nested Git repository,
// honoring nested .gitignore files and stopping on the first match.
func dirHasUntrackedContent(ctx context.Context, absDir, relDir string, inherited []gitignore.Pattern) bool {
	if ctx.Err() != nil {
		return false
	}
	entries, err := os.ReadDir(absDir)
	if err != nil || len(entries) == 0 {
		return false
	}
	patterns := inherited
	hasGitignore := false
	for _, e := range entries {
		if e.Name() == ".gitignore" && !e.IsDir() {
			hasGitignore = true
			break
		}
	}
	if hasGitignore {
		next := make([]gitignore.Pattern, len(inherited))
		copy(next, inherited)
		var domain []string
		if relDir != "" {
			domain = strings.Split(relDir, "/")
		}
		patterns = appendIgnoreFile(next, filepath.Join(absDir, ".gitignore"), domain)
	}
	var matcher gitignore.Matcher
	if len(patterns) > 0 {
		matcher = gitignore.NewMatcher(patterns)
	}
	for _, e := range entries {
		if ctx.Err() != nil {
			return false
		}
		name := e.Name()
		if name == ".git" {
			continue
		}
		isSymlink := e.Type()&os.ModeSymlink != 0
		isDir := e.IsDir() && !isSymlink
		entryRel := name
		if relDir != "" {
			entryRel = relDir + "/" + name
		}
		if matcher != nil && matcher.Match(strings.Split(entryRel, "/"), isDir) {
			continue
		}
		if !isDir {
			return true
		}
		entryAbs := filepath.Join(absDir, name)
		if _, err := os.Lstat(filepath.Join(entryAbs, ".git")); err == nil {
			return true
		}
		if dirHasUntrackedContent(ctx, entryAbs, entryRel, patterns) {
			return true
		}
	}
	return false
}

func appendIgnoreFile(patterns []gitignore.Pattern, filePath string, domain []string) []gitignore.Pattern {
	f, err := os.Open(filePath)
	if err != nil {
		return patterns
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimRight(scanner.Text(), "\r")
		if strings.TrimSpace(line) == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, `\#`) || strings.HasPrefix(line, `\!`) {
			line = line[1:]
		}
		patterns = append(patterns, gitignore.ParsePattern(line, domain))
	}
	return patterns
}
