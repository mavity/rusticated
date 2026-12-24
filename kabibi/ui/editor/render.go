package editor

import (
	"fmt"
	"os"
	"strings"

	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"golang.org/x/text/language"
	"golang.org/x/text/message"
)

const (
	colorTitleBg       terminal.Color = 0xFFD700
	colorTitleFg       terminal.Color = 0x000080
	colorStatusBg      terminal.Color = 0x3A3A3A
	colorStatusFg      terminal.Color = 0xE5E5E5
	colorStatusHint    terminal.Color = 0xE5E5E5
	colorStatusGold    terminal.Color = 0xFFD700
	colorFirebrickBg   terminal.Color = 0x8B1A1A
	colorFirebrickFg   terminal.Color = 0xFFFFFF
	colorGutterBg      terminal.Color = 0x00004E
	colorGutterFg      terminal.Color = 0x94A3B8
	colorGutterCurFg   terminal.Color = 0xFFD700
	colorHexSepFg      terminal.Color = 0x64748B
	colorHexPairedBg   terminal.Color = 0x38BDF8
	colorBadgeWarnBg   terminal.Color = 0xB91C1C
	colorBadgeWarnFg   terminal.Color = 0xFFFFFF
	colorBadgeInfoBg   terminal.Color = 0x38BDF8
	colorBadgeInfoFg   terminal.Color = 0x000080
	colorMatchBg       terminal.Color = 0xFBBF24
	colorActiveMatBg   terminal.Color = 0xFB923C
	colorMatchFg       terminal.Color = 0x111827
	colorWhite         terminal.Color = 0xE5E5E5
)

var (
	editorBgColor terminal.Color = 0x000078
	editorSelBg   terminal.Color = 0x254E70
	editorSelFg   terminal.Color = 0xFFFFFF

	editorForeground = []terminal.Color{
		sidDefault:  0xE6EDF7,
		sidKeyword:  0xD2A8FF,
		sidString:   0x9ECE6A,
		sidNumber:   0xFFAB70,
		sidComment:  0x8FA3BF,
		sidFunc:     0x79C0FF,
		sidType:     0x56D4DD,
		sidOperator: 0x89DDFF,
	}
)

type editorVisualCell struct {
	grapheme    string
	sid         int
	sel         bool
	match       bool
	activeMatch bool
	cont        bool
	diffKind    diffLineKind
	diffIntra   bool
}

type wrappedRowRef struct {
	lineIdx   int
	subRow    int
	cellStart int
	cellEnd   int
}

func (e *editorModel) renderTitleBar(out *terminal.CellBuf) {
	titleStyle := terminal.NewStyle(colorTitleFg, colorTitleBg, 0)
	out.Fill(terminal.Rect{X: 0, Y: 0, W: e.width, H: 1}, terminal.Cell{Grapheme: " ", Style: titleStyle})

	name := e.path
	if name == "" {
		name = "[untitled]"
	}
	if e.dirty {
		name += " *"
	}

	type badge struct {
		text  string
		style terminal.Style
	}
	var rightBadges []badge
	if e.isReadOnly() {
		rightBadges = append(rightBadges, badge{
			text:  " RO ",
			style: terminal.NewStyle(colorBadgeWarnFg, colorBadgeWarnBg, 0),
		})
	}
	if !e.encoding.IsPlainUTF8() {
		rightBadges = append(rightBadges, badge{
			text:  " " + e.encoding.ShortName + " ",
			style: terminal.NewStyle(colorBadgeWarnFg, colorBadgeWarnBg, 0),
		})
	}
	if !e.hexMode && e.lexer != nil {
		if lang := e.lexer.Config().Name; lang != "" {
			rightBadges = append(rightBadges, badge{text: " " + lang + " ", style: titleStyle})
		}
	}

	rightWidth := 0
	for i, b := range rightBadges {
		if i > 0 {
			rightWidth++
		}
		rightWidth += stringDisplayWidth(b.text)
	}

	leftMax := e.width - rightWidth - 2
	if leftMax < 4 {
		leftMax = max(1, e.width-2)
	}
	left := " " + truncateStringToWidth(name, leftMax)
	drawEditorText(out, 0, 0, left, e.width, titleStyle)

	if rightWidth > 0 && rightWidth < e.width-2 {
		x := e.width - rightWidth
		for i, b := range rightBadges {
			if i > 0 {
				x++
			}
			w := stringDisplayWidth(b.text)
			drawEditorText(out, x, 0, b.text, w, b.style)
			x += w
		}
	}
}

