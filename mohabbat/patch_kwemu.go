package mohabbat

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
)

const (
	kwemuUpstreamRepo   = "https://github.com/pithings/unkernel.git"
	kwemuUpstreamCommit = "0e61fec2ad8630af85e83ad44af830cf443eacc7"
)

var (
	kwemuOverlayMu   sync.Mutex
	reZigArrayRepeat = regexp.MustCompile(`\[_\]([A-Za-z0-9_]+)\{\s*([^}]+?)\s*\}\s*\*\*\s*([A-Za-z0-9_]+)`)
)

// ApplyKwemuOverlay fetches upstream pithings/unkernel into target/kwemu-upstream
// (when not already cached), applies algorithmic Zig 0.17.1 + wasm32 compatibility
// edits in memory, and flushes changed files to mohabbat/rusticated-jit/kwemu.
func ApplyKwemuOverlay(ws string, verbose bool) error {
	kwemuOverlayMu.Lock()
	defer kwemuOverlayMu.Unlock()

	upstreamDir := filepath.Join(ws, "target", "kwemu-upstream")
	if err := ensureKwemuUpstream(upstreamDir, verbose); err != nil {
		return err
	}

	files := make(map[string][]byte)
	for _, sub := range []string{"src", "include"} {
		srcDir := filepath.Join(upstreamDir, sub)
		loaded, err := loadDirIntoMemory(srcDir)
		if err != nil {
			return fmt.Errorf("load kwemu %s: %w", sub, err)
		}
		for rel, data := range loaded {
			if sub == "src" && !strings.HasSuffix(rel, ".zig") {
				continue
			}
			if sub == "include" && rel != "kw_emu.h" {
				continue
			}
			files[sub+"/"+rel] = data
		}
	}
	if lic, err := os.ReadFile(filepath.Join(upstreamDir, "LICENSE")); err == nil {
		files["LICENSE"] = lic
	}

	patchKwemuFilesInMemory(files)

	dstDir := filepath.Join(ws, "mohabbat", "rusticated-jit", "kwemu")
	changed, err := flushJitFilesIfChanged(dstDir, files)
	if err != nil {
		return fmt.Errorf("flush kwemu overlay: %w", err)
	}
	if verbose || changed > 0 {
		vlogf(verbose, "🍆  kwemu overlay: %d file(s) updated in %s\n", changed, dstDir)
	}
	return nil
}

