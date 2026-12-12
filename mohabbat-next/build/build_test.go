package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"text/template"
	"time"
	"unicode/utf8"

	"github.com/klauspost/compress/zstd"
	xhtml "golang.org/x/net/html"
)

func TestZstandardRoundTrip(t *testing.T) {
	original := bytes.Repeat([]byte("Mohabbat-Next movable binary payload test "), 64)
	compressed, err := compressZstandard(original)
	if err != nil {
		t.Fatalf("compressZstandard failed: %v", err)
	}
	if len(compressed) == 0 || len(compressed) >= len(original) {
		t.Fatalf("expected compressed size < %d, got %d", len(original), len(compressed))
	}
}

func TestBuildSharedPoolRequiresBrainWasm(t *testing.T) {
	if _, err := buildSharedPool(AssemblyAssets{}); err == nil {
		t.Fatal("expected shared pool construction to require an application brain")
	}
}

func TestValidatePE(t *testing.T) {
	// Valid minimal MZ + PE\0\0 header at offset 0x80
	valid := make([]byte, 256)
	valid[0] = 'M'
	valid[1] = 'Z'
	binary.LittleEndian.PutUint32(valid[0x3c:0x40], 0x80)
	copy(valid[0x80:], []byte{'P', 'E', 0, 0})

	peOff, err := validatePE(valid)
	if err != nil {
		t.Fatalf("validatePE failed on valid header: %v", err)
	}
	if peOff != 0x80 {
		t.Fatalf("expected peOffset 0x80, got 0x%x", peOff)
	}

	// Reject corrupted MZ magic
	badMZ := append([]byte(nil), valid...)
	badMZ[0] = 'X'
	if _, err := validatePE(badMZ); err == nil {
		t.Fatalf("expected validatePE to reject invalid MZ signature")
	}

	// Reject corrupted PE signature
	badPE := append([]byte(nil), valid...)
	badPE[0x80] = 'X'
	if _, err := validatePE(badPE); err == nil {
		t.Fatalf("expected validatePE to reject invalid PE signature")
	}
}

func TestDosStubAndBootstrapTemplates(t *testing.T) {
	nextDir, err := findMohabbatNextDir()
	if err != nil {
		t.Fatalf("findMohabbatNextDir: %v", err)
	}
	templatesDir := filepath.Join(nextDir, "build", "templates")

	dosPath := filepath.Join(templatesDir, "dos_stub.txt.in")
	dosTmpl, err := template.ParseFiles(dosPath)
	if err != nil {
		t.Fatalf("parse dos_stub.txt.in: %v", err)
	}

	type DosData struct {
		BootstrapOffset int64
	}
	var buf bytes.Buffer
	if err := dosTmpl.Execute(&buf, DosData{BootstrapOffset: 1075420}); err != nil {
		t.Fatalf("execute dos_stub.txt.in: %v", err)
	}
	rendered := bytes.ReplaceAll(buf.Bytes(), []byte("\r\n"), []byte("\n"))
	if len(rendered) > 59 {
		t.Fatalf("rendered DOS stub exceeds 59-byte e_lfanew limit (%d bytes): %q", len(rendered), string(rendered))
	}
	if bytes.IndexByte(rendered, '\r') != -1 {
		t.Fatalf("rendered DOS stub contains CR")
	}
}

