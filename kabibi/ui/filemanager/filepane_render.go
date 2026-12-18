package filemanager

import (
	"fmt"
	"path/filepath"
	"strings"
	"unicode"

	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"golang.org/x/text/message"
	"golang.org/x/text/number"
)

// Color constants matching classic Norton / Far Manager blue panels.
const (
	colorBlue        terminal.Color = 0x0000A8
	colorYellow      terminal.Color = 0xFFD700
	colorWhite       terminal.Color = 0xE5E5E5
	colorGray        terminal.Color = 0xB0B0B0
	colorDarkGray    terminal.Color = 0x3A3A3A
	colorNavy        terminal.Color = 0x000080
	colorCyan        terminal.Color = 0x00D9FF
	colorBrightCyan  terminal.Color = 0x55FFFF
	colorGreen       terminal.Color = 0x00FF87
	colorFadedMeta   terminal.Color = 0x5664A8
	colorMutedYellow terminal.Color = 0xB89B00
	colorMutedGreen  terminal.Color = 0x2E7D5B
	colorMutedNavy   terminal.Color = 0x4A5580
)

const (
	glyphExec   rune = '▸' // U+25B8 BLACK RIGHT-POINTING SMALL TRIANGLE
	glyphMarked rune = '✓' // U+2713 CHECK MARK

	baseDesiredColWidth = 18
	maxDesiredColWidth  = 32 // 1.8 * baseDesiredColWidth (32.4 floored)
)

type paneGrid struct {
	numCols     int
	itemsPerCol int
	colWidth    int
}

func entryIndicators(item fileItem) []rune {
	if item.name == ".." {
		return nil
	}
	var indicators []rune
	if item.isExec && !item.isDir {
		indicators = append(indicators, glyphExec)
	}
	if item.selected {
		indicators = append(indicators, ' ', glyphMarked)
	}
	return indicators
}

func desiredColWidthForItems(items []fileItem) int {
	desired := baseDesiredColWidth
	for _, item := range items {
		needed := runewidth.StringWidth(item.name) + 1
		for _, rn := range entryIndicators(item) {
			needed += runewidth.RuneWidth(rn)
		}
		if needed > desired {
			desired = needed
			if desired >= maxDesiredColWidth {
				return maxDesiredColWidth
			}
		}
	}
	return desired
}

func paneGridMetrics(width, height int, items []fileItem) paneGrid {
	desiredColWidth := desiredColWidthForItems(items)
	numCols := (width - 2) / desiredColWidth
	if numCols < 1 {
		numCols = 1
	}
	itemsPerCol := 10
	if height > 0 {
		itemsPerCol = height - 4
		if itemsPerCol < 1 {
			itemsPerCol = 1
		}
	}
	innerW := width - 2
	colWidth := 1
	if innerW > 0 {
		colWidth = innerW / numCols
		if colWidth < 1 {
			colWidth = 1
		}
	}
	return paneGrid{
		numCols:     numCols,
		itemsPerCol: itemsPerCol,
		colWidth:    colWidth,
	}
}

func clampFirstVisibleCol(firstVisibleCol, itemCount, numCols, itemsPerCol int) int {
	if itemsPerCol < 1 {
		itemsPerCol = 1
	}
	totalCols := (itemCount + itemsPerCol - 1) / itemsPerCol
	maxFirstCol := totalCols - numCols
	if maxFirstCol < 0 {
		maxFirstCol = 0
	}
	if firstVisibleCol < 0 {
		return 0
	}
	if firstVisibleCol > maxFirstCol {
		return maxFirstCol
	}
	return firstVisibleCol
}

func ensureSelectedColVisible(firstVisibleCol, selectedIdx, itemCount, numCols, itemsPerCol int) int {
	if itemsPerCol < 1 {
		itemsPerCol = 1
	}
	selectedCol := selectedIdx / itemsPerCol
	firstVisibleCol = clampFirstVisibleCol(firstVisibleCol, itemCount, numCols, itemsPerCol)
	if selectedCol < firstVisibleCol {
		firstVisibleCol = selectedCol
	} else if selectedCol >= firstVisibleCol+numCols {
		firstVisibleCol = selectedCol - numCols + 1
	}
	return clampFirstVisibleCol(firstVisibleCol, itemCount, numCols, itemsPerCol)
}

