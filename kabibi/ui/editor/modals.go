package editor

import (
	"fmt"
	"strings"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"github.com/mavity/rusticated/kabibi/ui/widgets"
)

const (
	colorModalBg     terminal.Color = 0x1E293B
	colorModalBorder terminal.Color = 0xFFD700
	colorModalText   terminal.Color = 0xF1F5F9
	colorModalTitle  terminal.Color = 0x111827
)

type editorModal struct {
	title      string
	minW, maxW int
	layout     *widgets.Grid
	focusOrder []ui.Widget
	focusIdx   int
	onSubmit   func()
	onCancel   func()
	onKey      func(ev input.KeyPressEvent) bool
	compositor *terminal.Terminal
}

func (m *editorModal) focusedWidget() ui.Widget {
	if len(m.focusOrder) == 0 {
		return nil
	}
	if m.focusIdx < 0 {
		m.focusIdx = 0
	}
	if m.focusIdx >= len(m.focusOrder) {
		m.focusIdx = len(m.focusOrder) - 1
	}
	return m.focusOrder[m.focusIdx]
}

func (m *editorModal) syncFocus() {
	if m.layout != nil {
		m.layout.SetFocusedWidget(m.focusedWidget())
	}
}

func (m *editorModal) moveFocus(step int) {
	if len(m.focusOrder) == 0 {
		return
	}
	m.focusIdx = (m.focusIdx + step + len(m.focusOrder)) % len(m.focusOrder)
	m.syncFocus()
}

func (m *editorModal) handleEvent(ev input.Event) bool {
	m.syncFocus()
	var keyEv input.KeyPressEvent
	isKey := false
	switch k := ev.(type) {
	case input.KeyPressEvent:
		keyEv, isKey = k, true
	case *input.KeyPressEvent:
		if k != nil {
			keyEv, isKey = *k, true
		}
	default:
		if m.layout != nil {
			return m.layout.HandleEvent(ev)
		}
		return false
	}
	if !isKey {
		return false
	}
	if m.onKey != nil && m.onKey(keyEv) {
		return true
	}

	if keyEv.Code == input.KeyEscape {
		if ctrl, ok := m.focusedWidget().(*widgets.TextInput); ok && ctrl.HandleEvent(keyEv) {
			return true
		}
		if m.onCancel != nil {
			m.onCancel()
		}
		return true
	}

	focused := m.focusedWidget()
	switch ctrl := focused.(type) {
	case *widgets.TextInput:
		switch {
		case keyEv.Code == input.KeyEnter:
			if m.onSubmit != nil {
				m.onSubmit()
			}
			return true
		case keyEv.Code == input.KeyTab && keyEv.Mod.Contains(input.ModShift):
			m.moveFocus(-1)
			return true
		case keyEv.Code == input.KeyTab:
			m.moveFocus(1)
			return true
		default:
			ctrl.HandleEvent(keyEv)
			return true
		}
	case *widgets.Checkbox:
		switch {
		case keyEv.Code == input.KeyEnter:
			if m.onSubmit != nil {
				m.onSubmit()
			}
			return true
		case keyEv.Code == input.KeyTab && keyEv.Mod.Contains(input.ModShift):
			m.moveFocus(-1)
			return true
		case keyEv.Code == input.KeyTab || keyEv.Code == input.KeyDown:
			m.moveFocus(1)
			return true
		case keyEv.Code == input.KeyUp:
			m.moveFocus(-1)
			return true
		default:
			if ctrl.HandleEvent(keyEv) {
				return true
			}
			m.activateHotkeys(keyEv)
			return true
		}
	case *widgets.ButtonRow:
		switch {
		case keyEv.Code == input.KeyTab && keyEv.Mod.Contains(input.ModShift):
			m.moveFocus(-1)
			return true
		case keyEv.Code == input.KeyTab || keyEv.Code == input.KeyDown:
			if len(m.focusOrder) > 1 {
				m.moveFocus(1)
				return true
			}
		case keyEv.Code == input.KeyUp:
			if len(m.focusOrder) > 1 {
				m.moveFocus(-1)
				return true
			}
		}
		if ctrl.HandleEvent(keyEv) {
			return true
		}
		m.activateHotkeys(keyEv)
		return true
	default:
		if m.layout != nil && m.layout.HandleEvent(keyEv) {
			return true
		}
		m.activateHotkeys(keyEv)
		return true
	}
}

