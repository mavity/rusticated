package shell

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"runtime/debug"
	"strings"
	"sync"
	"time"

	"ai"

	"github.com/charmbracelet/x/input"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

// ShellMode controls whether the Shell widget operates in the dynamic Stack Widget
// model (growing from the 3-part banner + input + blank footer up to the terminal
// height before ejecting top rows into native scrollback) or full-viewport
// Plume History model (used when integrating with full-screen file panels).
type ShellMode int

const (
	ModeStack        ShellMode   = iota // Dynamic growing stack with slack-gap recovery & scrollback ejection (default)
	ModePlumeHistory                    // Full-screen viewport history for file panel integration
	ModeZeroPlume    = ModeStack        // Backward-compatible alias for the default inline stack mode
)

const reservedFooterRows = 1

func childPTYFrameSize(width, height int) (cols, rows int) {
	if width <= 0 {
		width = 80
	}
	if height <= 0 {
		height = 24
	}
	cols = width
	rows = height - reservedFooterRows
	if rows < 1 {
		rows = 1
	}
	return cols, rows
}

func aiExecPTYFrameSize(width, height int) (cols, rows int) {
	if width <= 0 {
		width = 80
	}
	if height <= 0 {
		height = 24
	}
	cols = width - 2
	if cols < 1 {
		cols = 1
	}
	rows = height - reservedFooterRows
	if rows < 1 {
		rows = 1
	}
	if rows > 20 {
		rows = 20
	}
	return cols, rows
}

var stackSpinnerFrames = []string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

const (
	submitAnimationDuration         = 800 * time.Millisecond
	submitAnimationNegativeDuration = 250 * time.Millisecond
	submitAnimationFrameInterval    = 33 * time.Millisecond
	submitAnimationNearGreyNegative = 0.40
	submitAnimationNearGreyPositive = 0.60
)

type commandSubmitAnimation struct {
	startedAt time.Time
	theme     ui.Theme
}

// buildVersion is overridden at link time via -ldflags -X from Cargo.toml.
var buildVersion = "0.0.0-dev"

// Version returns the Kabibi shell version string used in the startup banner.
func Version() string {
	return getVer()
}

func getVer() string {
	ver := buildVersion
	if info, ok := debug.ReadBuildInfo(); ok {
		if info.Main.Version != "devel" && info.Main.Version != "(devel)" && info.Main.Version != "" {
			ver = info.Main.Version
		}
	}

	return ver
}

// formatStartupBanner constructs the pompous retro diagnostic startup banner block.
func formatStartupBanner(sessionErr error) string {
	return formatStartupBannerWithAI(sessionErr, true)
}

func formatStartupBannerWithAI(sessionErr error, aiEnabled bool) string {
	return formatStartupBannerWithOptions(sessionErr, aiEnabled, "")
}

func formatStartupBannerWithOptions(sessionErr error, aiEnabled bool, updatedFrom string) string {
	title := "🐚︎ K A B I B I : wearable shell v" + getVer()
	if updatedFrom != "" {
		title += " -- updated from " + updatedFrom
	}
	lines := []string{
		title,
		"   - bash + /download",
		"   - file manager (Escape)",
	}
	if aiEnabled {
		lines = append(lines, "   - AI in shell prompt")
	}
	if sessionErr != nil {
		lines = append(lines, "Shell initialization failed: "+sessionErr.Error())
	}
	return strings.Join(lines, "\n")
}

// ShellOptions configures shell behavior and callbacks
type ShellOptions struct {
	WriteToScrollback  func(text string) // Callback to write lines to the host's scrollback
	OnExit             func()            // Optional callback invoked when user runs 'exit' or 'quit'
	OnCommandStarted   func()            // Optional callback invoked before a shell command or AI turn starts
	OnCommandFinished  func(cwd string)  // Optional callback invoked after a command or AI turn finishes
	CompletionProvider CompletionProvider
	DirectPromptHooks  *DirectPromptHooks
	OpenURL            func(url string) error
	WorkingDir         string    // Optional initial working directory for the shell runner
	DisableAI          bool      // Disable AI fallback, commands, and setup in extension-launched shells
	AIRunner           AIRunner  // Optional AI fallback runner (defaults to LazyAIRunner)
	Mode               ShellMode // Toggle between ModeStack (default) and ModePlumeHistory
	Prompt             string    // Optional custom prompt template or fixed prompt (supports PS1 escapes if execSess present)
	UpdatedFrom        string    // Optional previous version when started via in-process reload
}

// Shell is a dynamic stack shell widget that implements the ui.Widget interface.
// In ModeStack (default), it starts as a compact stack (BlockBanner + PromptInput +
// 1 reserved blank footer line), grows downward as commands/animations/input wrap,
// closes any bottom slack gap before ejecting, and ejects overflowing top rows
// into native terminal scrollback.
type Shell struct {
	mu sync.Mutex

	mode ShellMode

	// Unified append-only block store (BlockBanner, BlockCommand, BlockAITurn)
	blocks []CommandBlock

	// Ejection watermark: how many visual block rows have been flushed to native scrollback
	previouslyEjected int

	// Peak occupied stack height (in rows) observed at the current terminal width.
	// Used to compute bottom slack gap G = peakOccupiedHeight - desiredOccupiedHeight
	// so the stack pushes down to close any gap before ejecting upward.
	peakOccupiedHeight int

	// Transient status / animation state for the active block
	statusTextRaw     string
	statusLine        string
	lastTerminalError string
	animFrame         int
	bannerFlushed     bool
	exiting           bool
	bottomAligned     bool // When true, non-ejected blocks are bottom-aligned above PromptInput inside full viewport height

	// Segregated prompt + command-line input widget
	input *PromptInput

	// Layout
	width          int
	height         int
	prompt         string
	promptTemplate string

	// Execution & AI Fallback
	execSess     *ExecutionSession
	sessionErr   error
	aiRunner     AIRunner
	activeCancel context.CancelFunc
	activeBlock  int
	running      bool
	doneCh       chan struct{}

	// Options
	opts ShellOptions

	// Context from last render pass
	ctx        ui.RenderContext
	compositor *terminal.Terminal
}

// New creates a new Shell widget with the given options.
// If opts.WriteToScrollback is nil, scrollback is stored locally.
func New(opts ShellOptions) *Shell {
	execSess, sessionErr := NewExecutionSession(opts.WorkingDir)
	if execSess != nil && opts.DisableAI {
		execSess.SetAIEnabled(false)
	}
	aiRunner := opts.AIRunner
	if aiRunner == nil && execSess != nil && !opts.DisableAI {
		aiRunner = NewLazyAIRunner(execSess)
	}
	promptTmpl := opts.Prompt

	s := &Shell{
		mode:           opts.Mode,
		blocks:         []CommandBlock{},
		width:          80,
		height:         24,
		prompt:         "፧",
		promptTemplate: promptTmpl,
		activeBlock:    -1,
		execSess:       execSess,
		sessionErr:     sessionErr,
		aiRunner:       aiRunner,
		opts:           opts,
		compositor:     terminal.NewTerminal(1, 1),
	}
	if lazy, ok := aiRunner.(*LazyAIRunner); ok {
		if err := lazy.SetTerminalOpener(s.openInteractiveTerminalSession); err != nil {
			s.sessionErr = errors.Join(s.sessionErr, err)
		}
		if err := lazy.SetOnboardingPrompter(NewTUIOnboardingPrompter(s)); err != nil {
			s.sessionErr = errors.Join(s.sessionErr, err)
		}
	}
	s.input = NewPromptInput(PromptInputOptions{
		Prompt: func() string {
			s.mu.Lock()
			p := s.prompt
			s.mu.Unlock()
			return p
		},
		StyleInput: s.styleInput,
		Complete:   s.completeInput,
	})
	s.refreshPrompt()
	if execSess != nil {
		execSess.SetCommandTerminalAttached(true)
		execSess.SetAICommandUISink(s)
		execSess.SetDirectPromptHooks(opts.DirectPromptHooks)
	}

	// Add initial pompous retro startup banner as BlockBanner (block 0)
	bannerText := formatStartupBannerWithOptions(sessionErr, !opts.DisableAI, opts.UpdatedFrom)
	var bannerID int
	var cwd string
	if execSess != nil {
		cwd = execSess.Dir()
		rec := execSess.RecordBlock(BlockBanner, SourceSystem, "", bannerText, 0, time.Now())
		bannerID = rec.ID
	} else {
		bannerID = 1
	}
	s.blocks = append(s.blocks, CommandBlock{
		ID:        bannerID,
		Kind:      BlockBanner,
		Source:    SourceSystem,
		Cwd:       cwd,
		Prompt:    "",
		Input:     "",
		Output:    *bytes.NewBufferString(bannerText),
		Status:    StatusSuccess,
		StartedAt: time.Now(),
	})

	return s
}

// Mode returns the current ShellMode (ModeZeroPlume or ModePlumeHistory).
func (s *Shell) Mode() ShellMode {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.mode
}

// SetMode switches the shell between ModeStack and ModePlumeHistory.
func (s *Shell) SetMode(mode ShellMode) {
	s.mu.Lock()
	s.mode = mode
	s.mu.Unlock()
	s.invalidate()
}

// SetBottomAligned configures whether the shell renders its non-ejected blocks
// bottom-aligned above PromptInput inside the full rect.H viewport (used when
// the blue file panels are active or have claimed the full-screen HUD).
func (s *Shell) SetBottomAligned(v bool) {
	s.mu.Lock()
	s.bottomAligned = v
	s.mu.Unlock()
	s.invalidate()
}

// BottomAligned reports whether the shell is currently bottom-aligned inside the full viewport.
func (s *Shell) BottomAligned() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.bottomAligned
}

// SetOnCommandFinished sets or updates the callback invoked after a command or AI turn completes.
func (s *Shell) SetOnCommandFinished(fn func(cwd string)) {
	s.mu.Lock()
	s.opts.OnCommandFinished = fn
	s.mu.Unlock()
}

// SetOnCommandStarted sets the callback invoked before a shell command or AI turn starts.
func (s *Shell) SetOnCommandStarted(fn func()) {
	s.mu.Lock()
	s.opts.OnCommandStarted = fn
	s.mu.Unlock()
}

