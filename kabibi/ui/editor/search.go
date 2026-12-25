package editor

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/charmbracelet/x/input"
)

type searchMatch struct {
	line      int
	startRune int
	endRune   int
}

type searchState struct {
	query         string
	replace       string
	caseSensitive bool
	wholeWord     bool
	useRegex      bool
	matches       []searchMatch
	active        int
}

func (e *editorModel) recomputeMatches() {
	e.search.matches = nil
	e.search.active = -1
	q := e.search.query
	if q == "" || e.hexMode {
		return
	}

	var re *regexp.Regexp
	if e.search.useRegex {
		pat := q
		if !e.search.caseSensitive {
			pat = "(?i)" + pat
		}
		compiled, err := regexp.Compile(pat)
		if err != nil {
			e.status = "Invalid regex: " + err.Error()
			return
		}
		re = compiled
	}

	for y, line := range e.lines {
		if re != nil {
			locs := re.FindAllStringIndex(line, -1)
			for _, loc := range locs {
				if loc[0] == loc[1] {
					continue
				}
				sr := utf8.RuneCountInString(line[:loc[0]])
				er := utf8.RuneCountInString(line[:loc[1]])
				if e.search.wholeWord && !isWholeWordSpan([]rune(line), sr, er) {
					continue
				}
				e.search.matches = append(e.search.matches, searchMatch{line: y, startRune: sr, endRune: er})
			}
			continue
		}

		haystack := line
		needle := q
		if !e.search.caseSensitive {
			haystack = strings.ToLower(line)
			needle = strings.ToLower(q)
		}
		lineRunes := []rune(line)
		hayRunes := []rune(haystack)
		needleRunes := []rune(needle)
		if len(needleRunes) == 0 || len(needleRunes) > len(hayRunes) {
			continue
		}
		for i := 0; i <= len(hayRunes)-len(needleRunes); i++ {
			if runesEqual(hayRunes[i:i+len(needleRunes)], needleRunes) {
				sr, er := i, i+len(needleRunes)
				if e.search.wholeWord && !isWholeWordSpan(lineRunes, sr, er) {
					continue
				}
				e.search.matches = append(e.search.matches, searchMatch{line: y, startRune: sr, endRune: er})
				i += len(needleRunes) - 1
			}
		}
	}
}

func runesEqual(a, b []rune) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func isWholeWordSpan(line []rune, start, end int) bool {
	if start > 0 && isWordRune(line[start-1]) {
		return false
	}
	if end < len(line) && isWordRune(line[end]) {
		return false
	}
	return true
}

func (e *editorModel) findNext(dir int) bool {
	if e.search.query == "" {
		return false
	}
	if e.hexMode {
		return e.findNextHex(dir)
	}
	e.recomputeMatches()
	if len(e.search.matches) == 0 {
		e.status = fmt.Sprintf("No matches for %q", e.search.query)
		return false
	}

	idx := -1
	if dir >= 0 {
		for i, m := range e.search.matches {
			if m.line > e.cy || (m.line == e.cy && m.startRune > e.cx) {
				idx = i
				break
			}
		}
		if idx < 0 {
			idx = 0
		}
	} else {
		for i := len(e.search.matches) - 1; i >= 0; i-- {
			m := e.search.matches[i]
			if m.line < e.cy || (m.line == e.cy && m.startRune < e.cx) {
				idx = i
				break
			}
		}
		if idx < 0 {
			idx = len(e.search.matches) - 1
		}
	}

	m := e.search.matches[idx]
	e.search.active = idx
	e.sel = true
	e.ay, e.ax = m.line, m.startRune
	e.cy, e.cx = m.line, m.endRune
	e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
	if dir >= 0 {
		e.scrollFindDir = 1
	} else {
		e.scrollFindDir = -1
	}
	e.status = fmt.Sprintf("Match %s/%s", e.formatNumber(idx+1), e.formatNumber(len(e.search.matches)))
	return true
}