func (m *editorModal) activateHotkeys(ev input.KeyPressEvent) bool {
	for _, w := range m.focusOrder {
		switch ctrl := w.(type) {
		case *widgets.ButtonRow:
			if ctrl.ActivateHotkey(ev) {
				return true
			}
		case *widgets.Checkbox:
			if ctrl.HandleEvent(ev) {
				return true
			}
		}
	}
	return false
}

func (m *editorModal) renderOverlay(dst *terminal.CellBuf, ctx ui.RenderContext) ui.CursorPos {
	if m == nil || m.layout == nil || dst.Width < 10 || dst.Height < 5 {
		return ui.CursorPos{}
	}
	m.syncFocus()
	targetW := dst.Width * 3 / 4
	if targetW < m.minW {
		targetW = m.minW
	}
	if m.maxW > 0 && targetW > m.maxW {
		targetW = m.maxW
	}
	if targetW > dst.Width-2 {
		targetW = dst.Width - 2
	}
	if targetW < 10 {
		targetW = min(dst.Width, 10)
	}
	innerW := max(1, targetW-4)
	maxInnerH := max(1, dst.Height-4)
	gridSz := m.layout.Measure(ui.Constraints{MaxW: innerW, MaxH: maxInnerH})
	boxH := min(dst.Height-2, gridSz.H+4)
	if boxH < 4 {
		boxH = min(dst.Height, 4)
	}
	boxX := max(0, (dst.Width-targetW)/2)
	boxY := max(0, (dst.Height-boxH)/2)

	bgCell := terminal.Cell{Grapheme: " ", Style: terminal.NewStyle(colorModalText, colorModalBg, 0)}
	dst.Fill(terminal.Rect{X: boxX, Y: boxY, W: targetW, H: boxH}, bgCell)

	borderStyle := terminal.NewStyle(colorModalBorder, colorModalBg, 0)
	for x := boxX + 1; x < boxX+targetW-1; x++ {
		dst.Set(x, boxY, terminal.Cell{Grapheme: "─", Style: borderStyle})
		dst.Set(x, boxY+boxH-1, terminal.Cell{Grapheme: "─", Style: borderStyle})
	}
	for y := boxY + 1; y < boxY+boxH-1; y++ {
		dst.Set(boxX, y, terminal.Cell{Grapheme: "│", Style: borderStyle})
		dst.Set(boxX+targetW-1, y, terminal.Cell{Grapheme: "│", Style: borderStyle})
	}
	dst.Set(boxX, boxY, terminal.Cell{Grapheme: "╭", Style: borderStyle})
	dst.Set(boxX+targetW-1, boxY, terminal.Cell{Grapheme: "╮", Style: borderStyle})
	dst.Set(boxX, boxY+boxH-1, terminal.Cell{Grapheme: "╰", Style: borderStyle})
	dst.Set(boxX+targetW-1, boxY+boxH-1, terminal.Cell{Grapheme: "╯", Style: borderStyle})

	if m.title != "" && targetW > 6 {
		title := " " + truncateStringToWidth(m.title, targetW-6) + " "
		tx := boxX + max(1, (targetW-stringDisplayWidth(title))/2)
		drawEditorText(dst, tx, boxY, title, targetW-2, terminal.NewStyle(colorModalTitle, colorModalBorder, terminal.CharBold))
	}

	if m.compositor == nil {
		m.compositor = terminal.NewTerminal(1, 1)
	}
	innerH := max(1, min(gridSz.H, boxH-2))
	innerY := boxY + 1
	if boxH >= innerH+4 {
		innerY = boxY + 2
	}
	gridANSI := m.layout.Render(ui.Rect{W: innerW, H: innerH}, ctx.ForChild(true))
	return ctx.CompositeANSI(dst, m.compositor, terminal.Rect{X: boxX + 2, Y: innerY, W: innerW, H: innerH}, gridANSI)
}

func modalInput(initial string) *widgets.TextInput {
	return widgets.NewTextInput(widgets.TextInputOptions{
		Value:      initial,
		SelectAll:  initial != "",
		AllowPaste: true,
	})
}

func (e *editorModel) closeModal() {
	e.modal = nil
	e.confirmQuit = false
}

