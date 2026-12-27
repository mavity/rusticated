package build

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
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
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("findMohabbatDir: %v", err)
	}
	templatesDir := filepath.Join(nextDir, "build", "templates")

	dosPath := filepath.Join(templatesDir, "dos_stub.txt.in")
	dosTmpl, err := template.ParseFiles(dosPath)
	if err != nil {
		t.Fatalf("parse dos_stub.txt.in: %v", err)
	}

	type DosData struct {
		BootstrapOffset int64
		BootstrapLength int64
	}
	var buf bytes.Buffer
	if err := dosTmpl.Execute(&buf, DosData{BootstrapOffset: 14973575, BootstrapLength: 4755}); err != nil {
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
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("findMohabbatDir: %v", err)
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

func TestAssembleRunnerInputDigestStamp(t *testing.T) {
	workDir := t.TempDir()
	runnerExe := filepath.Join(workDir, "runner-base.exe")
	host := make([]byte, 256)
	host[0], host[1] = 'M', 'Z'
	binary.LittleEndian.PutUint32(host[0x3c:0x40], 0x80)
	copy(host[0x80:], []byte{'P', 'E', 0, 0})
	if err := os.WriteFile(runnerExe, host, 0o644); err != nil {
		t.Fatalf("write synthetic runner PE: %v", err)
	}

	writeAsset := func(name, content string) string {
		t.Helper()
		p := filepath.Join(workDir, name)
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatalf("write fixture %s: %v", name, err)
		}
		return p
	}

	assets := AssemblyAssets{
		PlatformWindowsX86_64:  writeAsset("platform-windows-x86_64", "win-x64-v1"),
		PlatformWindowsAarch64: writeAsset("platform-windows-aarch64", "win-a64-v1"),
		RuntimeX86_64:          writeAsset("runtime-x86_64", "rt-x64-v1"),
		RuntimeAarch64:         writeAsset("runtime-aarch64", "rt-a64-v1"),
		KwemuWasm:              writeAsset("kwemu.wasm", "kwemu-v1"),
	}

	outExe := filepath.Join(workDir, "mohabbat-runner.exe")
	stampPath := outExe + ".inputs.sha256"

	// First assemble creates both output exe and input-digest stamp.
	if err := assembleRunner(runnerExe, assets, outExe); err != nil {
		t.Fatalf("initial assembleRunner failed: %v", err)
	}
	stamp1Bytes, err := os.ReadFile(stampPath)
	if err != nil {
		t.Fatalf("expected stamp file %s: %v", stampPath, err)
	}
	stamp1 := strings.TrimSpace(string(stamp1Bytes))
	if stamp1 == "" {
		t.Fatal("stamp file must not be empty")
	}
	info1, err := os.Stat(outExe)
	if err != nil {
		t.Fatalf("stat output runner: %v", err)
	}

	// Second assemble with identical inputs must skip rewriting outExe.
	markerTime := info1.ModTime().Add(-2 * time.Minute)
	if err := os.Chtimes(outExe, markerTime, markerTime); err != nil {
		t.Fatalf("set sentinel mtime: %v", err)
	}
	if err := assembleRunner(runnerExe, assets, outExe); err != nil {
		t.Fatalf("second assembleRunner failed: %v", err)
	}
	info2, err := os.Stat(outExe)
	if err != nil {
		t.Fatalf("stat output runner after skip: %v", err)
	}
	if !info2.ModTime().Equal(markerTime) {
		t.Fatalf("expected assembleRunner to skip rewrite when inputs unchanged (mtime changed %v -> %v)", markerTime, info2.ModTime())
	}

	// Changing a runner pool input must invalidate the stamp and rebuild.
	writeAsset("kwemu.wasm", "kwemu-v2")
	if err := assembleRunner(runnerExe, assets, outExe); err != nil {
		t.Fatalf("third assembleRunner after kwemu change failed: %v", err)
	}
	stamp2Bytes, err := os.ReadFile(stampPath)
	if err != nil {
		t.Fatalf("read updated stamp file: %v", err)
	}
	stamp2 := strings.TrimSpace(string(stamp2Bytes))
	if stamp2 == stamp1 {
		t.Fatalf("expected stamp to change after input edit, stayed %s", stamp1)
	}
	assembled, err := os.ReadFile(outExe)
	if err != nil {
		t.Fatalf("read rebuilt runner: %v", err)
	}
	if _, err := validatePE(assembled); err != nil {
		t.Fatalf("validate rebuilt runner PE: %v", err)
	}
	trailer := assembled[len(assembled)-24:]
	poolOffset := int(binary.LittleEndian.Uint64(trailer[0:8]))
	poolLength := int(binary.LittleEndian.Uint64(trailer[8:16]))
	dec, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatalf("create zstd reader: %v", err)
	}
	defer dec.Close()
	rawPool, err := dec.DecodeAll(assembled[poolOffset:poolOffset+poolLength], nil)
	if err != nil {
		t.Fatalf("decompress rebuilt runner pool: %v", err)
	}
	if !bytes.Contains(rawPool, []byte("kwemu-v2")) {
		t.Fatal("rebuilt runner pool does not contain updated kwemu-v2 payload")
	}
}

