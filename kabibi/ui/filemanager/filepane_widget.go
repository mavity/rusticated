package filemanager

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"github.com/mavity/rusticated/platform"
	"golang.org/x/text/language"
	"golang.org/x/text/message"
)

type (
	Constraints   = ui.Constraints
	Size          = ui.Size
	Rect          = ui.Rect
	CellBuf       = terminal.CellBuf
	Cell          = terminal.Cell
	CursorPos     = ui.CursorPos
	RenderContext = ui.RenderContext
	Widget        = ui.Widget
)

var NewCellBuf = terminal.NewCellBuf

// PaneSide identifies the left or right pane in DualPaneWidget.
type PaneSide int

const (
	LeftPane PaneSide = iota
	RightPane

	// Aliases for legacy callers/tests
	leftPane  = LeftPane
	rightPane = RightPane
)

type pane = PaneSide

// FSEntry is a single item returned by FSService.ReadDir.
type FSEntry struct {
	Name   string
	IsDir  bool
	IsExec bool
	Size   int64
	Mode   os.FileMode
}

// FSService abstracts filesystem access for widgets that display directory contents.
type FSService interface {
	ReadDir(path string) ([]FSEntry, error)
	Lstat(path string) (os.FileInfo, error)
}

// OsFSService reads directory listings from the local filesystem.
type OsFSService struct{}

func parseWindowsPathExt() []string {
	raw := os.Getenv("PATHEXT")
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ";")
	exts := make([]string, 0, len(parts))
	for _, p := range parts {
		ext := strings.ToLower(strings.TrimSpace(p))
		if ext != "" {
			exts = append(exts, ext)
		}
	}
	return exts
}

func isWindowsExecutableName(name string, pathext []string) bool {
	ext := strings.ToLower(filepath.Ext(name))
	if ext == "" {
		return false
	}
	if ext == ".sh" {
		return true
	}
	for _, candidate := range pathext {
		if candidate == ext {
			return true
		}
	}
	return false
}

func isExecutableFromInfo(path string, info os.FileInfo, pathext []string) bool {
	if info == nil || info.IsDir() {
		return false
	}
	if platform.HostOS() == "windows" {
		return isWindowsExecutableName(path, pathext)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		target, err := os.Stat(path)
		if err != nil || target.IsDir() {
			return false
		}
		return target.Mode()&0o111 != 0
	}
	return info.Mode()&0o111 != 0
}

func (s *OsFSService) ReadDir(path string) ([]FSEntry, error) {
	entries, err := os.ReadDir(path)
	if err != nil {
		return nil, err
	}
	var pathext []string
	isWindows := platform.HostOS() == "windows"
	if isWindows {
		pathext = parseWindowsPathExt()
	}
	out := make([]FSEntry, 0, len(entries))
	for _, e := range entries {
		isDir := e.IsDir()
		out = append(out, FSEntry{
			Name:   e.Name(),
			IsDir:  isDir,
			IsExec: !isDir && isWindows && isWindowsExecutableName(e.Name(), pathext),
		})
	}
	return out, nil
}

func (s *OsFSService) Lstat(path string) (os.FileInfo, error) {
	return os.Lstat(path)
}

// FileItem represents a single entry inside a FilePaneWidget.
type FileItem struct {
	name       string
	isDir      bool
	isExec     bool
	selected   bool
	size       int64
	mode       os.FileMode
	modTime    time.Time
	metaLoaded bool
	gitBadge   string
	gitChange  byte // 'A', 'M', 'R', or 0 (snapshot mode indicator)
}

func (f FileItem) Name() string       { return f.name }
func (f FileItem) IsDir() bool        { return f.isDir }
func (f FileItem) IsExec() bool       { return f.isExec }
func (f FileItem) Selected() bool     { return f.selected }
func (f FileItem) Size() int64        { return f.size }
func (f FileItem) Mode() os.FileMode  { return f.mode }
func (f FileItem) ModTime() time.Time { return f.modTime }
func (f FileItem) GitBadge() string   { return f.gitBadge }
func (f FileItem) GitChange() byte    { return f.gitChange }

type fileItem = FileItem

// NewFileItem constructs a FileItem for programmatic initialization or tests.
func NewFileItem(name string, isDir bool, selected bool) FileItem {
	return FileItem{name: name, isDir: isDir, selected: selected}
}

func fileItemLess(ii, jj fileItem) bool {
	if ii.name == ".." {
		return true
	}
	if jj.name == ".." {
		return false
	}
	if ii.isDir != jj.isDir {
		return ii.isDir
	}
	return strings.ToLower(ii.name) < strings.ToLower(jj.name)
}

// IsExecutableFile reports whether the file at path is executable. Unix-like
// systems use execute permission bits; Windows uses PATHEXT, with .sh treated
// as a Kabibi shell script.
func IsExecutableFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	ext := strings.ToLower(filepath.Ext(path))
	if platform.HostOS() == "windows" {
		if ext == ".sh" {
			return true
		}
		for _, pathext := range strings.Split(os.Getenv("PATHEXT"), ";") {
			if strings.EqualFold(strings.TrimSpace(pathext), ext) {
				return true
			}
		}
		return false
	}
	return info.Mode()&0o111 != 0
}

func systemLocaleTag() language.Tag {
	sysLocale := strings.TrimSpace(platform.SystemLocale())
	if sysLocale == "" {
		return language.Und
	}
	sysLocale = strings.ReplaceAll(sysLocale, "_", "-")
	if tag, err := language.Parse(sysLocale); err == nil && tag != language.Und {
		return tag
	}
	return language.Und
}

func numberPrinterForTag(tag language.Tag) *message.Printer {
	if tag == language.Und {
		return message.NewPrinter(language.English)
	}
	return message.NewPrinter(tag)
}

func numberPrinterFromSystem() *message.Printer {
	return numberPrinterForTag(systemLocaleTag())
}

func (w *FilePaneWidget) formatNumber(value any) string {
	var printer *message.Printer
	if w != nil {
		printer = w.numberPrinter
	}
	return formatNumberWithPrinter(printer, value)
}

const (
	statBatchMaxItems    = 32
	statBatchMaxInterval = 20 * time.Millisecond
)

type retainedMeta struct {
	size    int64
	mode    os.FileMode
	modTime time.Time
	isExec  bool
	valid   bool
}

type statSweepEntry struct {
	name  string
	isDir bool
}

type statSweep struct {
	gen          uint64
	dir          string
	svc          FSService
	dispatch     func(func())
	entries      []statSweepEntry
	selectedName string
	pageStart    int
	pageEnd      int
	doneCh       chan struct{}
}

type statHint struct {
	gen             uint64
	selectedName    string
	pageStart       int
	pageEnd         int
	refreshSelected bool
	doneCh          chan struct{}
}

type statUpdate struct {
	name     string
	path     string
	size     int64
	mode     os.FileMode
	modTime  time.Time
	isDir    bool
	isExec   bool
	gitBadge string
	err      error
}

type statBatch struct {
	gen      uint64
	updates  []statUpdate
	complete bool
}

type snapshotChangeResult struct {
	gen       uint64
	isDirMode bool
	changes   map[string]byte
}

// FilePaneWidget is the complete model for a single file-browser pane.
// It owns navigation state, handles keyboard input, and returns ANSI frames.
// Title is structural state passed by the parent; operational state (items,
// selection, scroll) is managed internally.
type FilePaneWidget struct {
	Title              string            // display name shown in the title bar
	OnOpenFile         func(path string) // called when the user presses Enter on a regular file
	OnChangeDir        func(path string) // called when the pane changes its directory
	OnMetadataError    func(path string, err error)
	OnDispatch         func(func())
	OnEnterGit         func(repoPath string)
	OnOpenCommit       func(repoRoot, commitHash string, branches []string)
	OnEditCommit       func(repoRoot, commitHash string)
	OnOpenCommitFile   func(repoRoot, commitHash, relPath string, status byte)
	OnExitGit          func(repoRoot string)
	OnExitSnapshot     func(repoRoot, commitHash string)
	OnSnapshotOpenFile func(treeFS *gitcore.TreeFS, relPath, displayPath string)

	mode                PaneMode
	nav                 *GitNavigatorState
	snapshotBanner         string
	snapshotMetaLine       string
	snapshotHeaderSelected bool
	snapshotTitlePrefix    string
	snapshotRepoRoot    string
	snapshotCommitHash  string
	snapshotMountPath   string
	snapshotTreeFS      *gitcore.TreeFS
	snapshotChangeGen   uint64
	snapshotChangeCancel context.CancelFunc
	snapshotChangeCh    chan snapshotChangeResult
	snapshotChangeDone  chan struct{}
	origService         FSService

	dir             string
	items           []fileItem
	selectedIdx     int
	firstVisibleCol int
	service         FSService
	searchText      []rune
	searchPos       int
	searchStart     int
	searching       bool
	searchMatch     bool
	numberPrinter   *message.Printer

	lastMeta     retainedMeta
	lastTotal    uint64
	hasLastTotal bool
	statsDone    bool

	statGen       uint64
	statDone      chan struct{}
	workerStarted bool
	closed        bool
	sweepCh       chan statSweep
	hintCh        chan statHint
	resultsCh     chan statBatch
	stopCh        chan struct{}
	workerDone    chan struct{}
	workerCtx     context.Context
	workerCancel  context.CancelFunc

	Width  int
	Height int
	X      int
	Y      int
}