func (e *editorModel) openSaveConfirmModal() {
	e.confirmQuit = true
	saveAction := func() {
		if err := e.save(); err != nil {
			e.closeModal()
			e.status = "save failed: " + err.Error()
			return
		}
		e.closeModal()
		e.triggerClose()
	}
	discardAction := func() {
		e.closeModal()
		e.triggerClose()
	}
	cancelAction := func() {
		e.closeModal()
		e.status = ""
	}
	buttons := widgets.NewButtonRow([]widgets.Button{
		{Label: "Save", Hotkey: "y", OnPress: saveAction},
		{Label: "Discard", Hotkey: "n", OnPress: discardAction},
		{Label: "Cancel", Hotkey: "c", OnPress: cancelAction},
	})
	grid := &widgets.Grid{
		Columns: []widgets.Track{{Kind: widgets.TrackFraction, Value: 1}},
		Children: []widgets.GridChild{
			{Row: 0, Child: &widgets.Label{Text: "Save unsaved changes before closing?"}},
			{Row: 1, Child: &widgets.Label{Text: ""}},
			{Row: 2, Child: buttons},
		},
	}
	e.modal = &editorModal{
		title:      "Unsaved Changes",
		minW:       44,
		maxW:       60,
		layout:     grid,
		focusOrder: []ui.Widget{buttons},
		onSubmit:   saveAction,
		onCancel:   cancelAction,
		onKey: func(ev input.KeyPressEvent) bool {
			if ev.Code == input.KeyF2 {
				saveAction()
				return true
			}
			return false
		},
	}
	e.modal.syncFocus()
}