func (e *editorModel) findNextHex(dir int) bool {
	needle := parseHexOrTextNeedle(e.search.query)
	if len(needle) == 0 || len(e.rawBytes) == 0 {
		return false
	}
	scrollDir := 1
	if dir < 0 {
		scrollDir = -1
	}
	var pos int
	if dir >= 0 {
		start := e.hexCursor + 1
		if start < len(e.rawBytes) {
			if idx := bytes.Index(e.rawBytes[start:], needle); idx >= 0 {
				pos = start + idx
				e.hexCursor = pos
				e.hexNibble = 0
				e.scrollFindDir = scrollDir
				e.status = fmt.Sprintf("Found at 0x%X", pos)
				return true
			}
		}
		if idx := bytes.Index(e.rawBytes, needle); idx >= 0 {
			e.hexCursor = idx
			e.hexNibble = 0
			e.scrollFindDir = scrollDir
			e.status = fmt.Sprintf("Found at 0x%X (wrapped)", idx)
			return true
		}
	} else {
		if e.hexCursor > 0 {
			if idx := bytes.LastIndex(e.rawBytes[:e.hexCursor], needle); idx >= 0 {
				e.hexCursor = idx
				e.hexNibble = 0
				e.scrollFindDir = scrollDir
				e.status = fmt.Sprintf("Found at 0x%X", idx)
				return true
			}
		}
		if idx := bytes.LastIndex(e.rawBytes, needle); idx >= 0 {
			e.hexCursor = idx
			e.hexNibble = 0
			e.scrollFindDir = scrollDir
			e.status = fmt.Sprintf("Found at 0x%X (wrapped)", idx)
			return true
		}
	}
	e.status = fmt.Sprintf("Not found: %q", e.search.query)
	return false
}

func scrollTopWithFindMargin(top, curRow, totalRows, contentRows, dir int) int {
	if contentRows <= 0 {
		return max(0, top)
	}
	if dir != 0 {
		margin := contentRows / 4
		if margin < 1 && contentRows >= 4 {
			margin = 1
		}
		if dir > 0 && curRow >= top+contentRows-margin {
			top = curRow - (contentRows - 1 - margin)
		} else if dir < 0 && curRow < top+margin {
			top = curRow - margin
		}
	}
	if curRow < top {
		top = curRow
	}
	if curRow >= top+contentRows {
		top = curRow - contentRows + 1
	}
	if maxTop := max(0, totalRows-contentRows); top > maxTop {
		top = maxTop
	}
	if top < 0 {
		top = 0
	}
	return top
}

func parseHexOrTextNeedle(q string) []byte {
	trimmed := strings.TrimSpace(q)
	if strings.HasPrefix(strings.ToLower(trimmed), "0x") {
		clean := strings.ReplaceAll(trimmed[2:], " ", "")
		if len(clean)%2 == 0 {
			if b, err := hex.DecodeString(clean); err == nil && len(b) > 0 {
				return b
			}
		}
	}
	return []byte(q)
}

func (e *editorModel) replaceCurrent() bool {
	if e.hexMode || e.search.query == "" {
		return false
	}
	e.recomputeMatches()
	if len(e.search.matches) == 0 {
		e.status = fmt.Sprintf("No matches for %q", e.search.query)
		return false
	}
	// If current selection matches an entry, replace it directly; otherwise jump to next match.
	if e.sel {
		sy, sx, ey, ex := e.selBounds()
		if sy == ey {
			for _, m := range e.search.matches {
				if m.line == sy && m.startRune == sx && m.endRune == ex {
					e.deleteSelection()
					e.insertText(e.search.replace)
					e.recomputeMatches()
					e.findNext(1)
					return true
				}
			}
		}
	}
	return e.findNext(1)
}

func (e *editorModel) replaceAll() int {
	if e.hexMode || e.search.query == "" {
		return 0
	}
	e.recomputeMatches()
	if len(e.search.matches) == 0 {
		e.status = fmt.Sprintf("No matches for %q", e.search.query)
		return 0
	}
	count := len(e.search.matches)
	// Apply in reverse order so earlier indices remain valid.
	for i := len(e.search.matches) - 1; i >= 0; i-- {
		m := e.search.matches[i]
		runes := []rune(e.lines[m.line])
		e.lines[m.line] = string(runes[:m.startRune]) + e.search.replace + string(runes[m.endRune:])
	}
	e.sel = false
	e.clampCursor()
	e.invalidate()
	e.recomputeMatches()
	e.status = fmt.Sprintf("Replaced %s occurrence(s)", e.formatNumber(count))
	return count
}

func (e *editorModel) lineMatchRange(y, runeIdx int) (matched, active bool) {
	for i, m := range e.search.matches {
		if m.line == y && runeIdx >= m.startRune && runeIdx < m.endRune {
			return true, i == e.search.active
		}
	}
	return false, false
}

// ---- Instant Search in Status Bar ----

func (e *editorModel) beginInstantSearch() {
	e.instantSearch = true
	e.instantQuery = ""
	e.instantOrigY = e.cy
	e.instantOrigX = e.cx
	e.instantOrigHex = e.hexCursor
	e.status = ""
}