// SetDir updates the underlying ExecutionSession working directory and refreshes the prompt.
func (s *Shell) SetDir(dir string) error {
	s.mu.Lock()
	es := s.execSess
	s.mu.Unlock()
	if es == nil {
		return nil
	}
	if err := es.SetDir(dir); err != nil {
		return err
	}
	s.refreshPrompt()
	s.invalidate()
	return nil
}

// Dir returns the current shell working directory.
func (s *Shell) Dir() string {
	s.mu.Lock()
	es := s.execSess
	s.mu.Unlock()
	if es == nil {
		return ""
	}
	return es.Dir()
}

// ExecutionSession returns the underlying mvdan shell execution session.
func (s *Shell) ExecutionSession() *ExecutionSession {
	return s.execSess
}

// SetAIRunner overrides the AI fallback runner (useful for testing).
func (s *Shell) SetAIRunner(r AIRunner) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.aiRunner = r
}

// Close releases resources held by the shell and its AI session.
func (s *Shell) Close() error {
	s.mu.Lock()
	cancel := s.activeCancel
	aiRunner := s.aiRunner
	s.mu.Unlock()
	if s.input != nil {
		s.input.Close()
	}
	if cancel != nil {
		cancel()
	}
	var closeErr error
	if aiRunner != nil {
		aiRunner.Close()
		if waiter, ok := aiRunner.(interface {
			WaitClosed(context.Context) error
		}); ok {
			closeErr = waiter.WaitClosed(context.Background())
		}
	}
	if s.execSess != nil {
		s.execSess.SetCommandTerminalAttached(false)
		if err := s.execSess.Close(); closeErr == nil {
			closeErr = err
		}
	}
	return closeErr
}

// IsRunning reports whether a foreground shell command or AI turn is currently active.
func (s *Shell) IsRunning() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.running
}

// WaitActive blocks until any currently executing command or AI turn finishes.
func (s *Shell) WaitActive() {
	s.mu.Lock()
	ch := s.doneCh
	s.mu.Unlock()
	if ch != nil {
		<-ch
	}
}

// Blocks returns a copy of the shell's command block history.
func (s *Shell) Blocks() []CommandBlock {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.drainLiveOutputsLocked()
	res := make([]CommandBlock, len(s.blocks))
	for i := range s.blocks {
		output := s.blocks[i].Output.Bytes()
		if live := s.blocks[i].liveOutput; live != nil {
			output = live.raw
		}
		res[i] = CommandBlock{
			ID:            s.blocks[i].ID,
			Kind:          s.blocks[i].Kind,
			Source:        s.blocks[i].Source,
			Cwd:           s.blocks[i].Cwd,
			Prompt:        s.blocks[i].Prompt,
			Input:         s.blocks[i].Input,
			Output:        *bytes.NewBuffer(append([]byte(nil), output...)),
			AnimLine:      s.blocks[i].AnimLine,
			Status:        s.blocks[i].Status,
			ExitCode:      s.blocks[i].ExitCode,
			TypedAt:       s.blocks[i].TypedAt,
			StartedAt:     s.blocks[i].StartedAt,
			FirstOutputAt: s.blocks[i].FirstOutputAt,
			CompletedAt:   s.blocks[i].CompletedAt,
			Duration:      s.blocks[i].Duration,
		}
	}
	return res
}

func (s *Shell) drainLiveOutputsLocked() {
	seen := make(map[*liveOutputState]struct{})
	now := time.Now()
	for i := range s.blocks {
		state := s.blocks[i].liveOutput
		if state == nil {
			continue
		}
		if _, ok := seen[state]; ok {
			continue
		}
		seen[state] = struct{}{}

		completed := false
		for j := range s.blocks {
			if s.blocks[j].liveOutput == state && s.blocks[j].Status != StatusActive {
				completed = true
				break
			}
		}
		before := len(state.raw)
		err := state.drain(completed)
		if err != nil {
			s.blocks[i].renderError = err.Error()
		}
		if len(state.raw) > before {
			chunk := state.raw[before:]
			for j := range s.blocks {
				if s.blocks[j].liveOutput != state {
					continue
				}
				if s.blocks[j].FirstOutputAt.IsZero() {
					s.blocks[j].FirstOutputAt = now
				}
				_, _ = s.blocks[j].Output.Write(chunk)
				s.blocks[j].cachePopulated = false
			}
		}
	}
}

func (s *Shell) resizeLiveTerminalsLocked(width, height int) {
	seen := make(map[*liveOutputState]struct{})
	for i := range s.blocks {
		block := &s.blocks[i]
		state := block.liveOutput
		if state == nil || state.terminal == nil || state.finalized {
			continue
		}
		if _, ok := seen[state]; ok {
			continue
		}
		seen[state] = struct{}{}

		cols, rows := childPTYFrameSize(width, height)
		if block.Source == SourceAITool {
			cols, rows = aiExecPTYFrameSize(width, height)
		}
		oldCols, oldRows := state.terminal.Size()
		if oldCols != cols || oldRows != rows {
			state.terminal.Resize(cols, rows)
			state.generation++
		}
	}
}

// Input returns the embedded PromptInput widget.
func (s *Shell) Input() *PromptInput {
	return s.input
}

func (s *Shell) styleInput(value string) []terminal.Style {
	if s.execSess == nil {
		return nil
	}
	if strings.HasPrefix(strings.TrimLeft(value, " \t\r\n"), "/") {
		return aiPromptStyles(value)
	}
	route, _ := s.execSess.ClassifyInputForDisplay(value)
	switch route {
	case RouteShell, RouteBuiltin, RouteIncomplete:
		return bashInputStyles(value)
	case RouteAI:
		return aiPromptStyles(value)
	default:
		return nil
	}
}

// SetInput sets the input buffer and cursor position for testing/snapshot generation.
// This is a pragmatic helper for snapshot testing to avoid complex event construction.
func (s *Shell) SetInput(value string) {
	s.input.SetValue(value)
}

// SetCursorPos sets the cursor position for testing/snapshot generation.
func (s *Shell) SetCursorPos(pos int) {
	s.input.SetCursorPos(pos)
}

// SetPrompt sets a static prompt string or custom PS1 template.
func (s *Shell) SetPrompt(prompt string) {
	s.mu.Lock()
	s.prompt = prompt
	s.promptTemplate = prompt
	s.mu.Unlock()
	s.invalidate()
}

// currentPromptLocked evaluates the current prompt string and visual display width.
func (s *Shell) currentPromptLocked() (string, int) {
	if s.execSess != nil {
		envMap := s.execSess.EnvMap()
		tmpl := s.promptTemplate
		if ps1, ok := envMap["PS1"]; ok && ps1 != "" {
			tmpl = ps1
		}
		if tmpl != "" {
			info := FormatPrompt(tmpl, s.execSess.Dir(), envMap)
			return info.Text, info.Width
		}
		// Default fallback when neither template nor PS1 is provided
		info := FormatPrompt(`\w፧`, s.execSess.Dir(), envMap)
		return info.Text, info.Width
	}

	p := s.prompt
	if p == "" {
		p = "፧"
	}
	return p, len([]rune(p))
}

// refreshPrompt evaluates shell environment and directory state outside the
// render path, then publishes a cached prompt for PromptInput to read.
func (s *Shell) refreshPrompt() {
	s.mu.Lock()
	es := s.execSess
	tmpl := s.promptTemplate
	prompt := s.prompt
	s.mu.Unlock()

	if es != nil {
		envMap := es.EnvMap()
		if ps1, ok := envMap["PS1"]; ok && ps1 != "" {
			tmpl = ps1
		}
		if tmpl == "" {
			tmpl = `\w፧`
		}
		prompt = FormatPrompt(tmpl, es.Dir(), envMap).Text
	} else if prompt == "" {
		prompt = "፧"
	}

	s.mu.Lock()
	s.prompt = prompt
	s.mu.Unlock()
}

// SubmitCurrentInput adds the current input to history as a CommandBlock and clears the input buffer.
func (s *Shell) SubmitCurrentInput() {
	rawInput := s.input.Value()
	typedAt := s.input.FirstInputAt()
	prompt := s.input.PromptText()
	s.input.AddHistory(rawInput)
	s.input.Reset()

	s.mu.Lock()
	var cwd string
	if s.execSess != nil {
		cwd = s.execSess.Dir()
	}
	startedAt := time.Now()
	if typedAt.IsZero() {
		typedAt = startedAt
	}
	block := CommandBlock{
		Kind:      BlockCommand,
		Source:    SourceUserShell,
		Cwd:       cwd,
		Prompt:    prompt,
		Input:     rawInput,
		Output:    bytes.Buffer{},
		Status:    StatusActive,
		ExitCode:  0,
		TypedAt:   typedAt,
		StartedAt: startedAt,
	}
	s.blocks = append(s.blocks, block)
	s.mu.Unlock()
}

// ExecuteLine submits and executes a line through the Shell's smart classifier
// (Shell first -> AI fallback) and waits for completion.
func (s *Shell) ExecuteLine(line string) {
	s.input.SetValue(line)
	s.submitAndExecuteAsync(false)
	s.WaitActive()
}

