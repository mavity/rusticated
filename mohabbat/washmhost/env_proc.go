package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"

	"github.com/tetratelabs/wazero/api"
)

func (h *HostEnv) sys_process_spawn(ctx context.Context, m api.Module, stack []uint64) {
	ovPtr := uint32(stack[0])
	cfgPtr := uint32(stack[1])
	cfgLen := uint32(stack[2])

	mem := m.Memory()
	buf, ok := mem.Read(cfgPtr, cfgLen)
	if !ok {
		writeOverlapped(m, ovPtr, wasiEINVAL, 0, 0)
		return
	}
	cfg := make([]byte, cfgLen)
	copy(cfg, buf)

	state := h.RegisterOp(ovPtr, nil)
	go func() {
		parts := bytes.Split(cfg, []byte{0})
		if len(parts) == 0 || len(parts[0]) == 0 {
			h.fileOpsQueue <- func() {
				defer h.DecOpsFor(state)
				if !h.IsOpActive(ovPtr, state.opID) {
					return
				}
				h.mu.Lock()
				delete(h.activeOps, ovPtr)
				h.mu.Unlock()
				writeOverlapped(m, ovPtr, wasiEINVAL, 0, 0)
			}
			return
		}
		program := string(parts[0])
		args := []string{}
		envVars := []string{}
		cwd := ""
		stdio := []string{}
		section := 0 // 0=args, 1=env, 2=cwd, 3=stdio
		for i := 1; i < len(parts); i++ {
			if len(parts[i]) == 0 {
				section++
				if section > 3 {
					break
				}
				continue
			}
			switch section {
			case 0:
				args = append(args, string(parts[i]))
			case 1:
				envVars = append(envVars, string(parts[i]))
			case 2:
				if cwd == "" {
					cwd = string(parts[i])
				}
			case 3:
				stdio = append(stdio, string(parts[i]))
			}
		}

		cmd := exec.Command(program, args...)
		mergedEnv := append([]string{}, os.Environ()...)
		if len(envVars) > 0 {
			indexByKey := map[string]int{}
			for i, kv := range mergedEnv {
				if eq := strings.IndexByte(kv, '='); eq > 0 {
					indexByKey[kv[:eq]] = i
				}
			}
			for _, kv := range envVars {
				if eq := strings.IndexByte(kv, '='); eq > 0 {
					k := kv[:eq]
					if idx, ok := indexByKey[k]; ok {
						mergedEnv[idx] = kv
					} else {
						mergedEnv = append(mergedEnv, kv)
						indexByKey[k] = len(mergedEnv) - 1
					}
				}
			}
		}
		cmd.Env = guestRuntimeEnvForWasm(mergedEnv)
		if cwd != "" {
			cmd.Dir = h.resolveGuestPathForHost(cwd)
		} else if hcwd := h.currentCwd(); hcwd != "" {
			cmd.Dir = hcwd
		}

		// Auto-dispatch ARM64 ELF binaries (and #! scripts resolving to them) to kwemu.wasm.
		if len(h.kwemuPayload) > 0 {
			if resolvedProg, resolvedArgs, isArm64 := resolveExecutableForKwemu(program, args, cmd.Dir, cmd.Env, h.kwemuSysroot, h.mounts); isArm64 {
				var (
					stdinR      io.Reader = os.Stdin
					stdoutW     io.Writer = os.Stdout
					stderrW     io.Writer = os.Stderr
					closers     []io.Closer
					pipeHandles []uint64
					ptySpec     string
					ptySession  *kwemuPtySession
				)
				for _, spec := range stdio {
					if spec == "pty" || strings.HasPrefix(spec, "pty:") {
						ptySpec = spec
						break
					}
				}
				if ptySpec != "" {
					cols, rows := 80, 24
					if strings.HasPrefix(ptySpec, "pty:") {
						parts := strings.Split(ptySpec[4:], ",")
						if len(parts) >= 2 {
							fmt.Sscanf(parts[0], "%d", &cols)
							fmt.Sscanf(parts[1], "%d", &rows)
						}
						if len(parts) >= 3 && parts[2] != "" {
							mergedEnv = append(mergedEnv, "TERM="+parts[2])
							cmd.Env = guestRuntimeEnvForWasm(mergedEnv)
						}
					}
					inR, inW, err1 := os.Pipe()
					outR, outW, err2 := os.Pipe()
					if err1 != nil || err2 != nil {
						if inR != nil {
							_ = inR.Close()
						}
						if inW != nil {
							_ = inW.Close()
						}
						if outR != nil {
							_ = outR.Close()
						}
						if outW != nil {
							_ = outW.Close()
						}
						err := err1
						if err == nil {
							err = err2
						}
						h.fileOpsQueue <- func() {
							defer h.DecOpsFor(state)
							if !h.IsOpActive(ovPtr, state.opID) {
								return
							}
							h.mu.Lock()
							delete(h.activeOps, ovPtr)
							h.mu.Unlock()
							writeOverlapped(m, ovPtr, mapErrno(err), 0, 0)
						}
						return
					}
					stdinR = inR
					stdoutW = outW
					stderrW = outW
					closers = append(closers, inR, outW)
					ptySession = &kwemuPtySession{r: outR, w: inW, cols: cols, rows: rows}
				} else {
					for i, spec := range stdio {
						if spec == "inherit" {
							continue
						} else if spec == "pipe" {
							pr, pw, err := os.Pipe()
							if err == nil {
								h.mu.Lock()
								ph := h.nextHandle
								h.nextHandle++
								if i == 0 {
									h.handles[ph] = pw
									stdinR = pr
									closers = append(closers, pr)
								} else {
									h.handles[ph] = pr
									if i == 1 {
										stdoutW = pw
									} else if i == 2 {
										stderrW = pw
									}
									closers = append(closers, pw)
								}
								h.mu.Unlock()
								pipeHandles = append(pipeHandles, ph)
							}
						} else if spec == "null" {
							if f, err := os.OpenFile(os.DevNull, os.O_RDWR, 0); err == nil {
								switch i {
								case 0:
									stdinR = f
								case 1:
									stdoutW = f
								case 2:
									stderrW = f
								}
								closers = append(closers, f)
							}
						} else if strings.HasPrefix(spec, "fd:") {
							var handle uint64
							fmt.Sscanf(spec[3:], "%d", &handle)
							h.mu.Lock()
							fAny, ok := h.handles[handle]
							h.mu.Unlock()
							if ok {
								if f, isFile := fAny.(*os.File); isFile && f != os.Stdin && f != os.Stdout && f != os.Stderr {
									if dup, dupErr := dupHostFile(f); dupErr == nil {
										fAny = dup
										closers = append(closers, dup)
									}
								}
								switch i {
								case 0:
									if r, ok := fAny.(io.Reader); ok {
										stdinR = r
									}
								case 1:
									if w, ok := fAny.(io.Writer); ok {
										stdoutW = w
									}
								case 2:
									if w, ok := fAny.(io.Writer); ok {
										stderrW = w
									}
								}
							}
						}
					}
				}
				var resExt uint64
				for j, ph := range pipeHandles {
					if j < 4 {
						resExt |= (ph & 0xFFFF) << (j * 16)
					}
				}
				childCtx, childCancel := context.WithCancel(context.Background())
				entry := &kwemuProcessEntry{
					cancel: childCancel,
					done:   make(chan struct{}),
				}
				kwArgs := append([]string{resolvedProg}, resolvedArgs...)
				go func() {
					defer close(entry.done)
					code, runErr := RunKwemuWasm(childCtx, kwemuRunOptions{
						args:         kwArgs,
						env:          cmd.Env,
						cwd:          cmd.Dir,
						stdin:        stdinR,
						stdout:       stdoutW,
						stderr:       stderrW,
						closers:      closers,
						kwemuWasm:    h.kwemuPayload,
						kwemuSysroot: h.kwemuSysroot,
						mounts:       h.mounts,
					})
					entry.mu.Lock()
					entry.exitCode = code
					entry.err = runErr
					entry.mu.Unlock()
				}()

				h.mu.Lock()
				ph := h.nextHandle
				h.nextHandle++
				h.handles[ph] = entry
				var ptyHandle uint64
				if ptySession != nil {
					ptyHandle = h.nextHandle
					h.nextHandle++
					h.handles[ptyHandle] = ptySession
				}
				h.mu.Unlock()

				extra := make([]byte, 40)
				binary.LittleEndian.PutUint64(extra[0:8], ph)
				var extResult uint64
				if ptyHandle != 0 {
					binary.LittleEndian.PutUint64(extra[8:16], ptyHandle)
					extResult = ph | (ptyHandle << 32)
				} else {
					extResult = ph | (resExt << 32)
				}
				h.fileOpsQueue <- func() {
					defer h.DecOpsFor(state)
					if !h.IsOpActive(ovPtr, state.opID) {
						return
					}
					h.mu.Lock()
					delete(h.activeOps, ovPtr)
					h.mu.Unlock()
					writeOverlappedExtended(m, ovPtr, 0, 0, extResult, extra)
				}
				return
			}
		}

		if len(stdio) > 0 {
			var pipeHandles []uint64
			var ptySpec string
			for _, spec := range stdio {
				if spec == "pty" || strings.HasPrefix(spec, "pty:") {
					ptySpec = spec
					break
				}
			}

			if ptySpec != "" {
				cols := 80
				rows := 24
				if strings.HasPrefix(ptySpec, "pty:") {
					parts := strings.Split(ptySpec[4:], ",")
					if len(parts) >= 2 {
						fmt.Sscanf(parts[0], "%d", &cols)
						fmt.Sscanf(parts[1], "%d", &rows)
					}
					if len(parts) >= 3 && parts[2] != "" {
						mergedEnv = append(mergedEnv, "TERM="+parts[2])
						cmd.Env = guestRuntimeEnvForWasm(mergedEnv)
					}
				}

				ptySession, proc, err := startWithPty(cmd, cols, rows)
				if err != nil {
					h.fileOpsQueue <- func() {
						defer h.DecOps()
						if !h.IsOpActive(ovPtr, state.opID) {
							return
						}
						h.mu.Lock()
						delete(h.activeOps, ovPtr)
						h.mu.Unlock()
						writeOverlapped(m, ovPtr, mapErrno(err), 0, 0)
					}
					return
				}

				h.mu.Lock()
				childHandle := h.nextHandle
				h.nextHandle++
				h.handles[childHandle] = &ptyProcessEntry{cmd: cmd, pty: ptySession}

				ptyHandle := h.nextHandle
				h.nextHandle++
				h.handles[ptyHandle] = ptySession
				h.mu.Unlock()

				_ = proc

				// Construct 40-byte extended payload for ProcessSpawnOverlapped:
				// Offset 24: child_handle (uint64)
				// Offset 32: pty_handle   (uint64)
				// Offset 40: in_handle    (uint64) = 0
				// Offset 48: out_handle   (uint64) = 0
				// Offset 56: err_handle   (uint64) = 0
				extra := make([]byte, 40)
				binary.LittleEndian.PutUint64(extra[0:8], childHandle)
				binary.LittleEndian.PutUint64(extra[8:16], ptyHandle)

				// resultExt in base 24-byte header: childHandle | (ptyHandle << 32)
				extResult := childHandle | (ptyHandle << 32)

				h.fileOpsQueue <- func() {
					defer h.DecOpsFor(state)
					if !h.IsOpActive(ovPtr, state.opID) {
						return
					}
					h.mu.Lock()
					delete(h.activeOps, ovPtr)
					h.mu.Unlock()
					writeOverlappedExtended(m, ovPtr, 0, 0, extResult, extra)
				}
				return
			}

			for i, spec := range stdio {
				var f *os.File
				if spec == "inherit" {
					switch i {
					case 0:
						f = os.Stdin
					case 1:
						f = os.Stdout
					case 2:
						f = os.Stderr
					}
				} else if spec == "pipe" {
					pr, pw, _ := os.Pipe()
					h.mu.Lock()
					ph := h.nextHandle
					h.nextHandle++
					if i == 0 {
						h.handles[ph] = pw // Parent writes to pw, child reads from pr
						f = pr
					} else {
						h.handles[ph] = pr // Parent reads from pr, child writes to pw
						f = pw
					}
					h.mu.Unlock()
					pipeHandles = append(pipeHandles, ph)
				} else if spec == "null" {
					f, _ = os.OpenFile(os.DevNull, os.O_RDWR, 0)
				} else if strings.HasPrefix(spec, "fd:") {
					handleStr := spec[3:]
					var handle uint64
					fmt.Sscanf(handleStr, "%d", &handle)
					h.mu.Lock()
					fAny, ok := h.handles[handle]
					h.mu.Unlock()
					if ok {
						if ff, ok := fAny.(*os.File); ok {
							f = ff
						}
					}
				}
				if f != nil {
					switch i {
					case 0:
						cmd.Stdin = f
					case 1:
						cmd.Stdout = f
					case 2:
						cmd.Stderr = f
					default:
						cmd.ExtraFiles = append(cmd.ExtraFiles, f)
					}
				}
			}
			// Pack pipe handles into resultExt (up to 3 handles, 16-bits each)
			// resultExt = (h3 << 32) | (h2 << 16) | h1
			var resExt uint64
			for j, ph := range pipeHandles {
				if j < 4 {
					resExt |= (ph & 0xFFFF) << (j * 16)
				}
			}
			state.reserved = resExt
		} else {
			cmd.Stdin = os.Stdin
			cmd.Stdout = os.Stdout
			cmd.Stderr = os.Stderr
		}

		err := cmd.Start()
		if err != nil {
			h.fileOpsQueue <- func() {
				defer h.DecOps()
				if !h.IsOpActive(ovPtr, state.opID) {
					return
				}
				h.mu.Lock()
				delete(h.activeOps, ovPtr)
				h.mu.Unlock()
				writeOverlapped(m, ovPtr, mapErrno(err), 0, 0)
			}
			return
		}

		h.mu.Lock()
		ph := h.nextHandle
		h.nextHandle++
		h.handles[ph] = cmd
		h.mu.Unlock()

		// resultExt = (pipeHandles << 32) | childHandle
		extResult := ph | (state.reserved << 32)

		extra := make([]byte, 40)
		binary.LittleEndian.PutUint64(extra[0:8], ph) // child_handle
		// pty_handle is 0 for non-PTY

		h.fileOpsQueue <- func() {
			defer h.DecOpsFor(state)
			if !h.IsOpActive(ovPtr, state.opID) {
				return
			}
			h.mu.Lock()
			delete(h.activeOps, ovPtr)
			h.mu.Unlock()
			writeOverlappedExtended(m, ovPtr, 0, 0, extResult, extra)
		}
	}()
}

