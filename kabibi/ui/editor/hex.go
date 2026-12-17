package editor

import (
	"fmt"
	"strings"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func hexBytesPerRow(width int) int {
	if width >= 76 {
		return 16
	}
	return 8
}

func (e *editorModel) syncRawFromText() {
	content := strings.Join(e.lines, "\n")
	if e.eol == "\r\n" {
		content = strings.ReplaceAll(content, "\n", "\r\n")
	}
	encoded, err := encodeText(content, e.encoding)
	if err == nil {
		e.rawBytes = encoded
	} else {
		e.rawBytes = []byte(content)
	}
	e.rawDirty = false
}

func (e *editorModel) syncTextFromRaw() {
	decoded := decodeBytes(e.rawBytes, e.encoding)
	eol := "\n"
	if strings.Contains(decoded, "\r\n") {
		eol = "\r\n"
		decoded = strings.ReplaceAll(decoded, "\r\n", "\n")
	}
	e.eol = eol
	lines := strings.Split(decoded, "\n")
	if len(lines) == 0 {
		lines = []string{""}
	}
	e.lines = lines
	e.hlValid = false
	e.clampCursor()
}

func (e *editorModel) toggleHexMode() {
	if e.hexMode {
		if e.rawDirty {
			e.syncTextFromRaw()
			e.rawDirty = false
		}
		e.hexMode = false
		e.status = "Text mode"
		return
	}
	if e.dirty || len(e.rawBytes) == 0 && (len(e.lines) > 1 || (len(e.lines) == 1 && e.lines[0] != "")) {
		e.syncRawFromText()
	}
	e.hexMode = true
	e.hexReadOnly = true
	e.hexNibble = 0
	e.clampHexCursor()
	e.status = "Hex mode (read-only · Alt+R to edit)"
}

func (e *editorModel) toggleHexReadOnly() {
	e.hexReadOnly = !e.hexReadOnly
	e.hexNibble = 0
	if e.hexReadOnly {
		e.status = "Hex mode: read-only"
	} else {
		e.status = "Hex mode: overwrite enabled"
	}
}

func (e *editorModel) clampHexCursor() {
	if len(e.rawBytes) == 0 {
		e.hexCursor = 0
		e.hexNibble = 0
		e.hexTopRow = 0
		return
	}
	if e.hexCursor < 0 {
		e.hexCursor = 0
	}
	if e.hexCursor >= len(e.rawBytes) {
		e.hexCursor = len(e.rawBytes) - 1
	}
}

func (e *editorModel) handleHexKey(ev input.KeyPressEvent) {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)
	bpr := hexBytesPerRow(e.width)
	pageBytes := e.pageRows() * bpr

	switch ev.Code {
	case input.KeyTab:
		e.hexAsciiFocus = !e.hexAsciiFocus
		e.hexNibble = 0
		return
	case input.KeyLeft:
		if !e.hexAsciiFocus && e.hexNibble == 1 {
			e.hexNibble = 0
		} else if e.hexCursor > 0 {
			e.hexCursor--
			e.hexNibble = 0
		}
		return
	case input.KeyRight:
		if !e.hexAsciiFocus && e.hexNibble == 0 && !e.hexReadOnly {
			e.hexNibble = 1
		} else if e.hexCursor+1 < len(e.rawBytes) {
			e.hexCursor++
			e.hexNibble = 0
		}
		return
	case input.KeyUp:
		e.hexCursor -= bpr
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyDown:
		e.hexCursor += bpr
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyPgUp:
		e.hexCursor -= pageBytes
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyPgDown:
		e.hexCursor += pageBytes
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyHome:
		if hasCtrl || isCmd {
			e.hexCursor = 0
		} else {
			e.hexCursor -= e.hexCursor % bpr
		}
		e.hexNibble = 0
		return
	case input.KeyEnd:
		if hasCtrl || isCmd {
			e.hexCursor = len(e.rawBytes) - 1
		} else {
			rowEnd := e.hexCursor - (e.hexCursor % bpr) + bpr - 1
			if rowEnd >= len(e.rawBytes) {
				rowEnd = len(e.rawBytes) - 1
			}
			e.hexCursor = rowEnd
		}
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyBackspace:
		if e.hexCursor > 0 {
			e.hexCursor--
			e.hexNibble = 0
		}
		return
	}

	if hasCtrl || hasAlt || isCmd {
		return
	}

	if len(e.rawBytes) == 0 {
		return
	}
	if e.hexReadOnly {
		e.status = "Hex mode is read-only (press Alt+R to overwrite)"
		return
	}

	var r rune
	if ev.Text != "" {
		rs := []rune(ev.Text)
		if len(rs) > 0 {
			r = rs[0]
		}
	} else if ev.Code >= 32 && ev.Code < 127 {
		r = ev.Code
	}
	if r == 0 {
		return
	}

	if e.hexAsciiFocus {
		if r >= 0x20 && r <= 0x7E {
			e.rawBytes[e.hexCursor] = byte(r)
			e.rawDirty = true
			e.dirty = true
			e.confirmQuit = false
			if e.hexCursor+1 < len(e.rawBytes) {
				e.hexCursor++
			}
		}
		return
	}

	nibble, ok := hexNibbleValue(r)
	if !ok {
		return
	}
	cur := e.rawBytes[e.hexCursor]
	if e.hexNibble == 0 {
		e.rawBytes[e.hexCursor] = (nibble << 4) | (cur & 0x0F)
		e.hexNibble = 1
	} else {
		e.rawBytes[e.hexCursor] = (cur & 0xF0) | nibble
		e.hexNibble = 0
		if e.hexCursor+1 < len(e.rawBytes) {
			e.hexCursor++
		}
	}
	e.rawDirty = true
	e.dirty = true
	e.confirmQuit = false
}

