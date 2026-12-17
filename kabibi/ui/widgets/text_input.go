package widgets

import (
	"context"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/atotto/clipboard"
	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

type TextInputStyles struct {
	Text       terminal.Style
	Focused    terminal.Style
	Selected   terminal.Style
	Overflow   terminal.Style
	Label      terminal.Style
	Background terminal.Style
}

type TextInputOptions struct {
	Value              string
	History            []string
	Complete           func(value string, cursor int) (string, int, bool)
	CompleteCandidates CompleteCandidatesFunc
	Prompt             func() string
	StyleInput         func(value string) []terminal.Style
	MaxLines           int
	MaxScreenRatio     float64
	Styles             TextInputStyles
	OnChange           func(value string)
	OnChanged          func(value string)
	OnSubmit           func(value string)
	OnInterrupt        func()
	SelectAll          bool
	AllowPaste         bool
	AllowNewlines      bool
	CtrlAHome          bool
}

type TextInput struct {
	value              []rune
	cursor             int
	anchor             int
	selecting          bool
	scrollCol          int
	scrollRow          int
	history            []string
	historyIdx         int
	complete           func(string, int) (string, int, bool)
	completeCandidates CompleteCandidatesFunc
	promptFn           func() string
	styleInput         func(string) []terminal.Style
	maxLines           int
	maxScreenRatio     float64
	styles             TextInputStyles
	onChange           func(string)
	OnChanged          func(string)
	onSubmit           func(string)
	onInterrupt        func()
	selectAll          bool
	allowPaste         bool
	allowNewlines      bool
	ctrlAHome          bool
	firstInputAt       time.Time

	completion        *completionState
	completionTimer   *time.Timer
	completionCancel  context.CancelFunc
	completionGen     uint64
	completionResults chan CompletionResult
	ctx               ui.RenderContext
}

func NewTextInput(opts TextInputOptions) *TextInput {
	val := []rune(opts.Value)
	w := &TextInput{
		value:              val,
		cursor:             len(val),
		history:            append([]string(nil), opts.History...),
		historyIdx:         -1,
		complete:           opts.Complete,
		completeCandidates: opts.CompleteCandidates,
		promptFn:           opts.Prompt,
		styleInput:         opts.StyleInput,
		maxLines:           opts.MaxLines,
		maxScreenRatio:     opts.MaxScreenRatio,
		styles:             opts.Styles,
		onChange:           opts.OnChange,
		OnChanged:          opts.OnChanged,
		onSubmit:           opts.OnSubmit,
		onInterrupt:        opts.OnInterrupt,
		selectAll:          opts.SelectAll,
		allowPaste:         opts.AllowPaste,
		allowNewlines:      opts.AllowNewlines,
		ctrlAHome:          opts.CtrlAHome,
		completionResults:  make(chan CompletionResult, 16),
	}
	if opts.SelectAll && len(w.value) > 0 {
		w.anchor = 0
		w.selecting = true
	}
	if len(w.value) > 0 {
		w.firstInputAt = time.Now()
	}
	return w
}

func (w *TextInput) Value() string {
	if w == nil {
		return ""
	}
	w.drainCompletionResults()
	return string(w.value)
}

func (w *TextInput) SetValue(value string) {
	if w == nil {
		return
	}
	if w.allowNewlines {
		value = strings.ReplaceAll(strings.ReplaceAll(value, "\r\n", "\n"), "\r", "\n")
	}
	w.value = []rune(value)
	w.cursor = len(w.value)
	w.anchor = w.cursor
	w.selecting = false
	w.scrollCol = 0
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) Reset() {
	if w == nil {
		return
	}
	w.value = nil
	w.cursor = 0
	w.anchor = 0
	w.selecting = false
	w.historyIdx = -1
	w.scrollCol = 0
	w.scrollRow = 0
	w.firstInputAt = time.Time{}
	w.clearCompletion()
	w.invalidate()
}

func (w *TextInput) Close() {
	if w == nil {
		return
	}
	w.clearCompletion()
}

func (w *TextInput) CursorPos() int {
	if w == nil {
		return 0
	}
	return w.cursor
}

func (w *TextInput) SetCursorPos(pos int) {
	if w == nil {
		return
	}
	w.cursor = clamp(pos, 0, len(w.value))
	w.anchor = w.cursor
	w.selecting = false
	w.cursorMoved()
}

func (w *TextInput) HasSelection() bool {
	if w == nil {
		return false
	}
	_, _, ok := w.selectionBoundsOK()
	return ok
}

func (w *TextInput) SelectedText() string {
	if w == nil {
		return ""
	}
	start, end, ok := w.selectionBoundsOK()
	if !ok {
		return ""
	}
	return string(w.value[start:end])
}

func (w *TextInput) FirstInputAt() time.Time {
	if w == nil {
		return time.Time{}
	}
	return w.firstInputAt
}

func (w *TextInput) SetPrompt(fn func() string) {
	if w == nil {
		return
	}
	w.promptFn = fn
	w.invalidate()
}

func (w *TextInput) PromptText() string {
	if w == nil || w.promptFn == nil {
		return ""
	}
	return w.promptFn()
}

func (w *TextInput) AddHistory(entry string) {
	if w == nil {
		return
	}
	if strings.TrimSpace(entry) != "" {
		w.history = append(w.history, entry)
	}
	w.historyIdx = -1
}

func (w *TextInput) History() []string {
	if w == nil {
		return nil
	}
	out := make([]string, len(w.history))
	copy(out, w.history)
	return out
}

func (w *TextInput) InsertNewline() {
	if w == nil {
		return
	}
	w.insert("\n")
}

func (w *TextInput) SetHistory(history []string) {
	if w == nil {
		return
	}
	w.history = append([]string(nil), history...)
	w.historyIdx = -1
}

func (w *TextInput) SetCompletion(complete func(value string, cursor int) (string, int, bool)) {
	if w == nil {
		return
	}
	w.complete = complete
}

func (w *TextInput) SetCompleteCandidates(fn CompleteCandidatesFunc) {
	if w == nil {
		return
	}
	w.completeCandidates = fn
}

func (w *TextInput) maxAllowedHeight(maxH int) int {
	capH := w.maxLines
	if capH <= 0 {
		if maxH > 0 {
			capH = maxH
		} else {
			capH = 1
		}
	}
	if maxH > 0 && w.maxScreenRatio > 0 && w.maxScreenRatio <= 1.0 {
		screenCap := int(float64(maxH) * w.maxScreenRatio)
		if screenCap < 1 {
			screenCap = 1
		}
		if screenCap < capH {
			capH = screenCap
		}
	}
	if maxH > 0 && capH > maxH {
		capH = maxH
	}
	if capH < 1 {
		capH = 1
	}
	return capH
}

func (w *TextInput) Measure(c Constraints) Size {
	if w == nil {
		return Size{}
	}
	w.drainCompletionResults()
	width := c.MaxW
	if width <= 0 {
		width = 40
	}
	if c.MaxH > 0 && c.MaxH < 1 {
		return Size{}
	}
	prompt := w.PromptText()
	displayValue, displayCursor, _ := completionDisplay(string(w.value), w.cursor, w.completion, nil)
	layout := buildInputVisualLayout(prompt, displayValue, displayCursor, width, nil, w.styles, false, 0, 0, false)
	h := layout.totalLines
	if completionHasMenu(w.completion) {
		capH := w.maxAllowedHeight(c.MaxH)
		if capH > 1 {
			h = min(h, capH-1) + 1
		}
	}
	if h < 1 {
		h = 1
	}
	capH := w.maxAllowedHeight(c.MaxH)
	if h > capH {
		h = capH
	}
	return Size{W: width, H: h}
}

func (w *TextInput) Render(r Rect, ctx RenderContext) string {
	if w == nil {
		return ui.ANSIFrame(terminal.NewCellBuf(max(0, r.W), max(0, r.H)), CursorPos{})
	}
	w.ctx = ctx
	w.drainCompletionResults()
	width := max(0, r.W)
	height := r.H
	if height <= 0 {
		height = 1
	}
	if width == 0 {
		return ui.ANSIFrame(terminal.NewCellBuf(0, height), CursorPos{})
	}
	if height == 1 {
		return w.renderSingleLine(width, ctx)
	}
	return w.renderWrapped(width, height, ctx)
}

func (w *TextInput) renderSingleLine(width int, ctx RenderContext) string {
	buf := terminal.NewCellBuf(width, 1)
	if width == 1 {
		if len(w.value) > 0 {
			buf.Set(0, 0, terminal.Cell{Grapheme: "…", Style: styleOr(w.styles.Overflow, terminal.NewStyle(0xFFD700, 0x0D1014, terminal.CharBold))})
		}
		return ui.ANSIFrame(buf, CursorPos{Visible: ctx.Focused})
	}

	styles := w.styles
	textStyle := styleOr(styles.Text, terminal.NewStyle(0xE5E5E5, 0x1B2129, 0))
	focusedStyle := styleOr(styles.Focused, terminal.NewStyle(0xFFFFFF, 0x005F87, terminal.CharBold))
	selectedStyle := styleOr(styles.Selected, terminal.NewStyle(0x1A1F26, 0xFFD700, 0))
	overflowStyle := styleOr(styles.Overflow, terminal.NewStyle(0xFFD700, 0x1B2129, terminal.CharBold))
	background := styleOr(styles.Background, textStyle)
	buf.Fill(terminal.Rect{W: width, H: 1}, terminal.Cell{Grapheme: " ", Style: background})

	promptRunes := []rune(w.PromptText())
	promptWidth := runeColumn(promptRunes, len(promptRunes))
	if promptWidth >= width {
		promptRunes = nil
		promptWidth = 0
	}
	fieldX := promptWidth
	fieldW := width - promptWidth
	if promptWidth > 0 {
		baseStyle := textStyle
		if ctx.Focused {
			baseStyle = focusedStyle
		}
		col := 0
		for _, r := range promptRunes {
			rw := runeWidth(r)
			if col+rw > width {
				break
			}
			buf.Set(col, 0, terminal.Cell{Grapheme: string(r), Style: baseStyle})
			for n := 1; n < rw; n++ {
				buf.Set(col+n, 0, terminal.Cell{Grapheme: "", Style: baseStyle})
			}
			col += rw
		}
	}

	cursorCol := runeColumn(w.value, w.cursor)
	totalWidth := runeColumn(w.value, len(w.value))
	if w.scrollCol < 0 {
		w.scrollCol = 0
	}
	if w.scrollCol > totalWidth {
		w.scrollCol = totalWidth
	}

	leftOverflow := w.scrollCol > 0
	rightOverflow := totalWidth-w.scrollCol > fieldW-boolInt(leftOverflow)
	available := fieldW - boolInt(leftOverflow) - boolInt(rightOverflow)
	if available < 1 {
		available = 1
	}
	if cursorCol < w.scrollCol {
		w.scrollCol = cursorCol
		leftOverflow = w.scrollCol > 0
		rightOverflow = totalWidth-w.scrollCol > fieldW-boolInt(leftOverflow)
		available = max(1, fieldW-boolInt(leftOverflow)-boolInt(rightOverflow))
	}
	if cursorCol >= w.scrollCol+available {
		w.scrollCol = cursorCol - available + 1
		leftOverflow = w.scrollCol > 0
		rightOverflow = totalWidth-w.scrollCol > fieldW-boolInt(leftOverflow)
		available = max(1, fieldW-boolInt(leftOverflow)-boolInt(rightOverflow))
	}
	if leftOverflow && fieldW > 0 {
		buf.Set(fieldX, 0, terminal.Cell{Grapheme: "…", Style: overflowStyle})
	}
	if rightOverflow && fieldW > 0 {
		buf.Set(fieldX+fieldW-1, 0, terminal.Cell{Grapheme: "…", Style: overflowStyle})
	}

	var customStyles []terminal.Style
	if w.styleInput != nil {
		customStyles = w.styleInput(string(w.value))
	}

	startX := fieldX + boolInt(leftOverflow)
	col := 0
	selStart, selEnd := w.selectionBounds()
	for i, r := range w.value {
		rw := runeWidth(r)
		x := startX + col - w.scrollCol
		inSelection := w.selecting && i >= selStart && i < selEnd
		style := textStyle
		if ctx.Focused {
			style = focusedStyle
		}
		if i < len(customStyles) && customStyles[i] != 0 {
			style = customStyles[i]
		}
		if inSelection {
			style = selectedStyle
		}
		if x >= startX && x+rw <= startX+available {
			buf.Set(x, 0, terminal.Cell{Grapheme: string(r), Style: style})
			for n := 1; n < rw; n++ {
				buf.Set(x+n, 0, terminal.Cell{Grapheme: "", Style: style})
			}
		}
		col += rw
	}
	cursorX := startX + cursorCol - w.scrollCol
	if cursorX < startX {
		cursorX = startX
	}
	if cursorX >= startX+available {
		cursorX = startX + available - 1
	}
	return ui.ANSIFrame(buf, CursorPos{X: cursorX, Y: 0, Visible: ctx.Focused})
}

func (w *TextInput) renderWrapped(width, height int, ctx RenderContext) string {
	if w.completion != nil && w.completion.active &&
		w.completion.selected >= 0 && w.completion.selected < len(w.completion.candidates) {
		w.completion.scrollOffset = completionMenuScrollOffset(
			w.completion.candidates,
			w.completion.selected,
			w.completion.scrollDirection,
			w.completion.scrollOffset,
			width,
		)
	}
	prompt := w.PromptText()
	var inputStyles []terminal.Style
	if w.styleInput != nil {
		inputStyles = w.styleInput(string(w.value))
	}
	displayValue, displayCursor, inputStyles := completionDisplay(string(w.value), w.cursor, w.completion, inputStyles)
	selStart, selEnd, hasSel := w.selectionBoundsOK()
	if w.completion != nil && w.completion.speculative {
		hasSel = false
	}
	layout := buildInputVisualLayout(prompt, displayValue, displayCursor, width, inputStyles, w.styles, ctx.Focused, selStart, selEnd, hasSel)

	capH := w.maxAllowedHeight(height)
	menuRow := completionHasMenu(w.completion) && capH > 1
	inputMaxH := capH
	if menuRow {
		inputMaxH--
	}
	if height > 0 {
		if menuRow && height > 1 {
			if inputMaxH > height-1 {
				inputMaxH = height - 1
			}
		} else if inputMaxH > height {
			inputMaxH = height
			menuRow = false
		}
	}
	if inputMaxH < 1 {
		inputMaxH = 1
		menuRow = false
	}
	inputVisH := min(layout.totalLines, inputMaxH)
	visH := inputVisH
	if menuRow {
		visH++
	}

	scrollRow := w.scrollRow
	if layout.totalLines <= inputVisH {
		scrollRow = 0
	} else {
		if layout.cursorY < scrollRow {
			scrollRow = layout.cursorY
		} else if layout.cursorY >= scrollRow+inputVisH {
			scrollRow = layout.cursorY - inputVisH + 1
		}
		maxScroll := layout.totalLines - inputVisH
		if scrollRow > maxScroll {
			scrollRow = maxScroll
		}
		if scrollRow < 0 {
			scrollRow = 0
		}
	}
	w.scrollRow = scrollRow

	buf := ui.NewCellBuf(width, visH)
	for y := 0; y < inputVisH; y++ {
		srcRow := scrollRow + y
		if srcRow >= len(layout.rows) {
			break
		}
		rowCells := layout.rows[srcRow]
		for x := 0; x < width && x < len(rowCells); x++ {
			cell := rowCells[x]
			if x == width-1 && layout.softWraps[srcRow] && y+1 < visH {
				cell.Style = cell.Style.AddAttribute(terminal.CharSoftWrap)
			}
			buf.Set(x, y, cell)
		}
	}
	if menuRow {
		renderCompletionMenu(&buf, inputVisH, w.completion)
	}

	curY := layout.cursorY - scrollRow
	if curY < 0 {
		curY = 0
	} else if curY >= inputVisH {
		curY = inputVisH - 1
	}

	return ui.ANSIFrame(buf, CursorPos{
		X:       layout.cursorX,
		Y:       curY,
		Visible: ctx.Focused,
	})
}

type inputVisualLayout struct {
	rows       [][]terminal.Cell
	softWraps  []bool
	cursorX    int
	cursorY    int
	totalLines int
}

func buildInputVisualLayout(
	prompt, value string,
	cursorPos, width int,
	inputStyles []terminal.Style,
	widgetStyles TextInputStyles,
	focused bool,
	selStart, selEnd int,
	hasSel bool,
) inputVisualLayout {
	if width <= 0 {
		width = 80
	}

	defaultStyle := styleOr(widgetStyles.Text, terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault))
	if focused && widgetStyles.Focused != 0 {
		defaultStyle = widgetStyles.Focused
	}
	selectedStyle := styleOr(widgetStyles.Selected, terminal.NewStyle(0x1A1F26, 0xFFD700, 0))
	blank := terminal.Cell{Grapheme: " ", Style: styleOr(widgetStyles.Background, terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault))}

	newRow := func() []terminal.Cell {
		r := make([]terminal.Cell, width)
		for i := range r {
			r[i] = blank
		}
		return r
	}

	rows := [][]terminal.Cell{newRow()}
	softWraps := []bool{false}
	col := 0
	row := 0

	advanceWrap := func() {
		softWraps[row] = true
		rows = append(rows, newRow())
		softWraps = append(softWraps, false)
		row++
		col = 0
	}

	putRune := func(r rune, runeStyle terminal.Style) {
		if r == '\n' {
			rows = append(rows, newRow())
			softWraps = append(softWraps, false)
			row++
			col = 0
			return
		}
		rw := runeCellWidth(r)
		if rw > width {
			rw = 1
		}
		if col+rw > width {
			advanceWrap()
		}
		rows[row][col] = terminal.Cell{
			Grapheme: string(r),
			Style:    runeStyle,
		}
		for k := 1; k < rw && col+k < width; k++ {
			rows[row][col+k] = terminal.Cell{
				Grapheme: "",
				Style:    runeStyle,
			}
		}
		col += rw
	}

	for _, r := range prompt {
		putRune(r, defaultStyle)
	}

	valRunes := []rune(value)
	if cursorPos < 0 {
		cursorPos = 0
	}
	if cursorPos > len(valRunes) {
		cursorPos = len(valRunes)
	}

	cursorX, cursorY := -1, -1
	for i, r := range valRunes {
		if i == cursorPos {
			rw := runeCellWidth(r)
			if rw > width {
				rw = 1
			}
			if col+rw > width {
				advanceWrap()
			}
			cursorX = col
			cursorY = row
		}
		runeStyle := defaultStyle
		if i < len(inputStyles) && inputStyles[i] != 0 {
			runeStyle = inputStyles[i]
		}
		if hasSel && i >= selStart && i < selEnd {
			runeStyle = selectedStyle
		}
		putRune(r, runeStyle)
	}

	if cursorPos == len(valRunes) {
		if col >= width {
			advanceWrap()
		}
		cursorX = col
		cursorY = row
	}

	if cursorX < 0 {
		cursorX = 0
		cursorY = 0
	}
	if cursorX >= width {
		cursorX = width - 1
	}

	return inputVisualLayout{
		rows:       rows,
		softWraps:  softWraps,
		cursorX:    cursorX,
		cursorY:    cursorY,
		totalLines: len(rows),
	}
}

