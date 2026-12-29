package update

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/klauspost/compress/zstd"
	"github.com/mavity/rusticated/platform"
)

const maxPoolBytes = 128 * 1024 * 1024

var base122hForbidden = [3]byte{0x00, 0x0D, 0x3C}

// DecodeBase122h decodes a Base122h-encoded MHBTPOOL payload (matching mohabbat/build/assemble.go).
func DecodeBase122h(data []byte) ([]byte, error) {
	if len(data) == 0 {
		return nil, nil
	}
	out := make([]byte, 0, len(data))
	var acc uint32
	bits := 0

	push7 := func(v byte) {
		acc = (acc << 7) | uint32(v)
		bits += 7
		if bits >= 8 {
			bits -= 8
			out = append(out, byte(acc>>bits))
			acc &= (uint32(1) << bits) - 1
		}
	}

	i := 0
	for i < len(data) {
		b0 := data[i]
		if b0 < 0x80 {
			i++
			push7(b0)
			continue
		}
		if i+1 >= len(data) {
			return nil, fmt.Errorf("truncated UTF-8 in Base122h at %d", i)
		}
		b1 := data[i+1]
		if (b0&0xE0) != 0xC0 || (b1&0xC0) != 0x80 {
			return nil, fmt.Errorf("invalid UTF-8 in Base122h at %d", i)
		}
		cp := (int(b0&0x1F) << 6) | int(b1&0x3F)
		if cp < 0x100 || cp >= 0x300 {
			return nil, fmt.Errorf("invalid Base122h code point U+%04X at %d", cp, i)
		}
		i += 2
		val := cp - 0x100
		k := val >> 7
		lo := byte(val & 0x7F)
		if k < 3 {
			push7(base122hForbidden[k])
			push7(lo)
		} else {
			if i != len(data) {
				return nil, fmt.Errorf("trailing data after Base122h EOF sentinel at %d", i)
			}
			push7(lo)
		}
	}
	return out, nil
}

// ParsePoolTOC parses a decompressed MHBTPOOL v1 image into a name->bytes map.
func ParsePoolTOC(pool []byte) (map[string][]byte, error) {
	if len(pool) < 16 || string(pool[0:8]) != "MHBTPOOL" {
		return nil, errors.New("invalid MHBTPOOL magic")
	}
	version := binary.LittleEndian.Uint32(pool[8:12])
	count := binary.LittleEndian.Uint32(pool[12:16])
	if version != 1 || 16+int64(count)*40 > int64(len(pool)) {
		return nil, errors.New("invalid MHBTPOOL header")
	}
	entries := make(map[string][]byte, count)
	for i := uint32(0); i < count; i++ {
		tocOff := 16 + int(i)*40
		nameBytes := pool[tocOff : tocOff+32]
		if nul := indexByte(nameBytes, 0); nul >= 0 {
			nameBytes = nameBytes[:nul]
		}
		off := uint64(binary.LittleEndian.Uint32(pool[tocOff+32 : tocOff+36]))
		length := uint64(binary.LittleEndian.Uint32(pool[tocOff+36 : tocOff+40]))
		if length == 0 || off+length > uint64(len(pool)) {
			return nil, fmt.Errorf("invalid MHBTPOOL entry bounds for %q", string(nameBytes))
		}
		entries[string(nameBytes)] = pool[off : off+length]
	}
	return entries, nil
}

func indexByte(b []byte, c byte) int {
	for i, x := range b {
		if x == c {
			return i
		}
	}
	return -1
}