func (e *editorModel) openFindModal(withReplace bool) {
	initialQuery := e.search.query
	if sel := e.selectionText(); sel != "" && !strings.Contains(sel, "\n") {
		initialQuery = sel
	}
	findInput := modalInput(initialQuery)
	replaceInput := modalInput(e.search.replace)
	caseCB := &widgets.Checkbox{Label: "Case sensitive", Checked: e.search.caseSensitive}
	wordCB := &widgets.Checkbox{Label: "Whole word", Checked: e.search.wholeWord}
	regexCB := &widgets.Checkbox{Label: "Regex", Checked: e.search.useRegex}
	var replaceCB *widgets.Checkbox

	syncSearch := func() {
		e.search.query = findInput.Value()
		e.search.replace = replaceInput.Value()
		e.search.caseSensitive = caseCB.Checked
		e.search.wholeWord = wordCB.Checked
		e.search.useRegex = regexCB.Checked
	}

	findNextAction := func() {
		syncSearch()
		e.closeModal()
		e.findNext(1)
	}
	findPrevAction := func() {
		syncSearch()
		e.closeModal()
		e.findNext(-1)
	}
	replaceOneAction := func() {
		syncSearch()
		e.closeModal()
		e.replaceCurrent()
	}
	replaceAllAction := func() {
		syncSearch()
		e.closeModal()
		e.replaceAll()
	}
	cancelAction := func() { e.closeModal() }

	var rebuild func(expanded bool, focusReplaceCB bool)
	replaceCB = &widgets.Checkbox{
		Label:   "Replace",
		Checked: withReplace,
		OnToggled: func(v bool) {
			rebuild(v, true)
		},
	}

	rebuild = func(expanded bool, focusReplaceCB bool) {
		var btns []widgets.Button
		if expanded {
			btns = []widgets.Button{
				{Label: "Find", Hotkey: "f", OnPress: findNextAction},
				{Label: "Replace", Hotkey: "r", OnPress: replaceOneAction},
				{Label: "Replace All", Hotkey: "a", OnPress: replaceAllAction},
				{Label: "Close", OnPress: cancelAction},
			}
		} else {
			btns = []widgets.Button{
				{Label: "Find Next", Hotkey: "n", OnPress: findNextAction},
				{Label: "Prev", Hotkey: "p", OnPress: findPrevAction},
				{Label: "Close", OnPress: cancelAction},
			}
		}
		buttonRow := widgets.NewButtonRow(btns)

		var children []widgets.GridChild
		var rows []widgets.Track
		var focusOrder []ui.Widget
		row := 0
		children = append(children, widgets.GridChild{Row: row, Child: &widgets.Label{Text: "Find (F7 / Ctrl+F for instant search):"}})
		rows = append(rows, widgets.Track{Kind: widgets.TrackAuto})
		row++
		children = append(children, widgets.GridChild{Row: row, Child: findInput})
		rows = append(rows, widgets.Track{Kind: widgets.TrackFixed, Value: 1})
		focusOrder = append(focusOrder, findInput)
		row++

		if !e.hexMode {
			children = append(children, widgets.GridChild{Row: row, Child: replaceCB})
			rows = append(rows, widgets.Track{Kind: widgets.TrackAuto})
			focusOrder = append(focusOrder, replaceCB)
			row++
		}

		if expanded && !e.hexMode {
			children = append(children, widgets.GridChild{Row: row, Child: &widgets.Label{Text: "Replace with:"}})
			rows = append(rows, widgets.Track{Kind: widgets.TrackAuto})
			row++
			children = append(children, widgets.GridChild{Row: row, Child: replaceInput})
			rows = append(rows, widgets.Track{Kind: widgets.TrackFixed, Value: 1})
			focusOrder = append(focusOrder, replaceInput)
			row++
		}

		children = append(children,
			widgets.GridChild{Row: row, Child: caseCB},
			widgets.GridChild{Row: row + 1, Child: wordCB},
			widgets.GridChild{Row: row + 2, Child: regexCB},
			widgets.GridChild{Row: row + 3, Child: buttonRow},
		)
		rows = append(rows,
			widgets.Track{Kind: widgets.TrackAuto},
			widgets.Track{Kind: widgets.TrackAuto},
			widgets.Track{Kind: widgets.TrackAuto},
			widgets.Track{Kind: widgets.TrackAuto},
		)
		focusOrder = append(focusOrder, caseCB, wordCB, regexCB, buttonRow)

		title := "Find"
		if expanded && !e.hexMode {
			title = "Find & Replace"
		}
		focusIdx := 0
		if focusReplaceCB {
			for i, w := range focusOrder {
				if w == replaceCB {
					focusIdx = i
					break
				}
			}
		}
		e.modal = &editorModal{
			title:      title,
			minW:       50,
			maxW:       68,
			layout:     &widgets.Grid{Columns: []widgets.Track{{Kind: widgets.TrackFraction, Value: 1}}, Rows: rows, Children: children},
			focusOrder: focusOrder,
			focusIdx:   focusIdx,
			onSubmit:   findNextAction,
			onCancel:   cancelAction,
			onKey: func(ev input.KeyPressEvent) bool {
				isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)
				hasCtrl := ev.Mod.Contains(input.ModCtrl)
				hasAlt := ev.Mod.Contains(input.ModAlt)
				hasShift := ev.Mod.Contains(input.ModShift)
				if (ev.Code == input.KeyF7 && !hasCtrl && !hasAlt && !hasShift && !isCmd) ||
					((hasCtrl || isCmd) && !hasAlt && !hasShift && (ev.Code == 'f' || ev.Code == 'F')) {
					syncSearch()
					e.closeModal()
					e.beginInstantSearch()
					return true
				}
				return false
			},
		}
		e.modal.syncFocus()
	}

	rebuild(withReplace && !e.hexMode, false)
}

func (e *editorModel) openHelpModal() {
	lines := []string{
		"Navigation:   Arrows, Ctrl/Alt+Arrows (word), Home/End, PgUp/PgDn, Ctrl+G (Go To)",
		"Selection:    Shift+Arrows/Home/End/PgUp/PgDn, Ctrl+A (All)",
		"Clipboard:    Ctrl+C (Copy), Ctrl+X (Cut), Ctrl+V (Paste)",
		"Search:       F7 / Ctrl+F (Find), Shift+F7 / Ctrl+R (Replace), F3 / Shift+F3 (Next/Prev)",
		"Instant Find: Lonely Alt or F7/Ctrl+F inside Find popup (type in status bar)",
		"Modes:        F4 / Ctrl+H (Hex/Text), F6 / Alt+D (Diff), Alt+Z (Word Wrap), F8 / Alt+E (Encoding)",
		"Diff Mode:    Alt+S (Side-by-Side/Unified), Alt+Down/Up or Alt+N/P (Next/Prev Hunk)",
		"File:         F2 / Ctrl+S (Save), Esc / Ctrl+W / Ctrl+Q / F10 / Alt+X (Close)",
	}
	closeAction := func() { e.closeModal() }
	buttons := widgets.NewButtonRow([]widgets.Button{
		{Label: "Close", OnPress: closeAction},
	})
	children := make([]widgets.GridChild, 0, len(lines)+2)
	for i, ln := range lines {
		children = append(children, widgets.GridChild{Row: i, Child: &widgets.Label{Text: ln}})
	}
	children = append(children,
		widgets.GridChild{Row: len(lines), Child: &widgets.Label{Text: ""}},
		widgets.GridChild{Row: len(lines) + 1, Child: buttons},
	)
	e.modal = &editorModal{
		title:      "Keyboard Shortcuts (F1)",
		minW:       64,
		maxW:       88,
		layout:     &widgets.Grid{Columns: []widgets.Track{{Kind: widgets.TrackFraction, Value: 1}}, Children: children},
		focusOrder: []ui.Widget{buttons},
		onSubmit:   closeAction,
		onCancel:   closeAction,
		onKey: func(ev input.KeyPressEvent) bool {
			if ev.Code == input.KeyF1 {
				closeAction()
				return true
			}
			return false
		},
	}
	e.modal.syncFocus()
}