func (w *TextInput) HandleEvent(event input.Event) bool {
	if w == nil {
		return false
	}
	w.drainCompletionResults()
	switch ev := event.(type) {
	case input.PasteEvent:
		if !w.allowPaste {
			return false
		}
		return w.pasteText(string(ev))
	case *input.PasteEvent:
		return ev != nil && w.HandleEvent(*ev)
	case input.KeyPressEvent:
		return w.handleKey(ev)
	case *input.KeyPressEvent:
		return ev != nil && w.handleKey(*ev)
	default:
		return false
	}
}

func (w *TextInput) pasteText(raw string) bool {
	if raw == "" {
		return false
	}
	var text string
	if w.allowNewlines {
		text = strings.ReplaceAll(strings.ReplaceAll(raw, "\r\n", "\n"), "\r", "\n")
	} else {
		text = strings.ReplaceAll(strings.ReplaceAll(raw, "\r\n", " "), "\n", " ")
	}
	w.insert(text)
	return true
}

func (w *TextInput) handleKey(ev input.KeyPressEvent) bool {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	hasShift := ev.Mod.Contains(input.ModShift)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)

	if ev.Code == input.KeyEscape && !hasCtrl && !hasAlt && !isCmd {
		return w.dismissCompletion()
	}

	if w.completion != nil && w.completion.active && !hasCtrl && !hasAlt && !hasShift && !isCmd &&
		(ev.Code == input.KeyLeft || ev.Code == input.KeyRight) {
		direction := 1
		if ev.Code == input.KeyLeft {
			direction = -1
		}
		w.cycleCompletion(w.completion, direction)
		w.invalidate()
		return true
	}

	switch ev.Code {
	case input.KeyEnter:
		if w.onSubmit != nil {
			w.onSubmit(string(w.value))
			return true
		}
		return false

	case input.KeyLeft:
		if isCmd {
			w.moveCursor(0, hasShift)
		} else if hasCtrl || hasAlt {
			w.moveCursor(wordBoundary(w.value, w.cursor, -1), hasShift)
		} else {
			w.moveCursor(w.cursor-1, hasShift)
		}
		return true

	case input.KeyRight:
		if isCmd {
			w.moveCursor(len(w.value), hasShift)
		} else if hasCtrl || hasAlt {
			w.moveCursor(wordBoundary(w.value, w.cursor, 1), hasShift)
		} else {
			w.moveCursor(w.cursor+1, hasShift)
		}
		return true

	case input.KeyHome:
		w.moveCursor(0, hasShift)
		return true

	case input.KeyEnd:
		w.moveCursor(len(w.value), hasShift)
		return true

	case input.KeyBackspace:
		if isCmd {
			w.killToStart()
		} else if hasCtrl || hasAlt {
			w.deleteWordBackward()
		} else if !w.deleteSelection() && w.cursor > 0 {
			w.value = append(w.value[:w.cursor-1], w.value[w.cursor:]...)
			w.cursor--
			w.anchor = w.cursor
			w.syncFirstInputAt()
			w.inputChanged()
		}
		return true

	case input.KeyDelete:
		if hasCtrl || hasAlt {
			w.deleteWordForward()
		} else if !w.deleteSelection() && w.cursor < len(w.value) {
			w.value = append(w.value[:w.cursor], w.value[w.cursor+1:]...)
			w.syncFirstInputAt()
			w.inputChanged()
		}
		return true

	case input.KeyUp:
		if !hasCtrl && !hasShift && !isCmd {
			return w.recallHistory(-1)
		}
		return false

	case input.KeyDown:
		if !hasCtrl && !hasShift && !isCmd {
			return w.recallHistory(1)
		}
		return false

	case input.KeyTab:
		if hasShift || hasCtrl || hasAlt || isCmd {
			return false
		}
		if w.completeCandidates != nil {
			return w.RequestCompletion()
		}
		if w.complete != nil {
			if value, cursor, ok := w.complete(string(w.value), w.cursor); ok {
				w.value = []rune(value)
				w.cursor = clamp(cursor, 0, len(w.value))
				w.anchor = w.cursor
				w.selecting = false
				w.syncFirstInputAt()
				w.inputChanged()
				return true
			}
		}
		return false

	case input.KeySpace:
		if hasCtrl && !hasAlt && !isCmd && w.completeCandidates != nil {
			return w.RequestCompletion()
		}
		if !hasCtrl && !hasAlt && !isCmd {
			w.insert(" ")
			return true
		}
		return false
	}

	ch := unicode.ToLower(ev.Code)
	if isCmd && !hasCtrl && !hasAlt {
		switch ch {
		case 'a':
			w.selectAllText()
			return true
		case 'c':
			w.copySelection()
			return true
		case 'x':
			w.cutSelection()
			return true
		case 'v':
			w.pasteClipboard()
			return true
		}
	}

	if hasCtrl && !hasAlt && !isCmd {
		switch ch {
		case 'a':
			if hasShift || !w.ctrlAHome {
				w.selectAllText()
			} else {
				w.moveCursor(0, false)
			}
			return true
		case 'e':
			w.moveCursor(len(w.value), hasShift)
			return true
		case 'c':
			if w.copySelection() {
				return true
			}
			if w.onInterrupt != nil {
				w.onInterrupt()
				return true
			}
			return false
		case 'x':
			w.cutSelection()
			return true
		case 'v':
			w.pasteClipboard()
			return true
		case 'u':
			w.killToStart()
			return true
		case 'k':
			w.killToEnd()
			return true
		case 'w', 'h':
			w.deleteWordBackward()
			return true
		case 'p':
			return w.recallHistory(-1)
		case 'n':
			return w.recallHistory(1)
		}
		return false
	}

	if hasAlt && !hasCtrl && !isCmd {
		switch ch {
		case 'b':
			w.moveCursor(wordBoundary(w.value, w.cursor, -1), hasShift)
			return true
		case 'f':
			w.moveCursor(wordBoundary(w.value, w.cursor, 1), hasShift)
			return true
		case 'd':
			w.deleteWordForward()
			return true
		}
		return false
	}

	if !hasCtrl && !hasAlt && !isCmd {
		if ev.Text != "" {
			w.insert(ev.Text)
			return true
		}
		if ev.Code >= 32 && ev.Code < 127 {
			w.insert(string(ev.Code))
			return true
		}
	}
	return false
}

