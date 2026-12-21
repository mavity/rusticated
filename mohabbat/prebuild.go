package mohabbat

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
)

func init() {
	prebuildFn = runPrebuild
}

// runPrebuild is the Go port of prebuild/src/main.rs.
// It generates rusticated target specs, builds the sysroot for each target,
// writes config.toml, and generates target/overlay.json for Go projects.
func runPrebuild(ws string, verbose bool, scope PrebuildScope) error {
	if runtime.GOOS == "wasip1" {
		// When running inside a vegetable (WASM guest), we assume prebuild
		// artifacts already exist in the 'target' directory, as we cannot
		// run rustc/cargo/go compilers in the restricted WASM environment.
		vlogf(verbose, "🍆  Vegetable context: skipping prebuild steps\n")
		return nil
	}

	if scope != PrebuildScopeGoOnly {
		if err := buildTargetSpecs(ws, verbose, scope); err != nil {
			return fmt.Errorf("target spec generation: %w", err)
		}
	}

	if scope != PrebuildScopeRustWasmOnly {
		goroot, rootSource, err := resolveGoroot(ws)
		if err != nil {
			return fmt.Errorf("resolving GOROOT: %w", err)
		}
		if err := generateGoOverlay(ws, goroot, verbose); err != nil {
			return fmt.Errorf("overlay generation: %w", err)
		}
		vlogf(verbose, "🍆  SDK %s at %s\n", rootSource, goroot)

		if err := buildDloadWorkers(ws, verbose); err != nil {
			return fmt.Errorf("dload workers build: %w", err)
		}

		if err := ApplyKwemuOverlay(ws, verbose); err != nil {
			return fmt.Errorf("kwemu overlay: %w", err)
		}
	}
	vlogf(verbose, "🍆  Prebuild complete.\n")
	return nil
}

// buildTargetSpecs generates rusticated JSON target specs, builds the sysroot
// for each target, and writes target/rusticated-spec/config.toml.
func buildTargetSpecs(ws string, verbose bool, scope PrebuildScope) error {
	// Get host triple from rustc.
	out, err := rustCommand("rustc", "-vV").Output()
	if err != nil {
		return fmt.Errorf("rustc -vV failed: %w", err)
	}
	host := ""
	for _, line := range strings.Split(string(out), "\n") {
		if strings.HasPrefix(line, "host: ") {
			host = strings.TrimSpace(strings.TrimPrefix(line, "host: "))
		}
	}
	if host == "" {
		return fmt.Errorf("rustc -vV did not report host triple")
	}

	baseTargets := [][2]string{
		{"x86_64-pc-windows-gnullvm", "x86_64-rusticated-windows-gnullvm"},
		{"x86_64-unknown-linux-gnu", "x86_64-rusticated-linux"},
		{"aarch64-pc-windows-gnullvm", "aarch64-rusticated-windows-gnullvm"},
		{"aarch64-unknown-linux-gnu", "aarch64-rusticated-linux"},
		{"wasm32-unknown-unknown", "wasm32-rusticated-unknown-unknown"},
	}

	specDir := filepath.Join(ws, "target", "rusticated-spec")
	if err := os.MkdirAll(specDir, 0o755); err != nil {
		return err
	}
	// Clear the config to avoid tainting the build-std below.
	if err := writeFileIfChanged(filepath.Join(specDir, "config.toml"), nil); err != nil {
		return err
	}

	// Compute rust_target_path (forward-slash, no \\?\ prefix).
	absSpecDir, err := filepath.EvalSymlinks(specDir)
	if err != nil {
		absSpecDir = specDir
	}
	absSpecDir = cleanWindowsPath(absSpecDir)
	rustTargetPath := filepath.ToSlash(absSpecDir)

	var configTOML strings.Builder
	var builtTargets []string
	var configMu sync.Mutex

	var targetsToBuild [][2]string
	for _, bt := range baseTargets {
		if scope == PrebuildScopeRustWasmOnly && bt[0] != "wasm32-unknown-unknown" {
			continue // Skip non-wasm targets when only WASM is requested
		}
		targetsToBuild = append(targetsToBuild, bt)
	}

	var wg sync.WaitGroup
	errCh := make(chan error, len(targetsToBuild))

	for _, bt := range targetsToBuild {
		wg.Add(1)
		go func(baseName, customName string) {
			defer wg.Done()

			vlogf(verbose, "🍆  Processing target: %s -> %s\n", baseName, customName)

			// Get target spec JSON from rustc.
			specOut, err := rustCommand("rustc", "-Z", "unstable-options",
				"--print", "target-spec-json", "--target", baseName).Output()
			if err != nil {
				fmt.Printf("🍆    Skipping %s (rustc error)\n", baseName)
				return
			}
			var spec map[string]interface{}
			if err := json.Unmarshal(specOut, &spec); err != nil {
				fmt.Printf("🍆    Skipping %s (JSON parse error: %v)\n", baseName, err)
				return
			}

			isWindowsMSVC := strings.Contains(baseName, "-windows-msvc")
			isWindowsGNU := strings.Contains(baseName, "-windows-gnu") ||
				strings.Contains(baseName, "-windows-gnullvm")

			spec["panic-strategy"] = "abort"

			if strings.Contains(baseName, "-linux-") {
				spec["os"] = "linux"
				spec["position-independent-executables"] = true
				spec["relocation-model"] = "pic"
				extendPreLinkArgs(spec, "gnu-lld", []string{"-pie"})
				extendPreLinkArgs(spec, "gnu-lld-cc", []string{"-pie"})
			}

			// Set target-family based on base_target.
			var families []interface{}
			switch {
			case strings.Contains(baseName, "-linux-"):
				families = []interface{}{"unix", "rusticated"}
			case strings.Contains(baseName, "-darwin") || strings.Contains(baseName, "-freebsd"):
				families = []interface{}{"unix", "rusticated"}
			case strings.Contains(baseName, "-windows-"):
				families = []interface{}{"windows", "rusticated"}
			case strings.HasPrefix(baseName, "wasm32-"):
				families = []interface{}{"wasm", "rusticated"}
			default:
				families = []interface{}{"rusticated"}
			}
			spec["target-family"] = families

			if isWindowsMSVC {
				extendPreLinkArgs(spec, "msvc", []string{
					"/NOLOGO", "/NXCOMPAT", "/DYNAMICBASE",
					"/ENTRY:mainCRTStartup", "/SUBSYSTEM:CONSOLE",
					"/FORCE:MULTIPLE", "/NODEFAULTLIB",
				})
				extendPreLinkArgs(spec, "lld-link", []string{
					"/NOLOGO", "/NXCOMPAT", "/DYNAMICBASE",
					"/ENTRY:mainCRTStartup", "/SUBSYSTEM:CONSOLE",
					"/FORCE:MULTIPLE", "/NODEFAULTLIB",
				})
			}

			if isWindowsGNU {
				spec["late-link-args"] = map[string]interface{}{}
				archArg := "i386pep"
				if strings.HasPrefix(baseName, "aarch64") {
					archArg = "arm64pe"
				}
				extendPreLinkArgs(spec, "gnu", []string{"-m", archArg, "--entry=mainCRTStartup", "--subsystem=console"})
				extendPreLinkArgs(spec, "gnu-cc", []string{"-nolibc", "--unwindlib=none", "-m", archArg, "-Wl,--entry=mainCRTStartup", "-Wl,--subsystem=console"})
				extendPreLinkArgs(spec, "gnu-lld", []string{"-m", archArg, "--entry=mainCRTStartup", "--subsystem=console"})
				extendPreLinkArgs(spec, "gnu-lld-cc", []string{"-nolibc", "--unwindlib=none", "-m", archArg, "-Wl,--entry=mainCRTStartup", "-Wl,--subsystem=console"})
			}

			if strings.Contains(baseName, "-linux-gnu") {
				spec["late-link-args"] = map[string]interface{}{
					"gnu":        []interface{}{"-nostdlib"},
					"gcc":        []interface{}{"-nostdlib"},
					"gnu-cc":     []interface{}{"-nostdlib"},
					"gnu-lld":    []interface{}{"-nostdlib"},
					"gnu-lld-cc": []interface{}{"-nostdlib"},
				}
				spec["no-default-libraries"] = true
				extendPreLinkArgs(spec, "gnu-lld", []string{"-nostdlib", "--no-dynamic-linker", "--build-id=none"})
				extendPreLinkArgs(spec, "gnu-lld-cc", []string{"-nostdlib", "-nodefaultlibs", "-nostartfiles", "-Wl,--build-id=none"})
				extendPreLinkArgs(spec, "gnu", []string{"-nostdlib"})
				extendPreLinkArgs(spec, "gnu-cc", []string{"-nostdlib", "-nodefaultlibs", "-nostartfiles"})
				extendPreLinkArgs(spec, "gcc", []string{"-nostdlib", "-nodefaultlibs", "-nostartfiles"})
				spec["linker-flavor"] = "gnu-lld"
			}

			spec["crt-static-respected"] = true
			spec["no-default-libraries"] = true
			if isWindowsMSVC || isWindowsGNU {
				spec["crt-static-default"] = true
			}
			if strings.Contains(baseName, "-windows-gnullvm") {
				spec["linker"] = "rust-lld"
				spec["linker-flavor"] = "gnu-lld"
			}
			if strings.Contains(baseName, "-linux-gnu") {
				spec["linker"] = "rust-lld"
				spec["linker-flavor"] = "gnu-lld"
				spec["env"] = ""
			}

			disableTargetStdMetadata(spec)

			// Write JSON spec.
			specJSON, err := json.MarshalIndent(spec, "", "  ")
			if err != nil {
				errCh <- fmt.Errorf("marshal spec for %s: %w", customName, err)
				return
			}
			jsonPath := filepath.Join(specDir, customName+".json")
			if err := writeFileIfChanged(jsonPath, specJSON); err != nil {
				errCh <- err
				return
			}

			// Build sysroot for this target.
			existingRustflags := os.Getenv("RUSTFLAGS")
			rustflags := "-Zunstable-options --cfg backtrace_in_libstd -Zembed-metadata=yes"
			if existingRustflags != "" {
				rustflags = existingRustflags + " " + rustflags
			}
			if strings.Contains(baseName, "-linux-gnu") {
				rustflags += " -A explicit-builtin-cfgs-in-flags --cfg rusticated_linux"
			}

			targetArg := customName
			if !strings.Contains(customName, "wasm32") {
				absJSON, err := filepath.EvalSymlinks(jsonPath)
				if err != nil {
					absJSON = jsonPath
				}
				targetArg = filepath.ToSlash(cleanWindowsPath(absJSON))
			}

			// Isolate this target's build to its own target directory to bypass Cargo's workspace lock
			targetDir := filepath.Join(ws, "target", "sysroot-"+customName)

			// runBuild constructs a fresh cargo invocation each call (an *exec.Cmd
			// is single-use).
			runBuild := func() error {
				buildCmd := rustCommand("cargo",
					"build", "-p", "rusticated", "--release",
					"-Z", "build-std=core,alloc,compiler_builtins",
					"-Z", "build-std-features=compiler-builtins-mem",
					"--config", "unstable.json-target-spec=true",
					"--target", targetArg)
				buildCmd.Env = upsertEnv(os.Environ(), "RUSTFLAGS", rustflags)
				buildCmd.Env = upsertEnv(buildCmd.Env, "RUST_TARGET_PATH", rustTargetPath)
				buildCmd.Env = upsertEnv(buildCmd.Env, "CARGO_TARGET_DIR", targetDir)
				buildCmd.Dir = ws
				return runCmd(buildCmd, "sysroot build "+customName, verbose)
			}

			vlogf(verbose, "🍆    Building sysroot for %s\n", customName)
			if err := runBuild(); err != nil {
				errCh <- fmt.Errorf("sysroot build failed for %s: %w", customName, err)
				return
			}

			// Cargo can place build-std artifacts in nested build/*/out directories.
			releaseDir := filepath.Join(targetDir, customName, "release")
			paths, dependencyDirs, err := collectRlibArtifacts(releaseDir)
			if err != nil {
				errCh <- fmt.Errorf("collect rlib artifacts in %s: %w", releaseDir, err)
				return
			}

			if _, ok := paths["std"]; !ok {
				errCh <- fmt.Errorf("missing built artifact for std in %s", releaseDir)
				return
			}

			// Build rusticated-test (libtest) against the freshly built sysroot.
			testManifest := filepath.Join(ws, "rusticated-test", "Cargo.toml")
			if _, statErr := os.Stat(testManifest); statErr == nil {
				testTargetDir := filepath.Join(ws, "target", "sysroot-libtest-"+customName)

				var testFlags strings.Builder
				testFlags.WriteString(rustflags)
				for _, crate := range []string{"std", "core", "alloc", "compiler_builtins"} {
					if path, ok := paths[crate]; ok {
						fmt.Fprintf(&testFlags, " --extern %s=%s", crate, path)
					}
				}
				for _, dependencyDir := range dependencyDirs {
					fmt.Fprintf(&testFlags, " -L dependency=%s", dependencyDir)
				}

				newTestCmd := func() *exec.Cmd {
					cmd := rustCommand("cargo",
						"build", "--manifest-path", testManifest, "--release",
						"--config", "unstable.json-target-spec=true",
						"--target", targetArg)
					cmd.Env = upsertEnv(os.Environ(), "RUSTFLAGS", testFlags.String())
					cmd.Env = upsertEnv(cmd.Env, "RUST_TARGET_PATH", rustTargetPath)
					cmd.Env = upsertEnv(cmd.Env, "CARGO_TARGET_DIR", testTargetDir)
					cmd.Dir = ws
					return cmd
				}

				testLabel := "sysroot test build " + customName
				testOut, err := runCmdWithOutput(newTestCmd(), testLabel, verbose, true)
				if err != nil && isStaleSysrootCacheError(testOut) {
					vlogf(verbose, "🍆  Stale sysroot cache for %s libtest; cleaning %s and retrying...\n", customName, testTargetDir)
					if cleanErr := os.RemoveAll(testTargetDir); cleanErr != nil {
						errCh <- fmt.Errorf("remove stale libtest target dir for %s: %w", customName, cleanErr)
						return
					}
					err = runCmd(newTestCmd(), testLabel, verbose)
				} else if err != nil && !verbose {
					printCapturedFailure(testLabel, []byte(testOut))
				}
				if err != nil {
					errCh <- fmt.Errorf("sysroot test build failed for %s: %w", customName, err)
					return
				}

				testReleaseDir := filepath.Join(testTargetDir, customName, "release")
				testPaths, _, err := collectRlibArtifacts(testReleaseDir)
				if err != nil {
					errCh <- fmt.Errorf("collect rusticated-test rlib artifacts in %s: %w", testReleaseDir, err)
					return
				}
				if testPath, ok := testPaths["test"]; ok {
					paths["test"] = testPath
					dependencyDirs = appendSlashDependencyDir(dependencyDirs, testPath)
				}
			}

			configMu.Lock()
			var entry strings.Builder
			fmt.Fprintf(&entry, "[target.%s]\nrustflags = [\n", customName)
			entry.WriteString("    \"-Zunstable-options\",\n")
			entry.WriteString("    \"--cfg\", \"backtrace_in_libstd\",\n")
			for _, crate := range []string{"std", "core", "alloc", "compiler_builtins", "test"} {
				if path, ok := paths[crate]; ok {
					fmt.Fprintf(&entry, "    \"--extern\", \"%s=%s\",\n", crate, path)
				}
			}
			for _, dependencyDir := range dependencyDirs {
				fmt.Fprintf(&entry, "    \"-L\", \"dependency=%s\",\n", dependencyDir)
			}
			if strings.Contains(customName, "-linux") {
				entry.WriteString("    \"--cfg\", \"rusticated_linux\",\n")
			}
			entry.WriteString("]\n\n")
			configTOML.WriteString(entry.String())
			builtTargets = append(builtTargets, customName)
			configMu.Unlock()

			vlogf(verbose, "🍆    sysroot built: %s\n", customName)
		}(bt[0], bt[1])
	}

	wg.Wait()
	close(errCh)

	for err := range errCh {
		if err != nil {
			return err
		}
	}

	if len(builtTargets) == 0 {
		return fmt.Errorf("no rusticated targets were successfully built")
	}

	hostTarget := selectHostTarget(host, builtTargets)
	absJSON := filepath.ToSlash(cleanWindowsPath(filepath.Join(absSpecDir, hostTarget+".json")))

	var finalConfig strings.Builder
	fmt.Fprintf(&finalConfig, "[env]\nRUST_TARGET_PATH = %q\n\n", rustTargetPath)
	fmt.Fprintf(&finalConfig, "[build]\ntarget = %q\n\n", absJSON)
	finalConfig.WriteString("[unstable]\njson-target-spec = true\n\n")
	finalConfig.WriteString(configTOML.String())

	configPath := filepath.Join(specDir, "config.toml")
	if err := writeFileIfChanged(configPath, []byte(finalConfig.String())); err != nil {
		return fmt.Errorf("write config.toml: %w", err)
	}
	vlogf(verbose, "🍆  Wrote %s\n", configPath)
	return nil
}