func hexNibbleValue(r rune) (byte, bool) {
	r = unicode.ToLower(r)
	switch {
	case r >= '0' && r <= '9':
		return byte(r - '0'), true
	case r >= 'a' && r <= 'f':
		return byte(r-'a') + 10, true
	default:
		return 0, false
	}
}

func (e *editorModel) renderHex(out *terminal.CellBuf, contentRows int, focused bool) ui.CursorPos {
	e.clampHexCursor()
	bpr := hexBytesPerRow(e.width)
	totalRows := (len(e.rawBytes) + bpr - 1) / bpr
	if totalRows < 1 {
		totalRows = 1
	}
	curRow := e.hexCursor / bpr
	if curRow < e.hexTopRow {
		e.hexTopRow = curRow
	}
	if contentRows > 0 && curRow >= e.hexTopRow+contentRows {
		e.hexTopRow = curRow - contentRows + 1
	}
	if e.hexTopRow < 0 {
		e.hexTopRow = 0
	}

	addrStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	sepStyle := terminal.NewStyle(colorHexSepFg, editorBgColor, 0)
	hexStyle := terminal.NewStyle(editorForeground[sidDefault], editorBgColor, 0)
	zeroStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	asciiStyle := terminal.NewStyle(editorForeground[sidString], editorBgColor, 0)
	nonPrintStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	activeStyle := terminal.NewStyle(colorTitleFg, colorTitleBg, terminal.CharBold)
	pairedStyle := terminal.NewStyle(colorTitleFg, colorHexPairedBg, 0)

	thumbStart, thumbEnd := scrollbarThumb(totalRows, contentRows, e.hexTopRow)
	cursor := ui.CursorPos{}

	hexStartX := 11 // "00000000: " + leading space
	midGroup := bpr / 2
	// Each byte takes 3 cols ("XX "), plus 2 extra cols for "│ " after midGroup.
	asciiStartX := hexStartX + bpr*3 + 3

	for row := 0; row < contentRows && row+1 < e.height-1; row++ {
		y := row + 1
		dataRow := e.hexTopRow + row
		rowOffset := dataRow * bpr
		if rowOffset < len(e.rawBytes) || (len(e.rawBytes) == 0 && dataRow == 0) {
			addr := fmt.Sprintf(" %08X:", rowOffset)
			drawEditorText(out, 0, y, addr, 10, addrStyle)

			for i := 0; i < bpr; i++ {
				off := rowOffset + i
				x := hexStartX + i*3
				if i >= midGroup {
					x += 2
				}
				if i == midGroup {
					drawEditorText(out, hexStartX+midGroup*3, y, "│", 1, sepStyle)
				}
				if off >= len(e.rawBytes) {
					continue
				}
				b := e.rawBytes[off]
				isCur := off == e.hexCursor

				bStyle := hexStyle
				if b == 0 {
					bStyle = zeroStyle
				}
				if isCur {
					if !e.hexAsciiFocus {
						bStyle = activeStyle
					} else {
						bStyle = pairedStyle
					}
				}
				drawEditorText(out, x, y, fmt.Sprintf("%02X", b), 2, bStyle)

				ax := asciiStartX + i
				if ax < e.width-1 {
					ch := "."
					cStyle := nonPrintStyle
					if b >= 0x20 && b <= 0x7E {
						ch = string(rune(b))
						cStyle = asciiStyle
					}
					if isCur {
						if e.hexAsciiFocus {
							cStyle = activeStyle
						} else {
							cStyle = pairedStyle
						}
					}
					drawEditorText(out, ax, y, ch, 1, cStyle)
				}

				if isCur && focused {
					if e.hexAsciiFocus && asciiStartX+i < e.width-1 {
						cursor = ui.CursorPos{X: asciiStartX + i, Y: y, Visible: true}
					} else if x+e.hexNibble < e.width-1 {
						cursor = ui.CursorPos{X: x + e.hexNibble, Y: y, Visible: true}
					}
				}
			}
		}

		scroll := "│"
		if row >= thumbStart && row < thumbEnd {
			scroll = "█"
		}
		drawEditorText(out, e.width-1, y, scroll, 1, addrStyle)
	}
	return cursor
}
