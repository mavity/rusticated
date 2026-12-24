package editor

import (
	"path/filepath"
	"strings"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
)

func (e *editorModel) requestClose() {
	if e.dirty {
		if e.SaveOnExit {
			if err := e.save(); err != nil {
				e.status = "save failed: " + err.Error()
				return
			}
			e.triggerClose()
			return
		}
		e.openSaveConfirmModal()
		return
	}
	e.triggerClose()
}

func (e *editorModel) isReadOnly() bool {
	if e.hexMode {
		return e.hexReadOnly
	}
	return e.readOnly
}

func (e *editorModel) ensureWritable() bool {
	if !e.isReadOnly() {
		return true
	}
	e.roPromptActive = true
	e.roPromptInput = ""
	if e.isBinary || e.hexMode {
		e.roPromptMsg = "Binary file is read-only — type 'edit' + Enter to unlock"
	} else {
		e.roPromptMsg = "File is read-only — type 'edit' + Enter to unlock"
	}
	return false
}

func (e *editorModel) handleReadOnlyPromptKey(ev input.KeyPressEvent) {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)

	switch ev.Code {
	case input.KeyEscape:
		e.roPromptActive = false
		e.roPromptInput = ""
		return
	case input.KeyEnter:
		if strings.TrimSpace(e.roPromptInput) == "edit" {
			e.readOnly = false
			e.hexReadOnly = false
			e.roPromptActive = false
			e.roPromptInput = ""
			e.status = "Editing enabled"
			return
		}
		e.roPromptActive = false
		e.roPromptInput = ""
		return
	case input.KeyBackspace:
		runes := []rune(e.roPromptInput)
		if len(runes) > 0 {
			e.roPromptInput = string(runes[:len(runes)-1])
		}
		return
	}

	if !hasCtrl && !hasAlt && !isCmd {
		var text string
		if ev.Text != "" {
			text = ev.Text
		} else if ev.Code >= 32 && ev.Code < 127 {
			text = string(ev.Code)
		}
		if text != "" && len([]rune(e.roPromptInput)) < 16 {
			e.roPromptInput += text
		}
	}
}