// renderBlockCached renders a CommandBlock into a CellBuf, reusing its cached
// CellBuf when width, prompt/input, output length, and animation line are unchanged.
func renderBlockCached(block *CommandBlock, width int) terminal.CellBuf {
	if width <= 0 {
		width = 80
	}
	animationRunning := block.submitAnim != nil
	outLen := block.Output.Len()
	liveGeneration := uint64(0)
	liveHeight := 0
	if block.liveOutput != nil {
		outLen = len(block.liveOutput.raw)
		liveGeneration = block.liveOutput.generation
		if block.liveOutput.terminal != nil {
			_, liveHeight = block.liveOutput.terminal.Size()
		}
	}
	if !animationRunning && block.cachePopulated &&
		block.cachedWidth == width &&
		block.cachedHeight == liveHeight &&
		block.cachedPrompt == block.Prompt &&
		block.cachedInput == block.Input &&
		block.cachedOutLen == outLen &&
		block.cachedThoughtLen == block.thoughtLen &&
		block.cachedLiveGen == liveGeneration &&
		block.cachedAnim == block.AnimLine &&
		block.cachedKind == block.Kind &&
		block.cachedSource == block.Source &&
		block.cachedStatus == block.Status {
		return block.cachedBuf
	}

	var buf terminal.CellBuf
	if block.liveOutput != nil {
		buf, block.cachedCursor = renderLiveBlock(block, width)
	} else {
		var rawText string
		if block.Kind == BlockAITurn && block.Source == SourceUserShell {
			if block.Prompt != "" || block.Input != "" {
				rawText = block.Prompt + block.Input + "\n"
			}
			if len(block.aiSegments) > 0 {
				rawText += renderAISegments(block.aiSegments, block.Status == StatusActive, width)
			} else {
				output := block.Output.String()
				if block.Status == StatusActive {
					rawText += sanitizeMarkdownControls(output)
				} else if rendered, err := renderAssistantMarkdown(output, width); err != nil {
					rawText += "[markdown render error: " + err.Error() + "]\n" + sanitizeMarkdownControls(output)
				} else {
					rawText += rendered
				}
			}
		} else if block.Kind == BlockBanner || (block.Prompt == "" && block.Input == "") {
			rawText = block.Output.String()
		} else {
			rawText = block.Prompt + block.Input + "\n"
			rawText += block.Output.String()
		}
		if block.Status == StatusActive && block.AnimLine != "" {
			if rawText != "" && !strings.HasSuffix(rawText, "\n") {
				rawText += "\n"
			}
			rawText += block.AnimLine
		}

		if block.Source == SourceAITool && width > 4 {
			innerW := width - 2
			inner := terminal.FromANSIString(rawText, innerW)
			inner = trimTrailingWhitespaceRows(inner)
			if inner.Height == 0 {
				inner = terminal.NewCellBuf(innerW, 1)
			}
			buf = terminal.NewCellBuf(width, inner.Height)
			var stripeColor terminal.Color = 0x00ffff // cyan while active
			switch block.Status {
			case StatusSuccess:
				stripeColor = 0x00ff00 // green on exit 0
			case StatusError, StatusFailure:
				stripeColor = 0xff0000 // red on non-zero exit
			}
			stripeStyle := terminal.NewStyle(0, stripeColor, terminal.CharResetForegroundDefault)
			spaceStyle := terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault)
			for y := 0; y < inner.Height; y++ {
				buf.Set(0, y, terminal.Cell{Grapheme: " ", Style: stripeStyle})
				buf.Set(1, y, terminal.Cell{Grapheme: " ", Style: spaceStyle})
			}
			buf.Blit(inner, 2, 0)
		} else {
			buf = terminal.FromANSIString(rawText, width)
			if buf.Height == 0 {
				buf = terminal.NewCellBuf(width, 1)
			}
			if (block.Kind == BlockCommand || block.Kind == BlockAITurn) &&
				(len(block.inputStyles) > 0 || block.submitAnim != nil) {
				layout := buildVisualLayout(
					ansiRegex.ReplaceAllString(block.Prompt, ""),
					block.Input,
					len([]rune(block.Input)),
					width,
					block.inputStyles,
				)
				applyCommandInputStyles(&buf, layout.inputCells, block.inputStyles)
				if block.submitAnim != nil {
					renderCommandSubmitAnimation(&buf, layout, block.submitAnim, time.Now())
				}
			}
		}
		block.cachedCursor = terminal.CursorPos{}
	}

	if animationRunning {
		return buf
	}

	block.cachedWidth = width
	block.cachedHeight = liveHeight
	block.cachedPrompt = block.Prompt
	block.cachedInput = block.Input
	block.cachedOutLen = outLen
	block.cachedThoughtLen = block.thoughtLen
	block.cachedLiveGen = liveGeneration
	block.cachedAnim = block.AnimLine
	block.cachedKind = block.Kind
	block.cachedSource = block.Source
	block.cachedStatus = block.Status
	block.cachedBuf = buf
	block.cachePopulated = true
	return buf
}

func (block *CommandBlock) Measure(c ui.Constraints) ui.Size {
	width := c.MaxW
	if width <= 0 {
		width = 80
	}
	buf := renderBlockCached(block, width)
	height := buf.Height
	if c.MaxH > 0 && height > c.MaxH {
		height = c.MaxH
	}
	return ui.Size{W: width, H: height}
}

func (block *CommandBlock) Render(r ui.Rect, ctx ui.RenderContext) string {
	width := r.W
	if width <= 0 {
		width = 80
	}
	buf := renderBlockCached(block, width)
	if r.H > 0 && buf.Height > r.H {
		clipped := terminal.NewCellBuf(width, r.H)
		clipped.Blit(buf, 0, 0)
		buf = clipped
	}
	cursor := block.cachedCursor
	cursor.Visible = cursor.Visible && ctx.Focused
	return ui.ANSIFrame(buf, cursor)
}

func (*CommandBlock) HandleEvent(input.Event) bool { return false }

var _ ui.Widget = (*CommandBlock)(nil)

func applyCommandInputStyles(buf *terminal.CellBuf, cells []inputCell, styles []terminal.Style) {
	for i, position := range cells {
		if i >= len(styles) || position.width == 0 {
			continue
		}
		for x := position.x; x < position.x+position.width; x++ {
			cell := buf.Get(x, position.y)
			cell.Style = styles[i]
			if x > position.x {
				cell.Grapheme = ""
			}
			buf.Set(x, position.y, cell)
		}
	}
}

func renderCommandSubmitAnimation(buf *terminal.CellBuf, layout visualLayout, animation *commandSubmitAnimation, now time.Time) {
	elapsed := now.Sub(animation.startedAt)
	if elapsed < 0 {
		elapsed = 0
	}
	if elapsed >= submitAnimationDuration {
		return
	}

	firstIdx, lastIdx := -1, -1
	for i, cell := range layout.inputCells {
		if cell.width > 0 {
			if firstIdx < 0 {
				firstIdx = i
			}
			lastIdx = i
		}
	}
	if firstIdx < 0 {
		return
	}

	progress := submitAnimationProgress(elapsed)
	normalFG := animation.theme.EffectiveForeground()
	normalBG := animation.theme.EffectiveBackground()
	fg := blendColor(normalBG, normalFG, progress)
	bg := blendColor(normalFG, normalBG, progress)
	style := terminal.NewStyle(fg, bg, 0)

	paintCell := func(x, y int) {
		if x < 0 || x >= buf.Width || y < 0 || y >= buf.Height {
			return
		}
		cell := buf.Get(x, y)
		cell.Style = style
		buf.Set(x, y, cell)
	}

	first := layout.inputCells[firstIdx]
	paintCell(first.x-1, first.y)
	for _, position := range layout.inputCells {
		if position.width <= 0 {
			continue
		}
		for x := position.x; x < position.x+position.width; x++ {
			paintCell(x, position.y)
		}
	}
	last := layout.inputCells[lastIdx]
	paintCell(last.x+last.width, last.y)
}

func submitAnimationProgress(elapsed time.Duration) float64 {
	if elapsed < 0 {
		return 0
	}
	if elapsed >= submitAnimationDuration {
		return 1
	}
	if elapsed < submitAnimationNegativeDuration {
		p := float64(elapsed) / float64(submitAnimationNegativeDuration)
		return p * submitAnimationNearGreyNegative
	}
	p := float64(elapsed-submitAnimationNegativeDuration) / float64(submitAnimationDuration-submitAnimationNegativeDuration)
	return submitAnimationNearGreyPositive + p*(1-submitAnimationNearGreyPositive)
}

func blendColor(from, to terminal.Color, t float64) terminal.Color {
	if t <= 0 {
		return from
	}
	if t >= 1 {
		return to
	}
	fr, fg, fb := float64((from>>16)&0xFF), float64((from>>8)&0xFF), float64(from&0xFF)
	tr, tg, tb := float64((to>>16)&0xFF), float64((to>>8)&0xFF), float64(to&0xFF)
	lerpByte := func(a, b float64) uint32 {
		v := int(a + (b-a)*t + 0.5)
		if v < 0 {
			return 0
		}
		if v > 255 {
			return 255
		}
		return uint32(v)
	}
	return terminal.Color(lerpByte(fr, tr)<<16 | lerpByte(fg, tg)<<8 | lerpByte(fb, tb))
}

func renderLiveBlock(block *CommandBlock, width int) (terminal.CellBuf, terminal.CursorPos) {
	innerWidth := width
	gutter := 0
	if block.Source == SourceAITool && width > 4 {
		innerWidth = width - 2
		gutter = 2
	}
	state := block.liveOutput
	if state == nil || state.terminal == nil {
		return terminal.NewCellBuf(width, 1), terminal.CursorPos{}
	}

	output, cursor := state.terminal.Snapshot()
	if state.finalized {
		output, cursor = state.frozen, state.frozenCursor
	}
	if block.Status != StatusActive {
		cursor.Visible = false
	}
	if cursor.Visible && cursor.Y >= output.Height {
		withCursorRow := terminal.NewCellBuf(output.Width, cursor.Y+1)
		withCursorRow.Blit(output, 0, 0)
		output = withCursorRow
	}
	output, cursor = terminal.TrimTrailingWhitespaceRows(output, cursor)

	var prefix terminal.CellBuf
	if block.Kind != BlockBanner && (block.Prompt != "" || block.Input != "") {
		prefix = terminal.FromANSIString(block.Prompt+block.Input+"\n", innerWidth)
		if (block.Kind == BlockCommand || block.Kind == BlockAITurn) &&
			(len(block.inputStyles) > 0 || block.submitAnim != nil) {
			layout := buildVisualLayout(
				ansiRegex.ReplaceAllString(block.Prompt, ""),
				block.Input,
				len([]rune(block.Input)),
				innerWidth,
				block.inputStyles,
			)
			applyCommandInputStyles(&prefix, layout.inputCells, block.inputStyles)
			if block.submitAnim != nil {
				renderCommandSubmitAnimation(&prefix, layout, block.submitAnim, time.Now())
			}
		}
	}
	animation := terminal.CellBuf{}
	if block.Status == StatusActive && block.AnimLine != "" {
		animation = terminal.FromANSIString(block.AnimLine, innerWidth)
	}
	errorRows := terminal.CellBuf{}
	if block.renderError != "" {
		errorRows = terminal.FromANSIString("[terminal error: "+block.renderError+"]", innerWidth)
	}

	height := prefix.Height + output.Height + animation.Height + errorRows.Height
	if height < 1 {
		height = 1
	}
	inner := terminal.NewCellBuf(innerWidth, height)
	inner.Blit(prefix, 0, 0)
	inner.Blit(output, 0, prefix.Height)
	inner.Blit(animation, 0, prefix.Height+output.Height)
	inner.Blit(errorRows, 0, prefix.Height+output.Height+animation.Height)

	if cursor.Visible {
		cursor.Y += prefix.Height
		cursor.X += gutter
	}
	if gutter == 0 {
		return inner, cursor
	}
	outer := terminal.NewCellBuf(width, height)
	stripeColor := terminal.Color(0x00ffff)
	switch block.Status {
	case StatusSuccess:
		stripeColor = 0x00ff00
	case StatusError, StatusFailure:
		stripeColor = 0xff0000
	}
	stripeStyle := terminal.NewStyle(0, stripeColor, terminal.CharResetForegroundDefault)
	spaceStyle := terminal.NewStyle(0, 0, terminal.CharResetForegroundDefault|terminal.CharResetBackgroundDefault)
	for y := 0; y < height; y++ {
		outer.Set(0, y, terminal.Cell{Grapheme: " ", Style: stripeStyle})
		outer.Set(1, y, terminal.Cell{Grapheme: " ", Style: spaceStyle})
	}
	outer.Blit(inner, gutter, 0)
	return outer, cursor
}

