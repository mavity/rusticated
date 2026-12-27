package mohabbat

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// BuildGoBrainWasm generates the Go stdlib overlay if needed and compiles a Go
// project to a rusticated WASM brain using mohabbat's per-project dep-patcher
// and overlay merger.
func BuildGoBrainWasm(ws, absProjectDir, outputWasm string, verbose bool) error {
	goroot, _, err := resolveGoroot(ws)
	if err != nil {
		return fmt.Errorf("cannot resolve GOROOT: %w", err)
	}
	if err := generateGoOverlay(ws, goroot, verbose); err != nil {
		return fmt.Errorf("generate Go overlay: %w", err)
	}
	return buildGoProjectWasm(ws, absProjectDir, outputWasm, verbose)
}

// buildGoProjectWasm compiles a Go project to rusticated WASM.
func buildGoProjectWasm(ws, absProjectDir, outputWasm string, verbose bool) error {
	overlayPath := filepath.Join(ws, "target", "overlay.json")
	goroot, rootSource, err := resolveGoroot(ws)
	if err != nil {
		return fmt.Errorf("cannot resolve GOROOT: %w", err)
	}
	buildDir := filepath.Join(ws, "target", "mohabbat-build")
	projectName := filepath.Base(absProjectDir)
	goTmpDir := filepath.Join(buildDir, projectName, "gotmp")
	goCacheDir := filepath.Join(buildDir, projectName, "gocache")
	for _, d := range []string{goTmpDir, goCacheDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return err
		}
	}

	goModDir := findGoMod(absProjectDir)
	if goModDir == "" {
		goModDir = absProjectDir
	}

	patchDir := goModDir
	workFile, err := EnsureDependencyTestGoWork(ws, goModDir)
	if err != nil {
		return fmt.Errorf("prepare dependency go.work: %w", err)
	}
	if workFile != "" {
		patchDir = filepath.Join(ws, "kabibi")
	}

	// Apply dependency patches to modules replaced by project-local rusticated-jit
	// copies. The project's go.mod resolves those copies directly; overlayExtra
	// contains only mappings needed for suffix-flipped file aliases.
	patchResult, err := applyWasip1DepPatches(ws, patchDir, goroot)
	if err != nil {
		return fmt.Errorf("wasip1 dep patches: %w", err)
	}

	// Determination of effective overlay: merge suffix-flip extras if any.
	effectiveOverlay := overlayPath
	if len(patchResult.overlayExtra) > 0 {
		mergedPath := filepath.Join(buildDir, projectName+"-overlay.json")
		effectiveOverlay, err = mergeOverlay(overlayPath, patchResult.overlayExtra, mergedPath)
		if err != nil {
			return fmt.Errorf("merge overlay: %w", err)
		}
	}

	vlogf(verbose, "🍆 SDK %s at %s\n", rootSource, goroot)
	vlogf(verbose, "🍆  Building Go project %s -> %s\n", absProjectDir, outputWasm)
	goBin := goBinFromRoot(goroot)

	meta := GetBuildMetadata(ws)
	ldflags := fmt.Sprintf("-s -w -X github.com/mavity/rusticated/kabibi/ui/shell.buildVersion=%s", meta.Version)
	args := []string{"build", "-buildmode=c-shared",
		"-overlay", effectiveOverlay,
		"-trimpath", "-ldflags=" + ldflags}
	tags := "gointl_zstd_slim"
	if verbose {
		tags = "verbose,gointl_zstd_slim"
	}
	args = append(args, "-tags="+tags, "-o", outputWasm, ".")
	cmd := exec.Command(goBin, args...)
	cmd.Dir = absProjectDir
	env := os.Environ()
	env = upsertEnv(env, "GOOS", "wasip1")
	env = upsertEnv(env, "GOARCH", "wasm")
	env = upsertEnv(env, "GOROOT", goroot)
	env = upsertEnv(env, "CGO_ENABLED", "0")
	env = upsertEnv(env, "GOTMPDIR", goTmpDir)
	env = upsertEnv(env, "GOCACHE", goCacheDir)
	if workFile != "" {
		env = upsertEnv(env, "GOWORK", workFile)
	}
	cmd.Env = env
	if err := runCmd(cmd, "go build "+filepath.Base(absProjectDir)+" (wasm)", verbose); err != nil {
		return fmt.Errorf("go build failed for %s: %w", absProjectDir, err)
	}
	vlogf(verbose, "🍆  Post-processing %s (rename _initialize -> run)\n", outputWasm)
	return postProcessWasm(outputWasm)
}

