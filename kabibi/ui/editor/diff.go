package editor

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/alecthomas/chroma/v2"
)

type diffLineKind uint8

const (
	diffContext diffLineKind = iota
	diffAdded
	diffDeleted
	diffFiller
)

type runeRange struct {
	start int // inclusive rune index
	end   int // exclusive rune index
}

type diffUnifiedRow struct {
	kind      diffLineKind
	oldLine   int // 0-based index in diffBaseLines, or -1
	newLine   int // 0-based index in e.lines, or -1
	text      string
	intraline []runeRange
}

type diffSideRow struct {
	leftKind  diffLineKind
	leftLine  int // 0-based index in diffBaseLines, or -1
	leftText  string
	leftIntra []runeRange

	rightKind  diffLineKind
	rightLine  int // 0-based index in e.lines, or -1
	rightText  string
	rightIntra []runeRange
}

type diffComputed struct {
	unified    []diffUnifiedRow
	sideBySide []diffSideRow
	added      int
	deleted    int
	hunksUni   []int
	hunksSBS   []int
	hasDiff    bool
}

type diffOpKind uint8

const (
	opEqual diffOpKind = iota
	opDelete
	opInsert
)

type diffOp struct {
	kind   diffOpKind
	oldIdx int
	newIdx int
}

const maxMyersEditDistance = 4000

// computeLineOps computes a shortest edit script between oldLines and newLines
// using Myers O(ND) diff, falling back to a prefix/suffix block diff for huge
// edit distances to bound memory and latency.
func computeLineOps(oldLines, newLines []string) []diffOp {
	n := len(oldLines)
	m := len(newLines)

	// Strip common prefix and suffix first to shrink the DP problem.
	prefix := 0
	for prefix < n && prefix < m && oldLines[prefix] == newLines[prefix] {
		prefix++
	}
	suffix := 0
	for suffix < n-prefix && suffix < m-prefix && oldLines[n-1-suffix] == newLines[m-1-suffix] {
		suffix++
	}

	var ops []diffOp
	for i := 0; i < prefix; i++ {
		ops = append(ops, diffOp{kind: opEqual, oldIdx: i, newIdx: i})
	}

	midOld := oldLines[prefix : n-suffix]
	midNew := newLines[prefix : m-suffix]
	if len(midOld) > 0 || len(midNew) > 0 {
		midOps := myersStrings(midOld, midNew)
		for _, op := range midOps {
			if op.oldIdx >= 0 {
				op.oldIdx += prefix
			}
			if op.newIdx >= 0 {
				op.newIdx += prefix
			}
			ops = append(ops, op)
		}
	}

	for i := 0; i < suffix; i++ {
		ops = append(ops, diffOp{kind: opEqual, oldIdx: n - suffix + i, newIdx: m - suffix + i})
	}
	return ops
}