func TestAssembleVegetableBashHandoff(t *testing.T) {
	nextDir, err := findMohabbatNextDir()
	if err != nil {
		t.Fatalf("findMohabbatNextDir: %v", err)
	}

	workDir := t.TempDir()
	hostExe := filepath.Join(workDir, "host.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(hostExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic host PE: %v", err)
	}

	assetsDir := filepath.Join(workDir, "assets")
	if err := os.Mkdir(assetsDir, 0o755); err != nil {
		t.Fatalf("create assets directory: %v", err)
	}
	writeAsset := func(name string) string {
		t.Helper()
		path := filepath.Join(assetsDir, name)
		if err := os.WriteFile(path, []byte("fixture-"+name), 0o644); err != nil {
			t.Fatalf("write fixture asset %s: %v", name, err)
		}
		return path
	}

	assets := AssemblyAssets{
		BrotLinuxX86_64:        writeAsset("brot-linux-x86_64"),
		BrotLinuxAarch64:       writeAsset("brot-linux-aarch64"),
		BrotAndroidAarch64:     writeAsset("brot-android-aarch64"),
		BrotDarwinX86_64:       writeAsset("brot-darwin-x86_64"),
		BrotDarwinAarch64:      writeAsset("brot-darwin-aarch64"),
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		PlatformLinuxX86_64:    writeAsset("platform-linux-x86_64"),
		PlatformLinuxAarch64:   writeAsset("platform-linux-aarch64"),
		PlatformDarwinX86_64:   writeAsset("platform-darwin-x86_64"),
		PlatformDarwinAarch64:  writeAsset("platform-darwin-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		BrainWasm:              writeAsset("brain.wasm"),
		KwemuWasm:              writeAsset("kwemu.wasm"),
	}

	templatesDir := filepath.Join(workDir, "templates")
	if err := os.Mkdir(templatesDir, 0o755); err != nil {
		t.Fatalf("create templates directory: %v", err)
	}
	dosStub, err := os.ReadFile(filepath.Join(nextDir, "build", "templates", "dos_stub.txt.in"))
	if err != nil {
		t.Fatalf("read DOS stub template: %v", err)
	}
	if err := os.WriteFile(filepath.Join(templatesDir, "dos_stub.txt.in"), dosStub, 0o644); err != nil {
		t.Fatalf("write DOS stub template: %v", err)
	}
	bootstrap := "[ -f \"$0\" ] || exit 21\n" +
		"[ \"$1\" = \"polyglot-argument\" ] || exit 22\n" +
		"printf 'synthetic-bootstrap-ok\\n'\n" +
		"exit 23\n"
	if err := os.WriteFile(filepath.Join(templatesDir, "bootstrap.sh.in"), []byte(bootstrap), 0o644); err != nil {
		t.Fatalf("write synthetic bootstrap: %v", err)
	}

	bundle := filepath.Join(workDir, "synthetic.exe")
	if err := assembleVegetable(hostExe, assets, templatesDir, bundle); err != nil {
		t.Fatalf("assemble synthetic vegetable: %v", err)
	}
	assembled, err := os.ReadFile(bundle)
	if err != nil {
		t.Fatalf("read assembled synthetic vegetable: %v", err)
	}
	peOffset, err := validatePE(assembled)
	if err != nil {
		t.Fatalf("validate assembled PE: %v", err)
	}
	if peOffset != 0x80 {
		t.Fatalf("expected PE offset 0x80, got %#x", peOffset)
	}
	if !bytes.HasPrefix(assembled, []byte("MZ=1;eval \"$(tail -c +")) {
		t.Fatalf("assembled DOS stub does not contain the shell trampoline: %q", assembled[:59])
	}

	var command string
	var args []string
	if isWindowsHost() {
		wsl, err := exec.LookPath("wsl.exe")
		if err != nil {
			t.Skipf("Bash handoff execution requires WSL on Windows: %v", err)
		}
		volume := filepath.VolumeName(bundle)
		if volume == "" {
			t.Fatalf("synthetic bundle has no Windows drive: %s", bundle)
		}
		wslBundle := "/mnt/" + strings.ToLower(strings.TrimSuffix(volume, ":")) +
			filepath.ToSlash(strings.TrimPrefix(bundle, volume))
		command = wsl
		args = []string{"-e", "bash", wslBundle, "polyglot-argument"}
	} else {
		bash, err := exec.LookPath("bash")
		if err != nil {
			t.Skipf("Bash handoff execution requires Bash: %v", err)
		}
		command = bash
		args = []string{bundle, "polyglot-argument"}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, command, args...)
	output, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		t.Fatalf("synthetic Bash handoff timed out: %v; output: %s", ctx.Err(), output)
	}
	if err == nil {
		t.Fatalf("synthetic Bash handoff returned success; expected exit 23; output: %s", output)
	}
	exitErr, ok := err.(*exec.ExitError)
	if !ok {
		t.Fatalf("run synthetic Bash handoff: %v; output: %s", err, output)
	}
	if exitErr.ExitCode() != 23 {
		t.Fatalf("synthetic Bash handoff exited %d, expected 23; output: %s", exitErr.ExitCode(), output)
	}
	if !bytes.Contains(output, []byte("synthetic-bootstrap-ok\n")) {
		t.Fatalf("synthetic bootstrap output mismatch: %q", output)
	}
}