// BuildGoTestWasm generates the Go stdlib overlay if needed and compiles a Go
// package's tests (`go test -c -buildmode=c-shared`) to a rusticated WASM binary.
func BuildGoTestWasm(ws, absProjectDir, outputWasm string, verbose bool) error {
	return BuildGoTestWasmWithMod(ws, absProjectDir, outputWasm, "", verbose)
}

// BuildGoTestWasmWithMod is like BuildGoTestWasm, passing an optional -mod=<mode> flag.
func BuildGoTestWasmWithMod(ws, absProjectDir, outputWasm, modMode string, verbose bool) error {
	goroot, _, err := resolveGoroot(ws)
	if err != nil {
		return fmt.Errorf("cannot resolve GOROOT: %w", err)
	}
	if err := generateGoOverlay(ws, goroot, verbose); err != nil {
		return fmt.Errorf("generate Go overlay: %w", err)
	}
	return buildGoTestWasm(ws, absProjectDir, outputWasm, modMode, verbose)
}

// buildGoTestWasm compiles a Go project's tests to rusticated WASM.
func buildGoTestWasm(ws, absProjectDir, outputWasm, modMode string, verbose bool) error {
	absProjectDir = normalizeWindowsDrive(absProjectDir)
	overlayPath := filepath.Join(ws, "target", "overlay.json")
	goroot, rootSource, err := resolveGoroot(ws)
	if err != nil {
		return fmt.Errorf("cannot resolve GOROOT: %w", err)
	}
	buildDir := filepath.Join(ws, "target", "mohabbat-build")
	projectName := filepath.Base(absProjectDir)
	goTmpDir := filepath.Join(buildDir, projectName, "gotmp-test")
	goCacheDir := filepath.Join(buildDir, projectName, "gocache-test")
	for _, d := range []string{goTmpDir, goCacheDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return err
		}
	}

	goModDir := findGoMod(absProjectDir)
	if goModDir == "" {
		goModDir = absProjectDir
	}

	patchDir := goModDir
	workFile, err := EnsureDependencyTestGoWork(ws, goModDir)
	if err != nil {
		return fmt.Errorf("prepare dependency go.work: %w", err)
	}
	if workFile != "" {
		patchDir = filepath.Join(ws, "kabibi")
	}

	// Apply dependency patches to modules replaced by project-local rusticated-jit
	// copies. The project's go.mod resolves those copies directly; overlayExtra
	// contains only mappings needed for suffix-flipped file aliases.
	patchResult, err := applyWasip1DepPatches(ws, patchDir, goroot)
	if err != nil {
		return fmt.Errorf("wasip1 dep patches: %w", err)
	}

	// Determination of effective overlay: merge suffix-flip extras if any.
	effectiveOverlay := overlayPath
	if len(patchResult.overlayExtra) > 0 {
		mergedPath := filepath.Join(buildDir, projectName+"-test-overlay.json")
		effectiveOverlay, err = mergeOverlay(overlayPath, patchResult.overlayExtra, mergedPath)
		if err != nil {
			return fmt.Errorf("merge overlay: %w", err)
		}
	}

	vlogf(verbose, "🍆 SDK %s at %s\n", rootSource, goroot)
	vlogf(verbose, "🍆  Building Go tests %s -> %s\n", absProjectDir, outputWasm)
	goBin := goBinFromRoot(goroot)

	args := []string{"test", "-c", "-buildmode=c-shared",
		"-overlay", effectiveOverlay,
		"-trimpath", "-ldflags=-s -w"}
	if modMode != "" {
		args = append(args, "-mod="+modMode)
	}
	tags := "gointl_zstd_slim"
	if verbose {
		tags = "verbose,gointl_zstd_slim"
	}
	args = append(args, "-tags="+tags, "-o", outputWasm, ".")
	cmd := exec.Command(goBin, args...)
	cmd.Dir = absProjectDir
	env := os.Environ()
	env = upsertEnv(env, "GOOS", "wasip1")
	env = upsertEnv(env, "GOARCH", "wasm")
	env = upsertEnv(env, "GOROOT", goroot)
	env = upsertEnv(env, "CGO_ENABLED", "0")
	env = upsertEnv(env, "GOTMPDIR", goTmpDir)
	env = upsertEnv(env, "GOCACHE", goCacheDir)
	if workFile != "" {
		env = upsertEnv(env, "GOWORK", workFile)
	}
	cmd.Env = env
	if err := runCmd(cmd, "go test -c "+filepath.Base(absProjectDir)+" (wasm)", verbose); err != nil {
		return fmt.Errorf("go test -c failed for %s: %w", absProjectDir, err)
	}
	vlogf(verbose, "🍆  Post-processing %s (rename _initialize -> run)\n", outputWasm)
	return postProcessWasm(outputWasm)
}