func myersStrings(a, b []string) []diffOp {
	n := len(a)
	m := len(b)
	if n == 0 {
		out := make([]diffOp, m)
		for j := 0; j < m; j++ {
			out[j] = diffOp{kind: opInsert, oldIdx: -1, newIdx: j}
		}
		return out
	}
	if m == 0 {
		out := make([]diffOp, n)
		for i := 0; i < n; i++ {
			out[i] = diffOp{kind: opDelete, oldIdx: i, newIdx: -1}
		}
		return out
	}

	maxD := n + m
	if maxD > maxMyersEditDistance {
		out := make([]diffOp, 0, n+m)
		for i := 0; i < n; i++ {
			out = append(out, diffOp{kind: opDelete, oldIdx: i, newIdx: -1})
		}
		for j := 0; j < m; j++ {
			out = append(out, diffOp{kind: opInsert, oldIdx: -1, newIdx: j})
		}
		return out
	}

	offset := maxD
	v := make([]int, 2*maxD+1)
	trace := make([][]int, 0, min(maxD+1, 256))

	foundD := -1
	for d := 0; d <= maxD; d++ {
		snap := make([]int, 2*d+1)
		for k := -d; k <= d; k += 2 {
			var x int
			if k == -d || (k != d && v[offset+k-1] < v[offset+k+1]) {
				x = v[offset+k+1]
			} else {
				x = v[offset+k-1] + 1
			}
			y := x - k
			for x < n && y < m && a[x] == b[y] {
				x++
				y++
			}
			v[offset+k] = x
			snap[k+d] = x
			if x >= n && y >= m {
				trace = append(trace, snap)
				foundD = d
				break
			}
		}
		if foundD >= 0 {
			break
		}
		trace = append(trace, snap)
	}

	if foundD < 0 {
		out := make([]diffOp, 0, n+m)
		for i := 0; i < n; i++ {
			out = append(out, diffOp{kind: opDelete, oldIdx: i, newIdx: -1})
		}
		for j := 0; j < m; j++ {
			out = append(out, diffOp{kind: opInsert, oldIdx: -1, newIdx: j})
		}
		return out
	}

	// Backtrack through trace snapshots.
	var rev []diffOp
	x, y := n, m
	for d := foundD; d > 0; d-- {
		prev := trace[d-1]
		k := x - y
		var prevK int
		if k == -d || (k != d && prev[k-1+(d-1)] < prev[k+1+(d-1)]) {
			prevK = k + 1
		} else {
			prevK = k - 1
		}
		prevX := prev[prevK+(d-1)]
		prevY := prevX - prevK

		for x > prevX && y > prevY {
			x--
			y--
			rev = append(rev, diffOp{kind: opEqual, oldIdx: x, newIdx: y})
		}
		if x == prevX {
			y--
			rev = append(rev, diffOp{kind: opInsert, oldIdx: -1, newIdx: y})
		} else {
			x--
			rev = append(rev, diffOp{kind: opDelete, oldIdx: x, newIdx: -1})
		}
	}
	for x > 0 && y > 0 {
		x--
		y--
		rev = append(rev, diffOp{kind: opEqual, oldIdx: x, newIdx: y})
	}

	// Reverse rev into forward order.
	for i, j := 0, len(rev)-1; i < j; i, j = i+1, j-1 {
		rev[i], rev[j] = rev[j], rev[i]
	}
	return rev
}

type wordTok struct {
	text      string
	runeStart int
	runeEnd   int
}

func tokenizeForIntraline(s string) []wordTok {
	var toks []wordTok
	runes := []rune(s)
	n := len(runes)
	i := 0
	for i < n {
		start := i
		r := runes[i]
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' {
			for i < n && (unicode.IsLetter(runes[i]) || unicode.IsDigit(runes[i]) || runes[i] == '_') {
				i++
			}
		} else if unicode.IsSpace(r) {
			for i < n && unicode.IsSpace(runes[i]) {
				i++
			}
		} else {
			i++
		}
		toks = append(toks, wordTok{
			text:      string(runes[start:i]),
			runeStart: start,
			runeEnd:   i,
		})
	}
	return toks
}

func appendRuneRange(ranges []runeRange, start, end int) []runeRange {
	if start >= end {
		return ranges
	}
	if len(ranges) > 0 && ranges[len(ranges)-1].end == start {
		ranges[len(ranges)-1].end = end
		return ranges
	}
	return append(ranges, runeRange{start: start, end: end})
}

