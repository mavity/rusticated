package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	"golang.org/x/term"
)

const sigwinch = syscall.Signal(0x1c) // SIGWINCH (28)

type HostEnv struct {
	mu                        sync.Mutex
	activeOps                 map[uint32]*OpState
	nextOpID                  uint64
	handles                   map[uint64]interface{}
	nextHandle                uint64
	outstandingOps            int32
	fileOpsQueue              chan func()
	ttyRawState               *term.State
	ttyRawFd                  int
	signals                   chan os.Signal
	signalWaiters             map[uint32]*OpState // signum -> state
	systemInfoWaiters         map[uint32]*OpState
	systemInfoSnapshot        systemContext
	systemInfoTimer           *time.Timer
	systemInfoTimerGeneration uint64
	systemInfoProvider        func() systemContext
	pendingSignals            chan *OpState // state to complete
	timers                    map[uint32]*time.Timer
	lastLog                   time.Time
	forcedExitCode            int32
	args                      []string
	envOverrides              []string
	owningGID                 uint64
	mod                       api.Module
	cwd                       string
	embedded                  bool
	kwemuPayload              []byte
	kwemuSysroot              string
	mounts                    *MountTable
	modeOverrides             map[string]uint32
	jitRuntime                wazero.Runtime
	jitMods                   map[uint32]jitSlotEntry
}

type jitSlotEntry struct {
	mod      api.Module
	compiled wazero.CompiledModule
}

type OpState struct {
	ovPtr       uint32
	opID        uint64
	handle      interface{}
	deadline    time.Time
	signum      uint32
	isCancelled bool
	decDone     int32
	reserved    uint64
}

func NewHostEnv() *HostEnv {
	env := &HostEnv{
		activeOps:         make(map[uint32]*OpState),
		handles:           make(map[uint64]interface{}),
		nextHandle:        3, // 0,1,2 reserved
		outstandingOps:    0,
		fileOpsQueue:      make(chan func(), 1000),
		signals:           make(chan os.Signal, 10),
		signalWaiters:     make(map[uint32]*OpState),
		systemInfoWaiters: make(map[uint32]*OpState),
		pendingSignals:    make(chan *OpState, 100),
		timers:            make(map[uint32]*time.Timer),
		forcedExitCode:    -1,
	}
	if cwd, err := resolveUsableCwd(); err == nil {
		env.cwd = cwd
	} else {
		env.cwd = "/"
	}
	env.handles[0] = os.Stdin
	env.handles[1] = os.Stdout
	env.handles[2] = os.Stderr

	env.args = os.Args

	var notifySigs = []os.Signal{syscall.SIGINT, syscall.SIGTERM}
	if runtime.GOOS != "windows" {
		notifySigs = append(notifySigs, sigwinch)
	}
	signal.Notify(env.signals, notifySigs...)

	go func() {
		for sig := range env.signals {
			var signum uint32
			switch sig {
			case syscall.SIGINT:
				signum = 2
			case syscall.SIGTERM:
				signum = 15
			case sigwinch:
				signum = 27
			}
			if signum != 0 {
				env.notifySignal(signum)
			}
		}
	}()

	if runtime.GOOS == "windows" {
		go func() {
			lastW, lastH, _ := term.GetSize(int(os.Stdin.Fd()))
			for {
				time.Sleep(500 * time.Millisecond)
				w, h2, err := term.GetSize(int(os.Stdin.Fd()))
				if err == nil && (w != lastW || h2 != lastH) {
					lastW, lastH = w, h2
					env.notifySignal(27)
				}
			}
		}()
	}

	return env
}

