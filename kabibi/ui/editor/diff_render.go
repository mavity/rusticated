package editor

import (
	"fmt"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

const (
	colorStatusDiffAvailBg  terminal.Color = 0x1B4332
	colorStatusDiffActiveBg terminal.Color = 0x14532D
	colorDiffHeaderBg       terminal.Color = 0x102A3A
	colorDiffHeaderFg       terminal.Color = 0xE2E8F0
	colorDiffHeaderAccent   terminal.Color = 0xFFD700
	colorDiffAddBg          terminal.Color = 0x0E3A2A
	colorDiffAddIntraBg     terminal.Color = 0x1A6B44
	colorDiffDelBg          terminal.Color = 0x3E1620
	colorDiffDelIntraBg     terminal.Color = 0x752635
	colorDiffFillerBg       terminal.Color = 0x000058
	colorDiffAddSign        terminal.Color = 0x4CE896
	colorDiffDelSign        terminal.Color = 0xFF6B6B
	colorDiffDivFg          terminal.Color = 0x64748B
)

func diffLineBg(kind diffLineKind, intra bool) terminal.Color {
	switch kind {
	case diffAdded:
		if intra {
			return colorDiffAddIntraBg
		}
		return colorDiffAddBg
	case diffDeleted:
		if intra {
			return colorDiffDelIntraBg
		}
		return colorDiffDelBg
	case diffFiller:
		return colorDiffFillerBg
	default:
		return editorBgColor
	}
}

func (e *editorModel) handleDiffKey(ev input.KeyPressEvent) {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)
	ch := unicode.ToLower(ev.Code)

	e.ensureDiff()
	total := e.diffRowCount()
	page := e.pageRows()

	if hasAlt && !hasCtrl && !isCmd {
		switch {
		case ch == 's':
			e.toggleDiffLayout()
			return
		case ev.Code == input.KeyDown || ch == 'n':
			e.jumpDiffHunk(1)
			return
		case ev.Code == input.KeyUp || ch == 'p':
			e.jumpDiffHunk(-1)
			return
		}
	}

	if total <= 0 {
		return
	}

	switch ev.Code {
	case input.KeyUp:
		e.diffRow = clampInt(e.diffRow-1, 0, total-1)
		e.syncCursorFromDiffRow()
	case input.KeyDown:
		e.diffRow = clampInt(e.diffRow+1, 0, total-1)
		e.syncCursorFromDiffRow()
	case input.KeyPgUp:
		e.diffRow = clampInt(e.diffRow-page, 0, total-1)
		e.syncCursorFromDiffRow()
	case input.KeyPgDown:
		e.diffRow = clampInt(e.diffRow+page, 0, total-1)
		e.syncCursorFromDiffRow()
	case input.KeyHome:
		if hasCtrl || isCmd {
			e.diffRow = 0
			e.diffTop = 0
			e.syncCursorFromDiffRow()
		} else {
			e.diffLeft = 0
		}
	case input.KeyEnd:
		if hasCtrl || isCmd {
			e.diffRow = total - 1
			e.syncCursorFromDiffRow()
		}
	case input.KeyLeft:
		if !e.wrapMode && e.diffLeft > 0 {
			step := 4
			if e.diffLeft < step {
				e.diffLeft = 0
			} else {
				e.diffLeft -= step
			}
		}
	case input.KeyRight:
		if !e.wrapMode {
			e.diffLeft += 4
		}
	}
}

func (e *editorModel) diffSideLabels() (left, right string) {
	left = e.diffLabel
	if left == "" {
		left = "original"
	}
	right = e.diffRightLabel
	if right == "" {
		right = "uncommitted"
	}
	return left, right
}