func ensureKwemuUpstream(upstreamDir string, verbose bool) error {
	sentinel := filepath.Join(upstreamDir, "src", "libkwemu.zig")
	header := filepath.Join(upstreamDir, "include", "kw_emu.h")
	if _, err1 := os.Stat(sentinel); err1 == nil {
		if _, err2 := os.Stat(header); err2 == nil {
			if out, err := exec.Command("git", "-C", upstreamDir, "rev-parse", "HEAD").Output(); err == nil {
				if strings.TrimSpace(string(out)) == kwemuUpstreamCommit {
					return nil
				}
			}
			vlogf(verbose, "🍆  Updating upstream kwemu to %s...\n", kwemuUpstreamCommit[:7])
			fetchCmd := exec.Command("git", "-C", upstreamDir, "fetch", "--depth", "1", "origin", kwemuUpstreamCommit)
			if out, err := fetchCmd.CombinedOutput(); err != nil {
				return fmt.Errorf("git fetch kwemu upstream %s: %w\n%s", kwemuUpstreamCommit, err, strings.TrimSpace(string(out)))
			}
			coCmd := exec.Command("git", "-C", upstreamDir, "checkout", "--detach", "FETCH_HEAD")
			if out, err := coCmd.CombinedOutput(); err != nil {
				return fmt.Errorf("git checkout kwemu upstream %s: %w\n%s", kwemuUpstreamCommit, err, strings.TrimSpace(string(out)))
			}
			return nil
		}
	}
	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(filepath.Dir(upstreamDir), 0o755); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Fetching upstream kwemu from %s (%s)...\n", kwemuUpstreamRepo, kwemuUpstreamCommit[:7])
	cmd := exec.Command("git", "clone", "--depth", "1", "--filter=blob:none", "--sparse", kwemuUpstreamRepo, upstreamDir)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git clone kwemu upstream: %w\n%s", err, strings.TrimSpace(string(out)))
	}
	sparseCmd := exec.Command("git", "-C", upstreamDir, "sparse-checkout", "set", "src", "include")
	if out, err := sparseCmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git sparse-checkout kwemu: %w\n%s", err, strings.TrimSpace(string(out)))
	}
	if out, err := exec.Command("git", "-C", upstreamDir, "rev-parse", "HEAD").Output(); err != nil || strings.TrimSpace(string(out)) != kwemuUpstreamCommit {
		fetchCmd := exec.Command("git", "-C", upstreamDir, "fetch", "--depth", "1", "origin", kwemuUpstreamCommit)
		if out, err := fetchCmd.CombinedOutput(); err != nil {
			return fmt.Errorf("git fetch kwemu upstream %s: %w\n%s", kwemuUpstreamCommit, err, strings.TrimSpace(string(out)))
		}
		coCmd := exec.Command("git", "-C", upstreamDir, "checkout", "--detach", "FETCH_HEAD")
		if out, err := coCmd.CombinedOutput(); err != nil {
			return fmt.Errorf("git checkout kwemu upstream %s: %w\n%s", kwemuUpstreamCommit, err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

func patchKwemuFilesInMemory(files map[string][]byte) {
	for rel, raw := range files {
		if !strings.HasSuffix(rel, ".zig") {
			continue
		}
		s := string(raw)
		orig := s

		// 1. Zig 0.17.1 compatibility: std.meta.Int -> @Int
		s = strings.ReplaceAll(s, "std.meta.Int(", "@Int(")

		// 2. Zig 0.17.1 compatibility: @typeInfo(E).@"enum".fields -> .field_names
		s = strings.ReplaceAll(s, `.@"enum".fields.`, `.@"enum".field_names.`)
		s = strings.ReplaceAll(s,
			"for (@typeInfo(H).@\"enum\".fields, 0..) |f, i| {\n        if (!seen[i] and !std.mem.eql(u8, f.name, \"generic\")) @compileError(\"op kind without a JIT family: \" ++ f.name);",
			"for (@typeInfo(H).@\"enum\".field_names, 0..) |fname, i| {\n        if (!seen[i] and !std.mem.eql(u8, fname, \"generic\")) @compileError(\"op kind without a JIT family: \" ++ fname);",
		)

		// 3. Zig 0.17.1 compatibility: array repetition [_]T{ val } ** N -> @as([N]T, @splat(val))
		if strings.Contains(s, "**") {
			s = reZigArrayRepeat.ReplaceAllString(s, `@as([$3]$1, @splat($2))`)
		}

		// 4. wasm32 pointer-size assertion and integer widths in emu/kwemu.zig
		if rel == "src/emu/kwemu.zig" {
			s = strings.ReplaceAll(s,
				"std.debug.assert(@sizeOf(usize) == 8);",
				"std.debug.assert(@sizeOf(usize) == 4 or @sizeOf(usize) == 8);",
			)
			s = strings.ReplaceAll(s,
				"return @ptrFromInt(@intFromPtr(self) + self.priv.grow.max - @sizeOf([Grow.dropped_n]u32));",
				"return @ptrFromInt(@intFromPtr(self) + @as(usize, @intCast(self.priv.grow.max)) - @sizeOf([Grow.dropped_n]u32));",
			)
			s = strings.ReplaceAll(s,
				"return .{ @intCast(key >> (64 - @ctz(@as(usize, Grow.dropped_n)))), @as(u32, @truncate(key)) | 1 };",
				"return .{ @intCast(key >> (64 - @ctz(@as(u64, Grow.dropped_n)))), @as(u32, @truncate(key)) | 1 };",
			)
		}

		// 4b. Zig 0.17.1 compatibility: avoid @bitCast([2]u64) to extern struct Op with enum field.
		if rel == "src/a64/ops.zig" {
			s = strings.ReplaceAll(s,
				"    pub inline fn op(d: Decoded) Op {\n        return @bitCast([2]u64{ d.lo, d.imm });\n    }",
				"    pub inline fn op(d: Decoded) Op {\n"+
					"        return .{\n"+
					"            .h = @enumFromInt(@as(u8, @truncate(d.lo))),\n"+
					"            .a = @truncate(d.lo >> 8),\n"+
					"            .b = @truncate(d.lo >> 16),\n"+
					"            .c = @truncate(d.lo >> 24),\n"+
					"            .d = @truncate(d.lo >> 32),\n"+
					"            .e = @truncate(d.lo >> 40),\n"+
					"            .f = @truncate(d.lo >> 48),\n"+
					"            .g = @truncate(d.lo >> 56),\n"+
					"            .imm = d.imm,\n"+
					"        };\n"+
					"    }",
			)
		}

		// 5. JIT enablement on wasm32 + Rusticated/Wazero active elem table wiring in emu/jitcore.zig
		if rel == "src/emu/jitcore.zig" {
			s = patchJitCoreForWazero(s)
		}

		if s != orig {
			files[rel] = []byte(s)
		}
	}
}

func patchJitCoreForWazero(s string) string {
	// Enable JIT on wasm32 as well as wasm64.
	s = strings.ReplaceAll(s,
		"pub const enabled = options.jit and builtin.cpu.arch == .wasm64;",
		"pub const enabled = options.jit and (builtin.cpu.arch == .wasm64 or builtin.cpu.arch == .wasm32);",
	)
	// Bind host JIT imports to Rusticated's "env" module.
	s = strings.ReplaceAll(s, `extern "unkernel" fn kw_host_jit_`, `extern "env" fn kw_host_jit_`)
	// Fix Stub.f @ptrFromInt(u64) on wasm32.
	s = strings.ReplaceAll(s,
		"const p: *volatile u32 = @ptrFromInt(cpu + off);",
		"const p: *volatile u32 = @ptrFromInt(@as(usize, @intCast(cpu + off)));",
	)
	// Track the 5-byte SLEB128 slot offset in the active elem section without changing Cpu layout.
	s = strings.ReplaceAll(s,
		"pub var simd_ok: bool = false;",
		"pub var simd_ok: bool = false;\nvar elem_slot_off: usize = 0;",
	)
	// Patch the active elem slot right after allocSlot(cpu) in install().
	s = strings.ReplaceAll(s,
		"            const r = kw_host_jit_compile(&st.buf, len, tableSlot(i), compile_warm);",
		"            {\n"+
			"                var sv = tableSlot(i);\n"+
			"                for (0..4) |k| {\n"+
			"                    st.buf[elem_slot_off + k] = @as(u8, @truncate(sv & 0x7f)) | 0x80;\n"+
			"                    sv >>= 7;\n"+
			"                }\n"+
			"                st.buf[elem_slot_off + 4] = @truncate(sv & 0x7f);\n"+
			"            }\n"+
			"            const r = kw_host_jit_compile(&st.buf, len, tableSlot(i), compile_warm);",
	)
	// Import memory & __indirect_function_table from "kwemu" instead of "env".
	s = strings.ReplaceAll(s,
		"            const table_len = 14; // the entry below\n"+
			"            const mem_len: u8 = if (e.shared) 0x12 else 0x0f;\n"+
			"            e.ops(&.{ 0x02, mem_len + (if (e.table) @as(u8, table_len) else 0), if (e.table) 0x02 else 0x01 });\n"+
			"            e.ops(&.{ 0x03, 'e', 'n', 'v', 0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02 });\n"+
			"            if (e.shared)\n"+
			"                e.ops(&.{ if (e.mem32) 0x03 else 0x07, 0x00, 0x80, 0x80, if (e.mem32) 0x04 else 0x10 })\n"+
			"            else\n"+
			"                e.ops(&.{ if (e.mem32) 0x00 else 0x04, 0x00 });\n"+
			"            if (e.table) {\n"+
			"                e.ops(&.{ 0x03, 'e', 'n', 'v', 0x05, 't', 'a', 'b', 'l', 'e', 0x01, 0x70 });\n"+
			"                e.ops(&.{ if (e.mem32) 0x00 else 0x04, 0x00 });\n"+
			"            }",
		"            const table_len = 36; // kwemu.__indirect_function_table\n"+
			"            const mem_len: u8 = if (e.shared) 0x14 else 0x11;\n"+
			"            e.ops(&.{ 0x02, mem_len + (if (e.table) @as(u8, table_len) else 0), if (e.table) 0x02 else 0x01 });\n"+
			"            e.ops(&.{ 0x05, 'k', 'w', 'e', 'm', 'u', 0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02 });\n"+
			"            if (e.shared)\n"+
			"                e.ops(&.{ if (e.mem32) 0x03 else 0x07, 0x00, 0x80, 0x80, if (e.mem32) 0x04 else 0x10 })\n"+
			"            else\n"+
			"                e.ops(&.{ if (e.mem32) 0x00 else 0x04, 0x00 });\n"+
			"            if (e.table) {\n"+
			"                e.ops(&.{ 0x05, 'k', 'w', 'e', 'm', 'u', 0x19, '_', '_', 'i', 'n', 'd', 'i', 'r', 'e', 'c', 't', '_', 'f', 'u', 'n', 'c', 't', 'i', 'o', 'n', '_', 't', 'a', 'b', 'l', 'e', 0x01, 0x70 });\n"+
			"                e.ops(&.{ if (e.mem32) 0x00 else 0x04, 0x00 });\n"+
			"            }",
	)
	// Emit active elem section (0x09) putting func 0 at (i32.const <slot>) right before code section (0x0a).
	s = strings.ReplaceAll(s,
		"            // export \"f\"\n"+
			"            e.ops(&.{ 0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00 });\n"+
			"            const code_at = e.pos;\n"+
			"            e.op(0x0a);",
		"            // export \"f\"\n"+
			"            e.ops(&.{ 0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00 });\n"+
			"            // active elem section: table 0, offset i32.const <5-byte sleb128>, funcidx [0]\n"+
			"            e.ops(&.{ 0x09, 0x0b, 0x01, 0x00, W.i32_const, 0x80, 0x80, 0x80, 0x80, 0x00, W.end, 0x01, 0x00 });\n"+
			"            elem_slot_off = e.pos - 8;\n"+
			"            const code_at = e.pos;\n"+
			"            e.op(0x0a);",
	)
	return s
}
