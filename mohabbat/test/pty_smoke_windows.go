//go:build windows

package main

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

type smokePty struct {
	io.ReadWriteCloser
	hpcon   windows.Handle
	inPipe  *os.File
	outPipe *os.File
	proc    *os.Process
	mu      sync.Mutex
	closed  bool
}

func (p *smokePty) Read(b []byte) (int, error)  { return p.outPipe.Read(b) }
func (p *smokePty) Write(b []byte) (int, error) { return p.inPipe.Write(b) }

func (p *smokePty) Wait() error {
	state, err := p.proc.Wait()
	if err != nil {
		return err
	}
	if !state.Success() {
		return &exec.ExitError{ProcessState: state}
	}
	return nil
}

func (p *smokePty) Close() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	p.closed = true
	if p.proc != nil {
		_ = p.proc.Kill()
	}
	if p.inPipe != nil {
		_ = p.inPipe.Close()
	}
	if p.hpcon != 0 {
		windows.ClosePseudoConsole(p.hpcon)
		p.hpcon = 0
	}
	if p.outPipe != nil {
		_ = p.outPipe.Close()
	}
	return nil
}

func startSmokePty(cmd *exec.Cmd, cols, rows int) (*smokePty, error) {
	var inRead, inWrite windows.Handle
	var outRead, outWrite windows.Handle
	if err := windows.CreatePipe(&inRead, &inWrite, nil, 0); err != nil {
		return nil, fmt.Errorf("CreatePipe in: %w", err)
	}
	if err := windows.CreatePipe(&outRead, &outWrite, nil, 0); err != nil {
		_ = windows.CloseHandle(inRead)
		_ = windows.CloseHandle(inWrite)
		return nil, fmt.Errorf("CreatePipe out: %w", err)
	}

	var hpcon windows.Handle
	if err := windows.CreatePseudoConsole(windows.Coord{X: int16(cols), Y: int16(rows)}, inRead, outWrite, 0, &hpcon); err != nil {
		_ = windows.CloseHandle(inRead)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		_ = windows.CloseHandle(outWrite)
		return nil, fmt.Errorf("CreatePseudoConsole: %w", err)
	}
	_ = windows.CloseHandle(inRead)
	_ = windows.CloseHandle(outWrite)

	attrList, err := windows.NewProcThreadAttributeList(1)
	if err != nil {
		windows.ClosePseudoConsole(hpcon)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		return nil, fmt.Errorf("NewProcThreadAttributeList: %w", err)
	}
	defer attrList.Delete()

	const procThreadAttributePseudoconsole = 0x00020016
	if err := attrList.Update(procThreadAttributePseudoconsole, unsafe.Pointer(hpcon), unsafe.Sizeof(hpcon)); err != nil {
		windows.ClosePseudoConsole(hpcon)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		return nil, fmt.Errorf("UpdateProcThreadAttribute: %w", err)
	}

	si := windows.StartupInfoEx{
		StartupInfo: windows.StartupInfo{
			Cb:    uint32(unsafe.Sizeof(windows.StartupInfoEx{})),
			Flags: windows.STARTF_USESTDHANDLES,
		},
		ProcThreadAttributeList: attrList.List(),
	}

	args := append([]string{cmd.Path}, cmd.Args[1:]...)
	var quoted []string
	for _, a := range args {
		quoted = append(quoted, windows.EscapeArg(a))
	}
	cmdLine, err := windows.UTF16PtrFromString(strings.Join(quoted, " "))
	if err != nil {
		windows.ClosePseudoConsole(hpcon)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		return nil, err
	}
	var dirPtr *uint16
	if cmd.Dir != "" {
		dirPtr, _ = windows.UTF16PtrFromString(cmd.Dir)
	}

	var pi windows.ProcessInformation
	if err := windows.CreateProcess(
		nil,
		cmdLine,
		nil,
		nil,
		false,
		windows.EXTENDED_STARTUPINFO_PRESENT,
		nil,
		dirPtr,
		&si.StartupInfo,
		&pi,
	); err != nil {
		windows.ClosePseudoConsole(hpcon)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		return nil, fmt.Errorf("CreateProcess: %w", err)
	}
	_ = windows.CloseHandle(pi.Thread)
	_ = windows.CloseHandle(pi.Process)

	proc, err := os.FindProcess(int(pi.ProcessId))
	if err != nil {
		windows.ClosePseudoConsole(hpcon)
		_ = windows.CloseHandle(inWrite)
		_ = windows.CloseHandle(outRead)
		return nil, err
	}

	return &smokePty{
		hpcon:   hpcon,
		inPipe:  os.NewFile(uintptr(inWrite), "|pty_in"),
		outPipe: os.NewFile(uintptr(outRead), "|pty_out"),
		proc:    proc,
	}, nil
}
