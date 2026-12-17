package shell

import (
	"context"
	"strings"

	"github.com/alecthomas/chroma/v2"
	"github.com/alecthomas/chroma/v2/lexers"
	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
	"github.com/mavity/rusticated/kabibi/ui/widgets"
)

const (
	defaultPromptMaxLines       = 6
	defaultPromptMaxScreenRatio = 0.75
)

// PromptInputOptions configures a PromptInput widget.
type PromptInputOptions struct {
	// Prompt returns the current prompt prefix string (e.g. "፧" or a dynamic path/status prompt).
	// Defaults to returning "፧" when nil.
	Prompt func() string

	// MaxLines caps the maximum number of visual rows the input may expand to (defaults to 6).
	MaxLines int

	// MaxScreenRatio caps the visual height as a fraction of the available screen height (defaults to 0.75).
	MaxScreenRatio float64

	// StyleInput returns one terminal style per input rune. Nil styles use terminal defaults.
	StyleInput func(value string) []terminal.Style

	// Complete returns candidates for the current input and rune cursor position.
	Complete func(value string, cursor int) []completionCandidate
}

// PromptInput wraps widgets.TextInput with shell prompt defaults, syntax styling,
// and completion adapter.
type PromptInput struct {
	*widgets.TextInput
}

// NewPromptInput creates a new PromptInput widget with the given options.
func NewPromptInput(opts PromptInputOptions) *PromptInput {
	promptFn := opts.Prompt
	if promptFn == nil {
		promptFn = func() string { return "፧" }
	}
	maxLines := opts.MaxLines
	if maxLines <= 0 {
		maxLines = defaultPromptMaxLines
	}
	ratio := opts.MaxScreenRatio
	if ratio <= 0 || ratio > 1.0 {
		ratio = defaultPromptMaxScreenRatio
	}
	var completeFn widgets.CompleteCandidatesFunc
	if opts.Complete != nil {
		complete := opts.Complete
		completeFn = func(_ context.Context, req widgets.CompletionRequest) []widgets.CompletionCandidate {
			return complete(req.Value, req.Cursor)
		}
	}
	defaultStyle := terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault)
	return &PromptInput{
		TextInput: widgets.NewTextInput(widgets.TextInputOptions{
			Prompt:             promptFn,
			StyleInput:         opts.StyleInput,
			CompleteCandidates: completeFn,
			MaxLines:           maxLines,
			MaxScreenRatio:     ratio,
			AllowPaste:         true,
			AllowNewlines:      true,
			CtrlAHome:          true,
			Styles: widgets.TextInputStyles{
				Text:       defaultStyle,
				Focused:    defaultStyle,
				Background: defaultStyle,
			},
		}),
	}
}

func (p *PromptInput) Measure(c ui.Constraints) ui.Size {
	if p == nil || p.TextInput == nil {
		return ui.Size{}
	}
	if c.MaxW <= 0 {
		c.MaxW = 80
	}
	return p.TextInput.Measure(c)
}

func (p *PromptInput) Render(rect ui.Rect, ctx ui.RenderContext) string {
	if p == nil || p.TextInput == nil {
		return ""
	}
	if rect.W <= 0 {
		rect.W = 80
	}
	if rect.H <= 0 {
		rect.H = 24
	}
	return p.TextInput.Render(rect, ctx)
}

// visualLayout holds the wrapped visual rows and cursor coordinates for a given width.
type visualLayout struct {
	rows       [][]terminal.Cell
	softWraps  []bool
	cursorX    int
	cursorY    int
	totalLines int
	inputCells []inputCell
}

type inputCell struct {
	x, y, width int
}

var bashInputLexer = lexers.Get("bash")

var (
	bashKeywordStyle  = terminal.NewStyle(0x5B82A6, 0, terminal.CharResetBackgroundDefault)
	bashStringStyle   = terminal.NewStyle(0x5E8C6A, 0, terminal.CharResetBackgroundDefault)
	bashNumberStyle   = terminal.NewStyle(0xA67C52, 0, terminal.CharResetBackgroundDefault)
	bashOperatorStyle = terminal.NewStyle(0x856B9E, 0, terminal.CharResetBackgroundDefault)
	bashCommentStyle  = terminal.NewStyle(0x76808A, 0, terminal.CharResetBackgroundDefault)
)

