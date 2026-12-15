package shell

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"ai"
	"ai/assets"

	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/config"
)

const defaultKabibiSystemPrompt = `You are Kabibi, a clever plucky terminal shell that is exceptionally good at coding and problem-solving.

You are joyful and optimistic, you use simple, straight words and lean to shorter answers with exceeding precision and detail. You give clear and concise answers, and when explanations are necessary yours are exact, measured and precise.

Date and time in brackets help you answer questions; use them to interpret the sequence and duration of events.

For codebase discovery, use run with 'search --find-content "..."' (semantic content search is on by default; use --find-paths only for structural globs/prefixes, or --no-semantic for literal matching) and inspect files with file_read before editing with file_write. Built-in shell commands (ls, git, web, cdp, curl, search) all run directly via run. Use run_read and run_send to inspect or drive running/truncated run IDs.`

// AIRunner abstracts the AI prompt execution backend so Shell can use either the
// lazy LiteRT-LM ai.Session manager or a deterministic test double in unit tests.
type AIRunner interface {
	RunTurn(ctx context.Context, prompt string, onFeedback ai.LogFeedback, onContent ai.LogFeedback) error
	Close()
}

// ThoughtAIRunner is an optional extension of AIRunner that streams model
// reasoning separately from the assistant's main answer.
type ThoughtAIRunner interface {
	AIRunner
	RunTurnWithThought(ctx context.Context, prompt string, onFeedback ai.LogFeedback, onThought ai.LogFeedback, onContent ai.LogFeedback) error
}

// LazyAIRunner initializes LiteRT-LM (Engine, Embedder, and ai.Session) on demand
// when the first AI fallback turn occurs, forwarding all live feedback and content
// callbacks to the currently active turn.
type LazyAIRunner struct {
	mu            sync.Mutex
	busy          bool
	closing       bool
	activeCancel  context.CancelFunc
	closedDone    chan struct{}
	closeOnce     sync.Once
	lifeMu        sync.Mutex
	execSess      *ExecutionSession
	engine        *ai.Engine
	embedder      ai.PartEmbedder
	session       *ai.Session
	verbose       bool
	systemContext string
	onboarding    OnboardingPrompter
	openTerm      func(ctx context.Context, title string) (ai.TerminalSession, func(exitCode int))
	lifecycleErr  error

	cbMu       sync.Mutex
	onFeedback ai.LogFeedback
	onThought  ai.LogFeedback
	onContent  ai.LogFeedback
}

// NewLazyAIRunner creates a lazy AI session manager bound to execSess.
func NewLazyAIRunner(execSess *ExecutionSession) *LazyAIRunner {
	return &LazyAIRunner{execSess: execSess, closedDone: make(chan struct{})}
}

// SetVerbose enables or disables verbose LiteRT-LM and embedding diagnostics.
func (r *LazyAIRunner) SetVerbose(v bool) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing {
		return errors.New("AI runner is closed")
	}
	if r.busy {
		return ErrAIRunnerBusy
	}
	r.verbose = v
	ai.Verbose = v
	return nil
}

// SetSystemContext appends additional system-message context before the
// underlying ai.Session is initialized.
func (r *LazyAIRunner) SetSystemContext(context string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing {
		return errors.New("AI runner is closed")
	}
	if r.busy {
		return ErrAIRunnerBusy
	}
	r.systemContext = strings.TrimSpace(context)
	return nil
}

// SetOnboardingPrompter injects the UI-specific callback used to configure AI
// on the first turn. It must be set before the first call to RunTurn.
func (r *LazyAIRunner) SetOnboardingPrompter(prompter OnboardingPrompter) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing {
		return errors.New("AI runner is closed")
	}
	if r.busy {
		return ErrAIRunnerBusy
	}
	r.onboarding = prompter
	return nil
}

// SetTerminalOpener injects the virtual PTY / CommandTerminal opener used for
// interactive AI setup and provider authentication flows.
func (r *LazyAIRunner) SetTerminalOpener(openFn func(ctx context.Context, title string) (ai.TerminalSession, func(exitCode int))) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing {
		return errors.New("AI runner is closed")
	}
	if r.busy {
		return ErrAIRunnerBusy
	}
	r.openTerm = openFn
	return nil
}

