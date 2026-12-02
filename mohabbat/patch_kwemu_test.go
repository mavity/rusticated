package mohabbat

import (
	"os"
	"path/filepath"
	"testing"
)

func TestApplyKwemuOverlay(t *testing.T) {
	ws, err := ResolveWorkspace("")
	if err != nil {
		t.Fatalf("ResolveWorkspace: %v", err)
	}
	if err := ApplyKwemuOverlay(ws, true); err != nil {
		t.Fatalf("ApplyKwemuOverlay (first): %v", err)
	}
	dst := filepath.Join(ws, "mohabbat", "rusticated-jit", "kwemu")
	if _, err := os.Stat(filepath.Join(dst, "src", "libkwemu.zig")); err != nil {
		t.Fatalf("missing libkwemu.zig in overlay: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dst, "include", "kw_emu.h")); err != nil {
		t.Fatalf("missing kw_emu.h in overlay: %v", err)
	}
	// Second run must be idempotent.
	if err := ApplyKwemuOverlay(ws, true); err != nil {
		t.Fatalf("ApplyKwemuOverlay (second): %v", err)
	}
}