func paneVisibleIndexRange(firstVisibleCol, width, height int, items []fileItem) (int, int) {
	grid := paneGridMetrics(width, height, items)
	start := firstVisibleCol * grid.itemsPerCol
	if start < 0 {
		start = 0
	}
	end := start + grid.numCols*grid.itemsPerCol
	if end > len(items) {
		end = len(items)
	}
	return start, end
}

type paneRenderState struct {
	Title           string
	Dir             string
	Width           int
	Height          int
	Focused         bool
	Items           []fileItem
	SelectedIdx     int
	FirstVisibleCol int
	LastMeta        retainedMeta
	LastTotal       uint64
	HasLastTotal    bool
	StatsDone       bool
	Searching       bool
	SearchText      []rune
	SearchPos       int
	SearchMatch     bool
	NumberPrinter   *message.Printer
}

func makeCell(r rune, fg, bg terminal.Color, bold bool) Cell {
	var attrs terminal.CharAttributes
	if bold {
		attrs |= terminal.CharBold
	}
	return Cell{
		Grapheme: string(r),
		Style:    terminal.NewStyle(fg, bg, attrs),
	}
}

func truncateStringToWidth(s string, maxWidth int) string {
	displayWidth := runewidth.StringWidth(s)
	if displayWidth <= maxWidth {
		return s
	}
	effectiveWidth := maxWidth - 1
	if effectiveWidth <= 0 {
		return ""
	}
	width := 0
	var b strings.Builder
	for _, r := range s {
		w := runewidth.RuneWidth(r)
		if width+w > effectiveWidth {
			break
		}
		b.WriteRune(r)
		width += w
	}
	return strings.TrimRight(b.String(), " ")
}

func formatNumberWithPrinter(printer *message.Printer, value any) string {
	if printer == nil {
		printer = numberPrinterFromEnv()
	}
	return printer.Sprintf("%v", number.Decimal(value))
}

func fileItemsTotals(items []fileItem) (int, uint64) {
	count := 0
	var total uint64
	for _, item := range items {
		if item.name == ".." || item.isDir {
			continue
		}
		count++
		if item.size > 0 {
			total += uint64(item.size)
		}
	}
	return count, total
}

func selectedFileItemsTotals(items []fileItem) (int, uint64) {
	count := 0
	var total uint64
	for _, item := range items {
		if item.name == ".." || item.isDir || !item.selected {
			continue
		}
		count++
		if item.size > 0 {
			total += uint64(item.size)
		}
	}
	return count, total
}

func renderFilePane(s paneRenderState) CellBuf {
	buf := NewCellBuf(s.Width, s.Height)
	if s.Width <= 0 || s.Height <= 0 {
		return buf
	}

	renderPaneFrame(&buf, s.Width, s.Height, s.Title, s.Focused)

	innerW := s.Width - 2
	innerH := s.Height - 2
	if innerW <= 0 || innerH <= 0 {
		return buf
	}

	grid := paneGridMetrics(s.Width, s.Height, s.Items)
	selectedIdx := s.SelectedIdx
	if selectedIdx < 0 {
		selectedIdx = 0
	}
	firstVisibleCol := ensureSelectedColVisible(
		s.FirstVisibleCol,
		selectedIdx,
		len(s.Items),
		grid.numCols,
		grid.itemsPerCol,
	)

	if grid.itemsPerCol > 0 {
		startIdx := firstVisibleCol * grid.itemsPerCol
		for c := 0; c < grid.numCols; c++ {
			for r := 0; r < grid.itemsPerCol; r++ {
				idx := startIdx + c*grid.itemsPerCol + r
				if idx >= len(s.Items) {
					continue
				}
				renderPaneEntry(
					&buf,
					1+c*grid.colWidth,
					1+r,
					grid.colWidth,
					s.Width-1,
					s.Items[idx],
					idx == selectedIdx && s.Focused,
				)
			}
		}
	}

	if innerH >= 2 {
		renderPaneSelectedDetails(&buf, s)
	}
	if s.Searching {
		renderPaneSearch(&buf, s.Width, s.Height, s.SearchText, s.SearchPos, s.SearchMatch)
	} else {
		renderPaneTotal(&buf, s.Width, s.Height, s.Items, s.StatsDone, s.HasLastTotal, s.LastTotal, s.NumberPrinter)
	}
	return buf
}