// OnAICommandStart implements AICommandUISink so commands executed by the AI's `exec`
// tool create a dedicated `SourceAITool` CommandBlock rendered with the `W - 2` left gutter stripe.
func (s *Shell) OnAICommandStart(command string, cwd string) (onChunk func([]byte), onFinish func(exitCode int, elapsed time.Duration)) {
	s.mu.Lock()
	startedAt := time.Now()
	parentIndex := -1
	if s.running && s.activeBlock >= 0 && s.activeBlock < len(s.blocks) &&
		s.blocks[s.activeBlock].Kind == BlockAITurn {
		parentIndex = s.activeBlock
	}
	block := CommandBlock{
		Kind:      BlockCommand,
		Source:    SourceAITool,
		Cwd:       cwd,
		Prompt:    "$ ",
		Input:     command,
		Output:    bytes.Buffer{},
		Status:    StatusActive,
		ExitCode:  0,
		StartedAt: startedAt,
	}
	cols, rows := 78, 20
	if s.execSess != nil {
		cols, rows = s.execSess.AIExecPTYSize()
	}
	block.liveOutput = newLiveOutputState(cols, rows)
	if parentIndex >= 0 {
		block.aiTurnParentIndex = parentIndex
		block.hasAITurnParent = true
	}
	s.blocks = append(s.blocks, block)
	idx := len(s.blocks) - 1
	if parentIndex >= 0 {
		appendAIToolSegmentLocked(&s.blocks[parentIndex], idx)
	}
	s.mu.Unlock()
	s.invalidate()

	onChunk = func(p []byte) {
		if len(p) == 0 {
			return
		}
		block.liveOutput.enqueue(p)
		s.invalidate()
	}
	onFinish = func(exitCode int, elapsed time.Duration) {
		now := time.Now()
		s.mu.Lock()
		if idx >= 0 && idx < len(s.blocks) {
			st := StatusSuccess
			if exitCode != 0 {
				st = StatusError
			}
			s.blocks[idx].Status = st
			s.blocks[idx].ExitCode = exitCode
			s.blocks[idx].CompletedAt = now
			s.blocks[idx].Duration = elapsed
		}
		s.mu.Unlock()
		s.invalidate()
	}
	return onChunk, onFinish
}

// renderBlock converts a CommandBlock value into a rendered CellBuf using FromANSI.
func renderBlock(block CommandBlock, width int) terminal.CellBuf {
	return renderBlockCached(&block, width)
}

// calculateVisualRows computes the total number of visual rows for a block at a given width.
func calculateVisualRows(block CommandBlock, width int) int {
	return renderBlockCached(&block, width).Height
}

func (s *Shell) renderStackBlocksLocked(width int) ([]terminal.CellBuf, []int) {
	toolBlocks := make(map[int][]int)
	isToolBlock := make([]bool, len(s.blocks))
	for i := range s.blocks {
		block := &s.blocks[i]
		parent := block.aiTurnParentIndex
		if block.hasAITurnParent && parent >= 0 && parent < len(s.blocks) &&
			s.blocks[parent].Kind == BlockAITurn {
			toolBlocks[parent] = append(toolBlocks[parent], i)
			isToolBlock[i] = true
		}
	}

	rendered := make([]terminal.CellBuf, 0, len(s.blocks)+len(toolBlocks))
	blockIndexes := make([]int, 0, len(s.blocks)+len(toolBlocks))
	for i := range s.blocks {
		if isToolBlock[i] {
			continue
		}
		block := &s.blocks[i]
		children := toolBlocks[i]
		if len(children) == 0 {
			rendered = append(rendered, s.renderBlockWidgetLocked(block, width))
			blockIndexes = append(blockIndexes, i)
			continue
		}

		if block.Prompt != "" || block.Input != "" {
			promptBlock := CommandBlock{
				Kind:        block.Kind,
				Source:      block.Source,
				Prompt:      block.Prompt,
				Input:       block.Input,
				inputStyles: block.inputStyles,
				Status:      block.Status,
			}
			rendered = append(rendered, s.renderBlockWidgetLocked(&promptBlock, width))
			blockIndexes = append(blockIndexes, i)
		}

		// Render thoughts, tool executions, and assistant text in exact chronological order.
		emittedChildren := make(map[int]bool, len(children))
		hasSegTool := false
		for _, seg := range block.aiSegments {
			if seg.hasTool {
				hasSegTool = true
				break
			}
		}
		if hasSegTool {
			var pending []aiBlockSegment
			flushPending := func() {
				if len(pending) == 0 {
					return
				}
				segBlock := CommandBlock{
					Kind:       block.Kind,
					Source:     block.Source,
					aiSegments: pending,
					Status:     block.Status,
				}
				rendered = append(rendered, s.renderBlockWidgetLocked(&segBlock, width))
				blockIndexes = append(blockIndexes, i)
				pending = nil
			}
			for _, seg := range block.aiSegments {
				if seg.hasTool {
					flushPending()
					childIndex := seg.toolBlockIndex
					if childIndex >= 0 && childIndex < len(s.blocks) && isToolBlock[childIndex] && !emittedChildren[childIndex] {
						emittedChildren[childIndex] = true
						rendered = append(rendered, s.renderBlockWidgetLocked(&s.blocks[childIndex], width))
						blockIndexes = append(blockIndexes, childIndex)
					}
					continue
				}
				pending = append(pending, seg)
			}
			flushPending()
			for _, childIndex := range children {
				if !emittedChildren[childIndex] {
					rendered = append(rendered, s.renderBlockWidgetLocked(&s.blocks[childIndex], width))
					blockIndexes = append(blockIndexes, childIndex)
				}
			}
			if block.AnimLine != "" {
				animBlock := CommandBlock{
					Kind:     block.Kind,
					Source:   block.Source,
					AnimLine: block.AnimLine,
					Status:   block.Status,
				}
				rendered = append(rendered, s.renderBlockWidgetLocked(&animBlock, width))
				blockIndexes = append(blockIndexes, i)
			}
		} else {
			for _, childIndex := range children {
				rendered = append(rendered, s.renderBlockWidgetLocked(&s.blocks[childIndex], width))
				blockIndexes = append(blockIndexes, childIndex)
			}
			if block.Output.Len() > 0 || block.thoughtLen > 0 || len(block.aiSegments) > 0 || block.AnimLine != "" {
				responseBlock := *block
				responseBlock.Prompt = ""
				responseBlock.Input = ""
				rendered = append(rendered, s.renderBlockWidgetLocked(&responseBlock, width))
				blockIndexes = append(blockIndexes, i)
			}
		}
	}
	return rendered, blockIndexes
}

func (s *Shell) renderBlockWidgetLocked(block *CommandBlock, width int) terminal.CellBuf {
	return renderBlockCached(block, width)
}

// computeStackHeight calculates the current occupied height of the stack
// (visible non-ejected block rows + visible input + 1 blank footer row) for Measure.
func (s *Shell) computeStackHeight(w, maxH int) int {
	if w <= 0 {
		w = 80
	}
	if maxH <= 0 {
		maxH = 24
	}

	s.mu.Lock()
	s.width = w
	s.height = maxH
	s.resizeLiveTerminalsLocked(w, maxH)
	s.drainLiveOutputsLocked()
	var chromeH int
	inputVisible := !s.running && !s.exiting
	if !s.exiting {
		s.mu.Unlock()
		footerRows := reservedFooterRows
		inputMaxH := maxH - footerRows
		if inputVisible {
			if s.input.CompletionMenuVisible() {
				footerRows = 0
				inputMaxH = maxH
			}
			inputSize := s.input.Measure(ui.Constraints{MaxW: w, MaxH: inputMaxH})
			inputH := inputSize.H
			if inputH < 1 {
				inputH = 1
			}
			chromeH = inputH
		}
		chromeH += footerRows
		if chromeH > maxH {
			chromeH = maxH
		}
		s.mu.Lock()
	}
	totalBlockRows := 0
	for i := range s.blocks {
		totalBlockRows += renderBlockCached(&s.blocks[i], w).Height
	}
	previouslyEjected := s.previouslyEjected
	s.mu.Unlock()

	budget := maxH - chromeH
	if budget < 0 {
		budget = 0
	}

	unejected := totalBlockRows - previouslyEjected
	if unejected < 0 {
		unejected = 0
	}
	visBlockRows := unejected
	if visBlockRows > budget {
		visBlockRows = budget
	}
	occH := visBlockRows + chromeH
	if occH < 1 {
		occH = 1
	}
	if occH > maxH {
		occH = maxH
	}
	return occH
}

// Measure implements ui.Widget by reporting the shell's space requirements.
// In ModeStack (default), the shell reports its exact occupied stack height:
// visible non-ejected blocks + visible PromptInput + 1 reserved blank footer line,
// growing from (H_banner + 1 + 1) up to c.MaxH.
// In ModePlumeHistory, it requests the full available constraints.
func (s *Shell) Measure(c ui.Constraints) ui.Size {
	w := c.MaxW
	if w <= 0 {
		w = 80
	}
	maxH := c.MaxH
	if maxH <= 0 {
		maxH = 24
	}
	if s.execSess != nil {
		if err := s.execSess.SetViewportSize(w, maxH); err != nil {
			s.reportTerminalError(err)
		}
	}
	s.mu.Lock()
	mode := s.mode
	bottomAligned := s.bottomAligned
	s.mu.Unlock()
	if mode == ModeStack && !bottomAligned {
		occH := s.computeStackHeight(w, maxH)
		return ui.Size{W: w, H: occH}
	}
	return ui.Size{W: w, H: maxH}
}