func TestBuildRunnerSharedPoolWithoutBrainWasm(t *testing.T) {
	workDir := t.TempDir()
	writeAsset := func(name string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte("payload-"+name), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		KwemuWasm:              writeAsset("kwemu.wasm"),
	}

	compressed, err := buildRunnerSharedPool(assets)
	if err != nil {
		t.Fatalf("buildRunnerSharedPool failed: %v", err)
	}

	dec, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatalf("create zstd reader: %v", err)
	}
	defer dec.Close()

	raw, err := dec.DecodeAll(compressed, nil)
	if err != nil {
		t.Fatalf("decompress runner pool: %v", err)
	}
	if len(raw) < 16 || string(raw[:8]) != "MHBTPOOL" {
		t.Fatalf("invalid MHBTPOOL header: %q", raw[:min(len(raw), 16)])
	}
	if version := binary.LittleEndian.Uint32(raw[8:12]); version != 1 {
		t.Fatalf("expected pool version 1, got %d", version)
	}
	count := binary.LittleEndian.Uint32(raw[12:16])
	if count != 5 {
		t.Fatalf("expected 5 entries in runner pool, got %d", count)
	}

	got := make(map[string]string, count)
	for i := uint32(0); i < count; i++ {
		tocOff := 16 + int(i)*40
		name := strings.TrimRight(string(raw[tocOff:tocOff+32]), "\x00")
		off := binary.LittleEndian.Uint32(raw[tocOff+32 : tocOff+36])
		length := binary.LittleEndian.Uint32(raw[tocOff+36 : tocOff+40])
		got[name] = string(raw[off : off+length])
	}

	for _, name := range []string{"platform-windows-x86_64", "platform-windows-aarch64", "runtime-x86_64", "runtime-aarch64", "kwemu.wasm"} {
		if got[name] != "payload-"+name {
			t.Fatalf("entry %s = %q, want %q", name, got[name], "payload-"+name)
		}
	}
	if _, exists := got["brain.wasm"]; exists {
		t.Fatal("runner pool must not contain brain.wasm")
	}

	if _, err := buildRunnerSharedPool(AssemblyAssets{}); err == nil {
		t.Fatal("expected buildRunnerSharedPool to fail when required assets are missing")
	}
}

func TestAssembleRunner(t *testing.T) {
	workDir := t.TempDir()
	runnerExe := filepath.Join(workDir, "runner-base.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(runnerExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic runner PE: %v", err)
	}

	writeAsset := func(name string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte("runner-"+name), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		KwemuWasm:              writeAsset("kwemu.wasm"),
	}

	outExe := filepath.Join(workDir, "mohabbat-runner.exe")
	if err := assembleRunner(runnerExe, assets, outExe); err != nil {
		t.Fatalf("assembleRunner failed: %v", err)
	}

	assembled, err := os.ReadFile(outExe)
	if err != nil {
		t.Fatalf("read assembled runner: %v", err)
	}
	if _, err := validatePE(assembled); err != nil {
		t.Fatalf("validate assembled runner PE: %v", err)
	}
	if len(assembled) < len(host)+24 {
		t.Fatalf("assembled runner too small: %d", len(assembled))
	}

	trailer := assembled[len(assembled)-24:]
	if string(trailer[16:24]) != "MHBTTAIL" {
		t.Fatalf("missing MHBTTAIL trailer: %q", trailer[16:24])
	}
	poolOffset := int(binary.LittleEndian.Uint64(trailer[0:8]))
	poolLength := int(binary.LittleEndian.Uint64(trailer[8:16]))
	if poolOffset != len(host) || poolOffset+poolLength != len(assembled)-24 {
		t.Fatalf("unexpected pool bounds: offset=%d len=%d total=%d", poolOffset, poolLength, len(assembled))
	}

	dec, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatalf("create zstd reader: %v", err)
	}
	defer dec.Close()

	rawPool, err := dec.DecodeAll(assembled[poolOffset:poolOffset+poolLength], nil)
	if err != nil {
		t.Fatalf("decompress appended runner pool: %v", err)
	}
	if string(rawPool[:8]) != "MHBTPOOL" {
		t.Fatalf("invalid appended pool magic: %q", rawPool[:8])
	}
}