func renderPaneFrame(buf *CellBuf, width, height int, title string, focused bool) {
	bg := colorBlue
	buf.Fill(Rect{X: 0, Y: 0, W: width, H: height}, makeCell(' ', colorWhite, bg, false))

	if width >= 2 && height >= 2 {
		for x := 1; x < width-1; x++ {
			buf.Set(x, 0, makeCell('─', colorGray, bg, false))
			buf.Set(x, height-1, makeCell('─', colorGray, bg, false))
		}
		for y := 1; y < height-1; y++ {
			buf.Set(0, y, makeCell('│', colorGray, bg, false))
			buf.Set(width-1, y, makeCell('│', colorGray, bg, false))
		}
		buf.Set(0, 0, makeCell('┌', colorGray, bg, false))
		buf.Set(width-1, 0, makeCell('┐', colorGray, bg, false))
		buf.Set(0, height-1, makeCell('└', colorGray, bg, false))
		buf.Set(width-1, height-1, makeCell('┘', colorGray, bg, false))
	}

	title = strings.TrimSpace(title)
	if title == "" {
		title = "."
	}
	if runewidth.StringWidth(title) > width-2 {
		title = truncateStringToWidth(title, width-2)
	}
	if width > 2 {
		label := " " + title + " "
		if runewidth.StringWidth(label) > width-2 {
			label = " " + truncateStringToWidth(title, width-4) + " "
		}
		start := 1 + (width-2-runewidth.StringWidth(label))/2
		titleBG := colorBlue
		titleFG := colorGray
		if focused {
			titleBG = colorYellow
			titleFG = colorDarkGray
		}
		colOff := 0
		for _, rn := range label {
			if start+colOff >= width-1 {
				break
			}
			buf.Set(start+colOff, 0, makeCell(rn, titleFG, titleBG, true))
			colOff += runewidth.RuneWidth(rn)
		}
	}
}

func renderPaneEntry(buf *CellBuf, x, y, colWidth, maxX int, item fileItem, isSelected bool) {
	name := item.name
	indicators := entryIndicators(item)

	indWidth := 0
	for _, rn := range indicators {
		indWidth += runewidth.RuneWidth(rn)
	}
	maxNameWidth := colWidth - 1 - indWidth
	if runewidth.StringWidth(name) > maxNameWidth {
		if colWidth >= 4 {
			if maxNameWidth >= 1 {
				name = truncateStringToWidth(name, maxNameWidth) + "…"
			} else {
				name = ""
			}
		} else if colWidth >= 1 {
			if maxNameWidth >= 1 {
				name = truncateStringToWidth(name, maxNameWidth+1)
			} else {
				name = ""
			}
		}
	}

	colOff := 0
	for _, rn := range name {
		if x+colOff >= maxX {
			break
		}
		buf.Set(x+colOff, y, paneCell(rn, item, isSelected, item.selected))
		colOff += runewidth.RuneWidth(rn)
	}
	for _, rn := range indicators {
		if x+colOff >= maxX {
			break
		}
		if rn == ' ' {
			buf.Set(x+colOff, y, paneCell(' ', item, isSelected, item.selected))
		} else {
			buf.Set(x+colOff, y, paneIndicatorCell(rn, isSelected))
		}
		colOff += runewidth.RuneWidth(rn)
	}
	for colOff < colWidth && x+colOff < maxX {
		buf.Set(x+colOff, y, paneCell(' ', item, isSelected, item.selected))
		colOff++
	}
}