func NewFilePaneWidget(title string) *FilePaneWidget {
	return &FilePaneWidget{
		Title:         title,
		service:       &OsFSService{},
		numberPrinter: numberPrinterFromSystem(),
		statsDone:     true,
	}
}

// Close stops the background stat worker goroutine, if started, and cancels
// any in-flight Git navigator or snapshot diff work.
func (w *FilePaneWidget) Close() {
	if w == nil {
		return
	}
	w.cancelSnapshotChanges()
	if w.nav != nil {
		w.nav.Close()
	}
	if !w.workerStarted || w.closed {
		return
	}
	w.closed = true
	if w.workerCancel != nil {
		w.workerCancel()
	}
	close(w.stopCh)
	<-w.workerDone
}

func (w *FilePaneWidget) SetService(s FSService) {
	if w == nil {
		return
	}
	w.service = s
}

func (w *FilePaneWidget) Dir() string {
	if w == nil {
		return ""
	}
	return w.dir
}

func (w *FilePaneWidget) SetDir(dir string) {
	if w == nil {
		return
	}
	w.dir = dir
}

// LoadDir loads path from the service into internal state.
func (w *FilePaneWidget) LoadDir(path string) error {
	return w.LoadDirFocus(path, "")
}

// LoadDirFocus loads path and optionally selects focusName if present.
func (w *FilePaneWidget) LoadDirFocus(path string, focusName string) error {
	if w == nil {
		return nil
	}
	svc := w.service
	if svc == nil {
		svc = &OsFSService{}
		w.service = svc
	}
	path = filepath.Clean(path)
	entries, err := svc.ReadDir(path)
	if err != nil {
		return err
	}
	w.captureRetainedMeta()
	if w.statsDone && w.dir != "" {
		_, total := w.fileTotals()
		w.lastTotal = total
		w.hasLastTotal = true
	}
	w.dir = path
	if w.mode == GitSnapshotMode {
		w.Title = w.snapshotTitleForDir()
	} else {
		w.Title = strings.TrimSpace(dirTitleName(path))
	}
	w.items = make([]fileItem, 0, len(entries)+1)
	if filepath.Dir(path) != path {
		w.items = append(w.items, fileItem{name: "..", isDir: true})
	}
	for _, e := range entries {
		w.items = append(w.items, fileItem{
			name:   e.Name,
			isDir:  e.IsDir,
			isExec: e.IsExec,
			size:   e.Size,
			mode:   e.Mode,
		})
	}
	// Sort: ".." first, then dirs before files, then alphabetically.
	sort.Slice(w.items, func(i, j int) bool { return fileItemLess(w.items[i], w.items[j]) })
	w.selectedIdx = 0
	w.firstVisibleCol = 0
	if focusName != "" {
		for i, item := range w.items {
			if item.name == focusName {
				w.selectedIdx = i
				break
			}
		}
	}
	w.ensureSelectedColumnVisible()
	if w.OnChangeDir != nil {
		w.OnChangeDir(path)
	}
	w.startStatSweep(svc)
	if w.mode == GitSnapshotMode && w.snapshotTreeFS != nil {
		w.startSnapshotChanges()
	} else if w.mode == DirMode {
		w.startDirChanges(svc)
	}
	return nil
}

// Refresh reloads the current directory while preserving the selected entry name
// or, if it disappeared, its position in the sorted list.
func (w *FilePaneWidget) Refresh() error {
	if w == nil || w.dir == "" {
		return nil
	}
	prevItem, ok := w.SelectedItem()
	if !ok {
		return w.LoadDir(w.dir)
	}
	if err := w.LoadDirFocus(w.dir, prevItem.name); err != nil {
		return err
	}
	for _, item := range w.items {
		if item.name == prevItem.name {
			w.ensureSelectedColumnVisible()
			return nil
		}
	}
	if len(w.items) == 0 {
		return nil
	}
	// Find where the missing entry would be inserted among the refreshed items.
	w.selectedIdx = sort.Search(len(w.items), func(i int) bool {
		return !fileItemLess(w.items[i], prevItem)
	})
	if w.selectedIdx == len(w.items) {
		w.selectedIdx--
	}
	w.ensureSelectedColumnVisible()
	return nil
}

// SelectedItem returns the currently highlighted item.
func (w *FilePaneWidget) SelectedItem() (fileItem, bool) {
	if w == nil || w.selectedIdx < 0 || w.selectedIdx >= len(w.items) {
		return fileItem{}, false
	}
	return w.items[w.selectedIdx], true
}

func (w *FilePaneWidget) Items() []fileItem {
	if w == nil {
		return nil
	}
	return w.items
}

func (w *FilePaneWidget) SelectedIndex() int {
	if w == nil {
		return 0
	}
	return w.selectedIdx
}

func (w *FilePaneWidget) fileTotals() (int, uint64) {
	if w == nil {
		return 0, 0
	}
	return fileItemsTotals(w.items)
}

func (w *FilePaneWidget) selectIndex(idx int) {
	if len(w.items) == 0 {
		w.selectedIdx = 0
		return
	}
	w.captureRetainedMeta()
	if idx < 0 {
		idx = 0
	}
	if idx >= len(w.items) {
		idx = len(w.items) - 1
	}
	w.selectedIdx = idx
	w.ensureSelectedColumnVisible()
	w.requestSelectedRefresh()
}

func (w *FilePaneWidget) gridMetrics() (numCols, itemsPerCol int) {
	grid := paneGridMetrics(w.Width, w.Height, w.items)
	return grid.numCols, grid.itemsPerCol
}

func (w *FilePaneWidget) clampFirstVisibleCol(numCols, itemsPerCol int) {
	w.firstVisibleCol = clampFirstVisibleCol(w.firstVisibleCol, len(w.items), numCols, itemsPerCol)
}

func (w *FilePaneWidget) ensureSelectedColumnVisible() {
	grid := paneGridMetrics(w.Width, w.Height, w.items)
	w.firstVisibleCol = ensureSelectedColVisible(
		w.firstVisibleCol,
		w.selectedIdx,
		len(w.items),
		grid.numCols,
		grid.itemsPerCol,
	)
}

func (w *FilePaneWidget) captureRetainedMeta() {
	if item, ok := w.SelectedItem(); ok && item.metaLoaded {
		w.lastMeta = retainedMeta{
			size:    item.size,
			mode:    item.mode,
			modTime: item.modTime,
			isExec:  item.isExec,
			valid:   true,
		}
	}
}

func (w *FilePaneWidget) visibleIndexRange() (int, int) {
	return paneVisibleIndexRange(w.firstVisibleCol, w.Width, w.Height, w.items)
}

func (w *FilePaneWidget) ensureStatWorker() {
	if w.workerStarted || w.closed {
		return
	}
	w.sweepCh = make(chan statSweep, 1)
	w.hintCh = make(chan statHint, 1)
	w.resultsCh = make(chan statBatch, 64)
	w.stopCh = make(chan struct{})
	w.workerDone = make(chan struct{})
	w.workerCtx, w.workerCancel = context.WithCancel(context.Background())
	w.workerStarted = true
	go w.runStatWorker()
}

func (w *FilePaneWidget) startStatSweep(svc FSService) {
	w.statGen++
	if w.closed || len(w.items) == 0 || w.dir == "" {
		w.statsDone = true
		w.statDone = nil
		return
	}
	w.ensureStatWorker()
	w.statsDone = false
	doneCh := make(chan struct{})
	w.statDone = doneCh

	entries := make([]statSweepEntry, len(w.items))
	for i, it := range w.items {
		entries[i] = statSweepEntry{name: it.name, isDir: it.isDir}
	}
	selectedName := ""
	if item, ok := w.SelectedItem(); ok {
		selectedName = item.name
	}
	pageStart, pageEnd := w.visibleIndexRange()

	// Drain any superseded queued sweep and close its doneCh so waiters unblock.
	select {
	case old := <-w.sweepCh:
		if old.doneCh != nil {
			close(old.doneCh)
		}
	default:
	}
	// Drain any stale hint from a previous generation.
	select {
	case oldHint := <-w.hintCh:
		if oldHint.doneCh != nil {
			close(oldHint.doneCh)
		}
	default:
	}

	w.sweepCh <- statSweep{
		gen:          w.statGen,
		dir:          w.dir,
		svc:          svc,
		dispatch:     w.OnDispatch,
		entries:      entries,
		selectedName: selectedName,
		pageStart:    pageStart,
		pageEnd:      pageEnd,
		doneCh:       doneCh,
	}
}

