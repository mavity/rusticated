package ui

import (
	"bufio"
	"encoding/base64"
	"fmt"
	"image/color"
	"io"
	"os"
	"os/signal"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/charmbracelet/x/ansi"
	"github.com/charmbracelet/x/input"
	"github.com/charmbracelet/x/term"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

const (
	themeQueryDebounce = time.Second
	themeQueryMaxWait  = 20 * time.Second
)

const kittyKeyboardFlags = ansi.KittyDisambiguateEscapeCodes |
	ansi.KittyReportAlternateKeys |
	ansi.KittyReportAllKeysAsEscapeCodes |
	ansi.KittyReportAssociatedKeys

// hostMsgKind represents the variant of a host coordination message.
type hostMsgKind int

const (
	hostMsgInput hostMsgKind = iota
	hostMsgInvalidate
	hostMsgDispatch
	hostMsgScrollback
	hostMsgResize
	hostMsgThemeQuery
	hostMsgStop
)

// hostMsg is a compound message passed to the Host's coordinator loop.
type hostMsg struct {
	kind       hostMsgKind
	inputEvent input.Event
	scrollback string
	fn         func()
}

// Host owns the terminal I/O loop, double-buffered frame engine, and widget tree.
//
// Thread safety: Invalidate may be called from any goroutine. All I/O is
// serialised through the central event loop goroutine via msgCh.
type Host struct {
	root    Widget
	verbose bool
	frameVT *terminal.Terminal

	// Double-buffered frames. currBuf holds the frame being built; prevBuf holds
	// the frame currently visible on screen. SwapBufCells exchanges their backing
	// arrays in O(1) after each flush, recycling both allocations indefinitely.
	currBuf terminal.CellBuf
	prevBuf terminal.CellBuf

	dirty atomic.Bool
	mu    sync.Mutex

	out *bufio.Writer

	// Logical cursor position returned by the focused widget tree.
	cursorX, cursorY                   int
	cursorVisible                      bool
	prevCursorX, prevCursorY           int
	prevCursorVisible, hasRenderedOnce bool
	allocHeight                        int // Peak allocated height of the active CellBuf region (1 .. ht)

	scrollbackMu    sync.Mutex
	scrollbackQueue []string

	msgCh         chan hostMsg
	stopCh        chan struct{}
	prevTermState *term.State // holds the saved terminal state needed to restore cooked mode on exit.

	theme                 Theme
	queryThemeColors      bool
	lastThemeQuery        time.Time
	themeQueryTimer       *time.Timer
	themeQueryWindowStart time.Time
	themeQueryStopped     bool
	themeQueryDebounceDur time.Duration
	themeQueryMaxWaitDur  time.Duration
}

// handleSignals installs platform-specific signal handlers.
// On Unix platforms, this sets up SIGWINCH (window resize) and SIGTERM (graceful stop).
// On Windows, this is a no-op; the console host manages resize events.
// Implementation is delegated to platform-specific files via initSignalHandlers.
func (h *Host) handleSignals() (cleanup func()) {
	return initSignalHandlers(h)
}

// NewHost creates a Host bound to the given root widget. Call Run to start the event loop.
func NewHost(root Widget, verbose bool) *Host {
	return &Host{
		root:    root,
		verbose: verbose,
		out:     bufio.NewWriterSize(os.Stdout, 256*1024),
		msgCh:   make(chan hostMsg, 256),
		stopCh:  make(chan struct{}),
		theme: Theme{
			DefaultForeground: 0xE5E5E5,
			DefaultBackground: 0x000000,
		},
	}
}

// Invalidate requests a redraw. Concurrent calls are coalesced: if a frame is
// already pending, the call returns immediately without spawning additional work.
func (h *Host) Invalidate() {
	h.invalidateCore(term.GetSize)
}

// Dispatch executes fn on the Host coordinator goroutine and schedules a redraw.
func (h *Host) Dispatch(fn func()) {
	if fn == nil {
		return
	}
	h.sendMsg(hostMsg{kind: hostMsgDispatch, fn: fn})
}

// CopyToClipboard emits an OSC 52 sequence to push text to the host terminal clipboard.
func (h *Host) CopyToClipboard(text string) {
	if h == nil {
		return
	}
	seq := "\x1b]52;c;" + base64.StdEncoding.EncodeToString([]byte(text)) + "\x07"
	h.Dispatch(func() {
		if h.out != nil {
			_, _ = h.out.WriteString(seq)
			_ = h.out.Flush()
		}
	})
}

func (h *Host) invalidateCore(
	_ func(fd uintptr) (w int, ht int, err error),
) {
	if h.dirty.Swap(true) {
		return // already scheduled; coalesced
	}
	h.sendMsg(hostMsg{kind: hostMsgInvalidate})
}

// Run enters terminal raw mode, delivers an initial frame, and blocks on the
// input loop until Stop is called or stdin closes.
func (h *Host) Run() error {
	return h.runCore(os.Stdin, os.Stdout, term.MakeRaw, term.Restore, term.GetSize)
}

// RunWithIO runs the full Host event loop against custom input/output streams,
// raw-mode hooks, and size query function. This allows deterministic end-to-end
// TUI tests to drive the exact same Host loop as production without mocking widgets.
func (h *Host) RunWithIO(
	in io.Reader,
	out io.Writer,
	makeRawFunc func(uintptr) (*term.State, error),
	restoreFunc func(uintptr, *term.State) error,
	getSizeFunc func(fd uintptr) (w, ht int, err error),
) error {
	return h.runCore(in, out, makeRawFunc, restoreFunc, getSizeFunc)
}

func (h *Host) runCore(
	in io.Reader,
	out io.Writer,
	makeRawFunc func(uintptr) (*term.State, error),
	restoreFunc func(uintptr, *term.State) error,
	getSizeFunc func(fd uintptr) (w, ht int, err error),
) (err error) {
	if h.verbose {
		fmt.Fprintf(os.Stderr, "[kabibi] Host.runCore entry: input=%T output=%T make_raw=%t get_size=%t\n", in, out, makeRawFunc != nil, getSizeFunc != nil)
	}
	if in == nil {
		in = os.Stdin
	}
	if out != nil {
		h.out = bufio.NewWriterSize(out, 256*1024)
	} else if h.out == nil {
		h.out = bufio.NewWriterSize(os.Stdout, 256*1024)
	}
	if getSizeFunc == nil {
		getSizeFunc = term.GetSize
	}

	// enterRawMode puts stdin into raw mode. Mouse tracking stays disabled so
	// the terminal handles normal mouse and scrollback behavior itself.
	// Uses golang.org/x/term.MakeRaw for cross-platform compatibility across
	// Linux, macOS, BSD, and Windows.
	state := &term.State{}

	var inputReader *input.Reader
	kittyKeyboardPushed := false

	defer func() {
		if inputReader != nil {
			_ = inputReader.Cancel()
			_ = inputReader.Close()
		}
		if h.hasRenderedOnce {
			// Move to the start of the line below the last occupied row (h.prevCursorY on exit),
			// clear any blank footer/slack rows below it, reset SGR color, and show the cursor.
			h.out.WriteString("\x1b[0m\r\n\x1b[2K\x1b[J\x1b[?25h")
		}
		if kittyKeyboardPushed {
			h.out.WriteString(ansi.PopKittyKeyboard(1))
		}
		h.out.WriteString("\x1b[?2004l\x1b[?1006l\x1b[?1000l")
		h.out.Flush()
		if restoreFunc != nil && state != nil {
			_ = restoreFunc(os.Stdin.Fd(), state)
		}
		h.prevTermState = nil
		if r := recover(); r != nil {
			panic(r)
		}
	}()

	if makeRawFunc != nil {
		state, err = makeRawFunc(os.Stdin.Fd())
		if err != nil {
			if h.verbose {
				fmt.Fprintf(os.Stderr, "[kabibi] Host.runCore makeRaw failed: fd=%d error=%v\n", os.Stdin.Fd(), err)
			}
			state = nil
			return err
		}
		if h.verbose {
			fmt.Fprintf(os.Stderr, "[kabibi] Host.runCore raw mode enabled: fd=%d state_present=%t\n", os.Stdin.Fd(), state != nil)
		}
	} else {
		if h.verbose {
			fmt.Fprintln(os.Stderr, "[kabibi] Host.runCore has no raw-mode hook")
		}
	}
	h.prevTermState = state
	h.queryThemeColors = true
	h.out.WriteString("\x1b[?1006l\x1b[?1000l\x1b[?2004h")
	h.out.Flush()
	if _, err = h.out.WriteString(ansi.PushKittyKeyboard(kittyKeyboardFlags)); err != nil {
		return fmt.Errorf("enable Kitty keyboard protocol: %w", err)
	}
	kittyKeyboardPushed = true
	if err = h.out.Flush(); err != nil {
		return fmt.Errorf("enable Kitty keyboard protocol: %w", err)
	}

	// exitRawMode is already deferred; recover catches widget panics and re-panics
	// after the terminal has been restored to cooked mode.
	defer func() {
		if r := recover(); r != nil {
			panic(r)
		}
	}()

	// WASI has no OS signals; signal.Notify starts a polling goroutine there.
	if runtime.GOOS != "wasip1" {
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, os.Interrupt)
		defer signal.Stop(sigCh)
		go func() {
			select {
			case <-sigCh:
				h.Stop()
			case <-h.stopCh:
			}
		}()
	}

	// Platform-specific signals (SIGTERM on Unix, SIGWINCH resize).
	cleanupSignals := h.handleSignals()
	defer cleanupSignals()

	// Initial render
	h.Invalidate()

	r, err := input.NewReader(newOSCCoalescingReader(in), "", 0)
	if err == nil {
		inputReader = r
		if h.verbose {
			fmt.Fprintln(os.Stderr, "[kabibi] Host.runCore input reader initialized")
		}
	} else {
		if h.verbose {
			fmt.Fprintf(os.Stderr, "[kabibi] Host.runCore input reader initialization failed: %v\n", err)
		}
	}

	// Start reading input in background producer goroutine
	inputDone := make(chan struct{})
	go func() {
		defer close(inputDone)
		if inputReader != nil {
			h.readInputLoopWithReader(inputReader)
		}
	}()

	// Run central event coordinator loop on this main host goroutine
	h.processLoop(getSizeFunc)
	h.stopThemeQuery()
	if h.verbose {
		fmt.Fprintln(os.Stderr, "[kabibi] Host.runCore process loop returned")
	}

	// Cancel and close the input reader so readInputLoop unblocks immediately when Stop() is called
	if inputReader != nil {
		_ = inputReader.Cancel()
		_ = inputReader.Close()
		inputReader = nil
	}
	return nil
}

