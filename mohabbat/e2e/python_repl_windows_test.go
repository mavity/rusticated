//go:build windows

package main

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"pty"
)

var ansiCSIRe = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07|\x1b[>=]`)

func TestKabibiPythonReplInteractive(t *testing.T) {
	exe, err := filepath.Abs(filepath.Join("..", "..", "dist", "kabibi.exe"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(exe); err != nil {
		t.Skipf("dist/kabibi.exe not built: %v", err)
	}

	cmd := exec.Command(exe, "--disable-ai", "--mount", "python")
	cmd.Dir = filepath.Dir(filepath.Dir(exe))

	pt, err := pty.Start(cmd, pty.Options{Cols: 100, Rows: 30, Term: "xterm-256color"})
	if err != nil {
		t.Fatalf("pty.Start failed: %v", err)
	}
	defer pt.Close()

	var mu sync.Mutex
	var rawBuf bytes.Buffer
	doneRead := make(chan struct{})
	go func() {
		defer close(doneRead)
		buf := make([]byte, 4096)
		for {
			n, rerr := pt.Read(buf)
			if n > 0 {
				chunk := buf[:n]
				if bytes.Contains(chunk, []byte("\x1b[6n")) {
					_, _ = pt.Write([]byte("\x1b[1;1R"))
				}
				mu.Lock()
				rawBuf.Write(chunk)
				mu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()

	cleanSnap := func() string {
		mu.Lock()
		s := rawBuf.String()
		mu.Unlock()
		return ansiCSIRe.ReplaceAllString(s, "")
	}

	waitFor := func(needle string, timeout time.Duration) bool {
		deadline := time.Now().Add(timeout)
		for time.Now().Before(deadline) {
			if strings.Contains(cleanSnap(), needle) {
				return true
			}
			time.Sleep(50 * time.Millisecond)
		}
		return false
	}

	if !waitFor(promptReadyMarker, 10*time.Second) {
		t.Fatalf("timed out waiting for Kabibi prompt (%q); output:\n%s", promptReadyMarker, cleanSnap())
	}
	time.Sleep(200 * time.Millisecond)

	start := time.Now()
	if _, err := pt.Write([]byte("python\r")); err != nil {
		t.Fatalf("write python failed: %v", err)
	}

	if !waitFor(">>>", 30*time.Second) {
		t.Fatalf("timed out waiting for python >>> prompt after %s; output:\n%s", time.Since(start), cleanSnap())
	}
	bootDur := time.Since(start)
	t.Logf("bare python (_pyrepl) reached >>> in %s", bootDur.Round(time.Millisecond))

	// Wait 3s and check whether python stays open on its own.
	time.Sleep(3 * time.Second)
	snapAfterWait := cleanSnap()
	idxPy := strings.LastIndex(snapAfterWait, ">>>")
	idxShell := strings.LastIndex(snapAfterWait, promptReadyMarker)
	if idxShell > idxPy {
		mu.Lock()
		rawTail := rawBuf.String()
		mu.Unlock()
		if len(rawTail) > 600 {
			rawTail = rawTail[len(rawTail)-600:]
		}
		t.Fatalf("bare python exited within 3s after >>>;\nraw tail: %q\nclean:\n%s", rawTail, snapAfterWait)
	}

	// Send '6' alone first to see if _pyrepl echoes it or exits on first byte.
	if _, err := pt.Write([]byte("6")); err != nil {
		t.Fatalf("write 6 failed: %v", err)
	}
	time.Sleep(2 * time.Second)
	t.Logf("after sending '6':\n%s", cleanSnap())

	// Send *7\r and wait up to 10s for 42.
	if _, err := pt.Write([]byte("*7\r")); err != nil {
		t.Fatalf("write *7 failed: %v", err)
	}
	if !waitFor("42", 10*time.Second) {
		mu.Lock()
		rawTail := rawBuf.String()
		mu.Unlock()
		if len(rawTail) > 600 {
			rawTail = rawTail[len(rawTail)-600:]
		}
		t.Fatalf("timed out waiting for 42 in python REPL;\nraw tail: %q\nclean:\n%s", rawTail, cleanSnap())
	}

	// Exit Python with Ctrl+D, then exit Kabibi cleanly.
	_, _ = pt.Write([]byte{0x04})
	time.Sleep(500 * time.Millisecond)
	_, _ = pt.Write([]byte("exit\r"))
	waitDone := make(chan struct{})
	go func() {
		_ = pt.Wait()
		close(waitDone)
	}()
	select {
	case <-waitDone:
	case <-time.After(3 * time.Second):
		_ = pt.Close()
	}
}

func TestKabibiPythonFloatZero(t *testing.T) {
	exe, err := filepath.Abs(filepath.Join("..", "..", "dist", "kabibi.exe"))
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "--disable-ai", "--mount", "python")
	cmd.Dir = filepath.Dir(filepath.Dir(exe))
	pt, err := pty.Start(cmd, pty.Options{Cols: 100, Rows: 30, Term: "xterm-256color"})
	if err != nil {
		t.Fatalf("pty.Start failed: %v", err)
	}
	defer pt.Close()
	var mu sync.Mutex
	var out bytes.Buffer
	done := make(chan struct{})
	go func() {
		defer close(done)
		buf := make([]byte, 4096)
		for {
			n, rerr := pt.Read(buf)
			if n > 0 {
				if bytes.Contains(buf[:n], []byte("\x1b[6n")) {
					_, _ = pt.Write([]byte("\x1b[1;1R"))
				}
				mu.Lock()
				out.Write(buf[:n])
				mu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()
	snap := func() string {
		mu.Lock()
		s := out.String()
		mu.Unlock()
		return ansiCSIRe.ReplaceAllString(s, "")
	}
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(snap(), promptReadyMarker) {
		time.Sleep(50 * time.Millisecond)
	}
	_, _ = pt.Write([]byte("python -c 'print(0.0 + 1.25)'\r"))
	time.Sleep(3 * time.Second)
	_, _ = pt.Write([]byte("exit\r"))
	time.Sleep(500 * time.Millisecond)
	_ = pt.Close()
	<-done
	clean := snap()
	t.Logf("output:\n%s", clean)
	if !strings.Contains(clean, "1.25") || strings.Contains(clean, "[hourglass trap") {
		t.Fatalf("expected 1.25 without trap in output")
	}
}
