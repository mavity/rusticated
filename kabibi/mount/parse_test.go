package mount

import (
	"reflect"
	"strings"
	"testing"
)

func TestParseMountParamAndSplitMountArgs(t *testing.T) {
	tests := []struct {
		in        string
		mountPath string
		source    string
		kind      SourceKind
	}{
		{`C:\Users\mihai\sdk.tar.gz`, "/opt/sdk", `C:\Users\mihai\sdk.tar.gz`, SourceLocalFile},
		{"D:/work/archive.zip", "/opt/archive", "D:/work/archive.zip", SourceLocalFile},
		{"https://github.com/org/my-repo.git", "/opt/my-repo", "https://github.com/org/my-repo.git", SourceURL},
		{"/src/app:https://github.com/org/my-repo", "/src/app", "https://github.com/org/my-repo", SourceURL},
		{`/data:C:\temp\bundle.tgz`, "/data", `C:\temp\bundle.tgz`, SourceLocalFile},
		{"golang", "/opt/go", "golang", SourceToolchainGo},
		{"/custom/c:c", "/custom/c", "c", SourceToolchainC},
	}
	for _, tc := range tests {
		got, err := ParseMountParam(tc.in)
		if err != nil {
			t.Fatalf("ParseMountParam(%q) error = %v", tc.in, err)
		}
		if got.MountPath != tc.mountPath || got.Source != tc.source || got.Kind != tc.kind {
			t.Fatalf("ParseMountParam(%q) = %+v, want (%q, %q, %v)", tc.in, got, tc.mountPath, tc.source, tc.kind)
		}
	}

	if _, err := ParseMountParam("/../../escape:go"); err == nil {
		t.Fatal("expected error for escaping mount path")
	}

	specs, filtered, err := SplitMountArgs([]string{"kabibi.exe", "--mount", "go", "-c", "--mount=/work:https://example.com/a.zip", "ls /opt"})
	if err != nil {
		t.Fatalf("SplitMountArgs error = %v", err)
	}
	if !reflect.DeepEqual(specs, []string{"go", "/work:https://example.com/a.zip"}) {
		t.Fatalf("specs = %v", specs)
	}
	if !reflect.DeepEqual(filtered, []string{"kabibi.exe", "-c", "ls /opt"}) {
		t.Fatalf("filtered = %v", filtered)
	}
}

func TestMergeMountEnv(t *testing.T) {
	specs := []MountSpec{
		{MountPath: "/opt/zig", Source: "zig", Kind: SourceToolchainZig},
		{MountPath: "/opt/go", Source: "go", Kind: SourceToolchainGo},
		{MountPath: "/opt/rust", Source: "rust", Kind: SourceToolchainRust},
	}
	got := MergeMountEnv(map[string]string{"PATH": `C:\Windows\System32`}, specs, ';')
	parts := strings.Split(got["PATH"], ";")
	if len(parts) < 4 || parts[0] != "/opt/zig" || parts[1] != "/opt/go/bin" || parts[2] != "/opt/rust/bin" || parts[3] != `C:\Windows\System32` {
		t.Fatalf("PATH = %q", got["PATH"])
	}
	if got["GOROOT"] != "/opt/go" {
		t.Fatalf("GOROOT = %q, want /opt/go", got["GOROOT"])
	}
	if got["ZIG_GLOBAL_CACHE_DIR"] != "/tmp/zig-cache" {
		t.Fatalf("ZIG_GLOBAL_CACHE_DIR = %q", got["ZIG_GLOBAL_CACHE_DIR"])
	}
	if got["CARGO_HOME"] != "/home/user/.cargo" {
		t.Fatalf("CARGO_HOME = %q", got["CARGO_HOME"])
	}
	if !strings.Contains(got["LD_LIBRARY_PATH"], "/opt/rust/lib") {
		t.Fatalf("LD_LIBRARY_PATH = %q", got["LD_LIBRARY_PATH"])
	}
}