// processLoop is the single coordinator loop that owns all access to h.root.
func (h *Host) processLoop(getSizeFunc func(fd uintptr) (w, ht int, err error)) {
	if h.verbose {
		fmt.Fprintln(os.Stderr, "[kabibi] Host.processLoop started")
	}
	for {
		select {
		case msg, ok := <-h.msgCh:
			if !ok {
				return
			}
			if msg.kind == hostMsgStop {
				if h.verbose {
					fmt.Fprintln(os.Stderr, "[kabibi] Host.processLoop received stop message")
				}
				return
			}
			if h.verbose {
				fmt.Fprintf(os.Stderr, "[kabibi] Host.processLoop received message kind=%d\n", msg.kind)
			}

			needsRender := false
			h.handleHostMsg(msg, &needsRender, getSizeFunc)

			// Drain any immediately pending messages to coalesce redraws
			for {
				select {
				case nextMsg, ok := <-h.msgCh:
					if !ok || nextMsg.kind == hostMsgStop {
						if h.verbose {
							fmt.Fprintf(os.Stderr, "[kabibi] Host.processLoop drained stop/closed channel: open=%t\n", ok)
						}
						if needsRender {
							h.runFrame(getSizeFunc)
						}
						return
					}
					h.handleHostMsg(nextMsg, &needsRender, getSizeFunc)
				default:
					goto drained
				}
			}

		drained:
			if needsRender {
				h.runFrame(getSizeFunc)
			}
		case <-h.stopCh:
			if h.verbose {
				fmt.Fprintln(os.Stderr, "[kabibi] Host.processLoop observed stop channel")
			}
			// Drain any final messages queued just before Stop() was invoked
			needsRender := h.dirty.Swap(false)
			for {
				select {
				case msg, ok := <-h.msgCh:
					if !ok || msg.kind == hostMsgStop {
						if h.verbose {
							fmt.Fprintf(os.Stderr, "[kabibi] Host.processLoop stop drain ended: open=%t\n", ok)
						}
						if needsRender {
							h.runFrame(getSizeFunc)
						}
						return
					}
					h.handleHostMsg(msg, &needsRender, getSizeFunc)
				default:
					if needsRender {
						h.runFrame(getSizeFunc)
					}
					return
				}
			}
		}
	}
}

