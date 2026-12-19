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

	// Step 0: default style with no syntax coloring across command ± 1 cell.
	normalStep := renderAt(0)
	for _, x := range []int{first.x - 1, first.x, last.x, last.x + last.width} {
		st := normalStep.Get(x, 0).Style
		if !st.HasAttribute(terminal.CharResetForegroundDefault) || !st.HasAttribute(terminal.CharResetBackgroundDefault) {
			t.Fatalf("step 0 cell (%d,0) did not use default fg/bg: %#x", x, st)
		}
		if st.HasAttribute(terminal.CharBold) {
			t.Fatalf("step 0 cell (%d,0) unexpectedly retained CharBold", x)
		}
	}
	if got := normalStep.Get(0, 0).Style.Background(); got != 0 {
		t.Fatalf("prompt cell beyond left pad background = #%06X, want default", got)
	}

	// Step 1 (10ms..210ms): inverted theme default fg/bg with no syntax coloring across command ± 1 cell.
	inverted := renderAt(10 * time.Millisecond)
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

	// Step 2 (110ms..210ms): back to default style with no syntax coloring.
	secondNormal := renderAt(110 * time.Millisecond)
	if st := secondNormal.Get(first.x, first.y).Style; !st.HasAttribute(terminal.CharResetForegroundDefault) {
		t.Fatalf("step 2 cell did not return to default foreground: %#x", st)
	}

	// Step 3 (210ms..410ms): inverted again.
	secondInverted := renderAt(210 * time.Millisecond)
	if st := secondInverted.Get(first.x, first.y).Style; st.Foreground() != theme.DefaultBackground || st.Background() != theme.DefaultForeground {
		t.Fatalf("step 3 cell fg/bg = #%06X/#%06X, want #%06X/#%06X",
			st.Foreground(), st.Background(), theme.DefaultBackground, theme.DefaultForeground)
	}

	// After animation ends: original glyphs and syntax styles are preserved.
	finalFrame := renderAt(submitAnimationDuration + 50*time.Millisecond)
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
