package update

import (
	"bytes"
	"errors"
	"io"
	"strconv"
	"strings"
)

const (
	// MarkerPrefix is the UTF-8 Devanagari prefix emitted right after the PE host bytes.
	MarkerPrefix = "<!--मोहब्बत:"
	// MarkerSuffix terminates the metadata marker.
	MarkerSuffix = "-->"
	// MaxScanBytes bounds how many leading bytes CheckRemote reads before aborting.
	// The AnyCPU Windows CLR host (with embedded ZstdSharp) is ~785 KiB, so 2 MiB
	// provides headroom while still aborting well before downloading the full vegetable.
	MaxScanBytes = 2 * 1024 * 1024
)

var (
	// ErrMarkerNotFound is returned when no valid metadata marker appears within MaxScanBytes.
	ErrMarkerNotFound = errors.New("mohabbat metadata marker not found")
	markerPrefixBytes = []byte(MarkerPrefix)
	markerSuffixBytes = []byte(MarkerSuffix)
)

// HeaderMarker represents the version and pool digest metadata embedded near the top of a vegetable.
type HeaderMarker struct {
	Version    string
	BuildTime  string
	PoolSHA256 string
}

// ParseMarker extracts the first HeaderMarker found in data.
func ParseMarker(data []byte) (HeaderMarker, bool) {
	start := bytes.Index(data, markerPrefixBytes)
	if start < 0 {
		return HeaderMarker{}, false
	}
	rest := data[start+len(markerPrefixBytes):]
	end := bytes.Index(rest, markerSuffixBytes)
	if end < 0 {
		return HeaderMarker{}, false
	}
	return parseMarkerBody(string(rest[:end])), true
}

func parseMarkerBody(body string) HeaderMarker {
	var m HeaderMarker
	for _, part := range strings.Split(body, ";") {
		k, v, ok := strings.Cut(part, "=")
		if !ok {
			continue
		}
		switch strings.TrimSpace(k) {
		case "v":
			m.Version = strings.TrimSpace(v)
		case "t":
			m.BuildTime = strings.TrimSpace(v)
		case "p":
			m.PoolSHA256 = strings.ToLower(strings.TrimSpace(v))
		}
	}
	return m
}

// ScanMarker streams from r up to maxBytes and returns as soon as the marker is found.
// It handles markers split across read boundaries without buffering the entire stream.
func ScanMarker(r io.Reader, maxBytes int64) (HeaderMarker, error) {
	if maxBytes <= 0 {
		maxBytes = MaxScanBytes
	}
	const chunkSize = 16 * 1024
	const keepTail = 512

	chunk := make([]byte, chunkSize)
	var window []byte
	var total int64

	for total < maxBytes {
		toRead := int64(len(chunk))
		if rem := maxBytes - total; rem < toRead {
			toRead = rem
		}
		n, err := r.Read(chunk[:toRead])
		if n > 0 {
			total += int64(n)
			window = append(window, chunk[:n]...)
			if m, ok := ParseMarker(window); ok {
				return m, nil
			}
			if len(window) > keepTail {
				// Keep enough trailing bytes so a marker split across reads is still matched.
				copy(window, window[len(window)-keepTail:])
				window = window[:keepTail]
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return HeaderMarker{}, err
		}
	}
	return HeaderMarker{}, ErrMarkerNotFound
}

// CompareVersions compares two semantic-like version strings (optional leading 'v').
// Returns -1 if a < b, 0 if a == b, 1 if a > b.
func CompareVersions(a, b string) int {
	pa := parseVersionParts(a)
	pb := parseVersionParts(b)
	n := len(pa)
	if len(pb) > n {
		n = len(pb)
	}
	for i := 0; i < n; i++ {
		var va, vb int
		if i < len(pa) {
			va = pa[i]
		}
		if i < len(pb) {
			vb = pb[i]
		}
		if va < vb {
			return -1
		}
		if va > vb {
			return 1
		}
	}
	return 0
}

func parseVersionParts(v string) []int {
	s := strings.TrimSpace(v)
	s = strings.TrimPrefix(s, "v")
	s = strings.TrimPrefix(s, "V")
	if idx := strings.IndexAny(s, "-+"); idx >= 0 {
		s = s[:idx]
	}
	if s == "" {
		return nil
	}
	segs := strings.Split(s, ".")
	out := make([]int, 0, len(segs))
	for _, seg := range segs {
		num, err := strconv.Atoi(seg)
		if err != nil {
			break
		}
		out = append(out, num)
	}
	return out
}
