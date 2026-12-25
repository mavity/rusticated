package filemanager

import (
	"fmt"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"golang.org/x/text/language"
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
	colorFadedYellow terminal.Color = 0x7A6612
	colorMutedGreen  terminal.Color = 0x2E7D5B
	colorFadedGreen  terminal.Color = 0x1F5640
	colorMutedRed    terminal.Color = 0xA85858
	colorFadedRed    terminal.Color = 0x6E3939
	colorMutedNavy   terminal.Color = 0x4A5580
	colorGhostNavy   terminal.Color = 0x2F3B6E
)

const (
	glyphExec     rune = '▸' // U+25B8 BLACK RIGHT-POINTING SMALL TRIANGLE
	glyphMarked   rune = '✓' // U+2713 CHECK MARK
	glyphAdded    rune = '✚' // U+271A HEAVY GREEK CROSS
	glyphModified rune = '◈' // U+25C8 WHITE DIAMOND CONTAINING BLACK SMALL DIAMOND
	glyphRenamed  rune = '⇄' // U+21C4 RIGHTWARDS ARROW OVER LEFTWARDS ARROW
	glyphDeleted  rune = '✕' // U+2715 MULTIPLICATION X (medium diagonal cross, non-emoji)

	baseDesiredColWidth = 18
	maxDesiredColWidth  = 32 // 1.8 * baseDesiredColWidth (32.4 floored)
)

type paneGrid struct {
	numCols     int
	itemsPerCol int
	colWidth    int
}

func isGitBadgePlaceholder(badge string) bool {
	return strings.Contains(badge, fmt.Sprintf("%c  ", glyphAdded)) &&
		strings.Contains(badge, fmt.Sprintf("%c  ", glyphModified)) &&
		strings.Contains(badge, fmt.Sprintf("%c  ", glyphDeleted))
}

func formatGitBadgePlaceholder(branch string) string {
	var parts []string
	if branch != "" {
		parts = append(parts, branch)
	}
	parts = append(parts,
		fmt.Sprintf("  %c  ", glyphAdded),
		fmt.Sprintf("%c  ", glyphModified),
		fmt.Sprintf("%c  ", glyphDeleted),
	)
	return strings.Join(parts, " ")
}

func formatGitBadge(info gitcore.RepoBadgeInfo) string {
	var parts []string
	if info.Branch != "" {
		parts = append(parts, info.Branch)
	}
	if info.Added > 0 {
		parts = append(parts, fmt.Sprintf("%c%d", glyphAdded, info.Added))
	}
	if info.Modified > 0 {
		parts = append(parts, fmt.Sprintf("%c%d", glyphModified, info.Modified))
	}
	if info.Deleted > 0 {
		parts = append(parts, fmt.Sprintf("%c%d", glyphDeleted, info.Deleted))
	}
	return strings.Join(parts, " ")
}

func entryIndicators(item fileItem) []rune {
	if item.name == ".." {
		return nil
	}
	var indicators []rune
	if item.isExec && !item.isDir {
		indicators = append(indicators, glyphExec)
	}
	switch item.gitChange {
	case 'A':
		indicators = append(indicators, ' ', glyphAdded)
	case 'M':
		indicators = append(indicators, ' ', glyphModified)
	case 'R':
		indicators = append(indicators, ' ', glyphRenamed)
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
	Title                  string
	TitlePrefix            string // optional unhighlighted prefix rendered before Title (e.g. snapshot timestamp)
	Dir                    string
	SnapshotBanner         string // commit message rendered across 1..2 rows below the top frame
	SnapshotMetaLine       string // optional compact author/timestamp/refs line below SnapshotBanner
	SnapshotHeaderSelected bool   // true when the snapshot commit header is selected instead of a file entry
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
	LocaleTag       language.Tag
	Now             time.Time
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
		printer = numberPrinterFromSystem()
	}
	return printer.Sprintf("%v", number.Decimal(value))
}

func fileItemsTotals(items []fileItem) (int, uint64) {
	count := 0
	var total uint64
	for _, item := range items {
		if item.name == ".." {
			continue
		}
		count++
		if !item.isDir && item.size > 0 {
			total += uint64(item.size)
		}
	}
	return count, total
}

func hasFiles(items []fileItem) bool {
	for _, item := range items {
		if item.name != ".." && !item.isDir {
			return true
		}
	}
	return false
}

func hasSelectedFiles(items []fileItem) bool {
	for _, item := range items {
		if item.name != ".." && !item.isDir && item.selected {
			return true
		}
	}
	return false
}

