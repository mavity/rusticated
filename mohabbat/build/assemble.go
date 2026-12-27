package build

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"text/template"

	"github.com/klauspost/compress/zstd"
)

func writeFileIfChanged(path string, data []byte, perm os.FileMode) error {
	if existing, err := os.ReadFile(path); err == nil && bytes.Equal(existing, data) {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, perm)
}

type ComponentRange struct {
	Offset int64
	Length int64
}

func compressZstandard(data []byte) ([]byte, error) {
	enc, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedBestCompression))
	if err != nil {
		return nil, fmt.Errorf("create zstd encoder: %w", err)
	}
	defer enc.Close()

	compressed := enc.EncodeAll(data, nil)

	dec, err := zstd.NewReader(nil)
	if err != nil {
		return nil, fmt.Errorf("create zstd decoder: %w", err)
	}
	defer dec.Close()

	restored, err := dec.DecodeAll(compressed, nil)
	if err != nil {
		return nil, fmt.Errorf("zstd round-trip decode failed: %w", err)
	}
	if !bytes.Equal(data, restored) {
		return nil, fmt.Errorf("zstd round-trip check failed: restored bytes do not match original")
	}
	return compressed, nil
}

func validatePE(data []byte) (int, error) {
	if len(data) < 64 || data[0] != 'M' || data[1] != 'Z' {
		return 0, fmt.Errorf("executable is not a valid MZ executable")
	}
	peOffset := int(binary.LittleEndian.Uint32(data[0x3c:0x40]))
	if peOffset < 64 || peOffset > len(data)-4 {
		return 0, fmt.Errorf("invalid PE header offset: %d", peOffset)
	}
	if data[peOffset] != 'P' || data[peOffset+1] != 'E' || data[peOffset+2] != 0 || data[peOffset+3] != 0 {
		return 0, fmt.Errorf("PE signature not found at offset %d", peOffset)
	}
	return peOffset, nil
}

type AssemblyAssets struct {
	BrotLinuxX86_64        string
	BrotLinuxAarch64       string
	BrotDarwinX86_64       string
	BrotDarwinAarch64      string
	PlatformWindowsX86_64  string
	PlatformWindowsAarch64 string
	PlatformLinuxX86_64    string
	PlatformLinuxAarch64   string
	PlatformDarwinX86_64   string
	PlatformDarwinAarch64  string
	RuntimeX86_64          string
	RuntimeAarch64         string
	BrainWasm              string
	KwemuWasm              string
	NodeWasm               string
	NodeStarterJs          string
	NodeZstdWasm           string
	WashmhostNodeJs        string
	WashmhostBrowserJs     string
	BrowserBootJs          string
	BrowserTerminalJs      string
	BrowserCrtJs           string
	BrowserMountJs         string
	XtermJs                string
	XtermCss               string
	AddonFitJs             string
	AddonUnicodeGraphemesJs string
	AddonWebglJs           string
	AppConfigJson           string
	NodePtyLinuxX64        string
	NodePtyLinuxArm64      string
	NodePtyDarwinX64       string
	NodePtyDarwinArm64     string
	NodePtyWin32X64        string
	NodePtyWin32Arm64      string
	WindowsHostX64         string
	Version                string
	BuildTime              string
}

const (
	mohabbatMarkerPrefix = "<!--मोहब्बत:"
	mohabbatMarkerSuffix = "-->"
)

func formatMohabbatHeaderMarker(version, buildTime, poolSHA256Hex string) []byte {
	var parts []string
	if version != "" {
		parts = append(parts, "v="+sanitizeMarkerValue(version))
	}
	if buildTime != "" {
		parts = append(parts, "t="+sanitizeMarkerValue(buildTime))
	}
	if poolSHA256Hex != "" {
		parts = append(parts, "p="+sanitizeMarkerValue(poolSHA256Hex))
	}
	return []byte(mohabbatMarkerPrefix + strings.Join(parts, ";") + mohabbatMarkerSuffix)
}