func disableTargetStdMetadata(spec map[string]interface{}) {
	metadata, ok := spec["metadata"].(map[string]interface{})
	if !ok || metadata == nil {
		metadata = map[string]interface{}{}
		spec["metadata"] = metadata
	}
	metadata["std"] = false

	if support, ok := metadata["standard_library_support"].(map[string]interface{}); ok {
		for _, key := range []string{"default", "supported"} {
			crates, ok := support[key].([]interface{})
			if !ok {
				continue
			}
			filtered := make([]interface{}, 0, len(crates))
			for _, crate := range crates {
				if crate != "std" {
					filtered = append(filtered, crate)
				}
			}
			support[key] = filtered
		}
	}
}

func collectRlibArtifacts(releaseDir string) (map[string]string, []string, error) {
	paths := map[string]string{}
	modTimes := map[string]int64{}

	err := filepath.WalkDir(releaseDir, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".rlib") {
			return nil
		}
		filename := entry.Name()
		if !strings.HasPrefix(filename, "lib") {
			return nil
		}
		stripped := strings.TrimSuffix(filename[3:], ".rlib")
		crateName := stripped
		if idx := strings.LastIndex(stripped, "-"); idx >= 0 {
			crateName = stripped[:idx]
		}

		info, err := entry.Info()
		if err != nil {
			return err
		}
		modTime := info.ModTime().UnixNano()
		if previous, ok := modTimes[crateName]; !ok || modTime >= previous {
			absPath, err := filepath.Abs(path)
			if err != nil {
				return err
			}
			paths[crateName] = filepath.ToSlash(cleanWindowsPath(absPath))
			modTimes[crateName] = modTime
		}
		return nil
	})
	if err != nil {
		return nil, nil, err
	}

	dependencyDirSet := map[string]struct{}{}
	for _, path := range paths {
		dir := filepath.Dir(filepath.FromSlash(path))
		if resolved, err := filepath.EvalSymlinks(dir); err == nil {
			dir = resolved
		}
		absDir, err := filepath.Abs(dir)
		if err != nil {
			return nil, nil, err
		}
		dependencyDirSet[filepath.ToSlash(cleanWindowsPath(absDir))] = struct{}{}
	}

	dependencyDirs := make([]string, 0, len(dependencyDirSet))
	for dir := range dependencyDirSet {
		dependencyDirs = append(dependencyDirs, dir)
	}
	sort.Strings(dependencyDirs)
	return paths, dependencyDirs, nil
}

func appendSlashDependencyDir(dependencyDirs []string, artifactPath string) []string {
	dir := filepath.ToSlash(filepath.Dir(filepath.FromSlash(artifactPath)))
	return uniqueStrings(append(dependencyDirs, dir))
}

// selectHostTarget picks the best rusticated target triple for the current host.
func selectHostTarget(host string, builtTargets []string) string {
	contains := func(s string) bool {
		for _, v := range builtTargets {
			if v == s {
				return true
			}
		}
		return false
	}
	arch := strings.Split(host, "-")[0]
	switch {
	case strings.Contains(host, "-windows-msvc"):
		for _, c := range []string{
			arch + "-rusticated-windows-gnullvm",
			arch + "-rusticated-windows-gnu",
		} {
			if contains(c) {
				return c
			}
		}
	case strings.Contains(host, "-windows-gnullvm"), strings.Contains(host, "-windows-gnu"):
		t := strings.Replace(host, "-pc-", "-rusticated-", 1)
		if contains(t) {
			return t
		}
		for _, c := range []string{
			arch + "-rusticated-windows-gnullvm",
			arch + "-rusticated-windows-gnu",
		} {
			if contains(c) {
				return c
			}
		}
	case strings.Contains(host, "-linux-gnu"):
		t := arch + "-rusticated-linux"
		if contains(t) {
			return t
		}
	default:
		t := strings.Replace(host, "-pc-", "-rusticated-", 1)
		if contains(t) {
			return t
		}
	}
	return builtTargets[0]
}

