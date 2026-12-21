package mount

import (
	"bytes"
	"compress/zlib"
	"crypto/sha1"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func zlibCompress(b []byte) []byte {
	var buf bytes.Buffer
	zw := zlib.NewWriter(&buf)
	_, _ = zw.Write(b)
	_ = zw.Close()
	return buf.Bytes()
}

func TestTryMountGitHTTPDecodesPackV2WithOfsDelta(t *testing.T) {
	shaObj := func(typ string, data []byte) [20]byte {
		h := sha1.New()
		h.Write([]byte(typ + " "))
		h.Write([]byte(itoa(len(data))))
		h.Write([]byte{0})
		h.Write(data)
		var out [20]byte
		h.Sum(out[:0])
		return out
	}

	blob1 := []byte("hello")
	blob1OID := shaObj("blob", blob1)
	// OFS_DELTA turning "hello" into "hello!"
	delta := []byte{5, 6, 0x80 | 0x10, 5, 1, '!'}
	blob2OID := shaObj("blob", []byte("hello!"))

	var tree bytes.Buffer
	tree.WriteString("100644 a.txt\x00")
	tree.Write(blob1OID[:])
	tree.WriteString("100755 b.sh\x00")
	tree.Write(blob2OID[:])
	treeOID := shaObj("tree", tree.Bytes())

	commit := []byte("tree " + hex.EncodeToString(treeOID[:]) + "\n\ninit\n")
	commitOID := shaObj("commit", commit)
	commitHex := hex.EncodeToString(commitOID[:])

	var pack bytes.Buffer
	pack.WriteString("PACK")
	pack.Write([]byte{0, 0, 0, 2, 0, 0, 0, 4})

	blob1Off := pack.Len()
	zBlob1 := zlibCompress(blob1)
	pack.WriteByte(byte((3 << 4) | len(blob1)))
	pack.Write(zBlob1)

	ofsOff := pack.Len()
	zDelta := zlibCompress(delta)
	pack.WriteByte(byte((6 << 4) | len(delta)))
	pack.WriteByte(byte(ofsOff - blob1Off))
	pack.Write(zDelta)

	treeData := tree.Bytes()
	pack.WriteByte(byte((2 << 4) | 0x80 | (len(treeData) & 0x0f)))
	pack.WriteByte(byte(len(treeData) >> 4))
	pack.Write(zlibCompress(treeData))

	pack.WriteByte(byte((1 << 4) | 0x80 | (len(commit) & 0x0f)))
	pack.WriteByte(byte(len(commit) >> 4))
	pack.Write(zlibCompress(commit))

	// Trailer SHA-1 (20 bytes)
	sum := sha1.Sum(pack.Bytes())
	pack.Write(sum[:])

	var adv bytes.Buffer
	adv.Write(pktLine("# service=git-upload-pack\n"))
	adv.WriteString("0000")
	adv.Write(pktLine(commitHex + " HEAD\x00side-band-64k ofs-delta\n"))
	adv.WriteString("0000")

	var packResp bytes.Buffer
	packResp.Write(pktLine("NAK\n"))
	sideband := append([]byte{1}, pack.Bytes()...)
	packResp.Write(pktLine(string(sideband)))
	packResp.WriteString("0000")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.Contains(r.URL.Path, "/info/refs"):
			w.Header().Set("Content-Type", "application/x-git-upload-pack-advertisement")
			_, _ = w.Write(adv.Bytes())
		case strings.HasSuffix(r.URL.Path, "/git-upload-pack"):
			w.Header().Set("Content-Type", "application/x-git-upload-pack-result")
			_, _ = w.Write(packResp.Bytes())
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	fs := NewMemFS()
	isGit, err := TryMountGitHTTP(srv.URL+"/repo", fs, srv.Client())
	if err != nil || !isGit {
		t.Fatalf("TryMountGitHTTP = (%v, %v)", isGit, err)
	}
	if n, errno := fs.Resolve("a.txt", true); errno != 0 || string(n.Data) != "hello" {
		t.Fatalf("a.txt = (%+v, %d)", n, errno)
	}
	if n, errno := fs.Resolve("b.sh", true); errno != 0 || string(n.Data) != "hello!" || n.Mode != 0o755 {
		t.Fatalf("b.sh = (%+v, %d)", n, errno)
	}
}

func itoa(v int) string {
	if v == 0 {
		return "0"
	}
	var buf [20]byte
	i := len(buf)
	for v > 0 {
		i--
		buf[i] = byte('0' + v%10)
		v /= 10
	}
	return string(buf[i:])
}
