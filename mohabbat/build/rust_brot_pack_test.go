package build

import (
	"debug/macho"
	"os"
	"path/filepath"
	"testing"
)

func TestWrapFlatPicELF64ProducesValidRelocationFreeELFs(t *testing.T) {
	dummy := make([]byte, 64)
	for _, arch := range []string{"aarch64", "x86_64"} {
		elfBytes, err := wrapFlatPicELF64(dummy, arch)
		if err != nil {
			t.Fatalf("wrapFlatPicELF64(%s): %v", arch, err)
		}
		tmp := t.TempDir() + "/brot-" + arch
		if err := writeFileIfChanged(tmp, elfBytes, 0o755); err != nil {
			t.Fatalf("writeFileIfChanged(%s): %v", arch, err)
		}
		if err := validateBrotRunnerELF(tmp, "test-"+arch); err != nil {
			t.Fatalf("validateBrotRunnerELF(%s): %v", arch, err)
		}
	}
}

func TestPackRealRustBrotFlatPicArtifacts(t *testing.T) {
	for _, arch := range []string{"aarch64", "x86_64"} {
		flatPath := filepath.Join("..", "zig-out", "components", "brot-linux-"+arch+".bin")
		if _, err := os.Stat(flatPath); err != nil {
			t.Skipf("flat-PIC brot artifact not built: %s", flatPath)
		}
		outPath := filepath.Join(t.TempDir(), "brot-linux-"+arch)
		if err := packRustBrotLinux(flatPath, outPath, arch); err != nil {
			t.Fatalf("packRustBrotLinux(%s): %v", arch, err)
		}
	}
}

func validateMachO64Bytes(t *testing.T, path, arch string) {
	t.Helper()
	mf, err := macho.Open(path)
	if err != nil {
		t.Fatalf("macho.Open(%s): %v", path, err)
	}
	defer mf.Close()
	wantCPU := macho.CpuArm64
	if arch == "x86_64" {
		wantCPU = macho.CpuAmd64
	}
	if mf.Cpu != wantCPU {
		t.Fatalf("unexpected CPU for %s: got %v want %v", arch, mf.Cpu, wantCPU)
	}
	if mf.Type != macho.TypeExec {
		t.Fatalf("unexpected Mach-O type for %s: %v", arch, mf.Type)
	}
	libs, err := mf.ImportedLibraries()
	if err != nil {
		t.Fatalf("ImportedLibraries(%s): %v", arch, err)
	}
	if len(libs) != 1 || libs[0] != "/usr/lib/libSystem.B.dylib" {
		t.Fatalf("unexpected imported libs for %s: %v", arch, libs)
	}
	for _, want := range []string{"__PAGEZERO", "__TEXT", "__DATA", "__LINKEDIT"} {
		if mf.Segment(want) == nil {
			t.Fatalf("missing segment %s in %s", want, path)
		}
	}
}

func TestWrapFlatPicMachO64ProducesValidExecutables(t *testing.T) {
	dummy := make([]byte, 64)
	for _, arch := range []string{"aarch64", "x86_64"} {
		machoBytes, err := wrapFlatPicMachO64(dummy, arch)
		if err != nil {
			t.Fatalf("wrapFlatPicMachO64(%s): %v", arch, err)
		}
		tmp := filepath.Join(t.TempDir(), "brot-darwin-"+arch)
		if err := writeFileIfChanged(tmp, machoBytes, 0o755); err != nil {
			t.Fatalf("writeFileIfChanged(%s): %v", arch, err)
		}
		validateMachO64Bytes(t, tmp, arch)
	}
}

func TestPackRealRustBrotDarwinArtifacts(t *testing.T) {
	for _, arch := range []string{"aarch64", "x86_64"} {
		flatPath := filepath.Join("..", "zig-out", "components", "brot-darwin-"+arch+".bin")
		if _, err := os.Stat(flatPath); err != nil {
			t.Skipf("flat-PIC Darwin brot artifact not built: %s", flatPath)
		}
		outPath := filepath.Join(t.TempDir(), "brot-darwin-"+arch)
		if err := packRustBrotDarwin(flatPath, outPath, arch); err != nil {
			t.Fatalf("packRustBrotDarwin(%s): %v", arch, err)
		}
		validateMachO64Bytes(t, outPath, arch)
	}
}
