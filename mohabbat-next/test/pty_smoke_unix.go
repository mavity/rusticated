//go:build !windows

package main

import (
	"fmt"
	"os/exec"
)

type smokePty struct{}

func (p *smokePty) Read(_ []byte) (int, error)  { return 0, fmt.Errorf("PTY smoke unsupported") }
func (p *smokePty) Write(_ []byte) (int, error) { return 0, fmt.Errorf("PTY smoke unsupported") }
func (p *smokePty) Wait() error                 { return nil }
func (p *smokePty) Close() error                { return nil }

func startSmokePty(_ *exec.Cmd, _, _ int) (*smokePty, error) {
	return nil, fmt.Errorf("PTY smoke requires Windows ConPTY")
}
