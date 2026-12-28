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

// GraphCell represents one rendered rune in a commit graph prefix or date rail.
// FromColor and ToColor are palette indices (0 = main trunk, >0 = side branch).
// When FromColor != ToColor, renderers interpolate linearly using BlendT in [0, 1].
type GraphCell struct {
	Rune      rune
	FromColor int
	ToColor   int
	BlendT    float64
}

func solidGraphCell(rn rune, colorIdx int) GraphCell {
	return GraphCell{Rune: rn, FromColor: colorIdx, ToColor: colorIdx}
}

func graphCellsString(cells []GraphCell) string {
	if len(cells) == 0 {
		return ""
	}
	var b strings.Builder
	b.Grow(len(cells) * 3)
	for _, c := range cells {
		b.WriteRune(c.Rune)
	}
	return b.String()
}

// GraphRow represents one rendered row in the commit graph.
type GraphRow struct {
	Hash              string
	ShortHash         string
	Parents           []string
	AuthorName        string
	AuthorEmail       string
	Date              time.Time
	CommitterName     string
	CommitterEmail    string
	CommitterDate     time.Time
	Subject           string
	FullMessage       string
	Branches          []string
	Tags              []string
	IsHead            bool
	IsWorkingTree     bool
	DirtyCount        int
	Col               int
	ColorIdx          int
	OffshootFromColor int
	Glyph             GraphGlyph
	Prefix            string
	PrefixCells       []GraphCell
	DateHeader        string
	DateHeaderPrefix  string
	DateHeaderCells   []GraphCell
	ShowDateSpacer    bool
	JoinRowPrefix     string
	JoinRowCells      []GraphCell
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
	CommitterName  string
	CommitterEmail string
	CommitterDate  time.Time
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
	return RepoBadgeContext(context.Background(), path)
}

func RepoBadgeContext(ctx context.Context, path string) (RepoBadgeInfo, bool) {
	if ctx.Err() != nil {
		return RepoBadgeInfo{}, false
	}
	repo, err := Open(normalizeRepoStartPath(path))
	if err != nil {
		return RepoBadgeInfo{}, false
	}
	branch := repoBranchName(repo)
	added, modified, deleted := repoChangeCounts(ctx, repo)
	if ctx.Err() != nil {
		return RepoBadgeInfo{}, false
	}
	return RepoBadgeInfo{
		Branch:      branch,
		Uncommitted: added + modified + deleted,
		Added:       added,
		Modified:    modified,
		Deleted:     deleted,
	}, true
}

const maxInitialTagPeels = 128

type laneState struct {
	expectHash plumbing.Hash
	justOpened bool
	parentCol  int // originating lane for secondary parents (-1 if none)
	colorIdx   int
}

type pqCommit struct {
	hash   plumbing.Hash
	commit *object.Commit
}

type commitMaxHeap []pqCommit