// Render implements ui.Widget by returning the shell stack as ANSI text.
// Uses bottom-up viewport fitting: pins the visible PromptInput + 1 reserved blank footer
// row at the bottom, walks backwards across s.blocks from newest to oldest to
// fill the remaining viewport budget, closes any bottom slack gap before ejecting,
// and ejects overflowing top rows via WriteToScrollback.
func (s *Shell) Render(rect ui.Rect, ctx ui.RenderContext) string {
	w := rect.W
	if w <= 0 {
		w = 80
	}
	maxH := rect.H
	if maxH <= 0 {
		maxH = 24
	}

	if s.execSess != nil {
		if err := s.execSess.SetViewportSize(w, maxH); err != nil {
			s.reportTerminalError(err)
		}
	}
	s.mu.Lock()
	if s.compositor == nil {
		s.compositor = terminal.NewTerminal(1, 1)
	}
	widthChanged := s.width != w
	s.ctx = ctx
	for i := range s.blocks {
		if s.blocks[i].submitAnim != nil {
			s.blocks[i].submitAnim.theme = ctx.Theme
		}
	}
	s.width = w
	s.height = maxH
	if widthChanged {
		s.peakOccupiedHeight = 0
	}
	s.resizeLiveTerminalsLocked(w, maxH)
	s.drainLiveOutputsLocked()
	mode := s.mode
	bottomAligned := s.bottomAligned
	exiting := s.exiting
	running := s.running

	// Render and cache each block under the lock so cachedBuf is retained across frames.
	// AI-turn tool output is placed between the prompt and response/status rows.
	blockBufs, renderedBlockIndexes := s.renderStackBlocksLocked(w)
	totalBlockRows := 0
	for _, b := range blockBufs {
		totalBlockRows += b.Height
	}
	activeBlock := s.activeBlock
	activeCursor := terminal.CursorPos{}
	activeBlockStart := -1
	renderedRow := 0
	for i, b := range blockBufs {
		if i < len(renderedBlockIndexes) && renderedBlockIndexes[i] == activeBlock &&
			activeBlockStart < 0 {
			activeBlockStart = renderedRow
			if activeBlock >= 0 && activeBlock < len(s.blocks) &&
				s.blocks[activeBlock].liveOutput != nil {
				activeCursor = s.blocks[activeBlock].cachedCursor
			}
		}
		renderedRow += b.Height
	}
	suppressPlume := false
	for i := range s.blocks {
		if state := s.blocks[i].liveOutput; state != nil && state.terminal != nil &&
			state.terminal.IsAltScreen() {
			suppressPlume = true
			break
		}
	}
	previouslyEjected := s.previouslyEjected
	s.mu.Unlock()

	// 1. Pin Bottom Chrome: visible PromptInput + 1 blank reserved footer row (omitted when exiting)
	var inputBuf terminal.CellBuf
	var inputCursor ui.CursorPos
	var chromeH int
	if !exiting {
		footerH := reservedFooterRows
		if !running {
			if s.input.CompletionMenuVisible() {
				footerH = 0
			}
			inputMaxH := maxH - footerH
			if inputMaxH < 1 {
				inputMaxH = 1
			}
			inputANSI := s.input.Render(ui.Rect{X: 0, Y: 0, W: w, H: inputMaxH}, ctx.ForChild(true))
			inputFrame, cursor, inputHeight, err := s.compositor.RenderANSIForComposition(inputANSI, w, inputMaxH)
			if err != nil {
				s.reportTerminalError(err)
				inputBuf = terminal.NewCellBuf(w, 0)
				inputCursor = ui.CursorPos{}
			} else {
				inputBuf = terminal.NewCellBuf(w, inputHeight)
				copy(inputBuf.Cells(), inputFrame.Cells()[:inputHeight*w])
				inputCursor = cursor
			}
			chromeH = inputBuf.Height
		}
		if chromeH+footerH > maxH {
			footerH = maxH - chromeH
			if footerH < 0 {
				footerH = 0
			}
		}
		chromeH += footerH
	}

	// 2. Remaining Block Budget
	hBudget := maxH - chromeH
	if hBudget < 0 {
		hBudget = 0
	}

	// 3. Ejection Check (only when total non-ejected rows exceed the terminal's block budget,
	// meaning any bottom slack gap G has already been completely closed and we hit maxH)
	hTarget := totalBlockRows - hBudget
	if hTarget < 0 {
		hTarget = 0
	}
	if hTarget > previouslyEjected && !suppressPlume {
		if s.opts.WriteToScrollback != nil {
			deltaRows := hTarget - previouslyEjected
			ejectionBuf := ui.NewCellBuf(w, deltaRows)
			currentRow := 0
			rowsSeen := 0
			for _, bBuf := range blockBufs {
				blockRows := bBuf.Height
				rowsEnd := rowsSeen + blockRows
				if rowsEnd > previouslyEjected && rowsSeen < hTarget {
					currentRow = copyBlockRows(ejectionBuf, currentRow, bBuf, w,
						previouslyEjected-rowsSeen, hTarget-rowsSeen)
				}
				rowsSeen = rowsEnd
			}
			ansiOutput := terminal.ToANSI(ejectionBuf)
			s.opts.WriteToScrollback(ansiOutput + "\r\n")
		}
		s.mu.Lock()
		if hTarget > s.previouslyEjected {
			s.previouslyEjected = hTarget
		}
		s.mu.Unlock()
		previouslyEjected = hTarget
	}

	// 4. Bottom-Up Backward Walk across rendered block segments (newest to oldest)
	// after excluding previouslyEjected rows.
	type blockSlice struct {
		buf      terminal.CellBuf
		startRow int
		endRow   int
	}
	var collected []blockSlice
	remaining := hBudget
	rowsBeforeBlock := totalBlockRows
	for i := len(blockBufs) - 1; i >= 0 && remaining > 0; i-- {
		bBuf := blockBufs[i]
		rowsBeforeBlock -= bBuf.Height
		blockGlobalStart := rowsBeforeBlock
		blockGlobalEnd := blockGlobalStart + bBuf.Height
		if blockGlobalEnd <= previouslyEjected {
			break
		}
		localStart := 0
		if previouslyEjected > blockGlobalStart {
			localStart = previouslyEjected - blockGlobalStart
		}
		availRows := bBuf.Height - localStart
		if availRows <= 0 {
			continue
		}
		if availRows <= remaining {
			collected = append(collected, blockSlice{
				buf:      bBuf,
				startRow: localStart,
				endRow:   bBuf.Height,
			})
			remaining -= availRows
		} else {
			// Partially fits: take the tail `remaining` rows of this block
			collected = append(collected, blockSlice{
				buf:      bBuf,
				startRow: bBuf.Height - remaining,
				endRow:   bBuf.Height,
			})
			remaining = 0
			break
		}
	}

	collectedRows := hBudget - remaining
	occH := collectedRows + chromeH
	if occH < 1 {
		occH = 1
	}

	s.mu.Lock()
	if occH > s.peakOccupiedHeight {
		s.peakOccupiedHeight = occH
	}
	if s.peakOccupiedHeight > maxH {
		s.peakOccupiedHeight = maxH
	}
	s.mu.Unlock()

	bufH := occH
	if mode == ModePlumeHistory || bottomAligned {
		bufH = maxH
	}
	buf := ui.NewCellBuf(w, bufH)

	// Paint collected block slices in chronological order (reverse of backward walk).
	// When bottomAligned is true (HUD panels mode), non-ejected blocks sit immediately
	// above PromptInput at row (maxH - chromeH - collectedRows) so they climb upward
	// behind the blue panels before reaching row 0!
	bufferRow := 0
	if bottomAligned && !exiting {
		bufferRow = (maxH - chromeH) - collectedRows
		if bufferRow < 0 {
			bufferRow = 0
		}
	}
	contentStartY := bufferRow
	for i := len(collected) - 1; i >= 0; i-- {
		sl := collected[i]
		bufferRow = copyBlockRows(buf, bufferRow, sl.buf, w, sl.startRow, sl.endRow)
	}

	// Position of PromptInput:
	// In compact ModeStack, PromptInput sits immediately below the collected blocks (at row collectedRows),
	// followed by the 1 reserved blank footer line at row (occH - 1).
	inputTopY := collectedRows
	if mode == ModePlumeHistory || (bottomAligned && !exiting) {
		inputTopY = maxH - chromeH
		if inputTopY < 0 {
			inputTopY = 0
		}
	}
	var cursor ui.CursorPos
	if !exiting && !running && inputBuf.Height > 0 {
		for y := 0; y < inputBuf.Height && inputTopY+y < buf.Height; y++ {
			for x := 0; x < w && x < inputBuf.Width; x++ {
				buf.Set(x, inputTopY+y, inputBuf.Get(x, y))
			}
		}
		cursor = ui.CursorPos{
			X:       inputCursor.X,
			Y:       inputTopY + inputCursor.Y,
			Visible: inputCursor.Visible,
		}
	} else if running && activeBlockStart >= 0 {
		if ctx.Focused && activeCursor.Visible {
			activeCursor.Y += activeBlockStart - previouslyEjected + contentStartY
			if activeCursor.Y >= 0 && activeCursor.Y < buf.Height {
				if activeCursor.X < 0 {
					activeCursor.X = 0
				}
				if activeCursor.X >= w {
					activeCursor.X = w - 1
				}
				cursor = ui.CursorPos{
					X:       activeCursor.X,
					Y:       activeCursor.Y,
					Visible: true,
				}
			}
		}
	} else if running && s.execSess != nil && s.execSess.HasActivePTY() && bufferRow > 0 {
		// When an interactive child command is running in a live PTY, place the cursor on the active row
		activeRow := bufferRow - 1
		if activeRow < 0 {
			activeRow = 0
		}
		cursorX := 0
		if activeRow < buf.Height {
			// Find rightmost non-blank column on the active line
			for col := w - 1; col >= 0; col-- {
				if g := buf.Get(col, activeRow).Grapheme; g != "" && g != " " {
					cursorX = col + 1
					break
				}
			}
			if cursorX >= w {
				cursorX = w - 1
			}
		}
		cursor = ui.CursorPos{
			X:       cursorX,
			Y:       activeRow,
			Visible: ctx.Focused,
		}
	} else {
		lastRow := collectedRows - 1
		if lastRow < 0 {
			lastRow = 0
		}
		cursor = ui.CursorPos{
			X:       0,
			Y:       lastRow,
			Visible: false,
		}
	}
	return ui.ANSIFrame(buf, cursor)
}