func TestAssembleVegetableNodeAndPlatformDispatch(t *testing.T) {
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("locate mohabbat: %v", err)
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
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("locate mohabbat: %v", err)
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

	wantTags := []string{"meta", "body", "noembed", "/noembed", "noembed#z", "/noembed", "noembed#p", "/noembed", "script", "/script", "plaintext"}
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
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("locate mohabbat: %v", err)
	}
	demoWasm := filepath.Join(nextDir, ".build", "components", "demo-go.wasm")
	if _, err := os.Stat(demoWasm); err != nil {
		t.Skipf("demo-go.wasm not built (%s): %v", demoWasm, err)
	}
	browserHostJs := filepath.Join(nextDir, "js", "browser", "index.js")
	nodeHostJs := filepath.Join(nextDir, "js", "node", "index.js")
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

	vendorXtermDir := filepath.Join(nextDir, "build", "vendor", "xterm")
	assets := AssemblyAssets{
		BrotLinuxX86_64:         writeAsset("brot-linux-x86_64"),
		BrotLinuxAarch64:        writeAsset("brot-linux-aarch64"),
		BrotDarwinX86_64:        writeAsset("brot-darwin-x86_64"),
		BrotDarwinAarch64:       writeAsset("brot-darwin-aarch64"),
		PlatformWindowsX86_64:   writeAsset("platform-windows-x86_64"),
		PlatformWindowsAarch64:  writeAsset("platform-windows-aarch64"),
		PlatformLinuxX86_64:     writeAsset("platform-linux-x86_64"),
		PlatformLinuxAarch64:    writeAsset("platform-linux-aarch64"),
		PlatformDarwinX86_64:    writeAsset("platform-darwin-x86_64"),
		PlatformDarwinAarch64:   writeAsset("platform-darwin-aarch64"),
		RuntimeX86_64:           writeAsset("runtime-x86_64"),
		RuntimeAarch64:          writeAsset("runtime-aarch64"),
		BrainWasm:               demoWasm,
		KwemuWasm:               writeAsset("kwemu.wasm"),
		NodeStarterJs:           filepath.Join(nextDir, "brot", "node", "starter.js"),
		NodeZstdWasm:            zstdWasmPath,
		WashmhostNodeJs:         nodeHostJs,
		WashmhostBrowserJs:      browserHostJs,
		BrowserBootJs:           browserBootJs,
		BrowserTerminalJs:       filepath.Join(templatesDir, "browser-terminal.js"),
		BrowserCrtJs:            filepath.Join(templatesDir, "browser-crt.js"),
		BrowserMountJs:          filepath.Join(templatesDir, "browser-mount.js"),
		XtermJs:                 filepath.Join(vendorXtermDir, "xterm.js"),
		XtermCss:                filepath.Join(vendorXtermDir, "xterm.css"),
		AddonFitJs:              filepath.Join(vendorXtermDir, "addon-fit.js"),
		AddonUnicodeGraphemesJs: filepath.Join(vendorXtermDir, "addon-unicode-graphemes.js"),
		AddonWebglJs:            filepath.Join(vendorXtermDir, "addon-webgl.js"),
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
		nodeBin, err := exec.LookPath("node")
		if err != nil {
			t.Skipf("node not found for CDP browser E2E: %v", err)
		}

		// Build a .tar.gz fixture and serve veg.html + test.tar.gz over local HTTP
		var tarGzBuf bytes.Buffer
		gzw := gzip.NewWriter(&tarGzBuf)
		tw := tar.NewWriter(gzw)
		content := []byte("from-http-tar-gz\n")
		if err := tw.WriteHeader(&tar.Header{
			Name: "hello.txt",
			Mode: 0o644,
			Size: int64(len(content)),
		}); err != nil {
			t.Fatalf("write tar header: %v", err)
		}
		if _, err := tw.Write(content); err != nil {
			t.Fatalf("write tar body: %v", err)
		}
		_ = tw.Close()
		_ = gzw.Close()

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/test.tar.gz" {
				w.Header().Set("Content-Type", "application/gzip")
				_, _ = w.Write(tarGzBuf.Bytes())
				return
			}
			if r.URL.Path == "/veg.html" {
				w.Header().Set("Content-Type", "text/html; charset=utf-8")
				_, _ = w.Write(assembled)
				return
			}
			http.NotFound(w, r)
		}))
		defer srv.Close()

		cdpScript := filepath.Join(workDir, "cdp_verify.mjs")
		cdpCode := `
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const browserBin = process.argv[2];
const userDataDir = process.argv[3];
const fileUrl = process.argv[4];
const httpUrl = process.argv[5];

const proc = spawn(browserBin, [
  '--headless=new', '--no-sandbox', '--disable-gpu',
  '--remote-debugging-port=0',
  '--user-data-dir=' + userDataDir,
  'about:blank'
], { stdio: ['ignore', 'pipe', 'pipe'] });

let wsUrl = null;
const startTime = Date.now();
while (!wsUrl && Date.now() - startTime < 15000) {
  await new Promise(r => setTimeout(r, 150));
  const portFile = path.join(userDataDir, 'DevToolsActivePort');
  if (fs.existsSync(portFile)) {
    const lines = fs.readFileSync(portFile, 'utf8').trim().split(/\r?\n/);
    if (lines[0]) {
      const resp = await fetch('http://127.0.0.1:' + lines[0] + '/json/list');
      const list = await resp.json();
      const page = list.find(x => x.type === 'page');
      if (page) wsUrl = page.webSocketDebuggerUrl;
    }
  }
}
if (!wsUrl) { proc.kill(); throw new Error('Timed out waiting for CDP'); }

const ws = new WebSocket(wsUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let seq = 1;
const pending = new Map();
const errors = [];
ws.onmessage = (ev) => {
  const msg = JSON.parse(ev.data);
  if (msg.id && pending.has(msg.id)) {
    const { res, rej } = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) rej(new Error(msg.error.message));
    else res(msg.result);
  } else if (msg.method === 'Runtime.exceptionThrown') {
    errors.push('exceptionThrown: ' + JSON.stringify(msg.params.exceptionDetails));
  } else if (msg.method === 'Runtime.consoleAPICalled' && msg.params.type === 'error') {
    errors.push('console.error: ' + JSON.stringify(msg.params.args));
  }
};
const cdp = (method, params = {}) => new Promise((res, rej) => {
  const id = seq++;
  pending.set(id, { res, rej });
  ws.send(JSON.stringify({ id, method, params }));
});
await cdp('Page.enable');
await cdp('Runtime.enable');

async function evalJs(expression) {
  const r = await cdp('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error('eval error: ' + JSON.stringify(r.exceptionDetails));
  return r.result ? r.result.value : undefined;
}

async function runPageCheck(url, expectFlat) {
  errors.length = 0;
  await cdp('Page.navigate', { url });
  let ready = null;
  for (let i = 0; i < 60; i++) {
    await new Promise(r => setTimeout(r, 250));
    ready = await evalJs('(() => {' +
      'const m = window.__kabibiMountedBrowser;' +
      'if (!m || !m.term) return null;' +
      'const buf = m.term.buffer.active;' +
      'const lines = [];' +
      'for (let y = 0; y < buf.length; y++) {' +
      '  const l = buf.getLine(y);' +
      '  if (l) { const t = l.translateToString(true); if (t) lines.push(t); }' +
      '}' +
      'const text = lines.join("\\n");' +
      'if (!text.includes("Calling stat on .")) return null;' +
      'return {' +
      '  compatMode: document.compatMode,' +
      '  hasMz: document.body.innerHTML.includes("MZ=1;"),' +
      '  hasNoembed: document.body.innerHTML.includes("<noembed"),' +
      '  hasXterm: Boolean(document.querySelector(".xterm")),' +
      '  mode: m.mode,' +
      '  consumedStdin: m.host && m.host.hasConsumedStdin ? m.host.hasConsumedStdin() : null,' +
      '  text' +
      '};' +
    '})()');
    if (ready) break;
  }
  if (!ready) {
    const bodyHtml = await evalJs('document.body ? document.body.innerHTML.slice(0, 600) : ""');
    throw new Error('Timed out waiting for xterm output on ' + url + '; errors=' + JSON.stringify(errors) + '; body=' + bodyHtml);
  }
  if (errors.length > 0) throw new Error('Browser console/runtime errors on ' + url + ': ' + JSON.stringify(errors));
  if (ready.compatMode !== 'CSS1Compat') throw new Error('Expected CSS1Compat, got ' + ready.compatMode);
  if (ready.hasMz || ready.hasNoembed) throw new Error('Polyglot preamble still in DOM');
  if (!ready.hasXterm) throw new Error('.xterm not mounted');
  if (expectFlat && ready.mode !== 'default') throw new Error('Expected flat mode default, got ' + ready.mode);
  if (ready.consumedStdin !== false) throw new Error('Expected consumedStdin=false for demo-go, got ' + ready.consumedStdin);
  return ready;
}

try {
  await runPageCheck(fileUrl, false);
  await runPageCheck(httpUrl, true);
  const mountedTxt = await evalJs('(async () => {' +
    'const m = window.__kabibiMountedBrowser;' +
    'const ent = await m.host.getFS().getEntry("/work/hello.txt");' +
    'return ent ? new TextDecoder().decode(ent.content) : null;' +
  '})()');
  if (mountedTxt !== 'from-http-tar-gz\n') {
    throw new Error('Expected /work/hello.txt content from ?mount=, got ' + JSON.stringify(mountedTxt));
  }
  console.log('CDP_E2E_OK');
} finally {
  try { await cdp('Browser.close'); } catch (_) {}
  ws.close();
  if (proc.exitCode === null) {
    const exited = new Promise((resolve) => proc.once('exit', resolve));
    proc.kill();
    await Promise.race([exited, new Promise((resolve) => setTimeout(resolve, 3000))]);
  }
  await new Promise((resolve) => setTimeout(resolve, 500));
}
`
		if err := os.WriteFile(cdpScript, []byte(cdpCode), 0o644); err != nil {
			t.Fatalf("write cdp_verify.mjs: %v", err)
		}
		userDataDir := filepath.Join(workDir, "cdp-profile")
		fileURL := "file:///" + filepath.ToSlash(outHtml)
		httpURL := fmt.Sprintf("%s/veg.html?flat&verbose&name=world&_=pos1&mount=/work:%s/test.tar.gz", srv.URL, srv.URL)

		ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, nodeBin, cdpScript, browserBin, userDataDir, fileURL, httpURL)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("CDP browser E2E failed: %v\n%s", err, string(out))
		}
		if !strings.Contains(string(out), "CDP_E2E_OK") {
			t.Fatalf("CDP browser E2E did not report CDP_E2E_OK:\n%s", string(out))
		}
	}
}

