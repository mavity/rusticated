package mount

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"testing"
)

func TestToolchainIndexParsers(t *testing.T) {
	zigJSON := []byte(`{
		"master": {"aarch64-linux": {"tarball": "https://example.com/zig-master.tar.xz", "shasum": "aaa"}},
		"0.17.1": {"aarch64-linux": {"tarball": "https://ziglang.org/download/0.17.1/zig-aarch64-linux-0.17.1.tar.xz", "shasum": "ABC123"}}
	}`)
	z, err := ParseZigIndexJSON(zigJSON)
	if err != nil || z.Filename != "zig-aarch64-linux-0.17.1.tar.xz" || z.SHA256 != "abc123" || z.Strip != 1 {
		t.Fatalf("ParseZigIndexJSON = (%+v, %v)", z, err)
	}

	goJSON := []byte(`[
		{"stable": false, "files": [{"filename": "go1.99.linux-arm64.tar.gz", "os": "linux", "arch": "arm64", "kind": "archive", "sha256": "000"}]},
		{"stable": true, "files": [{"filename": "go1.27.5.linux-arm64.tar.gz", "os": "linux", "arch": "arm64", "kind": "archive", "sha256": "DEF456"}]}
	]`)
	g, err := ParseGoDLJSON(goJSON)
	if err != nil || g.Filename != "go1.27.5.linux-arm64.tar.gz" || g.SHA256 != "def456" || g.Strip != 1 {
		t.Fatalf("ParseGoDLJSON = (%+v, %v)", g, err)
	}

	rustTOML := []byte(`
[pkg.rustc.target.aarch64-unknown-linux-musl]
xz_url = "https://static.rust-lang.org/dist/rustc.tar.xz"
xz_hash = "111"
[pkg.rust-std.target.aarch64-unknown-linux-musl]
xz_url = "https://static.rust-lang.org/dist/rust-std.tar.xz"
xz_hash = "222"
[pkg.cargo.target.aarch64-unknown-linux-musl]
xz_url = "https://static.rust-lang.org/dist/cargo.tar.xz"
xz_hash = "333"
`)
	rs, err := ParseRustChannelTOML(rustTOML)
	if err != nil || len(rs) != 3 || rs[0].Strip != 2 {
		t.Fatalf("ParseRustChannelTOML = (%+v, %v)", rs, err)
	}

	idxText := "P:python3\nV:3.14.0-r0\nD:musl>=1.2\n\nP:musl\nV:1.2.6-r0\np:so:libc.musl-aarch64.so.1=1\n\n"
	var tarBuf bytes.Buffer
	tw := tar.NewWriter(&tarBuf)
	_ = tw.WriteHeader(&tar.Header{Name: "APKINDEX", Size: int64(len(idxText)), Mode: 0o644, Typeflag: tar.TypeReg})
	_, _ = tw.Write([]byte(idxText))
	_ = tw.Close()
	var gzBuf bytes.Buffer
	gw := gzip.NewWriter(&gzBuf)
	_, _ = gw.Write(tarBuf.Bytes())
	_ = gw.Close()

	apks, err := ParseAlpineAPKIndex(gzBuf.Bytes(), "https://apk.test/main/aarch64", []string{"python3"})
	if err != nil || len(apks) != 2 {
		t.Fatalf("ParseAlpineAPKIndex = (%+v, %v)", apks, err)
	}
}