type ptyProcessEntry struct {
	cmd *exec.Cmd
	pty PtySession
}

func (h *HostEnv) sys_process_wait(ctx context.Context, m api.Module, stack []uint64) {
	ovPtr := uint32(stack[0])
	handle := stack[1]

	h.mu.Lock()
	fAny, ok := h.handles[handle]
	h.mu.Unlock()

	if !ok {
		writeOverlapped(m, ovPtr, wasiEBADF, 0, 0)
		return
	}
	var cmd *exec.Cmd
	var ptyWaiter interface{ Wait() (int, error) }
	switch v := fAny.(type) {
	case *exec.Cmd:
		cmd = v
	case *ptyProcessEntry:
		if v != nil {
			cmd = v.cmd
			if w, ok := v.pty.(interface{ Wait() (int, error) }); ok {
				ptyWaiter = w
			}
		}
	case *kwemuProcessEntry:
		if v != nil {
			ptyWaiter = v
		}
	}
	if cmd == nil && ptyWaiter == nil {
		writeOverlapped(m, ovPtr, wasiEBADF, 0, 0)
		return
	}

	state := h.RegisterOp(ovPtr, nil)
	go func() {
		var exitCode uint64
		if ptyWaiter != nil {
			code, _ := ptyWaiter.Wait()
			exitCode = uint64(uint32(code))
		} else {
			err := cmd.Wait()
			if cmd.ProcessState != nil {
				exitCode = uint64(uint32(cmd.ProcessState.ExitCode()))
			} else if err != nil {
				exitCode = 1
			}
		}
		packed := (exitCode << 32) | (exitCode & 0xFFFF_FFFF)
		h.fileOpsQueue <- func() {
			defer h.DecOpsFor(state)
			if !h.IsOpActive(ovPtr, state.opID) {
				return
			}
			h.mu.Lock()
			delete(h.activeOps, ovPtr)
			h.mu.Unlock()
			writeOverlapped(m, ovPtr, 0, 0, packed)
		}
	}()
}