// extendPreLinkArgs appends args to spec["pre-link-args"][flavor] (no duplicates).
func extendPreLinkArgs(spec map[string]interface{}, flavor string, args []string) {
	var preLinkMap map[string]interface{}
	if v, ok := spec["pre-link-args"]; ok {
		if m, ok := v.(map[string]interface{}); ok {
			preLinkMap = m
		} else {
			preLinkMap = map[string]interface{}{}
		}
	} else {
		preLinkMap = map[string]interface{}{}
	}
	spec["pre-link-args"] = preLinkMap

	var arr []interface{}
	if v, ok := preLinkMap[flavor]; ok {
		if a, ok := v.([]interface{}); ok {
			arr = a
		}
	}
	for _, arg := range args {
		found := false
		for _, v := range arr {
			if v == arg {
				found = true
				break
			}
		}
		if !found {
			arr = append(arr, arg)
		}
	}
	preLinkMap[flavor] = arr
}

// cleanWindowsPath strips the \\?\ UNC prefix and converts backslashes to forward slashes.
func cleanWindowsPath(p string) string {
	p = strings.TrimPrefix(p, `\\?\`)
	return strings.ReplaceAll(p, `\`, `/`)
}

// generateGoOverlay writes target/overlay.json mapping wasip1 runtime/syscall sources
// to their rusticated counterparts in rusticated-go/.
func generateGoOverlay(ws, goroot string, verbose bool) error {
	overlayDir := filepath.Join(ws, "rusticated-go")
	genDir := filepath.Join(ws, "target", "overlay-gen")

	canon := func(p string) string {
		abs, err := filepath.EvalSymlinks(p)
		if err != nil {
			abs = p
		}
		return filepath.ToSlash(cleanWindowsPath(abs))
	}

	// Algorithmic patch for src/path/filepath/path.go
	if err := os.MkdirAll(filepath.Join(genDir, "path/filepath"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}

	// Create a dummy go.mod to prevent `go test ./...` from parsing patched overlay stdlib code
	if err := writeFileIfChanged(filepath.Join(genDir, "go.mod"), []byte("module ignore_target\n")); err != nil {
		return fmt.Errorf("failed to write dummy go.mod: %w", err)
	}

	pathGoSrc := filepath.Join(goroot, "src/path/filepath/path.go")
	pathGoContent, err := os.ReadFile(pathGoSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/path/filepath/path.go: %w", err)
	}
	pathGoStr := string(pathGoContent)
	// Inject internal/filepathlite only if the SDK version doesn't already import it.
	if !strings.Contains(pathGoStr, `"internal/filepathlite"`) {
		pathGoStr, err = patchGoStr(pathGoStr, []regastPatch{
			{pat: `⦅import \( (.*) \)⦆`, repl: "import (\n\t\"internal/filepathlite\"\n$2)"},
		})
		if err != nil {
			return fmt.Errorf("patch path.go import: %w", err)
		}
	}
	pathGoStr, err = patchGoStr(pathGoStr, []regastPatch{
		// Redirect os.Path* selectors to filepathlite equivalents.
		{pat: `⦅os \. PathSeparator⦆`, repl: `filepathlite.Separator`},
		{pat: `⦅os \. PathListSeparator⦆`, repl: `filepathlite.ListSeparator`},
		// Flip the Separator const block to var (filepathlite.Separator is not a constant).
		{pat: `⦅const \( (.*Separator.*) \)⦆`, repl: "var ($2)"},
	})
	if err != nil {
		return fmt.Errorf("patch path.go: %w", err)
	}

	// PATCH: crypto/x509/cert_pool.go to allow access to certs for net_cert_verify.
	if err := os.MkdirAll(filepath.Join(genDir, "crypto/x509"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}
	certPoolSrc := filepath.Join(goroot, "src/crypto/x509/cert_pool.go")
	if certPoolContent, err := os.ReadFile(certPoolSrc); err == nil {
		certPoolStr := string(certPoolContent)
		certPoolStr, err = patchGoStr(certPoolStr, []regastPatch{
			{pat: `⦅type CertPool struct \{ (.*) \}⦆`,
				repl: "type CertPool struct {\n\t$2\n\t// Rusticated extension\n\tCerts []*Certificate\n}"},
			{pat: `⦅func \(s \*CertPool\) AddCert\(cert \*Certificate\) \{ (.*) \}⦆`,
				repl: "func (s *CertPool) AddCert(cert *Certificate) {\n\ts.Certs = append(s.Certs, cert)\n\t$2\n}"},
		})
		if err == nil {
			if err := writeFileIfChanged(filepath.Join(genDir, "crypto/x509/cert_pool.go"), []byte(certPoolStr)); err != nil {
				return fmt.Errorf("failed to write patched crypto/x509/cert_pool.go: %w", err)
			}
		}
	}

	if strings.Contains(pathGoStr, "os.PathSeparator") {
		return fmt.Errorf("could not patch Separator const block in path.go")
	}
	modifiedPathGo := pathGoStr
	genPathGo := filepath.Join(genDir, "path/filepath/path.go")
	if err := writeFileIfChanged(genPathGo, []byte(modifiedPathGo)); err != nil {
		return fmt.Errorf("failed to write patched path.go: %w", err)
	}

	// Algorithmic patch for src/net/http/fs.go
	if err := os.MkdirAll(filepath.Join(genDir, "net/http"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}
	fsGoSrc := filepath.Join(goroot, "src/net/http/fs.go")
	fsGoContent, err := os.ReadFile(fsGoSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/net/http/fs.go: %w", err)
	}
	fsGoStr := string(fsGoContent)
	fsGoStr, err = patchGoStr(fsGoStr, []regastPatch{
		// Change sep parameter type from rune to byte in mapOpenError.
		// The node group matches the Field node for the parameter, ignoring whitespace/CRLF.
		{pat: `⦅sep rune⦆`, repl: `sep byte`},
	})
	if err != nil {
		return fmt.Errorf("patch fs.go: %w", err)
	}
	if strings.Contains(fsGoStr, "sep rune,") {
		return fmt.Errorf("could not find mapOpenError sep rune parameter in fs.go")
	}
	modifiedFsGo := fsGoStr
	genFsGo := filepath.Join(genDir, "net/http/fs.go")
	if err := writeFileIfChanged(genFsGo, []byte(modifiedFsGo)); err != nil {
		return fmt.Errorf("failed to write patched fs.go: %w", err)
	}

	// Algorithmic patch for src/internal/filepathlite/path_unix.go
	if err := os.MkdirAll(filepath.Join(genDir, "internal/filepathlite"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}
	liteUnixSrc := filepath.Join(goroot, "src/internal/filepathlite/path_unix.go")
	liteUnixContent, err := os.ReadFile(liteUnixSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/internal/filepathlite/path_unix.go: %w", err)
	}
	liteUnixStr := string(liteUnixContent)

	liteUnixStr, err = patchGoStr(liteUnixStr, []regastPatch{
		// Replace the import block with a tombstone comment.
		{pat: `⦅import \( .* \)⦆`, repl: "import (\n\t/* imports moved to path_nonwindows.go */\n)"},
		// Remove the Separator/ListSeparator constants (moved to path_nonwindows.go as vars).
		{pat: `⦅const \( .* \)⦆`, repl: "/* constants moved to path_nonwindows.go */"},
		// Redirect functions to the Golden Source (core) implementations.
		{pat: `⦅func IsPathSeparator\(c uint8\) bool \{ .* \}⦆`, repl: "func IsPathSeparator(c uint8) bool {\n\treturn CoreIsPathSeparator(c)\n}"},
		{pat: `⦅func IsAbs\(path string\) bool \{ .* \}⦆`, repl: "func IsAbs(path string) bool {\n\treturn CoreIsAbs(path)\n}"},
		// Join may exist in newer SDK versions; redirect if present.
		{pat: `⦅func Join\(elem \[\]string\) string \{ .* \}⦆`, repl: "func Join(elem []string) string {\n\treturn CoreJoin(elem)\n}"},
		{pat: `⦅func volumeNameLen\(path string\) int \{ .* \}⦆`, repl: "func volumeNameLen(path string) int {\n\treturn CoreVolumeNameLen(path)\n}"},
		{pat: `⦅func isLocal\(path string\) bool \{ .* \}⦆`, repl: "func isLocal(path string) bool {\n\treturn CoreIsLocal(path)\n}"},
		{pat: `⦅func localize\(path string\) \(string, error\) \{ .* \}⦆`, repl: "func localize(path string) (string, error) {\n\treturn CoreLocalize(path)\n}"},
	})
	if err != nil {
		return fmt.Errorf("patch filepathlite/path_unix.go: %w", err)
	}
	// Join is not in the original SDK path_unix.go for Go 1.26.4; append if the pattern above had nothing to replace.
	if !strings.Contains(liteUnixStr, "func Join(elem []string) string {") {
		liteUnixStr += "\nfunc Join(elem []string) string {\n\treturn CoreJoin(elem)\n}\n"
	}

	genLiteGo := filepath.Join(genDir, "internal/filepathlite/path_unix.go")
	if err := writeFileIfChanged(genLiteGo, []byte(liteUnixStr)); err != nil {
		return fmt.Errorf("failed to write patched filepathlite/path_unix.go: %w", err)
	}

	// Algorithmic patch for src/path/filepath/path_unix.go
	if err := os.MkdirAll(filepath.Join(genDir, "path/filepath"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}
	pathUnixSrc := filepath.Join(goroot, "src/path/filepath/path_unix.go")
	pathUnixContent, err := os.ReadFile(pathUnixSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/path/filepath/path_unix.go: %w", err)
	}
	pathUnixStr := string(pathUnixContent)
	// Inject internal/filepathlite only if the SDK version doesn't already import it.
	if !strings.Contains(pathUnixStr, `"internal/filepathlite"`) {
		pathUnixStr, err = patchGoStr(pathUnixStr, []regastPatch{
			{pat: `⦅import \( (.*) \)⦆`, repl: "import (\n\t\"internal/filepathlite\"\n$2)"},
		})
		if err != nil {
			return fmt.Errorf("patch filepath/path_unix.go import: %w", err)
		}
	}
	pathUnixStr, err = patchGoStr(pathUnixStr, []regastPatch{
		// Redirect join/Join to filepathlite (both capitalizations exist across SDK versions).
		{pat: `⦅func [jJ]oin\(elem \[\]string\) string \{ .* \}⦆`, repl: "func join(elem []string) string {\n\treturn filepathlite.Join(elem)\n}"},
		// Redirect other path-logic functions.
		{pat: `⦅func IsAbs\(path string\) bool \{ .* \}⦆`, repl: "func IsAbs(path string) bool {\n\treturn filepathlite.IsAbs(path)\n}"},
		{pat: `⦅func VolumeNameLen\(path string\) int \{ .* \}⦆`, repl: "func VolumeNameLen(path string) int {\n\treturn filepathlite.VolumeNameLen(path)\n}"},
		{pat: `⦅func IsPathSeparator\(c uint8\) bool \{ .* \}⦆`, repl: "func IsPathSeparator(c uint8) bool {\n\treturn filepathlite.IsPathSeparator(c)\n}"},
	})
	if err != nil {
		return fmt.Errorf("patch filepath/path_unix.go: %w", err)
	}
	genPathUnix := filepath.Join(genDir, "path/filepath/path_unix.go")
	if err := writeFileIfChanged(genPathUnix, []byte(pathUnixStr)); err != nil {
		return fmt.Errorf("failed to write patched filepath/path_unix.go: %w", err)
	}

	// Algorithmic patch for src/runtime/os_wasm.go.
	// The stock wasm runtime hardcodes _NSIG = 0 and stubs out the signal
	// backend, which makes os/signal a no-op. We surgically (a) size the signal
	// queue and (b) redirect the backend hooks to rusticated_sig* in the
	// checked-in runtime/os_rusticated.go. The actual monitor logic lives in
	// that file, not in these string patches.
	if err := os.MkdirAll(filepath.Join(genDir, "runtime"), 0755); err != nil {
		return fmt.Errorf("failed to create gen dir: %w", err)
	}
	osWasmSrc := filepath.Join(goroot, "src/runtime/os_wasm.go")
	osWasmContent, err := os.ReadFile(osWasmSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/runtime/os_wasm.go: %w", err)
	}
	osWasmStr := string(osWasmContent)
	if !strings.Contains(osWasmStr, "const _NSIG = 0") {
		return fmt.Errorf("could not find `const _NSIG = 0` in os_wasm.go")
	}
	osWasmStr, err = patchGoStr(osWasmStr, []regastPatch{
		// Raise the signal table from 0 to 33.
		{pat: `⦅_NSIG = 0⦆`, repl: `_NSIG = 33`},
		// Wire the three signal backend stubs to rusticated implementations.
		{pat: `⦅func sigenable\(uint32\) \{ \}⦆`, repl: "func sigenable(s uint32) { rusticated_sigenable(s) }"},
		{pat: `⦅func sigdisable\(uint32\) \{ \}⦆`, repl: "func sigdisable(s uint32) { rusticated_sigdisable(s) }"},
		{pat: `⦅func sigignore\(uint32\) \{ \}⦆`, repl: "func sigignore(s uint32) { rusticated_sigignore(s) }"},
	})
	if err != nil {
		return fmt.Errorf("patch os_wasm.go: %w", err)
	}
	if strings.Contains(osWasmStr, "const _NSIG = 0") {
		return fmt.Errorf("failed to patch _NSIG in os_wasm.go")
	}
	genOsWasm := filepath.Join(genDir, "runtime/os_wasm.go")
	if err := writeFileIfChanged(genOsWasm, []byte(osWasmStr)); err != nil {
		return fmt.Errorf("failed to write patched os_wasm.go: %w", err)
	}

	// Patch src/os/file.go so user-home and temp paths come from Rusticated's
	// platform metadata instead of the WASI defaults.
	if err := os.MkdirAll(filepath.Join(genDir, "os"), 0755); err != nil {
		return fmt.Errorf("failed to create gen os dir: %w", err)
	}
	fileGoSrc := filepath.Join(goroot, "src/os/file.go")
	fileGoContent, err := os.ReadFile(fileGoSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/os/file.go: %w", err)
	}
	fileGoStr := string(fileGoContent)
	fileGoStr, err = patchGoStr(fileGoStr, []regastPatch{
		{pat: `(?s)func UserHomeDir\(\) \(string, error\) \{.*?\n\}`,
			repl: "func UserHomeDir() (string, error) {\n\tpi := syscall.GetPlatformInfo()\n\tif pi == nil || pi.UserHomeDir == \"\" {\n\t\treturn \"\", errors.New(\"user home dir is not defined\")\n\t}\n\treturn pi.UserHomeDir, nil\n}"},
		{pat: `(?s)func TempDir\(\) string \{.*?\n\}`,
			repl: "func TempDir() string {\n\tpi := syscall.GetPlatformInfo()\n\tif pi == nil || pi.TempDir == \"\" {\n\t\treturn \"/tmp\"\n\t}\n\treturn pi.TempDir\n}"},
		{pat: `(?s)func UserCacheDir\(\) \(string, error\) \{.*?\n\}`,
			repl: "func UserCacheDir() (string, error) {\n\tpi := syscall.GetPlatformInfo()\n\tif pi == nil || pi.UserHomeDir == \"\" {\n\t\treturn \"\", errors.New(\"user home dir is not defined\")\n\t}\n\tseparator := pi.PathSeparator\n\tif separator == 0 {\n\t\tif pi.OSKind == 1 {\n\t\t\tseparator = '\\\\'\n\t\t} else {\n\t\t\tseparator = '/'\n\t\t}\n\t}\n\tdir := pi.UserHomeDir\n\tif dir[len(dir)-1] != separator {\n\t\tdir += string(separator)\n\t}\n\tjoin := func(parts ...string) string {\n\t\tresult := dir\n\t\tfor i, part := range parts {\n\t\t\tif i > 0 {\n\t\t\t\tresult += string(separator)\n\t\t\t}\n\t\t\tresult += part\n\t\t}\n\t\treturn result\n\t}\n\tif pi.OSKind == 1 {\n\t\treturn join(\"AppData\", \"Local\"), nil\n\t}\n\tif pi.OSKind == 3 {\n\t\treturn join(\"Library\", \"Caches\"), nil\n\t}\n\treturn join(\".cache\"), nil\n}"},
	})
	if err != nil {
		return fmt.Errorf("patch os/file.go: %w", err)
	}
	if !strings.Contains(fileGoStr, "func TempDir() string {\n\tpi := syscall.GetPlatformInfo()") ||
		!strings.Contains(fileGoStr, "func UserCacheDir() (string, error) {\n\tpi := syscall.GetPlatformInfo()") ||
		!strings.Contains(fileGoStr, "separator := pi.PathSeparator") {
		return fmt.Errorf("could not patch TempDir or UserCacheDir in os/file.go")
	}
	genFileGo := filepath.Join(genDir, "os/file.go")
	if err := writeFileIfChanged(genFileGo, []byte(fileGoStr)); err != nil {
		return fmt.Errorf("failed to write patched os/file.go: %w", err)
	}

	// Algorithmic patch for src/os/user/lookup_stubs.go so os/user.Current()
	// uses USERNAME on Windows hosts where $USER is unset.
	genUserStubs := filepath.Join(genDir, "os/user/lookup_stubs.go")
	if err := os.MkdirAll(filepath.Dir(genUserStubs), 0755); err != nil {
		return fmt.Errorf("failed to create gen os/user dir: %w", err)
	}
	userStubsSrc := filepath.Join(goroot, "src/os/user/lookup_stubs.go")
	userStubsContent, err := os.ReadFile(userStubsSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/os/user/lookup_stubs.go: %w", err)
	}
	userStubsStr := string(userStubsContent)
	const userOldImport = "\t\"strconv\"\n)"
	const userNewImport = "\t\"strconv\"\n\t\"syscall\"\n)"
	const userOldField = "\t\tUsername: os.Getenv(\"USER\"),"
	const userNewField = "\t\tUsername: func() string {\n\t\t\tif u := os.Getenv(\"USER\"); u != \"\" {\n\t\t\t\treturn u\n\t\t\t}\n\t\t\tif pi := syscall.GetPlatformInfo(); pi != nil && pi.OSKind == 1 {\n\t\t\t\treturn os.Getenv(\"USERNAME\")\n\t\t\t}\n\t\t\treturn \"\"\n\t\t}(),"
	if strings.Count(userStubsStr, userOldImport) != 1 || strings.Count(userStubsStr, userOldField) != 1 {
		return fmt.Errorf("could not patch src/os/user/lookup_stubs.go")
	}
	userStubsStr = strings.Replace(userStubsStr, userOldImport, userNewImport, 1)
	userStubsStr = strings.Replace(userStubsStr, userOldField, userNewField, 1)
	if err := writeFileIfChanged(genUserStubs, []byte(userStubsStr)); err != nil {
		return fmt.Errorf("failed to write patched os/user/lookup_stubs.go: %w", err)
	}

	// Algorithmic patch for src/net/net_fake.go.
	// Replace the socket() function body with a redirect to rusticatedSocket()
	// defined in our new overlay file rusticated-go/net/net_rusticated.go.
	// With socket() redirected, fd_fake.go routes all I/O through poll.FD which
	// calls syscall.Read/Write — the real host ABI.
	if err := os.MkdirAll(filepath.Join(genDir, "net"), 0755); err != nil {
		return fmt.Errorf("failed to create gen net dir: %w", err)
	}
	netFakeSrc := filepath.Join(goroot, "src/net/net_fake.go")
	netFakeContent, err := os.ReadFile(netFakeSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/net/net_fake.go: %w", err)
	}
	netFakeStr := string(netFakeContent)
	netFakeStr, err = patchGoStr(netFakeStr, []regastPatch{
		// Replace the entire socket() function body with a call to rusticatedSocket.
		// rusticatedSocket is defined in the new overlay file net_rusticated.go.
		{pat: `(?s)func socket\(ctx context\.Context, net string, family, sotype, proto int, ipv6only bool, laddr, raddr sockaddr, ctrlCtxFn func\(context\.Context, string, string, syscall\.RawConn\) error\) \(\*netFD, error\) \{.*?return fd, nil\n\}`,
			repl: "func socket(ctx context.Context, net string, family, sotype, proto int, ipv6only bool, laddr, raddr sockaddr, ctrlCtxFn func(context.Context, string, string, syscall.RawConn) error) (*netFD, error) {\n\treturn rusticatedSocket(ctx, net, family, sotype, proto, ipv6only, laddr, raddr, ctrlCtxFn)\n}"},
		// Cancel Rusticated host I/O before poll.FD.Close waits for active references.
		{pat: `(?s)func \(fd \*netFD\) Close\(\) error \{.*?return fd\.pfd\.Close\(\)\n\}`,
			repl: "func (fd *netFD) Close() error {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.Close()\n\t}\n\truntime.SetFinalizer(fd, nil)\n\tsyscall.CancelFD(fd.pfd.Sysfd)\n\treturn fd.pfd.Close()\n}"},
	})
	if err != nil {
		return fmt.Errorf("patch net_fake.go: %w", err)
	}
	// Verify the patch landed (socket() now calls rusticatedSocket, not newFakeNetFD).
	if !strings.Contains(netFakeStr, "rusticatedSocket(") {
		return fmt.Errorf("could not patch socket() in net_fake.go: rusticatedSocket call not inserted")
	}

	// Patch src/net/fd_fake.go so Close cancels Rusticated overlapped operations
	// before poll.FD.Close waits for their references to drain.
	fdFakeSrc := filepath.Join(goroot, "src/net/fd_fake.go")
	fdFakeContent, err := os.ReadFile(fdFakeSrc)
	if err != nil {
		return fmt.Errorf("failed to read src/net/fd_fake.go: %w", err)
	}
	fdFakeStr := strings.Replace(
		string(fdFakeContent),
		"import (\n\t\"internal/poll\"\n\t\"runtime\"\n\t\"time\"\n)",
		"import (\n\t\"internal/poll\"\n\t\"runtime\"\n\t\"sync\"\n\t\"syscall\"\n\t\"time\"\n)",
		1,
	)
	fdFakeStr, err = patchGoStr(fdFakeStr, []regastPatch{
		{pat: `(?s)func \(fd \*netFD\) Close\(\) error \{.*?return fd\.pfd\.Close\(\)\n\}`,
			repl: "func (fd *netFD) Close() error {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.Close()\n\t}\n\truntime.SetFinalizer(fd, nil)\n\tclearFDDeadlineTimers(fd.pfd.Sysfd)\n\tsyscall.CancelFD(fd.pfd.Sysfd)\n\treturn fd.pfd.Close()\n}"},
		{pat: `(?s)func \(fd \*netFD\) Read\(p \[\]byte\) \(n int, err error\) \{.*?return n, wrapSyscallError\(readSyscallName, err\)\n\}`,
			repl: "func (fd *netFD) Read(p []byte) (n int, err error) {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.Read(p)\n\t}\n\tn, err = fd.pfd.Read(p)\n\truntime.KeepAlive(fd)\n\tif err == syscall.ErrnoDeadlineCanceled {\n\t\treturn n, poll.ErrDeadlineExceeded\n\t}\n\treturn n, wrapSyscallError(readSyscallName, err)\n}"},
		{pat: `(?s)func \(fd \*netFD\) Write\(p \[\]byte\) \(nn int, err error\) \{.*?return nn, wrapSyscallError\(writeSyscallName, err\)\n\}`,
			repl: "func (fd *netFD) Write(p []byte) (nn int, err error) {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.Write(p)\n\t}\n\tnn, err = fd.pfd.Write(p)\n\truntime.KeepAlive(fd)\n\tif err == syscall.ErrnoDeadlineCanceled {\n\t\treturn nn, poll.ErrDeadlineExceeded\n\t}\n\treturn nn, wrapSyscallError(writeSyscallName, err)\n}"},
		{pat: `(?s)func \(fd \*netFD\) SetDeadline\(t time\.Time\) error \{.*?return fd\.pfd\.SetDeadline\(t\)\n\}`,
			repl: "func (fd *netFD) SetDeadline(t time.Time) error {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.SetDeadline(t)\n\t}\n\tif err := fd.pfd.SetDeadline(t); err != nil {\n\t\treturn err\n\t}\n\tscheduleFDDeadlineCancel(fd.pfd.Sysfd, true, t)\n\tscheduleFDDeadlineCancel(fd.pfd.Sysfd, false, t)\n\treturn nil\n}"},
		{pat: `(?s)func \(fd \*netFD\) SetReadDeadline\(t time\.Time\) error \{.*?return fd\.pfd\.SetReadDeadline\(t\)\n\}`,
			repl: "func (fd *netFD) SetReadDeadline(t time.Time) error {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.SetReadDeadline(t)\n\t}\n\tif err := fd.pfd.SetReadDeadline(t); err != nil {\n\t\treturn err\n\t}\n\tscheduleFDDeadlineCancel(fd.pfd.Sysfd, true, t)\n\treturn nil\n}"},
		{pat: `(?s)func \(fd \*netFD\) SetWriteDeadline\(t time\.Time\) error \{.*?return fd\.pfd\.SetWriteDeadline\(t\)\n\}`,
			repl: "func (fd *netFD) SetWriteDeadline(t time.Time) error {\n\tif fd.fakeNetFD != nil {\n\t\treturn fd.fakeNetFD.SetWriteDeadline(t)\n\t}\n\tif err := fd.pfd.SetWriteDeadline(t); err != nil {\n\t\treturn err\n\t}\n\tscheduleFDDeadlineCancel(fd.pfd.Sysfd, false, t)\n\treturn nil\n}"},
	})
	if err != nil {
		return fmt.Errorf("patch fd_fake.go: %w", err)
	}
	fdFakeStr += "\nvar (\n\tfdDeadlineMu     sync.Mutex\n\tfdReadTimers     = map[int]*time.Timer{}\n\tfdWriteTimers    = map[int]*time.Timer{}\n)\n\nfunc clearFDDeadlineTimers(sysfd int) {\n\tfdDeadlineMu.Lock()\n\tif t := fdReadTimers[sysfd]; t != nil {\n\t\tt.Stop()\n\t\tdelete(fdReadTimers, sysfd)\n\t}\n\tif t := fdWriteTimers[sysfd]; t != nil {\n\t\tt.Stop()\n\t\tdelete(fdWriteTimers, sysfd)\n\t}\n\tfdDeadlineMu.Unlock()\n}\n\nfunc scheduleFDDeadlineCancel(sysfd int, isRead bool, deadline time.Time) {\n\tfdDeadlineMu.Lock()\n\ttimers := fdWriteTimers\n\tcancelFn := syscall.CancelFDWrite\n\tif isRead {\n\t\ttimers = fdReadTimers\n\t\tcancelFn = syscall.CancelFDRead\n\t}\n\tif prev := timers[sysfd]; prev != nil {\n\t\tprev.Stop()\n\t\tdelete(timers, sysfd)\n\t}\n\tif deadline.IsZero() {\n\t\tfdDeadlineMu.Unlock()\n\t\treturn\n\t}\n\td := time.Until(deadline)\n\tif d <= 0 {\n\t\tfdDeadlineMu.Unlock()\n\t\tcancelFn(sysfd)\n\t\treturn\n\t}\n\ttimers[sysfd] = time.AfterFunc(d, func() {\n\t\tfdDeadlineMu.Lock()\n\t\tdelete(timers, sysfd)\n\t\tfdDeadlineMu.Unlock()\n\t\tcancelFn(sysfd)\n\t})\n\tfdDeadlineMu.Unlock()\n}\n"
	if !strings.Contains(fdFakeStr, "syscall.CancelFD(fd.pfd.Sysfd)") ||
		!strings.Contains(fdFakeStr, "if err == syscall.ErrnoDeadlineCanceled") {
		return fmt.Errorf("could not patch Close()/Read()/Write() in fd_fake.go")
	}
	genFdFakeGo := filepath.Join(genDir, "net/fd_fake.go")
	if err := writeFileIfChanged(genFdFakeGo, []byte(fdFakeStr)); err != nil {
		return fmt.Errorf("failed to write patched fd_fake.go: %w", err)
	}

	// PATCH: net/lookup_unix.go to preserve Context across DNS lookups for http.Get stability.
	lookupUnixSrc := filepath.Join(goroot, "src/net/lookup_unix.go")
	if lookupUnixContent, err := os.ReadFile(lookupUnixSrc); err == nil {
		lookupUnixStr := string(lookupUnixContent)
		lookupUnixStr, err = patchGoStr(lookupUnixStr, []regastPatch{
			{pat: `(?s)func \(r \*Resolver\) lookupHost\(ctx context\.Context, host string\) \(addrs \[\]string, err error\) \{.*?return.*?\n\}`,
				repl: "func (r *Resolver) lookupHost(ctx context.Context, host string) (addrs []string, err error) {\n\treturn rusticatedLookupHost(ctx, host)\n}"},
			{pat: `(?s)func \(r \*Resolver\) lookupIP\(ctx context\.Context, network, host string\) \(addrs \[\]IPAddr, err error\) \{.*?return ips, err\n\}`,
				repl: "func (r *Resolver) lookupIP(ctx context.Context, network, host string) (ips []IPAddr, err error) {\n\treturn rusticatedLookupIP(ctx, network, host)\n}"},
			{pat: `(?s)func \(r \*Resolver\) lookupPort\(ctx context\.Context, network, service string\) \(port int, err error\) \{.*?return goLookupPort[^}]+\}`,
				repl: "func (r *Resolver) lookupPort(ctx context.Context, network, service string) (port int, err error) {\n\treturn rusticatedLookupPort(ctx, network, service)\n}"},
		})
		if err == nil {
			if err := writeFileIfChanged(filepath.Join(genDir, "net/lookup_unix.go"), []byte(lookupUnixStr)); err != nil {
				return fmt.Errorf("failed to write patched net/lookup_unix.go: %w", err)
			}
		}
	}

	genNetFakeGo := filepath.Join(genDir, "net/net_fake.go")
	if err := writeFileIfChanged(genNetFakeGo, []byte(netFakeStr)); err != nil {
		return fmt.Errorf("failed to write patched net_fake.go: %w", err)
	}

	// Algorithmic patch for src/crypto/x509/root_unix.go.
	// Remove wasip1 from the build constraint so it no longer provides
	// loadSystemRoots for wasip1 — our root_rusticated.go overlay takes over.
	if err := os.MkdirAll(filepath.Join(genDir, "crypto/x509"), 0755); err != nil {
		return fmt.Errorf("failed to create gen crypto/x509 dir: %w", err)
	}
	rootUnixSrc := filepath.Join(goroot, "src/crypto/x509/root_unix.go")
	rootUnixContent, err := os.ReadFile(rootUnixSrc)
	genRootUnixGo := filepath.Join(genDir, "crypto/x509/root_unix.go")
	if err == nil {
		rootUnixStr := strings.ReplaceAll(string(rootUnixContent), " || wasip1", "")
		if err := writeFileIfChanged(genRootUnixGo, []byte(rootUnixStr)); err != nil {
			return fmt.Errorf("failed to write patched root_unix.go: %w", err)
		}
	}

	// Patch for src/crypto/x509/root.go in Go 1.27+
	// 1. Add "wasip1" to the GOOS platform check so it returns the dummy system pool.
	// 2. Cast filepath.Separator to rune to avoid type mismatch with our overlay.
	rootGoSrc := filepath.Join(goroot, "src/crypto/x509/root.go")
	genRootGo := filepath.Join(genDir, "crypto/x509/root.go")
	if rootGoContent, err := os.ReadFile(rootGoSrc); err == nil {
		rootGoStr := string(rootGoContent)
		rootGoStr = strings.ReplaceAll(
			rootGoStr,
			`runtime.GOOS == "windows" || runtime.GOOS == "darwin" || runtime.GOOS == "ios"`,
			`runtime.GOOS == "windows" || runtime.GOOS == "darwin" || runtime.GOOS == "ios" || runtime.GOOS == "wasip1"`,
		)
		rootGoStr = strings.ReplaceAll(
			rootGoStr,
			`strings.ContainsRune(target, filepath.Separator)`,
			`strings.ContainsRune(target, rune(filepath.Separator))`,
		)
		if err := writeFileIfChanged(genRootGo, []byte(rootGoStr)); err != nil {
			return fmt.Errorf("failed to write patched crypto/x509/root.go: %w", err)
		}
	}

	// Algorithmic patch for src/crypto/x509/verify.go.
	// Add "wasip1" to the GOOS platform check so that c.systemVerify() is called
	// for wasip1 guests (the method is defined in root_rusticated.go).
	// Also, when SSL_CERT_FILE / SSL_CERT_DIR loads on-disk certs on wasip1,
	// try c.systemVerify(&opts) first (for host/MITM certs) and fall back to
	// the on-disk CertPool if systemVerify fails.
	verifySrc := filepath.Join(goroot, "src/crypto/x509/verify.go")
	verifyContent, err := os.ReadFile(verifySrc)
	if err != nil {
		return fmt.Errorf("failed to read src/crypto/x509/verify.go: %w", err)
	}
	verifyStr := strings.ReplaceAll(
		string(verifyContent),
		`runtime.GOOS == "windows" || runtime.GOOS == "darwin" || runtime.GOOS == "ios"`,
		`runtime.GOOS == "windows" || runtime.GOOS == "darwin" || runtime.GOOS == "ios" || runtime.GOOS == "wasip1"`,
	)
	const wasip1VerifyHook = "\t\tif opts.Roots == nil && (systemPool == nil || systemPool.systemPool) {\n\t\t\treturn c.systemVerify(&opts)\n\t\t}"
	const wasip1VerifyRepl = "\t\tif opts.Roots == nil && (systemPool == nil || systemPool.systemPool) {\n\t\t\treturn c.systemVerify(&opts)\n\t\t}\n\t\tif runtime.GOOS == \"wasip1\" && opts.Roots == nil && systemPool != nil && !systemPool.systemPool {\n\t\t\tplatformChains, err := c.systemVerify(&opts)\n\t\t\tif err == nil || systemPool.len() == 0 {\n\t\t\t\treturn platformChains, err\n\t\t\t}\n\t\t}"
	if !strings.Contains(verifyStr, wasip1VerifyHook) {
		return fmt.Errorf("could not find systemVerify hook in verify.go")
	}
	verifyStr = strings.Replace(verifyStr, wasip1VerifyHook, wasip1VerifyRepl, 1)
	genVerifyGo := filepath.Join(genDir, "crypto/x509/verify.go")
	if err := writeFileIfChanged(genVerifyGo, []byte(verifyStr)); err != nil {
		return fmt.Errorf("failed to write patched verify.go: %w", err)
	}

	// Patch for src/os/stat_wasip1.go
	// Use real permissions from the rusticated ABI instead of hardcoded 0600/0700.
	statWasip1Src := filepath.Join(goroot, "src/os/stat_wasip1.go")
	genStatWasip1 := filepath.Join(genDir, "os/stat_wasip1.go")
	if statContent, err := os.ReadFile(statWasip1Src); err == nil {
		statStr, err := patchWasiStatMode(string(statContent))
		if err != nil {
			return fmt.Errorf("patch os/stat_wasip1.go: %w", err)
		}
		if err := writeFileIfChanged(genStatWasip1, []byte(statStr)); err != nil {
			return fmt.Errorf("failed to write patched os/stat_wasip1.go: %w", err)
		}
	}

	genCertPoolGo := filepath.Join(genDir, "crypto/x509/cert_pool.go")
	if _, err := os.Stat(genCertPoolGo); err != nil {
		// If not already written (e.g. patch failed or skipped), write original at least?
		// No, we want to fail fast if the patch failed.
	}

	replacements := [][2]string{
		// runtime
		{"src/runtime/lock_wasip1.go", canon(filepath.Join(overlayDir, "runtime/lock_rusticated.go"))},
		{"src/runtime/os_wasip1.go", canon(filepath.Join(overlayDir, "runtime/os_rusticated.go"))},
		{"src/runtime/netpoll_wasip1.go", canon(filepath.Join(overlayDir, "runtime/netpoll_rusticated.go"))},
		{"src/runtime/stubs_wasm.go", canon(filepath.Join(overlayDir, "runtime/stubs_rusticated.go"))},
		{"src/runtime/rt0_wasip1_wasm.s", canon(filepath.Join(overlayDir, "runtime/rt0_wasip1_wasm.s"))},
		// runtime signal backend (generated patch)
		{"src/runtime/os_wasm.go", canon(genOsWasm)},
		// syscall
		{"src/syscall/fs_wasip1.go", canon(filepath.Join(overlayDir, "syscall/fs_rusticated.go"))},
		{"src/syscall/syscall_wasip1.go", canon(filepath.Join(overlayDir, "syscall/syscall_rusticated.go"))},
		{"src/syscall/net_wasip1.go", canon(filepath.Join(overlayDir, "syscall/net_rusticated.go"))},
		{"src/syscall/os_wasip1.go", canon(filepath.Join(overlayDir, "syscall/os_rusticated.go"))},
		{"src/syscall/log_rusticated.go", canon(filepath.Join(overlayDir, "syscall/log_rusticated.go"))},
		{"src/syscall/log_rusticated_verbose.go", canon(filepath.Join(overlayDir, "syscall/log_rusticated_verbose.go"))},
		// internal/syscall/unix
		{"src/internal/syscall/unix/at_wasip1.go", canon(filepath.Join(overlayDir, "internal/syscall/unix/at_rusticated.go"))},
		{"src/internal/syscall/unix/utimes_wasip1.go", canon(filepath.Join(overlayDir, "internal/syscall/unix/utimes_rusticated.go"))},
		{"src/internal/syscall/unix/nonblocking_wasip1.go", canon(filepath.Join(overlayDir, "internal/syscall/unix/nonblocking_rusticated.go"))},
		{"src/internal/syscall/unix/fcntl_wasip1.go", canon(filepath.Join(overlayDir, "internal/syscall/unix/fcntl_rusticated.go"))},
		{"src/internal/syscall/unix/net_wasip1.go", canon(filepath.Join(overlayDir, "internal/syscall/unix/net_rusticated.go"))},
		// path
		{"src/os/path_unix.go", canon(filepath.Join(overlayDir, "os/path_unix.go"))},
		{"src/os/file_open_wasip1.go", canon(filepath.Join(overlayDir, "os_overlay/file_open_rusticated.go"))},
		// stat (generated patch — real permissions from rusticated ABI)
		{"src/os/stat_wasip1.go", canon(genStatWasip1)},
		// os ABI-backed home/temp override (generated patched copy of stdlib source)
		{"src/os/file.go", canon(genFileGo)},
		// os/user USERNAME fallback on Windows hosts (generated patched copy)
		{"src/os/user/lookup_stubs.go", canon(genUserStubs)},
		// pipe
		{"src/os/pipe_wasm.go", canon(filepath.Join(overlayDir, "os/pipe_rusticated.go"))},
		// exec
		{"src/os/exec/lp_wasm.go", canon(filepath.Join(overlayDir, "os/exec_rusticated.go"))},
		// filepath (generated patch)
		{"src/path/filepath/path.go", canon(genPathGo)},
		{"src/path/filepath/path_unix.go", canon(genPathUnix)},
		// net/http (generated patch)
		{"src/net/http/fs.go", canon(genFsGo)},
		// net (generated patch — socket() redirected to rusticatedSocket, netFD.Close() patched in fd_fake.go)
		{"src/net/net_fake.go", canon(genNetFakeGo)},
		{"src/net/fd_fake.go", canon(genFdFakeGo)},
		{"src/net/lookup_unix.go", canon(filepath.Join(genDir, "net/lookup_unix.go"))},
		// net (new overlay file — rusticatedSocket + DNS init)
		{"src/net/net_rusticated.go", canon(filepath.Join(overlayDir, "net/net_rusticated.go"))},
		// internal/filepathlite (generated patches)
		{"src/internal/filepathlite/path_nonwindows.go", canon(filepath.Join(overlayDir, "internal/filepathlite/path_nonwindows.go"))},
		{"src/internal/filepathlite/path_unix.go", canon(genLiteGo)},
		// net/http transport: wasip1-specific default timeout override
		// crypto/x509 root CA injection
		{"src/crypto/x509/root_unix.go", canon(genRootUnixGo)},
		{"src/crypto/x509/root.go", canon(genRootGo)},
		{"src/crypto/x509/cert_pool.go", canon(genCertPoolGo)},
		{"src/crypto/x509/verify.go", canon(genVerifyGo)},
		{"src/crypto/x509/root_rusticated.go", canon(filepath.Join(overlayDir, "crypto/x509/root_rusticated.go"))},
	}

	var entries strings.Builder
	first := true
	for _, r := range replacements {
		srcPath := filepath.Join(goroot, r[0])
		// Allow adding new files to syscall/runtime/net/crypto via overlay even if they don't exist in SDK
		isNewFile := strings.Contains(r[0], "log_rusticated") || strings.Contains(r[0], "net_rusticated") || strings.Contains(r[0], "root_rusticated") || strings.Contains(r[0], "transport_rusticated") || strings.Contains(r[0], "dylib_rusticated")
		if !isNewFile {
			if _, err := os.Stat(srcPath); err != nil {
				fmt.Fprintf(os.Stderr, "🍆  overlay: source not found: %s\n", srcPath)
				continue
			}
		}
		srcStr := canon(srcPath)
		if !first {
			entries.WriteString(",\n")
		}
		first = false
		fmt.Fprintf(&entries, "    %q: %q", srcStr, r[1])
	}

	overlayJSON := fmt.Sprintf("{\n  \"Replace\": {\n%s\n  }\n}\n", entries.String())
	overlayPath := filepath.Join(ws, "target", "overlay.json")
	if err := writeFileIfChanged(overlayPath, []byte(overlayJSON)); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Wrote %s\n", overlayPath)
	return nil
}

func patchWasiStatMode(content string) (string, error) {
	const fallback = "// WASI does not support unix-like permissions, but Go programs are likely\n" +
		"\t// to expect the permission bits to not be zero so we set defaults to help\n" +
		"\t// avoid breaking applications that are migrating to WASM.\n" +
		"\tif fs.sys.Filetype == syscall.FILETYPE_DIRECTORY {\n" +
		"\t\tfs.mode |= 0700\n" +
		"\t} else {\n" +
		"\t\tfs.mode |= 0600\n" +
		"\t}"
	const replacement = "fs.mode |= FileMode(fs.sys.Mode) & 0777\n" +
		"\tif fs.sys.Mode&04000 != 0 {\n" +
		"\t\tfs.mode |= ModeSetuid\n" +
		"\t}\n" +
		"\tif fs.sys.Mode&02000 != 0 {\n" +
		"\t\tfs.mode |= ModeSetgid\n" +
		"\t}\n" +
		"\tif fs.sys.Mode&01000 != 0 {\n" +
		"\t\tfs.mode |= ModeSticky\n" +
		"}"
	if strings.Count(content, fallback) != 1 {
		return "", fmt.Errorf("expected exactly one WASI permission fallback, found %d", strings.Count(content, fallback))
	}
	return strings.Replace(content, fallback, replacement, 1), nil
}

func buildDloadWorkers(ws string, verbose bool) error {
	vlogf(verbose, "🍆  Building dload workers with Zig...\n")
	elfStubsBaseDir := filepath.Join(ws, "target", "dload-elf-stubs")
	if err := ensureElfDloadStubs(elfStubsBaseDir); err != nil {
		return err
	}
	gnuAmd64Stubs := filepath.ToSlash(filepath.Join(elfStubsBaseDir, "linux-gnu-amd64"))
	gnuArm64Stubs := filepath.ToSlash(filepath.Join(elfStubsBaseDir, "linux-gnu-arm64"))
	gnuArm32Stubs := filepath.ToSlash(filepath.Join(elfStubsBaseDir, "linux-gnu-arm32"))
	androidArm64Stubs := filepath.ToSlash(filepath.Join(elfStubsBaseDir, "linux-android-arm64"))
	androidArm32Stubs := filepath.ToSlash(filepath.Join(elfStubsBaseDir, "linux-android-arm32"))

	type workerTarget struct {
		flavour string
		args    []string
		outExt  string
	}

	targets := []workerTarget{
		{
			flavour: "windows-amd64",
			args:    []string{"build", "-Dtarget=x86_64-windows-gnu", "--release=small"},
			outExt:  ".exe",
		},
		{
			flavour: "windows-arm64",
			args:    []string{"build", "-Dtarget=aarch64-windows-gnu", "--release=small"},
			outExt:  ".exe",
		},
		{
			flavour: "darwin-arm64",
			args:    []string{"build", "-Dtarget=aarch64-macos-none", "--release=small"},
			outExt:  "",
		},
		{
			flavour: "linux-gnu-amd64",
			args:    []string{"build", "-Dtarget=x86_64-linux-musl", "-Dos-kind=2", "-Ddynamic-linker=/lib64/ld-linux-x86-64.so.2", "-Delf-stubs-dir=" + gnuAmd64Stubs, "--release=small"},
			outExt:  "",
		},
		{
			flavour: "linux-gnu-arm64",
			args:    []string{"build", "-Dtarget=aarch64-linux-musl", "-Dos-kind=2", "-Ddynamic-linker=/lib/ld-linux-aarch64.so.1", "-Delf-stubs-dir=" + gnuArm64Stubs, "--release=small"},
			outExt:  "",
		},
		{
			flavour: "linux-gnu-arm32",
			args:    []string{"build", "-Dtarget=arm-linux-musleabihf", "-Dcpu=generic+v7a", "-Dos-kind=2", "-Ddynamic-linker=/lib/ld-linux-armhf.so.3", "-Delf-stubs-dir=" + gnuArm32Stubs, "--release=small"},
			outExt:  "",
		},
		{
			flavour: "linux-android-arm64",
			args:    []string{"build", "-Dtarget=aarch64-linux-musl", "-Dos-kind=4", "-Ddynamic-linker=/system/bin/linker64", "-Delf-stubs-dir=" + androidArm64Stubs, "--release=small"},
			outExt:  "",
		},
		{
			flavour: "linux-android-arm32",
			args:    []string{"build", "-Dtarget=arm-linux-musleabihf", "-Dcpu=generic+v7a", "-Dos-kind=4", "-Ddynamic-linker=/system/bin/linker", "-Delf-stubs-dir=" + androidArm32Stubs, "--release=small"},
			outExt:  "",
		},
	}

	dloadDir := filepath.Join(ws, "dload")
	embeddedDir := filepath.Join(dloadDir, "embedded")
	if err := os.MkdirAll(embeddedDir, 0o755); err != nil {
		return err
	}

	for _, wt := range targets {
		cmd := exec.Command("zig", wt.args...)
		cmd.Dir = dloadDir
		if err := runCmd(cmd, fmt.Sprintf("zig build dload for %s", wt.flavour), verbose); err != nil {
			return fmt.Errorf("build dload %s: %w", wt.flavour, err)
		}

		binSrcName := "dload"
		if strings.HasPrefix(wt.flavour, "windows") {
			binSrcName += ".exe"
		}
		srcPath := filepath.Join(dloadDir, "zig-out", "bin", binSrcName)
		data, err := os.ReadFile(srcPath)
		if err != nil {
			return fmt.Errorf("read dload %s: %w", wt.flavour, err)
		}
		dstPath := filepath.Join(embeddedDir, fmt.Sprintf("dload-%s%s", wt.flavour, wt.outExt))
		if err := writeFileIfChangedMode(dstPath, data, 0o755); err != nil {
			return fmt.Errorf("write dload embedded %s: %w", wt.flavour, err)
		}
	}
	vlogf(verbose, "🍆  dload workers built and embedded.\n")
	return nil
}

func ensureElfDloadStubs(baseDir string) error {
	dlSyms := []string{"dlopen", "dlsym", "dlclose", "dlerror"}
	cSyms := []string{"malloc", "realloc", "free", "memcpy", "strlen", "read", "write", "usleep", "getauxval", "_exit"}

	type stubSpec struct {
		subDir   string
		machine  uint16
		is64     bool
		dlSoname string
		cSoname  string
	}
	specs := []stubSpec{
		{subDir: "linux-gnu-amd64", machine: 62, is64: true, dlSoname: "libdl.so.2", cSoname: "libc.so.6"},
		{subDir: "linux-gnu-arm64", machine: 183, is64: true, dlSoname: "libdl.so.2", cSoname: "libc.so.6"},
		{subDir: "linux-gnu-arm32", machine: 40, is64: false, dlSoname: "libdl.so.2", cSoname: "libc.so.6"},
		{subDir: "linux-android-arm64", machine: 183, is64: true, dlSoname: "libdl.so", cSoname: "libc.so"},
		{subDir: "linux-android-arm32", machine: 40, is64: false, dlSoname: "libdl.so", cSoname: "libc.so"},
	}

	for _, sp := range specs {
		dir := filepath.Join(baseDir, sp.subDir)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return fmt.Errorf("mkdir %s: %w", dir, err)
		}
		dlBytes := buildMinimalElfSharedStub(sp.machine, sp.is64, sp.dlSoname, dlSyms)
		if err := writeFileIfChanged(filepath.Join(dir, "libdl.so"), dlBytes); err != nil {
			return fmt.Errorf("write %s/libdl.so: %w", sp.subDir, err)
		}
		cBytes := buildMinimalElfSharedStub(sp.machine, sp.is64, sp.cSoname, cSyms)
		if err := writeFileIfChanged(filepath.Join(dir, "libc.so"), cBytes); err != nil {
			return fmt.Errorf("write %s/libc.so: %w", sp.subDir, err)
		}
	}
	return nil
}

func buildMinimalElfSharedStub(machine uint16, is64 bool, soname string, symbols []string) []byte {
	// Section indices:
	// 0: NULL
	// 1: .dynsym
	// 2: .dynstr
	// 3: .dynamic
	// 4: .text (16 bytes dummy code so exported FUNC symbols have a valid section)
	// 5: .shstrtab
	var dynstr bytes.Buffer
	dynstr.WriteByte(0)
	sonameOff := uint32(dynstr.Len())
	dynstr.WriteString(soname)
	dynstr.WriteByte(0)

	symOffsets := make([]uint32, len(symbols))
	for i, s := range symbols {
		symOffsets[i] = uint32(dynstr.Len())
		dynstr.WriteString(s)
		dynstr.WriteByte(0)
	}
	for dynstr.Len()%8 != 0 {
		dynstr.WriteByte(0)
	}
	dynstrBytes := dynstr.Bytes()

	var shstrtab bytes.Buffer
	shstrtab.WriteByte(0)
	shOffDynsym := uint32(shstrtab.Len())
	shstrtab.WriteString(".dynsym\x00")
	shOffDynstr := uint32(shstrtab.Len())
	shstrtab.WriteString(".dynstr\x00")
	shOffDynamic := uint32(shstrtab.Len())
	shstrtab.WriteString(".dynamic\x00")
	shOffText := uint32(shstrtab.Len())
	shstrtab.WriteString(".text\x00")
	shOffShstrtab := uint32(shstrtab.Len())
	shstrtab.WriteString(".shstrtab\x00")
	for shstrtab.Len()%8 != 0 {
		shstrtab.WriteByte(0)
	}
	shstrtabBytes := shstrtab.Bytes()

	const stInfoGlobalFunc = (1 << 4) | 2 // STB_GLOBAL | STT_FUNC
	const textSectionIdx = 4

	var dynsym bytes.Buffer
	if is64 {
		// Null symbol (24 bytes)
		dynsym.Write(make([]byte, 24))
		for i, nameOff := range symOffsets {
			var ent [24]byte
			binary.LittleEndian.PutUint32(ent[0:4], nameOff)
			ent[4] = stInfoGlobalFunc
			ent[5] = 0 // STV_DEFAULT
			binary.LittleEndian.PutUint16(ent[6:8], textSectionIdx)
			binary.LittleEndian.PutUint64(ent[8:16], uint64(0x1000+i*4))
			binary.LittleEndian.PutUint64(ent[16:24], 4)
			dynsym.Write(ent[:])
		}
	} else {
		// Null symbol (16 bytes)
		dynsym.Write(make([]byte, 16))
		for i, nameOff := range symOffsets {
			var ent [16]byte
			binary.LittleEndian.PutUint32(ent[0:4], nameOff)
			binary.LittleEndian.PutUint32(ent[4:8], uint32(0x1000+i*4))
			binary.LittleEndian.PutUint32(ent[8:12], 4)
			ent[12] = stInfoGlobalFunc
			ent[13] = 0 // STV_DEFAULT
			binary.LittleEndian.PutUint16(ent[14:16], textSectionIdx)
			dynsym.Write(ent[:])
		}
	}
	dynsymBytes := dynsym.Bytes()

	// .dynamic entries: DT_SONAME (14), DT_STRTAB (5), DT_SYMTAB (6), DT_STRSZ (10), DT_SYMENT (11), DT_NULL (0)
	var dynamic bytes.Buffer
	if is64 {
		putDyn64 := func(tag uint64, val uint64) {
			var d [16]byte
			binary.LittleEndian.PutUint64(d[0:8], tag)
			binary.LittleEndian.PutUint64(d[8:16], val)
			dynamic.Write(d[:])
		}
		putDyn64(14, uint64(sonameOff))
		putDyn64(5, 0)
		putDyn64(6, 0)
		putDyn64(10, uint64(len(dynstrBytes)))
		putDyn64(11, 24)
		putDyn64(0, 0)
	} else {
		putDyn32 := func(tag uint32, val uint32) {
			var d [8]byte
			binary.LittleEndian.PutUint32(d[0:4], tag)
			binary.LittleEndian.PutUint32(d[4:8], val)
			dynamic.Write(d[:])
		}
		putDyn32(14, sonameOff)
		putDyn32(5, 0)
		putDyn32(6, 0)
		putDyn32(10, uint32(len(dynstrBytes)))
		putDyn32(11, 16)
		putDyn32(0, 0)
	}
	dynamicBytes := dynamic.Bytes()
	textBytes := make([]byte, 64)

	ehdrSize := uint32(52)
	shEntSize := uint32(40)
	align := uint32(4)
	if is64 {
		ehdrSize = 64
		shEntSize = 64
		align = 8
	}

	offDynsym := ehdrSize
	offDynstr := offDynsym + uint32(len(dynsymBytes))
	offDynamic := offDynstr + uint32(len(dynstrBytes))
	offText := offDynamic + uint32(len(dynamicBytes))
	offShstrtab := offText + uint32(len(textBytes))
	offShdr := offShstrtab + uint32(len(shstrtabBytes))

	var out bytes.Buffer
	if is64 {
		var ehdr [64]byte
		copy(ehdr[0:4], "\x7fELF")
		ehdr[4] = 2                                   // ELFCLASS64
		ehdr[5] = 1                                   // ELFDATA2LSB
		ehdr[6] = 1                                   // EV_CURRENT
		binary.LittleEndian.PutUint16(ehdr[16:18], 3) // ET_DYN
		binary.LittleEndian.PutUint16(ehdr[18:20], machine)
		binary.LittleEndian.PutUint32(ehdr[20:24], 1) // EV_CURRENT
		binary.LittleEndian.PutUint64(ehdr[40:48], uint64(offShdr))
		binary.LittleEndian.PutUint16(ehdr[52:54], 64)
		binary.LittleEndian.PutUint16(ehdr[58:60], 64)
		binary.LittleEndian.PutUint16(ehdr[60:62], 6) // 6 sections
		binary.LittleEndian.PutUint16(ehdr[62:64], 5) // shstrndx = 5
		out.Write(ehdr[:])
	} else {
		var ehdr [52]byte
		copy(ehdr[0:4], "\x7fELF")
		ehdr[4] = 1                                   // ELFCLASS32
		ehdr[5] = 1                                   // ELFDATA2LSB
		ehdr[6] = 1                                   // EV_CURRENT
		binary.LittleEndian.PutUint16(ehdr[16:18], 3) // ET_DYN
		binary.LittleEndian.PutUint16(ehdr[18:20], machine)
		binary.LittleEndian.PutUint32(ehdr[20:24], 1) // EV_CURRENT
		binary.LittleEndian.PutUint32(ehdr[32:36], offShdr)
		if machine == 40 {
			// EF_ARM_EABI_VER5 | EF_ARM_ABI_FLOAT_HARD
			binary.LittleEndian.PutUint32(ehdr[36:40], 0x05000400)
		}
		binary.LittleEndian.PutUint16(ehdr[40:42], 52)
		binary.LittleEndian.PutUint16(ehdr[46:48], 40)
		binary.LittleEndian.PutUint16(ehdr[48:50], 6) // 6 sections
		binary.LittleEndian.PutUint16(ehdr[50:52], 5) // shstrndx = 5
		out.Write(ehdr[:])
	}

	out.Write(dynsymBytes)
	out.Write(dynstrBytes)
	out.Write(dynamicBytes)
	out.Write(textBytes)
	out.Write(shstrtabBytes)

	writeShdr := func(name, shType, flags, addr, offset, size, link, info, addralign, entsize uint32) {
		if is64 {
			var sh [64]byte
			binary.LittleEndian.PutUint32(sh[0:4], name)
			binary.LittleEndian.PutUint32(sh[4:8], shType)
			binary.LittleEndian.PutUint64(sh[8:16], uint64(flags))
			binary.LittleEndian.PutUint64(sh[16:24], uint64(addr))
			binary.LittleEndian.PutUint64(sh[24:32], uint64(offset))
			binary.LittleEndian.PutUint64(sh[32:40], uint64(size))
			binary.LittleEndian.PutUint32(sh[40:44], link)
			binary.LittleEndian.PutUint32(sh[44:48], info)
			binary.LittleEndian.PutUint64(sh[48:56], uint64(addralign))
			binary.LittleEndian.PutUint64(sh[56:64], uint64(entsize))
			out.Write(sh[:])
		} else {
			var sh [40]byte
			binary.LittleEndian.PutUint32(sh[0:4], name)
			binary.LittleEndian.PutUint32(sh[4:8], shType)
			binary.LittleEndian.PutUint32(sh[8:12], flags)
			binary.LittleEndian.PutUint32(sh[12:16], addr)
			binary.LittleEndian.PutUint32(sh[16:20], offset)
			binary.LittleEndian.PutUint32(sh[20:24], size)
			binary.LittleEndian.PutUint32(sh[24:28], link)
			binary.LittleEndian.PutUint32(sh[28:32], info)
			binary.LittleEndian.PutUint32(sh[32:36], addralign)
			binary.LittleEndian.PutUint32(sh[36:40], entsize)
			out.Write(sh[:])
		}
	}

	symEntSize := uint32(16)
	dynEntSize := uint32(8)
	if is64 {
		symEntSize = 24
		dynEntSize = 16
	}
	_ = shEntSize

	// 0: SHT_NULL
	writeShdr(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	// 1: .dynsym (SHT_DYNSYM = 11, SHF_ALLOC = 2, link = 2 (.dynstr), info = 1)
	writeShdr(shOffDynsym, 11, 2, 0, offDynsym, uint32(len(dynsymBytes)), 2, 1, align, symEntSize)
	// 2: .dynstr (SHT_STRTAB = 3, SHF_ALLOC = 2)
	writeShdr(shOffDynstr, 3, 2, 0, offDynstr, uint32(len(dynstrBytes)), 0, 0, 1, 0)
	// 3: .dynamic (SHT_DYNAMIC = 6, SHF_ALLOC|SHF_WRITE = 3, link = 2 (.dynstr))
	writeShdr(shOffDynamic, 6, 3, 0, offDynamic, uint32(len(dynamicBytes)), 2, 0, align, dynEntSize)
	// 4: .text (SHT_PROGBITS = 1, SHF_ALLOC|SHF_EXECINSTR = 6)
	writeShdr(shOffText, 1, 6, 0x1000, offText, uint32(len(textBytes)), 0, 0, 16, 0)
	// 5: .shstrtab (SHT_STRTAB = 3)
	writeShdr(shOffShstrtab, 3, 0, 0, offShstrtab, uint32(len(shstrtabBytes)), 0, 0, 1, 0)

	return out.Bytes()
}
