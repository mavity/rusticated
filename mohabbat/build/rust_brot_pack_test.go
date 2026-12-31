package build

import (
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
