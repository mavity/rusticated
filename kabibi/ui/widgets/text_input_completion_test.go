package widgets

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func extractRowString(buf terminal.CellBuf, row int) string {
	var b strings.Builder
	for x := 0; x < buf.Width; x++ {
		g := buf.Get(x, row).Grapheme
		if g == "" {
			continue
		}
		b.WriteString(g)
	}
	return strings.TrimRight(b.String(), " ")
}

func TestTextInputWordNavigationSelectionAndDeletion(t *testing.T) {
	in := NewTextInput(TextInputOptions{Value: "alpha beta gamma"})

	// Ctrl+Left / Ctrl+Right word jumps
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModCtrl}) {
		t.Fatal("ctrl+left not handled")
	}
	if got, want := in.CursorPos(), len([]rune("alpha beta ")); got != want {
		t.Fatalf("after ctrl+left cursor = %d, want %d", got, want)
	}
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyRight, Mod: input.ModCtrl}) {
		t.Fatal("ctrl+right not handled")
	}
	if got, want := in.CursorPos(), len([]rune("alpha beta gamma")); got != want {
		t.Fatalf("after ctrl+right cursor = %d, want %d", got, want)
	}

	// Ctrl+Shift+Left selects previous word
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModCtrl | input.ModShift}) {
		t.Fatal("ctrl+shift+left not handled")
	}
	if got, want := in.SelectedText(), "gamma"; got != want {
		t.Fatalf("SelectedText() = %q, want %q", got, want)
	}

	// Ctrl+C copies selection, Ctrl+V replaces it
	if !in.HandleEvent(input.KeyPressEvent{Code: 'c', Mod: input.ModCtrl}) {
		t.Fatal("ctrl+c with selection not handled")
	}
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyBackspace, Mod: input.ModCtrl}) {
		t.Fatal("ctrl+backspace not handled")
	}
	if got, want := in.Value(), "alpha beta "; got != want {
		t.Fatalf("after ctrl+backspace on selection Value() = %q, want %q", got, want)
	}

	// Ctrl+Backspace deletes previous word when no selection
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyBackspace, Mod: input.ModCtrl}) {
		t.Fatal("ctrl+backspace not handled")
	}
	if got, want := in.Value(), "alpha "; got != want {
		t.Fatalf("after second ctrl+backspace Value() = %q, want %q", got, want)
	}

	// Ctrl+Delete deletes next word
	in.SetCursorPos(0)
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyDelete, Mod: input.ModCtrl}) {
		t.Fatal("ctrl+delete not handled")
	}
	if got, want := in.Value(), " "; got != want {
		t.Fatalf("after ctrl+delete Value() = %q, want %q", got, want)
	}
}