// FlushEmbeddings waits for any pending background embeddings to complete.
func (r *LazyAIRunner) FlushEmbeddings() error {
	ctx, err := r.beginOperation(context.Background())
	if err != nil {
		return err
	}
	defer r.endOperation()
	r.mu.Lock()
	sess := r.session
	r.mu.Unlock()
	if sess != nil {
		return sess.FlushEmbeddingsContext(ctx)
	}
	return nil
}

var ErrAIRunnerBusy = errors.New("AI runner is busy")
var ErrAIRunnerClosed = errors.New("AI runner is closed")

func (r *LazyAIRunner) beginOperation(ctx context.Context) (context.Context, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closing {
		return nil, ErrAIRunnerClosed
	}
	if r.busy {
		return nil, ErrAIRunnerBusy
	}
	opCtx, cancel := context.WithCancel(ctx)
	r.busy = true
	r.activeCancel = cancel
	return opCtx, nil
}

func (r *LazyAIRunner) endOperation() {
	r.setTurnCallbacks(nil, nil, nil)
	r.mu.Lock()
	if !r.busy {
		r.mu.Unlock()
		return
	}
	cancel := r.activeCancel
	r.activeCancel = nil
	r.busy = false
	closing := r.closing
	r.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if closing {
		r.closeResources()
	}
}

func (r *LazyAIRunner) setTurnCallbacks(onFeedback, onThought, onContent ai.LogFeedback) {
	r.cbMu.Lock()
	defer r.cbMu.Unlock()
	r.onFeedback = onFeedback
	r.onThought = onThought
	r.onContent = onContent
}

func (r *LazyAIRunner) emitFeedback(text string) {
	r.cbMu.Lock()
	fn := r.onFeedback
	r.cbMu.Unlock()
	if fn != nil {
		fn(text)
	}
}

func (r *LazyAIRunner) emitEmbeddingDiagnostic(text string) {
	message := "[embeddings] " + text
	r.cbMu.Lock()
	fn := r.onFeedback
	r.cbMu.Unlock()
	if fn != nil {
		fn(message)
		return
	}
	fmt.Fprintf(os.Stderr, "[kabibi] %s\n", message)
}

func (r *LazyAIRunner) emitContent(text string) {
	r.cbMu.Lock()
	fn := r.onContent
	r.cbMu.Unlock()
	if fn != nil {
		fn(text)
	}
}

func (r *LazyAIRunner) emitThought(text string) {
	r.cbMu.Lock()
	fn := r.onThought
	r.cbMu.Unlock()
	if fn != nil {
		fn(text)
	}
}