func (e *editorModel) cursorOffsets() (line, col, charOff, byteOff int) {
	if e.hexMode {
		bpr := hexBytesPerRow(e.width)
		line = e.hexCursor/bpr + 1
		col = e.hexCursor%bpr + 1
		return line, col, e.hexCursor + 1, e.hexCursor
	}
	if len(e.lines) == 0 {
		return 1, 1, 1, 0
	}
	cy := clampInt(e.cy, 0, len(e.lines)-1)
	line = cy + 1
	col = graphemeColumnCount(e.lines[cy], e.cx) + 1
	eolLen := len(e.eol)
	if eolLen == 0 {
		eolLen = 1
	}
	for y := 0; y < cy; y++ {
		charOff += len(splitGraphemeSpans(e.lines[y])) + 1
		if encoded, err := encodeText(e.lines[y], e.encoding); err == nil {
			byteOff += len(encoded) + eolLen
		} else {
			byteOff += len(e.lines[y]) + eolLen
		}
	}
	charOff += graphemeColumnCount(e.lines[cy], e.cx)
	runes := []rune(e.lines[cy])
	cx := clampInt(e.cx, 0, len(runes))
	prefix := string(runes[:cx])
	if encoded, err := encodeText(prefix, e.encoding); err == nil {
		byteOff += len(encoded)
	} else {
		byteOff += len(prefix)
	}
	return line, col, charOff + 1, byteOff
}