func (e *editorModel) closeInstantSearch(keepPosition bool) {
	if !keepPosition {
		e.cy = e.instantOrigY
		e.cx = e.instantOrigX
		e.hexCursor = e.instantOrigHex
		e.sel = false
		e.clampCursor()
		e.clampHexCursor()
	}
	e.instantSearch = false
	e.status = ""
}

func (e *editorModel) updateInstantSearch() {
	e.search.query = e.instantQuery
	if e.instantQuery == "" {
		e.search.matches = nil
		e.search.active = -1
		e.sel = false
		e.cy = e.instantOrigY
		e.cx = e.instantOrigX
		e.hexCursor = e.instantOrigHex
		e.status = ""
		return
	}
	if e.hexMode {
		e.hexCursor = max(0, e.instantOrigHex-1)
		e.findNextHex(1)
		return
	}
	// Search from the original cursor position so typing incrementally extends the same match.
	e.cy = e.instantOrigY
	e.cx = max(0, e.instantOrigX-1)
	if e.instantOrigX == 0 && e.instantOrigY > 0 {
		e.cy = e.instantOrigY - 1
		e.cx = len([]rune(e.lines[e.cy]))
	} else if e.instantOrigX == 0 && e.instantOrigY == 0 {
		e.recomputeMatches()
		if len(e.search.matches) > 0 {
			m := e.search.matches[0]
			e.search.active = 0
			e.sel = true
			e.ay, e.ax = m.line, m.startRune
			e.cy, e.cx = m.line, m.endRune
			e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
			e.status = fmt.Sprintf("(%s/%s)", e.formatNumber(1), e.formatNumber(len(e.search.matches)))
			return
		}
		e.sel = false
		e.status = "(no match)"
		return
	}
	if !e.findNext(1) {
		e.sel = false
		e.status = "(no match)"
	}
}

func (e *editorModel) handleInstantSearchKey(ev input.KeyPressEvent) {
	hasCtrl := ev.Mod.Contains(input.ModCtrl)
	hasAlt := ev.Mod.Contains(input.ModAlt)
	hasShift := ev.Mod.Contains(input.ModShift)
	isCmd := ev.Mod.Contains(input.ModSuper) || ev.Mod.Contains(input.ModMeta)

	switch ev.Code {
	case input.KeyEscape:
		e.closeInstantSearch(false)
		return
	case input.KeyEnter:
		if e.instantQuery == "" {
			e.closeInstantSearch(true)
			return
		}
		e.findNext(1)
		return
	case input.KeyF3, input.KeyDown:
		if hasShift || ev.Code == input.KeyUp {
			e.findNext(-1)
		} else {
			e.findNext(1)
		}
		return
	case input.KeyUp:
		e.findNext(-1)
		return
	case input.KeyBackspace:
		runes := []rune(e.instantQuery)
		if len(runes) > 0 {
			e.instantQuery = string(runes[:len(runes)-1])
			e.updateInstantSearch()
		}
		return
	case input.KeySpace:
		if !hasCtrl && !hasAlt && !isCmd {
			e.instantQuery += " "
			e.updateInstantSearch()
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
			e.instantQuery += text
			e.updateInstantSearch()
		}
	}
}

// ---- Go-To (line, line:col, linear char offset, linear byte offset) ----

type jumpKind int

const (
	jumpLineCol jumpKind = iota
	jumpCharOffset
	jumpByteOffset
)

type jumpTarget struct {
	kind   jumpKind
	line   int // 1-based
	col    int // 1-based (0 means keep col 1)
	offset int // 0-based
}