func TestReadAppDefaultMounts(t *testing.T) {
	goDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(goDir, "go.mod"), []byte("module demo\n\n// mohabbat:default_mounts=python, node\n\ngo 1.27.1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	goMounts, err := readAppDefaultMounts(goDir)
	if err != nil {
		t.Fatalf("readAppDefaultMounts(goDir): %v", err)
	}
	if strings.Join(goMounts, ",") != "python,node" {
		t.Fatalf("goMounts = %v, want [python node]", goMounts)
	}

	rustDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(rustDir, "Cargo.toml"), []byte("[package]\nname = \"demo\"\n\n[package.metadata.mohabbat]\ndefault_mounts = [\"zig\", \"python\"]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	rustMounts, err := readAppDefaultMounts(rustDir)
	if err != nil {
		t.Fatalf("readAppDefaultMounts(rustDir): %v", err)
	}
	if strings.Join(rustMounts, ",") != "zig,python" {
		t.Fatalf("rustMounts = %v, want [zig python]", rustMounts)
	}

	emptyDir := t.TempDir()
	none, err := readAppDefaultMounts(emptyDir)
	if err != nil || len(none) != 0 {
		t.Fatalf("emptyDir = (%v, %v), want empty", none, err)
	}
}

func TestReadAppWebDefaultMounts(t *testing.T) {
	goDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(goDir, "go.mod"), []byte("module demo\n\n// mohabbat:web_default_mounts=zig, go, rust\n\ngo 1.27.1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	allMounts, err := readAppDefaultMounts(goDir)
	if err != nil || len(allMounts) != 0 {
		t.Fatalf("readAppDefaultMounts(goDir) = (%v, %v), want empty", allMounts, err)
	}
	webMounts, err := readAppWebDefaultMounts(goDir)
	if err != nil {
		t.Fatalf("readAppWebDefaultMounts(goDir): %v", err)
	}
	if strings.Join(webMounts, ",") != "zig,go,rust" {
		t.Fatalf("webMounts = %v, want [zig go rust]", webMounts)
	}

	rustDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(rustDir, "Cargo.toml"), []byte("[package]\nname = \"demo\"\n\n[package.metadata.mohabbat]\nweb_default_mounts = [\"python\", \"node\"]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	allRust, err := readAppDefaultMounts(rustDir)
	if err != nil || len(allRust) != 0 {
		t.Fatalf("readAppDefaultMounts(rustDir) = (%v, %v), want empty", allRust, err)
	}
	webRust, err := readAppWebDefaultMounts(rustDir)
	if err != nil {
		t.Fatalf("readAppWebDefaultMounts(rustDir): %v", err)
	}
	if strings.Join(webRust, ",") != "python,node" {
		t.Fatalf("webRust = %v, want [python node]", webRust)
	}
}

func TestFilterShallowEntriesFollowsPathSymlinks(t *testing.T) {
	def, ok := getShallowToolchainDef("python")
	if !ok {
		t.Fatal("missing python shallow toolchain def")
	}
	all := map[string]ShallowEntry{
		"/usr/bin/python3": {
			Path: "/usr/bin/python3",
			Kind: 3,
			Mode: 0o777,
			Link: "../lib/python3/bin/python3-real",
		},
		"/usr/lib/python3/bin/python3-real": {
			Path: "/usr/lib/python3/bin/python3-real",
			Kind: 1,
			Mode: 0o755,
			Size: 42,
		},
		"/usr/share/doc/unrelated.txt": {
			Path: "/usr/share/doc/unrelated.txt",
			Kind: 1,
			Mode: 0o644,
			Size: 10,
		},
	}
	filtered := filterShallowEntries(all, def)
	got := map[string]ShallowEntry{}
	for _, e := range filtered {
		got[e.Path] = e
	}
	if _, ok := got["/usr/bin/python3"]; !ok {
		t.Fatal("expected /usr/bin/python3 in shallow entries")
	}
	if _, ok := got["/usr/lib/python3/bin/python3-real"]; !ok {
		t.Fatal("expected symlink target /usr/lib/python3/bin/python3-real in shallow entries")
	}
	if _, ok := got["/usr/share/doc/unrelated.txt"]; ok {
		t.Fatal("did not expect unrelated /usr/share/doc/unrelated.txt in shallow entries")
	}
}

func TestZstdWasmMemoryFootprint(t *testing.T) {
	if _, err := exec.LookPath("zig"); err != nil {
		t.Skipf("zig not found: %v", err)
	}
	if _, err := exec.LookPath("node"); err != nil {
		t.Skipf("node not found: %v", err)
	}
	nextDir, err := findMohabbatDir()
	if err != nil {
		t.Fatalf("locate mohabbat: %v", err)
	}

	workDir := t.TempDir()
	zstdWasmPath, err := buildZigZstdWasm(nextDir, workDir, false)
	if err != nil {
		t.Fatalf("buildZigZstdWasm failed: %v", err)
	}

	// Build a ~20.1 MiB pool (incompressible-ish mix + boot script) that previously
	// caused wasm_allocator to allocate 64 MiB + 32 MiB = 96 MiB for output alone.
	payload := make([]byte, 20*1024*1024+123456)
	var x uint32 = 0x12345678
	for i := range payload {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		if i%4 == 0 {
			payload[i] = byte(x)
		}
	}
	bootJs := []byte("globalThis.__bootOk=true;")
	compressed, err := encodeSharedPool([]poolItem{
		{name: "browser-boot.js", override: bootJs},
		{name: "brain.wasm", override: payload},
	})
	if err != nil {
		t.Fatalf("encodeSharedPool failed: %v", err)
	}
	rawPoolLen := 16 + 2*40 + len(bootJs) + len(payload)
	encoded := encodeBase122h(compressed)
	encodedPath := filepath.Join(workDir, "pool.b122h")
	if err := os.WriteFile(encodedPath, encoded, 0o644); err != nil {
		t.Fatalf("write encoded pool: %v", err)
	}

	script := `
const fs = require('fs');
(async () => {
  const z = fs.readFileSync(process.argv[1]);
  const pStr = fs.readFileSync(process.argv[2], 'utf8');
  const attrLen = Buffer.byteLength(pStr, 'utf8');
  let inst;
  const res = await WebAssembly.instantiate(z, {
    env: {
      js_eval: (ptr, len) => {
        const s = new TextDecoder().decode(new Uint8Array(inst.exports.memory.buffer, ptr >>> 0, len >>> 0));
        (0, eval)(s);
      }
    }
  });
  inst = res.instance;
  const inPtr = inst.exports.zstd_alloc(attrLen) >>> 0;
  if (!inPtr) throw new Error('zstd_alloc failed');
  const enc = new TextEncoder().encodeInto(pStr, new Uint8Array(inst.exports.memory.buffer, inPtr, attrLen));
  if (enc.read !== pStr.length || enc.written !== attrLen) throw new Error('encodeInto mismatch');
  const rc = inst.exports.browser_boot(inPtr, enc.written);
  const memBytes = inst.exports.memory.buffer.byteLength;
  const poolLen = inst.exports.pool_len() >>> 0;
  console.log(JSON.stringify({ rc, memBytes, poolLen, bootOk: Boolean(globalThis.__bootOk) }));
})().catch((e) => { console.error(e); process.exit(1); });
`
	cmd := exec.Command("node", "-e", script, zstdWasmPath, encodedPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node zstd.wasm footprint check failed: %v\n%s", err, out)
	}
	var res struct {
		RC       int  `json:"rc"`
		MemBytes int  `json:"memBytes"`
		PoolLen  int  `json:"poolLen"`
		BootOk   bool `json:"bootOk"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(out), &res); err != nil {
		t.Fatalf("parse node output %q: %v", out, err)
	}
	if res.RC != 0 || !res.BootOk || res.PoolLen != rawPoolLen {
		t.Fatalf("unexpected boot result: %+v (want rc=0, bootOk=true, poolLen=%d)", res, rawPoolLen)
	}
	maxExpected := len(encoded) + rawPoolLen + 3*1024*1024
	t.Logf("zstd.wasm peak linear memory: %.2f MiB (encoded=%.2f MiB, pool=%.2f MiB, limit=%.2f MiB)",
		float64(res.MemBytes)/(1024*1024),
		float64(len(encoded))/(1024*1024),
		float64(rawPoolLen)/(1024*1024),
		float64(maxExpected)/(1024*1024))
	if res.MemBytes > maxExpected {
		t.Fatalf("zstd.wasm memory blowup: got %d bytes, want <= %d bytes", res.MemBytes, maxExpected)
	}
}




