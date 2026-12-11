package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/klauspost/compress/zstd"
)

func TestParseMountParam(t *testing.T) {
	cases := []struct {
		param     string
		wantPath  string
		wantSrc   string
		wantKind  mountSourceKind
		wantError bool
	}{
		{`C:\Users\mihai\sdk.tar.gz`, "/opt/sdk", `C:\Users\mihai\sdk.tar.gz`, mountSourceLocalFile, false},
		{`D:/work/archive.zip`, "/opt/archive", `D:/work/archive.zip`, mountSourceLocalFile, false},
		{`https://github.com/org/my-repo.git`, "/opt/my-repo", `https://github.com/org/my-repo.git`, mountSourceURL, false},
		{`/src/app:https://github.com/org/my-repo`, "/src/app", `https://github.com/org/my-repo`, mountSourceURL, false},
		{`/data:C:\temp\bundle.tgz`, "/data", `C:\temp\bundle.tgz`, mountSourceLocalFile, false},
		{`golang`, "/opt/go", "golang", mountSourceToolchainGo, false},
		{`zig`, "/opt/zig", "zig", mountSourceToolchainZig, false},
		{`rust`, "/opt/rust", "rust", mountSourceToolchainRust, false},
		{`c`, "/", "c", mountSourceToolchainC, false},
		{`/custom/c:c`, "/custom/c", "c", mountSourceToolchainC, false},
		{`/../../escape:go`, "", "", 0, true},
		{`:go`, "", "", 0, true},
	}
	for _, tc := range cases {
		got, err := parseMountParam(tc.param)
		if tc.wantError {
			if err == nil {
				t.Fatalf("parseMountParam(%q) expected error, got %+v", tc.param, got)
			}
			continue
		}
		if err != nil {
			t.Fatalf("parseMountParam(%q) unexpected error: %v", tc.param, err)
		}
		if got.MountPath != tc.wantPath || got.Source != tc.wantSrc || got.Kind != tc.wantKind {
			t.Fatalf("parseMountParam(%q) = %+v, want path=%q src=%q kind=%v", tc.param, got, tc.wantPath, tc.wantSrc, tc.wantKind)
		}
	}
}

func TestMountTableOverlayAndKwemuLookup(t *testing.T) {
	mt := &MountTable{}
	mGo, err := mt.AddMount("/opt/go")
	if err != nil {
		t.Fatal(err)
	}
	elfHdr := make([]byte, 64)
	copy(elfHdr[0:4], []byte{0x7f, 'E', 'L', 'F'})
	elfHdr[4] = elfClass64
	elfHdr[5] = elfData2LSB
	binary.LittleEndian.PutUint16(elfHdr[18:20], elfMachineA64)
	insertMountFile(mGo, "bin/go", elfHdr, 0o755, 100)
	insertMountSymlink(mGo, "bin/go-link", "go", 0o777, 100)

	mC, err := mt.AddMount("/")
	if err != nil {
		t.Fatal(err)
	}
	insertMountFile(mC, "lib/libc.so", []byte("MUSL"), 0o755, 200)

	// Synthetic /opt dir
	if res := mt.Resolve("/opt", "/", true); !res.found || !res.syntheticDir {
		t.Fatalf("expected synthetic /opt dir, got %+v", res)
	}

	// Symlink resolution
	res := mt.Resolve("/opt/go/bin/go-link", "/", true)
	if !res.found || res.node == nil || res.node.kind != vfsNodeFile || len(res.node.data) != 64 {
		t.Fatalf("symlink resolution failed: %+v", res)
	}

	// Read-only checks
	if !mt.IsReadOnlyTarget("/opt/go/new", "/") {
		t.Fatalf("expected /opt/go/new to be read-only")
	}
	if !mt.IsReadOnlyTarget("/lib/libc.so", "/") {
		t.Fatalf("expected /lib/libc.so to be read-only")
	}
	if mt.IsReadOnlyTarget("/tmp/work", "/") {
		t.Fatalf("expected /tmp/work to remain writable under / overlay")
	}

	// memFileHandle sequential + ReadAt + Seek
	mf := &memFileHandle{data: []byte("abcdef")}
	buf := make([]byte, 3)
	if n, err := mf.ReadAt(buf, 2); err != nil || n != 3 || string(buf) != "cde" {
		t.Fatalf("ReadAt failed: n=%d err=%v buf=%q", n, err, buf)
	}
	if pos, err := mf.Seek(4, io.SeekStart); err != nil || pos != 4 {
		t.Fatalf("Seek failed: pos=%d err=%v", pos, err)
	}
	if n, err := mf.Read(buf); err != nil || n != 2 || string(buf[:n]) != "ef" {
		t.Fatalf("Read failed: n=%d err=%v buf=%q", n, err, buf[:n])
	}

	// kwemu executable dispatch from mount via PATH
	prog, _, isArm64 := resolveExecutableForKwemu("go", nil, "/", []string{"PATH=/opt/go/bin"}, "", mt)
	if !isArm64 || prog != "/opt/go/bin/go" {
		t.Fatalf("resolveExecutableForKwemu = (%q, %v), want (/opt/go/bin/go, true)", prog, isArm64)
	}
}

