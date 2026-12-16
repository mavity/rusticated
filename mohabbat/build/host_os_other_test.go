//go:build !wasip1

package build

import "runtime"

func isWindowsHost() bool {
	return runtime.GOOS == "windows"
}