func (w *TextInput) selectAllText() {
	w.anchor = 0
	w.cursor = len(w.value)
	w.selecting = len(w.value) > 0
	w.cursorMoved()
}

func (w *TextInput) copySelection() bool {
	start, end, ok := w.selectionBoundsOK()
	if !ok {
		return false
	}
	setClipboard(string(w.value[start:end]), w.ctx.CopyToClipboard)
	return true
}

func (w *TextInput) cutSelection() bool {
	start, end, ok := w.selectionBoundsOK()
	if !ok {
		return false
	}
	setClipboard(string(w.value[start:end]), w.ctx.CopyToClipboard)
	w.value = append(w.value[:start], w.value[end:]...)
	w.cursor = start
	w.anchor = start
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
	return true
}

func (w *TextInput) pasteClipboard() {
	var value string
	if isClipboardWriteOK() {
		if v, err := clipboard.ReadAll(); err == nil {
			value = v
		} else {
			value = getClipboard()
		}
	} else {
		value = getClipboard()
		if value == "" {
			if v, err := clipboard.ReadAll(); err == nil {
				value = v
			}
		}
	}
	if value != "" {
		w.pasteText(value)
	}
}

func (w *TextInput) killToStart() {
	if w.deleteSelection() {
		return
	}
	if w.cursor == 0 {
		return
	}
	w.value = append([]rune(nil), w.value[w.cursor:]...)
	w.cursor = 0
	w.anchor = 0
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) killToEnd() {
	if w.deleteSelection() {
		return
	}
	if w.cursor >= len(w.value) {
		return
	}
	w.value = w.value[:w.cursor]
	w.anchor = w.cursor
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) deleteWordBackward() {
	if w.deleteSelection() {
		return
	}
	if w.cursor == 0 {
		return
	}
	start := wordBoundary(w.value, w.cursor, -1)
	w.value = append(w.value[:start], w.value[w.cursor:]...)
	w.cursor = start
	w.anchor = start
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) deleteWordForward() {
	if w.deleteSelection() {
		return
	}
	if w.cursor >= len(w.value) {
		return
	}
	end := wordBoundary(w.value, w.cursor, 1)
	w.value = append(w.value[:w.cursor], w.value[end:]...)
	w.anchor = w.cursor
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) insert(text string) {
	runes := []rune(text)
	if len(runes) == 0 {
		return
	}
	start, end, selected := w.selectionBoundsOK()
	if selected {
		w.value = append(w.value[:start], append(runes, w.value[end:]...)...)
		w.cursor = start + len(runes)
		w.anchor = w.cursor
		w.selecting = false
	} else {
		w.value = append(w.value[:w.cursor], append(runes, w.value[w.cursor:]...)...)
		w.cursor += len(runes)
		w.anchor = w.cursor
	}
	w.syncFirstInputAt()
	w.inputChanged()
}