func TestUnpackZipTarGzAndTarZst(t *testing.T) {
	// 1. ZIP
	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	fh := &zip.FileHeader{Name: "sub/a.txt", Method: zip.Deflate}
	fh.SetMode(0o755)
	w, err := zw.CreateHeader(fh)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w.Write([]byte("zip-hello"))
	_ = zw.Close()

	mt := &MountTable{}
	mZip, _ := mt.AddMount("/opt/z")
	if err := unpackArchiveIntoMount(mZip, zipBuf.Bytes(), 0); err != nil {
		t.Fatalf("unpack zip: %v", err)
	}
	if res := mt.Resolve("/opt/z/sub/a.txt", "/", true); !res.found || string(res.node.data) != "zip-hello" || res.node.mode != 0o755 {
		t.Fatalf("zip file mismatch: %+v", res)
	}

	// 2. tar.gz
	var tarBuf bytes.Buffer
	tw := tar.NewWriter(&tarBuf)
	_ = tw.WriteHeader(&tar.Header{Name: "dir/b.txt", Mode: 0o644, Size: 6, Typeflag: tar.TypeReg})
	_, _ = tw.Write([]byte("gz-hi!"))
	_ = tw.Close()

	var gzBuf bytes.Buffer
	gw := gzip.NewWriter(&gzBuf)
	_, _ = gw.Write(tarBuf.Bytes())
	_ = gw.Close()

	mGz, _ := mt.AddMount("/opt/g")
	if err := unpackArchiveIntoMount(mGz, gzBuf.Bytes(), 0); err != nil {
		t.Fatalf("unpack tar.gz: %v", err)
	}
	if res := mt.Resolve("/opt/g/dir/b.txt", "/", true); !res.found || string(res.node.data) != "gz-hi!" {
		t.Fatalf("tar.gz file mismatch: %+v", res)
	}

	// 3. tar.zst
	var zstBuf bytes.Buffer
	zstw, err := zstd.NewWriter(&zstBuf)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = zstw.Write(tarBuf.Bytes())
	_ = zstw.Close()

	mZst, _ := mt.AddMount("/opt/zs")
	if err := unpackArchiveIntoMount(mZst, zstBuf.Bytes(), 0); err != nil {
		t.Fatalf("unpack tar.zst: %v", err)
	}
	if res := mt.Resolve("/opt/zs/dir/b.txt", "/", true); !res.found || string(res.node.data) != "gz-hi!" {
		t.Fatalf("tar.zst file mismatch: %+v", res)
	}
}

func compressZlibTest(raw []byte) []byte {
	var buf bytes.Buffer
	zw := zlib.NewWriter(&buf)
	_, _ = zw.Write(raw)
	_ = zw.Close()
	return buf.Bytes()
}

func TestMicroGitHTTPWithOfsDelta(t *testing.T) {
	blob1 := []byte("hello")
	blob1OID := computeGitOID(3, blob1)
	delta := []byte{5, 6, 0x80 | 0x10, 5, 1, '!'}
	blob2OID := computeGitOID(3, []byte("hello!"))

	var tree bytes.Buffer
	tree.WriteString("100644 a.txt\x00")
	tree.Write(blob1OID[:])
	tree.WriteString("100755 b.sh\x00")
	tree.Write(blob2OID[:])
	treeOID := computeGitOID(2, tree.Bytes())

	commit := []byte(fmt.Sprintf("tree %s\n\ninit\n", hex.EncodeToString(treeOID[:])))
	commitOID := computeGitOID(1, commit)
	commitHex := hex.EncodeToString(commitOID[:])

	var pack bytes.Buffer
	pack.WriteString("PACK")
	pack.Write([]byte{0, 0, 0, 2, 0, 0, 0, 4})

	blob1Off := pack.Len()
	pack.WriteByte((3 << 4) | byte(len(blob1)))
	pack.Write(compressZlibTest(blob1))

	ofsOff := pack.Len()
	pack.WriteByte((6 << 4) | byte(len(delta)))
	pack.WriteByte(byte(ofsOff - blob1Off))
	pack.Write(compressZlibTest(delta))

	pack.WriteByte((2 << 4) | 0x80 | byte(tree.Len()&0x0f))
	pack.WriteByte(byte(tree.Len() >> 4))
	pack.Write(compressZlibTest(tree.Bytes()))

	pack.WriteByte((1 << 4) | 0x80 | byte(len(commit)&0x0f))
	pack.WriteByte(byte(len(commit) >> 4))
	pack.Write(compressZlibTest(commit))

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repo/info/refs":
			w.Header().Set("Content-Type", "application/x-git-upload-pack-advertisement")
			var adv bytes.Buffer
			appendGitPktLine(&adv, "# service=git-upload-pack\n")
			adv.WriteString("0000")
			appendGitPktLine(&adv, commitHex+" HEAD\x00side-band-64k ofs-delta\n")
			adv.WriteString("0000")
			_, _ = w.Write(adv.Bytes())
		case "/repo/git-upload-pack":
			var resp bytes.Buffer
			appendGitPktLine(&resp, "NAK\n")
			appendGitPktLine(&resp, "\x01"+pack.String())
			resp.WriteString("0000")
			_, _ = w.Write(resp.Bytes())
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	mt := &MountTable{}
	m, _ := mt.AddMount("/opt/repo")
	isGit, err := tryMountGitHTTP(srv.Client(), srv.URL+"/repo", m)
	if err != nil || !isGit {
		t.Fatalf("tryMountGitHTTP failed: isGit=%v err=%v", isGit, err)
	}
	if res := mt.Resolve("/opt/repo/a.txt", "/", true); !res.found || string(res.node.data) != "hello" {
		t.Fatalf("a.txt mismatch: %+v", res)
	}
	if res := mt.Resolve("/opt/repo/b.sh", "/", true); !res.found || string(res.node.data) != "hello!" || res.node.mode != 0o755 {
		t.Fatalf("b.sh mismatch: %+v", res)
	}
}