// buildBrainWasm compiles mohabbat itself as the WASM brain.
func buildBrainWasm(ws, outputWasm string, verbose bool) error {
	overlayPath := filepath.Join(ws, "target", "overlay.json")
	goroot, rootSource, err := resolveGoroot(ws)
	if err != nil {
		return fmt.Errorf("cannot resolve GOROOT for brain build: %w", err)
	}
	buildDir := filepath.Dir(outputWasm)
	goTmpDir := filepath.Join(buildDir, "brain-gotmp")
	goCacheDir := filepath.Join(buildDir, "brain-gocache")
	for _, d := range []string{goTmpDir, goCacheDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return err
		}
	}
	vlogf(verbose, "🍆 SDK %s at %s\n", rootSource, goroot)
	vlogf(verbose, "🍆  Building brain WASM -> %s\n", outputWasm)
	goBin := goBinFromRoot(goroot)
	args := []string{"build", "-buildmode=c-shared",
		"-overlay", overlayPath,
		"-trimpath", "-ldflags=-s -w"}
	if verbose {
		args = append(args, "-tags=verbose")
	}
	args = append(args, "-o", outputWasm, ".")
	cmd := exec.Command(goBin, args...)
	cmd.Dir = ws
	env := os.Environ()
	env = upsertEnv(env, "GOOS", "wasip1")
	env = upsertEnv(env, "GOARCH", "wasm")
	env = upsertEnv(env, "GOROOT", goroot)
	env = upsertEnv(env, "CGO_ENABLED", "0")
	env = upsertEnv(env, "GOTMPDIR", goTmpDir)
	env = upsertEnv(env, "GOCACHE", goCacheDir)
	cmd.Env = env
	if err := runCmd(cmd, "go build brain (wasm)", verbose); err != nil {
		return fmt.Errorf("brain WASM build failed: %w", err)
	}
	return postProcessWasm(outputWasm)
}

// goBuildPIE reports whether the native washmhost for slot s is built as a
// position-independent executable. Without purego/dynamic-imports, Go produces
// a pure static binary with no PT_INTERP when -buildmode=pie is omitted, allowing
// direct kernel execution across glibc, musl, and Android alike.
func goBuildPIE(s slot) bool {
	return false
}

