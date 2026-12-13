//go:build !wasip1

package main

import "runtime"

func isWindowsHost() bool {
	return runtime.GOOS == "windows"
}
