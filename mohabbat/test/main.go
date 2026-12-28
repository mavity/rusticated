package test

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// Options configures a Mohabbat test run.
type Options struct {
	Filters      []string
	Platforms    []string
	IdleTimeout  time.Duration
	SuiteTimeout time.Duration
}

type platformSet map[string]bool

func (p platformSet) has(name string) bool {
	return p[name]
}

var validPlatforms = map[string][]string{
	"native":        {"native"},
	"x64-emulated":  {"x64-emulated"},
	"wasm":          {"wasm-mohabbat", "wasm-node"},
	"wasm-mohabbat": {"wasm-mohabbat"},
	"wasm-node":     {"wasm-node"},
	"rust":          {"rust"},
	"zig":           {"zig"},
	"node":          {"node"},
}

func resolvePlatforms(raw []string) (platformSet, error) {
	set := make(platformSet)
	if len(raw) == 0 {
		for _, targets := range validPlatforms {
			for _, t := range targets {
				set[t] = true
			}
		}
		return set, nil
	}
	for _, entry := range raw {
		for _, part := range strings.Split(entry, ",") {
			name := strings.ToLower(strings.TrimSpace(part))
			if name == "" {
				continue
			}
			targets, ok := validPlatforms[name]
			if !ok {
				return nil, fmt.Errorf("unknown test platform %q (valid: native, x64-emulated, wasm, wasm-mohabbat, wasm-node, rust, zig, node)", name)
			}
			for _, t := range targets {
				set[t] = true
			}
		}
	}
	if len(set) == 0 {
		return nil, fmt.Errorf("no test platforms selected")
	}
	return set, nil
}

// Run executes the Mohabbat test suite with the given options.
func Run(opts Options) error {
	idleTimeout := opts.IdleTimeout
	if idleTimeout <= 0 {
		idleTimeout = 3 * time.Minute
	}
	suiteTimeout := opts.SuiteTimeout
	if suiteTimeout <= 0 {
		suiteTimeout = 30 * time.Minute
	}
	platforms, err := resolvePlatforms(opts.Platforms)
	if err != nil {
		return err
	}

	root, err := findWorkspaceRoot()
	if err != nil {
		return err
	}
	run, err := newTestRun(root, idleTimeout, suiteTimeout, parseFilters(opts.Filters), platforms)
	if err != nil {
		return err
	}
	fmt.Printf("🧪 Mohabbat test run: %s\n", run.logDir)

	if runtime.GOOS == "windows" && (platforms.has("wasm-mohabbat") || platforms.has("rust")) {
		run.buildHost()
	}
	if platforms.has("native") {
		run.runNativeGo()
	}
	if platforms.has("x64-emulated") {
		run.runX64EmulatedGo()
	}
	if platforms.has("wasm-mohabbat") || platforms.has("wasm-node") {
		run.runWasmGo()
	}
	if platforms.has("native") {
		run.runKabibiVegetableSmoke()
		run.runKabibiRustVegetableSmoke()
	}
	if platforms.has("rust") {
		run.runRustWasm()
	}
	if platforms.has("zig") {
		run.runZig()
	}
	if platforms.has("node") {
		run.runNode()
	}

	return run.finish()
}

func findWorkspaceRoot() (string, error) {
	cwd, err := os.Getwd()
	if err != nil {
		return "", fmt.Errorf("get current directory: %w", err)
	}
	for dir := cwd; ; dir = filepath.Dir(dir) {
		if fileExists(filepath.Join(dir, "go.mod")) &&
			fileExists(filepath.Join(dir, "mohabbat", "pal", "abi", "guest.zig")) {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
	}
	return "", fmt.Errorf("could not locate workspace root from %s", cwd)
}

func fileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func parseFilters(raw []string) []string {
	var result []string
	for _, item := range raw {
		for _, entry := range strings.Split(item, ",") {
			if entry = strings.TrimSpace(entry); entry != "" {
				result = append(result, filepath.ToSlash(entry))
			}
		}
	}
	return result
}