func (h *Host) handleHostMsg(
	msg hostMsg,
	needsRender *bool,
	getSizeFunc func(fd uintptr) (w, ht int, err error),
) {
	switch msg.kind {
	case hostMsgInput:
		if handled, changed := h.handleThemeColorEvent(msg.inputEvent); handled {
			if changed {
				*needsRender = true
			}
			return
		}
		if h.root.HandleEvent(msg.inputEvent) {
			*needsRender = true
		}
	case hostMsgInvalidate:
		*needsRender = true
	case hostMsgDispatch:
		if msg.fn != nil {
			msg.fn()
		}
		*needsRender = true
	case hostMsgResize:
		*needsRender = true
	case hostMsgScrollback:
		h.runScrollbackFrame(getSizeFunc)
	case hostMsgThemeQuery:
		h.emitThemeQueryNow()
	}
}

func (h *Host) handleThemeColorEvent(ev input.Event) (handled bool, changed bool) {
	switch c := ev.(type) {
	case input.ForegroundColorEvent:
		if rgb, ok := colorToTerminalColor(c.Color); ok {
			h.mu.Lock()
			changed = !h.theme.HasDefaultFG || h.theme.DefaultForeground != rgb
			h.theme.DefaultForeground = rgb
			h.theme.HasDefaultFG = true
			h.mu.Unlock()
		}
		return true, changed
	case *input.ForegroundColorEvent:
		if c != nil {
			return h.handleThemeColorEvent(*c)
		}
		return true, false
	case input.BackgroundColorEvent:
		if rgb, ok := colorToTerminalColor(c.Color); ok {
			h.mu.Lock()
			changed = !h.theme.HasDefaultBG || h.theme.DefaultBackground != rgb
			h.theme.DefaultBackground = rgb
			h.theme.HasDefaultBG = true
			h.mu.Unlock()
		}
		return true, changed
	case *input.BackgroundColorEvent:
		if c != nil {
			return h.handleThemeColorEvent(*c)
		}
		return true, false
	default:
		return false, false
	}
}

