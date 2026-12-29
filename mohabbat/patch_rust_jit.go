package mohabbat

import (
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
)

var rustastOverlayMu sync.Mutex

// RustastOverlaySpec describes an upstream Rust crate hydrated into
// `target/<Name>-upstream`, rewritten deterministically by `mohabbat/rustast`
// (Async + Context + typed Exit wavefront + optional SSR rules), and flushed
// into `mohabbat/rusticated-jit/<Name>`.
type RustastOverlaySpec struct {
	// Name identifies both `target/<Name>-upstream` and `mohabbat/rusticated-jit/<Name>`.
	Name string
	// RepoURL is the upstream Git URL to clone (shallow `--depth 1`).
	RepoURL string
	// Ref is the tag, branch, or commit to pin.
	Ref string
	// Sentinel is a relative path confirming the upstream checkout is valid.
	Sentinel string
	// StampVersion invalidates the flushed overlay when rules/tooling change.
	StampVersion string
	// IncludeDefaultAnchors passes `--default-anchors` (rusticated-rust std sync I/O).
	IncludeDefaultAnchors bool
	// IncludeContextAnchors passes `--context-anchors` (env/cwd/stdio/macro/exit).
	IncludeContextAnchors bool
	// ExtraAnchors passes additional `--anchor` paths.
	ExtraAnchors []string
	// ExtraCtxAnchors passes additional `--ctx-anchor` paths.
	ExtraCtxAnchors []string
	// MigrateTraits maps `OldTrait=NewTrait` for `--migrate-trait`.
	MigrateTraits map[string]string
	// SsrRules passes `pattern ==>> replacement` rules for `--ssr`.
	SsrRules []string
	// NoSysroot skips loading Rust sysroot (for self-contained crates).
	NoSysroot bool
	// NoRewriteMain skips wrapping `fn main()` with `std::spawn!(async_main())`.
	NoRewriteMain bool
}

// ApplyRustastOverlay hydrates an upstream Rust crate, runs `mohabbat/rustast`
// against a staging copy in `mohabbat/rusticated-jit/<Name>`, and stamps the result
// so subsequent builds skip work when unchanged.
func ApplyRustastOverlay(ws string, spec RustastOverlaySpec, verbose bool) error {
	rustastOverlayMu.Lock()
	defer rustastOverlayMu.Unlock()

	if spec.Name == "" || spec.RepoURL == "" || spec.Ref == "" {
		return fmt.Errorf("rustast overlay spec requires Name, RepoURL, and Ref")
	}

	dstDir := filepath.Join(ws, "mohabbat", jitDirName, spec.Name)
	stampPath := filepath.Join(dstDir, ".mohabbat-rustast-stamp")
	expectedStamp := spec.Ref + ":" + spec.StampVersion
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == expectedStamp {
		if spec.Sentinel == "" {
			return nil
		}
		if _, err := os.Stat(filepath.Join(dstDir, filepath.FromSlash(spec.Sentinel))); err == nil {
			return nil
		}
	}

	upstreamDir := filepath.Join(ws, "target", spec.Name+"-upstream")
	if err := ensureRustastUpstream(upstreamDir, spec, verbose); err != nil {
		return err
	}

	files, err := loadRustastTree(upstreamDir)
	if err != nil {
		return fmt.Errorf("load %s upstream: %w", spec.Name, err)
	}

	changed, err := flushJitFilesIfChanged(dstDir, files)
	if err != nil {
		return fmt.Errorf("flush %s staging tree: %w", spec.Name, err)
	}
	pruned, err := pruneStaleJitFiles(dstDir, files, map[string]bool{
		".mohabbat-rustast-stamp": true,
	})
	if err != nil {
		return fmt.Errorf("prune %s stale files: %w", spec.Name, err)
	}
	vlogf(verbose, "🍆  rustast overlay %s: staged %d file(s), pruned %d stale file(s) in %s\n", spec.Name, changed, pruned, dstDir)

	// Build/run the host-side `rustast` CLI in place on the overlay copy (never touching upstream).
	manifestPath := filepath.Join(ws, "mohabbat", "rustast", "Cargo.toml")
	args := []string{
		"run", "--manifest-path", manifestPath, "--release", "--",
		"--manifest", dstDir,
		"--apply",
	}
	if spec.IncludeDefaultAnchors {
		args = append(args, "--default-anchors")
	}
	if spec.IncludeContextAnchors {
		args = append(args, "--context-anchors")
	}
	for _, a := range spec.ExtraAnchors {
		args = append(args, "--anchor", a)
	}
	for _, a := range spec.ExtraCtxAnchors {
		args = append(args, "--ctx-anchor", a)
	}
	for oldTrait, newTrait := range spec.MigrateTraits {
		args = append(args, "--migrate-trait", oldTrait+"="+newTrait)
	}
	for _, rule := range spec.SsrRules {
		args = append(args, "--ssr", rule)
	}
	if spec.NoSysroot {
		args = append(args, "--no-sysroot")
	}
	if spec.NoRewriteMain {
		args = append(args, "--no-rewrite-main")
	}

	cmd := exec.Command("cargo", args...)
	cmd.Dir = ws
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("rustast rewrite failed for %s: %w\n%s", spec.Name, err, strings.TrimSpace(string(out)))
	}

	if err := writeFileIfChanged(stampPath, []byte(expectedStamp+"\n")); err != nil {
		return fmt.Errorf("write rustast overlay stamp: %w", err)
	}
	return nil
}

func ensureRustastUpstream(upstreamDir string, spec RustastOverlaySpec, verbose bool) error {
	stampPath := filepath.Join(upstreamDir, ".source-stamp")
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == spec.Ref {
		if spec.Sentinel == "" {
			return nil
		}
		if _, err := os.Stat(filepath.Join(upstreamDir, filepath.FromSlash(spec.Sentinel))); err == nil {
			return nil
		}
	}
	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(filepath.Dir(upstreamDir), 0o755); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Fetching upstream %s (%s) from %s...\n", spec.Name, spec.Ref, spec.RepoURL)
	cmd := exec.Command("git", "clone", "--depth", "1", "--branch", spec.Ref, spec.RepoURL, upstreamDir)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git clone %s upstream: %w\n%s", spec.Name, err, strings.TrimSpace(string(out)))
	}
	return writeFileIfChanged(stampPath, []byte(spec.Ref+"\n"))
}

func loadRustastTree(root string) (map[string][]byte, error) {
	files := make(map[string][]byte)
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if d.Name() == ".git" || d.Name() == "target" {
				return filepath.SkipDir
			}
			return nil
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		files[filepath.ToSlash(rel)] = data
		return nil
	})
	return files, err
}

// pruneStaleJitFiles removes any file under dstDir that is not present in expected
// (and not listed in keep), preventing deleted upstream files from breaking rebuilds.
func pruneStaleJitFiles(dstDir string, expected map[string][]byte, keep map[string]bool) (int, error) {
	pruned := 0
	err := filepath.WalkDir(dstDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(dstDir, path)
		if err != nil {
			return err
		}
		relSlash := filepath.ToSlash(rel)
		if keep[relSlash] {
			return nil
		}
		if _, ok := expected[relSlash]; ok {
			return nil
		}
		if err := os.Remove(path); err != nil {
			return err
		}
		pruned++
		return nil
	})
	return pruned, err
}
