//go:build !wasip1

package usermount

import "errors"

// ErrHostUnsupported indicates userland ABI mounts require the Rusticated WASM host.
var ErrHostUnsupported = errors.New("usermount: requires Rusticated WASM host")

func Start(string, FS, bool) (*Mount, error) {
	return nil, ErrHostUnsupported
}
