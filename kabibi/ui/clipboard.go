package ui

import (
	"sync"

	"github.com/atotto/clipboard"
)

var (
	clipboardMu          sync.Mutex
	clipboardFallback    string
	clipboardWriteOK     = true
	writeSystemClipboard = clipboard.WriteAll
	readSystemClipboard  = clipboard.ReadAll
)

// SetClipboard writes value to the system clipboard, records an in-process
// fallback, and invokes copyOSC52 if the system clipboard write fails.
func SetClipboard(value string, copyOSC52 func(string)) {
	err := writeSystemClipboard(value)
	clipboardMu.Lock()
	clipboardFallback = value
	clipboardWriteOK = err == nil
	clipboardMu.Unlock()
	if err != nil && copyOSC52 != nil {
		copyOSC52(value)
	}
}

// GetClipboard reads from the system clipboard when the last write succeeded,
// or from the in-process fallback when system clipboard writes are failing.
func GetClipboard() string {
	clipboardMu.Lock()
	writeOK := clipboardWriteOK
	fallback := clipboardFallback
	clipboardMu.Unlock()

	if writeOK {
		if v, err := readSystemClipboard(); err == nil && v != "" {
			return v
		}
		return fallback
	}
	if fallback != "" {
		return fallback
	}
	if v, err := readSystemClipboard(); err == nil {
		return v
	}
	return ""
}

// SetClipboardHooksForTest overrides system clipboard read/write hooks for tests
// and returns a restore function.
func SetClipboardHooksForTest(writeFn func(string) error, readFn func() (string, error)) func() {
	clipboardMu.Lock()
	origWrite := writeSystemClipboard
	origRead := readSystemClipboard
	origFallback := clipboardFallback
	origOK := clipboardWriteOK
	if writeFn != nil {
		writeSystemClipboard = writeFn
	}
	if readFn != nil {
		readSystemClipboard = readFn
	}
	clipboardFallback = ""
	clipboardWriteOK = true
	clipboardMu.Unlock()

	return func() {
		clipboardMu.Lock()
		writeSystemClipboard = origWrite
		readSystemClipboard = origRead
		clipboardFallback = origFallback
		clipboardWriteOK = origOK
		clipboardMu.Unlock()
	}
}