func parseJumpTarget(raw string) (jumpTarget, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return jumpTarget{}, fmt.Errorf("empty jump target")
	}
	lower := strings.ToLower(s)

	// Linear byte offset: 0x1A0, b0x1A0, b416, byte:416
	if strings.HasPrefix(lower, "0x") {
		v, err := strconv.ParseInt(lower[2:], 16, 64)
		if err != nil || v < 0 {
			return jumpTarget{}, fmt.Errorf("invalid hex byte offset %q", s)
		}
		return jumpTarget{kind: jumpByteOffset, offset: int(v)}, nil
	}
	if strings.HasPrefix(lower, "b") && len(lower) > 1 {
		rest := strings.TrimPrefix(lower[1:], ":")
		base := 10
		if strings.HasPrefix(rest, "0x") {
			rest = rest[2:]
			base = 16
		}
		v, err := strconv.ParseInt(rest, base, 64)
		if err != nil || v < 0 {
			return jumpTarget{}, fmt.Errorf("invalid byte offset %q", s)
		}
		return jumpTarget{kind: jumpByteOffset, offset: int(v)}, nil
	}

	// Linear character offset: @1200 or c1200
	if strings.HasPrefix(lower, "@") || (strings.HasPrefix(lower, "c") && len(lower) > 1) {
		rest := strings.TrimPrefix(lower[1:], ":")
		v, err := strconv.ParseInt(rest, 10, 64)
		if err != nil || v < 0 {
			return jumpTarget{}, fmt.Errorf("invalid character offset %q", s)
		}
		return jumpTarget{kind: jumpCharOffset, offset: int(v)}, nil
	}

	// line or line:col
	if parts := strings.Split(s, ":"); len(parts) == 2 {
		ln, err1 := strconv.Atoi(strings.TrimSpace(parts[0]))
		col, err2 := strconv.Atoi(strings.TrimSpace(parts[1]))
		if err1 != nil || err2 != nil || ln < 1 || col < 1 {
			return jumpTarget{}, fmt.Errorf("invalid line:col %q", s)
		}
		return jumpTarget{kind: jumpLineCol, line: ln, col: col}, nil
	}

	ln, err := strconv.Atoi(s)
	if err != nil || ln < 1 {
		return jumpTarget{}, fmt.Errorf("invalid target %q", s)
	}
	return jumpTarget{kind: jumpLineCol, line: ln, col: 1}, nil
}

func (e *editorModel) jumpTo(raw string) error {
	target, err := parseJumpTarget(raw)
	if err != nil {
		e.status = err.Error()
		return err
	}

	if e.hexMode {
		switch target.kind {
		case jumpByteOffset, jumpCharOffset:
			e.hexCursor = target.offset
		case jumpLineCol:
			bpr := hexBytesPerRow(e.width)
			e.hexCursor = (target.line-1)*bpr + max(0, target.col-1)
		}
		e.hexNibble = 0
		e.clampHexCursor()
		e.status = fmt.Sprintf("Jumped to 0x%X (%s)", e.hexCursor, e.formatNumber(e.hexCursor))
		return nil
	}

	e.sel = false
	switch target.kind {
	case jumpLineCol:
		y := target.line - 1
		if y >= len(e.lines) {
			y = len(e.lines) - 1
		}
		if y < 0 {
			y = 0
		}
		e.cy = y
		e.cx = runeIndexForGraphemeCol(e.lines[y], target.col-1)
		e.clampCursor()
		e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
		e.status = fmt.Sprintf("Line %s, Col %s", e.formatNumber(e.cy+1), e.formatNumber(graphemeColumnCount(e.lines[e.cy], e.cx)+1))
		return nil

	case jumpCharOffset:
		rem := target.offset
		for y, line := range e.lines {
			spans := splitGraphemeSpans(line)
			if rem <= len(spans) {
				e.cy = y
				e.cx = runeIndexForGraphemeCol(line, rem)
				e.clampCursor()
				e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
				e.status = fmt.Sprintf("Char offset %s (Ln %s, Col %s)", e.formatNumber(target.offset), e.formatNumber(e.cy+1), e.formatNumber(graphemeColumnCount(e.lines[e.cy], e.cx)+1))
				return nil
			}
			rem -= len(spans) + 1 // +1 for newline
		}
		e.cy = len(e.lines) - 1
		e.cx = len(e.curRunes())
		e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
		return nil

	case jumpByteOffset:
		eolLen := len(e.eol)
		if eolLen == 0 {
			eolLen = 1
		}
		rem := target.offset
		for y, line := range e.lines {
			lineBytes, err := encodeText(line, e.encoding)
			if err != nil {
				lineBytes = []byte(line)
			}
			if rem <= len(lineBytes) {
				// Map byte offset within line to rune index via decoded prefix.
				prefix := decodeBytes(lineBytes[:rem], e.encoding)
				e.cy = y
				e.cx = snapRuneIndexToGrapheme(line, utf8.RuneCountInString(prefix))
				e.clampCursor()
				e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
				e.status = fmt.Sprintf("Byte 0x%X (Ln %s, Col %s)", target.offset, e.formatNumber(e.cy+1), e.formatNumber(graphemeColumnCount(e.lines[e.cy], e.cx)+1))
				return nil
			}
			rem -= len(lineBytes) + eolLen
		}
		e.cy = len(e.lines) - 1
		e.cx = len(e.curRunes())
		e.prefCol = visualColumnForLine(e.lines[e.cy], e.cx)
		return nil
	}
	return nil
}
