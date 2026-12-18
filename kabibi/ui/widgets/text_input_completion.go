package widgets

import (
	"context"
	"time"

	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

var speculativeCompletionDelay = time.Second

// SetSpeculativeCompletionDelayForTest overrides the speculative completion debounce
// duration and returns a restore function.
func SetSpeculativeCompletionDelayForTest(d time.Duration) func() {
	prev := speculativeCompletionDelay
	speculativeCompletionDelay = d
	return func() {
		speculativeCompletionDelay = prev
	}
}

// CompletionCandidate describes one completion suggestion for TextInput.
type CompletionCandidate struct {
	Display     string
	Insert      string
	Space       bool
	Description string
}

// CompletionRequest is an immutable snapshot passed to pure completion providers.
type CompletionRequest struct {
	Value       string
	Cursor      int
	Gen         uint64
	Speculative bool
}

// CompletionResult is an immutable completion outcome delivered back to the UI goroutine.
type CompletionResult struct {
	Gen         uint64
	Value       string
	Cursor      int
	Speculative bool
	Candidates  []CompletionCandidate
}

// CompleteCandidatesFunc computes completion candidates for an immutable request.
type CompleteCandidatesFunc func(ctx context.Context, req CompletionRequest) []CompletionCandidate

type completionState struct {
	candidates      []CompletionCandidate
	speculative     bool
	active          bool
	pending         bool
	selected        int
	originalValue   string
	originalCursor  int
	previewStart    int
	previewEnd      int
	preview         bool
	scrollOffset    int
	scrollDirection int
}

// CompletionActive reports whether an explicit completion session is active.
func (w *TextInput) CompletionActive() bool {
	if w == nil {
		return false
	}
	w.drainCompletionResults()
	return w.completion != nil && w.completion.active
}

// CompletionMenuVisible reports whether the completion menu row is currently shown.
func (w *TextInput) CompletionMenuVisible() bool {
	if w == nil {
		return false
	}
	w.drainCompletionResults()
	return completionHasMenu(w.completion)
}

// CompletionVisible reports whether any completion UI (menu or speculative ghost) is visible.
func (w *TextInput) CompletionVisible() bool {
	if w == nil {
		return false
	}
	w.drainCompletionResults()
	return w.completion != nil
}

// SetSpeculativeCompletionForTest sets speculative completion candidates synchronously for tests.
func (w *TextInput) SetSpeculativeCompletionForTest(candidates []CompletionCandidate) {
	if w == nil || len(candidates) == 0 {
		return
	}
	w.completion = &completionState{
		candidates:  candidates,
		speculative: true,
		selected:    -1,
	}
}

// RequestCompletion triggers or cycles explicit completion.
func (w *TextInput) RequestCompletion() bool {
	if w == nil {
		return false
	}
	w.drainCompletionResults()
	if state := w.completion; state != nil {
		if state.active {
			if !state.pending && len(state.candidates) > 0 {
				w.cycleCompletion(state, 1)
			}
			w.invalidate()
			return true
		}
		if state.speculative && len(state.candidates) > 1 {
			state.speculative = false
			state.active = true
			state.originalValue = string(w.value)
			state.originalCursor = w.cursor
			state.selected = 0
			state.scrollDirection = 1
			w.previewCompletion(state)
			w.invalidate()
			return true
		}
		if state.speculative && len(state.candidates) == 1 {
			w.applyCompletion(state.candidates[0])
			return true
		}
	}

	provider := w.completeCandidates
	if provider == nil {
		return false
	}

	w.cancelCompletion()
	w.completionGen++
	gen := w.completionGen
	req := CompletionRequest{
		Value:       string(w.value),
		Cursor:      w.cursor,
		Gen:         gen,
		Speculative: false,
	}
	w.completion = &completionState{active: true, pending: true}
	w.invalidate()

	w.launchCompletion(req, provider)
	return true
}

func (w *TextInput) deliverCompletionResult(
	res CompletionResult,
	dispatch ui.DispatchFunc,
	inv ui.InvalidateFunc,
	resultsCh chan CompletionResult,
) {
	if dispatch != nil {
		dispatch(func() {
			w.applyCompletionResult(res)
		})
		return
	}
	if resultsCh != nil {
		select {
		case resultsCh <- res:
		default:
			select {
			case <-resultsCh:
			default:
			}
			select {
			case resultsCh <- res:
			default:
			}
		}
	}
	if inv != nil {
		inv()
	}
}

func (w *TextInput) launchCompletion(req CompletionRequest, provider CompleteCandidatesFunc) {
	w.cancelCompletion()
	w.completionGen++
	req.Gen = w.completionGen
	ctx, cancel := context.WithCancel(context.Background())
	w.completionCancel = cancel
	dispatch := w.ctx.Dispatch
	inv := w.ctx.Invalidate
	resultsCh := w.completionResults

	go func() {
		if ctx.Err() != nil {
			return
		}
		candidates := provider(ctx, req)
		if ctx.Err() != nil {
			return
		}
		res := CompletionResult{
			Gen:         req.Gen,
			Value:       req.Value,
			Cursor:      req.Cursor,
			Speculative: req.Speculative,
			Candidates:  candidates,
		}
		w.deliverCompletionResult(res, dispatch, inv, resultsCh)
	}()
}

func (w *TextInput) drainCompletionResults() {
	if w == nil || w.completionResults == nil {
		return
	}
	for {
		select {
		case res := <-w.completionResults:
			w.applyCompletionResult(res)
		default:
			return
		}
	}
}

func (w *TextInput) applyCompletionResult(res CompletionResult) {
	if w == nil || res.Gen != w.completionGen || string(w.value) != res.Value || w.cursor != res.Cursor {
		return
	}
	if res.Speculative {
		if len(res.Candidates) == 0 {
			return
		}
		w.completion = &completionState{
			candidates:  res.Candidates,
			speculative: true,
			selected:    -1,
		}
		w.invalidate()
		return
	}

	if len(res.Candidates) == 0 {
		w.completion = nil
		w.invalidate()
		return
	}
	if len(res.Candidates) == 1 {
		w.applyCompletionLocked(res.Candidates[0])
		w.completion = nil
		w.inputChanged()
		return
	}
	w.completion = &completionState{
		candidates:     res.Candidates,
		active:         true,
		selected:       -1,
		originalValue:  res.Value,
		originalCursor: res.Cursor,
	}
	w.invalidate()
}

func (w *TextInput) cancelCompletion() {
	if w.completionCancel != nil {
		w.completionCancel()
		w.completionCancel = nil
	}
	if w.completionTimer != nil {
		w.completionTimer.Stop()
		w.completionTimer = nil
	}
}

func (w *TextInput) clearCompletion() {
	w.completionGen++
	w.cancelCompletion()
	w.completion = nil
}

func (w *TextInput) dismissCompletion() bool {
	state := w.completion
	if state == nil {
		return false
	}
	if state.preview {
		w.value = []rune(state.originalValue)
		w.cursor = clamp(state.originalCursor, 0, len(w.value))
		w.anchor = w.cursor
		w.selecting = false
	}
	w.clearCompletion()
	w.invalidate()
	return true
}

func (w *TextInput) scheduleSpeculativeCompletion() {
	provider := w.completeCandidates
	if provider == nil || len(w.value) == 0 {
		return
	}
	gen := w.completionGen
	value := string(w.value)
	cursor := w.cursor
	dispatch := w.ctx.Dispatch
	inv := w.ctx.Invalidate
	resultsCh := w.completionResults
	ctx, cancel := context.WithCancel(context.Background())
	w.completionCancel = cancel

	w.completionTimer = time.AfterFunc(speculativeCompletionDelay, func() {
		if ctx.Err() != nil {
			return
		}
		candidates := provider(ctx, CompletionRequest{
			Value:       value,
			Cursor:      cursor,
			Gen:         gen,
			Speculative: true,
		})
		if ctx.Err() != nil {
			return
		}
		w.deliverCompletionResult(CompletionResult{
			Gen:         gen,
			Value:       value,
			Cursor:      cursor,
			Speculative: true,
			Candidates:  candidates,
		}, dispatch, inv, resultsCh)
	})
}

func (w *TextInput) cycleCompletion(state *completionState, direction int) {
	count := len(state.candidates)
	if count == 0 {
		return
	}
	state.scrollDirection = direction
	if state.selected < 0 {
		if direction < 0 {
			state.selected = count - 1
		} else {
			state.selected = 0
		}
	} else {
		state.selected = (state.selected + direction + count) % count
	}
	w.previewCompletion(state)
}

func (w *TextInput) previewCompletion(state *completionState) {
	w.value = []rune(state.originalValue)
	w.cursor = clamp(state.originalCursor, 0, len(w.value))
	w.anchor = w.cursor
	w.selecting = false
	candidate := state.candidates[state.selected]
	state.previewStart = w.cursor
	state.previewEnd = state.previewStart + len([]rune(candidate.Insert))
	state.preview = true
	w.applyCompletionLocked(candidate)
}

func (w *TextInput) applyCompletion(candidate CompletionCandidate) {
	w.applyCompletionLocked(candidate)
	w.completion = nil
	w.inputChanged()
}

func (w *TextInput) applyCompletionLocked(candidate CompletionCandidate) {
	insert := []rune(candidate.Insert)
	if candidate.Space {
		insert = append(insert, ' ')
	}
	w.value = append(w.value[:w.cursor], append(insert, w.value[w.cursor:]...)...)
	w.cursor += len(insert)
	w.anchor = w.cursor
	w.selecting = false
	w.syncFirstInputAt()
}

func completionHasMenu(state *completionState) bool {
	if state == nil {
		return false
	}
	return len(state.candidates) > 1 ||
		(len(state.candidates) == 1 && state.candidates[0].Description != "")
}

func completionDisplay(value string, cursor int, state *completionState, styles []terminal.Style) (string, int, []terminal.Style) {
	if state == nil {
		return value, cursor, styles
	}
	runes := []rune(value)
	if state.preview {
		if len(styles) < len(runes) {
			styles = append(styles, make([]terminal.Style, len(runes)-len(styles))...)
		}
		start := max(0, min(state.previewStart, len(runes)))
		end := max(start, min(state.previewEnd, len(runes)))
		for i := start; i < end; i++ {
			styles[i] = styles[i].AddAttribute(terminal.CharUnderline)
		}
		return value, cursor, styles
	}
	if !state.speculative || len(state.candidates) != 1 {
		return value, cursor, styles
	}
	candidate := state.candidates[0]
	inserted := []rune(candidate.Insert)
	insert := append([]rune(nil), inserted...)
	if candidate.Space {
		insert = append(insert, ' ')
	}
	if len(insert) == 0 {
		return value, cursor, styles
	}
	if cursor < 0 || cursor > len(runes) {
		cursor = len(runes)
	}
	display := append([]rune(nil), runes[:cursor]...)
	display = append(display, insert...)
	display = append(display, runes[cursor:]...)
	if len(styles) < len(runes) {
		styles = append(styles, make([]terminal.Style, len(runes)-len(styles))...)
	}
	ghostStyle := terminal.NewStyle(0x808080, 0, terminal.CharResetBackgroundDefault)
	baseStyles := append([]terminal.Style(nil), styles...)
	if len(baseStyles) < len(runes) {
		baseStyles = append(baseStyles, make([]terminal.Style, len(runes)-len(baseStyles))...)
	}
	styles = append(append([]terminal.Style(nil), baseStyles[:cursor]...), make([]terminal.Style, len(insert))...)
	for i := range insert {
		style := ghostStyle
		if i < len(inserted) {
			style = style.AddAttribute(terminal.CharUnderline)
		}
		styles[cursor+i] = style
	}
	styles = append(styles, baseStyles[cursor:]...)
	return string(display), cursor, styles
}

func renderCompletionMenu(buf *terminal.CellBuf, row int, state *completionState) {
	if row < 0 || row >= buf.Height || state == nil {
		return
	}
	x := 0
	viewStart := max(0, state.scrollOffset)
	viewEnd := viewStart + buf.Width
	draw := func(absoluteX, width int, grapheme string, style terminal.Style) {
		if width <= 0 || absoluteX < viewStart || absoluteX+width > viewEnd {
			return
		}
		cellX := absoluteX - viewStart
		buf.Set(cellX, row, terminal.Cell{Grapheme: grapheme, Style: style})
		for offset := 1; offset < width; offset++ {
			buf.Set(cellX+offset, row, terminal.Cell{Style: style})
		}
	}
	for i, candidate := range state.candidates {
		if i > 0 {
			style := completionMenuItemStyle(state, -1)
			for j := 0; j < 2; j++ {
				draw(x, 1, " ", style)
				x++
			}
		}
		style := completionMenuItemStyle(state, i)
		for _, r := range candidate.Display {
			width := runeCellWidth(r)
			draw(x, width, string(r), style)
			x += width
		}
	}
	descriptionIndex := state.selected
	if descriptionIndex < 0 && len(state.candidates) == 1 {
		descriptionIndex = 0
	}
	if state.scrollOffset == 0 && descriptionIndex >= 0 && descriptionIndex < len(state.candidates) {
		description := state.candidates[descriptionIndex].Description
		if description != "" {
			descriptionWidth := 0
			for _, r := range description {
				descriptionWidth += runeCellWidth(r)
			}
			if x+2+descriptionWidth <= viewEnd {
				style := terminal.NewStyle(0x9AA9B8, 0, terminal.CharResetBackgroundDefault)
				x += 2
				for _, r := range description {
					width := runeCellWidth(r)
					draw(x, width, string(r), style)
					x += width
				}
			}
		}
	}
}

func completionMenuItemStyle(state *completionState, index int) terminal.Style {
	if index >= 0 && state.active && index == state.selected {
		return terminal.NewStyle(0, 0,
			terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault|terminal.CharUnderline)
	}
	return terminal.NewStyle(0x808080, 0, terminal.CharResetBackgroundDefault)
}

type completionMenuSpan struct {
	start int
	end   int
}

func completionMenuSpans(candidates []CompletionCandidate) []completionMenuSpan {
	spans := make([]completionMenuSpan, len(candidates))
	x := 0
	for i, candidate := range candidates {
		if i > 0 {
			x += 2
		}
		spans[i].start = x
		for _, r := range candidate.Display {
			x += runeCellWidth(r)
		}
		spans[i].end = x
	}
	return spans
}

func completionMenuScrollOffset(
	candidates []CompletionCandidate,
	selected, direction, currentOffset, width int,
) int {
	spans := completionMenuSpans(candidates)
	if width <= 0 || selected < 0 || selected >= len(spans) {
		return 0
	}
	span := spans[selected]
	itemWidth := span.end - span.start
	if itemWidth > width {
		return span.start
	}
	if span.start >= currentOffset && span.end <= currentOffset+width {
		return currentOffset
	}

	minOffset := max(0, span.end-width)
	maxOffset := span.start
	target := span.end - width
	switch {
	case direction < 0 && selected > 0:
		previous := spans[selected-1]
		peekWidth := completionMenuPeekWidth(candidates[selected-1].Display, true)
		target = previous.end - peekWidth
	case direction > 0 && selected+1 < len(spans):
		peekWidth := completionMenuPeekWidth(candidates[selected+1].Display, false)
		target = span.end + 2 + peekWidth - width
	}
	target = max(minOffset, min(target, maxOffset))
	return snapCompletionMenuOffset(candidates, target)
}

func completionMenuPeekWidth(value string, fromStart bool) int {
	runes := []rune(value)
	count := min(2, len(runes))
	width := 0
	for i := 0; i < count; i++ {
		index := i
		if fromStart {
			index = len(runes) - count + i
		}
		width += runeCellWidth(runes[index])
	}
	return width
}

func snapCompletionMenuOffset(candidates []CompletionCandidate, offset int) int {
	x := 0
	for i, candidate := range candidates {
		if i > 0 {
			for j := 0; j < 2; j++ {
				if x >= offset {
					return x
				}
				x++
			}
		}
		for _, r := range candidate.Display {
			if x >= offset {
				return x
			}
			x += runeCellWidth(r)
		}
	}
	return x
}

func runeCellWidth(r rune) int {
	w := runewidth.RuneWidth(r)
	if w <= 0 {
		return 1
	}
	return w
}
