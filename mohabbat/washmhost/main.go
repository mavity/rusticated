package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

const washmhostGuestArgsEnv = "MOHABBAT_WASHMHOST_GUEST_ARGS"
const washmhostTestTimeoutEnv = "MOHABBAT_WASHMHOST_TEST_TIMEOUT"

var (
	BuildVersion         = "0.0.0-dev"
	BuildTime            = "unknown"
	BuildPlatform        = "unknown"
	washmhostKwemuWasm   = ""
	washmhostKwemuRoot   = ""
	washmhostMountSpecs  []string
)

func ensurePosixOutputRunnable(args []string) {
	if runtime.GOOS == "windows" {
		return
	}

	for i := 1; i+1 < len(args); i++ {
		if args[i] != "-o" {
			continue
		}
		output := args[i+1]
		f, err := os.OpenFile(output, os.O_CREATE, 0o755)
		if err == nil {
			_ = f.Close()
			_ = os.Chmod(output, 0o755)
		}
		return
	}
}

func parsePlatformOverride(raw string) (string, string, error) {
	if raw == "" {
		return "", "", nil
	}
	if raw == "amd64" || raw == "x64" {
		return runtime.GOOS, "amd64", nil
	}
	if raw == "arm64" {
		return runtime.GOOS, "arm64", nil
	}
	parts := strings.Split(raw, "-")
	if len(parts) == 2 && parts[0] != "" && parts[1] != "" {
		return parts[0], parts[1], nil
	}
	return "", "", fmt.Errorf("invalid --platform %q", raw)
}

func splitWashmhostArgs(args []string) (platform string, cwd string, guestArgs []string, err error) {
	guestArgs = []string{args[0]}
	raw := args[1:]
	passThrough := false
	for i := 0; i < len(raw); i++ {
		arg := raw[i]
		if passThrough {
			guestArgs = append(guestArgs, arg)
			continue
		}
		switch arg {
		case "--":
			passThrough = true
		case "--platform":
			if i+1 >= len(raw) {
				return "", "", nil, fmt.Errorf("missing argument after --platform")
			}
			platform = raw[i+1]
			i++
		case "--cwd":
			if i+1 >= len(raw) {
				return "", "", nil, fmt.Errorf("missing argument after --cwd")
			}
			cwd = raw[i+1]
			i++
		case "--kwemu":
			if i+1 >= len(raw) {
				return "", "", nil, fmt.Errorf("missing argument after --kwemu")
			}
			if abs, absErr := filepath.Abs(raw[i+1]); absErr == nil {
				washmhostKwemuWasm = abs
			} else {
				washmhostKwemuWasm = raw[i+1]
			}
			i++
		case "--kwemu-sysroot":
			if i+1 >= len(raw) {
				return "", "", nil, fmt.Errorf("missing argument after --kwemu-sysroot")
			}
			if abs, absErr := filepath.Abs(raw[i+1]); absErr == nil {
				washmhostKwemuRoot = abs
			} else {
				washmhostKwemuRoot = raw[i+1]
			}
			i++
		case "--mount":
			if i+1 >= len(raw) {
				return "", "", nil, fmt.Errorf("missing argument after --mount")
			}
			washmhostMountSpecs = append(washmhostMountSpecs, raw[i+1])
			i++
		default:
			if strings.HasPrefix(arg, "--mount=") {
				washmhostMountSpecs = append(washmhostMountSpecs, strings.TrimPrefix(arg, "--mount="))
				continue
			}
			guestArgs = append(guestArgs, arg)
		}
	}
	return platform, cwd, guestArgs, nil
}

