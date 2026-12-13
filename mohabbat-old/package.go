package mohabbat

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/klauspost/compress/zstd"
)

// assembleVegetable reads built artifacts and packages them into a vegetable .bat file.
func assembleVegetable(ws, brainPath, buildDir, outputPath string) error {
	fmt.Printf("🍆  Reading brain payload: %s\n", brainPath)
	brainBytes, err := os.ReadFile(brainPath)
	if err != nil {
		return fmt.Errorf("cannot read brain %s: %w", brainPath, err)
	}
	type artifacts struct {
		brot, washmhost []byte
	}
	per := make([]artifacts, len(slots))
	for i, s := range slots {
		if !shouldBuildSlot(s) {
			fmt.Printf("🍆    %s: disabled for this host\n", s.name)
			continue
		}
		brotData, err := os.ReadFile(brotPath(buildDir, s))
		if err != nil {
			return fmt.Errorf("read brot for %s: %w", s.name, err)
		}
		wh, err := os.ReadFile(washmhostPath(buildDir, s))
		if err != nil {
			return fmt.Errorf("read washmhost for %s: %w", s.name, err)
		}
		per[i] = artifacts{brot: brotData, washmhost: wh}
		fmt.Printf("🍆    %s: brot=%s washmhost=%s\n", s.name, formatSize(int64(len(brotData))), formatSize(int64(len(wh))))
	}

	type nodePtyArtifact struct {
		name string
		file string
	}
	nodePtyArtifacts := []nodePtyArtifact{
		{name: "linux-x64", file: "nodepty-linux-x64.node"},
		{name: "linux-arm64", file: "nodepty-linux-arm64.node"},
		{name: "darwin-arm64", file: "nodepty-darwin-arm64.node"},
		{name: "win32-x64", file: "nodepty-win32-x64.node"},
		{name: "win32-arm64", file: "nodepty-win32-arm64.node"},
	}
	nodePtyBytes := make(map[string][]byte, len(nodePtyArtifacts))
	for _, artifact := range nodePtyArtifacts {
		data, err := os.ReadFile(filepath.Join(buildDir, artifact.file))
		if err != nil {
			return fmt.Errorf("read Node PTY addon %s: %w", artifact.name, err)
		}
		nodePtyBytes[artifact.name] = data
	}

	// Assemble pool: washmhost variants, Node PTY addons, then payload.
	pool := &bytes.Buffer{}
	whOffsets := make([]uint64, len(slots))
	whLens := make([]uint64, len(slots))
	for i := range slots {
		whOffsets[i] = uint64(pool.Len())
		whLens[i] = uint64(len(per[i].washmhost))
		pool.Write(per[i].washmhost)
	}
	nodePtyOffsets := make(map[string][2]uint64, len(nodePtyArtifacts))
	for _, artifact := range nodePtyArtifacts {
		data := nodePtyBytes[artifact.name]
		nodePtyOffsets[artifact.name] = [2]uint64{uint64(pool.Len()), uint64(len(data))}
		pool.Write(data)
	}
	var kwemuOffset, kwemuLen uint64
	isKabibi := strings.EqualFold(filepath.Base(outputPath), "kabibi.bat") ||
		strings.EqualFold(filepath.Base(brainPath), "kabibi.wasm")
	if isKabibi {
		kwemuPath := filepath.Join(ws, "mohabbat", "kwemu", "zig-out", "bin", "kwemu.wasm")
		kwemuBytes, err := os.ReadFile(kwemuPath)
		if err != nil {
			return fmt.Errorf("read embedded kwemu.wasm %s: %w", kwemuPath, err)
		}
		kwemuOffset = uint64(pool.Len())
		kwemuLen = uint64(len(kwemuBytes))
		pool.Write(kwemuBytes)
		fmt.Printf("🍆    kwemu: %s bytes (embedded in %s)\n", formatSize(int64(kwemuLen)), filepath.Base(outputPath))
	}
	payloadOffset := uint64(pool.Len())
	payloadLen := uint64(len(brainBytes))
	pool.Write(brainBytes)
	var nodePtyLiteral strings.Builder
	nodePtyLiteral.WriteByte('{')
	for _, artifact := range nodePtyArtifacts {
		location := nodePtyOffsets[artifact.name]
		fmt.Fprintf(&nodePtyLiteral, "%q:[%d,%d],", artifact.name, location[0], location[1])
	}
	nodePtyLiteral.WriteByte('}')

	// Zstd compress with maximum compression settings.
	compressed := &bytes.Buffer{}
	zw, err := zstd.NewWriter(compressed, zstd.WithEncoderLevel(zstd.SpeedBestCompression))
	if err != nil {
		return fmt.Errorf("zstd init: %w", err)
	}
	if _, err := zw.Write(pool.Bytes()); err != nil {
		return fmt.Errorf("zstd write: %w", err)
	}
	if err := zw.Close(); err != nil {
		return fmt.Errorf("zstd close: %w", err)
	}
	poolLen := uint64(compressed.Len())
	fmt.Printf("🍆  Pool: raw=%s compressed=%s\n", formatSize(int64(pool.Len())), formatSize(int64(poolLen)))

	idx := map[string]int{}
	for i, s := range slots {
		idx[s.name] = i
	}
	nodeIdx := idx["node"]

	var rawStarter string
	var brotliWasmBytes []byte
	if len(per[nodeIdx].brot) > 0 {
		wasmMagic := []byte{0x00, 0x61, 0x73, 0x6d}
		widx := bytes.Index(per[nodeIdx].brot, wasmMagic)
		if widx != -1 {
			rawStarter = string(per[nodeIdx].brot[:widx])
			brotliWasmBytes = per[nodeIdx].brot[widx:]
		}
	}

	lengths := make([]int, len(slots))
	for i := range slots {
		lengths[i] = len(per[i].brot)
	}
	offsets := make([]int, len(slots))

	zoneA := ""
	for retries := 0; retries < 8; retries++ {
		if rawStarter != "" {
			s := rawStarter
			s = strings.ReplaceAll(s, "\"{{NODE_POOL_LEN}}\"", fmt.Sprintf("%-17d", poolLen))
			s = strings.ReplaceAll(s, "\"{{NODE_WASHMHOST_OFF}}\"", fmt.Sprintf("%-23d", whOffsets[nodeIdx]))
			s = strings.ReplaceAll(s, "\"{{NODE_WASHMHOST_LEN}}\"", fmt.Sprintf("%-23d", whLens[nodeIdx]))
			s = strings.ReplaceAll(s, "\"{{NODE_PAYLOAD_OFF}}\"", fmt.Sprintf("%-21d", payloadOffset))
			s = strings.ReplaceAll(s, "\"{{NODE_PAYLOAD_LEN}}\"", fmt.Sprintf("%-21d", payloadLen))
			s = strings.ReplaceAll(s, "\"{{NODE_KWEMU_OFF}}\"", fmt.Sprintf("%-19d", kwemuOffset))
			s = strings.ReplaceAll(s, "\"{{NODE_KWEMU_LEN}}\"", fmt.Sprintf("%-19d", kwemuLen))
			s = strings.ReplaceAll(s, "{{NODE_PTY_ARTIFACTS}}", nodePtyLiteral.String())

			dummyS := s
			dummyS = strings.ReplaceAll(dummyS, "\"{{NODE_WASM_OFF}}\"", "01234567890123456")
			dummyS = strings.ReplaceAll(dummyS, "\"{{NODE_WASM_LEN}}\"", "01234567890123456")
			jsLen := len(dummyS)

			wasmOff := offsets[nodeIdx] + jsLen
			wasmLen := len(brotliWasmBytes)
			s = strings.ReplaceAll(s, "\"{{NODE_WASM_OFF}}\"", fmt.Sprintf("%-17d", wasmOff))
			s = strings.ReplaceAll(s, "\"{{NODE_WASM_LEN}}\"", fmt.Sprintf("%-17d", wasmLen))

			per[nodeIdx].brot = append([]byte(s), brotliWasmBytes...)
			lengths[nodeIdx] = len(per[nodeIdx].brot)
			slots[nodeIdx].jsTextLen = len(s)
		}

		zoneA = buildZoneA(offsets, lengths, slots[nodeIdx].jsTextLen, poolLen, whOffsets, whLens, payloadOffset, payloadLen, kwemuOffset, kwemuLen)
		next := len(zoneA)
		newOffsets := make([]int, len(slots))
		for i := range slots {
			newOffsets[i] = next
			next += lengths[i]
		}
		stable := true
		for i := range slots {
			if newOffsets[i] != offsets[i] {
				stable = false
				break
			}
		}
		offsets = newOffsets
		if stable {
			// One final update of node payload to lock in correct absolute wasm offsets
			if rawStarter != "" {
				s := rawStarter
				s = strings.ReplaceAll(s, "\"{{NODE_POOL_LEN}}\"", fmt.Sprintf("%-17d", poolLen))
				s = strings.ReplaceAll(s, "\"{{NODE_WASHMHOST_OFF}}\"", fmt.Sprintf("%-23d", whOffsets[nodeIdx]))
				s = strings.ReplaceAll(s, "\"{{NODE_WASHMHOST_LEN}}\"", fmt.Sprintf("%-23d", whLens[nodeIdx]))
				s = strings.ReplaceAll(s, "\"{{NODE_PAYLOAD_OFF}}\"", fmt.Sprintf("%-21d", payloadOffset))
				s = strings.ReplaceAll(s, "\"{{NODE_PAYLOAD_LEN}}\"", fmt.Sprintf("%-21d", payloadLen))
				s = strings.ReplaceAll(s, "\"{{NODE_KWEMU_OFF}}\"", fmt.Sprintf("%-19d", kwemuOffset))
				s = strings.ReplaceAll(s, "\"{{NODE_KWEMU_LEN}}\"", fmt.Sprintf("%-19d", kwemuLen))
				s = strings.ReplaceAll(s, "{{NODE_PTY_ARTIFACTS}}", nodePtyLiteral.String())

				dummyS := s
				dummyS = strings.ReplaceAll(dummyS, "\"{{NODE_WASM_OFF}}\"", "01234567890123456")
				dummyS = strings.ReplaceAll(dummyS, "\"{{NODE_WASM_LEN}}\"", "01234567890123456")
				jsLen := len(dummyS)

				wasmOff := offsets[nodeIdx] + jsLen
				wasmLen := len(brotliWasmBytes)
				s = strings.ReplaceAll(s, "\"{{NODE_WASM_OFF}}\"", fmt.Sprintf("%-17d", wasmOff))
				s = strings.ReplaceAll(s, "\"{{NODE_WASM_LEN}}\"", fmt.Sprintf("%-17d", wasmLen))

				per[nodeIdx].brot = append([]byte(s), brotliWasmBytes...)
				slots[nodeIdx].jsTextLen = len(s)
			}
			zoneA = buildZoneA(offsets, lengths, slots[nodeIdx].jsTextLen, poolLen, whOffsets, whLens, payloadOffset, payloadLen, kwemuOffset, kwemuLen)
			break
		}
	}

	outFile, err := os.Create(outputPath)
	if err != nil {
		return fmt.Errorf("create output %s: %w", outputPath, err)
	}
	defer outFile.Close()
	_, _ = outFile.WriteString(zoneA)
	for i := range slots {
		_, _ = outFile.Write(per[i].brot)
	}
	_, _ = outFile.Write(compressed.Bytes())
	if runtime.GOOS != "windows" {
		if err := os.Chmod(outputPath, 0o755); err != nil {
			return fmt.Errorf("chmod %s: %w", outputPath, err)
		}
	}
	totalZoneB := 0
	for _, n := range lengths {
		totalZoneB += n
	}
	fmt.Printf("🍆  zone_a=%s zone_b=%s pool=%s\n", formatSize(int64(len(zoneA))), formatSize(int64(totalZoneB)), formatSize(int64(poolLen)))
	fmt.Printf("🍆  Wrote %s (%s bytes)\n", outputPath, formatSize(int64(len(zoneA)+totalZoneB+int(poolLen))))
	return nil
}