func (e *editorModel) handleKeyEvent(ev input.KeyPressEvent) {
	if e == nil {
		return
	}

	if e.roPromptActive {
		e.handleReadOnlyPromptKey(ev)
		return
	}

	if e.instantSearch {
		e.handleInstantSearchKey(ev)
		return
	}

	// Backward compatibility: if a test sets confirmQuit=true directly without opening the modal,
	// ensure the Save-on-Close popup modal is open and handles the key.
	if e.confirmQuit && e.modal == nil {
		e.openSaveConfirmModal()
	}
	if e.modal != nil {
		e.modal.handleEvent(ev)
		return
	}

	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	hasShift := ev.Mod.Contains(input.ModShift)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)
	ch := unicode.ToLower(ev.Code)

	// Lonely Alt key opens instant-search-as-you-type in the status bar.
	if (ev.Code == input.KeyLeftAlt || ev.Code == input.KeyRightAlt) && !hasCtrl && !hasShift && !isCmd {
		e.beginInstantSearch()
		return
	}

	// Global editor shortcuts (work in both Text and Hex modes).
	switch {
	case ev.Code == input.KeyF1 && !hasCtrl && !hasAlt && !hasShift && !isCmd:
		e.openHelpModal()
		return
	case ev.Code == input.KeyEscape && !hasCtrl && !hasAlt && !isCmd:
		e.requestClose()
		return
	case ev.Code == input.KeyF10 && !hasCtrl && !hasAlt && !isCmd:
		e.requestClose()
		return
	case (hasCtrl || isCmd) && !hasAlt && !hasShift && (ch == 'w' || ch == 'q'):
		e.requestClose()
		return
	case hasAlt && !hasCtrl && !isCmd && ch == 'x':
		e.requestClose()
		return
	case (ev.Code == input.KeyF2 && !hasCtrl && !hasAlt && !isCmd) || ((hasCtrl || isCmd) && !hasAlt && !hasShift && ch == 's'):
		if err := e.save(); err != nil {
			e.status = "save failed: " + err.Error()
		} else {
			e.status = "Saved " + filepath.Base(e.path)
		}
		return
	case (ev.Code == input.KeyF4 && !hasCtrl && !hasAlt && !isCmd) || (hasCtrl && !hasAlt && !isCmd && ch == 'h'):
		e.toggleHexMode()
		return
	case (ev.Code == input.KeyF6 && !hasCtrl && !hasAlt && !hasShift && !isCmd) || (hasAlt && !hasCtrl && !hasShift && !isCmd && ch == 'd'):
		e.toggleDiffMode()
		return
	case ev.Code == input.KeyF8 || (hasAlt && !hasCtrl && !isCmd && ch == 'e'):
		e.openEncodingModal()
		return
	case (hasCtrl || isCmd) && !hasAlt && !hasShift && ch == 'g':
		e.openGotoModal()
		return
	case (ev.Code == input.KeyF7 && hasShift && !hasCtrl && !hasAlt && !isCmd) ||
		((hasCtrl || isCmd) && !hasAlt && !hasShift && ch == 'r') ||
		(isCmd && hasAlt && ch == 'f') || (ev.Code == input.KeyF7 && hasCtrl):
		if !e.hexMode {
			e.openFindModal(true)
		}
		return
	case ((hasCtrl || isCmd) && !hasAlt && !hasShift && ch == 'f') || (ev.Code == input.KeyF7 && !hasCtrl && !hasAlt && !hasShift):
		e.openFindModal(false)
		return
	case ev.Code == input.KeyF3 && !hasCtrl && !hasAlt && !isCmd:
		if hasShift {
			e.findNext(-1)
		} else {
			e.findNext(1)
		}
		return
	case hasAlt && !hasCtrl && !isCmd && ch == 'z':
		e.wrapMode = !e.wrapMode
		e.left = 0
		e.diffLeft = 0
		e.diffTop = 0
		if e.wrapMode {
			e.status = "Word wrap: ON"
		} else {
			e.status = "Word wrap: OFF"
		}
		return
	}

	if e.hexMode {
		e.handleHexKey(ev)
		return
	}

	if e.diffMode {
		e.handleDiffKey(ev)
		return
	}

	// Text mode editing & navigation shortcuts.
	switch ev.Code {
	case input.KeyEnter:
		if !e.ensureWritable() {
			return
		}
		e.deleteSelectionIfAny()
		e.newline()
		return
	case input.KeyTab:
		if !hasCtrl && !hasAlt && !isCmd {
			if !e.ensureWritable() {
				return
			}
			e.deleteSelectionIfAny()
			e.insertRune('\t')
		}
		return
	case input.KeyBackspace:
		if !e.ensureWritable() {
			return
		}
		if isCmd {
			e.killToLineStart()
		} else if hasCtrl || hasAlt {
			e.deleteWordBackward()
		} else if !e.deleteSelectionIfAny() {
			e.backspace()
		}
		return
	case input.KeyDelete:
		if !e.ensureWritable() {
			return
		}
		if hasCtrl || hasAlt {
			e.deleteWordForward()
		} else if !e.deleteSelectionIfAny() {
			e.deleteForward()
		}
		return
	case input.KeyLeft:
		if isCmd {
			e.moveHome(hasShift)
		} else if hasCtrl || hasAlt {
			e.moveWord(-1, hasShift)
		} else {
			e.moveLeft(hasShift)
		}
		e.clampCursor()
		return
	case input.KeyRight:
		if isCmd {
			e.moveEnd(hasShift)
		} else if hasCtrl || hasAlt {
			e.moveWord(1, hasShift)
		} else {
			e.moveRight(hasShift)
		}
		e.clampCursor()
		return
	case input.KeyUp:
		e.moveVertical(-1, hasShift)
		e.clampCursor()
		return
	case input.KeyDown:
		e.moveVertical(1, hasShift)
		e.clampCursor()
		return
	case input.KeyHome:
		if hasCtrl || isCmd {
			e.moveDocStart(hasShift)
		} else {
			e.moveHome(hasShift)
		}
		e.clampCursor()
		return
	case input.KeyEnd:
		if hasCtrl || isCmd {
			e.moveDocEnd(hasShift)
		} else {
			e.moveEnd(hasShift)
		}
		e.clampCursor()
		return
	case input.KeyPgUp:
		e.moveVertical(-(e.pageRows()), hasShift)
		e.clampCursor()
		return
	case input.KeyPgDown:
		e.moveVertical(e.pageRows(), hasShift)
		e.clampCursor()
		return
	case input.KeySpace:
		if !hasCtrl && !hasAlt && !isCmd {
			if !e.ensureWritable() {
				return
			}
			e.deleteSelectionIfAny()
			e.insertRune(' ')
		}
		return
	}

	if isCmd && !hasCtrl && !hasAlt {
		switch ch {
		case 'a':
			e.selectAll()
			return
		case 'c':
			e.copySelection()
			return
		case 'x':
			if !e.ensureWritable() {
				return
			}
			e.cutSelection()
			return
		case 'v':
			if !e.ensureWritable() {
				return
			}
			e.pasteClipboard()
			return
		}
	}

	if hasCtrl && !hasAlt && !isCmd {
		switch ch {
		case 'a':
			e.selectAll()
			return
		case 'c':
			e.copySelection()
			return
		case 'x':
			if !e.ensureWritable() {
				return
			}
			e.cutSelection()
			return
		case 'v':
			if !e.ensureWritable() {
				return
			}
			e.pasteClipboard()
			return
		case 'u':
			if !e.ensureWritable() {
				return
			}
			e.killToLineStart()
			return
		case 'k':
			if !e.ensureWritable() {
				return
			}
			e.killToLineEnd()
			return
		case 'e':
			e.moveEnd(hasShift)
			e.clampCursor()
			return
		}
		return
	}

	if hasAlt && !hasCtrl && !isCmd {
		switch ch {
		case 'b':
			e.moveWord(-1, hasShift)
			e.clampCursor()
			return
		case 'f':
			e.moveWord(1, hasShift)
			e.clampCursor()
			return
		case 'd':
			if !e.ensureWritable() {
				return
			}
			e.deleteWordForward()
			return
		}
		return
	}

	if !hasCtrl && !hasAlt && !isCmd {
		var text string
		if ev.Text != "" {
			text = ev.Text
		} else if ev.Code >= 32 && ev.Code < 127 {
			text = string(ev.Code)
		}
		if text != "" {
			if !e.ensureWritable() {
				return
			}
			e.deleteSelectionIfAny()
			for _, r := range text {
				e.insertRune(r)
			}
			e.clampCursor()
		}
	}
}