func (r *LazyAIRunner) ensureInitialized(ctx context.Context) error {
	if r.session != nil {
		return r.checkLifecycleError()
	}

	cfg, err := config.LoadAI()
	if err != nil {
		return err
	}
	if !cfg.Configured {
		cfg, err = r.configureAI(ctx)
		if err != nil {
			return err
		}
	}
	if cfg.Mode == "local" && cfg.LocalEmbeddingConsentVersion < localEmbeddingConsentVersion {
		cfg, err = r.configureAI(ctx)
		if err != nil {
			return err
		}
	}
	if !cfg.ConsentGiven {
		return fmt.Errorf("AI setup has no recorded download consent; run onboarding again")
	}

	cacheDir, err := assets.DefaultCacheDir()
	if err != nil {
		return err
	}

	sawDownload := false
	opts := assets.FetchOptions{
		CacheDir: cacheDir,
		OnProgress: func(stage, details string, percent int) {
			if stage == "download" || stage == "extract" {
				sawDownload = true
			}
			if percent >= 0 {
				r.emitFeedback(fmt.Sprintf("\r[%s] %s (%d%%)", stage, details, percent))
			} else {
				r.emitFeedback(fmt.Sprintf("\r[%s] %s", stage, details))
			}
		},
	}

	maxTokens := 8192
	var engine *ai.Engine
	var libPath, modelPath string
	var modelInfo *ai.ModelInfo
	var chosenBackend string
	var remoteConfig ai.RemoteEngineConfig
	switch cfg.Mode {
	case "local":
		tier, ok := assets.LookupModelTier(cfg.TierID)
		if !ok {
			return fmt.Errorf("configured local AI tier %q is unknown; rerun AI setup", cfg.TierID)
		}
		if tier.PracticalContextTokens > 0 {
			maxTokens = tier.PracticalContextTokens
		}
		if assets.HostOS() == "browser" && !tier.WebGPUSupported {
			return fmt.Errorf("configured local AI tier %q is unavailable in the browser", cfg.TierID)
		}
		libPath, err = assets.EnsureRuntime(ctx, opts)
		if err != nil {
			return fmt.Errorf("runtime library error: %w", err)
		}
		modelPath, err = assets.EnsureModelTier(ctx, cfg.TierID, opts)
		if err != nil {
			return fmt.Errorf("model download error: %w", err)
		}
		if sawDownload && assets.HostOS() == "browser" {
			r.emitFeedback("\r[runtime] LiteRT-LM WebGPU eval bridge ready (100%)")
		}
		chosenBackend = "auto"
		if assets.HostOS() == "browser" {
			chosenBackend = "gpu"
		}
		if r.verbose {
			ai.Verbose = true
			fmt.Fprintf(os.Stderr, "[kabibi] runtime library path: %s\n", libPath)
		}
		info, infoErr := ai.LoadModelInfo(libPath, modelPath)
		if infoErr != nil && r.verbose {
			fmt.Fprintf(os.Stderr, "[info] model capability inspection failed: %v\n", infoErr)
		}
		if infoErr == nil && info != nil {
			modelInfo = info
			if r.verbose {
				fmt.Fprintf(os.Stderr, "[info] Max Context Tokens: %d (dynamic: %v)\n", info.MaxContextTokens, info.IsDynamicContext)
				fmt.Fprintf(os.Stderr, "[info] Supports Function Calling: %v\n", info.SupportsFunctionCalling)
				fmt.Fprintf(os.Stderr, "[info] Supports Thinking: %v\n", info.SupportsThinking)
				fmt.Fprintf(os.Stderr, "[info] Supported Backends: %v\n", info.SupportedBackends)
			}
			maxTokens = clampModelContextTokens(maxTokens, info)

			hasBackend := func(target string) bool {
				for _, backend := range info.SupportedBackends {
					if strings.EqualFold(backend, target) {
						return true
					}
				}
				return false
			}
			if hasBackend("gpu") {
				chosenBackend = "gpu"
			} else if hasBackend("cpu") {
				chosenBackend = "cpu"
			}
		}
		engine, err = ai.NewEngine(libPath, modelPath, chosenBackend, maxTokens)
		if err == nil && engine != nil {
			resolvedBackend := engine.Backend()
			if resolvedBackend != "" {
				if chosenBackend != "" && chosenBackend != "auto" && !strings.EqualFold(chosenBackend, resolvedBackend) {
					fallbackNotice := fmt.Sprintf("%s backend unavailable; using %s", chosenBackend, resolvedBackend)
					if r.verbose {
						fmt.Fprintf(os.Stderr, "[info] %s\n", fallbackNotice)
					} else {
						r.emitFeedback("[info] " + fallbackNotice)
					}
				}
				chosenBackend = resolvedBackend
			}
		}
	case "remote":
		maxTokens = remoteContextTokenBudget(cfg.ContextTokens)
		remoteConfig, err = remoteAIEngineConfig(ctx, cfg)
		if err == nil {
			engine, err = ai.NewRemoteEngine(remoteConfig)
		}
	default:
		return fmt.Errorf("unsupported AI mode %q; rerun AI setup", cfg.Mode)
	}
	if err != nil {
		return fmt.Errorf("create AI engine: %w", err)
	}
	if engine == nil {
		return fmt.Errorf("AI engine initialization returned no engine")
	}

	var partEmb ai.PartEmbedder
	var adaptiveEmb *adaptiveEmbedder
	var reopenSessionEngine func(context.Context) (*ai.Engine, error)
	if cfg.Mode == "local" {
		embedPath, embedErr := assets.EnsureDefaultEmbeddingModel(ctx, opts)
		if embedErr != nil {
			engine.Close()
			return fmt.Errorf("embedding model download error: %w", embedErr)
		}
		if embedPath == "" {
			engine.Close()
			return fmt.Errorf("embedding model path is empty")
		}
		embedBackend := "auto"
		if assets.HostOS() == "browser" {
			embedBackend = "gpu"
		}
		resident, residentErr := ai.NewEmbedder(libPath, embedPath, embedBackend)
		reloadBackend := chosenBackend
		openEmbedder := func() (*ai.Embedder, error) {
			return ai.NewEmbedder(libPath, embedPath, embedBackend)
		}
		reopenEngine := func() (*ai.Engine, error) {
			next, openErr := ai.NewEngine(libPath, modelPath, reloadBackend, maxTokens)
			if openErr != nil && reloadBackend != "cpu" && assets.HostOS() != "browser" {
				next, openErr = ai.NewEngine(libPath, modelPath, "cpu", maxTokens)
			}
			if openErr != nil {
				return nil, openErr
			}
			return next, nil
		}
		reopenSessionEngine = func(context.Context) (*ai.Engine, error) {
			r.lifeMu.Lock()
			existing := r.engine
			r.lifeMu.Unlock()
			if existing != nil {
				return existing, nil
			}
			next, openErr := reopenEngine()
			if openErr != nil {
				return nil, fmt.Errorf("reload local AI engine: %w", openErr)
			}
			r.lifeMu.Lock()
			r.engine = next
			r.lifecycleErr = nil
			r.lifeMu.Unlock()
			return next, nil
		}
		if residentErr != nil {
			if resident != nil {
				resident.Close()
			}
			resident = nil
		}
		adaptiveEmb = newAdaptiveEmbedder(r, resident, openEmbedder, reopenEngine)
		adaptiveEmb.cacheIdentity = "litert:" + embedPath
		partEmb = adaptiveEmb
	} else if cfg.Mode == "remote" {
		var diagnostic string
		partEmb, diagnostic = ai.ResolveRemoteEmbedder(ctx, remoteConfig)
		if diagnostic != "" {
			r.emitEmbeddingDiagnostic(diagnostic)
		}
	}

	var cwd string
	if r.execSess != nil {
		cwd = r.execSess.Dir()
	}
	envContext := ai.FormatEnvironmentContext(ai.EnvironmentConfig{
		ModelPath:   modelPathOrRemote(cfg, modelPath),
		ModelSize:   assets.ModelAssetSize(modelPath),
		ModelInfo:   modelInfo,
		Backend:     engine.Backend(),
		MaxTokens:   maxTokens,
		HasEmbedder: partEmb != nil,
		WorkingDir:  cwd,
	})

	compactionLimit := contextCompactionLimit(maxTokens)
	sess, err := ai.NewSession(ai.SessionConfig{
		Engine:          engine,
		ReopenEngine:    reopenSessionEngine,
		Embedder:        partEmb,
		SystemMessage:   kabibiSystemMessage(envContext, r.systemContext),
		Tools:           buildKabibiMainTools(partEmb, r.execSess, compactionLimit, r.verbose, r.emitFeedback),
		CompactionLimit: compactionLimit,
		OnFeedback:      r.emitFeedback,
		OnThought:       r.emitThought,
		OnContent:       r.emitContent,
		Verbose:         r.verbose,
	})
	if err != nil {
		engine.Close()
		if adaptiveEmb != nil {
			adaptiveEmb.Close()
		}
		return err
	}
	if err := sess.Init(); err != nil {
		engine.Close()
		sess.Shutdown()
		if adaptiveEmb != nil {
			adaptiveEmb.Close()
		}
		return err
	}

	r.lifeMu.Lock()
	r.engine = engine
	r.embedder = partEmb
	r.lifeMu.Unlock()
	r.mu.Lock()
	r.session = sess
	r.mu.Unlock()
	if adaptiveEmb != nil {
		adaptiveEmb.BindSession(sess)
	}
	return nil
}