func NewEmbeddedHostEnv(args, envVars []string, cwd string, stdin io.Reader, stdout, stderr io.Writer) *HostEnv {
	env := &HostEnv{
		activeOps:         make(map[uint32]*OpState),
		handles:           make(map[uint64]interface{}),
		nextHandle:        3,
		outstandingOps:    0,
		fileOpsQueue:      make(chan func(), 1000),
		signals:           make(chan os.Signal, 10),
		signalWaiters:     make(map[uint32]*OpState),
		systemInfoWaiters: make(map[uint32]*OpState),
		pendingSignals:    make(chan *OpState, 100),
		timers:            make(map[uint32]*time.Timer),
		forcedExitCode:    -1,
		args:              args,
		envOverrides:      envVars,
		cwd:               cwd,
		embedded:          true,
	}
	if env.cwd == "" {
		if resolved, err := resolveUsableCwd(); err == nil {
			env.cwd = resolved
		} else {
			env.cwd = "/"
		}
	}
	if stdin != nil {
		env.handles[0] = stdin
	} else {
		env.handles[0] = os.Stdin
	}
	if stdout != nil {
		env.handles[1] = stdout
	} else {
		env.handles[1] = os.Stdout
	}
	if stderr != nil {
		env.handles[2] = stderr
	} else {
		env.handles[2] = os.Stderr
	}
	return env
}

func (h *HostEnv) Close() {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.ttyRawState != nil {
		_ = term.Restore(h.ttyRawFd, h.ttyRawState)
		h.ttyRawState = nil
	}
	if h.systemInfoTimer != nil {
		h.systemInfoTimer.Stop()
		h.systemInfoTimer = nil
		h.systemInfoTimerGeneration++
	}
	var toClose []jitSlotEntry
	for slot, entry := range h.jitMods {
		toClose = append(toClose, entry)
		delete(h.jitMods, slot)
	}
	h.mu.Unlock()
	for _, entry := range toClose {
		if entry.mod != nil {
			_ = entry.mod.Close(context.Background())
		}
		if entry.compiled != nil {
			_ = entry.compiled.Close(context.Background())
		}
	}
	h.mu.Lock()
}

func (h *HostEnv) currentCwd() string {
	h.mu.Lock()
	cwd := h.cwd
	h.mu.Unlock()
	if cwd != "" {
		return cwd
	}
	if base, err := resolveUsableCwd(); err == nil && base != "" {
		h.mu.Lock()
		h.cwd = base
		h.mu.Unlock()
		return base
	}
	return "/"
}

func (h *HostEnv) resolveGuestPathForHost(p string) string {
	if h.kwemuSysroot != "" && strings.HasPrefix(p, "/") && p != "/" {
		cand := filepath.Join(h.kwemuSysroot, filepath.FromSlash(p[1:]))
		if _, err := os.Lstat(cand); err == nil {
			return filepath.Clean(cand)
		}
	}
	if p == "" || (runtime.GOOS == "windows" && p == "/") {
		return h.currentCwd()
	}
	if filepath.IsAbs(p) {
		return filepath.Clean(p)
	}
	if runtime.GOOS == "windows" && len(p) > 0 {
		if p[0] == '\\' || p[0] == '/' {
			base := h.currentCwd()
			if volume := filepath.VolumeName(base); volume != "" {
				return filepath.Clean(volume + string(filepath.Separator) + p[1:])
			}
		}
	}
	base := h.currentCwd()
	if base == "" {
		base = "/"
	}
	return filepath.Clean(filepath.Join(base, p))
}

func (h *HostEnv) setCwd(p string) error {
	trimmed := strings.TrimSpace(p)
	if trimmed == "" {
		return os.ErrInvalid
	}
	if !h.mounts.IsEmpty() {
		res := h.mounts.Resolve(trimmed, h.currentCwd(), true)
		if res.errno != 0 {
			return syscall.ENOTDIR
		}
		if res.found {
			if res.syntheticDir || (res.node != nil && res.node.kind == vfsNodeDir) {
				h.mu.Lock()
				h.cwd = normalizeGuestPosixPath(trimmed, h.cwd)
				h.mu.Unlock()
				return nil
			}
			return syscall.ENOTDIR
		}
	}
	resolved := h.resolveGuestPathForHost(trimmed)
	info, err := os.Stat(resolved)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return syscall.ENOTDIR
	}
	h.mu.Lock()
	h.cwd = filepath.Clean(resolved)
	h.mu.Unlock()
	return nil
}