func (h *HostEnv) sys_process_signal(ctx context.Context, m api.Module, stack []uint64) {
	processHandle := stack[0]
	signum := uint32(stack[1])

	h.mu.Lock()
	fAny, ok := h.handles[processHandle]
	h.mu.Unlock()

	if !ok {
		return
	}
	var cmd *exec.Cmd
	switch v := fAny.(type) {
	case *exec.Cmd:
		cmd = v
	case *ptyProcessEntry:
		if v != nil {
			cmd = v.cmd
		}
	case *kwemuProcessEntry:
		if v != nil {
			v.Signal(signum)
		}
		return
	}
	if cmd == nil || cmd.Process == nil {
		return
	}

	var sig os.Signal
	switch signum {
	case 2:
		sig = syscall.SIGINT
	case 9:
		sig = syscall.SIGKILL
	case 15:
		sig = syscall.SIGTERM
	default:
		return
	}
	_ = cmd.Process.Signal(sig)
}

func (h *HostEnv) sys_signal_wait(ctx context.Context, m api.Module, stack []uint64) {
	ovPtr := uint32(stack[0])
	signum := uint32(stack[1])
	debugLog("ABI signal_wait submitted: signum=%d", signum)

	h.mu.Lock()
	if old, exists := h.signalWaiters[signum]; exists {
		if !old.isCancelled {
			old.isCancelled = true
			delete(h.activeOps, old.ovPtr)
			h.mu.Unlock()
			h.DecOpsFor(old)
			h.mu.Lock()
		}
	}
	state := h.registerOpLocked(ovPtr, nil)
	state.signum = signum
	h.signalWaiters[signum] = state
	h.mu.Unlock()
}

