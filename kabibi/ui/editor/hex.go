package editor

import (
	"fmt"
	"strings"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

type hexSep struct {
	x      int
	char   string
	bright bool
}

type hexRowLayout struct {
	bpr        int
	byteX      []int
	seps       []hexSep
	asciiStart int
	totalWidth int
}

var hexWidthSteps = []int{256, 192, 128, 96, 64, 48, 32, 24, 16, 8}

func hexLayoutForBPR(bpr int) hexRowLayout {
	byteX := make([]int, bpr)
	var seps []hexSep
	x := 10 // "%08X: "
	for i := 0; i < bpr; i++ {
		byteX[i] = x
		x += 2
		if i+1 < bpr {
			b := i + 1
			switch {
			case b%128 == 0:
				seps = append(seps, hexSep{x: x + 2, char: "█", bright: true})
				x += 5 // "  █  "
			case b%64 == 0:
				seps = append(seps, hexSep{x: x + 2, char: "┃", bright: true})
				x += 5 // "  ┃  "
			case b%32 == 0:
				seps = append(seps, hexSep{x: x + 2, char: "┃"})
				x += 5 // "  ┃  "
			case b%16 == 0:
				x += 3 // "   "
			case b%8 == 0:
				seps = append(seps, hexSep{x: x + 1, char: "│"})
				x += 3 // " │ "
			case b%4 == 0:
				x += 2 // "  "
			default:
				x += 1 // " "
			}
		}
	}
	asciiStart := x + 2
	totalWidth := asciiStart + bpr + 1 // +1 for scrollbar column
	return hexRowLayout{
		bpr:        bpr,
		byteX:      byteX,
		seps:       seps,
		asciiStart: asciiStart,
		totalWidth: totalWidth,
	}
}

func hexBytesPerRow(width int) int {
	for _, bpr := range hexWidthSteps {
		if hexLayoutForBPR(bpr).totalWidth <= width {
			return bpr
		}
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
		return
	}
	if e.dirty || len(e.rawBytes) == 0 && (len(e.lines) > 1 || (len(e.lines) == 1 && e.lines[0] != "")) {
		e.syncRawFromText()
	}
	e.hexMode = true
	e.diffMode = false
	e.hexReadOnly = true
	e.hexNibble = 0
	e.clampHexCursor()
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

func (e *editorModel) startHexSelectIfNeeded(extend bool) {
	if extend {
		if !e.hexSel {
			e.hexSel = true
			e.hexAnchor = e.hexCursor
		}
	} else {
		e.hexSel = false
	}
}

func (e *editorModel) hexSelectionBounds() (start, end int, ok bool) {
	if !e.hexSel || len(e.rawBytes) == 0 {
		return 0, 0, false
	}
	a, b := e.hexAnchor, e.hexCursor
	if a > b {
		a, b = b, a
	}
	if a < 0 {
		a = 0
	}
	if b >= len(e.rawBytes) {
		b = len(e.rawBytes) - 1
	}
	return a, b, true
}

func (e *editorModel) hexSelectionText() string {
	start, end, ok := e.hexSelectionBounds()
	if !ok {
		return ""
	}
	slice := e.rawBytes[start : end+1]
	if e.hexAsciiFocus {
		return string(slice)
	}
	parts := make([]string, len(slice))
	for i, b := range slice {
		parts[i] = fmt.Sprintf("%02X", b)
	}
	return strings.Join(parts, " ")
}

func (e *editorModel) handleHexKey(ev input.KeyPressEvent) {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	hasShift := ev.Mod.Contains(input.ModShift)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)
	ch := unicode.ToLower(ev.Code)
	bpr := hexBytesPerRow(e.width)
	pageBytes := e.pageRows() * bpr

	if (hasCtrl || isCmd) && !hasAlt && !hasShift {
		switch ch {
		case 'a':
			if len(e.rawBytes) > 0 {
				e.hexSel = true
				e.hexAnchor = 0
				e.hexCursor = len(e.rawBytes) - 1
				e.hexNibble = 0
			}
			return
		case 'c':
			e.copySelection()
			return
		}
	}

	switch ev.Code {
	case input.KeyTab:
		e.hexAsciiFocus = !e.hexAsciiFocus
		e.hexNibble = 0
		return
	case input.KeyLeft:
		e.startHexSelectIfNeeded(hasShift)
		if !hasShift && !e.hexAsciiFocus && e.hexNibble == 1 {
			e.hexNibble = 0
		} else if e.hexCursor > 0 {
			e.hexCursor--
			e.hexNibble = 0
		}
		return
	case input.KeyRight:
		e.startHexSelectIfNeeded(hasShift)
		if !hasShift && !e.hexAsciiFocus && e.hexNibble == 0 && !e.hexReadOnly {
			e.hexNibble = 1
		} else if e.hexCursor+1 < len(e.rawBytes) {
			e.hexCursor++
			e.hexNibble = 0
		}
		return
	case input.KeyUp:
		e.startHexSelectIfNeeded(hasShift)
		e.hexCursor -= bpr
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyDown:
		e.startHexSelectIfNeeded(hasShift)
		e.hexCursor += bpr
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyPgUp:
		e.startHexSelectIfNeeded(hasShift)
		e.hexCursor -= pageBytes
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyPgDown:
		e.startHexSelectIfNeeded(hasShift)
		e.hexCursor += pageBytes
		e.hexNibble = 0
		e.clampHexCursor()
		return
	case input.KeyHome:
		e.startHexSelectIfNeeded(hasShift)
		if hasCtrl || isCmd {
			e.hexCursor = 0
		} else {
			e.hexCursor -= e.hexCursor % bpr
		}
		e.hexNibble = 0
		return
	case input.KeyEnd:
		e.startHexSelectIfNeeded(hasShift)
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
		e.hexSel = false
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
			if !e.ensureWritable() {
				return
			}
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
	if !e.ensureWritable() {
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
	layout := hexLayoutForBPR(hexBytesPerRow(e.width))
	bpr := layout.bpr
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

	addrStyle := terminal.NewStyle(colorGutterFg, colorGutterBg, 0)
	sepStyle := terminal.NewStyle(colorHexSepFg, editorBgColor, 0)
	sepBrightStyle := terminal.NewStyle(0xFFFFFF, editorBgColor, terminal.CharBold)
	hexStyle := terminal.NewStyle(editorForeground[sidDefault], editorBgColor, 0)
	zeroStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	asciiStyle := terminal.NewStyle(editorForeground[sidType], editorBgColor, 0)
	nonPrintStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	selStyle := terminal.NewStyle(editorSelFg, editorSelBg, 0)
	activeStyle := terminal.NewStyle(colorTitleFg, colorTitleBg, terminal.CharBold)
	pairedStyle := terminal.NewStyle(colorTitleFg, colorHexPairedBg, 0)
	scrollStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	selStart, selEnd, hasHexSel := e.hexSelectionBounds()

	thumbStart, thumbEnd := scrollbarThumb(totalRows, contentRows, e.hexTopRow)
	cursor := ui.CursorPos{}

	for row := 0; row < contentRows && row+1 < e.height-1; row++ {
		y := row + 1
		out.Fill(terminal.Rect{X: 0, Y: y, W: 9, H: 1}, terminal.Cell{Grapheme: " ", Style: addrStyle})
		dataRow := e.hexTopRow + row
		rowOffset := dataRow * bpr
		if rowOffset < len(e.rawBytes) || (len(e.rawBytes) == 0 && dataRow == 0) {
			addr := fmt.Sprintf("%08X:", rowOffset)
			drawEditorText(out, 0, y, addr, 9, addrStyle)

			for _, sep := range layout.seps {
				if sep.x < e.width-1 {
					st := sepStyle
					if sep.bright {
						st = sepBrightStyle
					}
					drawEditorText(out, sep.x, y, sep.char, 1, st)
				}
			}

			for i := 0; i < bpr; i++ {
				off := rowOffset + i
				if off >= len(e.rawBytes) {
					continue
				}
				x := layout.byteX[i]
				b := e.rawBytes[off]
				isCur := off == e.hexCursor
				isSel := hasHexSel && off >= selStart && off <= selEnd

				bStyle := hexStyle
				if b == 0 {
					bStyle = zeroStyle
				}
				if isSel {
					bStyle = selStyle
				}
				if isCur {
					if !e.hexAsciiFocus || e.hexReadOnly {
						bStyle = activeStyle
					} else {
						bStyle = pairedStyle
					}
				}
				drawEditorText(out, x, y, fmt.Sprintf("%02X", b), 2, bStyle)

				ax := layout.asciiStart + i
				if ax < e.width-1 {
					ch := "."
					cStyle := nonPrintStyle
					if b >= 0x20 && b <= 0x7E {
						ch = string(rune(b))
						cStyle = asciiStyle
					}
					if isSel {
						cStyle = selStyle
					}
					if isCur {
						if e.hexAsciiFocus && !e.hexReadOnly {
							cStyle = activeStyle
						} else {
							cStyle = pairedStyle
						}
					}
					drawEditorText(out, ax, y, ch, 1, cStyle)
				}

				if isCur && focused && !e.hexReadOnly {
					if e.hexAsciiFocus && layout.asciiStart+i < e.width-1 {
						cursor = ui.CursorPos{X: layout.asciiStart + i, Y: y, Visible: true}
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
		drawEditorText(out, e.width-1, y, scroll, 1, scrollStyle)
	}
	return cursor
}