func goBuild(ws, pkgDir string, s slot, buildDir string, verbose bool) error {
	outPath := washmhostPath(buildDir, s)
	goTmpDir := filepath.Join(buildDir, pkgDir, "gotmp", s.name)
	goCacheDir := filepath.Join(buildDir, pkgDir, "gocache", s.name)
	if err := os.MkdirAll(goTmpDir, 0o755); err != nil {
		return fmt.Errorf("create GOTMPDIR %s: %w", goTmpDir, err)
	}
	if err := os.MkdirAll(goCacheDir, 0o755); err != nil {
		return fmt.Errorf("create GOCACHE %s: %w", goCacheDir, err)
	}

	// Option B: Use a temporary .dat file for the build instead of the default
	// a.out.exe to avoid aggressive Windows Defender scanning.
	// Note: go build -o - is avoided here because on some Windows environments
	// it incorrectly creates a literal file named "-" instead of streaming.
	meta := GetBuildMetadata(ws)
	slotPlatform := fmt.Sprintf("%s-%s", s.goos, s.goarch)
	ldFlags := fmt.Sprintf("-s -w -X main.BuildVersion=%s -X main.BuildTime=%s -X main.BuildPlatform=%s",
		meta.Version, meta.Time, slotPlatform)

	tmpOut := filepath.Join(goTmpDir, "build.dat")
	args := []string{"build", "-trimpath", "-ldflags=" + ldFlags}
	if goBuildPIE(s) {
		// Static-PIE (ET_DYN): Android's linker rejects ET_EXEC with
		// "unexpected e_type: 2"; desktop Linux runs PIE just as well.
		args = append(args, "-buildmode=pie")
	}
	if verbose {
		args = append(args, "-tags=verbose")
	}
	args = append(args, "-o", tmpOut, ".")
	cmd := exec.Command("go", args...)
	cmd.Dir = filepath.Join(ws, pkgDir)
	env := os.Environ()
	env = upsertEnv(env, "CGO_ENABLED", "0")
	env = upsertEnv(env, "GOOS", s.goos)
	env = upsertEnv(env, "GOARCH", s.goarch)
	if s.goarm != "" {
		env = upsertEnv(env, "GOARM", s.goarm)
	}
	env = upsertEnv(env, "GOTMPDIR", goTmpDir)
	env = upsertEnv(env, "GOCACHE", goCacheDir)
	env = upsertEnv(env, "TMP", goTmpDir)
	env = upsertEnv(env, "TEMP", goTmpDir)
	cmd.Env = env

	vlogf(verbose, "🍆    go build %s for %s -> %s\n", pkgDir, s.name, filepath.Base(outPath))
	if err := runCmd(cmd, fmt.Sprintf("go build %s for %s", pkgDir, s.name), verbose); err != nil {
		return fmt.Errorf("%s build failed for %s: %w", pkgDir, s.name, err)
	}

	buildResult, err := os.ReadFile(tmpOut)
	if err != nil {
		return fmt.Errorf("read build result %s: %w", tmpOut, err)
	}

	if len(buildResult) == 0 {
		return fmt.Errorf("%s build for %s produced 0 bytes", pkgDir, s.name)
	}

	if err := writeFileIfChangedMode(outPath, buildResult, 0o755); err != nil {
		return fmt.Errorf("write %s to %s: %w", pkgDir, outPath, err)
	}
	return nil
}

func normalizeWindowsDrive(p string) string {
	if len(p) >= 2 && p[1] == ':' {
		return strings.ToUpper(p[:1]) + p[1:]
	}
	return p
}

