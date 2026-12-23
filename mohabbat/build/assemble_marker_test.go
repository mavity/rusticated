package build

import (
	"bytes"
	"strings"
	"testing"
)

func TestFormatMohabbatHeaderMarker(t *testing.T) {
	sha := strings.Repeat("a", 64)
	marker := formatMohabbatHeaderMarker("0.9.24", "2026-12-22T17:00:00Z", sha)
	got := string(marker)
	want := "<!--मोहब्बत:v=0.9.24;t=2026-12-22T17:00:00Z;p=" + sha + "-->"
	if got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	if bytes.IndexByte(marker, 0) != -1 {
		t.Fatalf("marker contains NUL byte: %q", got)
	}
	if bytes.IndexByte(marker, '\r') != -1 {
		t.Fatalf("marker contains CR byte: %q", got)
	}
	if hasRawtextEndTag(marker, "noembed") {
		t.Fatalf("marker contains forbidden </noembed> closing sequence: %q", got)
	}

	// Sanitizer strips delimiter/control bytes from values.
	san := string(formatMohabbatHeaderMarker("0.9;<bad>\r\n", "", ""))
	if san != "<!--मोहब्बत:v=0.9bad-->" {
		t.Fatalf("unexpected sanitized marker: %q", san)
	}
}