func (w *TextInput) moveCursor(pos int, extend bool) {
	pos = clamp(pos, 0, len(w.value))
	if extend {
		if !w.selecting {
			w.anchor = w.cursor
		}
		w.selecting = true
		w.cursor = pos
	} else {
		w.cursor = pos
		w.anchor = pos
		w.selecting = false
	}
	w.cursorMoved()
}

func (w *TextInput) deleteSelection() bool {
	start, end, ok := w.selectionBoundsOK()
	if !ok {
		return false
	}
	w.value = append(w.value[:start], w.value[end:]...)
	w.cursor = start
	w.anchor = start
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
	return true
}

func (w *TextInput) selectionBounds() (int, int) {
	start, end, ok := w.selectionBoundsOK()
	if !ok {
		return 0, 0
	}
	return start, end
}

func (w *TextInput) selectionBoundsOK() (int, int, bool) {
	if !w.selecting || w.anchor == w.cursor {
		return 0, 0, false
	}
	start, end := w.anchor, w.cursor
	if start > end {
		start, end = end, start
	}
	return start, end, true
}

func (w *TextInput) recallHistory(direction int) bool {
	if len(w.history) == 0 {
		return false
	}
	if w.historyIdx < 0 {
		if direction < 0 {
			w.historyIdx = len(w.history) - 1
		} else {
			return false
		}
	} else if direction < 0 {
		if w.historyIdx > 0 {
			w.historyIdx--
		}
	} else if w.historyIdx < len(w.history)-1 {
		w.historyIdx++
	} else {
		w.historyIdx = -1
		w.value = nil
		w.cursor = 0
		w.anchor = 0
		w.selecting = false
		w.firstInputAt = time.Time{}
		w.inputChanged()
		return true
	}
	w.value = []rune(w.history[w.historyIdx])
	w.cursor = len(w.value)
	w.anchor = w.cursor
	w.selecting = false
	w.syncFirstInputAt()
	w.inputChanged()
	return true
}

