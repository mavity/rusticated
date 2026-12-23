package gitcore

import (
	"container/heap"
	"context"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
)

// GraphGlyph classifies the Unicode prefix glyph for a commit row.
type GraphGlyph uint8

const (
	GlyphRegular GraphGlyph = iota
	GlyphMerge
	GlyphRoot
	GlyphOffshootTop
	GlyphOffshootBottom
	GlyphOffshootSingle
	GlyphWorkingTree
)

// GraphRow represents one rendered row in the commit graph.
type GraphRow struct {
	Hash             string
	ShortHash        string
	Parents          []string
	AuthorName       string
	AuthorEmail      string
	Date             time.Time
	Subject          string
	FullMessage      string
	Branches         []string
	Tags             []string
	IsHead           bool
	IsWorkingTree    bool
	DirtyCount       int
	Col              int
	Glyph            GraphGlyph
	Prefix           string
	DateHeader       string
	DateHeaderPrefix string
	ShowDateSpacer   bool
}

// CommitFileChange summarizes a single file touched by a commit or the working tree.
type CommitFileChange struct {
	Path   string
	Status byte // 'A', 'M', 'D', 'R'
}

// CommitDetail holds full header metadata and changed files for the inspector pane.
type CommitDetail struct {
	Hash          string
	ShortHash     string
	Parents       []string
	AuthorName    string
	AuthorEmail   string
	Date          time.Time
	FullMessage   string
	Branches      []string
	Tags          []string
	IsWorkingTree bool
	Files         []CommitFileChange
}

// RepoBadgeInfo holds compact gateway state for a .git entry.
type RepoBadgeInfo struct {
	Branch      string
	Uncommitted int
	Added       int
	Modified    int
	Deleted     int
}

func normalizeRepoStartPath(path string) string {
	clean := filepath.Clean(path)
	if filepath.Base(clean) == ".git" {
		parent := filepath.Dir(clean)
		if parent != clean {
			return parent
		}
	}
	return clean
}

// RepoBranch returns the short current branch name (or short detached HEAD hash)
// for a repo at path without scanning working-tree or index changes.
func RepoBranch(path string) (string, bool) {
	repo, err := Open(normalizeRepoStartPath(path))
	if err != nil {
		return "", false
	}
	return repoBranchName(repo), true
}

func repoBranchName(repo *Repository) string {
	branch, _ := repo.CurrentBranch()
	if strings.HasPrefix(branch, "detached:") {
		h := strings.TrimPrefix(branch, "detached:")
		if len(h) > 7 {
			h = h[:7]
		}
		branch = h
	}
	if branch == "" {
		branch = "HEAD"
	}
	return branch
}

// RepoBadge returns compact branch and uncommitted-count state for a repo at path.
// It accepts either the repository root or the .git directory/file itself.
// Uncommitted count is kept fast: it never walks large ignored build trees on
// the stat worker path.
func RepoBadge(path string) (RepoBadgeInfo, bool) {
	repo, err := Open(normalizeRepoStartPath(path))
	if err != nil {
		return RepoBadgeInfo{}, false
	}
	branch := repoBranchName(repo)
	added, modified, deleted := repoChangeCounts(context.Background(), repo)
	return RepoBadgeInfo{
		Branch:      branch,
		Uncommitted: added + modified + deleted,
		Added:       added,
		Modified:    modified,
		Deleted:     deleted,
	}, true
}

type laneState struct {
	expectHash plumbing.Hash
	isOffshoot bool
	justOpened bool
}

type pqCommit struct {
	hash   plumbing.Hash
	commit *object.Commit
}

type commitMaxHeap []pqCommit