func colorToTerminalColor(c color.Color) (terminal.Color, bool) {
	if c == nil {
		return 0, false
	}
	r, g, b, _ := c.RGBA()
	return terminal.Color((uint32(r>>8)&0xFF)<<16 | (uint32(g>>8)&0xFF)<<8 | (uint32(b>>8) & 0xFF)), true
}

func (h *Host) sendMsg(msg hostMsg) {
	if h.stopCh != nil {
		select {
		case <-h.stopCh:
			return
		default:
		}
	}
	if h.msgCh == nil {
		return
	}
	select {
	case h.msgCh <- msg:
	default:
		// Queue full fallback
		go func() {
			if h.stopCh != nil {
				select {
				case <-h.stopCh:
					return
				case h.msgCh <- msg:
				}
			} else {
				h.msgCh <- msg
			}
		}()
	}
}

// Stop signals the Run loop to exit.
func (h *Host) Stop() {
	select {
	case <-h.stopCh:
		if h.verbose {
			fmt.Fprintln(os.Stderr, "[kabibi] Host.Stop called after stop was already requested")
		}
	default:
		if h.verbose {
			fmt.Fprintf(os.Stderr, "[kabibi] Host.Stop called; caller stack:\n%s\n", debug.Stack())
		}
		close(h.stopCh)
		h.sendMsg(hostMsg{kind: hostMsgStop})
	}
}

// WriteToScrollback queues a line for scrollback archival and schedules a
// combined scroll-push + full-redraw cycle.
func (h *Host) WriteToScrollback(text string) {
	h.writeToScrollbackCore(text, term.GetSize)
}

func (h *Host) writeToScrollbackCore(
	text string,
	_ func(fd uintptr) (w, ht int, err error),
) {
	h.scrollbackMu.Lock()
	h.scrollbackQueue = append(h.scrollbackQueue, text)
	h.scrollbackMu.Unlock()

	h.sendMsg(hostMsg{kind: hostMsgScrollback, scrollback: text})
}

// ── Frame engine ─────────────────────────────────────────────────────────────

func (h *Host) renderRootFrame(width, height int) (terminal.CellBuf, terminal.CursorPos, error) {
	if h.frameVT == nil {
		h.frameVT = terminal.NewTerminal(width, height)
	}
	renderedANSI := h.root.Render(
		terminal.Rect{X: 0, Y: 0, W: width, H: height},
		RenderContext{
			Focused:         true,
			Invalidate:      h.Invalidate,
			Dispatch:        h.Dispatch,
			CopyToClipboard: h.CopyToClipboard,
			OnError: func(err error) {
				fmt.Fprintf(os.Stderr, "[kabibi] compose child widget: %v\n", err)
			},
			Theme: h.theme,
		},
	)
	frame, cursor, extent, err := h.frameVT.RenderANSIForComposition(renderedANSI, width, height)
	if err != nil {
		return terminal.CellBuf{}, terminal.CursorPos{}, err
	}
	if extent < 0 {
		extent = 0
	}
	if extent > height {
		extent = height
	}
	buf := terminal.NewCellBuf(width, extent)
	copy(buf.Cells(), frame.Cells()[:extent*width])
	return buf, cursor, nil
}