func TestTextInputMacOSShortcutsAndClipboard(t *testing.T) {
	in := NewTextInput(TextInputOptions{Value: "one two three", AllowPaste: true, CtrlAHome: true})

	// Option+Left / Option+Shift+Left
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModAlt}) {
		t.Fatal("alt+left not handled")
	}
	if got, want := in.CursorPos(), len([]rune("one two ")); got != want {
		t.Fatalf("after alt+left cursor = %d, want %d", got, want)
	}
	if !in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModAlt | input.ModShift}) {
		t.Fatal("alt+shift+left not handled")
	}
	if got, want := in.SelectedText(), "two "; got != want {
		t.Fatalf("SelectedText() = %q, want %q", got, want)
	}

	// Cmd+X / Cmd+V (ModSuper)
	if !in.HandleEvent(input.KeyPressEvent{Code: 'x', Mod: input.ModSuper}) {
		t.Fatal("super+x not handled")
	}
	if got, want := in.Value(), "one three"; got != want {
		t.Fatalf("after super+x Value() = %q, want %q", got, want)
	}
	if !in.HandleEvent(input.KeyPressEvent{Code: 'v', Mod: input.ModMeta}) {
		t.Fatal("meta+v not handled")
	}
	if got, want := in.Value(), "one two three"; got != want {
		t.Fatalf("after meta+v Value() = %q, want %q", got, want)
	}

	// Ctrl+A moves to Home when CtrlAHome is true; Cmd+A selects all
	in.HandleEvent(input.KeyPressEvent{Code: 'a', Mod: input.ModCtrl})
	if in.CursorPos() != 0 || in.HasSelection() {
		t.Fatalf("ctrl+a with CtrlAHome=true: cursor=%d, hasSelection=%v", in.CursorPos(), in.HasSelection())
	}
	in.HandleEvent(input.KeyPressEvent{Code: 'a', Mod: input.ModSuper})
	if got, want := in.SelectedText(), "one two three"; got != want {
		t.Fatalf("super+a SelectedText() = %q, want %q", got, want)
	}

	// Cmd+Right + Cmd+Backspace kills to start
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyRight, Mod: input.ModSuper})
	if got, want := in.CursorPos(), len([]rune("one two three")); got != want {
		t.Fatalf("super+right cursor = %d, want %d", got, want)
	}
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyBackspace, Mod: input.ModSuper})
	if in.Value() != "" {
		t.Fatalf("super+backspace Value() = %q, want empty", in.Value())
	}
}

func TestTextInputCallbacksAndCtrlCWithSelection(t *testing.T) {
	submitted := ""
	interrupted := 0
	in := NewTextInput(TextInputOptions{
		Value:       "hello world",
		OnSubmit:    func(v string) { submitted = v },
		OnInterrupt: func() { interrupted++ },
	})
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModShift})
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModShift})
	if !in.HandleEvent(input.KeyPressEvent{Code: 'c', Mod: input.ModCtrl}) {
		t.Fatal("ctrl+c with selection not handled")
	}
	if interrupted != 0 {
		t.Fatalf("ctrl+c with selection triggered OnInterrupt")
	}
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyRight})
	in.HandleEvent(input.KeyPressEvent{Code: 'c', Mod: input.ModCtrl})
	if interrupted != 1 {
		t.Fatalf("ctrl+c without selection interrupted=%d, want 1", interrupted)
	}
	in.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter})
	if submitted != "hello world" {
		t.Fatalf("submitted = %q, want %q", submitted, "hello world")
	}
}

func TestTextInputPureCompletionCancelsStaleContext(t *testing.T) {
	canceled := make(chan struct{})
	started := make(chan struct{})
	var dispatches []func()

	in := NewTextInput(TextInputOptions{
		CompleteCandidates: func(ctx context.Context, req CompletionRequest) []CompletionCandidate {
			if req.Value == "git " {
				close(started)
				<-ctx.Done()
				close(canceled)
				return nil
			}
			return []CompletionCandidate{
				{Display: "status", Insert: "atus", Space: true},
				{Display: "stash", Insert: "ash", Space: true},
			}
		},
	})
	in.Render(ui.Rect{W: 40, H: 4}, ui.RenderContext{
		Dispatch: func(fn func()) { dispatches = append(dispatches, fn) },
	})
	in.SetValue("git ")
	if !in.RequestCompletion() {
		t.Fatal("RequestCompletion() returned false")
	}
	<-started
	in.SetValue("git st")
	select {
	case <-canceled:
	case <-time.After(time.Second):
		t.Fatal("stale completion context was not canceled on edit")
	}
}

func TestCompletionMenuSelectedStyle(t *testing.T) {
	state := &completionState{
		candidates: []CompletionCandidate{
			{Display: "status"},
			{Display: "stash"},
		},
		active:   true,
		selected: 1,
	}
	buf := ui.NewCellBuf(20, 1)
	renderCompletionMenu(&buf, 0, state)

	unselected := buf.Get(0, 0).Style
	if unselected.Foreground() != 0x808080 || unselected.HasAttribute(terminal.CharUnderline) {
		t.Fatalf("unselected hint style = %#v, want gray without underline", unselected)
	}
	selected := buf.Get(8, 0).Style
	if !selected.HasAttribute(terminal.CharResetForegroundDefault) ||
		!selected.HasAttribute(terminal.CharUnderline) {
		t.Fatalf("selected hint style = %#v, want default foreground with underline", selected)
	}
}

