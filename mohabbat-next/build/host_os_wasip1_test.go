//go:build wasip1

package main

import "syscall"

func isWindowsHost() bool {
	pi := syscall.GetPlatformInfo()
	return pi != nil && pi.OSKind == 1
}