func (e *editorModel) bufferSizes() (totalBytes, totalChars int) {
	if e.hexMode {
		return len(e.rawBytes), len(e.rawBytes)
	}
	eolLen := len(e.eol)
	if eolLen == 0 {
		eolLen = 1
	}
	for y, ln := range e.lines {
		if y > 0 {
			totalChars++
			totalBytes += eolLen
		}
		totalChars += len(splitGraphemeSpans(ln))
		if encoded, err := encodeText(ln, e.encoding); err == nil {
			totalBytes += len(encoded)
		} else {
			totalBytes += len(ln)
		}
	}
	return totalBytes, totalChars
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func numberPrinterFromEnv() *message.Printer {
	for _, key := range []string{"", "", "LANG"} {
		locale := strings.TrimSpace(os.Getenv(key))
		if locale == "" {
			continue
		}
		locale = strings.SplitN(locale, "@", 2)[0]
		locale = strings.SplitN(locale, ".", 2)[0]
		if strings.EqualFold(locale, "C") || strings.EqualFold(locale, "POSIX") {
			continue
		}
		locale = strings.ReplaceAll(locale, "_", "-")
		tag, err := language.Parse(locale)
		if err == nil && tag != language.Und {
			return message.NewPrinter(tag)
		}
	}
	return message.NewPrinter(language.English)
}

func (e *editorModel) formatNumber(value any) string {
	if e != nil && e.numberPrinter != nil {
		return e.numberPrinter.Sprint(value)
	}
	if e != nil {
		e.numberPrinter = numberPrinterFromEnv()
		return e.numberPrinter.Sprint(value)
	}
	return message.NewPrinter(language.English).Sprint(value)
}

func (e *editorModel) statusLeftPos() string {
	line, col, charOff, byteOff := e.cursorOffsets()
	return fmt.Sprintf(" %s:%s - %s[%s]",
		e.formatNumber(line),
		e.formatNumber(col),
		e.formatNumber(charOff),
		e.formatNumber(byteOff),
	)
}

func (e *editorModel) roPromptFullText() string {
	return e.roPromptMsg + ": " + e.roPromptInput + " "
}

func (e *editorModel) statusBarCursorPos() (ui.CursorPos, bool) {
	if e.height <= 1 || e.width <= 0 {
		return ui.CursorPos{}, false
	}
	y := e.height - 1
	if e.roPromptActive {
		full := e.roPromptFullText()
		rw := stringDisplayWidth(full)
		if rw > e.width {
			rw = e.width
		}
		rx := e.width - rw
		cx := rx + stringDisplayWidth(e.roPromptMsg+": "+e.roPromptInput)
		if cx >= e.width {
			cx = e.width - 1
		}
		return ui.CursorPos{X: cx, Y: y, Visible: true}, true
	}
	if e.instantSearch {
		pos := e.statusLeftPos()
		prefix := pos + "  Find: " + e.instantQuery
		cx := stringDisplayWidth(prefix)
		if cx >= e.width {
			cx = e.width - 1
		}
		return ui.CursorPos{X: cx, Y: y, Visible: true}, true
	}
	return ui.CursorPos{}, false
}

func (e *editorModel) renderStatusBar(out *terminal.CellBuf) {
	if e.height <= 1 {
		return
	}
	y := e.height - 1

	if e.roPromptActive {
		roStyle := terminal.NewStyle(colorFirebrickFg, colorFirebrickBg, terminal.CharBold)
		out.Fill(terminal.Rect{X: 0, Y: y, W: e.width, H: 1}, terminal.Cell{Grapheme: " ", Style: roStyle})
		rightText := e.roPromptFullText()
		rw := stringDisplayWidth(rightText)
		if rw > e.width {
			rw = e.width
		}
		rx := e.width - rw
		pos := e.statusLeftPos()
		if rx > 1 {
			drawEditorText(out, 0, y, truncateStringToWidth(pos, rx-1), rx-1, roStyle)
		}
		drawEditorText(out, rx, y, truncateStringToWidth(rightText, e.width-rx), e.width-rx, roStyle)
		return
	}

	statusBg := colorStatusBg
	diffAvail := e.DiffAvailable()
	diffActive := e.DiffMode()
	if diffActive {
		statusBg = colorStatusDiffActiveBg
	} else if diffAvail {
		statusBg = colorStatusDiffAvailBg
	}
	statusStyle := terminal.NewStyle(colorStatusFg, statusBg, 0)
	out.Fill(terminal.Rect{X: 0, Y: y, W: e.width, H: 1}, terminal.Cell{Grapheme: " ", Style: statusStyle})

	pos := e.statusLeftPos()
	encName := e.encoding.ShortName
	if encName == "" {
		encName = "UTF-8"
	}
	totalBytes, totalChars := e.bufferSizes()
	sizeText := fmt.Sprintf("%sB/%sc", e.formatNumber(totalBytes), e.formatNumber(totalChars))
	lang := ""
	if !e.hexMode && e.lexer != nil {
		lang = e.lexer.Config().Name
	}

	// Build right segments: diff badge (when available/active), encoding (bright gold if non-UTF8), size, syntax language.
	type seg struct {
		text  string
		style terminal.Style
	}
	encStyle := statusStyle
	if !e.encoding.IsPlainUTF8() {
		encStyle = terminal.NewStyle(colorStatusGold, statusBg, terminal.CharBold)
	}
	var rightSegs []seg
	if diffActive {
		layoutTag := "UNI"
		if e.useSideBySideDiff() {
			layoutTag = "SBS"
		}
		diffTag := fmt.Sprintf("DIFF +%d -%d %s", e.diffCache.added, e.diffCache.deleted, layoutTag)
		if e.diffLabel != "" {
			diffTag = fmt.Sprintf("DIFF(%s) +%d -%d %s", e.diffLabel, e.diffCache.added, e.diffCache.deleted, layoutTag)
		}
		rightSegs = append(rightSegs, seg{
			text:  diffTag + " · ",
			style: terminal.NewStyle(colorStatusGold, statusBg, terminal.CharBold),
		})
	} else if diffAvail {
		rightSegs = append(rightSegs, seg{
			text:  fmt.Sprintf("F6:Diff +%d -%d · ", e.diffCache.added, e.diffCache.deleted),
			style: terminal.NewStyle(colorStatusGold, statusBg, terminal.CharBold),
		})
	}
	rightSegs = append(rightSegs, seg{text: encName, style: encStyle})
	rightSegs = append(rightSegs, seg{text: " · " + sizeText, style: statusStyle})
	if lang != "" {
		rightSegs = append(rightSegs, seg{text: " · " + lang, style: statusStyle})
	}
	rightSegs = append(rightSegs, seg{text: " ", style: statusStyle})

	rightW := 0
	for _, s := range rightSegs {
		rightW += stringDisplayWidth(s.text)
	}
	if rightW > e.width/2 && lang != "" {
		// Compact if terminal is narrow: drop language first while keeping any diff badge.
		var compact []seg
		if diffActive || diffAvail {
			compact = append(compact, rightSegs[0])
		}
		compact = append(compact,
			seg{text: encName, style: encStyle},
			seg{text: " · " + sizeText + " ", style: statusStyle},
		)
		rightSegs = compact
		rightW = 0
		for _, s := range rightSegs {
			rightW += stringDisplayWidth(s.text)
		}
	}

	leftText := pos
	if e.instantSearch {
		leftText = pos + "  Find: " + e.instantQuery
		if e.status != "" {
			leftText += "  " + e.status
		}
	} else if e.status != "" {
		leftText = pos + "  " + e.status
	}
	leftText += " "

	leftAvail := max(0, e.width-rightW)
	if leftAvail > 0 {
		drawEditorText(out, 0, y, truncateStringToWidth(leftText, leftAvail), leftAvail, statusStyle)
	}
	if rightW > 0 && rightW <= e.width {
		rx := e.width - rightW
		for _, s := range rightSegs {
			sw := stringDisplayWidth(s.text)
			drawEditorText(out, rx, y, s.text, sw, s.style)
			rx += sw
		}
	}
}

func (e *editorModel) titleBar(w int) string {
	return e.titleText(w)
}

func (e *editorModel) titleText(w int) string {
	name := e.path
	if e.dirty {
		name += " *"
	}
	right := ""
	if !e.encoding.IsPlainUTF8() {
		right = "[" + e.encoding.ShortName + "] "
	}
	if e.lexer != nil {
		right += e.lexer.Config().Name + " "
	}
	left := " " + truncateStringToWidth(name, max(1, w-stringDisplayWidth(right)-2))
	pad := w - stringDisplayWidth(left) - stringDisplayWidth(right)
	if pad < 0 {
		pad = 0
	}
	return truncateStringToWidth(left+strings.Repeat(" ", pad)+right, w)
}

func (e *editorModel) statusBar(w int) string {
	return e.statusText(w)
}

func (e *editorModel) statusText(w int) string {
	pos := e.statusLeftPos()
	enc := e.encoding.ShortName
	if enc == "" {
		enc = "UTF-8"
	}
	totalBytes, totalChars := e.bufferSizes()
	right := fmt.Sprintf(" %s · %sB/%sc ", enc, e.formatNumber(totalBytes), e.formatNumber(totalChars))
	if !e.hexMode && e.lexer != nil {
		if lang := e.lexer.Config().Name; lang != "" {
			right = fmt.Sprintf(" %s · %sB/%sc · %s ", enc, e.formatNumber(totalBytes), e.formatNumber(totalChars), lang)
		}
	}
	left := pos
	if e.status != "" {
		left += "  " + e.status + " "
	}
	if stringDisplayWidth(right) >= w {
		return truncateStringToWidth(right, w)
	}
	leftW := w - stringDisplayWidth(right)
	left = truncateStringToWidth(left, leftW)
	pad := leftW - stringDisplayWidth(left)
	if pad < 0 {
		pad = 0
	}
	return left + strings.Repeat(" ", pad) + right
}

func (e *editorModel) prepareView() (gutterW, textW, contentRows, curVis int) {
	contentRows = e.height - 2
	if contentRows < 0 {
		contentRows = 0
	}
	gutterW = stringDisplayWidth(e.formatNumber(len(e.lines))) + 1
	if gutterW < 4 {
		gutterW = 4
	}
	textW = e.width - gutterW - 1
	if textW < 1 {
		textW = 1
	}
	if !e.wrapMode {
		if e.cy < e.top {
			e.top = e.cy
		}
		if contentRows > 0 && e.cy >= e.top+contentRows {
			e.top = e.cy - contentRows + 1
		}
		if e.top < 0 {
			e.top = 0
		}
		curVis = visualColumnForLine(e.lines[e.cy], e.cx)
		if curVis < e.left {
			e.left = curVis
		}
		if curVis >= e.left+textW {
			e.left = curVis - textW + 1
		}
		if e.left < 0 {
			e.left = 0
		}
	} else {
		e.left = 0
		curVis = visualColumnForLine(e.lines[e.cy], e.cx)
	}
	return
}

func (e *editorModel) visualLine(y int) []editorVisualCell {
	line := e.lines[y]
	ids := e.styleIDsForLine(y)
	selStart, selEnd, hasSel := e.lineSelection(y)
	spans := splitGraphemeSpans(line)
	cells := make([]editorVisualCell, 0, len(spans))
	for _, sp := range spans {
		sid := sidDefault
		if sp.runeStart < len(ids) {
			sid = ids[sp.runeStart]
		}
		selected := hasSel && sp.runeStart >= selStart && sp.runeStart < selEnd
		matched, activeMatch := e.lineMatchRange(y, sp.runeStart)
		if sp.text == "\t" {
			spaces := editorTabWidth - len(cells)%editorTabWidth
			for n := 0; n < spaces; n++ {
				cells = append(cells, editorVisualCell{grapheme: " ", sid: sid, sel: selected, match: matched, activeMatch: activeMatch})
			}
			continue
		}
		cells = append(cells, editorVisualCell{grapheme: sp.text, sid: sid, sel: selected, match: matched, activeMatch: activeMatch})
		for n := 1; n < sp.width; n++ {
			cells = append(cells, editorVisualCell{sid: sid, sel: selected, match: matched, activeMatch: activeMatch, cont: true})
		}
	}
	return cells
}

func (e *editorModel) buildWrappedRows(textW int) ([]wrappedRowRef, [][]editorVisualCell, int, int) {
	if textW < 1 {
		textW = 1
	}
	lineCells := make([][]editorVisualCell, len(e.lines))
	rows := make([]wrappedRowRef, 0, len(e.lines))
	curRow := 0
	curCol := 0
	curVis := visualColumnForLine(e.lines[e.cy], e.cx)

	for y := range e.lines {
		cells := e.visualLine(y)
		lineCells[y] = cells
		if len(cells) == 0 {
			if y == e.cy {
				curRow = len(rows)
				curCol = 0
			}
			rows = append(rows, wrappedRowRef{lineIdx: y, subRow: 0, cellStart: 0, cellEnd: 0})
			continue
		}
		start := 0
		sub := 0
		for start < len(cells) {
			end := start + textW
			if end > len(cells) {
				end = len(cells)
			} else if end < len(cells) && cells[end].cont {
				// Avoid splitting a multi-column grapheme cluster across wrapped rows.
				for end > start+1 && cells[end].cont {
					end--
				}
			}
			if y == e.cy && curVis >= start && curVis < end {
				curRow = len(rows)
				curCol = curVis - start
			}
			rows = append(rows, wrappedRowRef{lineIdx: y, subRow: sub, cellStart: start, cellEnd: end})
			start = end
			sub++
		}
		if y == e.cy && curVis >= len(cells) {
			last := rows[len(rows)-1]
			if last.cellEnd-last.cellStart < textW {
				curRow = len(rows) - 1
				curCol = len(cells) - last.cellStart
			} else {
				curRow = len(rows)
				curCol = 0
				rows = append(rows, wrappedRowRef{lineIdx: y, subRow: sub, cellStart: len(cells), cellEnd: len(cells)})
			}
		}
	}
	return rows, lineCells, curRow, curCol
}

func (e *editorModel) renderWrappedText(out *terminal.CellBuf, gutterW, textW, contentRows int, focused bool) ui.CursorPos {
	rows, lineCells, curRow, curCol := e.buildWrappedRows(textW)
	if curRow < e.top {
		e.top = curRow
	}
	if contentRows > 0 && curRow >= e.top+contentRows {
		e.top = curRow - contentRows + 1
	}
	if e.top < 0 {
		e.top = 0
	}

	gutterBgStyle := terminal.NewStyle(colorGutterFg, colorGutterBg, 0)
	gutterCurStyle := terminal.NewStyle(colorGutterCurFg, colorGutterBg, terminal.CharBold)
	scrollStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)
	thumbStart, thumbEnd := scrollbarThumb(len(rows), contentRows, e.top)
	for row := 0; row < contentRows && row+1 < e.height-1; row++ {
		out.Fill(terminal.Rect{X: 0, Y: row + 1, W: gutterW, H: 1}, terminal.Cell{Grapheme: " ", Style: gutterBgStyle})
		vrIdx := e.top + row
		if vrIdx < len(rows) {
			vr := rows[vrIdx]
			if vr.subRow == 0 {
				lineNumber := e.formatNumber(vr.lineIdx + 1)
				lnStyle := gutterBgStyle
				if vr.lineIdx == e.cy {
					lnStyle = gutterCurStyle
				}
				drawEditorText(out, gutterW-stringDisplayWidth(lineNumber)-1, row+1, lineNumber, gutterW, lnStyle)
			}
			cells := lineCells[vr.lineIdx]
			for col := 0; col < textW; col++ {
				cellIdx := vr.cellStart + col
				cell := editorVisualCell{grapheme: " ", sid: sidDefault}
				if cellIdx < vr.cellEnd && cellIdx < len(cells) {
					cell = cells[cellIdx]
				}
				isCur := vrIdx == curRow && col == curCol
				style := editorCellStyle(cell, isCur && !focused)
				g := cell.grapheme
				if cell.cont {
					g = ""
				} else if g == "" {
					g = " "
				}
				out.Set(gutterW+col, row+1, terminal.Cell{Grapheme: g, Style: style})
			}
		}
		scroll := "│"
		if row >= thumbStart && row < thumbEnd {
			scroll = "█"
		}
		drawEditorText(out, e.width-1, row+1, scroll, 1, scrollStyle)
	}

	cursorY := curRow - e.top + 1
	cursorX := gutterW + curCol
	if focused && cursorX >= gutterW && cursorX < e.width-1 && cursorY > 0 && cursorY < e.height-1 {
		return ui.CursorPos{X: cursorX, Y: cursorY, Visible: true}
	}
	return ui.CursorPos{}
}

