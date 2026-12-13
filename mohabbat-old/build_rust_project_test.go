package mohabbat

import (
	"encoding/json"
	"testing"
)

func TestTransformBrotTargetSpecWindowsNoCRT(t *testing.T) {
	base := []byte(`{
		"arch": "x86_64",
		"crt-objects-fallback": "mingw",
		"late-link-args": {"gnu": ["-lmingw32", "-lmsvcrt"]},
		"pre-link-objects-fallback": {"dynamic-pic-exe": ["crt2.o"]},
		"post-link-objects-fallback": {"dynamic-pic-exe": ["crtend.o"]},
		"no-default-libraries": false,
		"os": "windows"
	}`)

	out, name, err := transformBrotTargetSpec(base, "x86_64-pc-windows-gnullvm", "windows", "amd64")
	if err != nil {
		t.Fatalf("transformBrotTargetSpec failed: %v", err)
	}
	if name != "x86_64-brot-windows-gnullvm" {
		t.Fatalf("unexpected target name: %q", name)
	}

	var spec map[string]interface{}
	if err := json.Unmarshal(out, &spec); err != nil {
		t.Fatalf("unmarshal output: %v", err)
	}
	if spec["no-default-libraries"] != true {
		t.Fatalf("expected no-default-libraries=true, got %v", spec["no-default-libraries"])
	}
	if spec["crt-objects-fallback"] != "false" {
		t.Fatalf("expected crt-objects-fallback=false, got %v", spec["crt-objects-fallback"])
	}
	if _, exists := spec["pre-link-objects-fallback"]; exists {
		t.Fatalf("expected pre-link-objects-fallback to be removed")
	}
	if _, exists := spec["post-link-objects-fallback"]; exists {
		t.Fatalf("expected post-link-objects-fallback to be removed")
	}
	late, ok := spec["late-link-args"].(map[string]interface{})
	if !ok || len(late) != 0 {
		t.Fatalf("expected empty late-link-args, got %v", spec["late-link-args"])
	}
}

func TestTransformBrotTargetSpecLinuxNoCRT(t *testing.T) {
	base := []byte(`{
		"arch": "x86_64",
		"crt-objects-fallback": "musl",
		"pre-link-objects-fallback": {"static-pic-exe": ["rcrt1.o", "crti.o"]},
		"post-link-objects-fallback": {"static-pic-exe": ["crtendS.o", "crtn.o"]},
		"os": "linux"
	}`)

	out, name, err := transformBrotTargetSpec(base, "x86_64-unknown-linux-musl", "linux", "amd64")
	if err != nil {
		t.Fatalf("transformBrotTargetSpec failed: %v", err)
	}
	if name != "x86_64-brot-linux-musl" {
		t.Fatalf("unexpected target name: %q", name)
	}

	var spec map[string]interface{}
	if err := json.Unmarshal(out, &spec); err != nil {
		t.Fatalf("unmarshal output: %v", err)
	}
	if spec["no-default-libraries"] != true {
		t.Fatalf("expected no-default-libraries=true, got %v", spec["no-default-libraries"])
	}
	if spec["crt-objects-fallback"] != "false" {
		t.Fatalf("expected crt-objects-fallback=false, got %v", spec["crt-objects-fallback"])
	}
	pre, ok := spec["pre-link-args"].(map[string]interface{})
	if !ok {
		t.Fatalf("expected pre-link-args map")
	}
	lldArgs, ok := pre["gnu-lld"].([]interface{})
	if !ok || len(lldArgs) == 0 || lldArgs[0] != "-nostdlib" {
		t.Fatalf("expected -nostdlib in gnu-lld pre-link-args, got %v", pre["gnu-lld"])
	}
}