func TestAssembleVegetableNodeAndPlatformDispatch(t *testing.T) {
	nextDir, err := findMohabbatNextDir()
	if err != nil {
		t.Fatalf("locate mohabbat-next: %v", err)
	}
	workDir := t.TempDir()
	hostExe := filepath.Join(workDir, "host.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(hostExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic host PE: %v", err)
	}

	writeAsset := func(name string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte("fixture-"+name), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		BrotLinuxX86_64:        writeAsset("brot-linux-x86_64"),
		BrotLinuxAarch64:       writeAsset("brot-linux-aarch64"),
		BrotAndroidAarch64:     writeAsset("brot-android-aarch64"),
		BrotDarwinX86_64:       writeAsset("brot-darwin-x86_64"),
		BrotDarwinAarch64:      writeAsset("brot-darwin-aarch64"),
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		PlatformLinuxX86_64:    writeAsset("platform-linux-x86_64"),
		PlatformLinuxAarch64:   writeAsset("platform-linux-aarch64"),
		PlatformDarwinX86_64:   writeAsset("platform-darwin-x86_64"),
		PlatformDarwinAarch64:  writeAsset("platform-darwin-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		BrainWasm:              writeAsset("brain.wasm"),
		KwemuWasm:              writeAsset("kwemu.wasm"),
		NodeStarterJs:          writeAsset("starter.js"),
		NodeZstdWasm:           writeAsset("zstd.wasm"),
		WashmhostNodeJs:        writeAsset("washmhost-node.js"),
		NodePtyLinuxX64:        writeAsset("nodepty-linux-x64.node"),
		NodePtyWin32X64:        writeAsset("nodepty-win32-x64.node"),
		WindowsHostX64:         writeAsset("windows-host-x64.exe"),
	}

	outExe := filepath.Join(workDir, "veg.exe")
	templatesDir := filepath.Join(nextDir, "build", "templates")
	if err := assembleVegetable(hostExe, assets, templatesDir, outExe); err != nil {
		t.Fatalf("assembleVegetable failed: %v", err)
	}

	assembled, err := os.ReadFile(outExe)
	if err != nil {
		t.Fatalf("read assembled vegetable: %v", err)
	}
	if len(assembled) < 64 {
		t.Fatalf("assembled vegetable too small: %d", len(assembled))
	}

	trailers := assembled[len(assembled)-64:]
	if string(trailers[32:40]) != "MHBTNODE" {
		t.Fatalf("missing MHBTNODE trailer: %q", trailers[32:40])
	}
	if string(trailers[56:64]) != "MHBTTAIL" {
		t.Fatalf("missing MHBTTAIL trailer: %q", trailers[56:64])
	}

	starterOff := int(binary.LittleEndian.Uint64(trailers[0:8]))
	starterLen := int(binary.LittleEndian.Uint64(trailers[8:16]))
	zstdOff := int(binary.LittleEndian.Uint64(trailers[16:24]))
	zstdLen := int(binary.LittleEndian.Uint64(trailers[24:32]))
	poolOff := int(binary.LittleEndian.Uint64(trailers[40:48]))
	poolLen := int(binary.LittleEndian.Uint64(trailers[48:56]))

	if got := string(assembled[starterOff : starterOff+starterLen]); got != "fixture-starter.js" {
		t.Fatalf("starter.js slice = %q, want %q", got, "fixture-starter.js")
	}
	decodedZstd, err := base64.StdEncoding.DecodeString(string(assembled[zstdOff : zstdOff+zstdLen]))
	if err != nil {
		t.Fatalf("decode Base64 zstd.wasm slice: %v", err)
	}
	if string(decodedZstd) != "fixture-zstd.wasm" {
		t.Fatalf("zstd.wasm slice = %q, want %q", string(decodedZstd), "fixture-zstd.wasm")
	}

	dec, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatalf("create zstd reader: %v", err)
	}
	defer dec.Close()

	poolCompressed, err := decodeBase122h(assembled[poolOff : poolOff+poolLen])
	if err != nil {
		t.Fatalf("decode Base122h pool: %v", err)
	}
	rawPool, err := dec.DecodeAll(poolCompressed, nil)
	if err != nil {
		t.Fatalf("decompress pool: %v", err)
	}
	count := binary.LittleEndian.Uint32(rawPool[12:16])
	entries := make(map[string]string, count)
	for i := uint32(0); i < count; i++ {
		tocOff := 16 + int(i)*40
		name := strings.TrimRight(string(rawPool[tocOff:tocOff+32]), "\x00")
		off := binary.LittleEndian.Uint32(rawPool[tocOff+32 : tocOff+36])
		length := binary.LittleEndian.Uint32(rawPool[tocOff+36 : tocOff+40])
		entries[name] = string(rawPool[off : off+length])
	}
	for _, name := range []string{"washmhost-node.js", "nodepty-linux-x64.node", "nodepty-win32-x64.node", "windows-host-x64.exe"} {
		if entries[name] != "fixture-"+name {
			t.Fatalf("pool entry %s = %q, want %q", name, entries[name], "fixture-"+name)
		}
	}
	if !bytes.Contains(assembled, []byte("PLATFORM_OVERRIDE")) || !bytes.Contains(assembled, []byte("run_node")) {
		t.Fatal("rendered bootstrap script missing --platform or run_node dispatch")
	}
}