func findWorkspaceRoot() string {
	starts := []string{}
	if wd, err := os.Getwd(); err == nil {
		starts = append(starts, wd)
	}
	if exe, err := os.Executable(); err == nil {
		starts = append(starts, filepath.Dir(exe))
	}
	if len(os.Args) > 0 && os.Args[0] != "" {
		starts = append(starts, filepath.Dir(os.Args[0]))
	}
	for _, start := range starts {
		for dir := start; dir != ""; {
			if _, err := os.Stat(filepath.Join(dir, "sysroot.toml")); err == nil {
				return dir
			}
			parent := filepath.Dir(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
	}
	return ""
}

func resolveGoBinary() string {
	goExe := "go"
	if runtime.GOOS == "windows" {
		goExe = "go.exe"
	}
	if goroot := os.Getenv("GOROOT"); goroot != "" {
		cand := filepath.Join(goroot, "bin", goExe)
		if _, err := os.Stat(cand); err == nil {
			return cand
		}
	}
	return goExe
}

func buildWashmhostForPlatform(goos, goarch string) (string, error) {
	wsRoot := findWorkspaceRoot()
	if wsRoot == "" {
		return "", fmt.Errorf("unable to find workspace root for relaunch")
	}
	buildDir := filepath.Join(wsRoot, "target", "mohabbat-build", "washmhost-relay")
	if err := os.MkdirAll(buildDir, 0o755); err != nil {
		return "", fmt.Errorf("create relaunch build dir: %w", err)
	}
	binName := "washmhost-" + goos + "-" + goarch
	if goos == "windows" {
		binName += ".exe"
	}
	outPath := filepath.Join(buildDir, binName)
	goBin := resolveGoBinary()
	buildCmd := exec.Command(goBin, "build", "-trimpath", "-o", outPath, ".")
	buildCmd.Dir = filepath.Join(wsRoot, "mohabbat", "washmhost")
	buildEnv := os.Environ()
	buildEnv = append(buildEnv, "CGO_ENABLED=0", "GOOS="+goos, "GOARCH="+goarch)
	if goarch == "arm" {
		buildEnv = append(buildEnv, "GOARM=7")
	}
	buildCmd.Env = buildEnv
	buildCmd.Stdout = os.Stdout
	buildCmd.Stderr = os.Stderr
	if err := buildCmd.Run(); err != nil {
		return "", fmt.Errorf("build target washmhost %s/%s: %w", goos, goarch, err)
	}
	return outPath, nil
}

func relaunchForPlatform(goos, goarch string, cwd string, guestArgs []string) error {
	outPath, err := buildWashmhostForPlatform(goos, goarch)
	if err != nil {
		return err
	}

	args := make([]string, 0, len(guestArgs)+1+len(washmhostMountSpecs)*2)
	if cwd != "" {
		args = append(args, "--cwd", cwd)
	}
	for _, ms := range washmhostMountSpecs {
		args = append(args, "--mount", ms)
	}
	if len(guestArgs) > 1 {
		args = append(args, guestArgs[1:]...)
	}
	runCmd := exec.Command(outPath, args...)
	runCmd.Stdin = os.Stdin
	runCmd.Stdout = os.Stdout
	runCmd.Stderr = os.Stderr
	runCmd.Env = os.Environ()
	if err := runCmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			os.Exit(exitErr.ExitCode())
		}
		return err
	}
	os.Exit(0)
	return nil
}

func main() {
	debugLog("entry: goos=%s goarch=%s argc=%d verbose=%t", runtime.GOOS, runtime.GOARCH, len(os.Args), os.Getenv("MOHABBAT_VERBOSE") == "1")
	for i, arg := range os.Args {
		if strings.HasPrefix(arg, "-") {
			debugLog("argv[%d]=%q", i, arg)
		} else {
			debugLog("argv[%d]=<redacted value, %d bytes>", i, len(arg))
		}
	}
	logTerminalState()
	platformOverride, cwd, parsedArgs, err := splitWashmhostArgs(os.Args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "washmhost: %v\n", err)
		os.Exit(1)
	}
	debugLog("arguments parsed: platform=%q cwd_supplied=%t guest_argc=%d",
		platformOverride, cwd != "", len(parsedArgs))
	if platformOverride != "" {
		goos, goarch, err := parsePlatformOverride(platformOverride)
		if err != nil {
			fmt.Fprintf(os.Stderr, "washmhost: %v\n", err)
			os.Exit(1)
		}
		if goos != runtime.GOOS || goarch != runtime.GOARCH {
			if err := relaunchForPlatform(goos, goarch, cwd, parsedArgs); err != nil {
				fmt.Fprintf(os.Stderr, "washmhost: %v\n", err)
				os.Exit(1)
			}
		}
	}

	// Host mode: capture workspace + toolchain location before the guest can chdir.

	initWatchdog()
	restoreConsole := setupConsoleUtf8()
	defer restoreConsole()

	exitCode := runHost(parsedArgs, cwd)
	debugLog("host returned exit_code=%d", exitCode)
	restoreConsole()
	if exitCode != 0 {
		os.Exit(exitCode)
	}
}

