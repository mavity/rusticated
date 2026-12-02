package mohabbat

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

const kwemuUpstreamRepo = "https://github.com/pithings/unkernel.git"

var (
	reZigArrayRepeat = regexp.MustCompile(`\[_\]([A-Za-z0-9_]+)\{\s*([^}]+?)\s*\}\s*\*\*\s*(\d+)`)
)

// ApplyKwemuOverlay fetches upstream pithings/unkernel into target/kwemu-upstream
// (when not already cached), applies algorithmic Zig 0.17.1 + wasm32 compatibility
// edits in memory, and flushes changed files to mohabbat/rusticated-jit/kwemu.
func ApplyKwemuOverlay(ws string, verbose bool) error {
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
			return nil
		}
	}
	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(filepath.Dir(upstreamDir), 0o755); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Fetching upstream kwemu from %s...\n", kwemuUpstreamRepo)
	cmd := exec.Command("git", "clone", "--depth", "1", "--filter=blob:none", "--sparse", kwemuUpstreamRepo, upstreamDir)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git clone kwemu upstream: %w\n%s", err, strings.TrimSpace(string(out)))
	}
	sparseCmd := exec.Command("git", "-C", upstreamDir, "sparse-checkout", "set", "src", "include")
	if out, err := sparseCmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git sparse-checkout kwemu: %w\n%s", err, strings.TrimSpace(string(out)))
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

		// 3. Zig 0.17.1 compatibility: array repetition [_]T{ val } ** N -> @as([N]T, @splat(val))
		if strings.Contains(s, "**") {
			s = reZigArrayRepeat.ReplaceAllString(s, `@as([$3]$1, @splat($2))`)
		}

		// 4. wasm32 pointer-size assertion in emu/kwemu.zig
		if rel == "src/emu/kwemu.zig" {
			s = strings.ReplaceAll(s,
				"std.debug.assert(@sizeOf(usize) == 8);",
				"std.debug.assert(@sizeOf(usize) == 4 or @sizeOf(usize) == 8);",
			)
		}

		if s != orig {
			files[rel] = []byte(s)
		}
	}
}
