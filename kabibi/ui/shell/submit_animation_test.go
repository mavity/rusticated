package shell

import (
	"bytes"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func TestSubmittedCommandRetainsSyntaxStylesInPlume(t *testing.T) {
	input := `echo "hello"`
	block := CommandBlock{
		Kind:        BlockCommand,
		Source:      SourceUserShell,
		Prompt:      "$ ",
		Input:       input,
		inputStyles: bashInputStyles(input),
		Output:      bytes.Buffer{},
		Status:      StatusSuccess,
	}

	buf := renderBlockCached(&block, 40)
	if !buf.Get(2, 0).Style.HasAttribute(terminal.CharBold) {
		t.Error("submitted command keyword is not bold")
	}
	if got := buf.Get(2, 0).Style.Foreground(); got != bashKeywordStyle.Foreground() {
		t.Errorf("submitted command keyword color = #%06X, want #%06X", got, bashKeywordStyle.Foreground())
	}
	hello := len([]rune(`$ echo "`))
	if got := buf.Get(hello, 0).Style.Foreground(); got != bashStringStyle.Foreground() {
		t.Errorf("submitted string color = #%06X, want #%06X", got, bashStringStyle.Foreground())
	}
}

func TestSubmittedAIPromptRetainsBoldItalicInHistoryAndToolSplit(t *testing.T) {
	sh := New(ShellOptions{AIRunner: &fakeAIRunner{}})
	defer sh.Close()

	const prompt = "Name a bridge in Paris"
	styles := sh.styleInput(prompt)
	if len(styles) != len([]rune(prompt)) {
		t.Fatalf("AI prompt style count = %d, want %d", len(styles), len([]rune(prompt)))
	}

	assertPromptStyle := func(t *testing.T, buf terminal.CellBuf) {
		t.Helper()
		style := buf.Get(visualWidth("፧"), 0).Style
		if !style.HasAttribute(terminal.CharBold) || !style.HasAttribute(terminal.CharItalic) {
			t.Fatalf("AI prompt style = %#x, want bold italic", style.Attributes())
		}
	}

	block := CommandBlock{
		Kind:        BlockAITurn,
		Source:      SourceUserShell,
		Prompt:      "፧",
		Input:       prompt,
		inputStyles: styles,
		Status:      StatusSuccess,
	}
	assertPromptStyle(t, renderBlockCached(&block, 80))

	sh.mu.Lock()
	sh.blocks = []CommandBlock{
		block,
		{
			Kind:              BlockAITurn,
			Source:            SourceAITool,
			aiTurnParentIndex: 0,
			hasAITurnParent:   true,
			Status:            StatusSuccess,
		},
	}
	splitBlocks, _ := sh.renderStackBlocksLocked(80)
	sh.mu.Unlock()

	if len(splitBlocks) != 2 {
		t.Fatalf("rendered AI prompt/tool blocks = %d, want 2", len(splitBlocks))
	}
	assertPromptStyle(t, splitBlocks[0])
}

func TestInteractiveShellCommandIsStyledWithoutAnimatingProgrammaticExecution(t *testing.T) {
	sh := New(ShellOptions{Prompt: "$ "})
	defer sh.Close()

	sh.ExecuteLine(`echo "hello"`)

	sh.mu.Lock()
	defer sh.mu.Unlock()
	block := &sh.blocks[len(sh.blocks)-1]
	if block.submitAnim != nil {
		t.Fatal("programmatic ExecuteLine unexpectedly started the interactive submission animation")
	}
	buf := renderBlockCached(block, 40)
	promptWidth := visualWidth(ansiRegex.ReplaceAllString(block.Prompt, ""))
	if got := buf.Get(promptWidth, 0).Style.Foreground(); got != bashKeywordStyle.Foreground() {
		t.Errorf("live command keyword color = #%06X, want #%06X", got, bashKeywordStyle.Foreground())
	}
	stringOffset := promptWidth + len([]rune(`echo "`))
	if got := buf.Get(stringOffset, 0).Style.Foreground(); got != bashStringStyle.Foreground() {
		t.Errorf("live command string color = #%06X, want #%06X", got, bashStringStyle.Foreground())
	}
}

func TestNodeVersionReturnsToInteractivePrompt(t *testing.T) {
	if _, err := exec.LookPath("node"); err != nil {
		t.Skipf("node is not available: %v", err)
	}

	sh := New(ShellOptions{})
	defer sh.Close()
	sh.input.SetValue("node --version")
	if !sh.handleKeyEvent(input.KeyPressEvent{Code: input.KeyEnter}) {
		t.Fatal("Enter did not submit node --version")
	}

	deadline := time.Now().Add(5 * time.Second)
	for sh.IsRunning() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if sh.IsRunning() {
		blocks := sh.Blocks()
		output := blocks[len(blocks)-1].Output.String()
		sh.Close()
		t.Fatalf("node --version did not return to the prompt; output=%q", output)
	}

	blocks := sh.Blocks()
	if output := blocks[len(blocks)-1].Output.String(); !strings.Contains(output, "v") {
		t.Fatalf("node --version output = %q, want a version string", output)
	}
	sh.mu.Lock()
	animationActive := sh.blocks[len(sh.blocks)-1].submitAnim != nil
	sh.mu.Unlock()
	if animationActive {
		t.Fatal("submission animation remained active after command completion")
	}
}

func TestCommandOutputStopsSubmissionAnimationImmediately(t *testing.T) {
	if _, err := exec.LookPath("node"); err != nil {
		t.Skipf("node is not available: %v", err)
	}

	sh := New(ShellOptions{})
	defer sh.Close()
	sh.SetInput(`node -e "setTimeout(function(){console.log('ready'); setTimeout(function(){},10000)},100)"`)
	if !sh.handleKeyEvent(input.KeyPressEvent{Code: input.KeyEnter}) {
		t.Fatal("Enter did not submit the test command")
	}

	var lastOutput string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		blocks := sh.Blocks()
		if len(blocks) > 0 {
			lastOutput = blocks[len(blocks)-1].Output.String()
			if strings.Contains(lastOutput, "ready") {
				break
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !strings.Contains(lastOutput, "ready") {
		t.Fatalf("command did not produce expected output: %q", lastOutput)
	}

	sh.mu.Lock()
	block := &sh.blocks[len(sh.blocks)-1]
	animationActive := block.submitAnim != nil
	blockSnapshot := *block
	cancel := sh.activeCancel
	done := sh.doneCh
	sh.mu.Unlock()
	if animationActive {
		t.Fatal("submission animation continued after command output arrived")
	}
	buf := renderBlockCached(&blockSnapshot, 80)
	promptWidth := visualWidth(ansiRegex.ReplaceAllString(blockSnapshot.Prompt, ""))
	style := buf.Get(promptWidth, 0).Style
	if len(blockSnapshot.inputStyles) == 0 {
		t.Fatal("submitted command did not retain syntax styles")
	}
	if got, want := style.Foreground(), blockSnapshot.inputStyles[0].Foreground(); got != want {
		t.Fatalf("stopped animation command foreground = #%06X, want syntax color #%06X", got, want)
	}
	if !style.HasAttribute(terminal.CharResetBackgroundDefault) {
		t.Fatal("stopped animation command background was not reset to the terminal default")
	}
	if cancel == nil || done == nil {
		t.Fatal("command unexpectedly ended before the silent-running interval was checked")
	}

	cancel()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("command did not stop after cancellation")
	}
}

func TestCommandSubmitAnimationTickerStopsAfterOneCycle(t *testing.T) {
	sh := New(ShellOptions{})
	defer sh.Close()

	animation := &commandSubmitAnimation{startedAt: time.Now()}
	sh.mu.Lock()
	sh.blocks = append(sh.blocks, CommandBlock{
		Kind:       BlockCommand,
		Input:      "echo done",
		submitAnim: animation,
	})
	blockIdx := len(sh.blocks) - 1
	sh.mu.Unlock()

	done := make(chan struct{})
	go func() {
		sh.runCommandSubmitAnimation(blockIdx, animation)
		close(done)
	}()
	time.Sleep(50 * time.Millisecond)

	sh.mu.Lock()
	stillRunning := sh.blocks[blockIdx].submitAnim == animation
	sh.mu.Unlock()
	if !stillRunning {
		t.Fatal("submission animation stopped before completing its first cycle")
	}

	select {
	case <-done:
	case <-time.After(2 * submitAnimationDuration):
		t.Fatal("submission animation continued after its first cycle")
	}

	sh.mu.Lock()
	stillRunning = sh.blocks[blockIdx].submitAnim == animation
	sh.mu.Unlock()
	if stillRunning {
		t.Fatal("submission animation remained active after its first cycle")
	}
}

func TestCommandSubmitAnimationTickerStopsWhenOutputArrives(t *testing.T) {
	sh := New(ShellOptions{})
	defer sh.Close()

	animation := &commandSubmitAnimation{startedAt: time.Now()}
	sh.mu.Lock()
	sh.blocks = append(sh.blocks, CommandBlock{
		Kind:       BlockCommand,
		Input:      "echo done",
		submitAnim: animation,
	})
	blockIdx := len(sh.blocks) - 1
	sh.mu.Unlock()

	done := make(chan struct{})
	go func() {
		sh.runCommandSubmitAnimation(blockIdx, animation)
		close(done)
	}()
	time.Sleep(50 * time.Millisecond)
	sh.stopCommandSubmitAnimation(blockIdx)
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("submission animation ticker did not stop after output")
	}
}

func TestSilentCommandCompletionStopsSubmissionAnimation(t *testing.T) {
	if _, err := exec.LookPath("node"); err != nil {
		t.Skipf("node is not available: %v", err)
	}

	sh := New(ShellOptions{})
	defer sh.Close()
	sh.SetInput(`node -e "setTimeout(function(){},100)"`)
	if !sh.handleKeyEvent(input.KeyPressEvent{Code: input.KeyEnter}) {
		t.Fatal("Enter did not submit the silent test command")
	}
	sh.WaitActive()

	sh.mu.Lock()
	block := &sh.blocks[len(sh.blocks)-1]
	blockSnapshot := *block
	animationActive := block.submitAnim != nil
	sh.mu.Unlock()
	if animationActive {
		t.Fatal("submission animation remained active after silent command completion")
	}

	buf := renderBlockCached(&blockSnapshot, 80)
	promptWidth := visualWidth(ansiRegex.ReplaceAllString(blockSnapshot.Prompt, ""))
	style := buf.Get(promptWidth, 0).Style
	if len(blockSnapshot.inputStyles) == 0 {
		t.Fatal("submitted command did not retain syntax styles")
	}
	if got, want := style.Foreground(), blockSnapshot.inputStyles[0].Foreground(); got != want {
		t.Fatalf("completed command foreground = #%06X, want syntax color #%06X", got, want)
	}
	if !style.HasAttribute(terminal.CharResetBackgroundDefault) {
		t.Fatal("completed command background was not reset to the terminal default")
	}
}

func TestCommandSubmitAnimationUsesCellPositionsAndPhases(t *testing.T) {
	const prompt = "$ "
	const input = `echo 你好`
	width := 16
	styles := bashInputStyles(input)
	layout := buildVisualLayout(prompt, input, len([]rune(input)), width, styles)
	if len(layout.inputCells) != len([]rune(input)) {
		t.Fatalf("input cell positions = %d, want %d", len(layout.inputCells), len([]rune(input)))
	}
	if got := layout.inputCells[len(layout.inputCells)-2].width; got != 2 {
		t.Fatalf("wide character cell width = %d, want 2", got)
	}

	startedAt := time.Unix(1, 0)
	theme := ui.Theme{
		DefaultForeground: 0x112233,
		DefaultBackground: 0xDDEEFF,
		HasDefaultFG:      true,
		HasDefaultBG:      true,
	}
	animation := &commandSubmitAnimation{startedAt: startedAt, theme: theme}
	renderAt := func(elapsed time.Duration) terminal.CellBuf {
		buf := terminal.FromANSIString(prompt+input+"\n", width)
		applyCommandInputStyles(&buf, layout.inputCells, styles)
		renderCommandSubmitAnimation(&buf, layout, animation, startedAt.Add(elapsed))
		return buf
	}

	first := layout.inputCells[0]
	last := layout.inputCells[len(layout.inputCells)-1]

	// At 0ms: immediately inverted theme default fg/bg with no syntax coloring across command ± 1 cell.
	inverted := renderAt(0)
	for _, position := range layout.inputCells {
		if position.width <= 0 {
			continue
		}
		st := inverted.Get(position.x, position.y).Style
		if st.Foreground() != theme.DefaultBackground || st.Background() != theme.DefaultForeground {
			t.Fatalf("inverted cell (%d,%d) fg/bg = #%06X/#%06X, want #%06X/#%06X",
				position.x, position.y, st.Foreground(), st.Background(),
				theme.DefaultBackground, theme.DefaultForeground)
		}
		if st.HasAttribute(terminal.CharBold) {
			t.Fatalf("inverted cell (%d,%d) unexpectedly retained CharBold", position.x, position.y)
		}
	}
	for _, x := range []int{first.x - 1, last.x + last.width} {
		st := inverted.Get(x, 0).Style
		if st.Foreground() != theme.DefaultBackground || st.Background() != theme.DefaultForeground {
			t.Fatalf("inverted pad cell (%d,0) fg/bg = #%06X/#%06X, want #%06X/#%06X",
				x, st.Foreground(), st.Background(), theme.DefaultBackground, theme.DefaultForeground)
		}
	}
	if got := inverted.Get(0, 0).Style.Background(); got != 0 {
		t.Fatalf("prompt cell beyond left pad during invert = #%06X, want default", got)
	}
	if after := last.x + last.width + 1; after < width {
		if got := inverted.Get(after, last.y).Style.Background(); got != 0 {
			t.Fatalf("cell after right pad during invert = #%06X, want default", got)
		}
	}
	ansi := terminal.ToANSI(inverted)
	if !strings.Contains(ansi, "\x1b[0m\x1b[K") && !strings.Contains(ansi, "\x1b[49m\x1b[K") {
		t.Fatalf("ANSI output did not reset the background before clearing to end of line: %q", ansi)
	}

	// Part 1 midpoint (125ms of 250ms): halfway from negative (0.0) to near-grey negative (0.40).
	negMid := renderAt(submitAnimationNegativeDuration / 2)
	wantNegMidFG := blendColor(theme.DefaultBackground, theme.DefaultForeground, 0.20)
	wantNegMidBG := blendColor(theme.DefaultForeground, theme.DefaultBackground, 0.20)
	for _, x := range []int{first.x - 1, first.x, last.x, last.x + last.width} {
		st := negMid.Get(x, 0).Style
		if st.Foreground() != wantNegMidFG || st.Background() != wantNegMidBG {
			t.Fatalf("negative-phase cell (%d,0) fg/bg = #%06X/#%06X, want #%06X/#%06X",
				x, st.Foreground(), st.Background(), wantNegMidFG, wantNegMidBG)
		}
		if st.HasAttribute(terminal.CharBold) {
			t.Fatalf("negative-phase cell (%d,0) unexpectedly retained CharBold", x)
		}
	}

	// Part 2 start (250ms): jumps past grey-on-grey to near-grey positive (0.60).
	posStart := renderAt(submitAnimationNegativeDuration)
	wantPosStartFG := blendColor(theme.DefaultBackground, theme.DefaultForeground, submitAnimationNearGreyPositive)
	wantPosStartBG := blendColor(theme.DefaultForeground, theme.DefaultBackground, submitAnimationNearGreyPositive)
	if st := posStart.Get(first.x, first.y).Style; st.Foreground() != wantPosStartFG || st.Background() != wantPosStartBG {
		t.Fatalf("positive-start cell fg/bg = #%06X/#%06X, want #%06X/#%06X",
			st.Foreground(), st.Background(), wantPosStartFG, wantPosStartBG)
	}

	// Part 2 midpoint (525ms): halfway from near-grey positive (0.60) to positive (1.0).
	posMid := renderAt(submitAnimationNegativeDuration + (submitAnimationDuration-submitAnimationNegativeDuration)/2)
	wantPosMidFG := blendColor(theme.DefaultBackground, theme.DefaultForeground, 0.80)
	wantPosMidBG := blendColor(theme.DefaultForeground, theme.DefaultBackground, 0.80)
	if st := posMid.Get(first.x, first.y).Style; st.Foreground() != wantPosMidFG || st.Background() != wantPosMidBG {
		t.Fatalf("positive-mid cell fg/bg = #%06X/#%06X, want #%06X/#%06X",
			st.Foreground(), st.Background(), wantPosMidFG, wantPosMidBG)
	}

	// After animation ends (800ms): original glyphs and syntax styles are preserved.
	finalFrame := renderAt(submitAnimationDuration)
	if got := finalFrame.Get(last.x, last.y).Grapheme; got != "好" {
		t.Fatalf("final glyph = %q, want original input", got)
	}
	if got := finalFrame.Get(first.x, first.y).Style.Foreground(); got != bashKeywordStyle.Foreground() {
		t.Fatalf("final keyword color = #%06X, want #%06X", got, bashKeywordStyle.Foreground())
	}
	if got := finalFrame.Get(0, 0).Style.Background(); got != 0 {
		t.Fatalf("decorative prompt background after animation = #%06X, want default", got)
	}
}

func TestCommandSubmitAnimationUpdatesThemeFromLatestRenderContext(t *testing.T) {
	sh := New(ShellOptions{Prompt: "$ "})
	defer sh.Close()

	// Start animation before OSC 10/11 arrives (fallback black background).
	anim := &commandSubmitAnimation{
		startedAt: time.Now(),
		theme: ui.Theme{
			DefaultForeground: 0xE5E5E5,
			DefaultBackground: 0x000000,
		},
	}
	sh.mu.Lock()
	sh.blocks = append(sh.blocks, CommandBlock{
		Kind:       BlockCommand,
		Source:     SourceUserShell,
		Prompt:     "$ ",
		Input:      "sleep 2",
		Status:     StatusActive,
		submitAnim: anim,
	})
	sh.mu.Unlock()

	updatedTheme := ui.Theme{
		DefaultForeground: 0xE2E8F0,
		DefaultBackground: 0x1E293B,
		HasDefaultFG:      true,
		HasDefaultBG:      true,
	}
	_ = sh.Render(terminal.Rect{X: 0, Y: 0, W: 40, H: 8}, ui.RenderContext{
		Focused: true,
		Theme:   updatedTheme,
	})

	sh.mu.Lock()
	gotTheme := sh.blocks[len(sh.blocks)-1].submitAnim.theme
	sh.mu.Unlock()
	if gotTheme != updatedTheme {
		t.Fatalf("submitAnim.theme = %+v, want %+v", gotTheme, updatedTheme)
	}
}
