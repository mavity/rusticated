package test

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

type vegetableSmokeCase struct {
	name              string
	args              []string
	expectedStdout    string
	expectedStderr    string
	expectedExitCode  int
	expectEmptyStdout bool
}

func (r *testRun) runKabibiVegetableSmoke() {
	if !r.matches("kabibi") {
		return
	}

	if len(r.testFilter) > 0 {
		return
	}
	outputPath := filepath.Join(r.logDir, "kabibi-smoke")
	if runtime.GOOS == "windows" {
		outputPath += ".bat"
	}
	if err := r.runCommand(commandSpec{
		Runner: "build",
		Target: "native-" + runtime.GOOS + "-" + runtime.GOARCH,
		Suite:  "build Kabibi vegetable",
		Dir:    r.root,
		Args:   []string{"go", "run", ".", "kabibi", "-o", outputPath},
		Parse:  outputEvents("build", "native"),
	}); err != nil {
		return
	}

	for _, test := range []vegetableSmokeCase{
		{name: "--version prints the Kabibi version", args: []string{"--version"}, expectedStdout: "Kabibi "},
		{name: "--help prints CLI usage", args: []string{"--help"}, expectedStdout: "Usage:"},
		{name: "--disable-ai -c writes shell output", args: []string{"--disable-ai", "-c", "echo RUSTICATED_ABI_SMOKE"}, expectedStdout: "RUSTICATED_ABI_SMOKE"},
		{name: "--verbose --version writes diagnostics to stderr", args: []string{"--verbose", "--version"}, expectedStdout: "Kabibi ", expectedStderr: "[kabibi] CLI parse begin:"},
		{name: "unknown shell command returns 127 on stderr", args: []string{"--disable-ai", "-c", "__rusticated_smoke_missing_command__"}, expectedStderr: "executable file not found in $PATH", expectedExitCode: 127, expectEmptyStdout: true},
	} {
		r.runKabibiVegetableSmokeCase(outputPath, test)
	}

	r.runKabibiLinuxPtySmoke()
}

func (r *testRun) runKabibiRustVegetableSmoke() {
	if !r.matches("kabibi-rust") {
		return
	}

	if len(r.testFilter) > 0 {
		return
	}
	outputPath := filepath.Join(r.logDir, "kabibi-rust-smoke")
	if runtime.GOOS == "windows" {
		outputPath += ".exe"
	}
	if err := r.runCommand(commandSpec{
		Runner: "build",
		Target: "native-" + runtime.GOOS + "-" + runtime.GOARCH,
		Suite:  "build kabibi-rust vegetable",
		Dir:    r.root,
		Args:   []string{"go", "run", ".", "kabibi-rust", "-o", outputPath},
		Parse:  outputEvents("build", "native"),
	}); err != nil {
		return
	}

	for _, test := range []vegetableSmokeCase{
		{name: "kabibi-rust --version prints version", args: []string{"--version"}, expectedStdout: "Kabibi "},
		{name: "kabibi-rust --help prints CLI usage", args: []string{"--help"}, expectedStdout: "Usage: kabibi-rust"},
		{name: "kabibi-rust --verbose --version writes diagnostics to stderr", args: []string{"--verbose", "--version"}, expectedStdout: "Kabibi ", expectedStderr: "[kabibi-rust] CLI parse begin:"},
		{name: "kabibi-rust -c runs Hourglass /bin/sh echo and variables", args: []string{"--disable-ai", "-c", "X=40; echo RUSTICATED_SH_$((X+2))"}, expectedStdout: "RUSTICATED_SH_42"},
		{name: "kabibi-rust -c propagates non-zero exit code", args: []string{"--disable-ai", "-c", "exit 7"}, expectedExitCode: 7, expectEmptyStdout: true},
	} {
		r.runKabibiVegetableSmokeCase(outputPath, test)
	}
}