func bashInputStyles(value string) []terminal.Style {
	runeCount := len([]rune(value))
	styles := make([]terminal.Style, runeCount)
	defaultStyle := terminal.NewStyle(
		0,
		0,
		terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault|terminal.CharBold,
	)
	for i := range styles {
		styles[i] = defaultStyle
	}
	if bashInputLexer == nil {
		return styles
	}
	iter, err := bashInputLexer.Tokenise(nil, value)
	if err != nil {
		return styles
	}
	runeOffset := 0
	for _, token := range iter.Tokens() {
		style := defaultStyle
		switch {
		case token.Type.InCategory(chroma.Comment):
			style = bashCommentStyle
		case token.Type.InCategory(chroma.Keyword), token.Type == chroma.NameBuiltin:
			style = bashKeywordStyle
		case token.Type.InSubCategory(chroma.LiteralString):
			style = bashStringStyle
		case token.Type.InSubCategory(chroma.LiteralNumber),
			strings.Contains(strings.ToLower(token.Type.String()), "variable"):
			style = bashNumberStyle
		case token.Type.InCategory(chroma.Operator), token.Type.InCategory(chroma.Punctuation):
			style = bashOperatorStyle
		}
		style = style.AddAttribute(terminal.CharBold)
		for range token.Value {
			if runeOffset < len(styles) {
				styles[runeOffset] = style
			}
			runeOffset++
		}
	}
	return styles
}

func aiPromptStyles(value string) []terminal.Style {
	style := terminal.NewStyle(
		0,
		0,
		terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault|
			terminal.CharBold|terminal.CharItalic,
	)
	styles := make([]terminal.Style, len([]rune(value)))
	for i := range styles {
		styles[i] = style
	}
	return styles
}

func runeCellWidth(r rune) int {
	w := runewidth.RuneWidth(r)
	if w <= 0 {
		return 1
	}
	return w
}

// buildVisualLayout lays out prompt + input runes into wrapped rows of width W
// and computes the exact visual (cursorX, cursorY) cell coordinates.
func buildVisualLayout(prompt, value string, cursorPos, width int, inputStyles []terminal.Style) visualLayout {
	if width <= 0 {
		width = 80
	}

	style := terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault)
	blank := terminal.Cell{Grapheme: " ", Style: style}

	newRow := func() []terminal.Cell {
		r := make([]terminal.Cell, width)
		for i := range r {
			r[i] = blank
		}
		return r
	}

	rows := [][]terminal.Cell{newRow()}
	softWraps := []bool{false}
	col := 0
	row := 0

	advanceWrap := func() {
		softWraps[row] = true
		rows = append(rows, newRow())
		softWraps = append(softWraps, false)
		row++
		col = 0
	}

	putRune := func(r rune, runeStyle terminal.Style) inputCell {
		if r == '\n' {
			rows = append(rows, newRow())
			softWraps = append(softWraps, false)
			row++
			col = 0
			return inputCell{y: row}
		}
		rw := runeCellWidth(r)
		if rw > width {
			rw = 1
		}
		if col+rw > width {
			advanceWrap()
		}
		position := inputCell{x: col, y: row, width: rw}
		rows[row][col] = terminal.Cell{
			Grapheme: string(r),
			Style:    runeStyle,
		}
		for k := 1; k < rw && col+k < width; k++ {
			rows[row][col+k] = terminal.Cell{
				Grapheme: "",
				Style:    runeStyle,
			}
		}
		col += rw
		return position
	}

	for _, r := range prompt {
		putRune(r, style)
	}

	valRunes := []rune(value)
	if cursorPos < 0 {
		cursorPos = 0
	}
	if cursorPos > len(valRunes) {
		cursorPos = len(valRunes)
	}

	cursorX, cursorY := -1, -1
	inputCells := make([]inputCell, 0, len(valRunes))

	for i, r := range valRunes {
		if i == cursorPos {
			rw := runeCellWidth(r)
			if rw > width {
				rw = 1
			}
			if col+rw > width {
				advanceWrap()
			}
			cursorX = col
			cursorY = row
		}
		runeStyle := style
		if i < len(inputStyles) {
			runeStyle = inputStyles[i]
		}
		inputCells = append(inputCells, putRune(r, runeStyle))
	}

	if cursorPos == len(valRunes) {
		// When the cursor sits at the end of the input and the current row is
		// completely full (col == width), wrap onto a new visual row so the
		// cursor sits at column 0 of the next line and the user sees where the
		// next character will appear.
		if col >= width {
			advanceWrap()
		}
		cursorX = col
		cursorY = row
	}

	if cursorX < 0 {
		cursorX = 0
		cursorY = 0
	}
	if cursorX >= width {
		cursorX = width - 1
	}

	return visualLayout{
		rows:       rows,
		softWraps:  softWraps,
		cursorX:    cursorX,
		cursorY:    cursorY,
		totalLines: len(rows),
		inputCells: inputCells,
	}
}