func logTerminalState() {
	if os.Getenv("MOHABBAT_VERBOSE") != "1" {
		return
	}
	for _, stream := range []struct {
		name string
		file *os.File
	}{
		{name: "stdin", file: os.Stdin},
		{name: "stdout", file: os.Stdout},
		{name: "stderr", file: os.Stderr},
	} {
		w, h, err := term.GetSize(int(stream.file.Fd()))
		debugLog("terminal %s: fd=%d is_tty=%t size=%dx%d size_error=%v",
			stream.name, stream.file.Fd(), term.IsTerminal(int(stream.file.Fd())), w, h, err)
	}
}

func runHost(parsedArgs []string, cwd string) int {
	guestArgs, err := decodeWashmhostGuestArgs(os.Getenv(washmhostGuestArgsEnv))
	if err != nil {
		fmt.Fprintf(os.Stderr, "washmhost: %v\n", err)
		return 1
	}
	parsedArgs = append(parsedArgs, guestArgs...)

	ref := os.Getenv("MOHABBAT_WASM_FD")
	debugLog("host startup: cwd=%q payload_ref=%q guest_argc=%d", cwd, ref, len(parsedArgs))
	if ref == "" {
		fmt.Fprintf(os.Stderr, "washmhost: MOHABBAT_WASM_FD not set\n")
		return 1
	}

	var r io.Reader
	if n, err := strconv.ParseUint(ref, 10, 64); err == nil {
		r = os.NewFile(uintptr(n), "wasm")
	} else {
		f, err := os.Open(ref)
		if err != nil {
			fmt.Fprintf(os.Stderr, "washmhost: failed to open payload: %v\n", err)
			return 1
		}
		defer f.Close()
		r = f
	}

	payloadBytes, err := io.ReadAll(r)
	if err != nil {
		fmt.Fprintf(os.Stderr, "washmhost: failed to read payload: %v\n", err)
		return 1
	}
	debugLog("payload read: bytes=%d", len(payloadBytes))

	argSlice := make([]string, len(parsedArgs))
	copy(argSlice, parsedArgs)
	ensurePosixOutputRunnable(argSlice)

	// Strip a leading "--" separator that `go run . -- [args]` passes through.
	if len(argSlice) > 1 && argSlice[1] == "--" {
		argSlice = append(argSlice[:1], argSlice[2:]...)
	}

	// When launched from brot:
	// - On Windows, if washmhost.exe is argSlice[0] and argSlice[1] is the vegetable, shift it.
	if len(argSlice) > 1 && strings.HasSuffix(strings.ToLower(argSlice[1]), ".bat") {
		argSlice = argSlice[1:]
	} else if _, err := strconv.ParseUint(ref, 10, 64); err != nil && !strings.HasSuffix(strings.ToLower(argSlice[0]), ".bat") {
		// ref is not a numeric FD, assume it is a path to the WASM file.
		argSlice[0] = ref
	}

	if cwd != "" {
		if err := os.Chdir(cwd); err != nil {
			fmt.Fprintf(os.Stderr, "washmhost: failed to chdir to %s: %v\n", cwd, err)
			return 1
		}
	}
	if current, err := os.Getwd(); err != nil {
		debugLog("current working directory query failed: %v", err)
	} else {
		debugLog("guest working directory: %q", current)
	}

	ctx := context.Background()
	cancel := func() {}
	if rawTimeout := os.Getenv(washmhostTestTimeoutEnv); rawTimeout != "" {
		timeout, err := time.ParseDuration(rawTimeout)
		if err != nil {
			fmt.Fprintf(os.Stderr, "washmhost: invalid %s value %q: %v\n", washmhostTestTimeoutEnv, rawTimeout, err)
			return 1
		}
		if timeout > 0 {
			ctx, cancel = context.WithTimeout(ctx, timeout)
		}
	}
	defer cancel()

	exitCode, err := RunWasm(ctx, payloadBytes, argSlice)
	if err != nil {
		fmt.Fprintf(os.Stderr, "washmhost: %v\n", err)
		if exitCode == 0 {
			return 1
		}
		return exitCode
	}
	return exitCode
}

func decodeWashmhostGuestArgs(raw string) ([]string, error) {
	if raw == "" {
		return nil, nil
	}
	var args []string
	if err := json.Unmarshal([]byte(raw), &args); err != nil {
		return nil, fmt.Errorf("decode %s: %w", washmhostGuestArgsEnv, err)
	}
	if args == nil {
		return nil, fmt.Errorf("decode %s: expected a JSON string array", washmhostGuestArgsEnv)
	}
	return args, nil
}
