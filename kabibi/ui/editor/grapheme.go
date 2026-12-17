package editor

import (
	"strings"
	"unicode/utf8"

	"github.com/rivo/uniseg"
)

type graphemeSpan struct {
	text      string
	runeStart int
	runeEnd   int
	width     int
}

func graphemeWidth(g string) int {
	if g == "" {
		return 0
	}
	w := uniseg.StringWidth(g)
	if w < 1 {
		return 1
	}
	return w
}

func runeCellWidth(r rune) int {
	return graphemeWidth(string(r))
}

func stringDisplayWidth(s string) int {
	return uniseg.StringWidth(s)
}

func truncateStringToWidth(s string, maxWidth int) string {
	if maxWidth <= 0 {
		return ""
	}
	if uniseg.StringWidth(s) <= maxWidth {
		return s
	}
	effectiveWidth := maxWidth - 1
	if effectiveWidth <= 0 {
		return ""
	}
	width := 0
	var b strings.Builder
	gr := uniseg.NewGraphemes(s)
	for gr.Next() {
		cluster := gr.Str()
		w := graphemeWidth(cluster)
		if width+w > effectiveWidth {
			break
		}
		b.WriteString(cluster)
		width += w
	}
	return strings.TrimRight(b.String(), " ")
}

func splitGraphemeSpans(s string) []graphemeSpan {
	if s == "" {
		return nil
	}
	spans := make([]graphemeSpan, 0, len(s))
	gr := uniseg.NewGraphemes(s)
	runePos := 0
	for gr.Next() {
		cluster := gr.Str()
		rc := utf8.RuneCountInString(cluster)
		w := 1
		if cluster != "\t" {
			w = graphemeWidth(cluster)
		}
		spans = append(spans, graphemeSpan{
			text:      cluster,
			runeStart: runePos,
			runeEnd:   runePos + rc,
			width:     w,
		})
		runePos += rc
	}
	return spans
}

func snapRuneIndexToGrapheme(s string, idx int) int {
	if idx <= 0 {
		return 0
	}
	spans := splitGraphemeSpans(s)
	if len(spans) == 0 {
		return 0
	}
	for _, sp := range spans {
		if idx <= sp.runeStart {
			return sp.runeStart
		}
		if idx < sp.runeEnd {
			return sp.runeStart
		}
	}
	return spans[len(spans)-1].runeEnd
}

func prevGraphemeRuneIndex(s string, idx int) int {
	if idx <= 0 {
		return 0
	}
	spans := splitGraphemeSpans(s)
	prev := 0
	for _, sp := range spans {
		if sp.runeStart >= idx {
			return prev
		}
		prev = sp.runeStart
	}
	return prev
}

func nextGraphemeRuneIndex(s string, idx int) int {
	spans := splitGraphemeSpans(s)
	if len(spans) == 0 {
		return 0
	}
	for _, sp := range spans {
		if sp.runeEnd > idx {
			return sp.runeEnd
		}
	}
	return spans[len(spans)-1].runeEnd
}

func graphemeColumnCount(s string, runeIdx int) int {
	if runeIdx <= 0 || s == "" {
		return 0
	}
	spans := splitGraphemeSpans(s)
	count := 0
	for _, sp := range spans {
		if sp.runeStart >= runeIdx {
			break
		}
		count++
	}
	return count
}

func runeIndexForGraphemeCol(s string, col int) int {
	if col <= 0 || s == "" {
		return 0
	}
	spans := splitGraphemeSpans(s)
	if col >= len(spans) {
		return utf8.RuneCountInString(s)
	}
	return spans[col].runeStart
}

func visualColumnForLine(s string, runeIdx int) int {
	if runeIdx <= 0 || s == "" {
		return 0
	}
	col := 0
	for _, sp := range splitGraphemeSpans(s) {
		if sp.runeStart >= runeIdx {
			break
		}
		if sp.text == "\t" {
			col += editorTabWidth - (col % editorTabWidth)
		} else {
			col += sp.width
		}
	}
	return col
}

func visualColumn(runes []rune, idx int) int {
	return visualColumnForLine(string(runes), idx)
}

func runeIndexForVisualCol(s string, targetCol int) int {
	if targetCol <= 0 || s == "" {
		return 0
	}
	col := 0
	spans := splitGraphemeSpans(s)
	for _, sp := range spans {
		w := sp.width
		if sp.text == "\t" {
			w = editorTabWidth - (col % editorTabWidth)
		}
		if col+w > targetCol {
			return sp.runeStart
		}
		col += w
	}
	if len(spans) == 0 {
		return 0
	}
	return spans[len(spans)-1].runeEnd
}