func (e *editorModel) drawDocumentRow(buf *terminal.CellBuf, y, lineIndex, textW, curVis int) {
	cells := e.visualLine(lineIndex)
	for col := 0; col < textW; col++ {
		index := e.left + col
		cell := editorVisualCell{grapheme: " ", sid: sidDefault}
		if index >= 0 && index < len(cells) {
			cell = cells[index]
		}
		isCur := lineIndex == e.cy && index == curVis
		style := editorCellStyle(cell, false)
		_ = isCur
		g := cell.grapheme
		if cell.cont {
			g = ""
		} else if g == "" {
			g = " "
		}
		buf.Set(e.width-textW-1+col, y, terminal.Cell{Grapheme: g, Style: style})
	}
}

func editorCellStyle(cell editorVisualCell, cursor bool) terminal.Style {
	sid := cell.sid
	if sid < 0 || sid >= len(editorForeground) {
		sid = sidDefault
	}
	fg := editorForeground[sid]
	bg := diffLineBg(cell.diffKind, cell.diffIntra)
	attrs := terminal.CharAttributes(0)
	if sid == sidComment {
		attrs |= terminal.CharItalic
	}
	if cell.match {
		fg = colorMatchFg
		bg = colorMatchBg
	}
	if cell.activeMatch {
		fg = colorMatchFg
		bg = colorActiveMatBg
		attrs |= terminal.CharBold
	}
	if cell.sel {
		fg = editorSelFg
		bg = editorSelBg
	}
	if cursor {
		fg = colorTitleFg
		bg = colorTitleBg
	}
	return terminal.NewStyle(fg, bg, attrs)
}