// buildZoneA produces the polyglot script header for Modern Four.
func buildZoneA(offsets, lengths []int, nodeJsLen int, poolLen uint64, whOffsets, whLens []uint64, payloadOffset, payloadLen, kwemuOffset, kwemuLen uint64) string {
	const tmplPOSIX = `# 2>nul || @echo off & @goto :_MOHABBAT_WIN_START_
:; ME="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || printf "%s" "$0")"; S_OFF=0; S_LEN=0; W_OFF=0; W_LEN=0
:; P_LEN="{{POOL_LEN}}"; PLD_OFF="{{PAYLOAD_OFF}}"; PLD_LEN="{{PAYLOAD_LEN}}"; KWEMU_OFF="{{KWEMU_OFF}}"; KWEMU_LEN="{{KWEMU_LEN}}"
:; MOHABBAT_VERBOSE="${MOHABBAT_VERBOSE:-0}"
:; for ARG in "$@"; do
:;   if [ "$ARG" = "-v" ] || [ "$ARG" = "--verbose" ]; then MOHABBAT_VERBOSE=1; fi
:; done
:; export MOHABBAT_VERBOSE
:; vlog() { if [ "$MOHABBAT_VERBOSE" = "1" ]; then printf '[mohabbat:sh] %s\n' "$*" >&2; fi; }
:; if [ "$MOHABBAT_VERBOSE" = "1" ]; then vlog "entry: $(uname -s 2>/dev/null)/$(uname -m 2>/dev/null) argc=$#"; fi
:; PLATFORM_OVERRIDE=""
:; ARG_COUNT=$#
:; while [ $ARG_COUNT -gt 0 ]; do
:;   if [ "$1" = "--platform" ] && [ $ARG_COUNT -ge 2 ]; then
:;     shift; PLATFORM_OVERRIDE="$1"; shift; ARG_COUNT=$((ARG_COUNT - 2))
:;   else
:;     ARG="$1"; shift; set -- "$@" "$ARG"; ARG_COUNT=$((ARG_COUNT - 1))
:;   fi
:; done
:; if [ -n "$PLATFORM_OVERRIDE" ]; then
:;   if [ "$PLATFORM_OVERRIDE" = "node" ] || [ "$PLATFORM_OVERRIDE" = "linux-amd64" ] || [ "$PLATFORM_OVERRIDE" = "linux-arm64" ] || [ "$PLATFORM_OVERRIDE" = "linux-arm32" ] || [ "$PLATFORM_OVERRIDE" = "darwin-arm64" ] || [ "$PLATFORM_OVERRIDE" = "windows-amd64" ] || [ "$PLATFORM_OVERRIDE" = "windows-arm64" ]; then
:;     RESOLVED_PLATFORM="$PLATFORM_OVERRIDE"
:;   elif [ "$PLATFORM_OVERRIDE" = "amd64" ] || [ "$PLATFORM_OVERRIDE" = "x64" ]; then
:;     if [ "$(uname -m)-$(uname -s)" = "x86_64-Linux" ] || [ "$(uname -m)-$(uname -s)" = "aarch64-Linux" ]; then
:;       RESOLVED_PLATFORM="linux-amd64"
:;     elif [ "$(uname -m)-$(uname -s)" = "arm64-Darwin" ]; then
:;       RESOLVED_PLATFORM="darwin-amd64"
:;     else
:;       RESOLVED_PLATFORM="$PLATFORM_OVERRIDE"
:;     fi
:;   elif [ "$PLATFORM_OVERRIDE" = "arm64" ]; then
:;     if [ "$(uname -m)-$(uname -s)" = "x86_64-Linux" ] || [ "$(uname -m)-$(uname -s)" = "aarch64-Linux" ]; then
:;       RESOLVED_PLATFORM="linux-arm64"
:;     elif [ "$(uname -m)-$(uname -s)" = "arm64-Darwin" ]; then
:;       RESOLVED_PLATFORM="darwin-arm64"
:;     else
:;       RESOLVED_PLATFORM="$PLATFORM_OVERRIDE"
:;     fi
:;   else
:;     echo "❌ Invalid --platform: '$PLATFORM_OVERRIDE'" >&2
:;     echo "Available: node, linux-amd64, linux-arm64, linux-arm32, darwin-arm64, windows-amd64, windows-arm64, amd64, arm64" >&2
:;     exit 1
:;   fi
:;   if [ "$RESOLVED_PLATFORM" = "node" ]; then
:;     USE_NODE=1
:;     S_LEN=0
:;   elif [ "$RESOLVED_PLATFORM" = "linux-amd64" ]; then
:;     S_OFF={{LINUX_AMD_OFF}}; S_LEN={{LINUX_AMD_LEN}}; W_OFF={{LINUX_AMD_W_OFF}}; W_LEN={{LINUX_AMD_W_LEN}}
:;   elif [ "$RESOLVED_PLATFORM" = "linux-arm64" ]; then
:;     S_OFF={{LINUX_ARM_OFF}}; S_LEN={{LINUX_ARM_LEN}}; W_OFF={{LINUX_ARM_W_OFF}}; W_LEN={{LINUX_ARM_W_LEN}}
:;   elif [ "$RESOLVED_PLATFORM" = "linux-arm32" ]; then
:;     S_OFF={{LINUX_ARM32_OFF}}; S_LEN={{LINUX_ARM32_LEN}}; W_OFF={{LINUX_ARM32_W_OFF}}; W_LEN={{LINUX_ARM32_W_LEN}}
:;   elif [ "$RESOLVED_PLATFORM" = "darwin-arm64" ]; then
:;     S_OFF={{DARWIN_ARM_OFF}}; S_LEN={{DARWIN_ARM_LEN}}; W_OFF={{DARWIN_ARM_W_OFF}}; W_LEN={{DARWIN_ARM_W_LEN}}
:;   elif [ "$RESOLVED_PLATFORM" = "windows-amd64" ]; then
:;     S_OFF={{WIN_AMD_OFF}}; S_LEN={{WIN_AMD_LEN}}; W_OFF={{WIN_AMD_W_OFF}}; W_LEN={{WIN_AMD_W_LEN}}
:;   elif [ "$RESOLVED_PLATFORM" = "windows-arm64" ]; then
:;     S_OFF={{WIN_ARM_OFF}}; S_LEN={{WIN_ARM_LEN}}; W_OFF={{WIN_ARM_W_OFF}}; W_LEN={{WIN_ARM_W_LEN}}
:;   else
:;     echo "❌ Invalid --platform: '$PLATFORM_OVERRIDE'" >&2
:;     echo "Available: node, linux-amd64, linux-arm64, linux-arm32, darwin-arm64, windows-amd64, windows-arm64, amd64, arm64" >&2
:;     exit 1
:;   fi
:;   [ "$S_LEN" = "0" ] && [ "$RESOLVED_PLATFORM" != "node" ] && { echo "❌ Platform '$RESOLVED_PLATFORM' is not included in this vegetable" >&2; exit 1; }
:; else
:;   UNAME_PAIR="$(uname -m)-$(uname -s)"
:;   if [ "$UNAME_PAIR" = "x86_64-Linux" ]; then
:;     S_OFF={{LINUX_AMD_OFF}}; S_LEN={{LINUX_AMD_LEN}}; W_OFF={{LINUX_AMD_W_OFF}}; W_LEN={{LINUX_AMD_W_LEN}}
:;   elif [ "$UNAME_PAIR" = "aarch64-Linux" ]; then
:;     S_OFF={{LINUX_ARM_OFF}}; S_LEN={{LINUX_ARM_LEN}}; W_OFF={{LINUX_ARM_W_OFF}}; W_LEN={{LINUX_ARM_W_LEN}}
:;   elif [ "$UNAME_PAIR" = "arm64-Darwin" ]; then
:;     S_OFF={{DARWIN_ARM_OFF}}; S_LEN={{DARWIN_ARM_LEN}}; W_OFF={{DARWIN_ARM_W_OFF}}; W_LEN={{DARWIN_ARM_W_LEN}}
:;   elif [ "${UNAME_PAIR#armv}" != "$UNAME_PAIR" ] && [ "${UNAME_PAIR%-Linux}" != "$UNAME_PAIR" ]; then
:;     S_OFF={{LINUX_ARM32_OFF}}; S_LEN={{LINUX_ARM32_LEN}}; W_OFF={{LINUX_ARM32_W_OFF}}; W_LEN={{LINUX_ARM32_W_LEN}}
:;   fi
:; fi
:; vlog "platform: ${RESOLVED_PLATFORM:-auto} brot=$S_OFF+$S_LEN host=$W_OFF+$W_LEN pool=$P_LEN payload=$PLD_OFF+$PLD_LEN"
:; USE_NODE=0
:; [ -n "$MOHABBAT_USE_NODE" ] && USE_NODE=1
:; [ "$S_LEN" = "0" ] && USE_NODE=1
:; if [ "$USE_NODE" = "1" ]; then
:;   find_node() {
:;     command -v node >/dev/null 2>&1 && node -e "process.exit(parseInt(process.version.slice(1))<18)" 2>/dev/null && NODE_BIN="$(command -v node)" && return 0
:;     for cand in /usr/local/bin/node /opt/homebrew/bin/node /usr/bin/node "$HOME"/.nvm/versions/node/v*/bin/node "$HOME"/.fnm/node-versions/*/installation/bin/node /usr/local/n/versions/node/*/bin/node "$HOME"/.volta/bin/node; do
:;       [ -x "$cand" ] && "$cand" -e "process.exit(parseInt(process.version.slice(1))<18)" 2>/dev/null && NODE_BIN="$cand" && return 0
:;     done
:;     return 1
:;   }
:;   if find_node; then
:;     NODE_JS_B64="$(dd if="$ME" bs=1 skip="{{NODE_OFF}}" count="{{NODE_JS_LEN}}" 2>/dev/null | base64 | tr -d '\r\n')"
:;     [ -n "$NODE_JS_B64" ] || { echo "[mohabbat] failed to extract Node starter" >&2; exit 1; }
:;     "$NODE_BIN" --input-type=module -e 'await import(process.argv[1])' -- "data:text/javascript;base64,$NODE_JS_B64" "$ME" "$@"
:;     exit $?
:;   fi
:; fi
:; [ "$S_LEN" = "0" ] && { echo "🍆 Unsupported platform and node not available"; exit 1; }
:; TMP_DIR=""
:; for cand in "$TMPDIR" "$TMP" "$TEMP" "./target" "${PREFIX:+$PREFIX/tmp}" /data/data/com.termux/files/usr/tmp /data/local/tmp /tmp /var/tmp /usr/tmp "$(dirname "$ME")" .; do
:;   if [ -n "$cand" ] && [ -d "$cand" ] && [ -w "$cand" ]; then
:;     TMP_DIR="$cand"
:;     break
:;   fi
:; done
:; [ -z "$TMP_DIR" ] && { echo "🍆 No writable temporary directory found" >&2; exit 1; }
:; export TMPDIR="$TMP_DIR"
:; TMP_EXE="$TMP_DIR/moh-$$"
:; vlog "temporary directory: TMPDIR=$TMPDIR"
:; dd if="$ME" bs=1 skip="$S_OFF" count="$S_LEN" of="$TMP_EXE" 2>/dev/null; DD_RC=$?
:; if [ "$MOHABBAT_VERBOSE" = "1" ]; then vlog "brot extraction: expected=$S_LEN actual=$(wc -c < "$TMP_EXE" 2>/dev/null) dd=$DD_RC"; fi
:; chmod +x "$TMP_EXE"; CHMOD_RC=$?
:; vlog "brot chmod: exit=$CHMOD_RC"
:; "$TMP_EXE" "$ME" "$P_LEN" "$W_OFF" "$W_LEN" "$PLD_OFF" "$PLD_LEN" "$@"; RET=$?
:; vlog "brot exit: status=$RET"
:; rm -f "$TMP_EXE"
:; exit $RET
`
	const tmplWIN = `@echo off
:_MOHABBAT_WIN_START_
setlocal enabledelayedexpansion
set "ME=%~f0"
set "TMP_DIR=!TEMP!"
if exist ".\target" set "TMP_DIR=.\target"
set "TMP_EXE=!TMP_DIR!\moh-!RANDOM!.exe"

set "P_LEN={{POOL_LEN}}"
set "PLD_OFF={{PAYLOAD_OFF}}"
set "PLD_LEN={{PAYLOAD_LEN}}"
if not defined MOHABBAT_VERBOSE set "MOHABBAT_VERBOSE=0"

set "FWD_ARGS="
set "PLATFORM_OVERRIDE="
set "SKIP_NEXT="
for %%A in (%*) do (
  if defined SKIP_NEXT (
    set "PLATFORM_OVERRIDE=%%~A"
    set "SKIP_NEXT="
  ) else if "%%~A"=="--platform" (
    set "SKIP_NEXT=1"
  ) else (
    if /I "%%~A"=="-v" set "MOHABBAT_VERBOSE=1"
    if /I "%%~A"=="--verbose" set "MOHABBAT_VERBOSE=1"
    set "FWD_ARGS=!FWD_ARGS! %%A"
  )
)

set "ARCH=%PROCESSOR_ARCHITECTURE%"
if "!PROCESSOR_ARCHITEW6432!" neq "" set "ARCH=!PROCESSOR_ARCHITEW6432!"
set "S_OFF=0"
set "S_LEN=0"
set "W_OFF=0"
set "W_LEN=0"
set "RESOLVED_PLATFORM="
if "!MOHABBAT_VERBOSE!"=="1" echo [mohabbat:bat] entry: path=!ME! arch=!ARCH! platform_override=!PLATFORM_OVERRIDE! 1>&2

if defined PLATFORM_OVERRIDE (
  if "!PLATFORM_OVERRIDE!"=="node" set "RESOLVED_PLATFORM=node"
  if "!PLATFORM_OVERRIDE!"=="linux-amd64" set "RESOLVED_PLATFORM=linux-amd64"
  if "!PLATFORM_OVERRIDE!"=="linux-arm64" set "RESOLVED_PLATFORM=linux-arm64"
  if "!PLATFORM_OVERRIDE!"=="linux-arm32" set "RESOLVED_PLATFORM=linux-arm32"
  if "!PLATFORM_OVERRIDE!"=="darwin-arm64" set "RESOLVED_PLATFORM=darwin-arm64"
  if "!PLATFORM_OVERRIDE!"=="windows-amd64" set "RESOLVED_PLATFORM=windows-amd64"
  if "!PLATFORM_OVERRIDE!"=="windows-arm64" set "RESOLVED_PLATFORM=windows-arm64"
  
  if "!PLATFORM_OVERRIDE!"=="amd64" set "RESOLVED_PLATFORM=windows-amd64"
  if "!PLATFORM_OVERRIDE!"=="x64" set "RESOLVED_PLATFORM=windows-amd64"
  if "!PLATFORM_OVERRIDE!"=="arm64" set "RESOLVED_PLATFORM=windows-arm64"
  
  if "!RESOLVED_PLATFORM!"=="" (
    echo [mohabbat] Invalid --platform: !PLATFORM_OVERRIDE!
    echo [mohabbat] Available: node, linux-amd64, linux-arm64, linux-arm32, darwin-arm64, windows-amd64, windows-arm64, amd64, arm64
    exit /b 1
  )
  if "!RESOLVED_PLATFORM!"=="node" (
    set "USE_NODE=1"
    set "S_LEN=0"
  ) else if "!RESOLVED_PLATFORM!"=="windows-amd64" (
    set "S_OFF={{WIN_AMD_OFF}}"
    set "S_LEN={{WIN_AMD_LEN}}"
    set "W_OFF={{WIN_AMD_W_OFF}}"
    set "W_LEN={{WIN_AMD_W_LEN}}"
  ) else if "!RESOLVED_PLATFORM!"=="windows-arm64" (
    set "S_OFF={{WIN_ARM_OFF}}"
    set "S_LEN={{WIN_ARM_LEN}}"
    set "W_OFF={{WIN_ARM_W_OFF}}"
    set "W_LEN={{WIN_ARM_W_LEN}}"
  ) else if "!RESOLVED_PLATFORM!"=="linux-amd64" (
    set "S_OFF={{LINUX_AMD_OFF}}"
    set "S_LEN={{LINUX_AMD_LEN}}"
    set "W_OFF={{LINUX_AMD_W_OFF}}"
    set "W_LEN={{LINUX_AMD_W_LEN}}"
  ) else if "!RESOLVED_PLATFORM!"=="linux-arm64" (
    set "S_OFF={{LINUX_ARM_OFF}}"
    set "S_LEN={{LINUX_ARM_LEN}}"
    set "W_OFF={{LINUX_ARM_W_OFF}}"
    set "W_LEN={{LINUX_ARM_W_LEN}}"
  ) else if "!RESOLVED_PLATFORM!"=="linux-arm32" (
    set "S_OFF={{LINUX_ARM32_OFF}}"
    set "S_LEN={{LINUX_ARM32_LEN}}"
    set "W_OFF={{LINUX_ARM32_W_OFF}}"
    set "W_LEN={{LINUX_ARM32_W_LEN}}"
  ) else if "!RESOLVED_PLATFORM!"=="darwin-arm64" (
    set "S_OFF={{DARWIN_ARM_OFF}}"
    set "S_LEN={{DARWIN_ARM_LEN}}"
    set "W_OFF={{DARWIN_ARM_W_OFF}}"
    set "W_LEN={{DARWIN_ARM_W_LEN}}"
  )
  
  if "!S_LEN!"=="0" if not "!RESOLVED_PLATFORM!"=="node" (
    echo [mohabbat] Platform '!RESOLVED_PLATFORM!' is not included in this vegetable
    exit /b 1
  )
) else (
  if "!ARCH!"=="AMD64" (
  	set "S_OFF={{WIN_AMD_OFF}}"
  	set "S_LEN={{WIN_AMD_LEN}}"
  	set "W_OFF={{WIN_AMD_W_OFF}}"
  	set "W_LEN={{WIN_AMD_W_LEN}}"
  ) else if "!ARCH!"=="ARM64" (
  	set "S_OFF={{WIN_ARM_OFF}}"
  	set "S_LEN={{WIN_ARM_LEN}}"
  	set "W_OFF={{WIN_ARM_W_OFF}}"
  	set "W_LEN={{WIN_ARM_W_LEN}}"
  )
)

set "USE_NODE=0"
if defined MOHABBAT_USE_NODE set "USE_NODE=1"
if "!S_LEN!"=="0" set "USE_NODE=1"
if "!USE_NODE!"=="1" (
  set "NODE_BIN="
  for %%c in ("node.exe") do (
    if not "%%~$PATH:c"=="" set "NODE_BIN=%%~$PATH:c"
  )
  if "!NODE_BIN!"=="" (
    for %%c in ("%ProgramFiles%\nodejs\node.exe" "%ProgramFiles(x86)%\nodejs\node.exe" "%ChocolateyInstall%\bin\node.exe" "%UserProfile%\.volta\bin\node.exe") do (
      if exist "%%~c" set "NODE_BIN=%%~c"
    )
  )
  if "!NODE_BIN!"=="" (
    for /D %%d in ("%AppData%\nvm\v*") do if exist "%%d\node.exe" set "NODE_BIN=%%d\node.exe"
  )
  if "!NODE_BIN!"=="" (
    for /D %%d in ("%UserProfile%\.fnm\node-versions\*") do if exist "%%d\installation\node.exe" set "NODE_BIN=%%d\installation\node.exe"
  )
  if not "!NODE_BIN!"=="" (
    "!NODE_BIN!" -v >nul 2>&1
    if !errorlevel! equ 0 (
      powershell -NoProfile -ExecutionPolicy Bypass -Command "& { $a=[IO.File]::ReadAllBytes($env:ME); $u='data:text/javascript;base64,'+[Convert]::ToBase64String($a, {{NODE_OFF}}, {{NODE_JS_LEN}}); $n=$env:NODE_BIN; & $n --input-type=module -e 'await import(process.argv[1])' -- $u $env:ME $args; exit $LASTEXITCODE }" --!FWD_ARGS!
      exit /b !errorlevel!
    )
  )
)
if "!S_LEN!"=="0" (
    echo [mohabbat] This vegetable does not support target platform on Windows and node is not available.
    exit /b 1
)
if "!MOHABBAT_VERBOSE!"=="1" echo [mohabbat:bat] platform: selected=!RESOLVED_PLATFORM! brot_offset=!S_OFF! brot_len=!S_LEN! washmhost_offset=!W_OFF! washmhost_len=!W_LEN! pool_len=!P_LEN! payload_offset=!PLD_OFF! payload_len=!PLD_LEN! 1>&2
powershell -NoProfile -ExecutionPolicy Bypass -Command "$a=[IO.File]::ReadAllBytes($env:ME); $b=New-Object byte[] !S_LEN!; [Array]::Copy($a, [int64]!S_OFF!, $b, 0, [int]!S_LEN!); [IO.File]::WriteAllBytes($env:TMP_EXE, $b)"
if "!MOHABBAT_VERBOSE!"=="1" for %%F in ("!TMP_EXE!") do echo [mohabbat:bat] brot bytes=%%~zF expected=!S_LEN! 1>&2
"!TMP_EXE!" "!ME!" "!P_LEN!" "!W_OFF!" "!W_LEN!" "!PLD_OFF!" "!PLD_LEN!"!FWD_ARGS!
set "RET=!ERRORLEVEL!"
if "!MOHABBAT_VERBOSE!"=="1" echo [mohabbat:bat] brot exit: status=!RET! 1>&2
if exist "!TMP_EXE!" del /F /Q "!TMP_EXE!" >nul 2>&1
exit /b !RET!
`
	idx := map[string]int{}
	for i, s := range slots {
		idx[s.name] = i
	}
	node := -1
	linuxAMD := -1
	linuxARM := -1
	linuxARM32 := -1
	darwinARM := -1
	winAMD := -1
	winARM := -1
	if i, ok := idx["node"]; ok {
		node = i
	}
	if i, ok := idx["linux-amd64"]; ok {
		linuxAMD = i
	}
	if i, ok := idx["linux-arm64"]; ok {
		linuxARM = i
	}
	if i, ok := idx["linux-arm32"]; ok {
		linuxARM32 = i
	}
	if i, ok := idx["darwin-arm64"]; ok {
		darwinARM = i
	}
	if i, ok := idx["win-amd64"]; ok {
		winAMD = i
	}
	if i, ok := idx["win-arm64"]; ok {
		winARM = i
	}

	winCRLF := strings.ReplaceAll(tmplWIN, "\n", "\r\n")
	// Keep the CMD target near the start; the quoted here-doc hides that block from the POSIX shell.
	s := ":; <<'BATCH'\n@goto windows\n:windows\r\n" + winCRLF + "BATCH\n" + tmplPOSIX

	s = strings.ReplaceAll(s, "{{POOL_LEN}}", fmt.Sprintf("%-20d", poolLen))
	s = strings.ReplaceAll(s, "{{PAYLOAD_OFF}}", fmt.Sprintf("%-20d", payloadOffset))
	s = strings.ReplaceAll(s, "{{PAYLOAD_LEN}}", fmt.Sprintf("%-20d", payloadLen))
	s = strings.ReplaceAll(s, "{{KWEMU_OFF}}", fmt.Sprintf("%-20d", kwemuOffset))
	s = strings.ReplaceAll(s, "{{KWEMU_LEN}}", fmt.Sprintf("%-20d", kwemuLen))

	replace := func(s, key string, i int, vals []int) string {
		val := 0
		if i >= 0 && i < len(vals) {
			val = vals[i]
		}
		return strings.ReplaceAll(s, key, fmt.Sprintf("%d", val))
	}

	replaceU64 := func(s, key string, i int, vals []uint64) string {
		val := uint64(0)
		if i >= 0 && i < len(vals) {
			val = vals[i]
		}
		return strings.ReplaceAll(s, key, fmt.Sprintf("%d", val))
	}

	s = replace(s, "{{NODE_OFF}}", node, offsets)
	s = replace(s, "{{NODE_LEN}}", node, lengths)
	s = replace(s, "{{NODE_JS_LEN}}", node, []int{nodeJsLen})

	s = replace(s, "{{LINUX_AMD_OFF}}", linuxAMD, offsets)
	s = replace(s, "{{LINUX_AMD_LEN}}", linuxAMD, lengths)
	s = replaceU64(s, "{{LINUX_AMD_W_OFF}}", linuxAMD, whOffsets)
	s = replaceU64(s, "{{LINUX_AMD_W_LEN}}", linuxAMD, whLens)

	s = replace(s, "{{LINUX_ARM_OFF}}", linuxARM, offsets)
	s = replace(s, "{{LINUX_ARM_LEN}}", linuxARM, lengths)
	s = replaceU64(s, "{{LINUX_ARM_W_OFF}}", linuxARM, whOffsets)
	s = replaceU64(s, "{{LINUX_ARM_W_LEN}}", linuxARM, whLens)

	s = replace(s, "{{LINUX_ARM32_OFF}}", linuxARM32, offsets)
	s = replace(s, "{{LINUX_ARM32_LEN}}", linuxARM32, lengths)
	s = replaceU64(s, "{{LINUX_ARM32_W_OFF}}", linuxARM32, whOffsets)
	s = replaceU64(s, "{{LINUX_ARM32_W_LEN}}", linuxARM32, whLens)

	s = replace(s, "{{DARWIN_ARM_OFF}}", darwinARM, offsets)
	s = replace(s, "{{DARWIN_ARM_LEN}}", darwinARM, lengths)
	s = replaceU64(s, "{{DARWIN_ARM_W_OFF}}", darwinARM, whOffsets)
	s = replaceU64(s, "{{DARWIN_ARM_W_LEN}}", darwinARM, whLens)

	s = replace(s, "{{WIN_AMD_OFF}}", winAMD, offsets)
	s = replace(s, "{{WIN_AMD_LEN}}", winAMD, lengths)
	s = replaceU64(s, "{{WIN_AMD_W_OFF}}", winAMD, whOffsets)
	s = replaceU64(s, "{{WIN_AMD_W_LEN}}", winAMD, whLens)

	s = replace(s, "{{WIN_ARM_OFF}}", winARM, offsets)
	s = replace(s, "{{WIN_ARM_LEN}}", winARM, lengths)
	s = replaceU64(s, "{{WIN_ARM_W_OFF}}", winARM, whOffsets)
	s = replaceU64(s, "{{WIN_ARM_W_LEN}}", winARM, whLens)

	return s
}

