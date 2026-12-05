package mohabbat

import "testing"

func TestSelectWindowsGNUToolchain(t *testing.T) {
	list := `stable-x86_64-pc-windows-msvc (default)
nightly-x86_64-pc-windows-gnu
nightly-x86_64-pc-windows-msvc (active)
`
	if got := selectWindowsGNUToolchain("x86_64-pc-windows-msvc", false, list); got != "nightly-x86_64-pc-windows-gnu" {
		t.Fatalf("expected nightly-x86_64-pc-windows-gnu, got %q", got)
	}
	if got := selectWindowsGNUToolchain("x86_64-pc-windows-msvc", true, list); got != "" {
		t.Fatalf("expected empty toolchain when link.exe exists, got %q", got)
	}
	if got := selectWindowsGNUToolchain("x86_64-pc-windows-gnu", false, list); got != "" {
		t.Fatalf("expected empty toolchain for non-msvc host, got %q", got)
	}
}