func (h *HostEnv) notifySignal(signum uint32) {
	h.mu.Lock()
	state, ok := h.signalWaiters[signum]
	if ok {
		delete(h.signalWaiters, signum)
		h.mu.Unlock()
		debugLog("host signal delivered: signum=%d overlapped=0x%x", signum, state.ovPtr)
		h.pendingSignals <- state
		h.fileOpsQueue <- func() {}
	} else {
		h.mu.Unlock()
		debugLog("host signal received with no waiter: signum=%d", signum)
	}
}

func (h *HostEnv) IncOps() {
	atomic.AddInt32(&h.outstandingOps, 1)
}

func (h *HostEnv) RegisterOp(ovPtr uint32, handle interface{}) *OpState {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.registerOpLocked(ovPtr, handle)
}

func (h *HostEnv) registerOpLocked(ovPtr uint32, handle interface{}) *OpState {
	if old, exists := h.activeOps[ovPtr]; exists && !old.isCancelled {
		old.isCancelled = true
		h.teardownOpLocked(old)
		h.DecOpsFor(old)
	}
	h.nextOpID++
	state := &OpState{
		ovPtr:  ovPtr,
		opID:   h.nextOpID,
		handle: handle,
	}
	h.activeOps[ovPtr] = state
	h.IncOps()
	return state
}

func (h *HostEnv) teardownOpLocked(state *OpState) {
	if state == nil {
		return
	}
	pastTime := time.Unix(1, 0)
	if state.handle != nil {
		if c, ok := state.handle.(interface{ SetDeadline(time.Time) error }); ok {
			_ = c.SetDeadline(pastTime)
		} else if closer, ok := state.handle.(io.Closer); ok {
			_ = closer.Close()
		}
	}
}

func (h *HostEnv) IsOpActive(ovPtr uint32, id uint64) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.isOpActiveLocked(ovPtr, id)
}

func (h *HostEnv) isOpActiveLocked(ovPtr uint32, id uint64) bool {
	current, ok := h.activeOps[ovPtr]
	if !ok || current.opID != id {
		return false
	}
	if current.isCancelled {
		delete(h.activeOps, ovPtr)
		return false
	}
	return true
}

func (h *HostEnv) DecOps() {
	for {
		old := atomic.LoadInt32(&h.outstandingOps)
		if old <= 0 {
			return
		}
		if atomic.CompareAndSwapInt32(&h.outstandingOps, old, old-1) {
			newVal := old - 1
			if newVal == 0 {
				h.fileOpsQueue <- func() {} // Wake up Poll
			}
			return
		}
	}
}

func (h *HostEnv) DecOpsFor(state *OpState) {
	if state == nil {
		return
	}
	if atomic.CompareAndSwapInt32(&state.decDone, 0, 1) {
		h.DecOps()
	}
}

func (h *HostEnv) PendingOps() int32 {
	return atomic.LoadInt32(&h.outstandingOps)
}

func (h *HostEnv) HasOutstandingOps() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if atomic.LoadInt32(&h.outstandingOps) > 0 {
		return true
	}
	return false
}

func (h *HostEnv) HasActiveOps() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if atomic.LoadInt32(&h.outstandingOps) > 0 {
		return true
	}
	if len(h.fileOpsQueue) > 0 {
		return true
	}
	for _, op := range h.activeOps {
		if !op.isCancelled {
			return true
		}
	}
	for _, op := range h.signalWaiters {
		if !op.isCancelled {
			return true
		}
	}
	return false
}

func (h *HostEnv) HasLiveOps() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, state := range h.activeOps {
		if !state.isCancelled {
			return true
		}
	}
	return false
}

func (h *HostEnv) CancelOp(ovPtr uint32) {
	h.mu.Lock()

	delete(h.systemInfoWaiters, ovPtr)
	if len(h.systemInfoWaiters) == 0 && h.systemInfoTimer != nil {
		h.systemInfoTimer.Stop()
		h.systemInfoTimer = nil
		h.systemInfoTimerGeneration++
	}

	if t, ok := h.timers[ovPtr]; ok {
		t.Stop()
		delete(h.timers, ovPtr)
		if state, exists := h.activeOps[ovPtr]; exists {
			state.isCancelled = true
			delete(h.activeOps, ovPtr)
			h.mu.Unlock()
			if h.mod != nil {
				_ = writeOverlapped(h.mod, ovPtr, wasiECANCELED, 0, 0)
			}
			h.DecOpsFor(state)
			return
		}
	}

	state, ok := h.activeOps[ovPtr]
	if ok && !state.isCancelled {
		state.isCancelled = true
		if state.signum != 0 {
			delete(h.signalWaiters, state.signum)
		}
		delete(h.activeOps, ovPtr)
		h.mu.Unlock()

		if h.mod != nil {
			_ = writeOverlapped(h.mod, ovPtr, wasiECANCELED, 0, 0)
		}

		if state.handle != nil {
			h.teardownOpLocked(state)
		}
		h.DecOpsFor(state)
	} else {
		h.mu.Unlock()
	}
}

