//go:build wasip1

package wasmabitest

import (
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestRusticatedABINonTTYRejectsTermiosUpdate(t *testing.T) {
	file, err := os.CreateTemp(t.TempDir(), "not-a-tty")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()

	if syscall.Isatty(file.Fd()) {
		t.Fatal("regular file unexpectedly reported as a TTY")
	}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, file.Fd(), syscall.TCSETS, 0); errno != syscall.ENOTTY {
		t.Fatalf("TCSETS errno = %v, want ENOTTY", errno)
	}
}

func TestRusticatedABIFileOperations(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "payload.bin")
	want := []byte{0, 1, 0x7f, 0xff}
	if err := os.WriteFile(path, want, 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read file: %v", err)
	}
	if string(got) != string(want) {
		t.Fatalf("read bytes = %v, want %v", got, want)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat file: %v", err)
	}
	if !info.Mode().IsRegular() || info.Size() != int64(len(want)) {
		t.Fatalf("stat = mode %v size %d", info.Mode(), info.Size())
	}
}

func TestRusticatedABIRenameAndRemove(t *testing.T) {
	root := t.TempDir()
	from := filepath.Join(root, "before")
	to := filepath.Join(root, "after")
	if err := os.WriteFile(from, []byte("rename"), 0o600); err != nil {
		t.Fatalf("write source: %v", err)
	}
	if err := os.Rename(from, to); err != nil {
		t.Fatalf("rename: %v", err)
	}
	if _, err := os.Stat(from); !os.IsNotExist(err) {
		t.Fatalf("source stat error = %v, want not-exist", err)
	}
	if err := os.Remove(to); err != nil {
		t.Fatalf("remove: %v", err)
	}
}

func TestRusticatedABIRenameOverOpenFiles(t *testing.T) {
	root := t.TempDir()
	from := filepath.Join(root, "._packed-refs-new")
	to := filepath.Join(root, "packed-refs")
	if err := os.WriteFile(from, []byte("new-content"), 0o600); err != nil {
		t.Fatalf("write source: %v", err)
	}
	if err := os.WriteFile(to, []byte("old-content"), 0o600); err != nil {
		t.Fatalf("write target: %v", err)
	}

	openFrom, err := os.Open(from)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer openFrom.Close()

	openTo, err := os.Open(to)
	if err != nil {
		t.Fatalf("open target: %v", err)
	}
	defer openTo.Close()

	if err := os.Rename(from, to); err != nil {
		t.Fatalf("rename over open files: %v", err)
	}

	oldBytes, err := io.ReadAll(openTo)
	if err != nil {
		t.Fatalf("read unlinked target handle: %v", err)
	}
	if string(oldBytes) != "old-content" {
		t.Fatalf("unlinked target bytes = %q, want %q", oldBytes, "old-content")
	}
	if err := openFrom.Close(); err != nil {
		t.Fatalf("close source: %v", err)
	}
	if err := openTo.Close(); err != nil {
		t.Fatalf("close target: %v", err)
	}

	if _, err := os.Stat(from); !os.IsNotExist(err) {
		t.Fatalf("source stat error = %v, want not-exist", err)
	}
	got, err := os.ReadFile(to)
	if err != nil {
		t.Fatalf("read replaced target: %v", err)
	}
	if string(got) != "new-content" {
		t.Fatalf("replaced target bytes = %q, want %q", got, "new-content")
	}
}

func TestRusticatedABIEnvironmentAndWorkingDirectory(t *testing.T) {
	const key = "RUSTICATED_ABI_TEST_VALUE"
	const value = "environment-is-visible"
	if err := os.Setenv(key, value); err != nil {
		t.Fatalf("set environment: %v", err)
	}
	defer os.Unsetenv(key)
	if got := os.Getenv(key); got != value {
		t.Fatalf("environment value = %q, want %q", got, value)
	}
	workingDir, err := os.Getwd()
	if err != nil {
		t.Fatalf("get working directory: %v", err)
	}
	info, err := os.Stat(workingDir)
	if err != nil || !info.IsDir() {
		t.Fatalf("working directory %q is unavailable: %v", workingDir, err)
	}
}

func TestRusticatedABITimerProgress(t *testing.T) {
	started := time.Now()
	timer := time.NewTimer(20 * time.Millisecond)
	defer timer.Stop()
	<-timer.C
	if time.Since(started) < 10*time.Millisecond {
		t.Fatal("timer fired before its requested deadline")
	}
}

func TestRusticatedABIRepeatedIdleWithPendingLongTimer(t *testing.T) {
	dir := t.TempDir()
	longTimer := time.NewTimer(10 * time.Second)
	defer longTimer.Stop()

	for i := 0; i < 300; i++ {
		if _, err := os.Stat(dir); err != nil {
			t.Fatalf("stat with pending 10s timer (iter %d): %v", i, err)
		}
	}

	select {
	case <-longTimer.C:
		t.Fatal("10s timer fired early during repeated idle cycles")
	default:
	}
}

func TestRusticatedABITimerCancelWhenIdleWithoutTimers(t *testing.T) {
	dir := t.TempDir()
	for i := 0; i < 300; i++ {
		timer := time.NewTimer(10 * time.Second)
		if _, err := os.Stat(dir); err != nil {
			timer.Stop()
			t.Fatalf("stat with active timer (iter %d): %v", i, err)
		}
		timer.Stop()
		if _, err := os.Stat(dir); err != nil {
			t.Fatalf("stat after stopping timer (iter %d): %v", i, err)
		}
	}
}
