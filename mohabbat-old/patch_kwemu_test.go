package mohabbat

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPatchKwemuFilesInMemoryZig017(t *testing.T) {
	files := map[string][]byte{
		"src/emu/kwemu.zig": []byte("var seen = [_]bool{false} ** dtlb_n;\nvar arr = [_]u32{ 0 } ** 16;\nstd.debug.assert(@sizeOf(usize) == 8);\n"),
		"src/a64/ops.zig": []byte("    pub inline fn op(d: Decoded) Op {\n        return @bitCast([2]u64{ d.lo, d.imm });\n    }\n"),
	}
	patchKwemuFilesInMemory(files)

	kw := string(files["src/emu/kwemu.zig"])
	if !strings.Contains(kw, "@as([dtlb_n]bool, @splat(false))") {
		t.Fatalf("expected identifier array repeat rewrite, got:\n%s", kw)
	}
	if !strings.Contains(kw, "@as([16]u32, @splat(0))") {
		t.Fatalf("expected numeric array repeat rewrite, got:\n%s", kw)
	}
	if !strings.Contains(kw, "std.debug.assert(@sizeOf(usize) == 4 or @sizeOf(usize) == 8);") {
		t.Fatalf("expected wasm32 usize assert rewrite, got:\n%s", kw)
	}

	ops := string(files["src/a64/ops.zig"])
	if strings.Contains(ops, "@bitCast([2]u64{ d.lo, d.imm })") {
		t.Fatalf("expected @bitCast to Op to be rewritten, got:\n%s", ops)
	}
	if !strings.Contains(ops, ".h = @enumFromInt(@as(u8, @truncate(d.lo)))") {
		t.Fatalf("expected direct Op struct literal rewrite, got:\n%s", ops)
	}
}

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
