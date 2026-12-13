package mohabbat

import (
	"os/exec"
	"runtime"
	"strings"
	"sync"
)

var (
	rustToolchainOnce sync.Once
	rustToolchainName string
)

// resolveRustToolchain returns an explicit rustup toolchain name when running
// on Windows with an MSVC active toolchain that lacks link.exe and has a
// matching GNU toolchain installed. Otherwise it returns "" to use the active
// toolchain directly.
func resolveRustToolchain() string {
	rustToolchainOnce.Do(func() {
		if runtime.GOOS != "windows" {
			return
		}
		out, err := exec.Command("rustc", "-vV").Output()
		if err != nil {
			return
		}
		var hostTriple string
		for _, line := range strings.Split(string(out), "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "host: ") {
				hostTriple = strings.TrimPrefix(line, "host: ")
				break
			}
		}
		_, linkErr := exec.LookPath("link.exe")
		hasLinkExe := linkErr == nil
		if !strings.HasSuffix(hostTriple, "-pc-windows-msvc") || hasLinkExe {
			return
		}
		listOut, err := exec.Command("rustup", "toolchain", "list").Output()
		if err != nil {
			return
		}
		rustToolchainName = selectWindowsGNUToolchain(hostTriple, hasLinkExe, string(listOut))
	})
	return rustToolchainName
}

func selectWindowsGNUToolchain(hostTriple string, hasLinkExe bool, toolchainsOutput string) string {
	if !strings.HasSuffix(hostTriple, "-pc-windows-msvc") || hasLinkExe {
		return ""
	}
	gnuTriple := strings.TrimSuffix(hostTriple, "-pc-windows-msvc") + "-pc-windows-gnu"
	preferred := "nightly-" + gnuTriple
	var fallback string
	for _, line := range strings.Split(toolchainsOutput, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		tc := fields[0]
		if tc == preferred {
			return tc
		}
		if fallback == "" && (tc == gnuTriple || strings.HasSuffix(tc, "-"+gnuTriple)) {
			fallback = tc
		}
	}
	return fallback
}

func rustCommand(tool string, args ...string) *exec.Cmd {
	if tc := resolveRustToolchain(); tc != "" {
		runArgs := make([]string, 0, 3+len(args))
		runArgs = append(runArgs, "run", tc, tool)
		runArgs = append(runArgs, args...)
		return exec.Command("rustup", runArgs...)
	}
	return exec.Command(tool, args...)
}