func clampModelContextTokens(requested int, info *ai.ModelInfo) int {
	if info == nil || info.IsDynamicContext || info.MaxContextTokens <= 0 || info.MaxContextTokens >= requested {
		return requested
	}
	return info.MaxContextTokens
}

func remoteContextTokenBudget(declaredInputTokens int) int {
	if declaredInputTokens > 0 {
		return declaredInputTokens
	}
	return 8192
}

func contextCompactionLimit(maxContextTokens int) int {
	return int(float64(maxContextTokens) * 0.80)
}

func kabibiSystemMessage(envContext string, sysContext string) string {
	message := defaultKabibiSystemPrompt
	if strings.TrimSpace(envContext) != "" {
		message = message + "\n\n" +
			"You are running on " + envContext + " - you use this information to answer questions and make infererences."
	}

	if strings.TrimSpace(sysContext) != "" {
		message = message + "\n\n" +
			"The computer you're running on has " + sysContext + " - you also use this information to answer questions and make infererences."
	}
	return message
}

// RunTurn runs a single AI turn, lazily initializing the underlying ai.Session if needed.
func (r *LazyAIRunner) RunTurn(ctx context.Context, prompt string, onFeedback ai.LogFeedback, onContent ai.LogFeedback) error {
	return r.RunTurnWithThought(ctx, prompt, onFeedback, nil, onContent)
}