func (h *HostEnv) sys_process_exit(ctx context.Context, m api.Module, stack []uint64) {
	code := int32(stack[0])
	debugLog("ABI process_exit called: code=%d", code)
	h.mu.Lock()
	h.forcedExitCode = code
	handlesCount := len(h.handles)
	timersCount := len(h.timers)
	waitersCount := len(h.signalWaiters)

	live := 0
	ghost := 0
	for _, op := range h.activeOps {
		if op.isCancelled {
			ghost++
		} else {
			live++
		}
	}
	h.mu.Unlock()
	debugLog("HOST: process_exit(%d) called.\n", code)
	debugLog("  Live Ops:  %d\n", live)
	debugLog("  Ghost Ops: %d\n", ghost)
	debugLog("  Handles:   %d, Timers: %d, SignalWaiters: %d\n",
		handlesCount, timersCount, waitersCount)

	h.Close()
	if !h.embedded {
		os.Exit(int(code))
	}
}

func (h *HostEnv) sys_get_args(ctx context.Context, m api.Module, stack []uint64) {
	ptr := uint32(stack[0])
	lenBytes := uint32(stack[1])

	args := h.args
	var bytesNeeded uint32
	for _, arg := range args {
		bytesNeeded += uint32(len(arg)) + 1
	}

	count := uint64(len(args))
	debugLog("ABI get_args: requested_bytes=%d argc=%d required_bytes=%d", lenBytes, count, bytesNeeded)

	if ptr != 0 && lenBytes >= bytesNeeded {
		buf := make([]byte, bytesNeeded)
		offset := 0
		for _, arg := range args {
			copy(buf[offset:], arg)
			offset += len(arg)
			buf[offset] = 0
			offset++
		}
		if ok := m.Memory().Write(ptr, buf); !ok {
			panic("get_args: out of bounds")
		}
	}

	res := (count << 32) | uint64(bytesNeeded)
	stack[0] = api.EncodeI64(int64(res))
}

