package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	"github.com/tetratelabs/wazero/sys"
)

const (
	elfClass64    = 2
	elfData2LSB   = 1
	elfMachineA64 = 183 // EM_AARCH64 (0x00B7)
)

func isArm64ElfHeaderBytes(hdr []byte) bool {
	if len(hdr) < 20 {
		return false
	}
	if !bytes.Equal(hdr[0:4], []byte{0x7f, 'E', 'L', 'F'}) {
		return false
	}
	if hdr[4] != elfClass64 || hdr[5] != elfData2LSB {
		return false
	}
	return binary.LittleEndian.Uint16(hdr[18:20]) == elfMachineA64
}

func isArm64ElfFile(path string, mounts *MountTable, cwd string) bool {
	if !mounts.IsEmpty() {
		res := mounts.Resolve(path, cwd, true)
		if res.found && !res.syntheticDir && res.node != nil && res.node.kind == vfsNodeFile {
			return isArm64ElfHeaderBytes(res.node.data)
		}
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	var hdr [64]byte
	n, err := io.ReadFull(f, hdr[:])
	if err != nil && n < 20 {
		return false
	}
	return isArm64ElfHeaderBytes(hdr[:n])
}

func parseShebangBytes(buf []byte) (interp string, arg string, ok bool) {
	if len(buf) < 2 || buf[0] != '#' || buf[1] != '!' {
		return "", "", false
	}
	line := string(buf[2:])
	if idx := strings.IndexAny(line, "\r\n"); idx >= 0 {
		line = line[:idx]
	}
	line = strings.TrimSpace(line)
	if line == "" {
		return "", "", false
	}
	parts := strings.Fields(line)
	if len(parts) == 0 {
		return "", "", false
	}
	if len(parts) == 1 {
		return parts[0], "", true
	}
	return parts[0], strings.Join(parts[1:], " "), true
}

// parseShebang reads a leading "#!interpreter [arg]" line from path if present.
func parseShebang(path string, mounts *MountTable, cwd string) (interp string, arg string, ok bool) {
	if !mounts.IsEmpty() {
		res := mounts.Resolve(path, cwd, true)
		if res.found && !res.syntheticDir && res.node != nil && res.node.kind == vfsNodeFile {
			n := len(res.node.data)
			if n > 256 {
				n = 256
			}
			return parseShebangBytes(res.node.data[:n])
		}
	}
	f, err := os.Open(path)
	if err != nil {
		return "", "", false
	}
	defer f.Close()

	var buf [256]byte
	n, err := f.Read(buf[:])
	if err != nil && n < 2 {
		return "", "", false
	}
	return parseShebangBytes(buf[:n])
}

func isRegularFile(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir()
}

func isRegularMountFile(path string, mounts *MountTable, cwd string) bool {
	if mounts.IsEmpty() {
		return false
	}
	res := mounts.Resolve(path, cwd, true)
	return res.found && !res.syntheticDir && res.node != nil && res.node.kind == vfsNodeFile
}

func lookupExecutablePath(program, cwd string, env []string, sysroot string, mounts *MountTable) string {
	if program == "" {
		return ""
	}
	// Explicit path (contains separator)
	if strings.ContainsAny(program, `/\`) {
		if isRegularMountFile(program, mounts, cwd) {
			return normalizeGuestPosixPath(program, cwd)
		}
		if filepath.IsAbs(program) {
			if isRegularFile(program) {
				return program
			}
			if sysroot != "" {
				cand := filepath.Join(sysroot, filepath.FromSlash(strings.TrimPrefix(program, "/")))
				if isRegularFile(cand) {
					return cand
				}
			}
			return ""
		}
		base := cwd
		if base == "" {
			base, _ = os.Getwd()
		}
		cand := filepath.Join(base, program)
		if isRegularFile(cand) {
			return cand
		}
		return ""
	}

	// Search PATH from env
	var pathVal string
	for _, kv := range env {
		if k, v, ok := strings.Cut(kv, "="); ok && strings.EqualFold(k, "PATH") {
			pathVal = v
			break
		}
	}
	var dirs []string
	for _, entry := range filepath.SplitList(pathVal) {
		if entry == "" {
			continue
		}
		if os.PathListSeparator != ':' && strings.HasPrefix(entry, "/") && strings.Contains(entry, ":") {
			dirs = append(dirs, strings.Split(entry, ":")...)
		} else {
			dirs = append(dirs, entry)
		}
	}
	for _, dir := range dirs {
		if dir == "" {
			continue
		}
		if strings.HasPrefix(dir, "/") {
			mcand := strings.TrimRight(dir, "/") + "/" + program
			if isRegularMountFile(mcand, mounts, cwd) {
				return mcand
			}
		}
		cand := filepath.Join(dir, program)
		if isRegularFile(cand) {
			return cand
		}
	}
	if sysroot != "" {
		for _, sub := range []string{"usr/local/bin", "usr/bin", "bin"} {
			cand := filepath.Join(sysroot, filepath.FromSlash(sub), program)
			if isRegularFile(cand) {
				return cand
			}
		}
	}
	return ""
}

// resolveExecutableForKwemu resolves program via PATH and #! shebangs (including
// `#!/usr/bin/env <prog>`) and reports whether the final binary is an ARM64 ELF.
func resolveExecutableForKwemu(program string, args []string, cwd string, env []string, sysroot string, mounts *MountTable) (string, []string, bool) {
	resolved := lookupExecutablePath(program, cwd, env, sysroot, mounts)
	if resolved == "" {
		return program, args, false
	}

	curPath := resolved
	curArgs := append([]string{}, args...)

	for hop := 0; hop < 4; hop++ {
		if isArm64ElfFile(curPath, mounts, cwd) {
			return curPath, curArgs, true
		}
		interp, interpArg, ok := parseShebang(curPath, mounts, cwd)
		if !ok {
			return curPath, curArgs, false
		}
		// Handle `#!/usr/bin/env <prog>`
		if (interp == "/usr/bin/env" || strings.HasSuffix(interp, "/env")) && interpArg != "" {
			envFields := strings.Fields(interpArg)
			targetProg := envFields[0]
			extra := envFields[1:]
			nextPath := lookupExecutablePath(targetProg, cwd, env, sysroot, mounts)
			if nextPath == "" {
				return curPath, curArgs, false
			}
			newArgs := make([]string, 0, len(extra)+1+len(curArgs))
			newArgs = append(newArgs, extra...)
			newArgs = append(newArgs, curPath)
			newArgs = append(newArgs, curArgs...)
			curPath = nextPath
			curArgs = newArgs
			continue
		}
		nextPath := lookupExecutablePath(interp, cwd, env, sysroot, mounts)
		if nextPath == "" {
			return curPath, curArgs, false
		}
		newArgs := make([]string, 0, 2+len(curArgs))
		if interpArg != "" {
			newArgs = append(newArgs, interpArg)
		}
		newArgs = append(newArgs, curPath)
		newArgs = append(newArgs, curArgs...)
		curPath = nextPath
		curArgs = newArgs
	}
	return curPath, curArgs, isArm64ElfFile(curPath, mounts, cwd)
}

// kwemuProcessEntry tracks a running kwemu.wasm child process spawned from sys_process_spawn.
type kwemuProcessEntry struct {
	cancel   context.CancelFunc
	done     chan struct{}
	mu       sync.Mutex
	exitCode int
	err      error
}

func (p *kwemuProcessEntry) Wait() (int, error) {
	<-p.done
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.exitCode, p.err
}

func (p *kwemuProcessEntry) Signal(signum uint32) {
	switch signum {
	case 2, 9, 15:
		if p.cancel != nil {
			p.cancel()
		}
	}
}

// kwemuPtySession provides a pipe-backed PtySession for interactive kwemu.wasm processes.
type kwemuPtySession struct {
	r    *os.File
	w    *os.File
	mu   sync.Mutex
	cols int
	rows int
}

func (s *kwemuPtySession) Read(p []byte) (int, error)  { return s.r.Read(p) }
func (s *kwemuPtySession) Write(p []byte) (int, error) { return s.w.Write(p) }
func (s *kwemuPtySession) Close() error {
	e1 := s.r.Close()
	e2 := s.w.Close()
	if e1 != nil {
		return e1
	}
	return e2
}
func (s *kwemuPtySession) Resize(cols, rows int) error {
	s.mu.Lock()
	s.cols = cols
	s.rows = rows
	s.mu.Unlock()
	return nil
}

type kwemuRunOptions struct {
	args         []string
	env          []string
	cwd          string
	stdin        io.Reader
	stdout       io.Writer
	stderr       io.Writer
	closers      []io.Closer
	kwemuWasm    []byte
	kwemuSysroot string
	mounts       *MountTable
}

// RunKwemuWasm executes a kwemu.wasm payload in its own isolated wazero.Runtime
// using the standard Rusticated env.* ABI without calling os.Exit on guest exit.
func RunKwemuWasm(ctx context.Context, opts kwemuRunOptions) (int, error) {
	defer func() {
		for _, c := range opts.closers {
			if c != nil {
				_ = c.Close()
			}
		}
	}()

	rConfig := wazero.NewRuntimeConfig()
	if ctx.Done() != nil {
		rConfig = rConfig.WithCloseOnContextDone(true)
	}
	r := wazero.NewRuntimeWithConfig(ctx, rConfig)
	defer r.Close(context.Background())

	decoded, err := r.CompileModule(ctx, opts.kwemuWasm)
	if err != nil {
		return 1, fmt.Errorf("kwemu compile failed: %w", err)
	}

	hEnv := NewEmbeddedHostEnv(opts.args, opts.env, opts.cwd, opts.stdin, opts.stdout, opts.stderr)
	hEnv.kwemuPayload = opts.kwemuWasm
	hEnv.kwemuSysroot = opts.kwemuSysroot
	hEnv.mounts = opts.mounts
	hEnv.jitRuntime = r
	hEnv.jitMods = make(map[uint32]jitSlotEntry)
	defer hEnv.Close()

	if err := hEnv.Register(ctx, r); err != nil {
		return 1, fmt.Errorf("kwemu host ABI registration failed: %w", err)
	}

	cfg := wazero.NewModuleConfig().WithName("kwemu").WithArgs(opts.args...)
	mod, err := r.InstantiateModule(ctx, decoded, cfg)
	if err != nil {
		if exitErr, ok := err.(*sys.ExitError); ok {
			return int(exitErr.ExitCode()), nil
		}
		return 1, fmt.Errorf("kwemu instantiate failed: %w", err)
	}
	hEnv.mod = mod

	runFunc := mod.ExportedFunction("run")
	if runFunc == nil {
		return 1, fmt.Errorf("kwemu module missing 'run' export")
	}

	for {
		res, err := runFunc.Call(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return 130, nil
			}
			if exitErr, ok := err.(*sys.ExitError); ok {
				return int(exitErr.ExitCode()), nil
			}
			return 1, fmt.Errorf("kwemu run failed: %w", err)
		}

		hEnv.mu.Lock()
		forcedCode := hEnv.forcedExitCode
		hEnv.mu.Unlock()
		if forcedCode != -1 {
			return int(forcedCode), nil
		}

		if !hEnv.HasActiveOps() {
			code := int32(0)
			if len(res) > 0 {
				code = int32(res[0])
				if code == -1 {
					code = 0
				}
			}
			return int(code), nil
		}

		hEnv.Poll(ctx, mod)
	}
}

func (h *HostEnv) sys_kw_host_jit_caps(ctx context.Context, m api.Module, stack []uint64) {
	if h.jitRuntime == nil {
		stack[0] = 0
		return
	}
	// cap_available (1) | cap_mem32 (2) | cap_table (16) | cap_simd (32)
	const caps = 1 | 2 | 16 | 32
	stack[0] = uint64(caps)
}

func (h *HostEnv) sys_kw_host_jit_compile(ctx context.Context, m api.Module, stack []uint64) {
	ptr := uint32(stack[0])
	length := uint32(stack[1])
	slot := uint32(stack[2])
	flags := uint32(stack[3])

	if h.jitRuntime == nil {
		stack[0] = api.EncodeI32(-1)
		return
	}
	raw, ok := m.Memory().Read(ptr, length)
	if !ok {
		stack[0] = api.EncodeI32(-1)
		return
	}
	wasmBytes := make([]byte, len(raw))
	copy(wasmBytes, raw)

	compiled, err := h.jitRuntime.CompileModule(ctx, wasmBytes)
	if err != nil {
		debugLog("kw_host_jit_compile slot=%d compile failed: %v", slot, err)
		stack[0] = api.EncodeI32(-1)
		return
	}
	jitMod, err := h.jitRuntime.InstantiateModule(ctx, compiled, wazero.NewModuleConfig().WithName(""))
	if err != nil {
		_ = compiled.Close(ctx)
		debugLog("kw_host_jit_compile slot=%d instantiate failed: %v", slot, err)
		stack[0] = api.EncodeI32(-1)
		return
	}
	if (flags & 1) != 0 {
		if f := jitMod.ExportedFunction("f"); f != nil {
			_, _ = f.Call(ctx, 0, 0, 0, 0)
		}
	}

	h.mu.Lock()
	if h.jitMods == nil {
		h.jitMods = make(map[uint32]jitSlotEntry)
	}
	prev, hadPrev := h.jitMods[slot]
	h.jitMods[slot] = jitSlotEntry{mod: jitMod, compiled: compiled}
	h.mu.Unlock()

	if hadPrev {
		if prev.mod != nil {
			_ = prev.mod.Close(ctx)
		}
		if prev.compiled != nil {
			_ = prev.compiled.Close(ctx)
		}
	}
	debugLog("kw_host_jit_compile slot=%d bytes=%d ok", slot, len(wasmBytes))
	stack[0] = 0
}

func (h *HostEnv) sys_kw_host_jit_free(ctx context.Context, m api.Module, stack []uint64) {
	slot := uint32(stack[0])
	h.mu.Lock()
	entry, ok := h.jitMods[slot]
	if ok {
		delete(h.jitMods, slot)
	}
	h.mu.Unlock()
	if ok {
		if entry.mod != nil {
			_ = entry.mod.Close(ctx)
		}
		if entry.compiled != nil {
			_ = entry.compiled.Close(ctx)
		}
	}
}