func TestCompletionMenuShowsAvailableDescription(t *testing.T) {
	state := &completionState{
		candidates: []CompletionCandidate{
			{Display: "/settings", Description: "Open settings"},
		},
		speculative: true,
		selected:    -1,
	}
	if !completionHasMenu(state) {
		t.Fatal("single described candidate did not reserve the hint row")
	}
	buf := ui.NewCellBuf(40, 1)
	renderCompletionMenu(&buf, 0, state)
	if got := extractRowString(buf, 0); !strings.Contains(got, "/settings  Open settings") {
		t.Fatalf("completion row = %q, want command and description", got)
	}
}

func TestCompletionMenuScrollsWithDirectionalPeeks(t *testing.T) {
	candidates := []CompletionCandidate{
		{Display: "one"},
		{Display: "two"},
		{Display: "three"},
		{Display: "four"},
	}
	rightOffset := completionMenuScrollOffset(candidates, 2, 1, 0, 12)
	if rightOffset != 7 {
		t.Fatalf("rightward scroll offset = %d, want 7", rightOffset)
	}
	rightState := &completionState{
		candidates:   candidates,
		active:       true,
		selected:     2,
		scrollOffset: rightOffset,
	}
	rightBuf := ui.NewCellBuf(12, 1)
	renderCompletionMenu(&rightBuf, 0, rightState)
	if got, want := extractRowString(rightBuf, 0), "o  three  fo"; got != want {
		t.Fatalf("rightward menu = %q, want %q", got, want)
	}

	leftOffset := completionMenuScrollOffset(candidates, 1, -1, rightOffset, 12)
	if leftOffset != 1 {
		t.Fatalf("leftward scroll offset = %d, want 1", leftOffset)
	}
	leftState := &completionState{
		candidates:   candidates,
		active:       true,
		selected:     1,
		scrollOffset: leftOffset,
	}
	leftBuf := ui.NewCellBuf(12, 1)
	renderCompletionMenu(&leftBuf, 0, leftState)
	if got, want := extractRowString(leftBuf, 0), "ne  two  thr"; got != want {
		t.Fatalf("leftward menu = %q, want %q", got, want)
	}
}

func TestCompletionMenuDoesNotOverscrollAtEndOrForOversizedItem(t *testing.T) {
	candidates := []CompletionCandidate{
		{Display: "one"},
		{Display: "two"},
		{Display: "three"},
	}
	if got := completionMenuScrollOffset(candidates, 0, 1, 0, 8); got != 0 {
		t.Fatalf("visible first item scrolled to %d, want 0", got)
	}
	lastOffset := completionMenuScrollOffset(candidates, 2, 1, 0, 8)
	if lastOffset != 7 {
		t.Fatalf("last-item scroll offset = %d, want 7", lastOffset)
	}
	lastState := &completionState{
		candidates:   candidates,
		active:       true,
		selected:     2,
		scrollOffset: lastOffset,
	}
	lastBuf := ui.NewCellBuf(8, 1)
	renderCompletionMenu(&lastBuf, 0, lastState)
	if got, want := extractRowString(lastBuf, 0), "o  three"; got != want {
		t.Fatalf("last-item menu = %q, want %q", got, want)
	}

	oversized := []CompletionCandidate{
		{Display: "longcandidate"},
		{Display: "next"},
	}
	oversizedOffset := completionMenuScrollOffset(oversized, 0, 1, 0, 8)
	if oversizedOffset != 0 {
		t.Fatalf("oversized-item offset = %d, want 0", oversizedOffset)
	}
	oversizedState := &completionState{
		candidates:   oversized,
		active:       true,
		selected:     0,
		scrollOffset: oversizedOffset,
	}
	oversizedBuf := ui.NewCellBuf(8, 1)
	renderCompletionMenu(&oversizedBuf, 0, oversizedState)
	if got, want := extractRowString(oversizedBuf, 0), "longcand"; got != want {
		t.Fatalf("oversized-item menu = %q, want %q", got, want)
	}
}