func (h *HostEnv) sys_get_env(ctx context.Context, m api.Module, stack []uint64) {
	ptr := uint32(stack[0])
	lenBytes := uint32(stack[1])

	var vars []string
	if h.envOverrides != nil {
		vars = guestEnvForWasm(h.envOverrides)
	} else {
		vars = guestEnvForWasm(os.Environ())
	}

	var bytesNeeded uint32
	for _, envVar := range vars {
		parts := strings.SplitN(envVar, "=", 2)
		k, v := parts[0], ""
		if len(parts) > 1 {
			v = parts[1]
		}
		bytesNeeded += uint32(len(k)) + 1 + uint32(len(v)) + 1
	}

	count := uint64(len(vars))
	verbosePresent := false
	for _, envVar := range vars {
		if envVar == "MOHABBAT_VERBOSE=1" {
			verbosePresent = true
			break
		}
	}
	debugLog("ABI get_env: requested_bytes=%d variables=%d required_bytes=%d verbose_present=%t",
		lenBytes, count, bytesNeeded, verbosePresent)

	if ptr != 0 && lenBytes >= bytesNeeded {
		buf := make([]byte, bytesNeeded)
		offset := 0
		for _, envVar := range vars {
			parts := strings.SplitN(envVar, "=", 2)
			k, v := parts[0], ""
			if len(parts) > 1 {
				v = parts[1]
			}
			copy(buf[offset:], k)
			offset += len(k)
			buf[offset] = '='
			offset++
			copy(buf[offset:], v)
			offset += len(v)
			buf[offset] = 0
			offset++
		}
		if ok := m.Memory().Write(ptr, buf); !ok {
			panic("get_env: out of bounds")
		}
	}

	res := (count << 32) | uint64(bytesNeeded)
	stack[0] = api.EncodeI64(int64(res))
}

func (h *HostEnv) sys_process_pipe(ctx context.Context, m api.Module, stack []uint64) {
	ovPtr := uint32(stack[0])

	r, w, err := os.Pipe()
	if err != nil {
		writeOverlapped(m, ovPtr, mapErrno(err), 0, 0)
		return
	}

	h.mu.Lock()
	rh := h.nextHandle
	h.nextHandle++
	h.handles[rh] = r

	wh := h.nextHandle
	h.nextHandle++
	h.handles[wh] = w
	h.mu.Unlock()

	res := (uint64(wh) << 32) | uint64(rh)
	writeOverlapped(m, ovPtr, 0, 0, res)
}