func (h commitMaxHeap) Len() int { return len(h) }
func (h commitMaxHeap) Less(i, j int) bool {
	ti, tj := h[i].commit.Author.When, h[j].commit.Author.When
	if !ti.Equal(tj) {
		return ti.After(tj)
	}
	return h[i].hash.String() > h[j].hash.String()
}
func (h commitMaxHeap) Swap(i, j int) { h[i], h[j] = h[j], h[i] }
func (h *commitMaxHeap) Push(x any)   { *h = append(*h, x.(pqCommit)) }
func (h *commitMaxHeap) Pop() any {
	old := *h
	n := len(old)
	item := old[n-1]
	*h = old[:n-1]
	return item
}

// GraphWalker incrementally walks a repository's commit DAG in newest-first
// topological order and computes compact Unicode lane prefixes matching timew.
type GraphWalker struct {
	mu             sync.Mutex
	repo           *Repository
	headHash       plumbing.Hash
	branchesByHash map[plumbing.Hash][]string
	tagsByHash     map[plumbing.Hash][]string
	pq             commitMaxHeap
	queued         map[plumbing.Hash]bool
	emitted        map[plumbing.Hash]bool
	lanes          []*laneState
	prevDateKey    string
	dirtyCount     int
	workingAdded   bool
}

// OpenGraphWalker opens the repository at path and prepares an incremental commit graph walker.
func OpenGraphWalker(path string) (*GraphWalker, error) {
	repo, err := Open(normalizeRepoStartPath(path))
	if err != nil {
		return nil, err
	}
	return NewGraphWalker(repo)
}

// NewGraphWalker prepares an incremental commit graph walker for an open Repository.
func NewGraphWalker(repo *Repository) (*GraphWalker, error) {
	if repo == nil || repo.repo == nil {
		return nil, ErrRepositoryNotFound
	}
	w := &GraphWalker{
		repo:           repo,
		branchesByHash: make(map[plumbing.Hash][]string),
		tagsByHash:     make(map[plumbing.Hash][]string),
		queued:         make(map[plumbing.Hash]bool),
		emitted:        make(map[plumbing.Hash]bool),
	}

	if headRef, err := repo.repo.Head(); err == nil {
		if c, err := peelHashToCommit(repo.repo, headRef.Hash()); err == nil {
			w.headHash = c.Hash
			w.enqueue(c)
		}
	}

	if iter, err := repo.repo.References(); err == nil {
		defer iter.Close()
		_ = iter.ForEach(func(ref *plumbing.Reference) error {
			if ref.Type() != plumbing.HashReference {
				return nil
			}
			name := ref.Name()
			if !name.IsBranch() && !name.IsTag() {
				return nil
			}
			c, err := peelHashToCommit(repo.repo, ref.Hash())
			if err != nil {
				return nil
			}
			if name.IsBranch() {
				w.branchesByHash[c.Hash] = append(w.branchesByHash[c.Hash], name.Short())
			} else if name.IsTag() {
				w.tagsByHash[c.Hash] = append(w.tagsByHash[c.Hash], name.Short())
			}
			w.enqueue(c)
			return nil
		})
	}

	for h := range w.branchesByHash {
		sort.Strings(w.branchesByHash[h])
	}
	for h := range w.tagsByHash {
		sort.Strings(w.tagsByHash[h])
	}

	return w, nil
}

// Repository returns the underlying open Repository.
func (w *GraphWalker) Repository() *Repository {
	if w == nil {
		return nil
	}
	return w.repo
}

// Root returns the repository working tree root (or .git dir for bare repos).
func (w *GraphWalker) Root() string {
	if w == nil || w.repo == nil {
		return ""
	}
	return w.repo.Root()
}

