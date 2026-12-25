package filemanager

import (
	"context"
	"fmt"
	"os"
	"path"
	"strings"
	"time"

	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

const (
	colorRed    terminal.Color = 0xFF5555
	colorDimDir terminal.Color = 0x8E9BB0
)

// PaneMode identifies what view a FilePaneWidget is currently displaying.
type PaneMode uint8

const (
	DirMode PaneMode = iota
	GitNavMode
	GitSnapshotMode
)

type detailResult struct {
	gen    uint64
	key    string
	detail gitcore.CommitDetail
	err    string
}

// GitNavigatorState holds the scrollable commit graph and inspector state for
// a pane in GitNavMode.
type GitNavigatorState struct {
	walker        *gitcore.GraphWalker
	repoRoot      string
	rows          []gitcore.GraphRow
	selectedIdx   int
	scrollOffset  int
	detail        gitcore.CommitDetail
	detailForKey  string
	detailLoading bool
	detailErr     string
	detailCache   map[string]gitcore.CommitDetail
	detailGen     uint64
	detailCancel  context.CancelFunc
	detailCh      chan detailResult
	detailDone    chan struct{}
	onDispatch    func(func())
	searchQuery       string
	filteredIdx       []int // indices into rows when searchQuery != ""
	pageSize          int
	loadingFailed     string
	inspectorFocused  bool
	inspectorIdx      int
	lastSplitVertical bool
}

// NewGitNavigator opens the repository at repoPath and loads the initial graph page.
func NewGitNavigator(repoPath string) (*GitNavigatorState, error) {
	walker, err := gitcore.OpenGraphWalker(repoPath)
	if err != nil {
		return nil, err
	}
	nav := &GitNavigatorState{
		walker:      walker,
		repoRoot:    walker.Root(),
		pageSize:    128,
		detailCache: make(map[string]gitcore.CommitDetail),
		detailCh:    make(chan detailResult, 4),
	}
	nav.loadMoreIfNeeded(0)
	if len(nav.rows) > 0 {
		nav.selectedIdx = 1 // land on HEAD/first commit; ".." sits at index 0
	}
	nav.refreshDetail()
	return nav, nil
}

// Close cancels any in-flight inspector diff work.
func (n *GitNavigatorState) Close() {
	if n == nil {
		return
	}
	if n.detailCancel != nil {
		n.detailCancel()
		n.detailCancel = nil
	}
}

// WaitDetail blocks until the currently pending detail lookup finishes or ctx expires.
func (n *GitNavigatorState) WaitDetail(ctx context.Context) error {
	if n == nil {
		return nil
	}
	n.drainDetail()
	done := n.detailDone
	if done == nil {
		return nil
	}
	select {
	case <-done:
		n.drainDetail()
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (n *GitNavigatorState) drainDetail() {
	if n == nil || n.detailCh == nil {
		return
	}
	for {
		select {
		case res := <-n.detailCh:
			n.applyDetailResult(res)
		default:
			return
		}
	}
}

func (n *GitNavigatorState) applyDetailResult(res detailResult) {
	if n == nil || res.gen != n.detailGen {
		return
	}
	n.detailLoading = false
	if res.err != "" {
		n.detailErr = res.err
		return
	}
	if n.detailCache == nil {
		n.detailCache = make(map[string]gitcore.CommitDetail)
	}
	n.detailCache[res.key] = res.detail
	n.detail = res.detail
	n.detailErr = ""
}

// Root returns the repository root directory.
func (n *GitNavigatorState) Root() string {
	if n == nil {
		return ""
	}
	return n.repoRoot
}

// Repository returns the underlying open gitcore.Repository.
func (n *GitNavigatorState) Repository() *gitcore.Repository {
	if n == nil || n.walker == nil {
		return nil
	}
	return n.walker.Repository()
}

// IsParentSelected reports whether the synthetic ".." row at the top of the
// Git Navigator is currently selected.
func (n *GitNavigatorState) IsParentSelected() bool {
	return n != nil && n.searchQuery == "" && n.selectedIdx == 0
}

// visibleCount returns the number of currently visible rows (respecting filter).
// When unfiltered, index 0 is the synthetic ".." exit row.
func (n *GitNavigatorState) visibleCount() int {
	if n == nil {
		return 0
	}
	if n.searchQuery != "" {
		return len(n.filteredIdx)
	}
	return len(n.rows) + 1
}

func (n *GitNavigatorState) rowAtVisible(visIdx int) (gitcore.GraphRow, bool) {
	if n == nil || visIdx < 0 {
		return gitcore.GraphRow{}, false
	}
	if n.searchQuery != "" {
		if visIdx >= len(n.filteredIdx) {
			return gitcore.GraphRow{}, false
		}
		return n.rows[n.filteredIdx[visIdx]], true
	}
	if visIdx == 0 {
		return gitcore.GraphRow{}, false
	}
	ri := visIdx - 1
	if ri >= len(n.rows) {
		return gitcore.GraphRow{}, false
	}
	return n.rows[ri], true
}

// SelectedRow returns the currently highlighted GraphRow.
func (n *GitNavigatorState) SelectedRow() (gitcore.GraphRow, bool) {
	if n == nil {
		return gitcore.GraphRow{}, false
	}
	return n.rowAtVisible(n.selectedIdx)
}

// Select moves selection to visible index idx, loading additional pages if needed.
func (n *GitNavigatorState) Select(idx int) {
	if n == nil {
		return
	}
	if idx < 0 {
		idx = 0
	}
	n.loadMoreIfNeeded(idx + 16)
	count := n.visibleCount()
	if count == 0 {
		n.selectedIdx = 0
		return
	}
	if idx >= count {
		idx = count - 1
	}
	n.selectedIdx = idx
	n.inspectorIdx = 0
	n.refreshDetail()
}

// InspectorFocused reports whether keyboard focus is currently inside the right-hand commit inspector.
func (n *GitNavigatorState) InspectorFocused() bool {
	return n != nil && n.inspectorFocused && n.lastSplitVertical
}

// SetInspectorFocused switches focus between the graph list and the right-hand commit inspector.
func (n *GitNavigatorState) SetInspectorFocused(v bool) {
	if n == nil {
		return
	}
	if v && !n.lastSplitVertical {
		return
	}
	n.inspectorFocused = v
	if v {
		n.clampInspectorIdx()
	}
}

// IsRightSplit reports whether the last rendered layout placed the commit inspector on the right.
func (n *GitNavigatorState) IsRightSplit() bool {
	return n != nil && n.lastSplitVertical
}

// InspectorFiles returns the commit's changed files in display column order (added, updated, deleted).
func (n *GitNavigatorState) InspectorFiles() []gitcore.CommitFileChange {
	if n == nil {
		return nil
	}
	var added, updated, deleted []gitcore.CommitFileChange
	for _, f := range n.detail.Files {
		switch f.Status {
		case 'A':
			added = append(added, f)
		case 'D':
			deleted = append(deleted, f)
		default:
			updated = append(updated, f)
		}
	}
	out := make([]gitcore.CommitFileChange, 0, len(n.detail.Files))
	out = append(out, added...)
	out = append(out, updated...)
	out = append(out, deleted...)
	return out
}

func (n *GitNavigatorState) clampInspectorIdx() {
	if n == nil {
		return
	}
	maxIdx := len(n.detail.Files) // 0 = metadata header, 1..N = files
	if n.inspectorIdx < 0 {
		n.inspectorIdx = 0
	}
	if n.inspectorIdx > maxIdx {
		n.inspectorIdx = maxIdx
	}
}

// MoveInspector moves selection within the right-hand commit inspector (0 = metadata, 1..N = changed files).
func (n *GitNavigatorState) MoveInspector(delta int) {
	if n == nil {
		return
	}
	n.inspectorIdx += delta
	n.clampInspectorIdx()
}

// SelectedInspectorFile returns the highlighted changed file when focused in the inspector.
func (n *GitNavigatorState) SelectedInspectorFile() (gitcore.CommitFileChange, bool) {
	if n == nil || !n.inspectorFocused || n.inspectorIdx <= 0 {
		return gitcore.CommitFileChange{}, false
	}
	files := n.InspectorFiles()
	idx := n.inspectorIdx - 1
	if idx < 0 || idx >= len(files) {
		return gitcore.CommitFileChange{}, false
	}
	return files[idx], true
}

// Move shifts selection by delta rows.
func (n *GitNavigatorState) Move(delta int) {
	if n == nil {
		return
	}
	n.Select(n.selectedIdx + delta)
}

// SelectByHash focuses the commit with the given full hash (loading pages if needed).
func (n *GitNavigatorState) SelectByHash(hash string) bool {
	if n == nil || hash == "" {
		return false
	}
	n.searchQuery = ""
	n.filteredIdx = nil
	for {
		for i, r := range n.rows {
			if r.Hash == hash {
				n.selectedIdx = i + 1 // account for synthetic ".." at visible index 0
				n.refreshDetail()
				return true
			}
		}
		if !n.walker.HasMore() {
			return false
		}
		before := len(n.rows)
		n.rows = append(n.rows, n.walker.LoadNext(n.pageSize)...)
		if len(n.rows) == before {
			return false
		}
	}
}

// SetSearchQuery filters visible rows case-insensitively across hash, refs, author, and subject.
func (n *GitNavigatorState) SetSearchQuery(query string) {
	if n == nil {
		return
	}
	q := strings.ToLower(strings.TrimSpace(query))
	n.searchQuery = q
	if q == "" {
		n.filteredIdx = nil
		if len(n.rows) > 0 {
			n.selectedIdx = 1
		} else {
			n.selectedIdx = 0
		}
		n.refreshDetail()
		return
	}
	var out []int
	for i, r := range n.rows {
		if strings.Contains(strings.ToLower(r.ShortHash), q) ||
			strings.Contains(strings.ToLower(r.Subject), q) ||
			strings.Contains(strings.ToLower(r.AuthorName), q) ||
			strings.Contains(strings.ToLower(strings.Join(r.Branches, " ")), q) ||
			strings.Contains(strings.ToLower(strings.Join(r.Tags, " ")), q) {
			out = append(out, i)
		}
	}
	n.filteredIdx = out
	n.selectedIdx = 0
	n.scrollOffset = 0
	n.refreshDetail()
}

func (n *GitNavigatorState) loadMoreIfNeeded(targetIdx int) {
	if n == nil || n.walker == nil || !n.walker.HasMore() {
		return
	}
	for n.walker.HasMore() && len(n.rows) <= targetIdx {
		before := len(n.rows)
		page := n.walker.LoadNext(n.pageSize)
		if len(page) == 0 {
			break
		}
		n.rows = append(n.rows, page...)
		if len(n.rows) == before {
			break
		}
	}
}

func (n *GitNavigatorState) rowKey(r gitcore.GraphRow) string {
	if r.IsWorkingTree {
		return "__working_tree__"
	}
	return r.Hash
}

func (n *GitNavigatorState) refreshDetail() {
	row, ok := n.SelectedRow()
	if !ok {
		if n.detailCancel != nil {
			n.detailCancel()
			n.detailCancel = nil
		}
		n.detailGen++
		n.detail = gitcore.CommitDetail{}
		n.detailForKey = ""
		n.detailErr = ""
		n.detailLoading = false
		return
	}
	key := n.rowKey(row)
	if key == n.detailForKey {
		return
	}
	n.detailForKey = key

	if n.detailCancel != nil {
		n.detailCancel()
		n.detailCancel = nil
	}
	n.detailGen++
	gen := n.detailGen

	// Instant cache hit when stepping back to a commit already inspected.
	if cached, hit := n.detailCache[key]; hit {
		n.detail = cached
		n.detailErr = ""
		n.detailLoading = false
		n.detailDone = nil
		return
	}

	// Populate header fields immediately from GraphRow while files diff runs async,
	// retaining previous files so the pane shows dull stale state instead of flashing.
	prevFiles := n.detail.Files
	n.detail = gitcore.CommitDetail{
		Hash:           row.Hash,
		ShortHash:      row.ShortHash,
		Parents:        append([]string(nil), row.Parents...),
		AuthorName:     row.AuthorName,
		AuthorEmail:    row.AuthorEmail,
		Date:           row.Date,
		CommitterName:  row.CommitterName,
		CommitterEmail: row.CommitterEmail,
		CommitterDate:  row.CommitterDate,
		FullMessage:    row.FullMessage,
		Branches:       append([]string(nil), row.Branches...),
		Tags:           append([]string(nil), row.Tags...),
		IsWorkingTree:  row.IsWorkingTree,
		Files:          prevFiles,
	}
	n.detailErr = ""
	n.detailLoading = true

	ctx, cancel := context.WithCancel(context.Background())
	n.detailCancel = cancel
	done := make(chan struct{})
	n.detailDone = done
	walker := n.walker
	dispatch := n.onDispatch
	ch := n.detailCh

	go func() {
		defer close(done)
		detail, err := walker.DetailContext(ctx, row)
		if ctx.Err() != nil {
			return
		}
		res := detailResult{gen: gen, key: key, detail: detail}
		if err != nil {
			res.err = err.Error()
		}
		if dispatch != nil {
			dispatch(func() {
				n.applyDetailResult(res)
			})
			return
		}
		select {
		case ch <- res:
		default:
		}
	}()
}

// ── Rendering (adaptive vertical / horizontal split) ──────────────────────────

var branchPalette = []terminal.Color{
	0x4CE896, // mint
	0xFFAE57, // amber
	0xC792EA, // orchid
	0xFF7B9C, // coral
	0x82AAFF, // sky
	0xC3E88D, // lime
}

func branchLineColor(idx int) terminal.Color {
	if idx <= 0 {
		return colorGray
	}
	return branchPalette[(idx-1)%len(branchPalette)]
}

func branchHashColor(idx int) terminal.Color {
	if idx <= 0 {
		return colorCyan
	}
	return branchPalette[(idx-1)%len(branchPalette)]
}

func branchBadgeColor(idx int, alt bool) terminal.Color {
	base := blendColor(branchLineColor(idx), 0xE8E8E8, 0.30)
	if alt {
		return blendColor(base, 0x000000, 0.14)
	}
	return base
}

func blendColor(c1, c2 terminal.Color, t float64) terminal.Color {
	if t <= 0 {
		return c1
	}
	if t >= 1 {
		return c2
	}
	r1, g1, b1 := float64((c1>>16)&0xFF), float64((c1>>8)&0xFF), float64(c1&0xFF)
	r2, g2, b2 := float64((c2>>16)&0xFF), float64((c2>>8)&0xFF), float64(c2&0xFF)
	r := uint32(r1 + (r2-r1)*t + 0.5)
	g := uint32(g1 + (g2-g1)*t + 0.5)
	b := uint32(b1 + (b2-b1)*t + 0.5)
	return terminal.Color((r << 16) | (g << 8) | b)
}

type graphDisplayLine struct {
	isHeader    bool
	isSpacer    bool
	isParent    bool
	rowIdx      int // visible row index for commit lines
	text        string
	prefixCells []gitcore.GraphCell
}

func buildGraphDisplayLines(nav *GitNavigatorState, startRow, maxRows, maxLines int) ([]graphDisplayLine, int) {
	lines := make([]graphDisplayLine, 0, maxLines)
	selLine := -1
	count := nav.visibleCount()
	for i := startRow; i < count && len(lines) < maxLines && (i-startRow) < maxRows; i++ {
		if i == 0 && nav.searchQuery == "" {
			if i == nav.selectedIdx {
				selLine = len(lines)
			}
			lines = append(lines, graphDisplayLine{isParent: true, rowIdx: 0})
			continue
		}
		r, ok := nav.rowAtVisible(i)
		if !ok {
			continue
		}
		if r.DateHeader != "" && nav.searchQuery == "" {
			if r.ShowDateSpacer {
				lines = append(lines, graphDisplayLine{isSpacer: true, prefixCells: r.DateHeaderCells})
				if len(lines) >= maxLines {
					break
				}
			}
			lines = append(lines, graphDisplayLine{isHeader: true, prefixCells: r.DateHeaderCells, text: r.DateHeader})
			if len(lines) >= maxLines {
				break
			}
		}
		if len(r.JoinRowCells) > 0 && nav.searchQuery == "" {
			lines = append(lines, graphDisplayLine{isSpacer: true, prefixCells: r.JoinRowCells})
			if len(lines) >= maxLines {
				break
			}
		}
		if i == nav.selectedIdx {
			selLine = len(lines)
		}
		lines = append(lines, graphDisplayLine{rowIdx: i})
	}
	return lines, selLine
}

func renderGitNavigator(width, height int, title string, focused bool, nav *GitNavigatorState, searching bool, searchText []rune, searchPos int) CellBuf {
	if nav != nil {
		nav.drainDetail()
	}
	buf := NewCellBuf(width, height)
	if width <= 0 || height <= 0 {
		return buf
	}
	renderPaneFrame(&buf, width, height, title, focused)
	if width < 4 || height < 4 || nav == nil {
		return buf
	}

	innerX, innerY := 1, 1
	innerW, innerH := width-2, height-2

	// Reserve bottom row for search bar or status hint.
	bodyH := innerH
	if searching && bodyH > 1 {
		bodyH--
	}

	vertical := innerW >= 88 || (innerW >= 62 && innerW >= bodyH*2)
	nav.lastSplitVertical = vertical
	if !vertical {
		nav.inspectorFocused = false
	}

	if vertical {
		leftW := (innerW * 58) / 100
		if leftW < 30 {
			leftW = min(30, innerW-1)
		}
		rightW := innerW - leftW - 1
		divX := innerX + leftW
		if buf.Get(divX, 0).Grapheme == "─" {
			buf.Set(divX, 0, makeCell('┬', colorGray, colorBlue, false))
		}
		if buf.Get(divX, height-1).Grapheme == "─" {
			buf.Set(divX, height-1, makeCell('┴', colorGray, colorBlue, false))
		}
		for y := 0; y < bodyH; y++ {
			buf.Set(divX, innerY+y, makeCell('│', colorGray, colorBlue, false))
		}
		renderGraphListPane(&buf, innerX, innerY, leftW, bodyH, nav, focused && !nav.inspectorFocused)
		if rightW > 0 {
			renderCommitInspectorPaneFocused(&buf, innerX+leftW+1, innerY, rightW, bodyH, nav, focused && nav.inspectorFocused)
		}
	} else {
		topH := (bodyH * 70) / 100
		if topH < 4 {
			topH = min(4, bodyH)
		}
		botH := bodyH - topH - 1
		if botH < 2 && bodyH >= 6 {
			botH = 2
			topH = bodyH - botH - 1
		}
		buf.Set(0, innerY+topH, makeCell('├', colorGray, colorBlue, false))
		buf.Set(width-1, innerY+topH, makeCell('┤', colorGray, colorBlue, false))
		for x := 0; x < innerW; x++ {
			buf.Set(innerX+x, innerY+topH, makeCell('─', colorGray, colorBlue, false))
		}
		renderGraphListPane(&buf, innerX, innerY, innerW, topH, nav, focused)
		if botH > 0 {
			renderCommitInspectorPaneFocused(&buf, innerX, innerY+topH+1, innerW, botH, nav, false)
		}
	}

	// Render compact hint on bottom border when not searching.
	if searching {
		renderPaneSearch(&buf, width, height, searchText, searchPos, nav.visibleCount() > 0)
	} else {
		hint := " Enter:snapshot  F4:edit  Esc:exit  Alt+type:filter "
		if nav.inspectorFocused {
			hint = " Enter:open/edit  F4:edit  Left/Esc:graph "
		} else if vertical {
			hint = " Enter:snapshot  Right:details  F4:edit  Esc:exit "
		}
		if runewidth.StringWidth(hint) < width-2 {
			drawClippedText(&buf, 2, height-1, width-4, hint, colorFadedMeta, colorBlue, false)
		}
	}
	return buf
}

func renderGraphListPane(buf *CellBuf, x, y, w, h int, nav *GitNavigatorState, focused bool) {
	if w <= 0 || h <= 0 {
		return
	}
	count := nav.visibleCount()
	if count == 0 {
		msg := "No commits"
		if nav.searchQuery != "" {
			msg = "No matching commits"
		}
		drawClippedText(buf, x, y, w, msg, colorGray, colorBlue, false)
		return
	}

	if nav.selectedIdx < nav.scrollOffset {
		nav.scrollOffset = nav.selectedIdx
	}
	// Ensure selected row is visible accounting for date header rows.
	for nav.scrollOffset < nav.selectedIdx {
		lines, selLine := buildGraphDisplayLines(nav, nav.scrollOffset, h+4, h)
		_ = lines
		if selLine >= 0 && selLine < h {
			break
		}
		nav.scrollOffset++
	}

	lines, _ := buildGraphDisplayLines(nav, nav.scrollOffset, h+4, h)
	prevBadgeColorIdx := -1
	prevBadgeAlt := false
	for dy, dl := range lines {
		rowY := y + dy
		if dl.isSpacer || dl.isHeader {
			prevBadgeColorIdx = -1
			prevBadgeAlt = false
			col := renderGraphCells(buf, x, rowY, x+w, dl.prefixCells, colorBlue, false, 0)
			if len(dl.prefixCells) > 0 && dl.isHeader && col < x+w {
				buf.Set(col, rowY, makeCell(' ', colorFadedMeta, colorBlue, false))
				col++
			}
			if dl.isHeader && dl.text != "" && col < x+w {
				drawClippedText(buf, col, rowY, x+w-col, dl.text, colorFadedMeta, colorBlue, false)
			}
			continue
		}
		if dl.isParent {
			prevBadgeColorIdx = -1
			prevBadgeAlt = false
			isSel := dl.rowIdx == nav.selectedIdx && focused
			bg := colorBlue
			fg := colorWhite
			if isSel {
				bg = colorYellow
				fg = colorDarkGray
				for cx := 0; cx < w; cx++ {
					buf.Set(x+cx, rowY, makeCell(' ', fg, bg, false))
				}
			}
			drawClippedText(buf, x, rowY, w, "..", fg, bg, false)
			continue
		}
		r, ok := nav.rowAtVisible(dl.rowIdx)
		if !ok {
			continue
		}
		isSel := dl.rowIdx == nav.selectedIdx && focused
		bg := colorBlue
		if isSel {
			bg = colorYellow
			for cx := 0; cx < w; cx++ {
				buf.Set(x+cx, rowY, makeCell(' ', colorNavy, bg, false))
			}
		}

		col := x
		maxX := x + w
		writeSeg := func(s string, fg terminal.Color, bold bool) {
			for _, rn := range s {
				rw := runewidth.RuneWidth(rn)
				if col+rw > maxX {
					return
				}
				buf.Set(col, rowY, makeCell(rn, fg, bg, bold))
				col += rw
			}
		}

		if r.IsWorkingTree {
			fg := colorGreen
			if isSel {
				fg = colorNavy
			}
			writeSeg("* ", fg, true)
			writeSeg(r.Subject, fg, isSel)
			continue
		}

		graphFG := colorGray
		hashFG := branchHashColor(r.ColorIdx)
		timeFG := colorFadedMeta
		subjFG := colorWhite
		if isSel {
			graphFG = colorDarkGray
			hashFG = colorNavy
			timeFG = colorDarkGray
			subjFG = colorNavy
		}

		col = renderGraphCells(buf, col, rowY, maxX, r.PrefixCells, bg, isSel, graphFG)
		if len(r.Branches) > 0 || len(r.Tags) > 0 {
			type refLabel struct {
				prefix string
				name   string
			}
			labels := make([]refLabel, 0, len(r.Branches)+len(r.Tags))
			for _, br := range r.Branches {
				labels = append(labels, refLabel{name: br})
			}
			for _, tag := range r.Tags {
				labels = append(labels, refLabel{prefix: "tag:", name: tag})
			}
			rowAlt := false
			if prevBadgeColorIdx == r.ColorIdx {
				rowAlt = !prevBadgeAlt
			}
			prevBadgeColorIdx = r.ColorIdx
			prevBadgeAlt = rowAlt
			for li, lbl := range labels {
				alt := rowAlt != (li%2 == 1)
				badgeBG := branchBadgeColor(r.ColorIdx, alt)
				prefixFG := blendColor(0x000000, badgeBG, 0.58)
				writeBadge := func(s string, fg terminal.Color) {
					for _, rn := range s {
						rw := runewidth.RuneWidth(rn)
						if col+rw > maxX {
							return
						}
						buf.Set(col, rowY, makeCell(rn, fg, badgeBG, false))
						col += rw
					}
				}
				writeBadge(" ", 0x000000)
				if lbl.prefix != "" {
					writeBadge(lbl.prefix, prefixFG)
				}
				writeBadge(lbl.name+" ", 0x000000)
			}
		} else {
			prevBadgeColorIdx = -1
			prevBadgeAlt = false
		}
		if col < maxX {
			buf.Set(col, rowY, makeCell(' ', graphFG, bg, false))
			col++
		}
		writeSeg(r.ShortHash+" ", hashFG, r.IsHead)
		if !r.Date.IsZero() {
			writeSeg(r.Date.Local().Format("15:04")+" ", timeFG, false)
		}
		writeSeg(r.Subject, subjFG, isSel || r.IsHead)
	}
}

func renderGraphCells(buf *CellBuf, x, rowY, maxX int, cells []gitcore.GraphCell, bg terminal.Color, override bool, overrideFG terminal.Color) int {
	col := x
	for _, c := range cells {
		rw := runewidth.RuneWidth(c.Rune)
		if col+rw > maxX {
			break
		}
		fg := overrideFG
		if !override {
			if c.FromColor == c.ToColor {
				fg = branchLineColor(c.FromColor)
			} else {
				fg = blendColor(branchLineColor(c.FromColor), branchLineColor(c.ToColor), c.BlendT)
			}
		}
		buf.Set(col, rowY, makeCell(c.Rune, fg, bg, false))
		col += rw
	}
	return col
}

func renderCommitInspectorPane(buf *CellBuf, x, y, w, h int, nav *GitNavigatorState) {
	renderCommitInspectorPaneFocused(buf, x, y, w, h, nav, false)
}

func renderCommitInspectorPaneFocused(buf *CellBuf, x, y, w, h int, nav *GitNavigatorState, inspectorFocused bool) {
	if w <= 0 || h <= 0 {
		return
	}
	if nav.IsParentSelected() {
		drawClippedText(buf, x, y, w, "..", colorWhite, colorBlue, true)
		if h > 1 {
			drawClippedText(buf, x, y+1, w, "Exit to "+nav.Root(), colorGray, colorBlue, false)
		}
		return
	}
	if nav.detailErr != "" {
		drawClippedText(buf, x, y, w, "error: "+nav.detailErr, colorRed, colorBlue, false)
		return
	}
	d := nav.detail
	rowY := y
	endY := y + h

	if !d.IsWorkingTree && d.Hash != "" {
		hashFG, hashBG := colorCyan, colorBlue
		if inspectorFocused && nav.inspectorIdx == 0 {
			hashFG, hashBG = colorNavy, colorYellow
			for cx := x; cx < x+w; cx++ {
				buf.Set(cx, rowY, makeCell(' ', hashFG, hashBG, false))
			}
		}
		drawClippedText(buf, x, rowY, w, d.Hash, hashFG, hashBG, true)
		rowY++
		if rowY < endY && d.AuthorName != "" {
			committerDiffers := d.CommitterName != "" &&
				(d.CommitterName != d.AuthorName ||
					d.CommitterEmail != d.AuthorEmail ||
					(!d.CommitterDate.IsZero() && !d.CommitterDate.Equal(d.Date)))
			if committerDiffers && rowY+2 < endY {
				drawCommitSignatureLine(buf, x, rowY, w, "ᵃ ", d.AuthorName, d.AuthorEmail, d.Date, colorGray)
				rowY++
				drawCommitSignatureLine(buf, x, rowY, w, "ᶜ ", d.CommitterName, d.CommitterEmail, d.CommitterDate, colorFadedMeta)
				rowY++
			} else {
				drawCommitSignatureLine(buf, x, rowY, w, "", d.AuthorName, d.AuthorEmail, d.Date, colorGray)
				rowY++
			}
		}
		if rowY < endY && len(d.Parents) > 1 {
			shortP := make([]string, len(d.Parents))
			for i, p := range d.Parents {
				if len(p) > 7 {
					p = p[:7]
				}
				shortP[i] = p
			}
			drawClippedText(buf, x, rowY, w, "parents "+strings.Join(shortP, " "), colorFadedMeta, colorBlue, false)
			rowY++
		}
		if rowY < endY && (len(d.Branches) > 0 || len(d.Tags) > 0) {
			var labels []string
			labels = append(labels, d.Branches...)
			for _, tag := range d.Tags {
				labels = append(labels, "tag:"+tag)
			}
			drawClippedText(buf, x, rowY, w, "refs "+strings.Join(labels, ", "), colorGreen, colorBlue, false)
			rowY++
		}
	}

	if d.FullMessage != "" && rowY < endY {
		if h > 9 {
			rowY++ // blank line before message
		}
		maxMsg := h / 2
		if maxMsg < 1 {
			maxMsg = 1
		}
		avail := endY - rowY
		if len(d.Files) > 0 && avail >= 3 && maxMsg > avail-2 {
			maxMsg = avail - 2
		} else if maxMsg > avail {
			maxMsg = avail
		}
		wrapped, truncated := wrapCommitMessage(d.FullMessage, w, maxMsg, h <= 7)
		for i, wl := range wrapped {
			if rowY >= endY {
				break
			}
			line := wl.text
			if truncated && i == len(wrapped)-1 {
				line = truncateWithEllipsis(line, w)
			}
			drawClippedText(buf, x, rowY, w, line, colorWhite, colorBlue, wl.bold)
			rowY++
		}
	}

	if h > 9 && rowY < endY {
		rowY++
	}
	if rowY >= endY {
		return
	}
	stale := nav.detailLoading
	if len(d.Files) == 0 {
		if stale {
			placeholder := fmt.Sprintf("%c   %c   %c  ", glyphAdded, glyphModified, glyphDeleted)
			drawClippedText(buf, x, rowY, w, placeholder, colorGhostNavy, colorBlue, false)
			return
		}
		drawClippedText(buf, x, rowY, w, "Files (0)", colorYellow, colorBlue, true)
		return
	}

	type fileGroup struct {
		glyph   rune
		label   string
		color   terminal.Color
		iconCol terminal.Color
		files   []string
	}
	var added, updated, deleted []string
	for _, f := range d.Files {
		switch f.Status {
		case 'A':
			added = append(added, f.Path)
		case 'D':
			deleted = append(deleted, f.Path)
		default:
			updated = append(updated, f.Path)
		}
	}
	var groups []fileGroup
	if len(added) > 0 {
		fg, iconFG := colorGreen, colorMutedGreen
		if stale {
			fg, iconFG = colorFadedGreen, colorGhostNavy
		}
		groups = append(groups, fileGroup{glyph: glyphAdded, label: "added", color: fg, iconCol: iconFG, files: added})
	}
	if len(updated) > 0 {
		fg, iconFG := colorYellow, colorMutedYellow
		if stale {
			fg, iconFG = colorFadedYellow, colorGhostNavy
		}
		groups = append(groups, fileGroup{glyph: glyphModified, label: "updated", color: fg, iconCol: iconFG, files: updated})
	}
	if len(deleted) > 0 {
		fg, iconFG := colorRed, colorMutedRed
		if stale {
			fg, iconFG = colorFadedRed, colorGhostNavy
		}
		groups = append(groups, fileGroup{glyph: glyphDeleted, label: "deleted", color: fg, iconCol: iconFG, files: deleted})
	}

	fileFG := colorWhite
	if stale {
		fileFG = colorFadedMeta
	}

	numCols := len(groups)
	availW := w - (numCols - 1)
	if availW < numCols {
		return
	}
	baseW := availW / numCols
	remW := availW % numCols

	colX := x
	globalFileIdx := 0
	for i, g := range groups {
		colW := baseW
		if i < remW {
			colW++
		}
		// Header: "<icon><count> <label>"
		hdr := fmt.Sprintf("%c%d %s", g.glyph, len(g.files), g.label)
		if colW > 0 {
			col := colX
			for idx, rn := range hdr {
				rw := runewidth.RuneWidth(rn)
				if col+rw > colX+colW {
					break
				}
				fg := g.color
				if idx == 0 {
					fg = g.iconCol
				}
				buf.Set(col, rowY, makeCell(rn, fg, colorBlue, !stale))
				col += rw
			}
		}
		for fi, fp := range g.files {
			globalFileIdx++
			fy := rowY + 1 + fi
			if fy >= endY {
				continue
			}
			fFG, fBG := fileFG, colorBlue
			fBold := false
			if inspectorFocused && nav.inspectorIdx == globalFileIdx {
				fFG, fBG = colorNavy, colorYellow
				fBold = true
				for cx := colX; cx < colX+colW; cx++ {
					buf.Set(cx, fy, makeCell(' ', fFG, fBG, false))
				}
			}
			drawClippedText(buf, colX, fy, colW, fp, fFG, fBG, fBold)
		}
		colX += colW + 1 // 1-space gap between columns
	}
}

type wrappedMsgLine struct {
	text string
	bold bool
}

func wrapCommitMessage(msg string, width, maxLines int, skipBlank bool) ([]wrappedMsgLine, bool) {
	if width <= 0 || maxLines <= 0 {
		return nil, false
	}
	rawLines := strings.Split(strings.TrimRight(msg, "\r\n"), "\n")
	var out []wrappedMsgLine
	for i, raw := range rawLines {
		raw = strings.TrimRight(raw, "\r")
		if skipBlank && strings.TrimSpace(raw) == "" {
			continue
		}
		bold := i == 0
		if raw == "" {
			if len(out) >= maxLines {
				return out, true
			}
			out = append(out, wrappedMsgLine{text: "", bold: bold})
			continue
		}
		rest := raw
		for rest != "" {
			chunk, rem := takeWrappedLine(rest, width)
			if len(out) >= maxLines {
				return out, true
			}
			out = append(out, wrappedMsgLine{text: chunk, bold: bold})
			rest = rem
		}
	}
	return out, false
}

func takeWrappedLine(s string, maxW int) (string, string) {
	if runewidth.StringWidth(s) <= maxW {
		return s, ""
	}
	runes := []rune(s)
	col := 0
	lastSpace := -1
	cut := 0
	for i, rn := range runes {
		rw := runewidth.RuneWidth(rn)
		if col+rw > maxW {
			break
		}
		if rn == ' ' || rn == '\t' {
			lastSpace = i
		}
		col += rw
		cut = i + 1
	}
	if cut == 0 {
		return string(runes[0]), string(runes[1:])
	}
	if lastSpace > 0 && lastSpace < cut {
		return strings.TrimRight(string(runes[:lastSpace]), " \t"), strings.TrimLeft(string(runes[lastSpace+1:]), " \t")
	}
	return string(runes[:cut]), strings.TrimLeft(string(runes[cut:]), " \t")
}

func truncateWithEllipsis(s string, maxW int) string {
	if maxW <= 0 {
		return ""
	}
	if maxW == 1 {
		return "…"
	}
	if runewidth.StringWidth(s) < maxW {
		return s + "…"
	}
	var b strings.Builder
	col := 0
	for _, rn := range s {
		rw := runewidth.RuneWidth(rn)
		if col+rw > maxW-1 {
			break
		}
		b.WriteRune(rn)
		col += rw
	}
	b.WriteRune('…')
	return b.String()
}

func formatCommitTimestamp(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	return t.Format("2006-01-02 15:04:05 -0700")
}

func drawCommitSignatureLine(buf *CellBuf, x, rowY, w int, prefix, name, email string, ts time.Time, fg terminal.Color) {
	if w <= 0 {
		return
	}
	col := x
	maxX := x + w
	writeStyled := func(s string, attrs terminal.CharAttributes, limitX int) {
		for _, rn := range s {
			rw := runewidth.RuneWidth(rn)
			if col+rw > limitX {
				return
			}
			buf.Set(col, rowY, terminal.Cell{
				Grapheme: string(rn),
				Style:    terminal.NewStyle(fg, colorBlue, attrs),
			})
			col += rw
		}
	}

	if prefix != "" {
		writeStyled(prefix, 0, maxX)
	}
	tsStr := formatCommitTimestamp(ts)
	tsW := runewidth.StringWidth(tsStr)
	nameW := runewidth.StringWidth(name)
	emailW := runewidth.StringWidth(email)
	sepW := 0
	if name != "" && email != "" {
		sepW = 1
	}
	leftW := nameW + sepW + emailW
	availW := maxX - col

	pinTS := false
	leftLimitX := maxX
	if tsW > 0 && leftW+1+tsW > availW && availW >= tsW+2 {
		pinTS = true
		leftLimitX = maxX - tsW - 1
	}

	if name != "" {
		writeStyled(name, 0, leftLimitX)
	}
	if sepW > 0 {
		writeStyled(" ", 0, leftLimitX)
	}
	if email != "" {
		writeStyled(email, terminal.CharUnderline, leftLimitX)
	}
	if tsW > 0 {
		if pinTS {
			col = maxX - tsW
			writeStyled(tsStr, 0, maxX)
		} else {
			writeStyled(" ", 0, maxX)
			writeStyled(tsStr, 0, maxX)
		}
	}
}

func drawClippedText(buf *CellBuf, x, y, maxW int, s string, fg, bg terminal.Color, bold bool) {
	if maxW <= 0 {
		return
	}
	col := 0
	for _, rn := range s {
		rw := runewidth.RuneWidth(rn)
		if col+rw > maxW {
			break
		}
		buf.Set(x+col, y, makeCell(rn, fg, bg, bold))
		col += rw
	}
}

// ── Native FSService adapter over *gitcore.TreeFS ─────────────────────────────

type treeFileInfo struct {
	info gitcore.TreeEntryInfo
}

func (f treeFileInfo) Name() string       { return f.info.Name }
func (f treeFileInfo) Size() int64        { return f.info.Size }
func (f treeFileInfo) Mode() os.FileMode  { return f.info.Mode }
func (f treeFileInfo) ModTime() time.Time { return f.info.ModTime }
func (f treeFileInfo) IsDir() bool        { return f.info.IsDir }
func (f treeFileInfo) Sys() any           { return nil }

// TreeFSService adapts a read-only *gitcore.TreeFS to filemanager.FSService so
// snapshot browsing works identically on native desktop and WASM builds.
type TreeFSService struct {
	TreeFS *gitcore.TreeFS
	Prefix string // optional virtual root prefix (e.g. "/.git/a1b2c3d")
}

func (s *TreeFSService) rel(p string) string {
	norm := strings.ReplaceAll(p, `\`, "/")
	if s.Prefix != "" {
		pref := strings.TrimSuffix(strings.ReplaceAll(s.Prefix, `\`, "/"), "/")
		norm = strings.TrimPrefix(norm, pref)
	}
	norm = path.Clean("/" + strings.TrimPrefix(norm, "/"))
	norm = strings.TrimPrefix(norm, "/")
	if norm == "." {
		return ""
	}
	return norm
}

func (s *TreeFSService) ReadDir(dirPath string) ([]FSEntry, error) {
	if s == nil || s.TreeFS == nil {
		return nil, os.ErrNotExist
	}
	entries, err := s.TreeFS.ListDir(s.rel(dirPath))
	if err != nil {
		return nil, err
	}
	out := make([]FSEntry, len(entries))
	for i, e := range entries {
		out[i] = FSEntry{
			Name:   e.Name,
			IsDir:  e.IsDir,
			IsExec: e.IsExec,
			Size:   e.Size,
			Mode:   e.Mode,
		}
	}
	return out, nil
}

func (s *TreeFSService) Lstat(p string) (os.FileInfo, error) {
	if s == nil || s.TreeFS == nil {
		return nil, os.ErrNotExist
	}
	info, err := s.TreeFS.StatInfo(s.rel(p))
	if err != nil {
		return nil, err
	}
	return treeFileInfo{info: info}, nil
}