func (e *editorModel) renderDiffHeaderBar(out *terminal.CellBuf) {
	if e.height < 3 || e.width <= 0 {
		return
	}
	y := 1
	hdrStyle := terminal.NewStyle(colorDiffHeaderFg, colorDiffHeaderBg, 0)
	leftStyle := terminal.NewStyle(colorDiffDelSign, colorDiffHeaderBg, terminal.CharBold)
	rightStyle := terminal.NewStyle(colorDiffAddSign, colorDiffHeaderBg, terminal.CharBold)
	arrowStyle := terminal.NewStyle(colorDiffHeaderAccent, colorDiffHeaderBg, terminal.CharBold)
	divStyle := terminal.NewStyle(colorDiffDivFg, colorDiffHeaderBg, 0)

	out.Fill(terminal.Rect{X: 0, Y: y, W: e.width, H: 1}, terminal.Cell{Grapheme: " ", Style: hdrStyle})
	leftLabel, rightLabel := e.diffSideLabels()

	if e.useSideBySideDiff() && e.width >= 24 {
		usableW := e.width - 2
		leftPaneW := usableW / 2
		rightPaneW := usableW - leftPaneW
		divX := leftPaneW
		rightX := leftPaneW + 1

		drawEditorText(out, 1, y, "-", 1, leftStyle)
		drawEditorText(out, 3, y, truncateStringToWidth(leftLabel, max(1, leftPaneW-4)), max(1, leftPaneW-4), hdrStyle)
		out.Set(divX, y, terminal.Cell{Grapheme: "│", Style: divStyle})
		drawEditorText(out, rightX+1, y, "+", 1, rightStyle)
		drawEditorText(out, rightX+3, y, truncateStringToWidth(rightLabel, max(1, rightPaneW-4)), max(1, rightPaneW-4), hdrStyle)
		return
	}

	// Unified layout: " - <left>  ↔  + <right> "
	sep := "  ↔  "
	sepW := stringDisplayWidth(sep)
	avail := max(4, e.width-2-sepW)
	halfL := avail / 2
	halfR := avail - halfL
	lText := truncateStringToWidth(leftLabel, max(1, halfL))
	rText := truncateStringToWidth(rightLabel, max(1, halfR))
	x := 1
	drawEditorText(out, x, y, lText, e.width-x, hdrStyle)
	x += stringDisplayWidth(lText)
	drawEditorText(out, x, y, sep, e.width-x, arrowStyle)
	x += sepW
	drawEditorText(out, x, y, rText, e.width-x, hdrStyle)
}

func (e *editorModel) renderDiff(out *terminal.CellBuf, contentRows int, focused bool) ui.CursorPos {
	if contentRows <= 0 || e.width <= 2 {
		return ui.CursorPos{}
	}
	if e.useSideBySideDiff() && e.width >= 24 {
		return e.renderDiffSideBySide(out, contentRows, focused)
	}
	return e.renderDiffUnified(out, contentRows, focused)
}

func (e *editorModel) diffCellsForOldLine(lineIdx int, text string, kind diffLineKind, intra []runeRange) []editorVisualCell {
	if kind == diffFiller || lineIdx < 0 {
		return nil
	}
	ids := styleIDsForHL(e.diffBaseLines, e.diffBaseHL, lineIdx)
	return buildDiffVisualCells(text, ids, kind, intra)
}

func (e *editorModel) diffCellsForNewLine(lineIdx int, text string, kind diffLineKind, intra []runeRange) []editorVisualCell {
	if kind == diffFiller || lineIdx < 0 {
		return nil
	}
	ids := e.styleIDsForLine(lineIdx)
	return buildDiffVisualCells(text, ids, kind, intra)
}

func drawDiffCellSlice(out *terminal.CellBuf, x, y, textW int, cells []editorVisualCell, startCol int, kind diffLineKind) {
	baseBg := diffLineBg(kind, false)
	blankStyle := terminal.NewStyle(colorWhite, baseBg, 0)
	for col := 0; col < textW; col++ {
		idx := startCol + col
		if idx >= 0 && idx < len(cells) {
			cell := cells[idx]
			style := editorCellStyle(cell, false)
			g := cell.grapheme
			if cell.cont {
				g = ""
			} else if g == "" {
				g = " "
			}
			out.Set(x+col, y, terminal.Cell{Grapheme: g, Style: style})
		} else {
			out.Set(x+col, y, terminal.Cell{Grapheme: " ", Style: blankStyle})
		}
	}
}