// copyBlockRows copies rows [startOffset, endOffset) from blockBuf into dst starting at startRow.
func copyBlockRows(dst ui.CellBuf, startRow int, blockBuf terminal.CellBuf, width, startOffset, endOffset int) int {
	if startOffset < 0 {
		startOffset = 0
	}
	if endOffset > blockBuf.Height {
		endOffset = blockBuf.Height
	}
	row := startRow
	for y := startOffset; y < endOffset && row < dst.Height; y++ {
		for x := 0; x < width && x < blockBuf.Width; x++ {
			dst.Set(x, row, blockBuf.Get(x, y))
		}
		row++
	}
	return row
}

// paintBlock renders a single CommandBlock into the buffer at the given starting row.
func (s *Shell) paintBlock(buf ui.CellBuf, startRow int, block CommandBlock, width, startOffset, endOffset int) int {
	blockBuf := renderBlockCached(&block, width)
	return copyBlockRows(buf, startRow, blockBuf, width, startOffset, endOffset)
}

func (s *Shell) invalidate() {
	s.mu.Lock()
	inv := s.ctx.Invalidate
	s.mu.Unlock()
	if inv != nil {
		inv()
	}
}

func (s *Shell) reportTerminalError(err error) {
	if err == nil {
		return
	}
	message := err.Error()
	s.mu.Lock()
	if s.lastTerminalError == message {
		s.mu.Unlock()
		return
	}
	s.lastTerminalError = message
	if s.activeBlock >= 0 && s.activeBlock < len(s.blocks) &&
		s.blocks[s.activeBlock].liveOutput != nil {
		s.blocks[s.activeBlock].renderError = message
		s.blocks[s.activeBlock].cachePopulated = false
	} else {
		s.blocks = append(s.blocks, CommandBlock{
			Kind:   BlockBanner,
			Source: SourceSystem,
			Output: *bytes.NewBufferString("[terminal error: " + message + "]\n"),
			Status: StatusError,
		})
	}
	s.mu.Unlock()
	s.invalidate()
}

func (s *Shell) writeCommandTerminalInput(execSess *ExecutionSession, data []byte) bool {
	if execSess == nil {
		return false
	}
	err := execSess.WriteCommandTerminalInputError(data)
	if err == nil {
		return true
	}
	if errors.Is(err, ErrNoActiveCommandTerminal) {
		return false
	}
	s.reportTerminalError(fmt.Errorf("terminal input: %w", err))
	return false
}

// HandleEvent implements ui.Widget by processing input events.
// Handles keyboard input for the shell, paste events, mouse events, and window resizes.
func (s *Shell) HandleEvent(e input.Event) bool {
	switch evt := e.(type) {
	case input.KeyPressEvent:
		return s.handleKeyEvent(evt)
	case *input.KeyPressEvent:
		if evt != nil {
			return s.handleKeyEvent(*evt)
		}
		return false

	case input.PasteEvent:
		s.mu.Lock()
		running := s.running
		execSess := s.execSess
		s.mu.Unlock()
		if running {
			if execSess != nil && execSess.WriteActivePTY([]byte(string(evt))) {
				return true
			}
			return s.writeCommandTerminalInput(execSess, []byte(string(evt)))
		}
		return s.input.HandleEvent(evt)
	case *input.PasteEvent:
		if evt != nil {
			s.mu.Lock()
			running := s.running
			execSess := s.execSess
			s.mu.Unlock()
			if running {
				if execSess != nil && execSess.WriteActivePTY([]byte(string(*evt))) {
					return true
				}
				return s.writeCommandTerminalInput(execSess, []byte(string(*evt)))
			}
			return s.input.HandleEvent(*evt)
		}
		return false

	case input.WindowSizeEvent:
		s.mu.Lock()
		s.width = evt.Width
		s.height = evt.Height
		execSess := s.execSess
		s.mu.Unlock()
		if execSess != nil {
			if err := execSess.SetViewportSize(evt.Width, evt.Height); err != nil {
				s.reportTerminalError(err)
			}
		}
		s.mu.Lock()
		s.resizeLiveTerminalsLocked(evt.Width, evt.Height)
		s.drainLiveOutputsLocked()
		s.mu.Unlock()
		s.invalidate()
		return true
	case *input.WindowSizeEvent:
		if evt != nil {
			s.mu.Lock()
			s.width = evt.Width
			s.height = evt.Height
			execSess := s.execSess
			s.mu.Unlock()
			if execSess != nil {
				if err := execSess.SetViewportSize(evt.Width, evt.Height); err != nil {
					s.reportTerminalError(err)
				}
			}
			s.mu.Lock()
			s.resizeLiveTerminalsLocked(evt.Width, evt.Height)
			s.drainLiveOutputsLocked()
			s.mu.Unlock()
			s.invalidate()
			return true
		}
		return false

	default:
		return false
	}
}

func encodeKeyForPTY(ev input.KeyPressEvent) []byte {
	// First check control character modifiers (ctrl+a through ctrl+z)
	s := strings.ToLower(ev.String())
	if strings.HasPrefix(s, "ctrl+") && len(s) == 6 {
		ch := s[5]
		if ch >= 'a' && ch <= 'z' {
			return []byte{ch - 'a' + 1}
		}
		switch ch {
		case '@', ' ':
			return []byte{0x00}
		case '[':
			return []byte{0x1b}
		case '\\':
			return []byte{0x1c}
		case ']':
			return []byte{0x1d}
		case '^':
			return []byte{0x1e}
		case '_':
			return []byte{0x1f}
		}
	}

	switch ev.Code {
	case input.KeyEnter:
		return []byte("\r")
	case input.KeyTab:
		return []byte("\t")
	case input.KeyBackspace:
		return []byte{0x7f}
	case input.KeyEscape:
		return []byte{0x1b}
	case input.KeyUp:
		return []byte("\x1b[A")
	case input.KeyDown:
		return []byte("\x1b[B")
	case input.KeyRight:
		return []byte("\x1b[C")
	case input.KeyLeft:
		return []byte("\x1b[D")
	case input.KeyHome:
		return []byte("\x1b[H")
	case input.KeyEnd:
		return []byte("\x1b[F")
	case input.KeyPgUp:
		return []byte("\x1b[5~")
	case input.KeyPgDown:
		return []byte("\x1b[6~")
	case input.KeyDelete:
		return []byte("\x1b[3~")
	case input.KeySpace:
		return []byte(" ")
	}
	if ev.Text != "" {
		return []byte(ev.Text)
	}
	raw := ev.String()
	if len(raw) == 1 {
		return []byte(raw)
	}
	return nil
}

func (s *Shell) handleKeyEvent(ev input.KeyPressEvent) bool {
	keyStr := ev.String()

	s.mu.Lock()
	running := s.running
	execSess := s.execSess
	s.mu.Unlock()
	if running {
		if execSess != nil && execSess.HasActivePTY() {
			if raw := encodeKeyForPTY(ev); len(raw) > 0 {
				return execSess.WriteActivePTY(raw)
			}
		}
		if keyStr == "ctrl+c" {
			s.mu.Lock()
			cancel := s.activeCancel
			s.mu.Unlock()
			if cancel != nil {
				cancel()
				return true
			}
		}
		if raw := encodeKeyForPTY(ev); len(raw) > 0 {
			return s.writeCommandTerminalInput(execSess, raw)
		}
		return false
	}

	// When not running, Ctrl+C copies active selection or clears current input
	if keyStr == "ctrl+c" {
		if s.input.HasSelection() {
			return s.input.HandleEvent(ev)
		}
		if s.input.Value() != "" {
			s.input.Reset()
			s.invalidate()
			return true
		}
		return false
	}
	if keyStr == "tab" || keyStr == "ctrl+space" {
		s.input.RequestCompletion()
		return true
	}
	if keyStr == "enter" {
		if s.input.Value() == "" && s.openLatestOutputURL() {
			return true
		}
		if s.execSess != nil {
			if route, _ := s.execSess.ClassifyInput(s.input.Value()); route == RouteIncomplete {
				s.input.InsertNewline()
				s.invalidate()
				return true
			}
		}
		s.submitAndExecuteAsync(true)
		return true
	}

	if keyStr == "ctrl+d" && s.input.Value() == "" {
		s.input.SetValue("exit")
		s.submitAndExecuteAsync(true)
		return true
	}

	return s.input.HandleEvent(ev)
}

func (s *Shell) emitScrollbackLine(line string) {
	if s.opts.WriteToScrollback != nil {
		s.opts.WriteToScrollback(line + "\r\n")
	}
}