func (e *editorModel) openGotoModal() {
	hint := "Format: line | line:col | @char | 0xhex | b<byte>"
	if e.hexMode {
		hint = "Hex offset: 0x1A0 or b416 (or row:col)"
	}
	gotoInput := modalInput("")
	goAction := func() {
		raw := gotoInput.Value()
		e.closeModal()
		_ = e.jumpTo(raw)
	}
	cancelAction := func() { e.closeModal() }
	buttons := widgets.NewButtonRow([]widgets.Button{
		{Label: "Go", OnPress: goAction},
		{Label: "Cancel", OnPress: cancelAction},
	})
	grid := &widgets.Grid{
		Columns: []widgets.Track{{Kind: widgets.TrackFraction, Value: 1}},
		Rows: []widgets.Track{
			{Kind: widgets.TrackAuto},
			{Kind: widgets.TrackFixed, Value: 1},
			{Kind: widgets.TrackAuto},
		},
		Children: []widgets.GridChild{
			{Row: 0, Child: &widgets.Label{Text: hint}},
			{Row: 1, Child: gotoInput},
			{Row: 2, Child: buttons},
		},
	}
	e.modal = &editorModal{
		title:      "Go To",
		minW:       50,
		maxW:       66,
		layout:     grid,
		focusOrder: []ui.Widget{gotoInput, buttons},
		onSubmit:   goAction,
		onCancel:   cancelAction,
	}
	e.modal.syncFocus()
}

type encodingListWidget struct {
	all      []EncodingSpec
	filtered []EncodingSpec
	selected int
	top      int
	maxRows  int
}

func (l *encodingListWidget) setFilter(query string) {
	q := strings.ToLower(strings.TrimSpace(query))
	l.filtered = l.filtered[:0]
	for _, spec := range l.all {
		if q == "" || strings.Contains(strings.ToLower(spec.Name), q) ||
			strings.Contains(strings.ToLower(spec.ID), q) ||
			strings.Contains(strings.ToLower(spec.ShortName), q) {
			l.filtered = append(l.filtered, spec)
		}
	}
	if l.selected >= len(l.filtered) {
		l.selected = max(0, len(l.filtered)-1)
	}
	l.top = 0
}

func (l *encodingListWidget) current() (EncodingSpec, bool) {
	if len(l.filtered) == 0 || l.selected < 0 || l.selected >= len(l.filtered) {
		return EncodingSpec{}, false
	}
	return l.filtered[l.selected], true
}

func (l *encodingListWidget) move(delta int) {
	if len(l.filtered) == 0 {
		return
	}
	l.selected += delta
	if l.selected < 0 {
		l.selected = 0
	}
	if l.selected >= len(l.filtered) {
		l.selected = len(l.filtered) - 1
	}
}

func (l *encodingListWidget) Measure(c ui.Constraints) ui.Size {
	w := c.MaxW
	if w <= 0 {
		w = 44
	}
	h := l.maxRows
	if h <= 0 {
		h = 8
	}
	if c.MaxH > 0 && h > c.MaxH {
		h = c.MaxH
	}
	return ui.Size{W: w, H: max(1, h)}
}