func fileTimeLayoutForTag(tag language.Tag) string {
	if tag == language.Und {
		return "2006-01-02 15:04:05"
	}
	base, _ := tag.Base()
	region, _ := tag.Region()
	switch base.String() {
	case "ja", "zh", "ko", "sv", "lt", "hu", "ca", "eo":
		return "2006-01-02 15:04:05"
	case "de", "ru", "pl", "cs", "sk", "fi", "no", "nb", "nn", "da", "ro", "tr", "uk", "bg", "hr", "sl", "sr", "et", "lv":
		return "02.01.2006 15:04:05"
	case "en":
		if region.String() == "US" {
			return "01/02/2006 15:04:05"
		}
		if region.String() == "CA" || region.String() == "ZA" {
			return "2006-01-02 15:04:05"
		}
		return "02/01/2006 15:04:05"
	default:
		return "02/01/2006 15:04:05"
	}
}

func formatFileTime(t time.Time, tag language.Tag) string {
	if t.IsZero() {
		return ""
	}
	if tag == language.Und {
		tag = systemLocaleTag()
	}
	return t.Local().Format(fileTimeLayoutForTag(tag))
}

type styledSpan struct {
	text      string
	highlight bool
}

func fileTimeHighlightFlags(t, now time.Time) (hlYear, hlMonth, hlDay, hlHour, hlMin, hlSec bool) {
	t = t.Local()
	now = now.Local()

	sameYear := t.Year() == now.Year()
	sameMonth := sameYear && t.Month() == now.Month()
	sameDay := sameMonth && t.Day() == now.Day()

	if !sameDay {
		hlDay = true
		if !sameMonth {
			hlMonth = true
		}
		if !sameYear {
			hlYear = true
		}
	}

	diff := now.Sub(t)
	if diff < 0 {
		diff = -diff
	}
	if diff <= 25*time.Hour {
		sameHour := sameDay && t.Hour() == now.Hour()
		if !sameHour {
			hlHour = true
			hlMin = true
		} else if diff < 4*time.Minute {
			hlMin = true
			hlSec = true
		} else {
			hlMin = true
		}
	}
	return hlYear, hlMonth, hlDay, hlHour, hlMin, hlSec
}

func styledFileTimeSpans(t, now time.Time, tag language.Tag) []styledSpan {
	if t.IsZero() {
		return nil
	}
	if tag == language.Und {
		tag = systemLocaleTag()
	}
	t = t.Local()
	hlY, hlMo, hlD, hlH, hlMi, hlS := fileTimeHighlightFlags(t, now)
	ys := styledSpan{text: t.Format("2006"), highlight: hlY}
	mos := styledSpan{text: t.Format("01"), highlight: hlMo}
	ds := styledSpan{text: t.Format("02"), highlight: hlD}
	hs := styledSpan{text: t.Format("15"), highlight: hlH}
	mis := styledSpan{text: t.Format("04"), highlight: hlMi}
	ss := styledSpan{text: t.Format("05"), highlight: hlS}

	var dateSpans []styledSpan
	switch fileTimeLayoutForTag(tag) {
	case "2006-01-02 15:04:05":
		dateSpans = []styledSpan{ys, {text: "-"}, mos, {text: "-"}, ds}
	case "02.01.2006 15:04:05":
		dateSpans = []styledSpan{ds, {text: "."}, mos, {text: "."}, ys}
	case "01/02/2006 15:04:05":
		dateSpans = []styledSpan{mos, {text: "/"}, ds, {text: "/"}, ys}
	default:
		dateSpans = []styledSpan{ds, {text: "/"}, mos, {text: "/"}, ys}
	}
	return append(dateSpans, styledSpan{text: " "}, hs, styledSpan{text: ":"}, mis, styledSpan{text: ":"}, ss)
}