// EnsureDependencyTestGoWork generates a temporary go.work file injecting
// kabibi/go.mod's canonical replace directives when absModuleDir is a
// dependency module (under mohabbat/rusticated-jit or outside the workspace).
// Returns "" for normal workspace modules.
func EnsureDependencyTestGoWork(ws, absModuleDir string) (string, error) {
	if !isDependencyModuleDir(ws, absModuleDir) {
		return "", nil
	}
	absModuleDir = normalizeWindowsDrive(absModuleDir)
	kabibiDir := filepath.Join(ws, "kabibi")
	gomodBytes, err := os.ReadFile(filepath.Join(kabibiDir, "go.mod"))
	if err != nil {
		return "", fmt.Errorf("read kabibi/go.mod: %w", err)
	}
	selfMod := parseGoModModulePath(absModuleDir)
	replaces := parseGoModReplaces(string(gomodBytes), kabibiDir, selfMod)
	var sb strings.Builder
	sb.WriteString("go 1.27.1\n\n")
	fmt.Fprintf(&sb, "use %q\n", absModuleDir)
	if len(replaces) > 0 {
		sb.WriteString("\nreplace (\n")
		for _, r := range replaces {
			fmt.Fprintf(&sb, "\t%s\n", r)
		}
		sb.WriteString(")\n")
	}
	buildDir := filepath.Join(ws, "target", "mohabbat-build")
	if err := os.MkdirAll(buildDir, 0o755); err != nil {
		return "", err
	}
	workPath := filepath.Join(buildDir, filepath.Base(absModuleDir)+"-dep-test.work")
	if err := writeFileIfChangedMode(workPath, []byte(sb.String()), 0o644); err != nil {
		return "", err
	}
	return workPath, nil
}

func isDependencyModuleDir(ws, absDir string) bool {
	jitRoot := filepath.Clean(filepath.Join(ws, "mohabbat", "rusticated-jit"))
	cleanDir := filepath.Clean(absDir)
	cleanWS := filepath.Clean(ws)
	if rel, err := filepath.Rel(jitRoot, cleanDir); err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return true
	}
	if rel, err := filepath.Rel(cleanWS, cleanDir); err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return true
	}
	return false
}

func parseGoModModulePath(absModuleDir string) string {
	data, err := os.ReadFile(filepath.Join(absModuleDir, "go.mod"))
	if err != nil {
		return ""
	}
	for _, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(raw)
		if strings.HasPrefix(line, "module ") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				return fields[1]
			}
		}
	}
	return ""
}

func parseGoModReplaces(gomodContent, baseDir, skipModule string) []string {
	var replaces []string
	inReplace := false
	resolveLine := func(entry string) string {
		if idx := strings.Index(entry, "//"); idx >= 0 {
			entry = entry[:idx]
		}
		entry = strings.TrimSpace(entry)
		if entry == "" {
			return ""
		}
		parts := strings.SplitN(entry, "=>", 2)
		if len(parts) != 2 {
			return ""
		}
		lhs := strings.TrimSpace(parts[0])
		if skipModule != "" {
			lhsFields := strings.Fields(lhs)
			if len(lhsFields) > 0 && lhsFields[0] == skipModule {
				return ""
			}
		}
		rhs := strings.TrimSpace(parts[1])
		if strings.HasPrefix(rhs, ".") || strings.HasPrefix(rhs, "/") || filepath.IsAbs(rhs) {
			if !filepath.IsAbs(rhs) {
				rhs = filepath.Clean(filepath.Join(baseDir, filepath.FromSlash(rhs)))
			}
			rhs = fmt.Sprintf("%q", filepath.ToSlash(rhs))
		}
		return lhs + " => " + rhs
	}
	for _, raw := range strings.Split(gomodContent, "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "//") {
			continue
		}
		if line == "replace (" {
			inReplace = true
			continue
		}
		if inReplace {
			if line == ")" {
				inReplace = false
				continue
			}
			if r := resolveLine(line); r != "" {
				replaces = append(replaces, r)
			}
			continue
		}
		if strings.HasPrefix(line, "replace ") {
			if r := resolveLine(strings.TrimPrefix(line, "replace ")); r != "" {
				replaces = append(replaces, r)
			}
		}
	}
	return replaces
}