func (h *HostEnv) Register(ctx context.Context, r wazero.Runtime) error {
	builder := r.NewHostModuleBuilder("env")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_panic), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("host_panic")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_time), []api.ValueType{}, []api.ValueType{api.ValueTypeI64}).Export("get_time")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_random), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("get_random")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_args), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI64}).Export("get_args")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_env), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI64}).Export("get_env")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_cwd), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI64}).Export("get_cwd")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_set_cwd), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI32}).Export("set_cwd")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_timer_set), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("timer_set")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_read), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("read")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_write), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("write")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_seek), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI64, api.ValueTypeI32}, []api.ValueType{}).Export("seek")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_handle_truncate), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI64}, []api.ValueType{}).Export("handle_truncate")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_handle_close), []api.ValueType{api.ValueTypeI64}, []api.ValueType{}).Export("handle_close")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_open), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_open")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_dir_read), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("dir_read")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_stat), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_stat")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_link), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_link")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_symlink), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_symlink")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_readlink), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_readlink")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_chmod), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_chmod")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_set_times), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_set_times")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_remove), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_remove")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_mkdir), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_mkdir")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_path_rename), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("path_rename")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_net_open), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("net_open")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_net_accept), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64}, []api.ValueType{}).Export("net_accept")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_net_lookup), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("net_lookup")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_net_cert_verify), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("net_cert_verify")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_process_spawn), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("process_spawn")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_process_pipe), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).Export("process_pipe")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_process_wait), []api.ValueType{api.ValueTypeI32, api.ValueTypeI64}, []api.ValueType{}).Export("process_wait")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_process_signal), []api.ValueType{api.ValueTypeI64, api.ValueTypeI32}, []api.ValueType{}).Export("process_signal")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_signal_wait), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{}).Export("signal_wait")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_system_info_wait), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).Export("system_info_wait")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_cancel), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).Export("cancel")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_get_platform_info), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI32}).Export("get_platform_info")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_tty_set_mode), []api.ValueType{api.ValueTypeI64, api.ValueTypeI32}, []api.ValueType{}).Export("tty_set_mode")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_tty_get_size), []api.ValueType{api.ValueTypeI64}, []api.ValueType{api.ValueTypeI32}).Export("tty_get_size")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_tty_set_size), []api.ValueType{api.ValueTypeI64, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI32}).Export("tty_set_size")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_fd_isatty), []api.ValueType{api.ValueTypeI32}, []api.ValueType{api.ValueTypeI32}).Export("fd_isatty")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_process_exit), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).Export("process_exit")

	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_kw_host_jit_caps), []api.ValueType{}, []api.ValueType{api.ValueTypeI32}).Export("kw_host_jit_caps")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_kw_host_jit_compile), []api.ValueType{api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32, api.ValueTypeI32}, []api.ValueType{api.ValueTypeI32}).Export("kw_host_jit_compile")
	builder.NewFunctionBuilder().WithGoModuleFunction(h.wrapFunc(h.sys_kw_host_jit_free), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).Export("kw_host_jit_free")

	builder.NewFunctionBuilder().
		WithGoModuleFunction(api.GoModuleFunc(func(ctx context.Context, m api.Module, stack []uint64) {
			val := int32(stack[0])
			debugLog("GUEST DEBUG: %d (0x%x)\n", val, val)
		}), []api.ValueType{api.ValueTypeI32}, []api.ValueType{}).
		Export("rusticated_debug")

	_, err := builder.Instantiate(ctx)
	return err
}

