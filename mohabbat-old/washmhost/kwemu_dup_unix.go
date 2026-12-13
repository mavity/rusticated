//go:build !windows

package main

import (
	"os"
	"syscall"
)

func dupHostFile(f *os.File) (*os.File, error) {
	dupFd, err := syscall.Dup(int(f.Fd()))
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(dupFd), f.Name()), nil
}