func (h commitMaxHeap) Len() int { return len(h) }
func (h commitMaxHeap) Less(i, j int) bool {
	ti, tj := h[i].commit.Committer.When, h[j].commit.Committer.When
	if !ti.Equal(tj) {
		return ti.After(tj)
	}
	ai, aj := h[i].commit.Author.When, h[j].commit.Author.When
	if !ai.Equal(aj) {
		return ai.After(aj)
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
// topological order (child always before parent) and computes compact Unicode
// lane cells.
type GraphWalker struct {
	mu             sync.Mutex
	repo           *Repository
	headHash       plumbing.Hash
	branchesByHash map[plumbing.Hash][]string
	tagsByHash     map[plumbing.Hash][]string
	readyPQ        commitMaxHeap
	waiting        map[plumbing.Hash]*object.Commit
	pendingKids    map[plumbing.Hash]int
	discovered     map[plumbing.Hash]bool
	emitted        map[plumbing.Hash]bool
	lanes          []*laneState
	nextColorIdx   int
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
		waiting:        make(map[plumbing.Hash]*object.Commit),
		pendingKids:    make(map[plumbing.Hash]int),
		discovered:     make(map[plumbing.Hash]bool),
		emitted:        make(map[plumbing.Hash]bool),
	}

	if headRef, err := repo.repo.Head(); err == nil {
		if c, err := peelHashToCommit(repo.repo, headRef.Hash()); err == nil {
			w.headHash = c.Hash
			// Reserve lane 0 for HEAD's first-parent trunk (no pipe drawn until HEAD pops).
			w.lanes = []*laneState{{expectHash: c.Hash, justOpened: true, parentCol: -1, colorIdx: 0}}
			w.discover(c)
		}
	}

	if iter, err := repo.repo.References(); err == nil {
		defer iter.Close()
		tagPeels := 0
		_ = iter.ForEach(func(ref *plumbing.Reference) error {
			if ref.Type() != plumbing.HashReference {
				return nil
			}
			name := ref.Name()
			if !name.IsBranch() && !name.IsTag() {
				return nil
			}
			if name.IsTag() && tagPeels >= maxInitialTagPeels {
				return nil
			}
			c, err := peelHashToCommit(repo.repo, ref.Hash())
			if err != nil {
				return nil
			}
			if name.IsBranch() {
				w.branchesByHash[c.Hash] = append(w.branchesByHash[c.Hash], name.Short())
			} else if name.IsTag() {
				tagPeels++
				w.tagsByHash[c.Hash] = append(w.tagsByHash[c.Hash], name.Short())
			}
			w.discover(c)
			return nil
		})
	}

	// Move every discovered tip with zero unemitted children into readyPQ.
	for h, c := range w.waiting {
		if w.pendingKids[h] == 0 {
			delete(w.waiting, h)
			heap.Push(&w.readyPQ, pqCommit{hash: h, commit: c})
		}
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
	return (!w.workingAdded && w.dirtyCount > 0) || len(w.readyPQ) > 0 || len(w.waiting) > 0
}

// discover records commit c in the topological frontier without emitting it.
// Every parent of c has its pending-child count incremented so no parent can
// be emitted before c.
func (w *GraphWalker) discover(c *object.Commit) {
	if c == nil || w.discovered[c.Hash] || w.emitted[c.Hash] {
		return
	}
	w.discovered[c.Hash] = true
	for _, ph := range c.ParentHashes {
		if !w.emitted[ph] {
			w.pendingKids[ph]++
		}
	}
	w.waiting[c.Hash] = c
}

func (w *GraphWalker) popNextCommit() (pqCommit, bool) {
	for len(w.readyPQ) > 0 {
		item := heap.Pop(&w.readyPQ).(pqCommit)
		if w.emitted[item.hash] {
			continue
		}
		if w.pendingKids[item.hash] > 0 {
			w.waiting[item.hash] = item.commit
			continue
		}
		return item, true
	}
	if len(w.waiting) == 0 {
		return pqCommit{}, false
	}
	// Fallback only if a malformed/cyclic graph leaves no zero-indegree commit.
	var best pqCommit
	for h, c := range w.waiting {
		if best.commit == nil || c.Committer.When.After(best.commit.Committer.When) ||
			(c.Committer.When.Equal(best.commit.Committer.When) && h.String() > best.hash.String()) {
			best = pqCommit{hash: h, commit: c}
		}
	}
	delete(w.waiting, best.hash)
	return best, true
}

// LoadNext returns up to limit additional GraphRows.
func (w *GraphWalker) LoadNext(limit int) []GraphRow {
	if w == nil || limit <= 0 {
		return nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()

	rows := make([]GraphRow, 0, min(limit, len(w.readyPQ)+len(w.waiting)+1))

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

	for len(rows) < limit {
		item, ok := w.popNextCommit()
		if !ok {
			break
		}
		if w.emitted[item.hash] {
			continue
		}
		w.emitted[item.hash] = true
		c := item.commit

		// Release parents in topological order: decrement each parent's pending
		// child count and push it to readyPQ once all discovered children are emitted.
		for _, ph := range c.ParentHashes {
			if w.emitted[ph] {
				continue
			}
			if w.pendingKids[ph] > 0 {
				w.pendingKids[ph]--
			}
			if !w.discovered[ph] {
				if pc, err := w.repo.repo.CommitObject(ph); err == nil {
					w.discover(pc)
				}
			}
			if w.pendingKids[ph] == 0 {
				if pc, inWait := w.waiting[ph]; inWait {
					delete(w.waiting, ph)
					heap.Push(&w.readyPQ, pqCommit{hash: ph, commit: pc})
				}
			}
		}

		// Step 1: Snapshot active lanes entering this row.
		before := snapshotLanes(w.lanes)

		// Date header check using local calendar date.
		dateKey := c.Author.When.Local().Format("2006-01-02")
		dateHeader := ""
		dateHeaderPrefix := ""
		var dateHeaderCells []GraphCell
		showDateSpacer := false
		if dateKey != w.prevDateKey {
			activeCells := buildActivePipeCells(before)
			dateHeader = c.Author.When.Local().Format("2 Jan 2006")
			if w.prevDateKey != "" && len(activeCells) > 0 {
				dateHeaderCells = activeCells
				dateHeaderPrefix = graphCellsString(activeCells)
				showDateSpacer = true
			}
			w.prevDateKey = dateKey
		}

		// Step 2: Compute lane transition (strictly O(L), no ancestor lookahead).
		col := -1
		for li, l := range w.lanes {
			if l != nil && l.expectHash == c.Hash {
				col = li
				break
			}
		}

		hasUp := false
		openFrom := -1
		if col == -1 {
			col = allocLane(&w.lanes, &laneState{
				expectHash: c.Hash,
				parentCol:  -1,
			})
			if col > 0 {
				w.nextColorIdx++
				w.lanes[col].colorIdx = w.nextColorIdx
			}
		} else if w.lanes[col].justOpened {
			openFrom = w.lanes[col].parentCol
			w.lanes[col].justOpened = false
			w.lanes[col].parentCol = -1
		} else {
			hasUp = true
		}
		commitColor := w.lanes[col].colorIdx

		parents := c.ParentHashes
		isRoot := len(parents) == 0
		isMerge := len(parents) > 1

		// Clear duplicate lanes converging onto this same commit and collect active
		// converging lanes so a visible bend/join row is emitted above this commit.
		var converged []int
		for li := col + 1; li < len(w.lanes); li++ {
			if w.lanes[li] != nil && w.lanes[li].expectHash == c.Hash {
				if isLaneActive(before, li) {
					converged = append(converged, li)
				}
				w.lanes[li] = nil
			}
		}
		joinRowCells := buildJoinRowCells(before, col, commitColor, converged)

		closeFrom := -1
		if isRoot || w.emitted[parents[0]] {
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
				closeFrom = existingParentLane
				w.lanes[col] = nil
			} else {
				w.lanes[col].expectHash = firstParent
				w.lanes[col].justOpened = false
				w.lanes[col].parentCol = -1
			}

			for _, sp := range parents[1:] {
				if w.emitted[sp] {
					continue
				}
				found := false
				for _, l := range w.lanes {
					if l != nil && l.expectHash == sp {
						found = true
						break
					}
				}
				if !found {
					newCol := allocLane(&w.lanes, &laneState{
						expectHash: sp,
						justOpened: true,
						parentCol:  col,
					})
					if newCol > 0 {
						w.nextColorIdx++
						w.lanes[newCol].colorIdx = w.nextColorIdx
					}
				}
			}
		}

		for len(w.lanes) > 0 && w.lanes[len(w.lanes)-1] == nil {
			w.lanes = w.lanes[:len(w.lanes)-1]
		}

		hasDown := col < len(w.lanes) && w.lanes[col] != nil
		bridgeFrom := -1
		if closeFrom >= 0 {
			bridgeFrom = closeFrom
		} else if openFrom >= 0 && openFrom < col {
			bridgeFrom = openFrom
		}
		offshootFromColor := commitColor
		if bridgeFrom >= 0 && bridgeFrom < len(before) && before[bridgeFrom] != nil {
			offshootFromColor = before[bridgeFrom].colorIdx
		} else if col > 0 && col-1 < len(before) && before[col-1] != nil {
			offshootFromColor = before[col-1].colorIdx
		}

		// Step 3: Emit structured []GraphCell prefix.
		glyph, prefixCells := buildCommitPrefixCells(before, col, commitColor, bridgeFrom, offshootFromColor, hasUp, hasDown, isMerge)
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
			Hash:              hashStr,
			ShortHash:         shortHash,
			Parents:           parentStrs,
			AuthorName:        c.Author.Name,
			AuthorEmail:       c.Author.Email,
			Date:              c.Author.When,
			CommitterName:     c.Committer.Name,
			CommitterEmail:    c.Committer.Email,
			CommitterDate:     c.Committer.When,
			Subject:           firstCommitLine(c.Message),
			FullMessage:       strings.TrimRight(c.Message, "\r\n"),
			Branches:          append([]string(nil), w.branchesByHash[c.Hash]...),
			Tags:              append([]string(nil), w.tagsByHash[c.Hash]...),
			IsHead:            w.headHash != plumbing.ZeroHash && c.Hash == w.headHash,
			Col:               col,
			ColorIdx:          commitColor,
			OffshootFromColor: offshootFromColor,
			Glyph:             glyph,
			Prefix:            graphCellsString(prefixCells),
			PrefixCells:       prefixCells,
			DateHeader:        dateHeader,
			DateHeaderPrefix:  dateHeaderPrefix,
			DateHeaderCells:   dateHeaderCells,
			ShowDateSpacer:    showDateSpacer,
			JoinRowPrefix:     graphCellsString(joinRowCells),
			JoinRowCells:      joinRowCells,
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
		AuthorName:     c.Author.Name,
		AuthorEmail:    c.Author.Email,
		Date:           c.Author.When,
		CommitterName:  c.Committer.Name,
		CommitterEmail: c.Committer.Email,
		CommitterDate:  c.Committer.When,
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

func snapshotLanes(lanes []*laneState) []*laneState {
	snap := make([]*laneState, len(lanes))
	for i, l := range lanes {
		if l != nil {
			cp := *l
			snap[i] = &cp
		}
	}
	return snap
}

func buildActivePipeCells(lanes []*laneState) []GraphCell {
	last := -1
	for i, l := range lanes {
		if l != nil && !l.justOpened {
			last = i
		}
	}
	if last < 0 {
		return nil
	}
	cells := make([]GraphCell, 0, last*2+1)
	for i := 0; i <= last; i++ {
		if i > 0 {
			cells = append(cells, solidGraphCell(' ', 0))
		}
		if lanes[i] != nil && !lanes[i].justOpened {
			cells = append(cells, solidGraphCell('│', lanes[i].colorIdx))
		} else {
			cells = append(cells, solidGraphCell(' ', 0))
		}
	}
	return cells
}

func appendLeadPipeCells(cells []GraphCell, lanes []*laneState, count int) []GraphCell {
	for i := 0; i < count; i++ {
		if i < len(lanes) && lanes[i] != nil && !lanes[i].justOpened {
			cells = append(cells, solidGraphCell('│', lanes[i].colorIdx), solidGraphCell(' ', 0))
		} else {
			cells = append(cells, solidGraphCell(' ', 0), solidGraphCell(' ', 0))
		}
	}
	return cells
}

func isLaneActive(lanes []*laneState, idx int) bool {
	return idx >= 0 && idx < len(lanes) && lanes[idx] != nil && !lanes[idx].justOpened
}

func buildJoinRowCells(before []*laneState, col, commitColor int, converged []int) []GraphCell {
	if len(converged) == 0 {
		return nil
	}
	maxConv := converged[len(converged)-1]
	if maxConv <= col {
		return nil
	}
	convSet := make(map[int]bool, len(converged))
	for _, li := range converged {
		if li > col {
			convSet[li] = true
		}
	}
	lastLane := maxConv
	for i := maxConv + 1; i < len(before); i++ {
		if isLaneActive(before, i) {
			lastLane = i
		}
	}

	endColor := commitColor
	if maxConv < len(before) && before[maxConv] != nil {
		endColor = before[maxConv].colorIdx
	}

	cells := make([]GraphCell, 0, lastLane*2+1)
	cells = appendLeadPipeCells(cells, before, col)

	startIdx := col * 2
	endIdx := maxConv * 2
	span := endIdx - startIdx

	startRune := '┝'
	if !isLaneActive(before, col) {
		startRune = '┍'
	}
	cells = append(cells, GraphCell{Rune: startRune, FromColor: commitColor, ToColor: endColor, BlendT: 0})

	for pos := startIdx + 1; pos <= endIdx; pos++ {
		t := float64(pos-startIdx) / float64(span)
		switch {
		case pos == endIdx:
			cells = append(cells, solidGraphCell('┙', endColor))
		case pos%2 == 0 && convSet[pos/2]:
			cIdx := endColor
			if pos/2 < len(before) && before[pos/2] != nil {
				cIdx = before[pos/2].colorIdx
			}
			cells = append(cells, solidGraphCell('┷', cIdx))
		case pos%2 == 0 && isLaneActive(before, pos/2):
			cells = append(cells, GraphCell{Rune: '┿', FromColor: commitColor, ToColor: endColor, BlendT: t})
		default:
			cells = append(cells, GraphCell{Rune: '━', FromColor: commitColor, ToColor: endColor, BlendT: t})
		}
	}

	for i := maxConv + 1; i <= lastLane; i++ {
		cells = append(cells, solidGraphCell(' ', 0))
		if isLaneActive(before, i) {
			cells = append(cells, solidGraphCell('│', before[i].colorIdx))
		} else {
			cells = append(cells, solidGraphCell(' ', 0))
		}
	}
	return cells
}

func buildCommitPrefixCells(before []*laneState, col, commitColor, bridgeFrom, bridgeFromColor int, hasUp, hasDown, isMerge bool) (GraphGlyph, []GraphCell) {
	if bridgeFrom >= 0 && bridgeFrom < col {
		cells := make([]GraphCell, 0, col*2+1)
		cells = appendLeadPipeCells(cells, before, bridgeFrom)
		startIdx := bridgeFrom * 2
		endIdx := col * 2
		span := endIdx - startIdx

		var glyph GraphGlyph
		var endRune rune
		switch {
		case !hasUp && !hasDown:
			glyph, endRune = GlyphOffshootSingle, '━'
		case !hasUp && hasDown:
			glyph, endRune = GlyphOffshootTop, '┯'
		default:
			glyph, endRune = GlyphOffshootBottom, '┷'
		}

		startRune := '┝'
		if !isLaneActive(before, bridgeFrom) {
			startRune = '┍'
		}

		for pos := startIdx; pos <= endIdx; pos++ {
			t := float64(pos-startIdx) / float64(span)
			switch {
			case pos == startIdx:
				cells = append(cells, GraphCell{Rune: startRune, FromColor: bridgeFromColor, ToColor: commitColor, BlendT: 0})
			case pos == endIdx:
				cells = append(cells, GraphCell{Rune: endRune, FromColor: bridgeFromColor, ToColor: commitColor, BlendT: 1})
			case pos%2 == 0 && isLaneActive(before, pos/2):
				cells = append(cells, GraphCell{Rune: '┿', FromColor: bridgeFromColor, ToColor: commitColor, BlendT: t})
			default:
				cells = append(cells, GraphCell{Rune: '━', FromColor: bridgeFromColor, ToColor: commitColor, BlendT: t})
			}
		}
		return glyph, cells
	}

	cells := make([]GraphCell, 0, col*2+1)
	cells = appendLeadPipeCells(cells, before, col)

	var glyph GraphGlyph
	var rn rune
	switch {
	case !hasUp && !hasDown:
		glyph, rn = GlyphRoot, '─'
	case hasUp && !hasDown:
		glyph, rn = GlyphRoot, '╰'
	case !hasUp && hasDown:
		if isMerge {
			glyph, rn = GlyphMerge, '╒'
		} else {
			glyph, rn = GlyphRegular, '┍'
		}
	default:
		if isMerge {
			glyph, rn = GlyphMerge, '╞'
		} else {
			glyph, rn = GlyphRegular, '┝'
		}
	}
	cells = append(cells, solidGraphCell(rn, commitColor))
	return glyph, cells
}

func firstCommitLine(msg string) string {
	msg = strings.TrimSpace(msg)
	if idx := strings.IndexAny(msg, "\r\n"); idx >= 0 {
		return msg[:idx]
	}
	return msg
}