func (w *TextInput) syncFirstInputAt() {
	if len(w.value) == 0 {
		w.firstInputAt = time.Time{}
	} else if w.firstInputAt.IsZero() {
		w.firstInputAt = time.Now()
	}
}

func (w *TextInput) cursorMoved() {
	w.clearCompletion()
	w.invalidate()
}

func (w *TextInput) inputChanged() {
	w.clearCompletion()
	w.changed()
	w.scheduleSpeculativeCompletion()
	w.invalidate()
}

func (w *TextInput) invalidate() {
	if w != nil && w.ctx.Invalidate != nil {
		w.ctx.Invalidate()
	}
}

func (w *TextInput) changed() {
	if w.onChange != nil {
		w.onChange(string(w.value))
	}
	if w.OnChanged != nil {
		w.OnChanged(string(w.value))
	}
}

func wordBoundary(value []rune, cursor, direction int) int {
	isWord := func(r rune) bool {
		return r == '_' || r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r > 127
	}
	if direction < 0 {
		for cursor > 0 && !isWord(value[cursor-1]) {
			cursor--
		}
		for cursor > 0 && isWord(value[cursor-1]) {
			cursor--
		}
		return cursor
	}
	for cursor < len(value) && !isWord(value[cursor]) {
		cursor++
	}
	for cursor < len(value) && isWord(value[cursor]) {
		cursor++
	}
	return cursor
}

var (
	clipboardMu       sync.Mutex
	clipboardFallback string
	clipboardWriteOK  = true
)

var writeSystemClipboard = clipboard.WriteAll

func setClipboard(value string, copyOSC52 func(string)) {
	err := writeSystemClipboard(value)
	clipboardMu.Lock()
	clipboardFallback = value
	clipboardWriteOK = err == nil
	clipboardMu.Unlock()
	if err != nil && copyOSC52 != nil {
		copyOSC52(value)
	}
}

func isClipboardWriteOK() bool {
	clipboardMu.Lock()
	defer clipboardMu.Unlock()
	return clipboardWriteOK
}

func getClipboard() string {
	clipboardMu.Lock()
	defer clipboardMu.Unlock()
	return clipboardFallback
}