// ensureBrotStubs creates empty import library stubs (.a files) for MinGW
// target dependencies (like mingw32, moldname, mingwex, msvcrt) inside the
// provided directory. This allows cross-linking a no_std raw-dylib Windows
// binary on macOS/Linux without requiring a true MinGW sysroot installation.
func ensureBrotStubs(dir string) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("mkdir brot-stubs: %w", err)
	}
	// empty COFF archive header snippet that acts as a valid empty .a file
	emptyArchive := []byte("!<arch>\n")
	libs := []string{
		"libmingw32.a",
		"libmoldname.a",
		"libmingwex.a",
		"libmsvcrt.a",
		"libadvapi32.a",
		"libshell32.a",
		"libuser32.a",
		"libkernel32.a",
	}
	for _, lib := range libs {
		if err := writeFileIfChanged(filepath.Join(dir, lib), emptyArchive); err != nil {
			return fmt.Errorf("write stub %s: %w", lib, err)
		}
	}
	return nil
}

// ensureDarwinStubs creates a minimal libSystem.B.tbd stub in dir that lets
// lld (darwin-lld flavour) satisfy the libSystem link dependency of the darwin
// brot binary when cross-linking from a non-macOS host.  At runtime macOS
// always provides the real /usr/lib/libSystem.B.dylib, so the stub is only
// needed at link time.
func ensureDarwinStubs(dir string) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("mkdir darwin-stubs: %w", err)
	}
	// TBD v4 stub listing every libSystem symbol used by brot (darwin.rs +
	// allocator.rs + panic handler).  Both x86_64-macos and arm64-macos
	// variants are declared so one stub covers both target architectures.
	const tbdContent = `--- !tapi-tbd
tbd-version:     4
targets:         [ x86_64-macos, arm64-macos ]
install-name:    '/usr/lib/libSystem.B.dylib'
current-version: 1292.100.35
compatibility-version: 1
exports:
  - targets:     [ x86_64-macos, arm64-macos ]
    symbols:     [ _exit, _abort, _fork, _waitpid, _execve, _open, _read,
                   _write, _close, _lseek, _unlink, _fchmod, _getpid,
                   _mmap, _munmap, _mprotect, _sys_icache_invalidate, _pthread_jit_write_protect_np,
                   _bzero, ___bzero, dyld_stub_binder,
                   _dlopen, _dlerror, _dlsym, _dlclose, _malloc, _free, _usleep ]
...
`
	stubPath := filepath.Join(dir, "libSystem.tbd")
	existing, err := os.ReadFile(stubPath)
	if err == nil && string(existing) == tbdContent {
		return nil // already up to date
	}
	if err := writeFileIfChanged(stubPath, []byte(tbdContent)); err != nil {
		return fmt.Errorf("write libSystem.B.tbd: %w", err)
	}
	return nil
}