func (h *Host) runFrame(
	getSizeFunc func(fd uintptr) (w, ht int, err error),
) {
	h.dirty.Store(false)

	h.mu.Lock()
	defer h.mu.Unlock()

	w, ht, err := getSizeFunc(os.Stdout.Fd())
	if h.verbose {
		fmt.Fprintf(os.Stderr, "[kabibi] Host.runFrame size query: fd=%d width=%d height=%d error=%v\n", os.Stdout.Fd(), w, ht, err)
	}
	if err != nil {
		return
	}
	if w <= 0 || ht <= 0 {
		return
	}

	// Measure → Render: let the widget hierarchy declare space needs before layout.
	_ = h.root.Measure(Constraints{MaxW: w, MaxH: ht})
	rendered, cursor, err := h.renderRootFrame(w, ht)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[kabibi] render root widget: %v\n", err)
		return
	}
	if h.verbose {
		fmt.Fprintf(os.Stderr, "[kabibi] Host.runFrame rendered: width=%d height=%d occupied_height=%d cursor=(%d,%d) visible=%t\n",
			w, ht, rendered.Height, cursor.X, cursor.Y, cursor.Visible)
	}
	h.cursorX = cursor.X
	h.cursorY = cursor.Y
	h.cursorVisible = cursor.Visible

	occH := rendered.Height
	if occH < 1 {
		occH = 1
	}
	if occH > ht {
		occH = ht
	}

	// If callers pre-populated currBuf/prevBuf before first render (e.g. unit tests),
	// honor that initial allocation height.
	if h.allocHeight == 0 && h.currBuf.Height > 0 && !h.hasRenderedOnce {
		h.allocHeight = h.currBuf.Height
	}
	prevAlloc := h.allocHeight
	if occH > h.allocHeight {
		h.allocHeight = occH
	}
	if h.allocHeight > ht {
		h.allocHeight = ht
	}
	bufH := h.allocHeight
	if occH > bufH {
		bufH = occH
	}

	// Check if Render() enqueued scrollback ejection lines during this frame.
	h.scrollbackMu.Lock()
	sbLines := h.scrollbackQueue
	h.scrollbackQueue = nil
	h.scrollbackMu.Unlock()

	if len(sbLines) > 0 {
		h.flushScrollbackAndFrame(w, ht, occH, bufH, rendered, sbLines)
		return
	}

	widthChanged := h.currBuf.Width != w
	forceFull := !h.hasRenderedOnce || widthChanged
	if widthChanged {
		bufH = occH
		h.allocHeight = occH
		h.currBuf = terminal.NewCellBuf(w, bufH)
		h.prevBuf = terminal.NewCellBuf(w, bufH)
	} else if h.currBuf.Height != bufH {
		newCurr := terminal.NewCellBuf(w, bufH)
		newPrev := terminal.NewCellBuf(w, bufH)
		if h.hasRenderedOnce && h.prevBuf.Width == w {
			copyRows := h.prevBuf.Height
			if copyRows > bufH {
				copyRows = bufH
			}
			// If we are expanding the allocated footprint downward (bufH > prevAlloc),
			// step to the bottom of the old footprint and emit (bufH - prevAlloc) linefeeds
			// so the terminal opens (or scrolls) the new bottom rows cleanly before diffing.
			if prevAlloc > 0 && bufH > prevAlloc {
				extraRows := bufH - prevAlloc
				lastOldRow := prevAlloc - 1
				var expSb strings.Builder
				appendRelativeRow(&expSb, h.prevCursorY, lastOldRow)
				expSb.WriteString("\x1b[0m")
				for i := 0; i < extraRows; i++ {
					expSb.WriteString("\r\n")
				}
				h.out.WriteString(expSb.String())
				h.prevCursorY = bufH - 1
			}
			// If jumping straight to full-screen HUD height (bufH == ht) from a smaller stack,
			// leave newPrev blank so the entire W x ht composite buffer is painted in one pass.
			if !(bufH == ht && prevAlloc > 0 && prevAlloc < ht) {
				copy(newPrev.Cells()[:copyRows*w], h.prevBuf.Cells()[:copyRows*w])
			} else {
				forceFull = true
			}
		}
		h.currBuf = newCurr
		h.prevBuf = newPrev
	} else {
		blank := terminal.NewCellBuf(w, bufH)
		copy(h.currBuf.Cells(), blank.Cells())
	}

	// Copy the rendered occupied stack [0 : occH) into currBuf; any slack rows [occH : bufH) remain blank.
	copy(h.currBuf.Cells()[:occH*w], rendered.Cells()[:occH*w])

	// Span detection: find the minimum dirty row range.
	lineMin, lineMax, changed := h.spanDetect()
	if forceFull {
		lineMin = 0
		lineMax = bufH - 1
		changed = true
	}
	cursorChanged := forceFull ||
		h.cursorX != h.prevCursorX ||
		h.cursorY != h.prevCursorY ||
		h.cursorVisible != h.prevCursorVisible

	if !changed && !cursorChanged {
		return
	}

	if changed {
		h.emitDirtyRegion(lineMin, lineMax)
		// Buffer swap recycles both backing arrays without an O(W*H) copy.
		terminal.SwapBufCells(&h.currBuf, &h.prevBuf)
	} else {
		h.emitCursorOnly()
	}

	if h.hasRenderedOnce {
		h.scheduleThemeQueryLocked()
	}
	h.prevCursorX = h.cursorX
	h.prevCursorY = h.cursorY
	h.prevCursorVisible = h.cursorVisible
	h.hasRenderedOnce = true
}

// spanDetect performs a forward scan (find iMin) and backward scan (find iMax)
// over the flat cell arrays to locate the tightest changed index span.
// The row bounds follow directly from array indices and buffer width.
func (h *Host) spanDetect() (lineMin, lineMax int, changed bool) {
	curr := h.currBuf.Cells()
	prev := h.prevBuf.Cells()
	n := len(curr)
	if n == 0 || len(prev) != n {
		if n > 0 {
			return 0, h.currBuf.Height - 1, true
		}
		return 0, 0, false
	}

	iMin := -1
	for i := 0; i < n; i++ {
		if curr[i] != prev[i] {
			iMin = i
			break
		}
	}
	if iMin < 0 {
		return 0, 0, false
	}

	iMax := iMin
	for i := n - 1; i > iMin; i-- {
		if curr[i] != prev[i] {
			iMax = i
			break
		}
	}

	W := h.currBuf.Width
	return iMin / W, iMax / W, true
}

// appendRelativeRow formats relative vertical cursor movement from fromRow to toRow
// within h.currBuf into sb and returns the cursor to column 0.
func appendRelativeRow(sb *strings.Builder, fromRow, toRow int) {
	dy := toRow - fromRow
	if dy < 0 {
		fmt.Fprintf(sb, "\x1b[%dA", -dy)
	} else if dy > 0 {
		fmt.Fprintf(sb, "\x1b[%dB", dy)
	}
	sb.WriteString("\r")
}