func TestBase122hRoundTripAndInvariants(t *testing.T) {
	cases := [][]byte{
		{},
		{0x00},
		{0x0D},
		{0x3C},
		{0xFF},
		{0x00, 0x0D, 0x3C, 0xFF},
		{0xFF, 0x3C},
		{0x3C, 0x0D, 0x00},
		bytes.Repeat([]byte{0x00, 0x0D, 0x3C, 0x80, 0xFF, 0x7F, 0x3E, 0x2F}, 128),
	}
	for n := 0; n <= 33; n++ {
		buf := make([]byte, n)
		for i := range buf {
			buf[i] = byte((i*37 + 13) & 0xFF)
		}
		cases = append(cases, buf)
	}

	for idx, orig := range cases {
		enc := encodeBase122h(orig)
		if !utf8.Valid(enc) {
			t.Fatalf("case %d: encoded output is not valid UTF-8", idx)
		}
		for _, forbidden := range []byte{0x00, 0x0D, 0x3C} {
			if bytes.IndexByte(enc, forbidden) != -1 {
				t.Fatalf("case %d: encoded output contains forbidden byte 0x%02x", idx, forbidden)
			}
		}
		dec, err := decodeBase122h(enc)
		if err != nil {
			t.Fatalf("case %d: decodeBase122h failed: %v", idx, err)
		}
		if !bytes.Equal(orig, dec) {
			t.Fatalf("case %d: round-trip mismatch: got %x, want %x", idx, dec, orig)
		}
	}
}