func (e *editorModel) renderDiffUnified(out *terminal.CellBuf, contentRows int, focused bool) ui.CursorPos {
	rows := e.diffCache.unified
	if len(rows) > 0 {
		e.diffRow = clampInt(e.diffRow, 0, len(rows)-1)
	} else {
		e.diffRow = 0
	}

	numDigits := max(2, max(len(fmt.Sprintf("%d", max(1, len(e.diffBaseLines)))), len(fmt.Sprintf("%d", max(1, len(e.lines))))))
	// Gutter layout: "old new S " (old + space + new + space + sign + space)
	gutterW := numDigits*2 + 4
	if gutterW > e.width-4 {
		gutterW = max(3, e.width-4)
	}
	textW := max(1, e.width-gutterW-1)

	gutterBgStyle := terminal.NewStyle(colorGutterFg, colorGutterBg, 0)
	gutterCurStyle := terminal.NewStyle(colorGutterCurFg, colorGutterBg, terminal.CharBold)
	addSignStyle := terminal.NewStyle(colorDiffAddSign, colorGutterBg, terminal.CharBold)
	delSignStyle := terminal.NewStyle(colorDiffDelSign, colorGutterBg, terminal.CharBold)
	scrollStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)

	type uniVisualRow struct {
		diffIdx int
		subRow  int
		row     diffUnifiedRow
		cells   []editorVisualCell
	}

	var visRows []uniVisualRow
	activeVisRow := 0
	if e.wrapMode {
		for idx, r := range rows {
			var cells []editorVisualCell
			if r.kind == diffDeleted {
				cells = e.diffCellsForOldLine(r.oldLine, r.text, r.kind, r.intraline)
			} else {
				cells = e.diffCellsForNewLine(r.newLine, r.text, r.kind, r.intraline)
			}
			chunks := wrapVisualCells(cells, textW)
			if idx == e.diffRow {
				activeVisRow = len(visRows)
			}
			for sub, ch := range chunks {
				visRows = append(visRows, uniVisualRow{
					diffIdx: idx,
					subRow:  sub,
					row:     r,
					cells:   ch,
				})
			}
		}
	} else {
		activeVisRow = e.diffRow
	}

	totalVis := len(rows)
	if e.wrapMode {
		totalVis = len(visRows)
	}
	if activeVisRow < e.diffTop {
		e.diffTop = activeVisRow
	}
	if contentRows > 0 && activeVisRow >= e.diffTop+contentRows {
		e.diffTop = activeVisRow - contentRows + 1
	}
	if e.diffTop < 0 {
		e.diffTop = 0
	}
	if totalVis > 0 && e.diffTop > max(0, totalVis-contentRows) {
		e.diffTop = max(0, totalVis-contentRows)
	}

	thumbStart, thumbEnd := scrollbarThumb(totalVis, contentRows, e.diffTop)
	for row := 0; row < contentRows && row+2 < e.height-1; row++ {
		y := row + 2
		out.Fill(terminal.Rect{X: 0, Y: y, W: gutterW, H: 1}, terminal.Cell{Grapheme: " ", Style: gutterBgStyle})

		vIdx := e.diffTop + row
		if vIdx < totalVis {
			var r diffUnifiedRow
			var cells []editorVisualCell
			var diffIdx int
			subRow := 0
			startCol := e.diffLeft
			if e.wrapMode {
				vr := visRows[vIdx]
				r = vr.row
				cells = vr.cells
				diffIdx = vr.diffIdx
				subRow = vr.subRow
				startCol = 0
			} else {
				r = rows[vIdx]
				diffIdx = vIdx
				if r.kind == diffDeleted {
					cells = e.diffCellsForOldLine(r.oldLine, r.text, r.kind, r.intraline)
				} else {
					cells = e.diffCellsForNewLine(r.newLine, r.text, r.kind, r.intraline)
				}
			}

			lnStyle := gutterBgStyle
			if diffIdx == e.diffRow {
				lnStyle = gutterCurStyle
			}
			if subRow == 0 {
				if r.oldLine >= 0 && numDigits < gutterW {
					oldStr := fmt.Sprintf("%*d", numDigits, r.oldLine+1)
					drawEditorText(out, 0, y, oldStr, numDigits, lnStyle)
				}
				if r.newLine >= 0 && numDigits*2+1 < gutterW {
					newStr := fmt.Sprintf("%*d", numDigits, r.newLine+1)
					drawEditorText(out, numDigits+1, y, newStr, numDigits, lnStyle)
				}
				signX := gutterW - 2
				if signX >= 0 {
					switch r.kind {
					case diffAdded:
						drawEditorText(out, signX, y, "+", 1, addSignStyle)
					case diffDeleted:
						drawEditorText(out, signX, y, "-", 1, delSignStyle)
					}
				}
			}

			drawDiffCellSlice(out, gutterW, y, textW, cells, startCol, r.kind)
		}

		scroll := "│"
		if row >= thumbStart && row < thumbEnd {
			scroll = "█"
		}
		drawEditorText(out, e.width-1, y, scroll, 1, scrollStyle)
	}

	if focused && activeVisRow >= e.diffTop && activeVisRow < e.diffTop+contentRows {
		return ui.CursorPos{X: gutterW, Y: activeVisRow - e.diffTop + 2, Visible: true}
	}
	return ui.CursorPos{}
}