// moveRelativeRow moves the terminal cursor vertically from fromRow to toRow
// within h.currBuf and returns the cursor to column 0.
func (h *Host) moveRelativeRow(fromRow, toRow int) {
	var sb strings.Builder
	appendRelativeRow(&sb, fromRow, toRow)
	h.out.WriteString(sb.String())
}

func (h *Host) emitDirtyRegion(lineMin, lineMax int) {
	// 1. Reposition relatively from the previous cursor row to lineMin.
	fromRow := 0
	if h.hasRenderedOnce {
		fromRow = h.prevCursorY
	}

	// 2. Serialise the dirty sub-slice in a single ToANSI pass.
	// Temporarily strip CharSoftWrap on the final row of subBuf so ToANSI always
	// ends on row lineMax (emitting exactly lineMax - lineMin newlines).
	subH := lineMax - lineMin + 1
	subBuf := terminal.NewSubBuf(h.currBuf, lineMin, subH)
	savedSoft := make([]terminal.Cell, subH)
	hasSoft := make([]bool, subH)
	if subBuf.Width > 0 {
		for y := 0; y < subH; y++ {
			c := subBuf.Get(subBuf.Width-1, y)
			if c.Style.HasAttribute(terminal.CharSoftWrap) {
				savedSoft[y] = c
				hasSoft[y] = true
				clean := c
				clean.Style = clean.Style.RemoveAttribute(terminal.CharSoftWrap)
				subBuf.Set(subBuf.Width-1, y, clean)
			}
		}
	}
	subAnsi := terminal.ToANSI(subBuf)
	if subBuf.Width > 0 {
		for y := 0; y < subH; y++ {
			if hasSoft[y] {
				subBuf.Set(subBuf.Width-1, y, savedSoft[y])
			}
		}
	}

	// 3. Assemble the entire rerender into ONE synchronized string chunk:
	// - Begin synchronized output
	// - Cursor movement to lineMin
	// - SGR reset (\x1b[0m) so BCE uses default background color
	// - Clear line (\x1b[2K)
	// - The ToANSI serialized cells
	// - Cursor positioning to (h.cursorX, h.cursorY) and visibility
	// - End synchronized output
	var sb strings.Builder
	sb.Grow(len(subAnsi) + 80)
	sb.WriteString("\x1b[?2026h")
	appendRelativeRow(&sb, fromRow, lineMin)
	sb.WriteString("\x1b[0m\x1b[2K")
	sb.WriteString(subAnsi)
	appendCursorPos(&sb, lineMax, h.cursorX, h.cursorY, h.cursorVisible)
	h.appendThrottledThemeQuery(&sb)
	sb.WriteString("\x1b[?2026l")

	// 4. Emit the entire frame in a single WriteString and Flush.
	h.out.WriteString(sb.String())
	flushErr := h.out.Flush()
	if h.verbose {
		fmt.Fprintf(os.Stderr, "[kabibi] Host.emitDirtyRegion: rows=%d..%d bytes=%d flush_error=%v\n", lineMin, lineMax, sb.Len(), flushErr)
	}
}

func (h *Host) appendThrottledThemeQuery(sb *strings.Builder) {
	if !h.queryThemeColors {
		return
	}
	if h.lastThemeQuery.IsZero() {
		h.lastThemeQuery = time.Now()
		sb.WriteString(ansi.RequestForegroundColor)
		sb.WriteString(ansi.RequestBackgroundColor)
		return
	}
	h.scheduleThemeQueryLocked()
}

func (h *Host) scheduleThemeQueryLocked() {
	if !h.queryThemeColors || h.themeQueryStopped {
		return
	}
	debounce := h.themeQueryDebounceDur
	if debounce <= 0 {
		debounce = themeQueryDebounce
	}
	maxWait := h.themeQueryMaxWaitDur
	if maxWait <= 0 {
		maxWait = themeQueryMaxWait
	}
	now := time.Now()
	if h.themeQueryWindowStart.IsZero() {
		h.themeQueryWindowStart = now
	}
	remainingMax := h.themeQueryWindowStart.Add(maxWait).Sub(now)
	if remainingMax < 0 {
		remainingMax = 0
	}
	delay := debounce
	if remainingMax < delay {
		delay = remainingMax
	}
	if h.themeQueryTimer == nil {
		h.themeQueryTimer = time.AfterFunc(delay, func() {
			h.sendMsg(hostMsg{kind: hostMsgThemeQuery})
		})
		return
	}
	h.themeQueryTimer.Reset(delay)
}

func (h *Host) emitThemeQueryNow() {
	h.mu.Lock()
	if !h.queryThemeColors || h.themeQueryStopped || h.out == nil {
		h.mu.Unlock()
		return
	}
	h.themeQueryWindowStart = time.Time{}
	h.lastThemeQuery = time.Now()
	_, _ = h.out.WriteString(ansi.RequestForegroundColor + ansi.RequestBackgroundColor)
	_ = h.out.Flush()
	h.mu.Unlock()
}