func drawEditorText(buf *terminal.CellBuf, x, y int, text string, maxWidth int, style terminal.Style) {
	if y < 0 || y >= buf.Height || maxWidth <= 0 {
		return
	}
	if x < 0 {
		maxWidth += x
		x = 0
	}
	column := 0
	for _, sp := range splitGraphemeSpans(text) {
		width := sp.width
		if width < 1 {
			continue
		}
		if column+width > maxWidth || x+column >= buf.Width {
			break
		}
		buf.Set(x+column, y, terminal.Cell{Grapheme: sp.text, Style: style})
		for continuation := 1; continuation < width; continuation++ {
			if x+column+continuation < buf.Width {
				buf.Set(x+column+continuation, y, terminal.Cell{Style: style})
			}
		}
		column += width
	}
}

// scrollbarThumb returns [start,end) rows of the scrollbar thumb.
func scrollbarThumb(total, visible, top int) (int, int) {
	if total <= visible || total == 0 {
		return 0, visible
	}
	size := visible * visible / total
	if size < 1 {
		size = 1
	}
	maxTop := total - visible
	start := 0
	if maxTop > 0 {
		start = top * (visible - size) / maxTop
	}
	end := start + size
	if end > visible {
		end = visible
		start = end - size
	}
	if start < 0 {
		start = 0
	}
	return start, end
}