// HasMore reports whether additional commits remain to be emitted.
func (w *GraphWalker) HasMore() bool {
	if w == nil {
		return false
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	return (!w.workingAdded && w.dirtyCount > 0) || len(w.pq) > 0
}

func (w *GraphWalker) enqueue(c *object.Commit) {
	if c == nil || w.queued[c.Hash] || w.emitted[c.Hash] {
		return
	}
	w.queued[c.Hash] = true
	heap.Push(&w.pq, pqCommit{hash: c.Hash, commit: c})
}

// LoadNext returns up to limit additional GraphRows.
func (w *GraphWalker) LoadNext(limit int) []GraphRow {
	if w == nil || limit <= 0 {
		return nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()

	rows := make([]GraphRow, 0, min(limit, len(w.pq)+1))

	if !w.workingAdded && w.dirtyCount > 0 {
		w.workingAdded = true
		label := fmt.Sprintf("Working tree (%d uncommitted)", w.dirtyCount)
		rows = append(rows, GraphRow{
			IsWorkingTree: true,
			DirtyCount:    w.dirtyCount,
			Glyph:         GlyphWorkingTree,
			Prefix:        "*",
			Subject:       label,
		})
		if len(rows) >= limit {
			return rows
		}
	}

	for len(rows) < limit && len(w.pq) > 0 {
		item := heap.Pop(&w.pq).(pqCommit)
		if w.emitted[item.hash] {
			continue
		}
		w.emitted[item.hash] = true
		c := item.commit

		// Enqueue parents immediately so future pops remain timestamp-ordered.
		for _, ph := range c.ParentHashes {
			if pc, err := w.repo.repo.CommitObject(ph); err == nil {
				w.enqueue(pc)
			}
		}

		// Find lane expecting this commit, or allocate a new one.
		col := -1
		for li, l := range w.lanes {
			if l != nil && l.expectHash == c.Hash {
				col = li
				break
			}
		}

		// Date header check using local calendar date.
		dateKey := c.Author.When.Local().Format("2006-01-02")
		dateHeader := ""
		dateHeaderPrefix := ""
		showDateSpacer := false
		if dateKey != w.prevDateKey {
			pipeLimit := col
			if pipeLimit < 0 {
				pipeLimit = len(w.lanes)
				for li, l := range w.lanes {
					if l == nil {
						pipeLimit = li
						break
					}
				}
			}
			activePipes := formatActivePipes(w.lanes, pipeLimit)
			dateHeader = c.Author.When.Local().Format("2 Jan 2006")
			if w.prevDateKey != "" && activePipes != "" {
				dateHeaderPrefix = activePipes
				showDateSpacer = true
			}
			w.prevDateKey = dateKey
		}

		isOffshootTop := false
		isTip := false
		if col == -1 {
			isTip = true
			col = allocLane(&w.lanes, &laneState{
				expectHash: c.Hash,
				isOffshoot: len(w.lanes) > 0,
				justOpened: false,
			})
		} else {
			isOffshootTop = col > 0 && w.lanes[col].justOpened
			w.lanes[col].justOpened = false
		}

		parents := c.ParentHashes
		isRoot := len(parents) == 0
		isMerge := len(parents) > 1
		isOffshootBottom := false

		// Clear duplicate lanes expecting this same commit (merge convergence).
		for li := col + 1; li < len(w.lanes); li++ {
			if w.lanes[li] != nil && w.lanes[li].expectHash == c.Hash {
				w.lanes[li] = nil
			}
		}

		if isRoot {
			w.lanes[col] = nil
		} else {
			firstParent := parents[0]
			existingParentLane := -1
			for li, l := range w.lanes {
				if li != col && l != nil && l.expectHash == firstParent {
					existingParentLane = li
					break
				}
			}
			if existingParentLane != -1 && col > existingParentLane {
				isOffshootBottom = true
				w.lanes[col] = nil
			} else {
				w.lanes[col].expectHash = firstParent
				w.lanes[col].isOffshoot = col > 0
				w.lanes[col].justOpened = false
			}

			for _, sp := range parents[1:] {
				found := false
				for _, l := range w.lanes {
					if l != nil && l.expectHash == sp {
						found = true
						break
					}
				}
				if !found {
					allocLane(&w.lanes, &laneState{
						expectHash: sp,
						isOffshoot: true,
						justOpened: true,
					})
				}
			}
		}

		for len(w.lanes) > 0 && w.lanes[len(w.lanes)-1] == nil {
			w.lanes = w.lanes[:len(w.lanes)-1]
		}

		glyph, prefix := renderCommitGlyph(w.lanes, col, isRoot, isMerge, isTip, isOffshootTop, isOffshootBottom)
		hashStr := c.Hash.String()
		shortHash := hashStr
		if len(shortHash) > 7 {
			shortHash = shortHash[:7]
		}
		parentStrs := make([]string, len(parents))
		for i, p := range parents {
			parentStrs[i] = p.String()
		}

		rows = append(rows, GraphRow{
			Hash:             hashStr,
			ShortHash:        shortHash,
			Parents:          parentStrs,
			AuthorName:       c.Author.Name,
			AuthorEmail:      c.Author.Email,
			Date:             c.Author.When,
			Subject:          firstCommitLine(c.Message),
			FullMessage:      strings.TrimRight(c.Message, "\r\n"),
			Branches:         append([]string(nil), w.branchesByHash[c.Hash]...),
			Tags:             append([]string(nil), w.tagsByHash[c.Hash]...),
			IsHead:           w.headHash != plumbing.ZeroHash && c.Hash == w.headHash,
			Col:              col,
			Glyph:            glyph,
			Prefix:           prefix,
			DateHeader:       dateHeader,
			DateHeaderPrefix: dateHeaderPrefix,
			ShowDateSpacer:   showDateSpacer,
		})
	}

	return rows
}

// Detail returns full commit metadata and changed file list for row.
func (w *GraphWalker) Detail(row GraphRow) (CommitDetail, error) {
	return w.DetailContext(context.Background(), row)
}

// DetailContext returns full commit metadata and changed file list for row,
// respecting ctx cancellation during tree diffing.
func (w *GraphWalker) DetailContext(ctx context.Context, row GraphRow) (CommitDetail, error) {
	if w == nil || w.repo == nil {
		return CommitDetail{}, ErrRepositoryNotFound
	}
	if err := ctx.Err(); err != nil {
		return CommitDetail{}, err
	}
	if row.IsWorkingTree {
		entries, err := w.repo.Status()
		if err != nil {
			return CommitDetail{}, err
		}
		files := make([]CommitFileChange, 0, len(entries))
		for _, e := range entries {
			st := byte('M')
			switch {
			case e.IndexStatus == 'A' || e.WorktreeStatus == 'A' || (e.IndexStatus == '?' && e.WorktreeStatus == '?'):
				st = 'A'
			case e.IndexStatus == 'D' || e.WorktreeStatus == 'D':
				st = 'D'
			case e.IndexStatus == 'R' || e.WorktreeStatus == 'R':
				st = 'R'
			}
			files = append(files, CommitFileChange{Path: e.Path, Status: st})
		}
		sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
		return CommitDetail{
			IsWorkingTree: true,
			FullMessage:   fmt.Sprintf("Working tree changes (%d files)", len(files)),
			Files:         files,
		}, nil
	}

	hash := plumbing.NewHash(row.Hash)
	c, err := w.repo.repo.CommitObject(hash)
	if err != nil {
		return CommitDetail{}, err
	}

	detail := CommitDetail{
		Hash:        row.Hash,
		ShortHash:   row.ShortHash,
		Parents:     append([]string(nil), row.Parents...),
		AuthorName:  c.Author.Name,
		AuthorEmail: c.Author.Email,
		Date:        c.Author.When,
		FullMessage: strings.TrimRight(c.Message, "\r\n"),
		Branches:    append([]string(nil), row.Branches...),
		Tags:        append([]string(nil), row.Tags...),
	}

	newTree, err := c.Tree()
	if err != nil {
		return detail, nil
	}
	var oldTree *object.Tree
	if len(c.ParentHashes) > 0 {
		if parent, perr := w.repo.repo.CommitObject(c.ParentHashes[0]); perr == nil {
			oldTree, _ = parent.Tree()
		}
	}

	changes, err := object.DiffTreeWithOptions(ctx, oldTree, newTree, nil)
	if err != nil {
		if ctx.Err() != nil {
			return CommitDetail{}, ctx.Err()
		}
		return detail, nil
	}
	files := make([]CommitFileChange, 0, len(changes))
	for _, ch := range changes {
		st := byte('M')
		path := ch.To.Name
		switch {
		case ch.From.Name == "" && ch.To.Name != "":
			st = 'A'
		case ch.From.Name != "" && ch.To.Name == "":
			st = 'D'
			path = ch.From.Name
		case ch.From.Name != ch.To.Name:
			st = 'R'
		}
		files = append(files, CommitFileChange{Path: path, Status: st})
	}
	sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
	detail.Files = files
	return detail, nil
}

func peelHashToCommit(repo *git.Repository, h plumbing.Hash) (*object.Commit, error) {
	cur := h
	for i := 0; i < 10; i++ {
		if c, err := repo.CommitObject(cur); err == nil {
			return c, nil
		}
		if tagObj, err := repo.TagObject(cur); err == nil {
			cur = tagObj.Target
			continue
		}
		return nil, fmt.Errorf("object %s is not a commit or tag", cur.String())
	}
	return nil, fmt.Errorf("tag peeling depth exceeded for %s", h.String())
}

func allocLane(lanes *[]*laneState, st *laneState) int {
	for i, l := range *lanes {
		if l == nil {
			(*lanes)[i] = st
			return i
		}
	}
	*lanes = append(*lanes, st)
	return len(*lanes) - 1
}

func formatActivePipes(lanes []*laneState, maxLane int) string {
	last := -1
	limit := min(len(lanes)-1, maxLane)
	for i := 0; i <= limit; i++ {
		if lanes[i] != nil && !lanes[i].justOpened {
			last = i
		}
	}
	if last < 0 {
		return ""
	}
	var parts []string
	for i := 0; i <= last; i++ {
		if lanes[i] != nil && !lanes[i].justOpened {
			parts = append(parts, "│")
		} else {
			parts = append(parts, " ")
		}
	}
	return strings.Join(parts, " ")
}

func formatLeadPipes(lanes []*laneState, count int) string {
	var b strings.Builder
	for i := 0; i < count; i++ {
		if i < len(lanes) && lanes[i] != nil && !lanes[i].justOpened {
			b.WriteString("│ ")
		} else {
			b.WriteString("  ")
		}
	}
	return b.String()
}

func renderCommitGlyph(lanes []*laneState, col int, isRoot, isMerge, isTip, isOffshootTop, isOffshootBottom bool) (GraphGlyph, string) {
	if col == 0 {
		if isRoot && isTip {
			return GlyphRoot, "─"
		}
		if isRoot {
			return GlyphRoot, "╰"
		}
		if isTip {
			if isMerge {
				return GlyphMerge, "╒"
			}
			return GlyphRegular, "┍"
		}
		if isMerge {
			return GlyphMerge, "╞"
		}
		return GlyphRegular, "┝"
	}

	lead := formatLeadPipes(lanes, col-1)
	if (isOffshootTop || isTip) && isOffshootBottom {
		return GlyphOffshootSingle, lead + "┝━━"
	}
	if isOffshootTop {
		return GlyphOffshootTop, lead + "┝━┯"
	}
	if isOffshootBottom {
		return GlyphOffshootBottom, lead + "┝━┷"
	}

	leadFull := formatLeadPipes(lanes, col)
	if isRoot && isTip {
		return GlyphRoot, leadFull + "─"
	}
	if isRoot {
		return GlyphRoot, leadFull + "╰"
	}
	if isTip {
		if isMerge {
			return GlyphMerge, leadFull + "╒"
		}
		return GlyphRegular, leadFull + "┍"
	}
	if isMerge {
		return GlyphMerge, leadFull + "╞"
	}
	return GlyphRegular, leadFull + "┝"
}

func firstCommitLine(msg string) string {
	msg = strings.TrimSpace(msg)
	if idx := strings.IndexAny(msg, "\r\n"); idx >= 0 {
		return msg[:idx]
	}
	return msg
}