func (l *encodingListWidget) Render(r ui.Rect, ctx ui.RenderContext) string {
	w, h := max(1, r.W), max(1, r.H)
	buf := terminal.NewCellBuf(w, h)
	baseStyle := terminal.NewStyle(colorModalText, colorModalBg, 0)
	selStyle := terminal.NewStyle(colorModalTitle, colorModalBorder, terminal.CharBold)
	buf.Fill(terminal.Rect{W: w, H: h}, terminal.Cell{Grapheme: " ", Style: baseStyle})

	if l.selected < l.top {
		l.top = l.selected
	}
	if l.selected >= l.top+h {
		l.top = l.selected - h + 1
	}
	if l.top < 0 {
		l.top = 0
	}
	for row := 0; row < h; row++ {
		idx := l.top + row
		if idx >= len(l.filtered) {
			break
		}
		spec := l.filtered[idx]
		line := fmt.Sprintf(" %-10s %s", spec.ShortName, spec.Name)
		st := baseStyle
		if idx == l.selected {
			st = selStyle
			buf.Fill(terminal.Rect{X: 0, Y: row, W: w, H: 1}, terminal.Cell{Grapheme: " ", Style: selStyle})
		}
		drawEditorText(&buf, 0, row, truncateStringToWidth(line, w), w, st)
	}
	return ui.ANSIFrame(buf, ui.CursorPos{})
}

func (l *encodingListWidget) HandleEvent(ev input.Event) bool { return false }

func (e *editorModel) openEncodingModal() {
	list := &encodingListWidget{all: supportedEncodings, maxRows: 8}
	list.setFilter("")
	for i, spec := range list.filtered {
		if spec.ID == e.encoding.ID {
			list.selected = i
			break
		}
	}

	filterInput := widgets.NewTextInput(widgets.TextInputOptions{
		AllowPaste: true,
		OnChanged:  func(v string) { list.setFilter(v) },
	})

	reopenAction := func() {
		if spec, ok := list.current(); ok {
			e.reopenWithEncoding(spec)
		}
		e.closeModal()
	}
	convertAction := func() {
		if spec, ok := list.current(); ok {
			e.setSaveEncoding(spec)
		}
		e.closeModal()
	}
	cancelAction := func() { e.closeModal() }

	buttons := widgets.NewButtonRow([]widgets.Button{
		{Label: "Reopen", Hotkey: "r", OnPress: reopenAction},
		{Label: "Save As", Hotkey: "s", OnPress: convertAction},
		{Label: "Cancel", OnPress: cancelAction},
	})
	grid := &widgets.Grid{
		Columns: []widgets.Track{{Kind: widgets.TrackFraction, Value: 1}},
		Rows: []widgets.Track{
			{Kind: widgets.TrackAuto},
			{Kind: widgets.TrackFixed, Value: 1},
			{Kind: widgets.TrackAuto},
			{Kind: widgets.TrackAuto},
		},
		Children: []widgets.GridChild{
			{Row: 0, Child: &widgets.Label{Text: fmt.Sprintf("Current: %s — filter or Up/Down to select:", e.encoding.Name)}},
			{Row: 1, Child: filterInput},
			{Row: 2, Child: list},
			{Row: 3, Child: buttons},
		},
	}
	e.modal = &editorModal{
		title:      "Encoding",
		minW:       54,
		maxW:       70,
		layout:     grid,
		focusOrder: []ui.Widget{filterInput, buttons},
		onSubmit:   reopenAction,
		onCancel:   cancelAction,
		onKey: func(ev input.KeyPressEvent) bool {
			switch ev.Code {
			case input.KeyUp:
				list.move(-1)
				return true
			case input.KeyDown:
				list.move(1)
				return true
			case input.KeyPgUp:
				list.move(-list.maxRows)
				return true
			case input.KeyPgDown:
				list.move(list.maxRows)
				return true
			}
			return false
		},
	}
	e.modal.syncFocus()
}

func (e *editorModel) reopenWithEncoding(spec EncodingSpec) {
	if len(e.rawBytes) == 0 && (len(e.lines) > 1 || (len(e.lines) == 1 && e.lines[0] != "")) {
		e.syncRawFromText()
	}
	e.encoding = spec
	e.syncTextFromRaw()
	if e.diffHasBase {
		e.decodeDiffBase()
		e.diffDirty = true
	}
	e.status = "Reopened as " + spec.ShortName
}

func (e *editorModel) setSaveEncoding(spec EncodingSpec) {
	e.encoding = spec
	e.dirty = true
	e.status = "Encoding set to " + spec.ShortName + " (unsaved)"
}
