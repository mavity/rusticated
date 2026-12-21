package mount

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"testing"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

func buildTestZip(t *testing.T, name, content string, mode uint32) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	hdr := &zip.FileHeader{Name: name, Method: zip.Deflate, CreatorVersion: (3 << 8) | 20}
	hdr.ExternalAttrs = mode << 16
	w, err := zw.CreateHeader(hdr)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write([]byte(content)); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func buildTestTar(t *testing.T, name, content string, mode int64) []byte {
	t.Helper()
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	if err := tw.WriteHeader(&tar.Header{
		Name:     name,
		Mode:     mode,
		Size:     int64(len(content)),
		Typeflag: tar.TypeReg,
		Format:   tar.FormatUSTAR,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write([]byte(content)); err != nil {
		t.Fatal(err)
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestUnpackArchiveFormats(t *testing.T) {
	tarData := buildTestTar(t, "top/hello.txt", "tar-ok", 0o755)

	// ZIP
	fs := NewMemFS()
	if err := UnpackArchiveIntoMount(fs, buildTestZip(t, "top/a.txt", "zip-ok", 0o100755), 1); err != nil {
		t.Fatalf("zip unpack: %v", err)
	}
	if n, errno := fs.Resolve("a.txt", true); errno != 0 || string(n.Data) != "zip-ok" || n.Mode != 0o755 {
		t.Fatalf("zip node = (%+v, %d)", n, errno)
	}

	// raw tar
	fs = NewMemFS()
	if err := UnpackArchiveIntoMount(fs, tarData, 1); err != nil {
		t.Fatalf("tar unpack: %v", err)
	}
	if n, errno := fs.Resolve("hello.txt", true); errno != 0 || string(n.Data) != "tar-ok" || n.Mode != 0o755 {
		t.Fatalf("tar node = (%+v, %d)", n, errno)
	}

	// tar.gz
	var gzBuf bytes.Buffer
	gw := gzip.NewWriter(&gzBuf)
	_, _ = gw.Write(tarData)
	_ = gw.Close()
	fs = NewMemFS()
	if err := UnpackArchiveIntoMount(fs, gzBuf.Bytes(), 0); err != nil {
		t.Fatalf("gzip unpack: %v", err)
	}
	if n, errno := fs.Resolve("top/hello.txt", true); errno != 0 || string(n.Data) != "tar-ok" {
		t.Fatalf("gzip node = (%+v, %d)", n, errno)
	}

	// tar.xz
	var xzBuf bytes.Buffer
	xw, err := xz.NewWriter(&xzBuf)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = xw.Write(tarData)
	if err := xw.Close(); err != nil {
		t.Fatal(err)
	}
	fs = NewMemFS()
	if err := UnpackArchiveIntoMount(fs, xzBuf.Bytes(), 0); err != nil {
		t.Fatalf("xz unpack: %v", err)
	}
	if n, errno := fs.Resolve("top/hello.txt", true); errno != 0 || string(n.Data) != "tar-ok" {
		t.Fatalf("xz node = (%+v, %d)", n, errno)
	}

	// tar.zst
	var zstBuf bytes.Buffer
	zw, err := zstd.NewWriter(&zstBuf)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = zw.Write(tarData)
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	fs = NewMemFS()
	if err := UnpackArchiveIntoMount(fs, zstBuf.Bytes(), 0); err != nil {
		t.Fatalf("zstd unpack: %v", err)
	}
	if n, errno := fs.Resolve("top/hello.txt", true); errno != 0 || string(n.Data) != "tar-ok" {
		t.Fatalf("zstd node = (%+v, %d)", n, errno)
	}
}