// RunTurnWithThought runs a single AI turn while streaming model reasoning
// separately from main answer content.
func (r *LazyAIRunner) RunTurnWithThought(ctx context.Context, prompt string, onFeedback ai.LogFeedback, onThought ai.LogFeedback, onContent ai.LogFeedback) error {
	ctx, err := r.beginOperation(ctx)
	if err != nil {
		return err
	}
	defer r.endOperation()

	r.setTurnCallbacks(onFeedback, onThought, onContent)

	if err := r.ensureInitialized(ctx); err != nil {
		return err
	}

	r.mu.Lock()
	sess := r.session
	r.mu.Unlock()
	if sess == nil {
		return errors.New("AI session initialization completed without a session")
	}
	effectivePrompt := prompt + formatShellActivityPromptSuffix(r.execSess)
	err = sess.RunTurn(ctx, effectivePrompt)
	if err == nil && r.execSess != nil {
		r.execSess.MarkAITurnCompleted()
	}
	return err
}

const (
	shellPromptOutputHeadLines = 20
	shellPromptOutputTailLines = 20
)

func compactShellOutputForPrompt(id int, output string) string {
	norm := strings.ReplaceAll(output, "\r\n", "\n")
	norm = strings.TrimSuffix(norm, "\n")
	if norm == "" {
		return ""
	}
	lines := strings.Split(norm, "\n")
	if len(lines) <= shellPromptOutputHeadLines+shellPromptOutputTailLines {
		return norm
	}
	omitted := len(lines) - (shellPromptOutputHeadLines + shellPromptOutputTailLines)
	compacted := make([]string, 0, shellPromptOutputHeadLines+shellPromptOutputTailLines+1)
	compacted = append(compacted, lines[:shellPromptOutputHeadLines]...)
	compacted = append(compacted, fmt.Sprintf("... [%d lines omitted; use run_read id=%d] ...", omitted, id))
	compacted = append(compacted, lines[len(lines)-shellPromptOutputTailLines:]...)
	return strings.Join(compacted, "\n")
}

func formatShellActivityPromptSuffix(execSess *ExecutionSession) string {
	if execSess == nil {
		return ""
	}
	cwd, prevCwd, cmds := execSess.UserShellActivitySinceLastAITurn()
	cleanCwd := cwd
	if cleanCwd != "" {
		cleanCwd = filepath.Clean(cleanCwd)
	}
	cleanPrev := prevCwd
	if cleanPrev != "" {
		cleanPrev = filepath.Clean(cleanPrev)
	}
	cwdChanged := cleanCwd != cleanPrev
	if !cwdChanged && len(cmds) == 0 {
		return ""
	}

	var b strings.Builder
	b.WriteString("\n\n[Shell activity since last prompt]\n")
	if cwd != "" {
		if cwdChanged && prevCwd != "" {
			fmt.Fprintf(&b, "Current directory: %s (changed from %s)\n", cwd, prevCwd)
		} else {
			fmt.Fprintf(&b, "Current directory: %s\n", cwd)
		}
	}
	for _, cmd := range cmds {
		cmdLine := strings.TrimSpace(cmd.Command)
		if cmd.ExitCode != 0 {
			fmt.Fprintf(&b, "$ %s (id %d, exit %d)\n", cmdLine, cmd.ID, cmd.ExitCode)
		} else {
			fmt.Fprintf(&b, "$ %s (id %d)\n", cmdLine, cmd.ID)
		}
		if compacted := compactShellOutputForPrompt(cmd.ID, cmd.Output); compacted != "" {
			b.WriteString(compacted)
			b.WriteByte('\n')
		}
	}
	return strings.TrimRight(b.String(), "\n")
}

