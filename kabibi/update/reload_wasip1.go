//go:build wasip1

package update

import (
	"errors"
	"syscall"
)

// CanInProcessReload reports whether the running PAL advertises hot-reload support.
func CanInProcessReload() bool {
	pi := syscall.GetPlatformInfo()
	return pi != nil && (pi.Flags&syscall.PlatformFlagInProcessReload) != 0
}

// ReadReloadState returns parked JSON state handed off by the previous generation.
func ReadReloadState() (ParkedState, bool) {
	raw, ok := syscall.ReadReloadState()
	if !ok {
		return ParkedState{}, false
	}
	if len(raw) == 0 {
		return ParkedState{}, true
	}
	st, err := UnmarshalParkedState(raw)
	if err != nil {
		return ParkedState{}, false
	}
	return st, true
}

// TriggerInProcessReload hands unpacked pool slices and parked state to PAL.
// On success it returns nil and the caller must yield immediately so the runtime unwinds.
func TriggerInProcessReload(entries map[string][]byte, state []byte) error {
	if !CanInProcessReload() {
		return errors.New("in-process reload not supported by this host PAL")
	}
	platName, rtName := CurrentComponentNames()
	pal := entries[platName]
	rt := entries[rtName]
	wasm := entries["brain.wasm"]
	kwemu := entries["ddlj.wasm"]
	if len(kwemu) == 0 {
		kwemu = entries["kwemu.wasm"]
	}
	if len(pal) == 0 || len(rt) == 0 || len(wasm) == 0 {
		return errors.New("missing required unpacked components for reload")
	}
	return syscall.ProcessReload(pal, rt, wasm, kwemu, state)
}