func (w *FilePaneWidget) sendStatHint(refreshSelected bool) {
	if !w.workerStarted || w.closed || w.dir == "" || len(w.items) == 0 {
		return
	}
	selectedName := ""
	if item, ok := w.SelectedItem(); ok {
		selectedName = item.name
	}
	pageStart, pageEnd := w.visibleIndexRange()
	var doneCh chan struct{}
	if refreshSelected && w.statsDone {
		doneCh = make(chan struct{})
		w.statDone = doneCh
	}
	select {
	case old := <-w.hintCh:
		if old.doneCh != nil {
			close(old.doneCh)
		}
	default:
	}
	w.hintCh <- statHint{
		gen:             w.statGen,
		selectedName:    selectedName,
		pageStart:       pageStart,
		pageEnd:         pageEnd,
		refreshSelected: refreshSelected,
		doneCh:          doneCh,
	}
}

func (w *FilePaneWidget) requestSelectedRefresh() {
	w.sendStatHint(true)
}

// WaitStats blocks until the active stat sweep (or selected-entry refresh)
// completes, or until ctx is canceled. When running without a Host dispatch
// callback, it also drains and applies all queued batches on the caller goroutine.
func (w *FilePaneWidget) WaitStats(ctx context.Context) error {
	if w == nil {
		return nil
	}
	done := w.statDone
	if done == nil {
		w.drainPendingResults()
		return nil
	}
	select {
	case <-done:
		w.drainPendingResults()
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (w *FilePaneWidget) drainPendingResults() {
	if w == nil || w.resultsCh == nil {
		return
	}
	for {
		select {
		case batch := <-w.resultsCh:
			w.applyStatBatch(batch)
		default:
			return
		}
	}
}

func (w *FilePaneWidget) runStatWorker() {
	defer close(w.workerDone)

	var current *statSweep
	var pathext []string
	var pending []statSweepEntry
	var done []bool
	var remaining int
	var priorityName string
	var pageStart, pageEnd int

	var batch []statUpdate
	var batchStart time.Time

	finishCurrent := func() {
		if current != nil && current.doneCh != nil {
			close(current.doneCh)
			current.doneCh = nil
		}
		batch = nil
		remaining = 0
	}

	flushBatch := func(complete bool) bool {
		if current == nil {
			return true
		}
		if len(batch) == 0 && !complete {
			return true
		}
		out := statBatch{
			gen:      current.gen,
			updates:  batch,
			complete: complete,
		}
		batch = nil
		return w.deliverStatBatch(current.dispatch, out)
	}

	acceptSweep := func(s statSweep) {
		finishCurrent()
		sc := s
		current = &sc
		if platform.HostOS() == "windows" {
			pathext = parseWindowsPathExt()
		} else {
			pathext = nil
		}
		pending = sc.entries
		done = make([]bool, len(pending))
		remaining = len(pending)
		priorityName = sc.selectedName
		pageStart = sc.pageStart
		pageEnd = sc.pageEnd
		batch = nil
	}

	applyHint := func(h statHint) bool {
		if current == nil || h.gen != current.gen {
			if h.doneCh != nil {
				close(h.doneCh)
			}
			return true
		}
		pageStart = h.pageStart
		pageEnd = h.pageEnd
		if h.selectedName != "" {
			priorityName = h.selectedName
		}
		if h.refreshSelected && remaining == 0 && h.selectedName != "" {
			upd := statOneEntry(current.svc, current.dir, h.selectedName, pathext)
			if upd.name == ".git" && upd.err == nil && upd.gitBadge != "" {
				if info, ok := gitcore.RepoBadgeContext(w.workerCtx, upd.path); ok {
					upd.gitBadge = formatGitBadge(info)
				}
			}
			ok := w.deliverStatBatch(current.dispatch, statBatch{
				gen:     current.gen,
				updates: []statUpdate{upd},
			})
			if h.doneCh != nil {
				close(h.doneCh)
			}
			return ok
		}
		if h.doneCh != nil {
			close(h.doneCh)
		}
		return true
	}

	pickNext := func() (idx int, isPriority bool) {
		// Tier 1: currently selected entry (highest priority).
		if priorityName != "" {
			for i, e := range pending {
				if !done[i] && e.name == priorityName {
					return i, true
				}
			}
		}
		// Tier 2: visible page entries.
		ps := pageStart
		if ps < 0 {
			ps = 0
		}
		pe := pageEnd
		if pe > len(pending) {
			pe = len(pending)
		}
		for i := ps; i < pe; i++ {
			if !done[i] {
				return i, false
			}
		}
		// Tier 3: remaining directory entries.
		for i := range pending {
			if !done[i] {
				return i, false
			}
		}
		return -1, false
	}

	for {
		if remaining == 0 {
			select {
			case <-w.stopCh:
				finishCurrent()
				return
			case s := <-w.sweepCh:
				acceptSweep(s)
			case h := <-w.hintCh:
				if !applyHint(h) {
					finishCurrent()
					return
				}
			}
			continue
		}

		// Check for stop, new sweep, or priority hint before each stat call.
		select {
		case <-w.stopCh:
			finishCurrent()
			return
		case s := <-w.sweepCh:
			acceptSweep(s)
			continue
		default:
		}
		select {
		case h := <-w.hintCh:
			if !applyHint(h) {
				finishCurrent()
				return
			}
		default:
		}

		idx, isPriority := pickNext()
		if idx < 0 {
			if !flushBatch(true) {
				finishCurrent()
				return
			}
			finishCurrent()
			continue
		}

		upd := statOneEntry(current.svc, current.dir, pending[idx].name, pathext)
		done[idx] = true
		remaining--

		if upd.name == ".git" && upd.err == nil && upd.gitBadge != "" {
			// Flush the fast branch + placeholder badge immediately, then compute
			// full diff counts and send a follow-up update.
			if len(batch) > 0 {
				if !flushBatch(false) {
					finishCurrent()
					return
				}
			}
			batch = []statUpdate{upd}
			if !flushBatch(false) {
				finishCurrent()
				return
			}
			if info, ok := gitcore.RepoBadgeContext(w.workerCtx, upd.path); ok {
				upd.gitBadge = formatGitBadge(info)
				batch = []statUpdate{upd}
				if !flushBatch(remaining == 0) {
					finishCurrent()
					return
				}
				if remaining == 0 {
					finishCurrent()
				}
				continue
			}
			if remaining == 0 {
				if !flushBatch(true) {
					finishCurrent()
					return
				}
				finishCurrent()
			}
			continue
		}

		if isPriority {
			// Flush Tier 1 immediately so the active entry's details snap to full brightness.
			if len(batch) > 0 {
				if !flushBatch(false) {
					finishCurrent()
					return
				}
			}
			batch = []statUpdate{upd}
			if !flushBatch(remaining == 0) {
				finishCurrent()
				return
			}
			if remaining == 0 {
				finishCurrent()
			}
			continue
		}

		if len(batch) == 0 {
			batchStart = time.Now()
		}
		batch = append(batch, upd)
		if remaining == 0 {
			if !flushBatch(true) {
				finishCurrent()
				return
			}
			finishCurrent()
		} else if len(batch) >= statBatchMaxItems || time.Since(batchStart) >= statBatchMaxInterval {
			if !flushBatch(false) {
				finishCurrent()
				return
			}
		}
	}
}

func statOneEntry(svc FSService, dir, name string, pathext []string) statUpdate {
	path := filepath.Join(dir, name)
	if name == ".." {
		path = filepath.Dir(dir)
	}
	info, err := svc.Lstat(path)
	if err != nil {
		return statUpdate{name: name, path: path, err: err}
	}
	mode := info.Mode()
	isDir := mode.IsDir()
	badge := ""
	if name == ".git" {
		if _, isSnapshot := svc.(*TreeFSService); !isSnapshot {
			if branch, ok := gitcore.RepoBranch(path); ok {
				badge = formatGitBadgePlaceholder(branch)
			}
		}
	}
	return statUpdate{
		name:     name,
		path:     path,
		size:     info.Size(),
		mode:     mode,
		modTime:  latestFileTime(info),
		isDir:    isDir,
		isExec:   !isDir && isExecutableFromInfo(path, info, pathext),
		gitBadge: badge,
	}
}

func (w *FilePaneWidget) deliverStatBatch(dispatch func(func()), batch statBatch) bool {
	if dispatch != nil {
		dispatch(func() {
			w.applyStatBatch(batch)
		})
		return true
	}
	select {
	case w.resultsCh <- batch:
		return true
	case <-w.stopCh:
		return false
	}
}

func (w *FilePaneWidget) applyStatBatch(batch statBatch) {
	if w == nil || batch.gen != w.statGen {
		return
	}
	selectedName := ""
	if sel, ok := w.SelectedItem(); ok {
		selectedName = sel.name
	}
	indexByName := make(map[string]int, len(w.items))
	for i, it := range w.items {
		indexByName[it.name] = i
	}

	dirChanged := false
	var selectedErr *statUpdate

	for i := range batch.updates {
		upd := batch.updates[i]
		idx, ok := indexByName[upd.name]
		if !ok {
			continue
		}
		if upd.err != nil {
			w.items[idx].metaLoaded = true
			if upd.name == selectedName {
				u := upd
				selectedErr = &u
			}
			continue
		}
		prevIsDir := w.items[idx].isDir
		w.items[idx].size = upd.size
		w.items[idx].mode = upd.mode
		w.items[idx].modTime = upd.modTime
		w.items[idx].isDir = upd.isDir
		w.items[idx].isExec = upd.isExec
		if upd.name == ".git" && isGitBadgePlaceholder(upd.gitBadge) && w.items[idx].gitBadge != "" && !isGitBadgePlaceholder(w.items[idx].gitBadge) {
			// Keep already-loaded real stats rather than regressing to placeholders on selection refresh.
		} else {
			w.items[idx].gitBadge = upd.gitBadge
		}
		w.items[idx].metaLoaded = true
		if upd.isDir != prevIsDir {
			dirChanged = true
		}
		if upd.name == selectedName {
			w.lastMeta = retainedMeta{
				size:    upd.size,
				mode:    upd.mode,
				modTime: upd.modTime,
				isExec:  upd.isExec,
				valid:   true,
			}
		}
	}

	if dirChanged {
		sort.Slice(w.items, func(i, j int) bool { return fileItemLess(w.items[i], w.items[j]) })
		if selectedName != "" {
			for i, current := range w.items {
				if current.name == selectedName {
					w.selectedIdx = i
					break
				}
			}
		}
		w.ensureSelectedColumnVisible()
	}

	if batch.complete {
		w.statsDone = true
		_, total := w.fileTotals()
		w.lastTotal = total
		w.hasLastTotal = true
	}

	if selectedErr != nil {
		if selectedErr.name == ".." {
			if w.OnMetadataError != nil {
				w.OnMetadataError(selectedErr.path, selectedErr.err)
			}
		} else {
			w.handleMetadataError(selectedErr.path, selectedErr.err)
		}
	}
}

func (w *FilePaneWidget) handleMetadataError(path string, err error) {
	if os.IsNotExist(err) {
		if refreshErr := w.Refresh(); refreshErr == nil {
			return
		} else {
			err = refreshErr
		}
	}
	if w.OnMetadataError != nil {
		w.OnMetadataError(path, err)
	}
}

// SearchActive reports whether this pane's instant-search editor is open.
func (w *FilePaneWidget) SearchActive() bool {
	return w != nil && w.searching
}

// BeginSearch activates instant search from an Alt+printable key event.
func (w *FilePaneWidget) BeginSearch(ev input.KeyPressEvent) bool {
	if w == nil || !ev.Mod.Contains(input.ModAlt) {
		return false
	}
	rn := ev.Code
	if ev.ShiftedCode != 0 {
		rn = ev.ShiftedCode
	}
	text := ev.Text
	if unicode.IsPrint(rn) {
		// Option/Alt can attach a composed glyph to Text; instant search uses the key.
		text = string(rn)
	}
	if text == "" {
		return false
	}
	w.searching = true
	w.searchStart = w.selectedIdx
	w.searchText = nil
	w.searchPos = 0
	w.searchMatch = true
	w.insertSearchText(text)
	return true
}

// CloseSearch closes instant search without changing the current selection.
func (w *FilePaneWidget) CloseSearch() {
	if w == nil || !w.searching {
		return
	}
	w.searching = false
	w.searchText = nil
	w.searchPos = 0
	w.searchMatch = false
}

// HandleSearchEvent edits the active instant-search query. It returns false
// when the event should be handled by the surrounding file manager instead.
func (w *FilePaneWidget) HandleSearchEvent(ev input.KeyPressEvent) bool {
	if w == nil || !w.searching || ev.Mod.Contains(input.ModCtrl) || ev.Mod.Contains(input.ModMeta) {
		return false
	}
	switch ev.String() {
	case "left":
		if w.searchPos > 0 {
			w.searchPos--
		}
		return true
	case "right":
		if w.searchPos < len(w.searchText) {
			w.searchPos++
		}
		return true
	case "home":
		w.searchPos = 0
		return true
	case "end":
		w.searchPos = len(w.searchText)
		return true
	case "backspace":
		if w.searchPos > 0 {
			w.searchText = append(w.searchText[:w.searchPos-1], w.searchText[w.searchPos:]...)
			w.searchPos--
			w.updateSearchMatch()
		}
		return true
	case "delete":
		if w.searchPos < len(w.searchText) {
			w.searchText = append(w.searchText[:w.searchPos], w.searchText[w.searchPos+1:]...)
			w.updateSearchMatch()
		}
		return true
	}
	if ev.Text != "" {
		w.insertSearchText(ev.Text)
		return true
	}
	if unicode.IsPrint(ev.Code) {
		w.insertSearchText(string(ev.Code))
		return true
	}
	return false
}

func (w *FilePaneWidget) insertSearchText(text string) {
	runes := []rune(text)
	if len(runes) == 0 {
		return
	}
	w.searchText = append(w.searchText[:w.searchPos], append(runes, w.searchText[w.searchPos:]...)...)
	w.searchPos += len(runes)
	w.updateSearchMatch()
}

func (w *FilePaneWidget) updateSearchMatch() {
	if w.mode == GitNavMode && w.nav != nil {
		w.nav.SetSearchQuery(string(w.searchText))
		w.searchMatch = w.nav.visibleCount() > 0
		return
	}
	if len(w.searchText) == 0 {
		w.selectIndex(w.searchStart)
		w.searchMatch = true
		return
	}
	query := strings.ToLower(string(w.searchText))
	if idx := w.findSearchMatch(func(name string) bool {
		return strings.HasPrefix(strings.ToLower(name), query)
	}); idx >= 0 {
		w.selectIndex(idx)
		w.searchMatch = true
		return
	}
	if idx := w.findSearchMatch(func(name string) bool {
		return matchesSearchSubsequence(name, query)
	}); idx >= 0 {
		w.selectIndex(idx)
		w.searchMatch = true
		return
	}
	w.searchMatch = false
}

func (w *FilePaneWidget) findSearchMatch(matches func(string) bool) int {
	if len(w.items) == 0 {
		return -1
	}
	start := w.selectedIdx + 1
	if start < 0 || start >= len(w.items) {
		start = 0
	}
	for offset := 0; offset < len(w.items); offset++ {
		idx := (start + offset) % len(w.items)
		item := w.items[idx]
		if item.name != ".." && matches(item.name) {
			return idx
		}
	}
	return -1
}

func matchesSearchSubsequence(name, query string) bool {
	nameRunes := []rune(strings.ToLower(name))
	queryRunes := []rune(query)
	if len(queryRunes) == 0 || len(nameRunes) == 0 || nameRunes[0] != queryRunes[0] {
		return false
	}
	next := 1
	for _, rn := range nameRunes[1:] {
		if next < len(queryRunes) && rn == queryRunes[next] {
			next++
		}
		if next == len(queryRunes) {
			return true
		}
	}
	return next == len(queryRunes)
}

// Select sets the highlighted index; no-op if out of range.
func (w *FilePaneWidget) Select(idx int) {
	if w == nil {
		return
	}
	w.selectIndex(idx)
}

// SelectByName scrolls to the first item whose name matches; no-op if not found.
func (w *FilePaneWidget) SelectByName(name string) {
	if w == nil {
		return
	}
	for i, fi := range w.items {
		if fi.name == name {
			w.selectIndex(i)
			return
		}
	}
}

// SetItems replaces the item list and clamps the selection.
func (w *FilePaneWidget) SetItems(items []fileItem) {
	if w == nil {
		return
	}
	w.items = items
	for i := range w.items {
		w.items[i].metaLoaded = true
	}
	w.statsDone = true
	if w.selectedIdx >= len(items) {
		w.selectedIdx = 0
	}
	w.ensureSelectedColumnVisible()
}

// MarkToggle flips the selected flag on item idx. Returns false for ".." or out of range.
func (w *FilePaneWidget) MarkToggle(idx int) bool {
	if w == nil || idx < 0 || idx >= len(w.items) || w.items[idx].name == ".." {
		return false
	}
	w.items[idx].selected = !w.items[idx].selected
	return true
}

// MarkedNames returns the names of all marked items, excluding "..".
func (w *FilePaneWidget) MarkedNames() []string {
	if w == nil {
		return nil
	}
	var names []string
	for _, fi := range w.items {
		if fi.selected && fi.name != ".." {
			names = append(names, fi.name)
		}
	}
	return names
}

// ValidateSelectionMask rejects empty masks, directory/subdirectory components
// (path separators or "**"), and invalid glob syntax.
func ValidateSelectionMask(mask string) error {
	if mask == "" {
		return fmt.Errorf("selection glob cannot be empty")
	}
	if strings.ContainsAny(mask, `/\`) {
		return fmt.Errorf("directory separators are not allowed in selection glob %q", mask)
	}
	if strings.Contains(mask, "**") {
		return fmt.Errorf("recursive globstar (**) is not allowed in selection glob %q", mask)
	}
	if _, err := filepath.Match(mask, ""); err != nil {
		return fmt.Errorf("invalid selection glob %q: %w", mask, err)
	}
	return nil
}

// ApplyMaskChecked validates mask and marks or unmarks all non-".." items matching it.
func (w *FilePaneWidget) ApplyMaskChecked(mask string, want bool) (int, error) {
	if w == nil {
		return 0, nil
	}
	if err := ValidateSelectionMask(mask); err != nil {
		return 0, err
	}
	count := 0
	for i, fi := range w.items {
		if fi.name == ".." {
			continue
		}
		if ok, _ := filepath.Match(mask, fi.name); ok {
			if fi.selected != want {
				w.items[i].selected = want
				count++
			}
		}
	}
	return count, nil
}

// ApplyMask marks or unmarks all items whose name matches the glob pattern.
func (w *FilePaneWidget) ApplyMask(mask string, want bool) int {
	count, err := w.ApplyMaskChecked(mask, want)
	if err != nil {
		return 0
	}
	return count
}

func (w *FilePaneWidget) SetItemsBridge(items []fileItem, selectedIdx int) {
	if w == nil {
		return
	}
	w.items = items
	for i := range w.items {
		w.items[i].metaLoaded = true
	}
	w.statsDone = true
	if selectedIdx >= 0 && selectedIdx < len(items) {
		w.selectedIdx = selectedIdx
	} else {
		w.selectedIdx = 0
	}
	w.firstVisibleCol = 0
	w.ensureSelectedColumnVisible()
}

func (w *FilePaneWidget) Measure(c Constraints) Size {
	if c.MaxW <= 0 {
		c.MaxW = 20
	}
	if c.MaxH <= 0 {
		c.MaxH = 10
	}
	return Size{W: c.MaxW, H: c.MaxH}
}

func (w *FilePaneWidget) Layout(r Rect) {
	sizeChanged := w.Width != r.W || w.Height != r.H
	w.X = r.X
	w.Y = r.Y
	w.Width = r.W
	w.Height = r.H
	w.ensureSelectedColumnVisible()
	if sizeChanged && !w.statsDone {
		w.sendStatHint(false)
	}
}

func (w *FilePaneWidget) Render(r Rect, ctx RenderContext) string {
	if r.W > 0 || r.H > 0 {
		w.Layout(r)
	}
	return ui.ANSIFrame(w.renderBuf(ctx.Focused), CursorPos{})
}

func (w *FilePaneWidget) RenderBuf() CellBuf {
	return w.renderBuf(false)
}

func (w *FilePaneWidget) renderBuf(focused bool) CellBuf {
	w.drainPendingResults()
	w.drainSnapshotChanges()
	if w.mode == GitNavMode {
		return renderGitNavigator(w.Width, w.Height, w.Title, focused, w.nav, w.searching, w.searchText, w.searchPos)
	}
	w.ensureSelectedColumnVisible()
	titlePrefix := ""
	if w.mode == GitSnapshotMode {
		titlePrefix = w.snapshotTitlePrefix
	}
	return renderFilePane(paneRenderState{
		Title:                  w.Title,
		TitlePrefix:            titlePrefix,
		Dir:                    w.dir,
		SnapshotBanner:         w.snapshotBanner,
		SnapshotMetaLine:       w.snapshotMetaLine,
		SnapshotHeaderSelected: w.mode == GitSnapshotMode && w.snapshotHeaderSelected,
		Width:                  w.Width,
		Height:          w.Height,
		Focused:         focused,
		Items:           w.items,
		SelectedIdx:     w.selectedIdx,
		FirstVisibleCol: w.firstVisibleCol,
		LastMeta:        w.lastMeta,
		LastTotal:       w.lastTotal,
		HasLastTotal:    w.hasLastTotal,
		StatsDone:       w.statsDone,
		Searching:       w.searching,
		SearchText:      w.searchText,
		SearchPos:       w.searchPos,
		SearchMatch:     w.searchMatch,
		NumberPrinter:   w.numberPrinter,
	})
}

func (w *FilePaneWidget) itemsPerCol() int {
	_, itemsPerCol := w.gridMetrics()
	return itemsPerCol
}

// Mode returns the pane's active view mode (DirMode, GitNavMode, or GitSnapshotMode).
func (w *FilePaneWidget) Mode() PaneMode {
	if w == nil {
		return DirMode
	}
	return w.mode
}

// Navigator returns the active GitNavigatorState when in GitNavMode.
func (w *FilePaneWidget) Navigator() *GitNavigatorState {
	if w == nil {
		return nil
	}
	return w.nav
}

// SnapshotTreeFS returns the read-only TreeFS when in GitSnapshotMode.
func (w *FilePaneWidget) SnapshotTreeFS() *gitcore.TreeFS {
	if w == nil {
		return nil
	}
	return w.snapshotTreeFS
}

// SnapshotMountPath returns the usermount path when mounted on Rusticated/WASM.
func (w *FilePaneWidget) SnapshotMountPath() string {
	if w == nil {
		return ""
	}
	return w.snapshotMountPath
}

// SnapshotRepoRoot returns the source repository root when in GitNavMode or GitSnapshotMode.
func (w *FilePaneWidget) SnapshotRepoRoot() string {
	if w == nil {
		return ""
	}
	return w.snapshotRepoRoot
}

// SnapshotCommitHash returns the active snapshot commit hash.
func (w *FilePaneWidget) SnapshotCommitHash() string {
	if w == nil {
		return ""
	}
	return w.snapshotCommitHash
}

// SnapshotHeaderSelected reports whether the selectable commit header is currently highlighted.
func (w *FilePaneWidget) SnapshotHeaderSelected() bool {
	return w != nil && w.mode == GitSnapshotMode && w.snapshotHeaderSelected
}

// SnapshotRelPath converts an item name in the current snapshot directory to a repo-relative slash path.
func (w *FilePaneWidget) SnapshotRelPath(itemName string) string {
	if w == nil || w.mode != GitSnapshotMode {
		return itemName
	}
	rootPrefix := w.snapshotMountPath
	if rootPrefix == "" {
		rootPrefix = "/.git/" + w.snapshotShortHash()
	}
	curClean := strings.Trim(strings.ReplaceAll(w.dir, `\`, "/"), "/")
	rootClean := strings.Trim(strings.ReplaceAll(rootPrefix, `\`, "/"), "/")
	rel := strings.Trim(strings.TrimPrefix(curClean, rootClean), "/")
	if rel == "" {
		return itemName
	}
	return rel + "/" + itemName
}

func (w *FilePaneWidget) snapshotShortHash() string {
	if len(w.snapshotCommitHash) > 7 {
		return w.snapshotCommitHash[:7]
	}
	return w.snapshotCommitHash
}

func (w *FilePaneWidget) cancelSnapshotChanges() {
	if w == nil {
		return
	}
	if w.snapshotChangeCancel != nil {
		w.snapshotChangeCancel()
		w.snapshotChangeCancel = nil
	}
	w.snapshotChangeGen++
}

func (w *FilePaneWidget) startSnapshotChanges() {
	if w == nil || w.snapshotTreeFS == nil {
		return
	}
	w.cancelSnapshotChanges()
	gen := w.snapshotChangeGen
	if w.snapshotChangeCh == nil {
		w.snapshotChangeCh = make(chan snapshotChangeResult, 2)
	}
	tfs := w.snapshotTreeFS
	dispatch := w.OnDispatch
	ch := w.snapshotChangeCh
	ctx, cancel := context.WithCancel(context.Background())
	w.snapshotChangeCancel = cancel
	done := make(chan struct{})
	w.snapshotChangeDone = done

	go func() {
		defer close(done)
		changes, err := tfs.ComputeChanges(ctx)
		if err != nil || ctx.Err() != nil {
			return
		}
		res := snapshotChangeResult{gen: gen, changes: changes}
		if dispatch != nil {
			dispatch(func() {
				w.applySnapshotChanges(res)
			})
			return
		}
		select {
		case ch <- res:
		default:
		}
	}()
}

func (w *FilePaneWidget) startDirChanges(svc FSService) {
	if w == nil {
		return
	}
	w.cancelSnapshotChanges()
	if _, ok := svc.(*OsFSService); !ok || w.dir == "" {
		return
	}
	gen := w.snapshotChangeGen
	if w.snapshotChangeCh == nil {
		w.snapshotChangeCh = make(chan snapshotChangeResult, 2)
	}
	dir := w.dir
	names := make([]string, 0, len(w.items))
	for _, it := range w.items {
		if it.name != ".." {
			names = append(names, it.name)
		}
	}
	dispatch := w.OnDispatch
	ch := w.snapshotChangeCh
	ctx, cancel := context.WithCancel(context.Background())
	w.snapshotChangeCancel = cancel
	done := make(chan struct{})
	w.snapshotChangeDone = done

	go func() {
		defer close(done)
		changes, err := gitcore.DirChangeStatus(ctx, dir, names)
		if err != nil || ctx.Err() != nil {
			return
		}
		res := snapshotChangeResult{gen: gen, isDirMode: true, changes: changes}
		if dispatch != nil {
			dispatch(func() {
				w.applySnapshotChanges(res)
			})
			return
		}
		select {
		case ch <- res:
		default:
		}
	}()
}

// WaitGitChanges blocks until any in-flight async Git change-marker computation
// completes or ctx expires.
func (w *FilePaneWidget) WaitGitChanges(ctx context.Context) error {
	if w == nil {
		return nil
	}
	w.drainSnapshotChanges()
	done := w.snapshotChangeDone
	if done == nil {
		return nil
	}
	select {
	case <-done:
		w.drainSnapshotChanges()
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (w *FilePaneWidget) applySnapshotChanges(res snapshotChangeResult) {
	if w == nil || res.gen != w.snapshotChangeGen {
		return
	}
	if res.isDirMode {
		if w.mode != DirMode {
			return
		}
		for i := range w.items {
			if w.items[i].name == ".." {
				continue
			}
			w.items[i].gitChange = res.changes[w.items[i].name]
		}
		return
	}
	if w.mode != GitSnapshotMode {
		return
	}
	for i := range w.items {
		if w.items[i].name == ".." {
			continue
		}
		rel := w.SnapshotRelPath(w.items[i].name)
		w.items[i].gitChange = res.changes[rel]
	}
}

func (w *FilePaneWidget) drainSnapshotChanges() {
	if w == nil || w.snapshotChangeCh == nil {
		return
	}
	for {
		select {
		case res := <-w.snapshotChangeCh:
			w.applySnapshotChanges(res)
		default:
			return
		}
	}
}

// EnterGitNavigator switches this pane into GitNavMode for repoPath.
func (w *FilePaneWidget) EnterGitNavigator(repoPath string, focusHash string) error {
	nav, err := NewGitNavigator(repoPath)
	if err != nil {
		return err
	}
	nav.onDispatch = w.OnDispatch
	if focusHash != "" {
		nav.SelectByHash(focusHash)
	}
	w.cancelSnapshotChanges()
	if w.nav != nil {
		w.nav.Close()
	}
	w.CloseSearch()
	w.nav = nav
	w.mode = GitNavMode
	w.snapshotRepoRoot = nav.Root()
	w.Title = "git: " + filepath.Base(nav.Root())
	return nil
}

// ExitGitNavigator returns this pane from GitNavMode to DirMode at the repo root focusing .git.
func (w *FilePaneWidget) ExitGitNavigator() {
	if w == nil || w.mode != GitNavMode {
		return
	}
	repoRoot := w.snapshotRepoRoot
	w.ResetToDirMode()
	if repoRoot != "" {
		_ = w.LoadDirFocus(repoRoot, ".git")
	}
}

// ResetToDirMode clears GitNavMode or GitSnapshotMode state and restores the
// original filesystem service without triggering a directory load.
func (w *FilePaneWidget) ResetToDirMode() {
	if w == nil || w.mode == DirMode {
		return
	}
	w.cancelSnapshotChanges()
	if w.nav != nil {
		w.nav.Close()
		w.nav = nil
	}
	w.CloseSearch()
	w.mode = DirMode
	w.snapshotBanner = ""
	w.snapshotMetaLine = ""
	w.snapshotHeaderSelected = false
	w.snapshotTitlePrefix = ""
	w.snapshotTreeFS = nil
	w.snapshotMountPath = ""
	w.snapshotCommitHash = ""
	w.snapshotRepoRoot = ""
	if w.origService != nil {
		w.service = w.origService
		w.origService = nil
	}
}

func (w *FilePaneWidget) snapshotTitleForDir() string {
	shortHash := w.snapshotShortHash()
	rootPrefix := w.snapshotMountPath
	if rootPrefix == "" {
		rootPrefix = "/.git/" + shortHash
	}
	curClean := strings.Trim(strings.ReplaceAll(w.dir, `\`, "/"), "/")
	rootClean := strings.Trim(strings.ReplaceAll(rootPrefix, `\`, "/"), "/")
	rel := strings.Trim(strings.TrimPrefix(curClean, rootClean), "/")
	if rel == "" {
		return shortHash
	}
	parts := strings.Split(rel, "/")
	if len(parts) == 1 {
		return shortHash + "/" + parts[0]
	}
	return shortHash + "/.../" + parts[len(parts)-1]
}

// EnterGitSnapshot switches this pane into read-only GitSnapshotMode backed by treeFS.
func (w *FilePaneWidget) EnterGitSnapshot(repoRoot, commitHash string, branches []string, treeFS *gitcore.TreeFS, mountPath string) error {
	if w.origService == nil {
		w.origService = w.service
	}
	shortHash := commitHash
	if len(shortHash) > 7 {
		shortHash = shortHash[:7]
	}
	rootVirtual := mountPath
	if rootVirtual == "" {
		rootVirtual = "/.git/" + shortHash
	}
	msg := ""
	ts := ""
	metaParts := make([]string, 0, 3)
	if treeFS != nil {
		msg = treeFS.Message()
		if author := treeFS.AuthorName(); author != "" {
			metaParts = append(metaParts, author)
		}
		if !treeFS.ModTime().IsZero() {
			ts = treeFS.ModTime().Local().Format("2006-01-02 15:04")
			metaParts = append(metaParts, ts)
		}
	}
	if len(branches) > 0 {
		metaParts = append(metaParts, strings.Join(branches, ", "))
	}

	w.CloseSearch()
	w.mode = GitSnapshotMode
	w.snapshotRepoRoot = repoRoot
	w.snapshotCommitHash = commitHash
	w.snapshotMountPath = mountPath
	w.snapshotTreeFS = treeFS
	w.snapshotBanner = msg
	w.snapshotMetaLine = strings.Join(metaParts, " · ")
	w.snapshotHeaderSelected = false
	w.snapshotTitlePrefix = ts
	w.service = &TreeFSService{TreeFS: treeFS, Prefix: rootVirtual}
	w.dir = rootVirtual
	return w.LoadDirFocus(rootVirtual, "")
}

// ExitGitSnapshot leaves GitSnapshotMode and restores GitNavMode on the same commit.
func (w *FilePaneWidget) ExitGitSnapshot() {
	if w == nil || w.mode != GitSnapshotMode {
		return
	}
	w.cancelSnapshotChanges()
	repoRoot := w.snapshotRepoRoot
	commitHash := w.snapshotCommitHash
	w.CloseSearch()
	w.snapshotBanner = ""
	w.snapshotMetaLine = ""
	w.snapshotHeaderSelected = false
	w.snapshotTitlePrefix = ""
	w.snapshotTreeFS = nil
	w.snapshotMountPath = ""
	if w.origService != nil {
		w.service = w.origService
		w.origService = nil
	}
	if w.nav != nil {
		w.mode = GitNavMode
		w.nav.SelectByHash(commitHash)
		w.Title = "git: " + filepath.Base(repoRoot)
		return
	}
	if err := w.EnterGitNavigator(repoRoot, commitHash); err != nil {
		w.mode = DirMode
		_ = w.LoadDirFocus(repoRoot, ".git")
	}
}

// ActivateSelected steps into the selected directory (focusing the previous child
// directory name when ascending via "..") or invokes OnOpenFile for regular files.
func (w *FilePaneWidget) ActivateSelected() bool {
	if w == nil {
		return false
	}
	if w.mode == GitNavMode {
		if w.nav == nil {
			return false
		}
		if w.nav.InspectorFocused() {
			row, ok := w.nav.SelectedRow()
			if !ok || row.IsWorkingTree || row.Hash == "" {
				return true
			}
			if f, isFile := w.nav.SelectedInspectorFile(); isFile {
				if w.OnOpenCommitFile != nil {
					w.OnOpenCommitFile(w.nav.Root(), row.Hash, f.Path, f.Status)
				}
				return true
			}
			if w.OnEditCommit != nil {
				w.OnEditCommit(w.nav.Root(), row.Hash)
			}
			return true
		}
		if w.nav.IsParentSelected() {
			if w.OnExitGit != nil {
				w.OnExitGit(w.nav.Root())
			} else {
				w.ExitGitNavigator()
			}
			return true
		}
		row, ok := w.nav.SelectedRow()
		if !ok || row.IsWorkingTree {
			return false
		}
		if w.OnOpenCommit != nil {
			w.OnOpenCommit(w.nav.Root(), row.Hash, row.Branches)
			return true
		}
		return false
	}
	if w.mode == GitSnapshotMode && w.snapshotHeaderSelected {
		if w.OnEditCommit != nil {
			w.OnEditCommit(w.snapshotRepoRoot, w.snapshotCommitHash)
		}
		return true
	}
	item, ok := w.SelectedItem()
	if !ok {
		return false
	}
	if w.mode == DirMode && item.name == ".git" && w.OnEnterGit != nil {
		w.OnEnterGit(filepath.Join(w.dir, ".git"))
		return true
	}
	if w.mode == GitSnapshotMode && item.name == ".." {
		rootPrefix := w.snapshotMountPath
		if rootPrefix == "" {
			rootPrefix = "/.git/" + w.snapshotShortHash()
		}
		curClean := strings.Trim(strings.ReplaceAll(w.dir, `\`, "/"), "/")
		rootClean := strings.Trim(strings.ReplaceAll(rootPrefix, `\`, "/"), "/")
		if curClean == rootClean {
			if w.OnExitSnapshot != nil {
				w.OnExitSnapshot(w.snapshotRepoRoot, w.snapshotCommitHash)
			} else {
				w.ExitGitSnapshot()
			}
			return true
		}
	}
	if item.isDir {
		if item.name == ".." {
			prevBase := filepath.Base(w.dir)
			target := filepath.Dir(w.dir)
			_ = w.LoadDirFocus(target, prevBase)
		} else {
			target := filepath.Join(w.dir, item.name)
			_ = w.LoadDirFocus(target, "")
		}
		return true
	}
	if w.mode == GitSnapshotMode && w.OnSnapshotOpenFile != nil {
		rel := w.SnapshotRelPath(item.name)
		w.OnSnapshotOpenFile(w.snapshotTreeFS, rel, w.snapshotShortHash()+":"+rel)
		return true
	}
	if w.OnOpenFile != nil {
		w.OnOpenFile(filepath.Join(w.dir, item.name))
		return true
	}
	return false
}

// HandleEvent processes canonical x/input.Event navigation and actions.
func (w *FilePaneWidget) HandleEvent(e input.Event) bool {
	if w == nil {
		return false
	}
	var ev input.KeyPressEvent
	switch k := e.(type) {
	case input.KeyPressEvent:
		ev = k
	case *input.KeyPressEvent:
		if k == nil {
			return false
		}
		ev = *k
	default:
		return false
	}

	if w.mode == GitNavMode && w.nav != nil {
		if w.nav.InspectorFocused() {
			switch ev.String() {
			case "left", "esc":
				w.nav.SetInspectorFocused(false)
				return true
			case "up":
				w.nav.MoveInspector(-1)
				return true
			case "down":
				w.nav.MoveInspector(1)
				return true
			case "enter":
				row, ok := w.nav.SelectedRow()
				if !ok || row.IsWorkingTree || row.Hash == "" {
					return true
				}
				if f, isFile := w.nav.SelectedInspectorFile(); isFile {
					if w.OnOpenCommitFile != nil {
						w.OnOpenCommitFile(w.nav.Root(), row.Hash, f.Path, f.Status)
					}
					return true
				}
				if w.OnEditCommit != nil {
					w.OnEditCommit(w.nav.Root(), row.Hash)
				}
				return true
			case "f4":
				if row, ok := w.nav.SelectedRow(); ok && !row.IsWorkingTree && row.Hash != "" && w.OnEditCommit != nil {
					w.OnEditCommit(w.nav.Root(), row.Hash)
				}
				return true
			}
			return false
		}
		switch ev.String() {
		case "up":
			w.nav.Move(-1)
			return true
		case "down":
			w.nav.Move(1)
			return true
		case "right":
			if w.nav.IsRightSplit() {
				if row, ok := w.nav.SelectedRow(); ok && !row.IsWorkingTree && row.Hash != "" {
					w.nav.SetInspectorFocused(true)
					return true
				}
			}
			return false
		case "f4":
			if row, ok := w.nav.SelectedRow(); ok && !row.IsWorkingTree && row.Hash != "" && w.OnEditCommit != nil {
				w.OnEditCommit(w.nav.Root(), row.Hash)
				return true
			}
			return false
		case "pgup":
			step := max(1, w.Height-4)
			w.nav.Move(-step)
			return true
		case "pgdown":
			step := max(1, w.Height-4)
			w.nav.Move(step)
			return true
		case "home", "left":
			w.nav.Select(0)
			return true
		case "end":
			w.nav.Select(w.nav.visibleCount() - 1)
			return true
		case "enter":
			return w.ActivateSelected()
		case "esc":
			if w.OnExitGit != nil {
				w.OnExitGit(w.nav.Root())
			} else {
				w.ExitGitNavigator()
			}
			return true
		}
		return false
	}

	if w.mode == GitSnapshotMode && w.snapshotBanner != "" {
		if w.snapshotHeaderSelected {
			switch ev.String() {
			case "down":
				w.snapshotHeaderSelected = false
				w.selectIndex(0)
				return true
			case "enter", "f4":
				if w.OnEditCommit != nil {
					w.OnEditCommit(w.snapshotRepoRoot, w.snapshotCommitHash)
				}
				return true
			case "up":
				return true
			case "left", "right", "home", "end", "pgup", "pgdown":
				w.snapshotHeaderSelected = false
			}
		} else if ev.String() == "up" && w.selectedIdx == 0 {
			w.snapshotHeaderSelected = true
			return true
		}
	}

	switch ev.String() {
	case "up":
		w.selectIndex(w.selectedIdx - 1)
		return true
	case "down":
		w.selectIndex(w.selectedIdx + 1)
		return true
	case "left":
		step := w.itemsPerCol()
		w.selectIndex(w.selectedIdx - step)
		return true
	case "right":
		step := w.itemsPerCol()
		w.selectIndex(w.selectedIdx + step)
		return true
	case "pgup":
		numCols, itemsPerCol := w.gridMetrics()
		step := itemsPerCol * numCols
		w.firstVisibleCol -= numCols
		w.selectIndex(w.selectedIdx - step)
		return true
	case "pgdown":
		numCols, itemsPerCol := w.gridMetrics()
		step := itemsPerCol * numCols
		w.firstVisibleCol += numCols
		w.selectIndex(w.selectedIdx + step)
		return true
	case "home":
		w.selectIndex(0)
		return true
	case "end":
		w.selectIndex(len(w.items) - 1)
		return true
	case "insert":
		w.MarkToggle(w.selectedIdx)
		if w.selectedIdx+1 < len(w.items) {
			w.selectIndex(w.selectedIdx + 1)
		} else {
			w.requestSelectedRefresh()
		}
		return true
	case "enter":
		return w.ActivateSelected()
	case "backspace":
		if w.dir != "" {
			prevBase := filepath.Base(w.dir)
			_ = w.LoadDirFocus(filepath.Dir(w.dir), prevBase)
			return true
		}
	}
	return false
}

var _ Widget = (*FilePaneWidget)(nil)

// DualPaneWidget owns two FilePaneWidgets and routes keyboard input to the active one.
type DualPaneWidget struct {
	Left   *FilePaneWidget
	Right  *FilePaneWidget
	Width  int
	Height int
	X      int
	Y      int

	activePane int // 0=left, 1=right
}

func NewDualPaneWidget() *DualPaneWidget {
	dp := &DualPaneWidget{
		Left:  NewFilePaneWidget(""),
		Right: NewFilePaneWidget(""),
	}
	dp.SetActivePane(0)
	return dp
}

func (w *DualPaneWidget) Measure(c Constraints) Size {
	if w == nil {
		return Size{}
	}
	if c.MaxW <= 0 {
		c.MaxW = 80
	}
	if c.MaxH <= 0 {
		c.MaxH = 20
	}
	return Size{W: c.MaxW, H: c.MaxH}
}

func (w *DualPaneWidget) Layout(r Rect) {
	if w == nil {
		return
	}
	w.X = r.X
	w.Y = r.Y
	w.Width = r.W
	w.Height = r.H
	if w.Left == nil {
		w.Left = NewFilePaneWidget("")
	}
	if w.Right == nil {
		w.Right = NewFilePaneWidget("")
	}
	leftW := 0
	if w.Width > 0 {
		leftW = (w.Width - 1) / 2
	}
	if leftW < 0 {
		leftW = 0
	}
	rightX := leftW + 1
	if rightX >= w.Width {
		rightX = w.Width - 1
	}
	rightW := w.Width - rightX
	if rightW < 0 {
		rightW = 0
	}
	if w.Width <= 1 {
		leftW = w.Width
		rightX = 0
		rightW = 0
	}
	w.Left.Layout(Rect{X: r.X, Y: r.Y, W: leftW, H: r.H})
	if rightW > 0 {
		w.Right.Layout(Rect{X: r.X + rightX, Y: r.Y, W: rightW, H: r.H})
	} else {
		w.Right.Layout(Rect{X: r.X + leftW, Y: r.Y, W: 0, H: r.H})
	}
}

func (w *DualPaneWidget) Render(r Rect, ctx RenderContext) string {
	if r.W > 0 || r.H > 0 {
		w.Layout(r)
	}
	return ui.ANSIFrame(w.renderBuf(ctx.Focused), CursorPos{})
}

func (w *DualPaneWidget) RenderBuf() CellBuf {
	return w.renderBuf(false)
}

func (w *DualPaneWidget) renderBuf(focused bool) CellBuf {
	buf := NewCellBuf(w.Width, w.Height)
	if w == nil || w.Width <= 0 || w.Height <= 0 {
		return buf
	}
	buf.Fill(Rect{X: 0, Y: 0, W: w.Width, H: w.Height}, makeCell(' ', colorWhite, colorBlue, false))
	if w.Left != nil {
		leftBuf := w.Left.renderBuf(focused && w.activePane == 0)
		if leftBuf.Width > 0 && leftBuf.Height > 0 {
			buf.Blit(leftBuf, w.Left.X-w.X, w.Left.Y-w.Y)
		}
	}
	if w.Right != nil {
		rightBuf := w.Right.renderBuf(focused && w.activePane == 1)
		if rightBuf.Width > 0 && rightBuf.Height > 0 {
			buf.Blit(rightBuf, w.Right.X-w.X, w.Right.Y-w.Y)
		}
	}
	if w.Width > 1 {
		dividerX := w.Left.Width
		if dividerX < 0 {
			dividerX = 0
		}
		if dividerX >= w.Width {
			dividerX = w.Width - 1
		}
		if dividerX >= 0 && dividerX < w.Width {
			for y := 0; y < w.Height; y++ {
				switch y {
				case 0:
					if dividerX-1 >= 0 {
						buf.Set(dividerX-1, y, makeCell('─', colorGray, colorBlue, false))
					}
					if dividerX+1 < w.Width {
						buf.Set(dividerX+1, y, makeCell('─', colorGray, colorBlue, false))
					}
					buf.Set(dividerX, y, makeCell('┬', colorGray, colorBlue, false))
				case w.Height - 1:
					if dividerX-1 >= 0 {
						buf.Set(dividerX-1, y, makeCell('─', colorGray, colorBlue, false))
					}
					if dividerX+1 < w.Width {
						buf.Set(dividerX+1, y, makeCell('─', colorGray, colorBlue, false))
					}
					buf.Set(dividerX, y, makeCell('┴', colorGray, colorBlue, false))
				default:
					leftConnects := false
					if dividerX-1 >= 0 {
						g := buf.Get(dividerX-1, y).Grapheme
						leftConnects = g == "┤" || g == "─" || g == "┼"
					}
					rightConnects := false
					if dividerX+1 < w.Width {
						g := buf.Get(dividerX+1, y).Grapheme
						rightConnects = g == "├" || g == "─" || g == "┼"
					}
					switch {
					case leftConnects && rightConnects:
						buf.Set(dividerX-1, y, makeCell('─', colorGray, colorBlue, false))
						buf.Set(dividerX+1, y, makeCell('─', colorGray, colorBlue, false))
						buf.Set(dividerX, y, makeCell('┼', colorGray, colorBlue, false))
					case leftConnects:
						buf.Set(dividerX-1, y, makeCell('─', colorGray, colorBlue, false))
						if dividerX+1 < w.Width && buf.Get(dividerX+1, y).Grapheme == "│" {
							buf.Set(dividerX+1, y, makeCell(' ', colorWhite, colorBlue, false))
						}
						buf.Set(dividerX, y, makeCell('┤', colorGray, colorBlue, false))
					case rightConnects:
						if dividerX-1 >= 0 && buf.Get(dividerX-1, y).Grapheme == "│" {
							buf.Set(dividerX-1, y, makeCell(' ', colorWhite, colorBlue, false))
						}
						buf.Set(dividerX+1, y, makeCell('─', colorGray, colorBlue, false))
						buf.Set(dividerX, y, makeCell('├', colorGray, colorBlue, false))
					default:
						if dividerX-1 >= 0 && buf.Get(dividerX-1, y).Grapheme == "│" {
							buf.Set(dividerX-1, y, makeCell(' ', colorWhite, colorBlue, false))
						}
						if dividerX+1 < w.Width && buf.Get(dividerX+1, y).Grapheme == "│" {
							buf.Set(dividerX+1, y, makeCell(' ', colorWhite, colorBlue, false))
						}
						buf.Set(dividerX, y, makeCell('│', colorGray, colorBlue, false))
					}
				}
			}
		}
	}
	return buf
}

// HandleEvent routes Tab to toggle the active pane; all other events go to the active child.
func (w *DualPaneWidget) HandleEvent(e input.Event) bool {
	if w == nil {
		return false
	}
	var ev input.KeyPressEvent
	switch k := e.(type) {
	case input.KeyPressEvent:
		ev = k
	case *input.KeyPressEvent:
		if k == nil {
			return false
		}
		ev = *k
	default:
		return false
	}

	if ev.String() == "tab" {
		w.ToggleActivePane()
		return true
	}
	if w.activePane == 0 && w.Left != nil {
		return w.Left.HandleEvent(ev)
	}
	if w.Right != nil {
		return w.Right.HandleEvent(ev)
	}
	return false
}

func (w *DualPaneWidget) ActivePaneIndex() int {
	if w == nil {
		return 0
	}
	return w.activePane
}

func (w *DualPaneWidget) SetActivePane(idx int) {
	if w == nil || (idx != 0 && idx != 1) {
		return
	}
	w.activePane = idx
}

func (w *DualPaneWidget) ToggleActivePane() {
	if w == nil {
		return
	}
	w.SetActivePane(1 - w.activePane)
}

func (w *DualPaneWidget) SetActivePaneBridge(idx int) {
	w.SetActivePane(idx)
}

// SetFSService wires a filesystem service into both child panes.
func (w *DualPaneWidget) SetFSService(s FSService) {
	if w == nil {
		return
	}
	if w.Left != nil {
		w.Left.SetService(s)
	}
	if w.Right != nil {
		w.Right.SetService(s)
	}
}

// SetOnDispatch wires a UI-goroutine dispatch callback into both child panes.
func (w *DualPaneWidget) SetOnDispatch(fn func(func())) {
	if w == nil {
		return
	}
	if w.Left != nil {
		w.Left.OnDispatch = fn
	}
	if w.Right != nil {
		w.Right.OnDispatch = fn
	}
}

// WaitStats waits for both child panes' active stat sweeps to complete.
func (w *DualPaneWidget) WaitStats(ctx context.Context) error {
	if w == nil {
		return nil
	}
	if w.Left != nil {
		if err := w.Left.WaitStats(ctx); err != nil {
			return err
		}
	}
	if w.Right != nil {
		if err := w.Right.WaitStats(ctx); err != nil {
			return err
		}
	}
	return nil
}

// Close stops background stat workers in both child panes.
func (w *DualPaneWidget) Close() {
	if w == nil {
		return
	}
	if w.Left != nil {
		w.Left.Close()
	}
	if w.Right != nil {
		w.Right.Close()
	}
}

// ActivePane returns the currently focused child pane.
func (w *DualPaneWidget) ActivePane() *FilePaneWidget {
	if w == nil {
		return nil
	}
	if w.activePane == 0 {
		return w.Left
	}
	return w.Right
}

func (w *DualPaneWidget) PaneFor(p pane) *FilePaneWidget {
	if w == nil {
		return nil
	}
	switch p {
	case leftPane:
		return w.Left
	case rightPane:
		return w.Right
	default:
		return nil
	}
}

func (w *DualPaneWidget) LoadDirForPane(p pane, path string, focusName string) {
	if w == nil {
		return
	}
	filePane := w.PaneFor(p)
	if filePane == nil {
		return
	}
	_ = filePane.LoadDirFocus(path, focusName)
}

// RefreshBoth reloads both Left and Right panes from disk, preserving their current selection names.
func (w *DualPaneWidget) RefreshBoth() {
	if w == nil {
		return
	}
	if w.Left != nil {
		_ = w.Left.Refresh()
	}
	if w.Right != nil {
		_ = w.Right.Refresh()
	}
}

func (w *DualPaneWidget) MoveCursorHorizontal(dir int, height int) {
	if w == nil {
		return
	}
	filePane := w.ActivePane()
	if filePane == nil || len(filePane.Items()) == 0 {
		return
	}
	itemsPerCol := height - 2
	if itemsPerCol <= 0 {
		itemsPerCol = 1
	}
	newIdx := filePane.SelectedIndex() + (dir * itemsPerCol)
	if newIdx < 0 {
		newIdx = 0
	}
	if newIdx >= len(filePane.Items()) {
		newIdx = len(filePane.Items()) - 1
	}
	filePane.Select(newIdx)
}

// OtherPane returns the non-active child pane.
func (w *DualPaneWidget) OtherPane() *FilePaneWidget {
	if w == nil {
		return nil
	}
	if w.activePane == 0 {
		return w.Right
	}
	return w.Left
}

// OtherDir returns the directory of the non-active pane.
func (w *DualPaneWidget) OtherDir() string {
	p := w.OtherPane()
	if p == nil {
		return ""
	}
	return p.Dir()
}

func (w *DualPaneWidget) ActiveDir() string {
	if w == nil {
		return ""
	}
	if w.activePane == 0 && w.Left != nil {
		return w.Left.Dir()
	}
	if w.Right != nil {
		return w.Right.Dir()
	}
	return ""
}

func (w *DualPaneWidget) ActiveSelectedItem() (fileItem, bool) {
	if w == nil {
		return fileItem{}, false
	}
	if w.activePane == 0 && w.Left != nil {
		return w.Left.SelectedItem()
	}
	if w.Right != nil {
		return w.Right.SelectedItem()
	}
	return fileItem{}, false
}

var _ Widget = (*DualPaneWidget)(nil)

// dirTitleName returns a display title for a directory path.
func dirTitleName(path string) string {
	path = filepath.Clean(path)
	trimmed := strings.TrimRight(path, "/\\")
	if trimmed == "" || trimmed == "." {
		if path == "" || path == "." {
			return " . "
		}
		return " / "
	}
	base := filepath.Base(path)
	if base == "\\" || base == "/" {
		return " " + path + " "
	}
	return " " + base + " "
}