func (r *testRun) runKabibiVegetableSmokeCase(path string, test vegetableSmokeCase) {
	target := "native-" + runtime.GOOS + "-" + runtime.GOARCH
	foundStdout := test.expectedStdout == ""
	foundStderr := test.expectedStderr == ""
	sawStdout := false
	parse := func(stream, line string) []testEvent {
		switch stream {
		case "stdout":
			sawStdout = true
			foundStdout = foundStdout || strings.Contains(line, test.expectedStdout)
		case "stderr":
			foundStderr = foundStderr || strings.Contains(line, test.expectedStderr)
		}
		return outputEvents("kabibi", target)(stream, line)
	}
	args := append([]string(nil), test.args...)
	if runtime.GOOS == "windows" && strings.EqualFold(filepath.Ext(path), ".bat") {
		args = append([]string{"cmd.exe", "/d", "/c", "call", path}, args...)
	} else {
		args = append([]string{path}, args...)
	}
	err := r.runCommand(commandSpec{
		Runner:           "kabibi",
		Target:           target,
		Suite:            test.name,
		Name:             test.name,
		Dir:              r.root,
		Args:             args,
		ExpectedExitCode: test.expectedExitCode,
		Env:              setEnvironment(os.Environ(), map[string]string{"MOHABBAT_VERBOSE": "0"}),
		Parse:            parse,
	})
	if err != nil {
		return
	}
	var problems []string
	if !foundStdout {
		problems = append(problems, fmt.Sprintf("stdout did not contain %q", test.expectedStdout))
	}
	if !foundStderr {
		problems = append(problems, fmt.Sprintf("stderr did not contain %q", test.expectedStderr))
	}
	if test.expectEmptyStdout && sawStdout {
		problems = append(problems, "stdout was not empty")
	}
	if len(problems) > 0 {
		detail := strings.Join(problems, "; ")
		if emitErr := r.sink.emit(testEvent{
			Kind: "fail", Runner: "kabibi", Target: target, Suite: test.name, Name: test.name, Detail: detail,
		}); emitErr != nil {
			r.firstError = errors.Join(r.firstError, emitErr)
		}
		r.firstError = errors.Join(r.firstError, fmt.Errorf("%s: %s", test.name, detail))
		return
	}
	if err := r.sink.emit(testEvent{
		Kind: "pass", Runner: "kabibi", Target: target, Suite: test.name, Name: test.name,
	}); err != nil {
		r.firstError = errors.Join(r.firstError, err)
	}
}