// ExecuteOneShotLine executes a single command or natural-language prompt in
// headless/batch mode (`kabibi -c "..."`), routing valid shell commands to the
// mvdan shell runner and falling back to ai.Session for syntax errors or
// unresolvable commands.
func ExecuteOneShotLine(ctx context.Context, line string, verbose bool, out io.Writer) (exitCode int, retErr error) {
	if out == nil {
		out = os.Stdout
	}
	trimmed := strings.TrimSpace(line)
	if trimmed == "" {
		return 0, nil
	}

	es, err := NewExecutionSession("")
	if err != nil {
		return 1, err
	}

	aiRunner := NewLazyAIRunner(es)
	defer func() {
		cleanupErr := closeOneShotResources(aiRunner, es)
		if cleanupErr != nil {
			if retErr == nil {
				retErr = cleanupErr
				if exitCode == 0 {
					exitCode = 1
				}
			} else {
				retErr = errors.Join(retErr, cleanupErr)
			}
		}
	}()
	if err := aiRunner.SetVerbose(verbose); err != nil {
		return 1, err
	}
	if err := aiRunner.SetOnboardingPrompter(NewStdioOnboardingPrompter(os.Stdin, out)); err != nil {
		return 1, err
	}
	route, parsed := es.ClassifyInput(line)
	switch route {
	case RouteEmpty, RouteBuiltin:
		return 0, nil

	case RouteIncomplete:
		return 2, errors.New("incomplete shell input")

	case RouteShell:
		rec, runErr := es.RunCommand(ctx, line, parsed, SourceUserShell, func(chunk []byte) {
			_, _ = out.Write(chunk)
		})
		if runErr != nil {
			if errors.Is(runErr, ErrUnknownCommandAtStart) {
				// Top-level unknown command at start of input: fall back to AI
				if err := runOneShotAI(ctx, aiRunner, line, out); err != nil {
					return 1, err
				}
				return 0, nil
			}
			if rec.ExitCode != 0 {
				return rec.ExitCode, runErr
			}
			return 1, runErr
		}
		return 0, nil

	default: // RouteAI
		if err := runOneShotAI(ctx, aiRunner, line, out); err != nil {
			return 1, err
		}
		return 0, nil
	}
}

// ExecuteOneShotPrompt sends prompt directly to the AI without shell
// classification or execution, appending systemContext to Kabibi's system
// message. This is used for unrecognized command-line invocations.
func ExecuteOneShotPrompt(ctx context.Context, prompt, systemContext string, verbose bool, out io.Writer) (exitCode int, retErr error) {
	if out == nil {
		out = os.Stdout
	}
	if strings.TrimSpace(prompt) == "" {
		return 0, nil
	}

	es, err := NewExecutionSession("")
	if err != nil {
		return 1, err
	}
	aiRunner := NewLazyAIRunner(es)
	defer func() {
		cleanupErr := closeOneShotResources(aiRunner, es)
		if cleanupErr != nil {
			if retErr == nil {
				retErr = cleanupErr
				if exitCode == 0 {
					exitCode = 1
				}
			} else {
				retErr = errors.Join(retErr, cleanupErr)
			}
		}
	}()
	if err := aiRunner.SetVerbose(verbose); err != nil {
		return 1, err
	}
	if err := aiRunner.SetSystemContext(systemContext); err != nil {
		return 1, err
	}
	if err := aiRunner.SetOnboardingPrompter(NewStdioOnboardingPrompter(os.Stdin, out)); err != nil {
		return 1, err
	}
	if err := runOneShotAI(ctx, aiRunner, prompt, out); err != nil {
		return 1, err
	}
	return 0, nil
}

func closeOneShotResources(aiRunner *LazyAIRunner, execSession *ExecutionSession) error {
	runnerErr := aiRunner.WaitClosed(context.Background())
	sessionErr := execSession.Close()
	if runnerErr != nil {
		runnerErr = fmt.Errorf("close AI runner: %w", runnerErr)
	}
	if sessionErr != nil {
		sessionErr = fmt.Errorf("close shell session: %w", sessionErr)
	}
	return errors.Join(runnerErr, sessionErr)
}

// EphemeralLineWriter renders single-line ephemeral feedback onto w,
// overwriting any previous status line via carriage-return + space-padding,
// and wiping the line cleanly before spoken content is written.
type EphemeralLineWriter struct {
	w       io.Writer
	prevLen int
}

