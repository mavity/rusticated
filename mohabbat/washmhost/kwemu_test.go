package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tetratelabs/wazero/api"
)

func readKwemuOverlapped(mod api.Module, ovPtr uint32) (flags, errCode uint32, continued, resExt uint64) {
	b, _ := mod.Memory().Read(ovPtr, 24)
	return binary.LittleEndian.Uint32(b[0:4]),
		binary.LittleEndian.Uint32(b[4:8]),
		binary.LittleEndian.Uint64(b[8:16]),
		binary.LittleEndian.Uint64(b[16:24])
}

func waitKwemuOp(t *testing.T, h *HostEnv, mod api.Module, ovPtr uint32) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	for {
		flags, _, _, _ := readKwemuOverlapped(mod, ovPtr)
		if flags&1 != 0 {
			return
		}
		if ctx.Err() != nil {
			t.Fatalf("timed out waiting for overlapped 0x%x", ovPtr)
		}
		h.Poll(ctx, mod)
	}
}

func loadBuiltKwemuArtifacts(t *testing.T) ([]byte, string) {
	t.Helper()
	kwemuWasmPath := filepath.Join("..", "kwemu", "zig-out", "bin", "kwemu.wasm")
	helloElfPath := filepath.Join("..", "kwemu", "zig-out", "bin", "hello-a64.elf")

	kwBytes, err := os.ReadFile(kwemuWasmPath)
	if err != nil {
		t.Skipf("kwemu.wasm not built at %s: %v", kwemuWasmPath, err)
	}
	absHello, err := filepath.Abs(helloElfPath)
	if err != nil {
		t.Fatalf("abs hello-a64.elf: %v", err)
	}
	if _, err := os.Stat(absHello); err != nil {
		t.Skipf("hello-a64.elf not built at %s: %v", absHello, err)
	}
	return kwBytes, absHello
}

func TestKwemuRunArm64ElfDirect(t *testing.T) {
	kwBytes, helloElf := loadBuiltKwemuArtifacts(t)

	var stdout, stderr bytes.Buffer
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	code, err := RunKwemuWasm(ctx, kwemuRunOptions{
		args:      []string{helloElf, "foo", "bar"},
		env:       []string{"HOME=/", "PATH=/usr/bin:/bin", "TERM=dumb"},
		stdout:    &stdout,
		stderr:    &stderr,
		kwemuWasm: kwBytes,
	})
	if err != nil {
		t.Fatalf("RunKwemuWasm error: %v (stderr=%q)", err, stderr.String())
	}
	if code != 42 {
		t.Fatalf("exit code = %d, want 42 (stdout=%q stderr=%q)", code, stdout.String(), stderr.String())
	}
	out := stdout.String()
	if !strings.Contains(out, "Hello from Linux aarch64! argc=3 arg[1]=foo arg[2]=bar") {
		t.Fatalf("unexpected stdout: %q", out)
	}
}

func TestKwemuResolveShebangAndElf(t *testing.T) {
	_, helloElf := loadBuiltKwemuArtifacts(t)

	if !isArm64ElfFile(helloElf, nil, "") {
		t.Fatalf("expected %s to be detected as ARM64 ELF", helloElf)
	}

	tmpDir := t.TempDir()
	scriptPath := filepath.Join(tmpDir, "run-hello.sh")
	script := "#!" + helloElf + " --from-shebang\n"
	if err := os.WriteFile(scriptPath, []byte(script), 0o755); err != nil {
		t.Fatalf("write shebang script: %v", err)
	}

	prog, args, isArm64 := resolveExecutableForKwemu(scriptPath, []string{"extra"}, tmpDir, nil, "", nil)
	if !isArm64 {
		t.Fatalf("expected shebang script to resolve to ARM64 ELF, got prog=%q isArm64=false", prog)
	}
	if prog != helloElf {
		t.Fatalf("resolved prog = %q, want %q", prog, helloElf)
	}
	if len(args) != 3 || args[0] != "--from-shebang" || args[1] != scriptPath || args[2] != "extra" {
		t.Fatalf("resolved args = %q, want [--from-shebang %s extra]", args, scriptPath)
	}

	plainPath := filepath.Join(tmpDir, "plain.txt")
	if err := os.WriteFile(plainPath, []byte("not an elf\n"), 0o644); err != nil {
		t.Fatalf("write plain file: %v", err)
	}
	if _, _, isArm64 := resolveExecutableForKwemu(plainPath, nil, tmpDir, nil, "", nil); isArm64 {
		t.Fatalf("expected plain text file not to be detected as ARM64 ELF")
	}
}