func (r *testRun) runKabibiLinuxPtySmoke() {
	const suiteName = "kabibi.exe interactive PTY runs AArch64 Linux probe ELF"
	target := "native-" + runtime.GOOS + "-" + runtime.GOARCH
	if runtime.GOOS != "windows" {
		r.disable("kabibi", target, suiteName, "runtime.GOOS="+runtime.GOOS, "interactive PTY smoke currently uses Windows ConPTY")
		return
	}
	zigInfo := r.toolchains["zig"]
	if !zigInfo.Available {
		r.disable("kabibi", target, suiteName, "zig version", zigInfo.Error)
		return
	}

	probeSrc := filepath.Join(r.root, "mohabbat", "test", "fixtures", "linux_probe.zig")
	probeBin := filepath.Join(r.logDir, "linux_probe")
	if err := r.runCommand(commandSpec{
		Runner: "build",
		Target: "aarch64-linux-musl",
		Suite:  "compile linux_probe ELF",
		Dir:    r.root,
		Args: []string{
			"zig", "build-exe", probeSrc,
			"-target", "aarch64-linux-musl", "-O", "ReleaseSafe",
			"-femit-bin=" + probeBin,
		},
		Parse: outputEvents("build", "aarch64-linux-musl"),
	}); err != nil {
		return
	}

	kabibiExe := filepath.Join(r.logDir, "kabibi-next.exe")
	if err := r.runCommand(commandSpec{
		Runner: "build",
		Target: target,
		Suite:  "build mohabbat kabibi.exe",
		Dir:    r.root,
		Args:   []string{"go", "run", ".", "-o", kabibiExe, "kabibi"},
		Parse:  outputEvents("build", target),
	}); err != nil {
		return
	}

	_ = r.sink.emit(testEvent{
		Kind: "run", Runner: "kabibi", Target: target, Suite: suiteName, Name: suiteName,
	})

	cmd := exec.Command(kabibiExe, "--disable-ai")
	cmd.Dir = r.logDir
	cmd.Env = setEnvironment(os.Environ(), map[string]string{"MOHABBAT_VERBOSE": "0"})
	pt, err := startSmokePty(cmd, 100, 30)
	if err != nil {
		detail := fmt.Sprintf("start PTY for %s: %v", kabibiExe, err)
		_ = r.sink.emit(testEvent{Kind: "fail", Runner: "kabibi", Target: target, Suite: suiteName, Name: suiteName, Detail: detail})
		r.firstError = errors.Join(r.firstError, fmt.Errorf("%s: %s", suiteName, detail))
		return
	}
	defer pt.Close()

	var (
		mu  sync.Mutex
		out bytes.Buffer
	)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		buf := make([]byte, 4096)
		for {
			n, rerr := pt.Read(buf)
			if n > 0 {
				mu.Lock()
				out.Write(buf[:n])
				mu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()

	hasOutput := func(sub string) bool {
		mu.Lock()
		defer mu.Unlock()
		return strings.Contains(out.String(), sub)
	}

	// Wait for Kabibi TUI to initialize and render before sending shell input.
	// Windows ConPTY emits a short initial VT mode sequence (\x1b[?9001h\x1b[?1004h)
	// before the child renders anything, so wait for substantive TUI output.
	bootDeadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(bootDeadline) {
		mu.Lock()
		n := out.Len()
		mu.Unlock()
		if n > 80 {
			time.Sleep(400 * time.Millisecond)
			break
		}
		time.Sleep(50 * time.Millisecond)
	}

	_, _ = pt.Write([]byte("./linux_probe\r"))

	probeDeadline := time.Now().Add(30 * time.Second)
	foundProbeOK := false
	for time.Now().Before(probeDeadline) {
		if hasOutput("KWEMU_LINUX_PROBE_OK") {
			foundProbeOK = true
			break
		}
		time.Sleep(100 * time.Millisecond)
	}

	// Ask Kabibi to exit cleanly (`exit` in shell, then F10 fallback).
	_, _ = pt.Write([]byte("exit\r"))
	waitDone := make(chan error, 1)
	go func() { waitDone <- pt.Wait() }()
	select {
	case <-waitDone:
	case <-time.After(3 * time.Second):
		_, _ = pt.Write([]byte("\x1b[21~"))
		select {
		case <-waitDone:
		case <-time.After(3 * time.Second):
			_ = pt.Close()
		}
	}
	select {
	case <-readDone:
	case <-time.After(2 * time.Second):
	}

	ptyLogPath := filepath.Join(r.logDir, "kabibi-linux-pty.log")
	mu.Lock()
	rawOut := append([]byte(nil), out.Bytes()...)
	mu.Unlock()
	_ = os.WriteFile(ptyLogPath, rawOut, 0o644)

	if !foundProbeOK {
		detail := fmt.Sprintf("PTY output did not contain %q (log: %s)", "KWEMU_LINUX_PROBE_OK", ptyLogPath)
		_ = r.sink.emit(testEvent{Kind: "fail", Runner: "kabibi", Target: target, Suite: suiteName, Name: suiteName, Detail: detail})
		r.firstError = errors.Join(r.firstError, fmt.Errorf("%s: %s", suiteName, detail))
		return
	}
	_ = r.sink.emit(testEvent{Kind: "pass", Runner: "kabibi", Target: target, Suite: suiteName, Name: suiteName})
}