// computeIntralineRanges returns rune ranges on oldLine and newLine that changed
// between a paired deleted/added line.
func computeIntralineRanges(oldLine, newLine string) (oldRanges, newRanges []runeRange) {
	if oldLine == "" || newLine == "" || oldLine == newLine {
		return nil, nil
	}
	// Avoid noisy full-line intraline highlights on very long lines.
	if utf8.RuneCountInString(oldLine) > 1000 || utf8.RuneCountInString(newLine) > 1000 {
		return nil, nil
	}
	oldToks := tokenizeForIntraline(oldLine)
	newToks := tokenizeForIntraline(newLine)
	oldStrs := make([]string, len(oldToks))
	for i, t := range oldToks {
		oldStrs[i] = t.text
	}
	newStrs := make([]string, len(newToks))
	for i, t := range newToks {
		newStrs[i] = t.text
	}

	ops := computeLineOps(oldStrs, newStrs)
	equalRunes := 0
	for _, op := range ops {
		switch op.kind {
		case opEqual:
			equalRunes += oldToks[op.oldIdx].runeEnd - oldToks[op.oldIdx].runeStart
		case opDelete:
			t := oldToks[op.oldIdx]
			oldRanges = appendRuneRange(oldRanges, t.runeStart, t.runeEnd)
		case opInsert:
			t := newToks[op.newIdx]
			newRanges = appendRuneRange(newRanges, t.runeStart, t.runeEnd)
		}
	}
	// If almost nothing is shared between the two lines, skip intraline highlight
	// so the whole line stays uniformly tinted rather than brightly highlighted.
	if equalRunes == 0 {
		return nil, nil
	}
	return oldRanges, newRanges
}

func computeDiff(oldLines, newLines []string) diffComputed {
	ops := computeLineOps(oldLines, newLines)
	var out diffComputed

	inHunkUni := false
	inHunkSBS := false

	i := 0
	for i < len(ops) {
		if ops[i].kind == opEqual {
			inHunkUni = false
			inHunkSBS = false
			op := ops[i]
			txt := newLines[op.newIdx]
			out.unified = append(out.unified, diffUnifiedRow{
				kind:    diffContext,
				oldLine: op.oldIdx,
				newLine: op.newIdx,
				text:    txt,
			})
			out.sideBySide = append(out.sideBySide, diffSideRow{
				leftKind:  diffContext,
				leftLine:  op.oldIdx,
				leftText:  oldLines[op.oldIdx],
				rightKind: diffContext,
				rightLine: op.newIdx,
				rightText: txt,
			})
			i++
			continue
		}

		// Collect a contiguous change block (deletes and inserts).
		var dels []int
		var adds []int
		for i < len(ops) && ops[i].kind != opEqual {
			if ops[i].kind == opDelete {
				dels = append(dels, ops[i].oldIdx)
			} else {
				adds = append(adds, ops[i].newIdx)
			}
			i++
		}

		out.deleted += len(dels)
		out.added += len(adds)
		if !inHunkUni {
			out.hunksUni = append(out.hunksUni, len(out.unified))
			inHunkUni = true
		}
		if !inHunkSBS {
			out.hunksSBS = append(out.hunksSBS, len(out.sideBySide))
			inHunkSBS = true
		}

		paired := min(len(dels), len(adds))
		delIntra := make([][]runeRange, len(dels))
		addIntra := make([][]runeRange, len(adds))
		for p := 0; p < paired; p++ {
			delIntra[p], addIntra[p] = computeIntralineRanges(oldLines[dels[p]], newLines[adds[p]])
		}

		// Unified: deletes followed by inserts.
		for di, oldIdx := range dels {
			out.unified = append(out.unified, diffUnifiedRow{
				kind:      diffDeleted,
				oldLine:   oldIdx,
				newLine:   -1,
				text:      oldLines[oldIdx],
				intraline: delIntra[di],
			})
		}
		for ai, newIdx := range adds {
			out.unified = append(out.unified, diffUnifiedRow{
				kind:      diffAdded,
				oldLine:   -1,
				newLine:   newIdx,
				text:      newLines[newIdx],
				intraline: addIntra[ai],
			})
		}

		// Side-by-side: paired rows with filler on the shorter side.
		rows := max(len(dels), len(adds))
		for r := 0; r < rows; r++ {
			sr := diffSideRow{
				leftKind:  diffFiller,
				leftLine:  -1,
				rightKind: diffFiller,
				rightLine: -1,
			}
			if r < len(dels) {
				sr.leftKind = diffDeleted
				sr.leftLine = dels[r]
				sr.leftText = oldLines[dels[r]]
				sr.leftIntra = delIntra[r]
			}
			if r < len(adds) {
				sr.rightKind = diffAdded
				sr.rightLine = adds[r]
				sr.rightText = newLines[adds[r]]
				sr.rightIntra = addIntra[r]
			}
			out.sideBySide = append(out.sideBySide, sr)
		}
	}

	out.hasDiff = out.added > 0 || out.deleted > 0
	return out
}

