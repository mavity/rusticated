package mohabbat

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDisableTargetStdMetadata(t *testing.T) {
	spec := map[string]interface{}{
		"metadata": map[string]interface{}{
			"std": true,
			"standard_library_support": map[string]interface{}{
				"default":   []interface{}{"core", "alloc", "std"},
				"supported": []interface{}{"core", "alloc", "std"},
			},
		},
	}

	disableTargetStdMetadata(spec)

	metadata := spec["metadata"].(map[string]interface{})
	if metadata["std"] != false {
		t.Fatalf("metadata.std = %v, want false", metadata["std"])
	}
	support := metadata["standard_library_support"].(map[string]interface{})
	for _, key := range []string{"default", "supported"} {
		for _, crate := range support[key].([]interface{}) {
			if crate == "std" {
				t.Errorf("metadata.standard_library_support.%s still contains std", key)
			}
		}
	}
}

func TestCollectRlibArtifactsFromNestedBuildOutput(t *testing.T) {
	releaseDir := t.TempDir()
	corePath := filepath.Join(releaseDir, "build", "core", "hash", "out", "libcore-hash.rlib")
	stdPath := filepath.Join(releaseDir, "build", "rusticated", "hash", "out", "libstd-hash.rlib")
	rmetaPath := filepath.Join(releaseDir, "build", "rusticated", "hash", "out", "libstd-hash.rmeta")
	for _, path := range []string{corePath, stdPath, rmetaPath} {
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatalf("create artifact directory: %v", err)
		}
		if err := os.WriteFile(path, []byte("artifact"), 0o600); err != nil {
			t.Fatalf("write artifact: %v", err)
		}
	}

	paths, dependencyDirs, err := collectRlibArtifacts(releaseDir)
	if err != nil {
		t.Fatalf("collectRlibArtifacts: %v", err)
	}
	for crate, want := range map[string]string{"core": corePath, "std": stdPath} {
		if got := filepath.FromSlash(paths[crate]); got != want {
			t.Errorf("artifact path for %s = %q, want %q", crate, got, want)
		}
	}
	if len(dependencyDirs) != 2 {
		t.Fatalf("dependency directories = %v, want the two .rlib parent directories", dependencyDirs)
	}
}

func TestSelectHostTargetForWindowsGNUHost(t *testing.T) {
	tests := []struct {
		name  string
		host  string
		built []string
		want  string
	}{
		{
			name:  "GNU host falls back to GNULLVM target",
			host:  "x86_64-pc-windows-gnu",
			built: []string{"x86_64-rusticated-windows-gnullvm"},
			want:  "x86_64-rusticated-windows-gnullvm",
		},
		{
			name:  "GNU host prefers matching GNU target",
			host:  "x86_64-pc-windows-gnu",
			built: []string{"x86_64-rusticated-windows-gnullvm", "x86_64-rusticated-windows-gnu"},
			want:  "x86_64-rusticated-windows-gnu",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := selectHostTarget(tt.host, tt.built); got != tt.want {
				t.Fatalf("selectHostTarget(%q, %v) = %q, want %q", tt.host, tt.built, got, tt.want)
			}
		})
	}
}

func TestAppendSlashDependencyDirUsesForwardSlashes(t *testing.T) {
	testArtifact := filepath.ToSlash(filepath.Join(t.TempDir(), "release", "build", "rusticated-test", "hash", "out", "libtest-hash.rlib"))
	dirs := appendSlashDependencyDir(nil, testArtifact)
	if len(dirs) != 1 {
		t.Fatalf("expected 1 dependency dir, got %v", dirs)
	}
	if got := dirs[0]; got != filepath.ToSlash(filepath.Dir(filepath.FromSlash(testArtifact))) || filepath.Separator == '\\' && (len(got) > 0 && (got[len(got)-1] == '\\' || filepath.FromSlash(got) == got && len(got) > 2)) {
		t.Fatalf("expected forward-slash dependency dir, got %q", got)
	}
}
