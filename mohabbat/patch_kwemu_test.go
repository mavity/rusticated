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

func TestPatchJitCoreForWazeroAnchors(t *testing.T) {
	src := strings.Join([]string{
		`pub const enabled = options.jit and builtin.cpu.arch == .wasm64;`,
		`extern "unkernel" fn kw_host_jit_caps() u32;`,
		`const p: *volatile u32 = @ptrFromInt(cpu + off);`,
		`pub var simd_ok: bool = false;`,
		`            const r = kw_host_jit_compile(&st.buf, len, tableSlot(i), compile_warm);`,
		`            // export "f"`,
		`            e.ops(&.{ 0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00 });`,
		`            const code_at = e.pos;`,
		`            e.op(0x0a);`,
	}, "\n")
	out := patchJitCoreForWazero(src)

	for _, want := range []string{
		`builtin.cpu.arch == .wasm32`,
		`extern "env" fn kw_host_jit_`,
		`var elem_slot_off: usize = 0;`,
		`st.buf[elem_slot_off + k]`,
		`elem_slot_off = e.pos - 8;`,
		`const code_at = e.pos;`,
	} {
		if !strings.Contains(out, want) {
			t.Fatalf("expected %q in patched jitcore output, got:\n%s", want, out)
		}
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
