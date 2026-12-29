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
// `target/<Name>-upstream` (or copied from local `SourceDir`), rewritten
// deterministically by `mohabbat/rustast` (Async + Context + typed Exit wavefront
// + optional SSR rules), and flushed into `mohabbat/rusticated-jit/<Name>`.
type RustastOverlaySpec struct {
	// Name identifies both `target/<Name>-upstream` and `mohabbat/rusticated-jit/<Name>`.
	Name string
	// SourceDir is an optional local directory to stage from instead of cloning RepoURL.
	SourceDir string
	// RepoURL is the upstream Git URL to clone (shallow `--depth 1`) when SourceDir is empty.
	RepoURL string
	// Ref is the tag, branch, or commit to pin (or local version tag when SourceDir is set).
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

	if spec.Name == "" {
		return fmt.Errorf("rustast overlay spec requires Name")
	}
	if spec.SourceDir == "" && (spec.RepoURL == "" || spec.Ref == "") {
		return fmt.Errorf("rustast overlay spec %q requires either SourceDir or RepoURL+Ref", spec.Name)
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

	var upstreamDir string
	if spec.SourceDir != "" {
		upstreamDir = spec.SourceDir
		if !filepath.IsAbs(upstreamDir) {
			upstreamDir = filepath.Join(ws, upstreamDir)
		}
	} else {
		upstreamDir = filepath.Join(ws, "target", spec.Name+"-upstream")
		if err := ensureRustastUpstream(upstreamDir, spec, verbose); err != nil {
			return err
		}
	}

	files, err := loadRustastTree(upstreamDir)
	if err != nil {
		return fmt.Errorf("load %s upstream: %w", spec.Name, err)
	}
	// Ensure standalone single-crate overlays carry `[workspace]` so Cargo/rust-analyzer
	// does not reject them as stray members of the enclosing repository workspace.
	if rawToml, ok := files["Cargo.toml"]; ok && !strings.Contains(string(rawToml), "[workspace]") {
		files["Cargo.toml"] = append(append([]byte(nil), rawToml...), []byte("\n[workspace]\n")...)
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
	if verbose {
		args = append(args, "--verbose")
	}

	cmd := rustCommand("cargo", args...)
	cmd.Dir = ws
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("rustast rewrite failed for %s: %w\n%s", spec.Name, err, strings.TrimSpace(string(out)))
	}

	if err := writeFileIfChanged(stampPath, []byte(expectedStamp+"\n")); err != nil {
		return fmt.Errorf("write rustast overlay stamp: %w", err)
	}
	return nil
}

// ApplyWorkspaceRustastOverlays scans `[workspace] members` in `<ws>/Cargo.toml`
// and applies any `[[package.metadata.mohabbat.rustast]]` overlays declared by
// workspace member crates before `cargo` inspects the workspace manifest.
func ApplyWorkspaceRustastOverlays(ws string, verbose bool) error {
	rootToml := filepath.Join(ws, "Cargo.toml")
	data, err := os.ReadFile(rootToml)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("read workspace %s: %w", rootToml, err)
	}
	inWorkspace := false
	for _, rawLine := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			inWorkspace = line == "[workspace]"
			continue
		}
		if !inWorkspace {
			continue
		}
		if strings.HasPrefix(line, "members") {
			if eq := strings.IndexByte(line, '='); eq > 0 {
				for _, member := range parseTomlStringList(line[eq+1:]) {
					memberDir := filepath.Join(ws, filepath.FromSlash(member))
					if err := ApplyProjectRustastOverlays(ws, memberDir, verbose); err != nil {
						return err
					}
				}
			}
		}
	}
	return nil
}

// ApplyProjectRustastOverlays reads optional `[[package.metadata.mohabbat.rustast]]`
// overlay declarations from `<absProjectDir>/Cargo.toml` and applies each via `ApplyRustastOverlay`.
func ApplyProjectRustastOverlays(ws, absProjectDir string, verbose bool) error {
	cargoToml := filepath.Join(absProjectDir, "Cargo.toml")
	data, err := os.ReadFile(cargoToml)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("read %s: %w", cargoToml, err)
	}
	specs, err := parseProjectRustastOverlays(string(data))
	if err != nil {
		return fmt.Errorf("parse rustast overlays in %s: %w", cargoToml, err)
	}
	for _, spec := range specs {
		if err := ApplyRustastOverlay(ws, spec, verbose); err != nil {
			return err
		}
	}
	return nil
}

// parseProjectRustastOverlays extracts `[[package.metadata.mohabbat.rustast]]` tables
// from a Cargo.toml string without external TOML dependencies.
func parseProjectRustastOverlays(tomlContent string) ([]RustastOverlaySpec, error) {
	var specs []RustastOverlaySpec
	var cur *RustastOverlaySpec
	inSection := false

	for _, rawLine := range strings.Split(tomlContent, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			if line == "[[package.metadata.mohabbat.rustast]]" {
				if cur != nil {
					specs = append(specs, *cur)
				}
				cur = &RustastOverlaySpec{}
				inSection = true
			} else {
				if cur != nil {
					specs = append(specs, *cur)
					cur = nil
				}
				inSection = false
			}
			continue
		}
		if !inSection || cur == nil {
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq < 0 {
			continue
		}
		key := strings.TrimSpace(line[:eq])
		val := strings.TrimSpace(line[eq+1:])
		switch key {
		case "name":
			cur.Name = unquoteTomlString(val)
		case "source_dir":
			cur.SourceDir = unquoteTomlString(val)
		case "repo":
			cur.RepoURL = unquoteTomlString(val)
		case "ref":
			cur.Ref = unquoteTomlString(val)
		case "sentinel":
			cur.Sentinel = unquoteTomlString(val)
		case "stamp":
			cur.StampVersion = unquoteTomlString(val)
		case "default_anchors":
			cur.IncludeDefaultAnchors = val == "true"
		case "context_anchors":
			cur.IncludeContextAnchors = val == "true"
		case "no_sysroot":
			cur.NoSysroot = val == "true"
		case "no_rewrite_main":
			cur.NoRewriteMain = val == "true"
		case "extra_anchors":
			cur.ExtraAnchors = parseTomlStringList(val)
		case "extra_ctx_anchors":
			cur.ExtraCtxAnchors = parseTomlStringList(val)
		case "ssr_rules":
			cur.SsrRules = parseTomlStringList(val)
		}
	}
	if cur != nil {
		specs = append(specs, *cur)
	}
	return specs, nil
}

func unquoteTomlString(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && ((s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'')) {
		return s[1 : len(s)-1]
	}
	return s
}

func parseTomlStringList(s string) []string {
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, "[") || !strings.HasSuffix(s, "]") {
		return nil
	}
	inner := strings.TrimSpace(s[1 : len(s)-1])
	if inner == "" {
		return nil
	}
	var out []string
	for _, part := range strings.Split(inner, ",") {
		item := unquoteTomlString(part)
		if item != "" {
			out = append(out, item)
		}
	}
	return out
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