func tokenizeLines(lexer chroma.Lexer, lines []string) [][]styledSpan {
	hl := make([][]styledSpan, len(lines))
	content := strings.Join(lines, "\n")
	if lexer == nil || len(content) > 400_000 {
		return hl
	}
	it, err := lexer.Tokenise(nil, content)
	if err != nil {
		return hl
	}
	lineIdx := 0
	for _, tok := range it.Tokens() {
		sid := chromaStyleID(tok.Type)
		parts := strings.Split(tok.Value, "\n")
		for pi, part := range parts {
			if pi > 0 {
				lineIdx++
			}
			if lineIdx >= len(hl) {
				break
			}
			if part != "" {
				hl[lineIdx] = append(hl[lineIdx], styledSpan{text: part, sid: sid})
			}
		}
	}
	return hl
}

func styleIDsForHL(lines []string, hl [][]styledSpan, y int) []int {
	if y < 0 || y >= len(lines) {
		return nil
	}
	runes := []rune(lines[y])
	ids := make([]int, len(runes))
	col := 0
	if y < len(hl) {
		for _, sp := range hl[y] {
			for range sp.text {
				if col < len(ids) {
					ids[col] = sp.sid
				}
				col++
			}
		}
	}
	return ids
}

func runeInRanges(rIdx int, ranges []runeRange) bool {
	for _, rg := range ranges {
		if rIdx >= rg.start && rIdx < rg.end {
			return true
		}
	}
	return false
}

func buildDiffVisualCells(line string, styleIDs []int, kind diffLineKind, intra []runeRange) []editorVisualCell {
	spans := splitGraphemeSpans(line)
	cells := make([]editorVisualCell, 0, len(spans))
	for _, sp := range spans {
		sid := sidDefault
		if sp.runeStart < len(styleIDs) {
			sid = styleIDs[sp.runeStart]
		}
		isIntra := len(intra) > 0 && runeInRanges(sp.runeStart, intra)
		if sp.text == "\t" {
			spaces := editorTabWidth - len(cells)%editorTabWidth
			for n := 0; n < spaces; n++ {
				cells = append(cells, editorVisualCell{
					grapheme:  " ",
					sid:       sid,
					diffKind:  kind,
					diffIntra: isIntra,
				})
			}
			continue
		}
		cells = append(cells, editorVisualCell{
			grapheme:  sp.text,
			sid:       sid,
			diffKind:  kind,
			diffIntra: isIntra,
		})
		for n := 1; n < sp.width; n++ {
			cells = append(cells, editorVisualCell{
				sid:       sid,
				diffKind:  kind,
				diffIntra: isIntra,
				cont:      true,
			})
		}
	}
	return cells
}

// wrapVisualCells splits cells into visual sub-rows of width <= textW without
// splitting multi-column grapheme clusters. Always returns at least one chunk.
func wrapVisualCells(cells []editorVisualCell, textW int) [][]editorVisualCell {
	if textW < 1 {
		textW = 1
	}
	if len(cells) == 0 {
		return [][]editorVisualCell{nil}
	}
	var chunks [][]editorVisualCell
	start := 0
	for start < len(cells) {
		end := start + textW
		if end > len(cells) {
			end = len(cells)
		} else if end < len(cells) && cells[end].cont {
			for end > start+1 && cells[end].cont {
				end--
			}
		}
		chunks = append(chunks, cells[start:end])
		start = end
	}
	return chunks
}