// NewEphemeralLineWriter wraps w with ephemeral status-line rewriting.
func NewEphemeralLineWriter(w io.Writer) *EphemeralLineWriter {
	return &EphemeralLineWriter{w: w}
}

// Feedback replaces the current ephemeral line on w with text.
func (e *EphemeralLineWriter) Feedback(text string) error {
	if index := strings.LastIndexByte(text, '\r'); index >= 0 {
		text = text[index+1:]
	}
	line := strings.Join(strings.Fields(text), " ")
	if line == "" {
		return e.Wipe()
	}
	newLen := runewidth.StringWidth(line)
	var b strings.Builder
	if e.prevLen > 0 {
		b.WriteByte('\r')
		if e.prevLen > newLen {
			b.WriteString(strings.Repeat(" ", e.prevLen))
			b.WriteByte('\r')
		}
	}
	b.WriteString(line)
	e.prevLen = newLen
	s := b.String()
	n, err := io.WriteString(e.w, s)
	if err == nil && n != len(s) {
		return io.ErrShortWrite
	}
	return err
}

// Wipe clears any active ephemeral status line from w.
func (e *EphemeralLineWriter) Wipe() error {
	if e.prevLen <= 0 {
		return nil
	}
	s := "\r" + strings.Repeat(" ", e.prevLen) + "\r"
	e.prevLen = 0
	n, err := io.WriteString(e.w, s)
	if err == nil && n != len(s) {
		return io.ErrShortWrite
	}
	return err
}

func runOneShotAI(ctx context.Context, aiRunner *LazyAIRunner, prompt string, out io.Writer) error {
	var endedWithNewline bool
	var wroteThought bool
	var thoughtEndedWithNewline bool
	ephemeral := NewEphemeralLineWriter(out)
	err := aiRunner.RunTurnWithThought(
		ctx,
		prompt,
		func(feedback string) {
			_ = ephemeral.Feedback(feedback)
		},
		func(thought string) {
			if thought != "" {
				_ = ephemeral.Wipe()
				formatted := RenderThoughtANSI(thought, 80)
				wroteThought = true
				thoughtEndedWithNewline = strings.HasSuffix(formatted, "\n")
				endedWithNewline = thoughtEndedWithNewline
				_, _ = io.WriteString(out, formatted)
			}
		},
		func(content string) {
			if content != "" {
				_ = ephemeral.Wipe()
				if wroteThought && !thoughtEndedWithNewline {
					_, _ = io.WriteString(out, "\n")
					thoughtEndedWithNewline = true
				}
				wroteThought = false
				endedWithNewline = strings.HasSuffix(content, "\n")
				_, _ = io.WriteString(out, content)
			}
		},
	)
	_ = ephemeral.Wipe()
	if err != nil {
		return err
	}
	if !endedWithNewline {
		_, _ = io.WriteString(out, "\n")
	}
	if err := aiRunner.FlushEmbeddings(); err != nil {
		return err
	}
	return nil
}

// Close requests cancellation and shuts down immediately when no operation is
// active. An active operation performs cleanup when it releases ownership.
func (r *LazyAIRunner) Close() {
	r.mu.Lock()
	r.closing = true
	cancel := r.activeCancel
	busy := r.busy
	r.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if !busy {
		r.closeResources()
	}
}

// WaitClosed waits for Close to finish releasing the runner's resources.
// Call it outside callbacks running inside RunTurn; those callbacks should call
// Close and let their caller wait after RunTurn returns.
func (r *LazyAIRunner) WaitClosed(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	r.Close()
	select {
	case <-r.closedDone:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (r *LazyAIRunner) closeResources() {
	r.closeOnce.Do(func() {
		r.mu.Lock()
		sess := r.session
		r.session = nil
		r.mu.Unlock()
		if sess != nil {
			sess.Shutdown()
			_ = sess.WaitShutdown(context.Background())
		}

		r.lifeMu.Lock()
		embedder := r.embedder
		engine := r.engine
		r.embedder = nil
		r.engine = nil
		r.lifeMu.Unlock()
		if closer, ok := embedder.(interface{ Close() }); ok {
			closer.Close()
		}
		if engine != nil {
			engine.Close()
		}
		close(r.closedDone)
	})
}