func (h *HostEnv) Poll(ctx context.Context, mod api.Module) {
	// 1. Drain every completion that is already ready, writing them into guest
	// memory. Track whether we delivered anything.
	delivered := false
	for {
		select {
		case op := <-h.fileOpsQueue:
			op()
			delivered = true
		case state := <-h.pendingSignals:
			h.handleSignal(mod, state)
			delivered = true
		default:
			goto check
		}
	}

check:
	// 2. If we delivered at least one completion, return immediately so the
	// driver loop re-enters the guest to consume it. We must NOT block here just
	// because other ops (e.g. the netpoll deadline timer) remain outstanding ÃƒÆ’Ã†â€™Ãƒâ€ Ã¢â‚¬â„¢ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã†â€™Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã‚Â¢ÃƒÂ¢Ã¢â‚¬Å¡Ã‚Â¬Ãƒâ€¦Ã‚Â¡ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â¬ÃƒÆ’Ã†â€™Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã‚Â¢ÃƒÂ¢Ã¢â€šÂ¬Ã…Â¡Ãƒâ€šÃ‚Â¬ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â
	// doing so would starve the guest of the completion we just delivered until
	// that unrelated timer fires. This mirrors the JS host's drain->run->await loop.
	// driver loop re-enters the guest to consume it.
	if delivered {
		return
	}

	// 3. Nothing was ready. If the guest is genuinely waiting on outstanding
	// ops, block until at least one event arrives, then return so the guest can
	// consume it on re-entry.
	if h.HasOutstandingOps() {
		// Periodically log status if we are stuck.
		if time.Since(h.lastLog) > 5*time.Second {
			h.mu.Lock()
			activeCount := len(h.activeOps)
			h.mu.Unlock()
			debugLog("HOST: Poll waiting (pending=%d, active=%d, signals=%d, queue=%d)\n",
				h.PendingOps(), activeCount, len(h.pendingSignals), len(h.fileOpsQueue))
			h.lastLog = time.Now()
		}

		select {
		case op := <-h.fileOpsQueue:
			op()
		case state := <-h.pendingSignals:
			h.handleSignal(mod, state)
		case <-ctx.Done():
			return
		}
	}
}

func (h *HostEnv) handleSignal(mod api.Module, state *OpState) {
	if h.IsOpActive(state.ovPtr, state.opID) {
		h.mu.Lock()
		delete(h.activeOps, state.ovPtr)
		h.mu.Unlock()
		writeOverlapped(mod, state.ovPtr, 0, 0, uint64(state.signum))
	}
	h.DecOpsFor(state)
}

func (h *HostEnv) log(format string, a ...interface{}) {
	debugLog(format+"\n", a...)
}

// wrapFunc wraps a host import handler. It must NOT call drainCallbacks here:
// host imports may be invoked by the Go scheduler on g0 (e.g. nanotime1 from
// findRunnable). Calling fn.Call() to deliver a callback would re-enter the
// module on g0's fixed-size stack, crashing with "morestack on g0".
//
// Callbacks are instead drained in Poll, which runs between module executions
// when the guest is paused on handleAsyncEvent — a user goroutine with a
// growable stack — so fn.Call() re-enters the module safely.
func (h *HostEnv) wrapFunc(f func(context.Context, api.Module, []uint64)) api.GoModuleFunction {
	return api.GoModuleFunc(func(ctx context.Context, m api.Module, stack []uint64) {
		h.setOwningGID()
		f(ctx, m, stack)
	})
}

func (h *HostEnv) setOwningGID() {
	h.mu.Lock()
	h.owningGID = getGID()
	h.mu.Unlock()
}

func getGID() uint64 {
	b := make([]byte, 64)
	b = b[:runtime.Stack(b, false)]
	b = bytes.TrimPrefix(b, []byte("goroutine "))
	i := bytes.IndexByte(b, ' ')
	if i < 0 {
		return 0
	}
	b = b[:i]
	var gid uint64
	for _, c := range b {
		if c < '0' || c > '9' {
			return 0
		}
		gid = gid*10 + uint64(c-'0')
	}
	return gid
}