func sanitizeMarkerValue(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == 0 || c == '\r' || c == '\n' || c == '<' || c == '>' || c == ';' {
			continue
		}
		b.WriteByte(c)
	}
	return b.String()
}

type poolItem struct {
	name     string
	path     string
	override []byte
}

func encodeSharedPool(items []poolItem) ([]byte, error) {
	const headerSize = 16
	const tocEntrySize = 40
	tocSize := len(items) * tocEntrySize
	payloadOffset := headerSize + tocSize

	rawPayloads := make([][]byte, len(items))
	totalSize := payloadOffset
	for i, item := range items {
		if len(item.name) > 32 {
			return nil, fmt.Errorf("pool entry name exceeds 32 bytes: %s", item.name)
		}
		var data []byte
		if item.override != nil {
			data = item.override
		} else {
			var err error
			data, err = os.ReadFile(item.path)
			if err != nil {
				return nil, fmt.Errorf("read pool asset %s (%s): %w", item.name, item.path, err)
			}
		}
		if len(data) == 0 {
			return nil, fmt.Errorf("pool asset is empty: %s (%s)", item.name, item.path)
		}
		rawPayloads[i] = data
		totalSize += len(data)
	}

	poolRaw := make([]byte, totalSize)
	copy(poolRaw[0:8], "MHBTPOOL")
	binary.LittleEndian.PutUint32(poolRaw[8:12], 1)
	binary.LittleEndian.PutUint32(poolRaw[12:16], uint32(len(items)))

	cur := payloadOffset
	for i, item := range items {
		tocOff := headerSize + i*tocEntrySize
		copy(poolRaw[tocOff:tocOff+32], item.name)
		binary.LittleEndian.PutUint32(poolRaw[tocOff+32:tocOff+36], uint32(cur))
		binary.LittleEndian.PutUint32(poolRaw[tocOff+36:tocOff+40], uint32(len(rawPayloads[i])))
		copy(poolRaw[cur:cur+len(rawPayloads[i])], rawPayloads[i])
		cur += len(rawPayloads[i])
	}

	return compressZstandard(poolRaw)
}

func buildSharedPool(assets AssemblyAssets) ([]byte, error) {
	if assets.BrainWasm == "" {
		return nil, fmt.Errorf("application brain WASM is required")
	}

	brainItem := poolItem{name: "brain.wasm", path: assets.BrainWasm}
	if assets.AppConfigJson != "" {
		cfgBytes, err := os.ReadFile(assets.AppConfigJson)
		if err != nil {
			return nil, fmt.Errorf("read app-config.json (%s): %w", assets.AppConfigJson, err)
		}
		brainBytes, err := os.ReadFile(assets.BrainWasm)
		if err != nil {
			return nil, fmt.Errorf("read brain.wasm (%s): %w", assets.BrainWasm, err)
		}
		brainItem.override = appendWasmCustomSection(brainBytes, "mohabbat.config", cfgBytes)
	}

	items := []poolItem{
		{name: "platform-windows-x86_64", path: assets.PlatformWindowsX86_64},
		{name: "platform-windows-aarch64", path: assets.PlatformWindowsAarch64},
		{name: "platform-linux-x86_64", path: assets.PlatformLinuxX86_64},
		{name: "platform-linux-aarch64", path: assets.PlatformLinuxAarch64},
		{name: "platform-darwin-x86_64", path: assets.PlatformDarwinX86_64},
		{name: "platform-darwin-aarch64", path: assets.PlatformDarwinAarch64},
		{name: "runtime-x86_64", path: assets.RuntimeX86_64},
		{name: "runtime-aarch64", path: assets.RuntimeAarch64},
		brainItem,
	}
	if assets.KwemuWasm != "" {
		items = append(items, poolItem{name: "kwemu.wasm", path: assets.KwemuWasm})
	}
	if assets.NodeWasm != "" {
		items = append(items, poolItem{name: "node.wasm", path: assets.NodeWasm})
	}

	optionalItems := []poolItem{
		{name: "washmhost-node.js", path: assets.WashmhostNodeJs},
		{name: "washmhost-browser.js", path: assets.WashmhostBrowserJs},
		{name: "browser-boot.js", path: assets.BrowserBootJs},
		{name: "browser-terminal.js", path: assets.BrowserTerminalJs},
		{name: "browser-crt.js", path: assets.BrowserCrtJs},
		{name: "browser-mount.js", path: assets.BrowserMountJs},
		{name: "xterm.js", path: assets.XtermJs},
		{name: "xterm.css", path: assets.XtermCss},
		{name: "addon-fit.js", path: assets.AddonFitJs},
		{name: "addon-unicode-graphemes.js", path: assets.AddonUnicodeGraphemesJs},
		{name: "addon-webgl.js", path: assets.AddonWebglJs},
		{name: "app-config.json", path: assets.AppConfigJson},
		{name: "nodepty-linux-x64.node", path: assets.NodePtyLinuxX64},
		{name: "nodepty-linux-arm64.node", path: assets.NodePtyLinuxArm64},
		{name: "nodepty-darwin-x64.node", path: assets.NodePtyDarwinX64},
		{name: "nodepty-darwin-arm64.node", path: assets.NodePtyDarwinArm64},
		{name: "nodepty-win32-x64.node", path: assets.NodePtyWin32X64},
		{name: "nodepty-win32-arm64.node", path: assets.NodePtyWin32Arm64},
		{name: "windows-host-x64.exe", path: assets.WindowsHostX64},
	}
	for _, opt := range optionalItems {
		if opt.path != "" {
			items = append(items, opt)
		}
	}

	return encodeSharedPool(items)
}