func TestKwemuProcessSpawnAutoDispatch(t *testing.T) {
	kwBytes, helloElf := loadBuiltKwemuArtifacts(t)

	h := NewHostEnv()
	defer h.Close()
	h.kwemuPayload = kwBytes

	mod := newMockModule(64 * 1024)
	ctx := context.Background()

	var cfg bytes.Buffer
	cfg.WriteString(helloElf)
	cfg.WriteByte(0)
	cfg.WriteString("alpha")
	cfg.WriteByte(0)
	cfg.WriteString("beta")
	cfg.WriteByte(0)
	cfg.WriteByte(0) // end args
	cfg.WriteByte(0) // end env
	cfg.WriteByte(0) // end cwd
	cfg.WriteString("inherit")
	cfg.WriteByte(0)
	cfg.WriteString("pipe")
	cfg.WriteByte(0)
	cfg.WriteString("inherit")
	cfg.WriteByte(0)
	cfg.WriteByte(0) // end stdio

	const cfgPtr = 4096
	const ovSpawnPtr = 1024
	mod.Memory().Write(cfgPtr, cfg.Bytes())

	h.sys_process_spawn(ctx, mod, []uint64{ovSpawnPtr, cfgPtr, uint64(cfg.Len())})
	waitKwemuOp(t, h, mod, ovSpawnPtr)

	flags, errCode, _, resExt := readKwemuOverlapped(mod, ovSpawnPtr)
	if flags&1 == 0 || errCode != 0 {
		t.Fatalf("spawn failed: flags=%d err=%d", flags, errCode)
	}
	extra, _ := mod.Memory().Read(ovSpawnPtr+24, 40)
	childHandle := binary.LittleEndian.Uint64(extra[0:8])
	stdoutPipeHandle := (resExt >> 32) & 0xFFFF
	if childHandle == 0 || stdoutPipeHandle == 0 {
		t.Fatalf("invalid handles: child=%d stdoutPipe=%d resExt=0x%x", childHandle, stdoutPipeHandle, resExt)
	}

	const ovWaitPtr = 2048
	h.sys_process_wait(ctx, mod, []uint64{ovWaitPtr, childHandle})
	waitKwemuOp(t, h, mod, ovWaitPtr)

	_, waitErr, _, waitRes := readKwemuOverlapped(mod, ovWaitPtr)
	if waitErr != 0 {
		t.Fatalf("process_wait err=%d", waitErr)
	}
	exitCode := int32(waitRes & 0xFFFF_FFFF)
	if exitCode != 42 {
		t.Fatalf("child exitCode = %d, want 42", exitCode)
	}

	const readBufPtr = 8192
	const ovReadPtr = 3072
	h.sys_read(ctx, mod, []uint64{ovReadPtr, stdoutPipeHandle, readBufPtr, 1024})
	waitKwemuOp(t, h, mod, ovReadPtr)

	_, readErr, _, nRead := readKwemuOverlapped(mod, ovReadPtr)
	if readErr != 0 {
		t.Fatalf("pipe read err=%d", readErr)
	}
	outBytes, _ := mod.Memory().Read(readBufPtr, uint32(nRead))
	out := string(outBytes)
	if !strings.Contains(out, "Hello from Linux aarch64! argc=3 arg[1]=alpha arg[2]=beta") {
		t.Fatalf("unexpected piped stdout: %q", out)
	}
}