func (h *Host) stopThemeQuery() {
	h.mu.Lock()
	h.themeQueryStopped = true
	if h.themeQueryTimer != nil {
		h.themeQueryTimer.Stop()
		h.themeQueryTimer = nil
	}
	h.mu.Unlock()
}

func (h *Host) emitCursorOnly() {
	fromRow := 0
	if h.hasRenderedOnce {
		fromRow = h.prevCursorY
	}
	var sb strings.Builder
	appendCursorPos(&sb, fromRow, h.cursorX, h.cursorY, h.cursorVisible)
	h.out.WriteString(sb.String())
	h.out.Flush()
}

// appendCursorPos formats cursor movement from fromRow to (cursorX, cursorY) and visibility into sb.
func appendCursorPos(sb *strings.Builder, fromRow, cursorX, cursorY int, cursorVisible bool) {
	dy := cursorY - fromRow
	if dy < 0 {
		fmt.Fprintf(sb, "\x1b[%dA", -dy)
	} else if dy > 0 {
		fmt.Fprintf(sb, "\x1b[%dB", dy)
	}
	sb.WriteString("\r")
	if cursorX > 0 {
		fmt.Fprintf(sb, "\x1b[%dC", cursorX)
	}
	if cursorVisible {
		sb.WriteString("\x1b[?25h")
	} else {
		sb.WriteString("\x1b[?25l")
	}
}

func (h *Host) positionCursorFrom(fromRow int) {
	var sb strings.Builder
	appendCursorPos(&sb, fromRow, h.cursorX, h.cursorY, h.cursorVisible)
	h.out.WriteString(sb.String())
}

func (h *Host) flushScrollbackAndFrame(
	w, ht, occH, bufH int,
	rendered terminal.CellBuf,
	lines []string,
) {
	var normalizedLines []string
	for _, rawChunk := range lines {
		clean := strings.ReplaceAll(rawChunk, "\r\n", "\n")
		clean = strings.TrimSuffix(clean, "\n")
		normalizedLines = append(normalizedLines, strings.Split(clean, "\n")...)
	}
	scrollBuf := terminal.FromANSI(normalizedLines, w)

	h.currBuf = terminal.NewCellBuf(w, bufH)
	h.prevBuf = terminal.NewCellBuf(w, bufH)
	copy(h.currBuf.Cells()[:occH*w], rendered.Cells()[:occH*w])

	var sb strings.Builder
	if h.hasRenderedOnce && h.prevCursorY > 0 {
		fmt.Fprintf(&sb, "\x1b[%dA", h.prevCursorY)
	}
	if scrollBuf.Height > 0 {
		sb.WriteString("\x1b[0m\r\x1b[2K\x1b[J")
		sb.WriteString(terminal.ToANSI(scrollBuf))
		sb.WriteString("\r\n")
	}
	if sb.Len() > 0 {
		h.out.WriteString(sb.String())
	}

	h.hasRenderedOnce = false
	h.emitDirtyRegion(0, bufH-1)
	copy(h.prevBuf.Cells(), h.currBuf.Cells())
	h.prevCursorX = h.cursorX
	h.prevCursorY = h.cursorY
	h.prevCursorVisible = h.cursorVisible
	h.hasRenderedOnce = true
}

// ── Scrollback archival ───────────────────────────────────────────────────────

func (h *Host) runScrollbackFrame(
	getSizeFunc func(fd uintptr) (w int, ht int, err error),
) {
	h.dirty.Store(false)

	h.mu.Lock()
	defer h.mu.Unlock()

	// Early validation: query window dimensions first to prevent data loss.
	w, ht, err := getSizeFunc(os.Stdout.Fd())
	if err != nil || w <= 0 || ht <= 0 {
		return
	}

	// Drain the queue only after validation succeeds.
	h.scrollbackMu.Lock()
	lines := h.scrollbackQueue
	h.scrollbackQueue = nil
	h.scrollbackMu.Unlock()
	if len(lines) == 0 {
		return
	}

	_ = h.root.Measure(Constraints{MaxW: w, MaxH: ht})
	rendered, cursor, err := h.renderRootFrame(w, ht)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[kabibi] render root widget: %v\n", err)
		return
	}
	// Drain any extra scrollback chunks emitted during Render
	h.scrollbackMu.Lock()
	if len(h.scrollbackQueue) > 0 {
		lines = append(lines, h.scrollbackQueue...)
		h.scrollbackQueue = nil
	}
	h.scrollbackMu.Unlock()

	h.cursorX = cursor.X
	h.cursorY = cursor.Y
	h.cursorVisible = cursor.Visible

	occH := rendered.Height
	if occH < 1 {
		occH = 1
	}
	if occH > ht {
		occH = ht
	}
	if h.allocHeight == 0 && h.currBuf.Height > 0 && !h.hasRenderedOnce {
		h.allocHeight = h.currBuf.Height
	}
	if occH > h.allocHeight {
		h.allocHeight = occH
	}
	if h.allocHeight > ht {
		h.allocHeight = ht
	}
	bufH := h.allocHeight
	if occH > bufH {
		bufH = occH
	}

	h.flushScrollbackAndFrame(w, ht, occH, bufH, rendered, lines)
}