func TestValidatePolyglotRejections(t *testing.T) {
	// 1. Reject peOffset < 0x5D
	smallPE := make([]byte, 256)
	smallPE[0], smallPE[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(smallPE[0x3c:0x40], 0x50)
	copy(smallPE[0x50:], []byte{'P', 'E', 0, 0})
	if err := validatePolyglot(smallPE, len(smallPE)); err == nil {
		t.Fatal("expected validatePolyglot to reject peOffset < 0x5D")
	}

	// Valid base
	valid := make([]byte, 256)
	valid[0], valid[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(valid[0x3c:0x40], 0x80)
	copy(valid[0x40:], htmlMetaNoembed)
	copy(valid[0x80:], []byte{'P', 'E', 0, 0})
	if err := validatePolyglot(valid, len(valid)); err != nil {
		t.Fatalf("expected valid polyglot to pass: %v", err)
	}

	// 2. Reject '<' in 0x00..0x3F
	badLT := append([]byte(nil), valid...)
	badLT[10] = '<'
	if err := validatePolyglot(badLT, len(badLT)); err == nil {
		t.Fatal("expected validatePolyglot to reject '<' in 0x00..0x3F")
	}

	// 3. Reject </noembed> variants in raw binary span
	for _, seq := range []string{"</noembed>", "</NOEMBED ", "</NoEmBeD/", "</noembed\t"} {
		badClose := append([]byte(nil), valid...)
		copy(badClose[0xA0:], seq)
		if err := validatePolyglot(badClose, len(badClose)); err == nil {
			t.Fatalf("expected validatePolyglot to reject %q in raw binary span", seq)
		}
	}
}

func TestPolyglotHtmlTokenizer(t *testing.T) {
	nextDir, err := findMohabbatNextDir()
	if err != nil {
		t.Fatalf("locate mohabbat-next: %v", err)
	}
	workDir := t.TempDir()
	hostExe := filepath.Join(workDir, "host.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(hostExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic host PE: %v", err)
	}

	writeAsset := func(name string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte("fixture-"+name), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		BrotLinuxX86_64:        writeAsset("brot-linux-x86_64"),
		BrotLinuxAarch64:       writeAsset("brot-linux-aarch64"),
		BrotAndroidAarch64:     writeAsset("brot-android-aarch64"),
		BrotDarwinX86_64:       writeAsset("brot-darwin-x86_64"),
		BrotDarwinAarch64:      writeAsset("brot-darwin-aarch64"),
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		PlatformLinuxX86_64:    writeAsset("platform-linux-x86_64"),
		PlatformLinuxAarch64:   writeAsset("platform-linux-aarch64"),
		PlatformDarwinX86_64:   writeAsset("platform-darwin-x86_64"),
		PlatformDarwinAarch64:  writeAsset("platform-darwin-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		BrainWasm:              writeAsset("brain.wasm"),
		KwemuWasm:              writeAsset("kwemu.wasm"),
		NodeStarterJs:          writeAsset("starter.js"),
		NodeZstdWasm:           writeAsset("zstd.wasm"),
	}

	outHtml := filepath.Join(workDir, "veg.html")
	templatesDir := filepath.Join(nextDir, "build", "templates")
	if err := assembleVegetable(hostExe, assets, templatesDir, outHtml); err != nil {
		t.Fatalf("assembleVegetable failed: %v", err)
	}

	raw, err := os.ReadFile(outHtml)
	if err != nil {
		t.Fatalf("read veg.html: %v", err)
	}

	z := xhtml.NewTokenizer(bytes.NewReader(raw))
	var tags []string
	var zText, pText string
	var curID string
	for {
		tt := z.Next()
		if tt == xhtml.ErrorToken {
			break
		}
		switch tt {
		case xhtml.StartTagToken:
			tn, hasAttr := z.TagName()
			name := string(tn)
			id := ""
			if hasAttr {
				for {
					k, v, more := z.TagAttr()
					if string(k) == "id" {
						id = string(v)
					}
					if !more {
						break
					}
				}
			}
			curID = id
			if id != "" {
				tags = append(tags, name+"#"+id)
			} else {
				tags = append(tags, name)
			}
		case xhtml.EndTagToken:
			tn, _ := z.TagName()
			tags = append(tags, "/"+string(tn))
			curID = ""
		case xhtml.TextToken:
			if curID == "z" {
				zText += string(z.Raw())
			} else if curID == "p" {
				pText += string(z.Raw())
			}
		}
	}

	wantTags := []string{"meta", "noembed", "/noembed", "noembed#z", "/noembed", "noembed#p", "/noembed", "script", "/script", "plaintext"}
	if strings.Join(tags, ",") != strings.Join(wantTags, ",") {
		t.Fatalf("HTML token sequence = %v, want %v", tags, wantTags)
	}
	zBytes, err := base64.StdEncoding.DecodeString(zText)
	if err != nil || string(zBytes) != "fixture-zstd.wasm" {
		t.Fatalf("noembed#z decoded = %q (err=%v), want fixture-zstd.wasm", string(zBytes), err)
	}
	pBytes, err := decodeBase122h([]byte(pText))
	if err != nil || len(pBytes) == 0 {
		t.Fatalf("noembed#p decode failed: %v", err)
	}
}

func TestZstdWasmNodeAndBrowserHtmlE2E(t *testing.T) {
	if _, err := exec.LookPath("zig"); err != nil {
		t.Skipf("zig not found: %v", err)
	}
	nextDir, err := findMohabbatNextDir()
	if err != nil {
		t.Fatalf("locate mohabbat-next: %v", err)
	}
	repoRoot := filepath.Dir(nextDir)
	demoWasm := filepath.Join(nextDir, ".build", "components", "demo-go.wasm")
	if _, err := os.Stat(demoWasm); err != nil {
		t.Skipf("demo-go.wasm not built (%s): %v", demoWasm, err)
	}
	browserHostJs := filepath.Join(repoRoot, "mohabbat", "washmhost", "js", "browser", "index.js")
	nodeHostJs := filepath.Join(repoRoot, "mohabbat", "washmhost", "js", "node", "index.js")
	templatesDir := filepath.Join(nextDir, "build", "templates")
	browserBootJs := filepath.Join(templatesDir, "browser-boot.js")

	workDir := t.TempDir()
	zstdWasmPath, err := buildZigZstdWasm(nextDir, workDir, false)
	if err != nil {
		t.Fatalf("buildZigZstdWasm failed: %v", err)
	}

	hostExe := filepath.Join(workDir, "host.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(hostExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic host PE: %v", err)
	}
	writeAsset := func(name string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte("fixture-"+name), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		BrotLinuxX86_64:        writeAsset("brot-linux-x86_64"),
		BrotLinuxAarch64:       writeAsset("brot-linux-aarch64"),
		BrotAndroidAarch64:     writeAsset("brot-android-aarch64"),
		BrotDarwinX86_64:       writeAsset("brot-darwin-x86_64"),
		BrotDarwinAarch64:      writeAsset("brot-darwin-aarch64"),
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64"),
		PlatformLinuxX86_64:    writeAsset("platform-linux-x86_64"),
		PlatformLinuxAarch64:   writeAsset("platform-linux-aarch64"),
		PlatformDarwinX86_64:   writeAsset("platform-darwin-x86_64"),
		PlatformDarwinAarch64:  writeAsset("platform-darwin-aarch64"),
		RuntimeX86_64:          writeAsset("runtime-x86_64"),
		RuntimeAarch64:         writeAsset("runtime-aarch64"),
		BrainWasm:              demoWasm,
		KwemuWasm:              writeAsset("kwemu.wasm"),
		NodeStarterJs:          filepath.Join(nextDir, "brot", "node", "starter.js"),
		NodeZstdWasm:           zstdWasmPath,
		WashmhostNodeJs:        nodeHostJs,
		WashmhostBrowserJs:     browserHostJs,
		BrowserBootJs:          browserBootJs,
	}

	outHtml := filepath.Join(workDir, "veg.html")
	if err := assembleVegetable(hostExe, assets, templatesDir, outHtml); err != nil {
		t.Fatalf("assembleVegetable failed: %v", err)
	}

	assembled, err := os.ReadFile(outHtml)
	if err != nil {
		t.Fatalf("read veg.html: %v", err)
	}
	trailers := assembled[len(assembled)-64:]
	starterOff := binary.LittleEndian.Uint64(trailers[0:8])
	starterLen := binary.LittleEndian.Uint64(trailers[8:16])
	zstdOff := binary.LittleEndian.Uint64(trailers[16:24])
	zstdLen := binary.LittleEndian.Uint64(trailers[24:32])
	poolOff := binary.LittleEndian.Uint64(trailers[40:48])
	poolLen := binary.LittleEndian.Uint64(trailers[48:56])

	if nodeBin, err := exec.LookPath("node"); err == nil {
		starterCopy := filepath.Join(workDir, "run-starter.mjs")
		if err := os.WriteFile(starterCopy, assembled[starterOff:starterOff+starterLen], 0o644); err != nil {
			t.Fatalf("write run-starter.mjs: %v", err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, nodeBin, starterCopy, outHtml,
			fmt.Sprintf("%d", poolOff), fmt.Sprintf("%d", poolLen),
			fmt.Sprintf("%d", zstdOff), fmt.Sprintf("%d", zstdLen))
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("Node starter.js E2E failed: %v\n%s", err, string(out))
		}
	}

	var browserBin string
	for _, cand := range []string{
		`C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`,
		`C:\Program Files\Google\Chrome\Application\chrome.exe`,
	} {
		if _, err := os.Stat(cand); err == nil {
			browserBin = cand
			break
		}
	}
	if browserBin != "" {
		fileURL := "file:///" + filepath.ToSlash(outHtml)
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, browserBin,
			"--headless=new", "--disable-gpu", "--no-sandbox",
			"--virtual-time-budget=3000", "--dump-dom", fileURL)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("headless browser E2E failed: %v\n%s", err, string(out))
		}
		dom := string(out)
		if strings.Contains(dom, "MZ=1;") {
			t.Fatalf("browser DOM still contains MZ=1; prefix after takeover:\n%s", dom)
		}
		if strings.Contains(dom, "<noembed") {
			t.Fatalf("browser DOM still contains <noembed> after takeover:\n%s", dom)
		}
		if !strings.Contains(dom, `<div id="term">`) {
			t.Fatalf("browser DOM missing #term after takeover:\n%s", dom)
		}
		if strings.Contains(dom, "Mohabbat HTML boot failed") {
			t.Fatalf("browser HTML boot failed:\n%s", dom)
		}
	}
}

