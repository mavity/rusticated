package mohabbat

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseProjectRustastOverlays(t *testing.T) {
	toml := `
[package]
name = "demo"
version = "0.1.0"

[[package.metadata.mohabbat.rustast]]
name = "my_coreutil"
repo = "https://example.com/my_coreutil.git"
ref = "v1.0.0"
sentinel = "src/lib.rs"
stamp = "v1"
default_anchors = true
context_anchors = true
no_sysroot = false
no_rewrite_main = true
extra_anchors = ["my_coreutil::sync_io"]
extra_ctx_anchors = ["my_coreutil::env_get"]
ssr_rules = ["old_fn($a) ==>> new_fn($a)"]

[dependencies]
foo = "1.0"
`
	specs, err := parseProjectRustastOverlays(toml)
	if err != nil {
		t.Fatalf("parseProjectRustastOverlays failed: %v", err)
	}
	if len(specs) != 1 {
		t.Fatalf("expected 1 overlay spec, got %d", len(specs))
	}
	got := specs[0]
	if got.Name != "my_coreutil" || got.RepoURL != "https://example.com/my_coreutil.git" || got.Ref != "v1.0.0" {
		t.Fatalf("unexpected basic fields: %+v", got)
	}
	if !got.IncludeDefaultAnchors || !got.IncludeContextAnchors || got.NoSysroot || !got.NoRewriteMain {
		t.Fatalf("unexpected boolean flags: %+v", got)
	}
	if len(got.ExtraAnchors) != 1 || got.ExtraAnchors[0] != "my_coreutil::sync_io" {
		t.Fatalf("unexpected extra_anchors: %+v", got.ExtraAnchors)
	}
	if len(got.ExtraCtxAnchors) != 1 || got.ExtraCtxAnchors[0] != "my_coreutil::env_get" {
		t.Fatalf("unexpected extra_ctx_anchors: %+v", got.ExtraCtxAnchors)
	}
	if len(got.SsrRules) != 1 || got.SsrRules[0] != "old_fn($a) ==>> new_fn($a)" {
		t.Fatalf("unexpected ssr_rules: %+v", got.SsrRules)
	}
}

func TestApplyRustastOverlayLocal(t *testing.T) {
	// Resolve repository root so `ApplyRustastOverlay` can invoke `mohabbat/rustast/Cargo.toml`.
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	ws := filepath.Dir(wd)

	srcDir := t.TempDir()
	cargoToml := `[package]
name = "overlay_demo"
version = "0.1.0"
edition = "2024"
`
	libRs := `pub fn sync_read() -> usize { 7 }

pub fn caller() -> usize {
    sync_read() + 1
}
`
	if err := os.WriteFile(filepath.Join(srcDir, "Cargo.toml"), []byte(cargoToml), 0o644); err != nil {
		t.Fatalf("write Cargo.toml: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(srcDir, "src"), 0o755); err != nil {
		t.Fatalf("mkdir src: %v", err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, "src", "lib.rs"), []byte(libRs), 0o644); err != nil {
		t.Fatalf("write lib.rs: %v", err)
	}

	overlayName := "_test_rustast_overlay_demo"
	dstDir := filepath.Join(ws, "mohabbat", jitDirName, overlayName)
	t.Cleanup(func() {
		_ = os.RemoveAll(dstDir)
	})

	spec := RustastOverlaySpec{
		Name:          overlayName,
		SourceDir:     srcDir,
		Ref:           "local",
		StampVersion:  "test-1",
		Sentinel:      "src/lib.rs",
		ExtraAnchors:  []string{"overlay_demo::sync_read"},
		NoSysroot:     true,
		NoRewriteMain: true,
	}

	if err := ApplyRustastOverlay(ws, spec, false); err != nil {
		t.Fatalf("ApplyRustastOverlay failed: %v", err)
	}

	rewrittenBytes, err := os.ReadFile(filepath.Join(dstDir, "src", "lib.rs"))
	if err != nil {
		t.Fatalf("read rewritten lib.rs: %v", err)
	}
	rewritten := string(rewrittenBytes)
	if !strings.Contains(rewritten, "pub async fn caller() -> usize") {
		t.Fatalf("expected async caller in rewritten overlay, got:\n%s", rewritten)
	}
	if !strings.Contains(rewritten, "sync_read().await + 1") {
		t.Fatalf("expected .await in rewritten overlay, got:\n%s", rewritten)
	}

	// Upstream source must remain untouched.
	origBytes, err := os.ReadFile(filepath.Join(srcDir, "src", "lib.rs"))
	if err != nil {
		t.Fatalf("read upstream lib.rs: %v", err)
	}
	if string(origBytes) != libRs {
		t.Fatalf("upstream source was modified")
	}

	// Second call must hit stamp cache cleanly.
	if err := ApplyRustastOverlay(ws, spec, false); err != nil {
		t.Fatalf("second ApplyRustastOverlay (cache hit) failed: %v", err)
	}
}