func renderPaneSelectedDetails(buf *CellBuf, s paneRenderState) {
	separatorY := s.Height - 3
	detailY := s.Height - 2
	for x := 1; x < s.Width-1; x++ {
		buf.Set(x, separatorY, makeCell('─', colorGray, colorBlue, false))
		buf.Set(x, detailY, makeCell(' ', colorWhite, colorBlue, false))
	}
	if s.Width > 1 {
		buf.Set(0, separatorY, makeCell('├', colorGray, colorBlue, false))
		buf.Set(s.Width-1, separatorY, makeCell('┤', colorGray, colorBlue, false))
	}
	renderPaneSelectedTotals(buf, s.Width, separatorY, s.Items, s.StatsDone, s.HasLastTotal, s.LastTotal, s.NumberPrinter)
	if s.SelectedIdx < 0 || s.SelectedIdx >= len(s.Items) {
		return
	}
	item := s.Items[s.SelectedIdx]

	displayName := item.name
	if item.name == ".." && s.Dir != "" {
		displayName = strings.TrimSpace(dirTitleName(filepath.Dir(s.Dir)))
	}

	faded := !item.metaLoaded
	metaValid := item.metaLoaded
	displayMode := item.mode
	displaySize := item.size
	displayExec := item.isExec
	if !item.metaLoaded && s.LastMeta.valid {
		metaValid = true
		displayMode = s.LastMeta.mode
		displaySize = s.LastMeta.size
		displayExec = s.LastMeta.isExec
	}

	flags := make([]string, 0, 4)
	if metaValid && displayMode.Perm()&0o222 == 0 {
		flags = append(flags, "R")
	}
	if item.name != ".." && strings.HasPrefix(item.name, ".") {
		flags = append(flags, "H")
	}
	if metaValid && displayExec && !item.isDir {
		flags = append(flags, "X")
	}
	suffix := ""
	if len(flags) > 0 {
		suffix = fmt.Sprintf("[%s]", strings.Join(flags, ","))
	}
	if metaValid {
		if suffix != "" {
			suffix += " "
		}
		suffix += displayMode.Perm().String()
	}
	sizeStart := -1
	if !item.isDir && metaValid {
		if suffix != "" {
			sizeStart = runewidth.StringWidth(suffix) + 1
			suffix += " "
		} else {
			sizeStart = 0
		}
		suffix += formatNumberWithPrinter(s.NumberPrinter, displaySize) + "b"
	}
	availableWidth := s.Width - 2
	if suffixWidth := runewidth.StringWidth(suffix); suffixWidth > availableWidth {
		suffix = truncateStringToWidth(suffix, availableWidth)
	}
	suffixWidth := runewidth.StringWidth(suffix)
	suffixX := s.Width - 1 - suffixWidth
	nameWidth := suffixX - 2
	if nameWidth < 0 {
		nameWidth = 0
	}
	name := truncateStringToWidth(displayName, nameWidth)
	col := 1
	for _, rn := range name {
		if col >= s.Width-1 {
			break
		}
		buf.Set(col, detailY, makeCell(rn, colorWhite, colorBlue, false))
		col += runewidth.RuneWidth(rn)
	}
	col = suffixX
	suffixOffset := 0
	for _, rn := range suffix {
		if col >= s.Width-1 {
			break
		}
		fg := colorGray
		if faded {
			fg = colorFadedMeta
		} else if sizeStart >= 0 && suffixOffset >= sizeStart && unicode.IsDigit(rn) {
			fg = colorBrightCyan
		}
		buf.Set(col, detailY, makeCell(rn, fg, colorBlue, false))
		runeWidth := runewidth.RuneWidth(rn)
		col += runeWidth
		suffixOffset += runeWidth
	}
}

func renderPaneSelectedTotals(buf *CellBuf, width, y int, items []fileItem, statsDone, hasLastTotal bool, lastTotal uint64, printer *message.Printer) {
	selCount, selTotal := selectedFileItemsTotals(items)
	if selCount == 0 || width < 6 {
		return
	}
	totalCount, totalSize := fileItemsTotals(items)
	displayTotal := totalSize
	if !statsDone && hasLastTotal {
		displayTotal = lastTotal
	}
	totalCountStr := formatNumberWithPrinter(printer, int64(totalCount))
	totalSizeStr := formatNumberWithPrinter(printer, displayTotal) + "b"
	tcW := runewidth.StringWidth(totalCountStr)
	tsW := runewidth.StringWidth(totalSizeStr)

	selCountStr := formatNumberWithPrinter(printer, int64(selCount))
	selSizeStr := formatNumberWithPrinter(printer, selTotal) + "b"
	scW := runewidth.StringWidth(selCountStr)
	ssW := runewidth.StringWidth(selSizeStr)

	selCountEnd := 5 + tcW
	selCountStart := selCountEnd - scW
	selSizeEnd := 8 + tcW + tsW
	selSizeStart := selSizeEnd - ssW

	setIfInside := func(col int, rn rune, fg terminal.Color) {
		if col >= 1 && col < width-1 {
			buf.Set(col, y, makeCell(rn, fg, colorBlue, false))
		}
	}

	setIfInside(selCountStart-3, glyphMarked, colorYellow)
	setIfInside(selCountStart-2, '─', colorGray)
	setIfInside(selCountStart-1, '[', colorGray)
	col := selCountStart
	for _, rn := range selCountStr {
		fg := colorGray
		if unicode.IsDigit(rn) {
			fg = colorYellow
		}
		setIfInside(col, rn, fg)
		col += runewidth.RuneWidth(rn)
	}
	setIfInside(selCountEnd, ']', colorGray)

	col = selSizeStart
	for _, rn := range selSizeStr {
		fg := colorGray
		if unicode.IsDigit(rn) {
			fg = colorYellow
		}
		setIfInside(col, rn, fg)
		col += runewidth.RuneWidth(rn)
	}
}