func (e *editorModel) copySelection() {
	if txt := e.selectionText(); txt != "" {
		ui.SetClipboard(txt, e.ctx.CopyToClipboard)
		e.status = "Copied"
	}
}

func (e *editorModel) cutSelection() {
	if txt := e.selectionText(); txt != "" {
		ui.SetClipboard(txt, e.ctx.CopyToClipboard)
		e.deleteSelection()
		e.status = "Cut"
	}
}

func (e *editorModel) pasteClipboard() {
	if txt := ui.GetClipboard(); txt != "" {
		e.deleteSelectionIfAny()
		e.insertText(txt)
		e.clampCursor()
	}
}

func (e *editorModel) moveDocStart(extend bool) {
	e.startSelectIfNeeded(extend)
	e.cy, e.cx, e.prefCol = 0, 0, 0
}

func (e *editorModel) moveDocEnd(extend bool) {
	e.startSelectIfNeeded(extend)
	e.cy = len(e.lines) - 1
	e.cx = len(e.curRunes())
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
}

func (e *editorModel) deleteWordBackward() {
	if e.deleteSelectionIfAny() {
		return
	}
	if e.cx == 0 {
		e.backspace()
		return
	}
	runes := e.curRunes()
	end := e.cx
	start := end
	for start > 0 && !isWordRune(runes[start-1]) {
		start--
	}
	for start > 0 && isWordRune(runes[start-1]) {
		start--
	}
	start = snapRuneIndexToGrapheme(e.lines[e.cy], start)
	e.lines[e.cy] = string(runes[:start]) + string(runes[end:])
	e.cx = start
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
	e.invalidate()
}

func (e *editorModel) deleteWordForward() {
	if e.deleteSelectionIfAny() {
		return
	}
	runes := e.curRunes()
	if e.cx >= len(runes) {
		e.deleteForward()
		return
	}
	start := e.cx
	end := start
	for end < len(runes) && !isWordRune(runes[end]) {
		end++
	}
	for end < len(runes) && isWordRune(runes[end]) {
		end++
	}
	e.lines[e.cy] = string(runes[:start]) + string(runes[end:])
	e.invalidate()
}

func (e *editorModel) killToLineStart() {
	if e.deleteSelectionIfAny() {
		return
	}
	if e.cx == 0 {
		return
	}
	runes := e.curRunes()
	e.lines[e.cy] = string(runes[e.cx:])
	e.cx = 0
	e.prefCol = 0
	e.invalidate()
}

func (e *editorModel) killToLineEnd() {
	if e.deleteSelectionIfAny() {
		return
	}
	runes := e.curRunes()
	if e.cx >= len(runes) {
		return
	}
	e.lines[e.cy] = string(runes[:e.cx])
	e.invalidate()
}