// VerifyVegetableFile validates the PE header, Devanagari metadata marker,
// MHBTTAIL trailer, Base122h + Zstd MHBTPOOL, and optional pool_sha256 digest.
// It returns the parsed marker and the unpacked pool entries.
func VerifyVegetableFile(path, expectedPoolSHA256 string) (HeaderMarker, map[string][]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return HeaderMarker{}, nil, err
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		return HeaderMarker{}, nil, err
	}
	if st.Size() < 128 {
		return HeaderMarker{}, nil, errors.New("vegetable file is too small")
	}

	// 1. Validate MZ + PE signature.
	var dos [64]byte
	if _, err := io.ReadFull(f, dos[:]); err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("read DOS header: %w", err)
	}
	if dos[0] != 'M' || dos[1] != 'Z' {
		return HeaderMarker{}, nil, errors.New("missing MZ header")
	}
	peOff := int64(binary.LittleEndian.Uint32(dos[0x3c:0x40]))
	if peOff < 64 || peOff > st.Size()-4 {
		return HeaderMarker{}, nil, fmt.Errorf("invalid PE offset %d", peOff)
	}
	var peSig [4]byte
	if _, err := f.ReadAt(peSig[:], peOff); err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("read PE signature: %w", err)
	}
	if string(peSig[:]) != "PE\x00\x00" {
		return HeaderMarker{}, nil, errors.New("missing PE signature")
	}

	// 2. Scan for top-of-stream metadata marker (optional if verifying an older build).
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return HeaderMarker{}, nil, err
	}
	marker, markerErr := ScanMarker(f, MaxScanBytes)
	if markerErr != nil && !errors.Is(markerErr, ErrMarkerNotFound) {
		return HeaderMarker{}, nil, markerErr
	}

	// 3. Read 24-byte MHBTTAIL at EOF.
	var tail [24]byte
	if _, err := f.ReadAt(tail[:], st.Size()-24); err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("read MHBTTAIL: %w", err)
	}
	if string(tail[16:24]) != "MHBTTAIL" {
		return HeaderMarker{}, nil, errors.New("missing MHBTTAIL trailer")
	}
	poolOff := int64(binary.LittleEndian.Uint64(tail[0:8]))
	poolLen := int64(binary.LittleEndian.Uint64(tail[8:16]))
	if poolOff <= 0 || poolLen <= 0 || poolLen > maxPoolBytes || poolOff+poolLen > st.Size()-24 {
		return HeaderMarker{}, nil, errors.New("invalid pool bounds in MHBTTAIL")
	}

	encoded := make([]byte, poolLen)
	if _, err := f.ReadAt(encoded, poolOff); err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("read compressed pool: %w", err)
	}
	compressed, err := DecodeBase122h(encoded)
	if err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("base122h decode: %w", err)
	}

	// 4. Verify pool_sha256 against marker or caller expectation.
	sum := sha256.Sum256(compressed)
	actualSHA := hex.EncodeToString(sum[:])
	wantSHA := strings.ToLower(strings.TrimSpace(expectedPoolSHA256))
	if wantSHA == "" {
		wantSHA = marker.PoolSHA256
	}
	if wantSHA != "" && actualSHA != wantSHA {
		return HeaderMarker{}, nil, fmt.Errorf("pool_sha256 mismatch: got %s, want %s", actualSHA, wantSHA)
	}

	dec, err := zstd.NewReader(nil)
	if err != nil {
		return HeaderMarker{}, nil, err
	}
	defer dec.Close()
	rawPool, err := dec.DecodeAll(compressed, nil)
	if err != nil {
		return HeaderMarker{}, nil, fmt.Errorf("zstd decompress pool: %w", err)
	}

	entries, err := ParsePoolTOC(rawPool)
	if err != nil {
		return HeaderMarker{}, nil, err
	}
	if err := checkRequiredEntries(entries); err != nil {
		return HeaderMarker{}, nil, err
	}
	return marker, entries, nil
}

func checkRequiredEntries(entries map[string][]byte) error {
	platName, rtName := CurrentComponentNames()
	for _, name := range []string{platName, rtName, "brain.wasm"} {
		if len(entries[name]) == 0 {
			return fmt.Errorf("missing required pool entry %q", name)
		}
	}
	if len(entries["ddlj.wasm"]) == 0 && len(entries["kwemu.wasm"]) == 0 {
		return fmt.Errorf("missing required pool entry %q", "ddlj.wasm")
	}
	return nil
}

// CurrentComponentNames returns the MHBTPOOL entry names for the running OS/arch.
func CurrentComponentNames() (platformEntry, runtimeEntry string) {
	arch := "x86_64"
	switch platform.HostArch() {
	case "arm64", "aarch64":
		arch = "aarch64"
	}
	osName := platform.HostOS()
	switch osName {
	case "android":
		osName = "linux"
	case "win32":
		osName = "windows"
	}
	return fmt.Sprintf("platform-%s-%s", osName, arch), fmt.Sprintf("runtime-%s", arch)
}