func renderPaneTotal(buf *CellBuf, width, height int, items []fileItem, statsDone, hasLastTotal bool, lastTotal uint64, printer *message.Printer) {
	count, total := fileItemsTotals(items)
	displayTotal := total
	fadedTotal := !statsDone
	if fadedTotal && hasLastTotal {
		displayTotal = lastTotal
	}
	prefix := fmt.Sprintf("[%s]──", formatNumberWithPrinter(printer, int64(count)))
	totalPart := fmt.Sprintf("%sb", formatNumberWithPrinter(printer, displayTotal))
	y := height - 1
	col := 4
	for _, rn := range prefix {
		if col >= width-1 {
			break
		}
		fg := colorGray
		if unicode.IsDigit(rn) {
			fg = colorBrightCyan
		}
		buf.Set(col, y, makeCell(rn, fg, colorBlue, false))
		col += runewidth.RuneWidth(rn)
	}
	for _, rn := range totalPart {
		if col >= width-1 {
			break
		}
		fg := colorGray
		if fadedTotal {
			fg = colorFadedMeta
		} else if unicode.IsDigit(rn) {
			fg = colorBrightCyan
		}
		buf.Set(col, y, makeCell(rn, fg, colorBlue, false))
		col += runewidth.RuneWidth(rn)
	}
}

func renderPaneSearch(buf *CellBuf, width, height int, searchText []rune, searchPos int, searchMatch bool) {
	if width < 4 || height < 2 {
		return
	}
	var display strings.Builder
	for i, rn := range searchText {
		if i == searchPos {
			display.WriteRune('|')
		}
		display.WriteRune(rn)
	}
	if searchPos == len(searchText) {
		display.WriteRune('|')
	}
	content := display.String()
	available := width - 4
	if runewidth.StringWidth(content) > available {
		content = truncateStringToWidth(content, available)
	}
	color := colorCyan
	if searchMatch {
		color = colorYellow
	}
	fieldW := runewidth.StringWidth(content) + 2
	startX := width - 1 - fieldW
	y := height - 1
	buf.Set(startX, y, makeCell('[', color, colorNavy, true))
	col := startX + 1
	for _, rn := range content {
		if col >= width-2 {
			break
		}
		buf.Set(col, y, makeCell(rn, color, colorNavy, true))
		col += runewidth.RuneWidth(rn)
	}
	buf.Set(width-2, y, makeCell(']', color, colorNavy, true))
}

func paneCell(rn rune, item fileItem, isSelected, marked bool) Cell {
	bg := colorBlue
	if isSelected {
		if marked {
			return makeCell(rn, colorNavy, colorYellow, true)
		}
		if item.isDir {
			return makeCell(rn, colorDarkGray, colorYellow, false)
		}
		return makeCell(rn, colorNavy, colorYellow, false)
	}
	if marked {
		return makeCell(rn, colorYellow, bg, true)
	}
	if item.isDir {
		return makeCell(rn, colorWhite, bg, false)
	}
	if item.isExec {
		return makeCell(rn, colorGreen, bg, false)
	}
	return makeCell(rn, colorCyan, bg, false)
}

func paneIndicatorCell(rn rune, isSelected bool) Cell {
	if isSelected {
		return makeCell(rn, colorMutedNavy, colorYellow, false)
	}
	if rn == glyphMarked {
		return makeCell(rn, colorMutedYellow, colorBlue, false)
	}
	return makeCell(rn, colorMutedGreen, colorBlue, false)
}