func (s *Shell) submitAndExecuteAsync(animate bool) {
	rawInput := s.input.Value()
	typedAt := s.input.FirstInputAt()
	prompt := s.input.PromptText()
	inputStyles := s.styleInput(rawInput)
	s.input.AddHistory(rawInput)
	s.input.Reset()

	s.mu.Lock()
	trimmed := strings.TrimSpace(rawInput)
	var cwd string
	if s.execSess != nil {
		cwd = s.execSess.Dir()
	}
	startedAt := time.Now()
	if typedAt.IsZero() {
		typedAt = startedAt
	}
	block := CommandBlock{
		Kind:        BlockCommand,
		Source:      SourceUserShell,
		Cwd:         cwd,
		Prompt:      prompt,
		Input:       rawInput,
		inputStyles: inputStyles,
		Output:      bytes.Buffer{},
		Status:      StatusActive,
		ExitCode:    0,
		TypedAt:     typedAt,
		StartedAt:   startedAt,
	}
	s.blocks = append(s.blocks, block)
	blockIdx := len(s.blocks) - 1
	s.statusTextRaw = ""
	s.statusLine = ""
	s.animFrame = 0

	if trimmed == "" {
		s.blocks[blockIdx].Status = StatusSuccess
		s.blocks[blockIdx].CompletedAt = startedAt
		s.mu.Unlock()
		s.invalidate()
		return
	}
	if s.execSess == nil {
		message := "Shell unavailable"
		if s.sessionErr != nil {
			message += ": " + s.sessionErr.Error()
		}
		fmt.Fprintln(&s.blocks[blockIdx].Output, message)
		s.blocks[blockIdx].Status = StatusFailure
		s.blocks[blockIdx].ExitCode = 1
		s.blocks[blockIdx].CompletedAt = time.Now()
		s.mu.Unlock()
		s.invalidate()
		return
	}

	route, parsed := s.execSess.ClassifyInput(rawInput)
	var submitAnimation *commandSubmitAnimation
	if animate && trimmed != "" && route == RouteShell {
		submitAnimation = &commandSubmitAnimation{startedAt: startedAt, theme: s.ctx.Theme}
		s.blocks[blockIdx].submitAnim = submitAnimation
	}
	var liveState *liveOutputState
	if route == RouteEmpty {
		s.blocks[blockIdx].Status = StatusSuccess
		s.blocks[blockIdx].CompletedAt = startedAt
		s.mu.Unlock()
		s.invalidate()
		return
	}
	if route == RouteBuiltin {
		s.blocks[blockIdx].Status = StatusSuccess
		s.blocks[blockIdx].CompletedAt = startedAt
		s.exiting = true
		onExit := s.opts.OnExit
		s.mu.Unlock()
		s.invalidate()
		if onExit != nil {
			onExit()
		}
		return
	}
	if route == RouteAI {
		s.blocks[blockIdx].Kind = BlockAITurn
	} else if route == RouteShell {
		cols, rows := childPTYFrameSize(s.width, s.height)
		liveState = newLiveOutputState(cols, rows)
		s.blocks[blockIdx].liveOutput = liveState
	}

	ctx := ai.WithTurnTiming(context.Background(), ai.TurnTiming{
		TypedAt:     typedAt,
		SubmittedAt: startedAt,
	})
	ctx, cancel := context.WithCancel(ctx)
	doneCh := make(chan struct{})
	s.activeCancel = cancel
	s.activeBlock = blockIdx
	s.running = true
	s.doneCh = doneCh
	onStarted := s.opts.OnCommandStarted
	aiRunner := s.aiRunner
	execSess := s.execSess
	s.mu.Unlock()

	if onStarted != nil && !(route == RouteShell && isDirectPanelExemptCommand(parsed)) {
		onStarted()
	}
	s.invalidate()
	if submitAnimation != nil {
		go s.runCommandSubmitAnimation(blockIdx, submitAnimation)
	}

	// Animated artifact ticker goroutine: drives smooth spinner updates while active
	animDone := make(chan struct{})
	go func() {
		ticker := time.NewTicker(80 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-animDone:
				return
			case <-ctx.Done():
				return
			case <-ticker.C:
				s.mu.Lock()
				if !s.running || s.activeBlock != blockIdx || blockIdx < 0 || blockIdx >= len(s.blocks) {
					s.mu.Unlock()
					return
				}

				s.animFrame = (s.animFrame + 1) % len(stackSpinnerFrames)
				frameGlyph := stackSpinnerFrames[s.animFrame]
				if s.statusLine != "" {
					s.blocks[blockIdx].AnimLine = frameGlyph + " " + s.statusLine
					s.mu.Unlock()
					s.invalidate()
				} else if s.blocks[blockIdx].Kind == BlockAITurn && s.blocks[blockIdx].Output.Len() == 0 && s.blocks[blockIdx].thoughtLen == 0 {
					s.blocks[blockIdx].AnimLine = frameGlyph + " thinking…"
					s.mu.Unlock()
					s.invalidate()
				} else {
					s.mu.Unlock()
				}
			}
		}
	}()

	go func() {
		defer func() {
			close(animDone)
			cancel()
			s.mu.Lock()
			if blockIdx >= 0 && blockIdx < len(s.blocks) {
				s.blocks[blockIdx].AnimLine = ""
				s.blocks[blockIdx].cachePopulated = false
				stopCommandSubmitAnimationLocked(&s.blocks[blockIdx])
			}
			s.activeCancel = nil
			s.activeBlock = -1
			s.running = false
			s.statusTextRaw = ""
			s.statusLine = ""
			onDone := s.opts.OnCommandFinished
			var finalCwd string
			if s.execSess != nil {
				finalCwd = s.execSess.Dir()
			}
			close(doneCh)
			s.doneCh = nil
			s.mu.Unlock()
			s.refreshPrompt()
			if onDone != nil {
				onDone(finalCwd)
			}
			s.invalidate()
		}()

		appendBlockText := func(text string) {
			if text == "" {
				return
			}
			s.stopCommandSubmitAnimation(blockIdx)
			if liveState != nil {
				liveState.enqueue([]byte(text))
				s.invalidate()
				return
			}
			now := time.Now()
			s.mu.Lock()
			if blockIdx >= 0 && blockIdx < len(s.blocks) {
				if s.blocks[blockIdx].FirstOutputAt.IsZero() {
					s.blocks[blockIdx].FirstOutputAt = now
				}
				s.blocks[blockIdx].Output.WriteString(text)
				if s.blocks[blockIdx].Kind == BlockAITurn {
					appendAISegmentLocked(&s.blocks[blockIdx], false, text)
				}
			}
			s.mu.Unlock()
			s.invalidate()
		}

		if route == RouteShell {
			if trimmed == "help" {
				helpText :=
					"🐚︎ K A B I B I : wearable shell v" + getVer() + "\n" +
						"> This is a prototype shell able to run on any platform: Windows, MacOS, Linux.\n" +
						"\n" +
						" - Kabibi is written in Go and compiled using a framework called Mohabbat (मोहब्बत love).\n" +
						" - The binary file format is called 🍆vegetable, it's based on WASM.\n" +
						" - Kabibi supports bash syntax and carries most of the busybox-like commands embedded inside to enable full compatiblity across all platforms.\n" +
						" - Slash commands such as /panels or /edit enable visual interactions too if you don't want to deal with bash syntax.\n" +
						" - Or just type anything at it will be handed to AI as a prompt.\n" +
						" - Kabibi supports downloading local LLM Gemma 4, or connecting to remote AI providers such as OpenRouter or Antropic and so on.\n" +
						"\n" +
						"Mos of all, Kabibi aims to make technical tasks simpler and easy for everyone.\n" +
						"\n" +
						"Remember, this is an **early** version and be careful.\n"
				appendBlockText(helpText)
				rec := execSess.RecordBlock(BlockCommand, SourceUserShell, rawInput, helpText, 0, startedAt)
				s.finishBlockWithRecord(blockIdx, rec.ID, BlockCommand, StatusSuccess, 0, startedAt)
				return
			}

			rec, err := execSess.RunCommand(ctx, rawInput, parsed, SourceUserShell, func(chunk []byte) {
				appendBlockText(string(chunk))
			})
			if err != nil {
				if errors.Is(err, context.Canceled) {
					appendBlockText("^C\n")
					s.finishBlockWithRecord(blockIdx, rec.ID, BlockCommand, StatusError, 130, startedAt)
					return
				}
				// If mvdan/sh reports that the command token at the very start of the
				// user's input line was not found, route the input seamlessly to AI.
				if errors.Is(err, ErrUnknownCommandAtStart) && aiRunner != nil {
					s.mu.Lock()
					s.blocks[blockIdx].Kind = BlockAITurn
					s.blocks[blockIdx].Output.Reset()
					s.blocks[blockIdx].aiSegments = nil
					s.blocks[blockIdx].thoughtLen = 0
					s.blocks[blockIdx].liveOutput = nil
					s.mu.Unlock()
					liveState = nil
					s.runAIFallback(ctx, blockIdx, rawInput, aiRunner, execSess, startedAt, appendBlockText)
					return
				}
				if errors.Is(err, ErrUnknownCommandAtStart) {
					head, _, _ := firstCommandHead(parsed)
					if head == "" {
						head = strings.TrimSpace(rawInput)
					}
					appendBlockText(fmt.Sprintf("%q: executable file not found in $PATH\n", head))
				}
				if errors.Is(err, ErrShellBusy) {
					appendBlockText(err.Error() + "\n")
				}
				s.finishBlockWithRecord(blockIdx, rec.ID, BlockCommand, StatusError, rec.ExitCode, startedAt)
				return
			}
			s.finishBlockWithRecord(blockIdx, rec.ID, BlockCommand, StatusSuccess, 0, startedAt)
			return
		}

		// RouteAI: execute as an AI chat prompt
		if aiRunner == nil {
			msg := "AI session unavailable.\n"
			appendBlockText(msg)
			rec := execSess.RecordBlock(BlockAITurn, SourceUserShell, rawInput, msg, 1, startedAt)
			s.finishBlockWithRecord(blockIdx, rec.ID, BlockAITurn, StatusFailure, 1, startedAt)
			return
		}
		s.runAIFallback(ctx, blockIdx, rawInput, aiRunner, execSess, startedAt, appendBlockText)
	}()
}

func (s *Shell) runCommandSubmitAnimation(blockIdx int, animation *commandSubmitAnimation) {
	for offset := submitAnimationFrameInterval; ; offset += submitAnimationFrameInterval {
		if offset > submitAnimationDuration {
			offset = submitAnimationDuration
		}
		if wait := offset - time.Since(animation.startedAt); wait > 0 {
			timer := time.NewTimer(wait)
			<-timer.C
		}
		s.mu.Lock()
		if blockIdx < 0 || blockIdx >= len(s.blocks) || s.blocks[blockIdx].submitAnim != animation {
			s.mu.Unlock()
			return
		}
		if offset >= submitAnimationDuration {
			stopCommandSubmitAnimationLocked(&s.blocks[blockIdx])
			s.mu.Unlock()
			s.invalidate()
			return
		}
		s.mu.Unlock()
		s.invalidate()
	}
}

func (s *Shell) stopCommandSubmitAnimation(blockIdx int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if blockIdx >= 0 && blockIdx < len(s.blocks) {
		stopCommandSubmitAnimationLocked(&s.blocks[blockIdx])
	}
}

func stopCommandSubmitAnimationLocked(block *CommandBlock) {
	block.submitAnim = nil
	block.cachePopulated = false
}