func TestCompletionMenuPeekingPreservesWideCharacters(t *testing.T) {
	candidates := []CompletionCandidate{
		{Display: "one"},
		{Display: "two"},
		{Display: "three"},
		{Display: "界界"},
	}
	offset := completionMenuScrollOffset(candidates, 2, 1, 0, 14)
	if offset != 7 {
		t.Fatalf("wide-character scroll offset = %d, want 7", offset)
	}
	state := &completionState{
		candidates:   candidates,
		active:       true,
		selected:     2,
		scrollOffset: offset,
	}
	buf := ui.NewCellBuf(14, 1)
	renderCompletionMenu(&buf, 0, state)
	if got, want := extractRowString(buf, 0), "o  three  界界"; got != want {
		t.Fatalf("wide-character menu = %q, want %q", got, want)
	}
}

func TestTextInputRenderScrollsActiveCompletionMenu(t *testing.T) {
	in := NewTextInput(TextInputOptions{})
	in.SetValue("git st")
	in.completion = &completionState{
		candidates: []CompletionCandidate{
			{Display: "one"},
			{Display: "two"},
			{Display: "three"},
			{Display: "four"},
		},
		active:          true,
		selected:        2,
		scrollDirection: 1,
	}

	rendered := in.Render(ui.Rect{W: 12, H: 4}, ui.RenderContext{})
	buf, _ := renderWidgetANSIForTest(t, rendered, 12, 4)
	if got, want := extractRowString(buf, 1), "o  three  fo"; got != want {
		t.Fatalf("rendered completion row = %q, want %q", got, want)
	}
	if in.completion.scrollOffset != 7 {
		t.Fatalf("render stored scroll offset = %d, want 7", in.completion.scrollOffset)
	}
}

func TestTextInputClipboardFallbackAndOSC52WhenSystemWriteFails(t *testing.T) {
	origWrite := writeSystemClipboard
	defer func() {
		writeSystemClipboard = origWrite
		clipboardMu.Lock()
		clipboardFallback = ""
		clipboardWriteOK = true
		clipboardMu.Unlock()
	}()
	writeSystemClipboard = func(string) error { return errors.New("no system clipboard") }

	var osc52Copied []string
	in := NewTextInput(TextInputOptions{Value: "hello world", AllowPaste: true})
	in.Render(ui.Rect{W: 40, H: 1}, ui.RenderContext{
		CopyToClipboard: func(s string) { osc52Copied = append(osc52Copied, s) },
	})

	in.HandleEvent(input.KeyPressEvent{Code: input.KeyLeft, Mod: input.ModCtrl | input.ModShift})
	if !in.HandleEvent(input.KeyPressEvent{Code: 'x', Mod: input.ModCtrl}) {
		t.Fatal("ctrl+x not handled")
	}
	if got, want := in.Value(), "hello "; got != want {
		t.Fatalf("after ctrl+x Value() = %q, want %q", got, want)
	}
	if len(osc52Copied) != 1 || osc52Copied[0] != "world" {
		t.Fatalf("OSC 52 copied = %#v, want [\"world\"]", osc52Copied)
	}
	in.HandleEvent(input.KeyPressEvent{Code: 'v', Mod: input.ModCtrl})
	if got, want := in.Value(), "hello world"; got != want {
		t.Fatalf("after ctrl+v Value() = %q, want %q", got, want)
	}
}