func brotPath(buildDir string, s slot) string {
	return filepath.Join(buildDir, fmt.Sprintf("brot-%s%s", s.name, artifactExt(s.goos)))
}

func washmhostPath(buildDir string, s slot) string {
	return filepath.Join(buildDir, fmt.Sprintf("washmhost-%s%s", s.name, artifactExt(s.goos)))
}

func artifactExt(goos string) string {
	if goos == "js" {
		return ".js"
	}
	if goos == "windows" {
		// Use .dat instead of .exe for the stored artifact to bypass
		// aggressive Windows Defender real-time scanning during the build process.
		return ".dat"
	}
	return ""
}

func ensureBatOnPath(commandName, targetPath string) error {
	if runtime.GOOS == "windows" {
		return nil
	}
	absoluteTarget, err := filepath.Abs(targetPath)
	if err != nil {
		return fmt.Errorf("resolve path for %s: %w", commandName, err)
	}
	pathDirs := filepath.SplitList(os.Getenv("PATH"))
	if len(pathDirs) == 0 {
		return nil
	}

	for _, dir := range pathDirs {
		if strings.TrimSpace(dir) == "" {
			continue
		}
		if st, err := os.Stat(dir); err != nil || !st.IsDir() {
			continue
		}
		linkPath := filepath.Join(dir, commandName)
		_ = os.Remove(linkPath)
		wrapper := "#!/usr/bin/env bash\n" +
			"exec bash \"" + absoluteTarget + "\" \"$@\"\n"
		if err := os.WriteFile(linkPath, []byte(wrapper), 0o755); err == nil {
			fmt.Printf("🍆  PATH shim: %s -> %s\n", linkPath, absoluteTarget)
			return nil
		}
	}
	return fmt.Errorf("could not place %s in any PATH directory; use ./%s", commandName, commandName)
}