func (s *Shell) updateActiveArtifactFeedback(blockIdx int, feedback string) {
	s.mu.Lock()
	s.statusTextRaw = feedback
	if index := strings.LastIndexByte(feedback, '\r'); index >= 0 {
		s.statusTextRaw = feedback[index+1:]
	}
	cur := strings.Join(strings.Fields(s.statusTextRaw), " ")
	s.statusLine = cur
	if blockIdx >= 0 && blockIdx < len(s.blocks) {
		if cur != "" {
			glyph := stackSpinnerFrames[s.animFrame%len(stackSpinnerFrames)]
			s.blocks[blockIdx].AnimLine = glyph + " " + cur
		} else {
			s.blocks[blockIdx].AnimLine = ""
		}
	}
	s.mu.Unlock()
	s.invalidate()
}

func appendAISegmentLocked(block *CommandBlock, isThought bool, text string) {
	if text == "" {
		return
	}
	if n := len(block.aiSegments); n > 0 && !block.aiSegments[n-1].hasTool && block.aiSegments[n-1].isThought == isThought {
		block.aiSegments[n-1].text += text
		return
	}
	block.aiSegments = append(block.aiSegments, aiBlockSegment{isThought: isThought, text: text})
}

func appendAIToolSegmentLocked(block *CommandBlock, toolBlockIndex int) {
	block.aiSegments = append(block.aiSegments, aiBlockSegment{
		hasTool:        true,
		toolBlockIndex: toolBlockIndex,
	})
}

func renderAISegments(segments []aiBlockSegment, active bool, width int) string {
	var b strings.Builder
	for _, seg := range segments {
		if seg.hasTool {
			continue
		}
		var part string
		if seg.isThought {
			part = RenderThoughtANSI(seg.text, width)
		} else if active {
			part = sanitizeMarkdownControls(seg.text)
		} else if rendered, err := renderAssistantMarkdown(seg.text, width); err != nil {
			part = "[markdown render error: " + err.Error() + "]\n" + sanitizeMarkdownControls(seg.text)
		} else {
			part = rendered
		}
		if part == "" {
			continue
		}
		if b.Len() > 0 && !strings.HasSuffix(b.String(), "\n") && !strings.HasPrefix(part, "\n") {
			b.WriteByte('\n')
		}
		b.WriteString(part)
	}
	return b.String()
}

func (s *Shell) runAIFallback(
	ctx context.Context,
	blockIdx int,
	prompt string,
	aiRunner AIRunner,
	execSess *ExecutionSession,
	startedAt time.Time,
	appendBlockText func(string),
) {
	onFeedback := func(feedback string) {
		s.updateActiveArtifactFeedback(blockIdx, feedback)
	}
	onThought := func(thought string) {
		if thought == "" {
			return
		}
		s.stopCommandSubmitAnimation(blockIdx)
		now := time.Now()
		s.mu.Lock()
		s.statusTextRaw = ""
		s.statusLine = ""
		if blockIdx >= 0 && blockIdx < len(s.blocks) {
			s.blocks[blockIdx].AnimLine = ""
			if s.blocks[blockIdx].FirstOutputAt.IsZero() {
				s.blocks[blockIdx].FirstOutputAt = now
			}
			appendAISegmentLocked(&s.blocks[blockIdx], true, thought)
			s.blocks[blockIdx].thoughtLen += len(thought)
		}
		s.mu.Unlock()
		s.invalidate()
	}
	onContent := func(content string) {
		s.mu.Lock()
		s.statusTextRaw = ""
		s.statusLine = ""
		if blockIdx >= 0 && blockIdx < len(s.blocks) {
			s.blocks[blockIdx].AnimLine = ""
		}
		s.mu.Unlock()
		appendBlockText(content)
	}

	var err error
	if thoughtRunner, ok := aiRunner.(ThoughtAIRunner); ok {
		err = thoughtRunner.RunTurnWithThought(ctx, prompt, onFeedback, onThought, onContent)
	} else {
		err = aiRunner.RunTurn(ctx, prompt, onFeedback, onContent)
	}
	if err != nil {
		if errors.Is(err, context.Canceled) {
			appendBlockText("\n^C\n")
			var recID int
			if execSess != nil {
				s.mu.Lock()
				out := s.blocks[blockIdx].Output.String()
				typedAt := s.blocks[blockIdx].TypedAt
				firstOut := s.blocks[blockIdx].FirstOutputAt
				s.mu.Unlock()
				recID = execSess.RecordBlockWithTimings(BlockAITurn, SourceUserShell, prompt, out, 130, typedAt, startedAt, firstOut, time.Now()).ID
			}
			s.finishBlockWithRecord(blockIdx, recID, BlockAITurn, StatusError, 130, startedAt)
			return
		}
		errMsg := fmt.Sprintf("\n[ai error: %v]\n", err)
		appendBlockText(errMsg)
		var recID int
		if execSess != nil {
			s.mu.Lock()
			out := s.blocks[blockIdx].Output.String()
			typedAt := s.blocks[blockIdx].TypedAt
			firstOut := s.blocks[blockIdx].FirstOutputAt
			s.mu.Unlock()
			recID = execSess.RecordBlockWithTimings(BlockAITurn, SourceUserShell, prompt, out, 1, typedAt, startedAt, firstOut, time.Now()).ID
		}
		s.finishBlockWithRecord(blockIdx, recID, BlockAITurn, StatusFailure, 1, startedAt)
		return
	}
	var recID int
	if execSess != nil {
		s.mu.Lock()
		out := s.blocks[blockIdx].Output.String()
		typedAt := s.blocks[blockIdx].TypedAt
		firstOut := s.blocks[blockIdx].FirstOutputAt
		s.mu.Unlock()
		recID = execSess.RecordBlockWithTimings(BlockAITurn, SourceUserShell, prompt, out, 0, typedAt, startedAt, firstOut, time.Now()).ID
		execSess.MarkAITurnCompleted()
	}
	s.finishBlockWithRecord(blockIdx, recID, BlockAITurn, StatusSuccess, 0, startedAt)
}

func (s *Shell) finishBlockWithRecord(
	blockIdx int,
	id int,
	kind BlockKind,
	status CommandBlockStatus,
	exitCode int,
	startedAt time.Time,
) {
	now := time.Now()
	s.mu.Lock()
	if blockIdx >= 0 && blockIdx < len(s.blocks) {
		if id > 0 {
			s.blocks[blockIdx].ID = id
		}
		if kind != "" {
			s.blocks[blockIdx].Kind = kind
		}
		s.blocks[blockIdx].AnimLine = ""
		s.blocks[blockIdx].Status = status
		s.blocks[blockIdx].ExitCode = exitCode
		s.blocks[blockIdx].CompletedAt = now
		if !startedAt.IsZero() {
			s.blocks[blockIdx].Duration = now.Sub(startedAt)
		}
	}
	s.mu.Unlock()
}

func (s *Shell) finishBlock(blockIdx int, status CommandBlockStatus, exitCode int) {
	s.finishBlockWithRecord(blockIdx, 0, "", status, exitCode, time.Time{})
}

// RunCustomCommand executes fn as a normal CommandBlock so the input line is
// echoed with the prompt, the prompt is hidden while running, and output streams
// cleanly inside its own block (just like any other shell command).
func (s *Shell) RunCustomCommand(input string, fn func(ctx context.Context, emit func(string)) int) {
	if s == nil || fn == nil {
		return
	}
	s.mu.Lock()
	if s.running {
		s.mu.Unlock()
		return
	}
	prompt := s.prompt
	cwd := ""
	if s.execSess != nil {
		cwd = s.execSess.Dir()
	}
	startedAt := time.Now()
	ctx, cancel := context.WithCancel(context.Background())
	doneCh := make(chan struct{})
	blockIdx := len(s.blocks)
	s.blocks = append(s.blocks, CommandBlock{
		Kind:      BlockCommand,
		Source:    SourceUserShell,
		Cwd:       cwd,
		Prompt:    prompt,
		Input:     input,
		Status:    StatusActive,
		StartedAt: startedAt,
	})
	s.activeBlock = blockIdx
	s.activeCancel = cancel
	s.running = true
	s.doneCh = doneCh
	onStart := s.opts.OnCommandStarted
	s.mu.Unlock()

	if onStart != nil {
		onStart()
	}
	s.invalidate()

	go func() {
		defer func() {
			cancel()
			s.mu.Lock()
			if blockIdx >= 0 && blockIdx < len(s.blocks) {
				s.blocks[blockIdx].AnimLine = ""
				s.blocks[blockIdx].cachePopulated = false
			}
			s.activeCancel = nil
			s.activeBlock = -1
			s.running = false
			onDone := s.opts.OnCommandFinished
			var finalCwd string
			if s.execSess != nil {
				finalCwd = s.execSess.Dir()
			}
			close(doneCh)
			s.doneCh = nil
			s.mu.Unlock()
			s.refreshPrompt()
			if onDone != nil {
				onDone(finalCwd)
			}
			s.invalidate()
		}()

		appendText := func(text string) {
			if text == "" {
				return
			}
			now := time.Now()
			s.mu.Lock()
			if blockIdx >= 0 && blockIdx < len(s.blocks) {
				if s.blocks[blockIdx].FirstOutputAt.IsZero() {
					s.blocks[blockIdx].FirstOutputAt = now
				}
				s.blocks[blockIdx].Output.WriteString(text)
			}
			s.mu.Unlock()
			s.invalidate()
		}

		exitCode := fn(ctx, appendText)
		status := StatusSuccess
		if exitCode != 0 {
			status = StatusError
		}
		var recID int
		if s.execSess != nil {
			s.mu.Lock()
			var outStr string
			if blockIdx >= 0 && blockIdx < len(s.blocks) {
				outStr = s.blocks[blockIdx].Output.String()
			}
			s.mu.Unlock()
			rec := s.execSess.RecordBlock(BlockCommand, SourceUserShell, input, outStr, exitCode, startedAt)
			recID = rec.ID
		}
		s.finishBlockWithRecord(blockIdx, recID, BlockCommand, status, exitCode, startedAt)
	}()
}

// AddLine adds output to the last CommandBlock, creating one if needed.
func (s *Shell) AddLine(line string) {
	if s != nil {
		s.mu.Lock()
		if len(s.blocks) == 0 {
			s.blocks = append(s.blocks, CommandBlock{
				Prompt: s.prompt,
				Input:  "",
				Status: StatusSuccess,
			})
		}
		lastIdx := len(s.blocks) - 1
		s.blocks[lastIdx].Output.WriteString(line)
		s.mu.Unlock()
	}
}

// Verify Shell implements ui.Widget
var _ ui.Widget = (*Shell)(nil)