func selectedFileItemsTotals(items []fileItem) (int, uint64) {
	count := 0
	var total uint64
	for _, item := range items {
		if item.name == ".." || !item.selected {
			continue
		}
		count++
		if !item.isDir && item.size > 0 {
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

	renderPaneFrameWithPrefix(&buf, s.Width, s.Height, s.TitlePrefix, s.Title, s.Focused)

	innerW := s.Width - 2
	innerH := s.Height - 2
	if innerW <= 0 || innerH <= 0 {
		return buf
	}

	contentY := 1
	listHeight := s.Height
	if s.SnapshotBanner != "" && innerH >= 3 {
		maxMsgRows := 2
		if s.SnapshotMetaLine == "" {
			maxMsgRows = 3
		}
		if innerH-3 < maxMsgRows {
			maxMsgRows = max(1, innerH-3)
		}
		bannerLines := wrapSnapshotMessage(s.SnapshotBanner, innerW-1, maxMsgRows)
		headerSel := s.SnapshotHeaderSelected && s.Focused
		hdrBG := colorNavy
		hdrFG := colorWhite
		metaFG := colorGray
		if headerSel {
			hdrBG = colorYellow
			hdrFG = colorNavy
			metaFG = colorDarkGray
		}
		for i, line := range bannerLines {
			rowY := 1 + i
			for x := 1; x < s.Width-1; x++ {
				buf.Set(x, rowY, makeCell(' ', hdrFG, hdrBG, false))
			}
			drawClippedText(&buf, 2, rowY, innerW-1, line, hdrFG, hdrBG, i == 0)
		}
		headerRows := len(bannerLines)
		if s.SnapshotMetaLine != "" && 1+headerRows < s.Height-2 {
			rowY := 1 + headerRows
			for x := 1; x < s.Width-1; x++ {
				buf.Set(x, rowY, makeCell(' ', metaFG, hdrBG, false))
			}
			metaText := s.SnapshotMetaLine
			if headerSel {
				metaText += "  [Enter/F4: edit]"
			}
			drawClippedText(&buf, 2, rowY, innerW-1, metaText, metaFG, hdrBG, false)
			headerRows++
		}
		contentY = 1 + headerRows
		listHeight = s.Height - headerRows
	}

	grid := paneGridMetrics(s.Width, listHeight, s.Items)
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
					contentY+r,
					grid.colWidth,
					s.Width-1,
					s.Items[idx],
					idx == selectedIdx && s.Focused && !s.SnapshotHeaderSelected,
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
	renderPaneFrameWithPrefix(buf, width, height, "", title, focused)
}

func renderPaneFrameWithPrefix(buf *CellBuf, width, height int, prefix, title string, focused bool) {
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
	prefix = strings.TrimSpace(prefix)
	if width <= 2 {
		return
	}

	if prefix == "" {
		if runewidth.StringWidth(title) > width-2 {
			title = truncateStringToWidth(title, width-2)
		}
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
		return
	}

	// Prefix + title layout: timestamp stays unhighlighted on blue even when focused;
	// highlight covers only the <hash>/.../<subdir> title portion.
	prefixSeg := " " + prefix + " "
	titleSeg := " " + title + " "
	prefixW := runewidth.StringWidth(prefixSeg)
	maxTitleW := width - 2 - prefixW
	if maxTitleW < 4 {
		if maxTitleW < 0 {
			prefixSeg = ""
			prefixW = 0
			maxTitleW = width - 2
		}
		if runewidth.StringWidth(titleSeg) > maxTitleW {
			titleSeg = " " + truncateStringToWidth(title, max(1, maxTitleW-2)) + " "
		}
	} else if runewidth.StringWidth(titleSeg) > maxTitleW {
		titleSeg = " " + truncateStringToWidth(title, max(1, maxTitleW-2)) + " "
	}
	totalW := prefixW + runewidth.StringWidth(titleSeg)
	start := 1 + (width-2-totalW)/2
	colOff := 0
	for _, rn := range prefixSeg {
		if start+colOff >= width-1 {
			break
		}
		buf.Set(start+colOff, 0, makeCell(rn, colorGray, bg, false))
		colOff += runewidth.RuneWidth(rn)
	}
	titleBG := colorBlue
	titleFG := colorGray
	if focused {
		titleBG = colorYellow
		titleFG = colorDarkGray
	}
	for _, rn := range titleSeg {
		if start+colOff >= width-1 {
			break
		}
		buf.Set(start+colOff, 0, makeCell(rn, titleFG, titleBG, true))
		colOff += runewidth.RuneWidth(rn)
	}
}

func wrapSnapshotMessage(msg string, maxW, maxRows int) []string {
	if maxW <= 0 || maxRows <= 0 {
		return nil
	}
	var out []string
	truncated := false
	rawLines := strings.Split(strings.ReplaceAll(msg, "\r\n", "\n"), "\n")
	for li, raw := range rawLines {
		raw = strings.TrimSpace(raw)
		if raw == "" && len(out) == 0 {
			continue
		}
		if raw == "" {
			if len(out) < maxRows {
				out = append(out, "")
				continue
			}
			truncated = true
			break
		}
		rem := raw
		for rem != "" {
			if len(out) >= maxRows {
				truncated = true
				break
			}
			if runewidth.StringWidth(rem) <= maxW {
				out = append(out, rem)
				rem = ""
				break
			}
			// Prefer breaking on the last space within maxW.
			cut := 0
			lastSpace := -1
			w := 0
			for i, rn := range rem {
				rw := runewidth.RuneWidth(rn)
				if w+rw > maxW {
					break
				}
				w += rw
				cut = i + len(string(rn))
				if rn == ' ' {
					lastSpace = i
				}
			}
			if lastSpace > 0 {
				out = append(out, strings.TrimRight(rem[:lastSpace], " "))
				rem = strings.TrimLeft(rem[lastSpace+1:], " ")
			} else if cut > 0 {
				out = append(out, rem[:cut])
				rem = rem[cut:]
			} else {
				break
			}
		}
		if truncated {
			break
		}
		if li < len(rawLines)-1 && len(out) >= maxRows {
			// Check if any non-empty lines remain.
			for j := li + 1; j < len(rawLines); j++ {
				if strings.TrimSpace(rawLines[j]) != "" {
					truncated = true
					break
				}
			}
			break
		}
	}
	if len(out) == 0 {
		out = []string{"(empty commit message)"}
	}
	if truncated && len(out) > 0 {
		last := out[len(out)-1]
		if runewidth.StringWidth(last)+1 > maxW {
			last = truncateStringToWidth(last, max(0, maxW-1))
		}
		out[len(out)-1] = last + "…"
	}
	return out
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
	if item.gitBadge != "" && item.name == ".git" {
		rem := colWidth - colOff - indWidth - 2
		if rem > 0 {
			badge := " " + item.gitBadge
			if runewidth.StringWidth(badge) > rem+1 {
				badge = " " + truncateStringToWidth(item.gitBadge, rem)
			}
			badgeFG := colorDimDir
			badgeBG := colorBlue
			if isSelected {
				badgeFG = colorDarkGray
				badgeBG = colorYellow
			}
			runes := []rune(badge)
			currentFG := badgeFG
			for i, rn := range runes {
				if x+colOff >= maxX {
					break
				}
				cellFG := currentFG
				if rn == ' ' {
					currentFG = badgeFG
					cellFG = badgeFG
				} else if !isSelected {
					hasNumber := i+1 < len(runes) && unicode.IsDigit(runes[i+1])
					switch rn {
					case glyphAdded:
						if hasNumber {
							cellFG = colorFadedGreen
							currentFG = colorMutedGreen
						} else {
							cellFG = colorGhostNavy
							currentFG = colorGhostNavy
						}
					case glyphModified:
						if hasNumber {
							cellFG = colorFadedYellow
							currentFG = colorMutedYellow
						} else {
							cellFG = colorGhostNavy
							currentFG = colorGhostNavy
						}
					case glyphDeleted:
						if hasNumber {
							cellFG = colorFadedRed
							currentFG = colorMutedRed
						} else {
							cellFG = colorGhostNavy
							currentFG = colorGhostNavy
						}
					}
				}
				buf.Set(x+colOff, y, makeCell(rn, cellFG, badgeBG, false))
				colOff += runewidth.RuneWidth(rn)
			}
		}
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
	displayTime := item.modTime
	displayExec := item.isExec
	if !item.metaLoaded && s.LastMeta.valid {
		metaValid = true
		displayMode = s.LastMeta.mode
		displaySize = s.LastMeta.size
		displayTime = s.LastMeta.modTime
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
	attrChunk := ""
	if len(flags) > 0 {
		attrChunk = fmt.Sprintf("[%s]", strings.Join(flags, ","))
	}
	if metaValid {
		if attrChunk != "" {
			attrChunk += " "
		}
		attrChunk += displayMode.Perm().String()
	}
	now := s.Now
	if now.IsZero() {
		now = time.Now()
	}
	var timeSpans []styledSpan
	timeChunk := ""
	if metaValid && !displayTime.IsZero() {
		timeSpans = styledFileTimeSpans(displayTime, now, s.LocaleTag)
		var b strings.Builder
		for _, sp := range timeSpans {
			b.WriteString(sp.text)
		}
		timeChunk = b.String()
	}
	sizeChunk := ""
	if !item.isDir && metaValid {
		sizeChunk = formatNumberWithPrinter(s.NumberPrinter, displaySize) + "b"
	}

	type footerChunk struct {
		text   string
		spans  []styledSpan
		isSize bool
	}
	chunks := make([]footerChunk, 0, 3)
	if attrChunk != "" {
		chunks = append(chunks, footerChunk{text: attrChunk})
	}
	if timeChunk != "" {
		chunks = append(chunks, footerChunk{text: timeChunk, spans: timeSpans})
	}
	if sizeChunk != "" {
		chunks = append(chunks, footerChunk{text: sizeChunk, isSize: true})
	}

	const chunkGap = 2
	joinWidth := func(cs []footerChunk) int {
		if len(cs) == 0 {
			return 0
		}
		w := 0
		for i, c := range cs {
			if i > 0 {
				w += chunkGap
			}
			w += runewidth.StringWidth(c.text)
		}
		return w
	}

	availableWidth := s.Width - 2
	// Omit whole chunks in order: attributes, then time, then size.
	for len(chunks) > 0 && joinWidth(chunks)+chunkGap > availableWidth {
		chunks = chunks[1:]
	}

	suffixWidth := joinWidth(chunks)
	suffixX := s.Width - 1
	nameWidth := availableWidth
	if suffixWidth > 0 {
		suffixX = s.Width - 1 - suffixWidth
		nameWidth = suffixX - chunkGap
		if nameWidth < 0 {
			nameWidth = 0
		}
	}
	nameFG := colorCyan
	if item.isDir {
		nameFG = colorWhite
	} else if displayExec {
		nameFG = colorGreen
	}
	name := truncateStringToWidth(displayName, nameWidth)
	col := 1
	for _, rn := range name {
		if col >= s.Width-1 {
			break
		}
		buf.Set(col, detailY, makeCell(rn, nameFG, colorBlue, false))
		col += runewidth.RuneWidth(rn)
	}
	col = suffixX
	for i, chunk := range chunks {
		if i > 0 {
			for g := 0; g < chunkGap && col < s.Width-1; g++ {
				buf.Set(col, detailY, makeCell(' ', colorGray, colorBlue, false))
				col++
			}
		}
		if len(chunk.spans) > 0 {
			for _, sp := range chunk.spans {
				fg := colorGray
				if faded {
					fg = colorFadedMeta
				} else if sp.highlight {
					fg = colorBrightCyan
				}
				for _, rn := range sp.text {
					if col >= s.Width-1 {
						break
					}
					buf.Set(col, detailY, makeCell(rn, fg, colorBlue, false))
					col += runewidth.RuneWidth(rn)
				}
			}
			continue
		}
		for _, rn := range chunk.text {
			if col >= s.Width-1 {
				break
			}
			fg := colorGray
			if faded {
				fg = colorFadedMeta
			} else if chunk.isSize && unicode.IsDigit(rn) {
				fg = colorBrightCyan
			}
			buf.Set(col, detailY, makeCell(rn, fg, colorBlue, false))
			col += runewidth.RuneWidth(rn)
		}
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
	scW := runewidth.StringWidth(selCountStr)

	selCountEnd := 5 + tcW
	selCountStart := selCountEnd - scW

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

	if hasSelectedFiles(items) {
		selSizeStr := formatNumberWithPrinter(printer, selTotal) + "b"
		ssW := runewidth.StringWidth(selSizeStr)
		selSizeEnd := 8 + tcW + tsW
		selSizeStart := selSizeEnd - ssW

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
}

func renderPaneTotal(buf *CellBuf, width, height int, items []fileItem, statsDone, hasLastTotal bool, lastTotal uint64, printer *message.Printer) {
	count, total := fileItemsTotals(items)
	displayTotal := total
	fadedTotal := !statsDone
	if fadedTotal && hasLastTotal {
		displayTotal = lastTotal
	}
	showSize := hasFiles(items)
	prefix := fmt.Sprintf("[%s]", formatNumberWithPrinter(printer, int64(count)))
	if showSize {
		prefix += "──"
	}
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
	if !showSize {
		return
	}
	totalPart := fmt.Sprintf("%sb", formatNumberWithPrinter(printer, displayTotal))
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
	switch rn {
	case glyphMarked:
		return makeCell(rn, colorMutedYellow, colorBlue, false)
	case glyphModified:
		return makeCell(rn, colorYellow, colorBlue, false)
	case glyphAdded:
		return makeCell(rn, colorGreen, colorBlue, false)
	case glyphExec:
		return makeCell(rn, colorMutedGreen, colorBlue, false)
	case glyphRenamed:
		return makeCell(rn, colorBrightCyan, colorBlue, false)
	}
	return makeCell(rn, colorMutedGreen, colorBlue, false)
}