func (e *editorModel) renderDiffSideBySide(out *terminal.CellBuf, contentRows int, focused bool) ui.CursorPos {
	rows := e.diffCache.sideBySide
	if len(rows) > 0 {
		e.diffRow = clampInt(e.diffRow, 0, len(rows)-1)
	} else {
		e.diffRow = 0
	}

	// Layout: [leftPane][│][rightPane][scrollbar]
	usableW := e.width - 2 // minus divider and scrollbar
	leftPaneW := usableW / 2
	rightPaneW := usableW - leftPaneW
	divX := leftPaneW
	rightX := leftPaneW + 1

	leftDigits := max(2, len(fmt.Sprintf("%d", max(1, len(e.diffBaseLines)))))
	rightDigits := max(2, len(fmt.Sprintf("%d", max(1, len(e.lines)))))
	leftGutterW := min(leftDigits+3, max(2, leftPaneW-2))
	rightGutterW := min(rightDigits+3, max(2, rightPaneW-2))
	leftTextW := max(1, leftPaneW-leftGutterW)
	rightTextW := max(1, rightPaneW-rightGutterW)

	gutterBgStyle := terminal.NewStyle(colorGutterFg, colorGutterBg, 0)
	gutterCurStyle := terminal.NewStyle(colorGutterCurFg, colorGutterBg, terminal.CharBold)
	addSignStyle := terminal.NewStyle(colorDiffAddSign, colorGutterBg, terminal.CharBold)
	delSignStyle := terminal.NewStyle(colorDiffDelSign, colorGutterBg, terminal.CharBold)
	divStyle := terminal.NewStyle(colorDiffDivFg, colorGutterBg, 0)
	scrollStyle := terminal.NewStyle(colorGutterFg, editorBgColor, 0)

	type sbsVisualRow struct {
		diffIdx    int
		subRow     int
		row        diffSideRow
		leftCells  []editorVisualCell
		rightCells []editorVisualCell
		leftKind   diffLineKind
		rightKind  diffLineKind
	}

	var visRows []sbsVisualRow
	activeVisRow := 0
	if e.wrapMode {
		for idx, r := range rows {
			lCells := e.diffCellsForOldLine(r.leftLine, r.leftText, r.leftKind, r.leftIntra)
			rCells := e.diffCellsForNewLine(r.rightLine, r.rightText, r.rightKind, r.rightIntra)
			lChunks := wrapVisualCells(lCells, leftTextW)
			rChunks := wrapVisualCells(rCells, rightTextW)
			subCount := max(len(lChunks), len(rChunks))
			if idx == e.diffRow {
				activeVisRow = len(visRows)
			}
			for sub := 0; sub < subCount; sub++ {
				var lc, rc []editorVisualCell
				lk := r.leftKind
				rk := r.rightKind
				if sub < len(lChunks) {
					lc = lChunks[sub]
				} else if lk == diffContext {
					lk = diffFiller
				}
				if sub < len(rChunks) {
					rc = rChunks[sub]
				} else if rk == diffContext {
					rk = diffFiller
				}
				visRows = append(visRows, sbsVisualRow{
					diffIdx:    idx,
					subRow:     sub,
					row:        r,
					leftCells:  lc,
					rightCells: rc,
					leftKind:   lk,
					rightKind:  rk,
				})
			}
		}
	} else {
		activeVisRow = e.diffRow
	}

	totalVis := len(rows)
	if e.wrapMode {
		totalVis = len(visRows)
	}
	if activeVisRow < e.diffTop {
		e.diffTop = activeVisRow
	}
	if contentRows > 0 && activeVisRow >= e.diffTop+contentRows {
		e.diffTop = activeVisRow - contentRows + 1
	}
	if e.diffTop < 0 {
		e.diffTop = 0
	}
	if totalVis > 0 && e.diffTop > max(0, totalVis-contentRows) {
		e.diffTop = max(0, totalVis-contentRows)
	}

	thumbStart, thumbEnd := scrollbarThumb(totalVis, contentRows, e.diffTop)
	for row := 0; row < contentRows && row+2 < e.height-1; row++ {
		y := row + 2
		out.Fill(terminal.Rect{X: 0, Y: y, W: leftGutterW, H: 1}, terminal.Cell{Grapheme: " ", Style: gutterBgStyle})
		out.Set(divX, y, terminal.Cell{Grapheme: "│", Style: divStyle})
		out.Fill(terminal.Rect{X: rightX, Y: y, W: rightGutterW, H: 1}, terminal.Cell{Grapheme: " ", Style: gutterBgStyle})

		vIdx := e.diffTop + row
		if vIdx < totalVis {
			var r diffSideRow
			var lc, rc []editorVisualCell
			var lk, rk diffLineKind
			var diffIdx int
			subRow := 0
			startCol := e.diffLeft
			if e.wrapMode {
				vr := visRows[vIdx]
				r = vr.row
				lc = vr.leftCells
				rc = vr.rightCells
				lk = vr.leftKind
				rk = vr.rightKind
				diffIdx = vr.diffIdx
				subRow = vr.subRow
				startCol = 0
			} else {
				r = rows[vIdx]
				diffIdx = vIdx
				lk = r.leftKind
				rk = r.rightKind
				lc = e.diffCellsForOldLine(r.leftLine, r.leftText, r.leftKind, r.leftIntra)
				rc = e.diffCellsForNewLine(r.rightLine, r.rightText, r.rightKind, r.rightIntra)
			}

			lnStyle := gutterBgStyle
			if diffIdx == e.diffRow {
				lnStyle = gutterCurStyle
			}

			// Left gutter (old line number + '-' sign)
			if subRow == 0 {
				if r.leftLine >= 0 {
					oldStr := fmt.Sprintf("%*d", leftDigits, r.leftLine+1)
					drawEditorText(out, 0, y, oldStr, leftGutterW-2, lnStyle)
				}
				if r.leftKind == diffDeleted && leftGutterW >= 2 {
					drawEditorText(out, leftGutterW-2, y, "-", 1, delSignStyle)
				}
			}
			drawDiffCellSlice(out, leftGutterW, y, leftTextW, lc, startCol, lk)

			// Right gutter (new line number + '+' sign)
			if subRow == 0 {
				if r.rightLine >= 0 {
					newStr := fmt.Sprintf("%*d", rightDigits, r.rightLine+1)
					drawEditorText(out, rightX, y, newStr, rightGutterW-2, lnStyle)
				}
				if r.rightKind == diffAdded && rightGutterW >= 2 {
					drawEditorText(out, rightX+rightGutterW-2, y, "+", 1, addSignStyle)
				}
			}
			drawDiffCellSlice(out, rightX+rightGutterW, y, rightTextW, rc, startCol, rk)
		}

		scroll := "│"
		if row >= thumbStart && row < thumbEnd {
			scroll = "█"
		}
		drawEditorText(out, e.width-1, y, scroll, 1, scrollStyle)
	}

	if focused && activeVisRow >= e.diffTop && activeVisRow < e.diffTop+contentRows {
		return ui.CursorPos{X: rightX + rightGutterW, Y: activeVisRow - e.diffTop + 2, Visible: true}
	}
	return ui.CursorPos{}
}