func buildRunnerSharedPool(assets AssemblyAssets) ([]byte, error) {
	items := []poolItem{
		{name: "platform-windows-x86_64", path: assets.PlatformWindowsX86_64},
		{name: "platform-windows-aarch64", path: assets.PlatformWindowsAarch64},
		{name: "runtime-x86_64", path: assets.RuntimeX86_64},
		{name: "runtime-aarch64", path: assets.RuntimeAarch64},
	}
	if assets.KwemuWasm != "" {
		items = append(items, poolItem{name: "kwemu.wasm", path: assets.KwemuWasm})
	}
	if assets.NodeWasm != "" {
		items = append(items, poolItem{name: "node.wasm", path: assets.NodeWasm})
	}

	return encodeSharedPool(items)
}

// computeRunnerInputDigest hashes the payload-free runner inputs so
// assembleRunner can skip zstd recompression when only a guest project changes.
func computeRunnerInputDigest(windowsRunnerExe string, assets AssemblyAssets) (string, error) {
	inputs := []struct {
		name string
		path string
	}{
		{"MohabbatWindowsRunner.exe", windowsRunnerExe},
		{"platform-windows-x86_64", assets.PlatformWindowsX86_64},
		{"platform-windows-aarch64", assets.PlatformWindowsAarch64},
		{"runtime-x86_64", assets.RuntimeX86_64},
		{"runtime-aarch64", assets.RuntimeAarch64},
	}
	if assets.KwemuWasm != "" {
		inputs = append(inputs, struct {
			name string
			path string
		}{"kwemu.wasm", assets.KwemuWasm})
	}
	if assets.NodeWasm != "" {
		inputs = append(inputs, struct {
			name string
			path string
		}{"node.wasm", assets.NodeWasm})
	}
	h := sha256.New()
	for _, in := range inputs {
		if in.path == "" {
			return "", fmt.Errorf("runner input %s is required", in.name)
		}
		data, err := os.ReadFile(in.path)
		if err != nil {
			return "", fmt.Errorf("read runner input %s (%s): %w", in.name, in.path, err)
		}
		var lenBuf [8]byte
		binary.LittleEndian.PutUint64(lenBuf[:], uint64(len(in.name)))
		h.Write(lenBuf[:])
		h.Write([]byte(in.name))
		binary.LittleEndian.PutUint64(lenBuf[:], uint64(len(data)))
		h.Write(lenBuf[:])
		h.Write(data)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// assembleRunner builds the payload-free Windows WASM runner by appending the
// compressed platform pool (Windows PALs, zwasm runtimes, kwemu.wasm — never
// guest brain.wasm) to MohabbatWindowsRunner.exe. An input-digest stamp file
// alongside outputExe skips zstd recompression and round-trip verification when
// all 6 runner inputs are unchanged.
func assembleRunner(windowsRunnerExe string, assets AssemblyAssets, outputExe string) error {
	stampPath := outputExe + ".inputs.sha256"
	digest, digestErr := computeRunnerInputDigest(windowsRunnerExe, assets)
	if digestErr == nil {
		if info, err := os.Stat(outputExe); err == nil && info.Size() > 0 {
			if existing, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(existing)) == digest {
				return nil
			}
		}
	}

	winExeBytes, err := os.ReadFile(windowsRunnerExe)
	if err != nil {
		return fmt.Errorf("read Windows runner executable %s: %w", windowsRunnerExe, err)
	}
	if _, err := validatePE(winExeBytes); err != nil {
		return fmt.Errorf("validate base Windows runner PE: %w", err)
	}

	poolCompressed, err := buildRunnerSharedPool(assets)
	if err != nil {
		return err
	}

	bundle := new(bytes.Buffer)
	if _, err := bundle.Write(winExeBytes); err != nil {
		return err
	}

	poolOffset := int64(bundle.Len())
	poolLength := int64(len(poolCompressed))
	if _, err := bundle.Write(poolCompressed); err != nil {
		return err
	}

	var trailer [24]byte
	binary.LittleEndian.PutUint64(trailer[0:8], uint64(poolOffset))
	binary.LittleEndian.PutUint64(trailer[8:16], uint64(poolLength))
	copy(trailer[16:24], "MHBTTAIL")
	if _, err := bundle.Write(trailer[:]); err != nil {
		return err
	}

	completeBytes := bundle.Bytes()
	if _, err := validatePE(completeBytes); err != nil {
		return fmt.Errorf("validate assembled runner PE: %w", err)
	}

	if err := writeFileIfChanged(outputExe, completeBytes, 0o755); err != nil {
		return fmt.Errorf("write output runner %s: %w", outputExe, err)
	}
	if digestErr == nil {
		if err := writeFileIfChanged(stampPath, []byte(digest+"\n"), 0o644); err != nil {
			return fmt.Errorf("write runner input stamp %s: %w", stampPath, err)
		}
	}

	return nil
}

const htmlMetaNoembed = "<meta charset=utf-8><body bgcolor=#000 text=#000><noembed>"

var base122hForbidden = [3]byte{0x00, 0x0D, 0x3C}

func base122hForbiddenIndex(v byte) int {
	for i, f := range base122hForbidden {
		if v == f {
			return i
		}
	}
	return -1
}

func encodeBase122h(data []byte) []byte {
	if len(data) == 0 {
		return nil
	}
	out := make([]byte, 0, len(data)+len(data)/6+8)
	bitPos := 0
	totalBits := len(data) * 8

	next7 := func() (byte, bool) {
		if bitPos >= totalBits {
			return 0, false
		}
		byteIdx := bitPos / 8
		bitOff := bitPos % 8
		rem := totalBits - bitPos
		var b uint16 = uint16(data[byteIdx]) << 8
		if byteIdx+1 < len(data) {
			b |= uint16(data[byteIdx+1])
		}
		shift := 16 - bitOff - 7
		chunk := byte((b >> shift) & 0x7F)
		if rem < 7 {
			// Mask off bits beyond totalBits (already 0 when byteIdx+1 >= len(data),
			// but explicit mask guarantees trailing padding bits are 0).
			mask := byte(0x7F) &^ ((1 << (7 - rem)) - 1)
			chunk &= mask
			bitPos = totalBits
		} else {
			bitPos += 7
		}
		return chunk, true
	}

	for {
		v, ok := next7()
		if !ok {
			break
		}
		k := base122hForbiddenIndex(v)
		if k < 0 {
			out = append(out, v)
			continue
		}
		vNext, hasNext := next7()
		var cp int
		if hasNext {
			cp = 0x100 + (k << 7) + int(vNext)
		} else {
			cp = 0x100 + (3 << 7) + int(v)
		}
		out = append(out, byte(0xC0|(cp>>6)), byte(0x80|(cp&0x3F)))
	}
	return out
}

func decodeBase122h(data []byte) ([]byte, error) {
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
			return nil, fmt.Errorf("invalid UTF-8 in Base122h at %d: %02x %02x", i, b0, b1)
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

func hasRawtextEndTag(span []byte, tag string) bool {
	prefix := []byte("</" + tag)
	lowerSpan := bytes.ToLower(span)
	idx := 0
	for {
		pos := bytes.Index(lowerSpan[idx:], prefix)
		if pos == -1 {
			return false
		}
		after := idx + pos + len(prefix)
		if after < len(lowerSpan) {
			switch lowerSpan[after] {
			case '\t', '\n', '\f', ' ', '/', '>':
				return true
			}
		}
		idx += pos + 1
	}
}

func validatePolyglot(data []byte, rawNoembedEnd int) error {
	peOffset, err := validatePE(data)
	if err != nil {
		return err
	}
	const dosStubTagOffset = 0x40
	if peOffset < dosStubTagOffset+len(htmlMetaNoembed) {
		return fmt.Errorf("PE header offset 0x%x overlaps HTML meta/noembed stub (need >= 0x%x)", peOffset, dosStubTagOffset+len(htmlMetaNoembed))
	}
	if bytes.IndexByte(data[:dosStubTagOffset], '<') != -1 {
		return fmt.Errorf("DOS header/e_lfanew region (0x00..0x3F) contains forbidden '<' before HTML meta tag")
	}
	if !bytes.Equal(data[dosStubTagOffset:dosStubTagOffset+len(htmlMetaNoembed)], []byte(htmlMetaNoembed)) {
		return fmt.Errorf("missing HTML meta/noembed header at offset 0x%x", dosStubTagOffset)
	}
	if rawNoembedEnd < dosStubTagOffset+len(htmlMetaNoembed) || rawNoembedEnd > len(data) {
		return fmt.Errorf("invalid raw noembed end offset %d", rawNoembedEnd)
	}
	if hasRawtextEndTag(data[dosStubTagOffset+len(htmlMetaNoembed):rawNoembedEnd], "noembed") {
		return fmt.Errorf("raw binary region contains forbidden </noembed> closing sequence")
	}
	return nil
}

func assembleVegetable(windowsHostExe string, assets AssemblyAssets, templatesDir string, outputExe string) error {
	winExeBytes, err := os.ReadFile(windowsHostExe)
	if err != nil {
		return fmt.Errorf("read Windows host executable %s: %w", windowsHostExe, err)
	}
	peOffset, err := validatePE(winExeBytes)
	if err != nil {
		return fmt.Errorf("validate base Windows PE: %w", err)
	}
	if peOffset < 0x40+len(htmlMetaNoembed) {
		return fmt.Errorf("base Windows PE header offset 0x%x is smaller than required 0x%x", peOffset, 0x40+len(htmlMetaNoembed))
	}

	// Build the shared compressed pool before writing the post-PE marker so
	// pool_sha256 can be embedded cleanly without self-referential hashing.
	poolCompressed, err := buildSharedPool(assets)
	if err != nil {
		return err
	}
	poolSum := sha256.Sum256(poolCompressed)
	poolSHA256Hex := hex.EncodeToString(poolSum[:])

	bundle := new(bytes.Buffer)
	if _, err := bundle.Write(winExeBytes); err != nil {
		return err
	}

	// Emit the UTF-8 Mohabbat metadata marker immediately after the untouched
	// Windows PE bytes (still inside the raw <noembed>...</noembed> span and
	// completely outside Base122h <noembed id=p>).
	if _, err := bundle.Write(formatMohabbatHeaderMarker(assets.Version, assets.BuildTime, poolSHA256Hex)); err != nil {
		return err
	}

	cache := make(map[string]ComponentRange)

	addAsset := func(filePath string, compress bool) (ComponentRange, error) {
		key := fmt.Sprintf("%s|%t", filepath.Clean(filePath), compress)
		if cr, exists := cache[key]; exists {
			return cr, nil
		}
		raw, err := os.ReadFile(filePath)
		if err != nil {
			return ComponentRange{}, fmt.Errorf("read asset %s: %w", filePath, err)
		}
		if len(raw) == 0 {
			return ComponentRange{}, fmt.Errorf("asset is empty: %s", filePath)
		}

		var payload []byte
		if compress {
			const maxCompressedComponentBytes = 128 * 1024 * 1024
			if len(raw) > maxCompressedComponentBytes {
				return ComponentRange{}, fmt.Errorf("uncompressed component exceeds 128 MiB: %s (%d bytes)", filePath, len(raw))
			}
			compressed, err := compressZstandard(raw)
			if err != nil {
				return ComponentRange{}, fmt.Errorf("compress %s: %w", filePath, err)
			}
			if len(compressed) > maxCompressedComponentBytes {
				return ComponentRange{}, fmt.Errorf("compressed component exceeds 128 MiB: %s (%d bytes)", filePath, len(compressed))
			}
			payload = compressed
		} else {
			if len(raw) > 16*1024*1024 {
				return ComponentRange{}, fmt.Errorf("brot executable exceeds 16 MiB: %s (%d bytes)", filePath, len(raw))
			}
			payload = raw
		}

		offset := int64(bundle.Len())
		length := int64(len(payload))
		if _, err := bundle.Write(payload); err != nil {
			return ComponentRange{}, err
		}

		cr := ComponentRange{Offset: offset, Length: length}
		cache[key] = cr
		return cr, nil
	}

	// 1. Raw Brot launchers
	brotLinuxX86_64, err := addAsset(assets.BrotLinuxX86_64, false)
	if err != nil {
		return err
	}
	brotLinuxAarch64, err := addAsset(assets.BrotLinuxAarch64, false)
	if err != nil {
		return err
	}
	brotDarwinX86_64, err := addAsset(assets.BrotDarwinX86_64, false)
	if err != nil {
		return err
	}
	brotDarwinAarch64, err := addAsset(assets.BrotDarwinAarch64, false)
	if err != nil {
		return err
	}

	var nodeStarterRange, nodeZstdRange ComponentRange
	if assets.NodeStarterJs != "" && assets.NodeZstdWasm != "" {
		nodeStarterRange, err = addAsset(assets.NodeStarterJs, false)
		if err != nil {
			return err
		}
	}

	rawNoembedEnd := bundle.Len()
	if _, err := bundle.WriteString("</noembed>"); err != nil {
		return err
	}

	if assets.NodeStarterJs != "" && assets.NodeZstdWasm != "" {
		rawZstd, err := os.ReadFile(assets.NodeZstdWasm)
		if err != nil {
			return fmt.Errorf("read asset %s: %w", assets.NodeZstdWasm, err)
		}
		if len(rawZstd) == 0 {
			return fmt.Errorf("asset is empty: %s", assets.NodeZstdWasm)
		}
		b64Zstd := make([]byte, base64.StdEncoding.EncodedLen(len(rawZstd)))
		base64.StdEncoding.Encode(b64Zstd, rawZstd)
		if _, err := bundle.WriteString("<noembed id=z>"); err != nil {
			return err
		}
		zstdOffset := int64(bundle.Len())
		if _, err := bundle.Write(b64Zstd); err != nil {
			return err
		}
		if _, err := bundle.WriteString("</noembed>"); err != nil {
			return err
		}
		nodeZstdRange = ComponentRange{Offset: zstdOffset, Length: int64(len(b64Zstd))}
	}

	// 2. Single shared compressed pool blob encoded as Base122h
	poolEncoded := encodeBase122h(poolCompressed)
	if _, err := fmt.Fprintf(bundle, "<noembed id=p data-l=%d>", len(poolEncoded)); err != nil {
		return err
	}
	poolOffset := int64(bundle.Len())
	poolLength := int64(len(poolEncoded))
	if _, err := bundle.Write(poolEncoded); err != nil {
		return err
	}
	if _, err := bundle.WriteString("</noembed>"); err != nil {
		return err
	}

	// 3. Emit HTML bootstrap tail + <plaintext hidden> before bootstrapOffset so sh never parses HTML
	htmlTailPath := filepath.Join(templatesDir, "html_tail.html.in")
	htmlTailBytes, err := os.ReadFile(htmlTailPath)
	if err != nil {
		if os.IsNotExist(err) {
			htmlTailBytes = []byte("<plaintext hidden>\n")
		} else {
			return fmt.Errorf("read html tail template %s: %w", htmlTailPath, err)
		}
	}
	normHtmlTail := bytes.ReplaceAll(htmlTailBytes, []byte("\r\n"), []byte("\n"))
	if bytes.IndexByte(normHtmlTail, '\r') != -1 {
		return fmt.Errorf("HTML tail contains forbidden CR (0x0D) characters")
	}
	if _, err := bundle.Write(normHtmlTail); err != nil {
		return err
	}

	bootstrapOffset := int64(bundle.Len())

	// 4. Render bootstrap.sh.in
	type BootstrapData struct {
		BrotLinuxX86_64Offset   int64
		BrotLinuxX86_64Length   int64
		BrotLinuxAarch64Offset  int64
		BrotLinuxAarch64Length  int64
		BrotDarwinX86_64Offset  int64
		BrotDarwinX86_64Length  int64
		BrotDarwinAarch64Offset int64
		BrotDarwinAarch64Length int64
		NodeStarterOffset       int64
		NodeStarterLength       int64
		NodeZstdWasmOffset      int64
		NodeZstdWasmLength      int64
		PoolOffset              int64
		PoolLength              int64
	}

	bData := BootstrapData{
		BrotLinuxX86_64Offset:   brotLinuxX86_64.Offset,
		BrotLinuxX86_64Length:   brotLinuxX86_64.Length,
		BrotLinuxAarch64Offset:  brotLinuxAarch64.Offset,
		BrotLinuxAarch64Length:  brotLinuxAarch64.Length,
		BrotDarwinX86_64Offset:  brotDarwinX86_64.Offset,
		BrotDarwinX86_64Length:  brotDarwinX86_64.Length,
		BrotDarwinAarch64Offset: brotDarwinAarch64.Offset,
		BrotDarwinAarch64Length: brotDarwinAarch64.Length,
		NodeStarterOffset:       nodeStarterRange.Offset,
		NodeStarterLength:       nodeStarterRange.Length,
		NodeZstdWasmOffset:      nodeZstdRange.Offset,
		NodeZstdWasmLength:      nodeZstdRange.Length,
		PoolOffset:              poolOffset,
		PoolLength:              poolLength,
	}

	bootTmplPath := filepath.Join(templatesDir, "bootstrap.sh.in")
	bootTmplBytes, err := os.ReadFile(bootTmplPath)
	if err != nil {
		return fmt.Errorf("read bootstrap template %s: %w", bootTmplPath, err)
	}

	// Normalize CRLF to LF
	bootTmplStr := string(bytes.ReplaceAll(bootTmplBytes, []byte("\r\n"), []byte("\n")))
	bootTmpl, err := template.New("bootstrap").Parse(bootTmplStr)
	if err != nil {
		return fmt.Errorf("parse bootstrap template: %w", err)
	}

	var renderedBoot bytes.Buffer
	if err := bootTmpl.Execute(&renderedBoot, bData); err != nil {
		return fmt.Errorf("execute bootstrap template: %w", err)
	}

	normBoot := bytes.ReplaceAll(renderedBoot.Bytes(), []byte("\r\n"), []byte("\n"))
	if bytes.IndexByte(normBoot, '\r') != -1 {
		return fmt.Errorf("bootstrap script contains forbidden CR (0x0D) characters")
	}
	if _, err := bundle.Write(normBoot); err != nil {
		return err
	}

	// Optional 40-byte Node trailer immediately before MHBTTAIL so Windows locates starter.js and zstd.wasm in O(1).
	if nodeStarterRange.Length > 0 && nodeZstdRange.Length > 0 {
		var nodeTrailer [40]byte
		binary.LittleEndian.PutUint64(nodeTrailer[0:8], uint64(nodeStarterRange.Offset))
		binary.LittleEndian.PutUint64(nodeTrailer[8:16], uint64(nodeStarterRange.Length))
		binary.LittleEndian.PutUint64(nodeTrailer[16:24], uint64(nodeZstdRange.Offset))
		binary.LittleEndian.PutUint64(nodeTrailer[24:32], uint64(nodeZstdRange.Length))
		copy(nodeTrailer[32:40], "MHBTNODE")
		if _, err := bundle.Write(nodeTrailer[:]); err != nil {
			return err
		}
	}

	// Append 24-byte EOF trailer so Windows locates the same shared pool blob directly.
	var trailer [24]byte
	binary.LittleEndian.PutUint64(trailer[0:8], uint64(poolOffset))
	binary.LittleEndian.PutUint64(trailer[8:16], uint64(poolLength))
	copy(trailer[16:24], "MHBTTAIL")
	if _, err := bundle.Write(trailer[:]); err != nil {
		return err
	}

	// 5. Render dos_stub.txt.in
	dosTmplPath := filepath.Join(templatesDir, "dos_stub.txt.in")
	dosTmplBytes, err := os.ReadFile(dosTmplPath)
	if err != nil {
		return fmt.Errorf("read dos stub template %s: %w", dosTmplPath, err)
	}

	dosTmplStr := strings.TrimRight(string(bytes.ReplaceAll(dosTmplBytes, []byte("\r\n"), []byte("\n"))), "\r\n") + "\n"
	bootTmplDos, err := template.New("dos_stub").Parse(dosTmplStr)
	if err != nil {
		return fmt.Errorf("parse dos stub template: %w", err)
	}

	type DosData struct {
		BootstrapOffset int64
		BootstrapLength int64
	}
	var renderedDos bytes.Buffer
	if err := bootTmplDos.Execute(&renderedDos, DosData{
		BootstrapOffset: bootstrapOffset + 1,
		BootstrapLength: int64(len(normBoot)),
	}); err != nil {
		return fmt.Errorf("execute dos stub template: %w", err)
	}

	dosBytes := bytes.ReplaceAll(renderedDos.Bytes(), []byte("\r\n"), []byte("\n"))
	if bytes.IndexByte(dosBytes, '\r') != -1 {
		return fmt.Errorf("DOS stub contains forbidden CR (0x0D) characters")
	}
	if len(dosBytes) > 59 {
		return fmt.Errorf("DOS stub command exceeds 59 bytes (got %d): %q", len(dosBytes), string(dosBytes))
	}

	// Patch DOS stub at offset 0 (shell trampoline) and offset 0x40 (HTML meta + noembed)
	completeBytes := bundle.Bytes()
	copy(completeBytes[0:], dosBytes)
	copy(completeBytes[0x40:], htmlMetaNoembed)

	// Validate PE + HTML polyglot invariants after patching
	if err := validatePolyglot(completeBytes, rawNoembedEnd); err != nil {
		return fmt.Errorf("validate polyglot after patching DOS stub: %w", err)
	}

	if err := writeFileIfChanged(outputExe, completeBytes, 0o755); err != nil {
		return fmt.Errorf("write output executable %s: %w", outputExe, err)
	}

	return nil
}
