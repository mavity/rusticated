//go:build !wasip1

package update

import "errors"

// CanInProcessReload is false for native non-WASM builds (no PAL host).
func CanInProcessReload() bool {
	return false
}

// ReadReloadState always returns false on native non-WASM builds.
func ReadReloadState() (ParkedState, bool) {
	return ParkedState{}, false
}

// TriggerInProcessReload is unsupported on native non-WASM builds.
func TriggerInProcessReload(_ map[string][]byte, _ []byte) error {
	return errors.New("in-process reload is only available in Mohabbat WASM vegetables")
}