// ── Input loop ────────────────────────────────────────────────────────────────

// oscCoalescingReader ensures an OSC escape sequence (\x1b]... terminated by
// \x07 or \x1b\\) split across slow PTY reads (such as ConPTY -> WSL) is
// delivered complete to x/input.Reader so its 50ms escTimeout does not flush
// partial RGB payloads like "33/3333" as literal keystrokes.
type oscCoalescingReader struct {
	r   io.Reader
	buf []byte
}

func newOSCCoalescingReader(r io.Reader) io.Reader {
	if _, ok := r.(*oscCoalescingReader); ok {
		return r
	}
	return &oscCoalescingReader{r: r}
}

func hasIncompleteOSC(b []byte) bool {
	lastEsc := -1
	for i := 0; i+1 < len(b); i++ {
		if b[i] == 0x1b && b[i+1] == ']' {
			lastEsc = i
		}
	}
	if lastEsc < 0 {
		return false
	}
	tail := b[lastEsc+2:]
	for i := 0; i < len(tail); i++ {
		if tail[i] == 0x07 {
			return false
		}
		if tail[i] == 0x1b && i+1 < len(tail) && tail[i+1] == '\\' {
			return false
		}
	}
	return true
}

func (c *oscCoalescingReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if len(c.buf) > 0 {
		n := copy(p, c.buf)
		c.buf = c.buf[n:]
		return n, nil
	}
	n, err := c.r.Read(p)
	if n <= 0 || err != nil || !hasIncompleteOSC(p[:n]) {
		return n, err
	}
	var tmp [256]byte
	const maxOSC = 512
	acc := append([]byte(nil), p[:n]...)
	for hasIncompleteOSC(acc) && len(acc) < maxOSC {
		m, rerr := c.r.Read(tmp[:])
		if m > 0 {
			acc = append(acc, tmp[:m]...)
		}
		if rerr != nil {
			err = rerr
			break
		}
	}
	copied := copy(p, acc)
	if copied < len(acc) {
		c.buf = append(c.buf[:0], acc[copied:]...)
	}
	return copied, err
}

func (h *Host) readInputLoop(in io.Reader) {
	// Use x/input.Reader for robust, protocol-complete event handling.
	// Production passes os.Stdin; tests use an io.Pipe so the terminal boundary
	// stays real without injecting fake global terminal state.
	r, err := input.NewReader(newOSCCoalescingReader(in), "", 0)
	if err != nil {
		return
	}
	defer r.Close()
	h.readInputLoopWithReader(r)
}

func (h *Host) readInputLoopWithReader(r *input.Reader) {
	if h.verbose {
		fmt.Fprintln(os.Stderr, "[kabibi] Host input loop started")
	}
	for {
		if h.stopCh != nil {
			select {
			case <-h.stopCh:
				return
			default:
			}
		}

		resultCh := make(chan struct {
			events []input.Event
			err    error
		}, 1)
		go func() {
			events, err := r.ReadEvents()
			resultCh <- struct {
				events []input.Event
				err    error
			}{events: events, err: err}
		}()

		select {
		case <-h.stopCh:
			if h.verbose {
				fmt.Fprintln(os.Stderr, "[kabibi] Host input loop stopped")
			}
			return
		case res := <-resultCh:
			if res.err == io.EOF {
				if h.verbose {
					fmt.Fprintln(os.Stderr, "[kabibi] Host input reader reached EOF")
				}
				return
			}
			if res.err != nil {
				if h.verbose {
					fmt.Fprintf(os.Stderr, "[kabibi] Host input reader failed: %v\n", res.err)
				}
				return
			}
			if h.verbose {
				fmt.Fprintf(os.Stderr, "[kabibi] Host input reader returned %d event(s)\n", len(res.events))
			}

			// Post canonical input.Events to coordinator loop.
			for _, ev := range res.events {
				ev = normalizeKittyAlternateKey(ev)
				if h.verbose {
					fmt.Fprintf(os.Stderr, "[kabibi] Host input event: type=%T\n", ev)
				}
				h.sendMsg(hostMsg{kind: hostMsgInput, inputEvent: ev})
			}
		}
	}
}

func normalizeKittyAlternateKey(ev input.Event) input.Event {
	key, ok := ev.(input.KeyPressEvent)
	if !ok || !key.Mod.Contains(input.ModAlt) ||
		key.Code <= unicode.MaxASCII || !unicode.IsPrint(key.Code) ||
		key.BaseCode > unicode.MaxASCII || !unicode.IsPrint(key.BaseCode) {
		return ev
	}

	key.Code = key.BaseCode
	if key.Mod.Contains(input.ModShift) && key.ShiftedCode == key.BaseCode &&
		key.BaseCode >= 'a' && key.BaseCode <= 'z' {
		key.ShiftedCode = unicode.ToUpper(key.BaseCode)
	}
	if unicode.IsPrint(key.ShiftedCode) && key.ShiftedCode <= unicode.MaxASCII {
		key.Text = string(key.ShiftedCode)
	} else {
		key.Text = string(key.Code)
	}
	return key
}
