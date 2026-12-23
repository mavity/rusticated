package update

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseAndScanMarkerAcrossBoundaries(t *testing.T) {
	sha := strings.Repeat("b", 64)
	marker := "<!--मोहब्बत:v=1.2.3;t=2026-12-22T17:00:00Z;p=" + sha + "-->"

	// Place marker straddling a 16 KiB read chunk boundary.
	prefix := bytes.Repeat([]byte{'X'}, 16*1024-10)
	payload := append(prefix, []byte(marker)...)
	payload = append(payload, bytes.Repeat([]byte{'Z'}, 4096)...)

	got, err := ScanMarker(bytes.NewReader(payload), MaxScanBytes)
	if err != nil {
		t.Fatalf("ScanMarker failed: %v", err)
	}
	if got.Version != "1.2.3" || got.BuildTime != "2026-12-22T17:00:00Z" || got.PoolSHA256 != sha {
		t.Fatalf("unexpected marker: %+v", got)
	}

	// Exceeding maxBytes returns ErrMarkerNotFound.
	if _, err := ScanMarker(bytes.NewReader(payload), 1024); err != ErrMarkerNotFound {
		t.Fatalf("expected ErrMarkerNotFound, got %v", err)
	}
}

func TestCheckRemoteFollowsRedirectAndAbortsEarly(t *testing.T) {
	sha := strings.Repeat("c", 64)
	marker := "<!--मोहब्बत:v=2.0.0;t=2026-12-22T18:00:00Z;p=" + sha + "-->"
	var bytesServed atomic.Int64

	mux := http.NewServeMux()
	mux.HandleFunc("/kabibi.html", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/kabibi", http.StatusFound)
	})
	mux.HandleFunc("/kabibi", func(w http.ResponseWriter, r *http.Request) {
		// Intentionally ignore Range header and return 200 OK with a huge stream.
		w.WriteHeader(http.StatusOK)
		head := append(bytes.Repeat([]byte{'A'}, 4096), []byte(marker)...)
		n, _ := w.Write(head)
		bytesServed.Add(int64(n))
		if fl, ok := w.(http.Flusher); ok {
			fl.Flush()
		}
		tail := bytes.Repeat([]byte{'B'}, 64*1024)
		for i := 0; i < 64; i++ {
			select {
			case <-r.Context().Done():
				return
			default:
			}
			n, err := w.Write(tail)
			bytesServed.Add(int64(n))
			if err != nil {
				return
			}
		}
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	got, err := CheckRemote(ctx, srv.Client(), srv.URL+"/kabibi.html")
	if err != nil {
		t.Fatalf("CheckRemote failed: %v", err)
	}
	if got.Version != "2.0.0" || got.PoolSHA256 != sha {
		t.Fatalf("unexpected marker: %+v", got)
	}
	if bytesServed.Load() >= 4*1024*1024 {
		t.Fatalf("CheckRemote did not abort early: served %d bytes", bytesServed.Load())
	}
}

func TestCompareVersions(t *testing.T) {
	cases := []struct {
		a, b string
		want int
	}{
		{"0.9.24", "0.9.25", -1},
		{"v0.9.25", "0.9.24", 1},
		{"0.9.24", "0.9.24", 0},
		{"1.0", "1.0.0", 0},
		{"1.0.1", "1.0.10", -1},
	}
	for _, tc := range cases {
		if got := CompareVersions(tc.a, tc.b); got != tc.want {
			t.Errorf("CompareVersions(%q, %q) = %d, want %d", tc.a, tc.b, got, tc.want)
		}
	}
}

func TestReplaceBinaryAndCleanup(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "kabibi.exe")
	tmp := filepath.Join(dir, "kabibi.tmp")
	if err := os.WriteFile(target, []byte("old"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tmp, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}

	if err := ReplaceBinary(target, tmp, true); err != nil {
		t.Fatalf("Windows ReplaceBinary failed: %v", err)
	}
	got, err := os.ReadFile(target)
	if err != nil || string(got) != "new" {
		t.Fatalf("target content = %q, err = %v", string(got), err)
	}
	if _, err := os.Stat(target + ".old"); err != nil {
		t.Fatalf("expected .old backup: %v", err)
	}
	CleanupOldBinary(target)
	if _, err := os.Stat(target + ".old"); !os.IsNotExist(err) {
		t.Fatalf("expected .old to be cleaned up, err = %v", err)
	}
}

func TestParkedStateRoundTripIgnoresUnknownFields(t *testing.T) {
	in := ParkedState{
		UpdatedFrom: "0.9.24",
		UpdatedTo:   "0.9.25",
		Cwd:         "/work",
		Env:         map[string]string{"FOO": "bar"},
		FileManager: ParkedFileManager{Visible: true, ActivePane: "right", LeftPath: "/a", RightPath: "/b"},
		History:     []string{"ls", "pwd"},
	}
	data, err := MarshalParkedState(in)
	if err != nil {
		t.Fatal(err)
	}
	// Inject an unknown future field.
	withExtra := bytes.Replace(data, []byte(`"schema_version":1`), []byte(`"schema_version":1,"future_field":true`), 1)
	out, err := UnmarshalParkedState(withExtra)
	if err != nil {
		t.Fatal(err)
	}
	if out.UpdatedFrom != "0.9.24" || out.Cwd != "/work" || out.Env["FOO"] != "bar" || !out.FileManager.Visible {
		t.Fatalf("unexpected decoded state: %+v", out)
	}
	_ = io.Discard
	_ = sha256.Sum256
	_ = hex.EncodeToString
}
