package build

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"mohabbat/mohabbat"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/spf13/pflag"
)

func findMohabbatDir() (string, error) {
	// Try current working directory
	cwd, err := os.Getwd()
	if err != nil {
		return "", err
	}

	candidates := []string{
		filepath.Join(cwd, "mohabbat"),
		cwd,
		filepath.Dir(cwd),
	}

	for _, cand := range candidates {
		palDir := filepath.Join(cand, "pal")
		brotDir := filepath.Join(cand, "brot")
		if palInfo, palErr := os.Stat(palDir); palErr == nil && palInfo.IsDir() {
			if brotInfo, brotErr := os.Stat(brotDir); brotErr == nil && brotInfo.IsDir() {
				return cand, nil
			}
		}
	}

	return "", fmt.Errorf("could not locate mohabbat directory from %s", cwd)
}

func buildNodeWasm(repoRoot, componentsDir string, verbose bool) (string, error) {
	if err := mohabbat.ApplyBoaOverlay(repoRoot, verbose); err != nil {
		return "", fmt.Errorf("apply boa overlay: %w", err)
	}
	nodeDir := filepath.Join(repoRoot, "mohabbat", "node")
	outPath := filepath.Join(componentsDir, "builtin-node.wasm")
	if err := mohabbat.BuildProjectToWasm(repoRoot, nodeDir, outPath, verbose); err != nil {
		return "", fmt.Errorf("build mohabbat/node: %w", err)
	}
	info, err := os.Stat(outPath)
	if err != nil {
		return "", fmt.Errorf("locate built node.wasm (%s): %w", outPath, err)
	}
	if info.Size() == 0 {
		return "", fmt.Errorf("built node.wasm is empty: %s", outPath)
	}
	return outPath, nil
}

func checkTools() error {
	tools := []string{
		"zig",
	}
	for _, tool := range tools {
		if _, err := exec.LookPath(tool); err != nil {
			return fmt.Errorf("required build tool not found in PATH: %s", tool)
		}
	}
	return nil
}

func formatStepDuration(d time.Duration) string {
	if d < time.Second {
		return fmt.Sprintf("%dms", d.Milliseconds())
	}
	rounded := d.Round(time.Second)
	if rounded >= time.Minute {
		mins := int(rounded / time.Minute)
		secs := int((rounded % time.Minute) / time.Second)
		return fmt.Sprintf("%dm %ds", mins, secs)
	}
	return fmt.Sprintf("%ds", int(rounded/time.Second))
}

type stepPrinter struct {
	start   time.Time
	verbose bool
	ended   bool
}

func beginStep(verbose bool, format string, args ...any) *stepPrinter {
	if !verbose {
		return &stepPrinter{
			start:   time.Now(),
			verbose: false,
			ended:   true,
		}
	}
	fmt.Println(fmt.Sprintf(format, args...))
	return &stepPrinter{
		start:   time.Now(),
		verbose: true,
	}
}

func (s *stepPrinter) fail() {
	if s.ended {
		return
	}
	s.ended = true
	if !s.verbose {
		fmt.Println()
	}
}

func (s *stepPrinter) done() {
	if s.ended {
		return
	}
	s.ended = true
	d := formatStepDuration(time.Since(s.start))
	if s.verbose {
		fmt.Printf("🍆  Done (%s)\n", d)
	} else {
		fmt.Printf(" %s\n", d)
	}
}

// Options configures a single Mohabbat build invocation.
type Options struct {
	Verbose    bool
	RunnerMode bool
	RustPals   bool
	RustBrot   bool
	OutputPath string
	Target     string
}

// BuildWasmWithConfig compiles a project to WASM and appends mohabbat.config when present.
func BuildWasmWithConfig(repoRoot, targetDir, outWasmPath string, verbose bool) error {
	if err := os.MkdirAll(filepath.Dir(outWasmPath), 0o755); err != nil {
		return fmt.Errorf("create output directory: %w", err)
	}
	if err := mohabbat.BuildProjectToWasm(repoRoot, targetDir, outWasmPath, verbose); err != nil {
		return err
	}
	cfgPath := outWasmPath + ".app-config.json"
	appConfigJsonPath, err := writeAppConfigIfNeeded(targetDir, cfgPath)
	if err != nil {
		return fmt.Errorf("read app metadata in %s: %w", targetDir, err)
	}
	if appConfigJsonPath != "" {
		defer os.Remove(appConfigJsonPath)
		cfgBytes, err := os.ReadFile(appConfigJsonPath)
		if err != nil {
			return fmt.Errorf("read app-config.json: %w", err)
		}
		wasmBytes, err := os.ReadFile(outWasmPath)
		if err != nil {
			return fmt.Errorf("read built wasm: %w", err)
		}
		patched := appendWasmCustomSection(wasmBytes, "mohabbat.config", cfgBytes)
		if err := os.WriteFile(outWasmPath, patched, 0o644); err != nil {
			return fmt.Errorf("write configured wasm: %w", err)
		}
	}
	return nil
}

// Main runs the Mohabbat vegetable builder CLI.
func Main() {
	var opts Options
	fs := pflag.NewFlagSet("mohabbat build", pflag.ContinueOnError)
	fs.BoolVarP(&opts.Verbose, "verbose", "v", false, "Verbose build output")
	fs.BoolVar(&opts.RunnerMode, "runner", false, "Build payload-free Windows WASM runner")
	fs.BoolVar(&opts.RustPals, "rust-pals", true, "Use relocation-free Rust+SRK-AOT PAL binaries instead of Zig PALs")
	fs.BoolVar(&opts.RustBrot, "rust-brot", true, "Use relocation-free Rust+SRK-AOT Linux & Darwin brot launchers and Rust zstd.wasm")
	fs.StringVarP(&opts.OutputPath, "out", "o", "", "Output executable path")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "Usage: go run . [flags] <target>")
		fs.PrintDefaults()
	}
	if err := fs.Parse(os.Args[1:]); err != nil {
		if err == pflag.ErrHelp {
			return
		}
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(2)
	}
	if opts.RunnerMode {
		if fs.NArg() != 0 {
			fmt.Fprintln(os.Stderr, "Error: --runner does not take a target argument (usage: go run . --runner [-o <out.exe>])")
			os.Exit(2)
		}
	} else {
		if fs.NArg() != 1 || strings.TrimSpace(fs.Arg(0)) == "" {
			fmt.Fprintln(os.Stderr, "Error: an application target is required (usage: go run . [flags] <target>)")
			os.Exit(2)
		}
		opts.Target = strings.TrimSpace(fs.Arg(0))
	}
	if _, err := Build(opts); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}

// Build executes the Mohabbat build pipeline and returns the absolute output path.
func Build(opts Options) (string, error) {
	verbose := opts.Verbose
	runnerMode := opts.RunnerMode
	outputPath := opts.OutputPath

	totalStart := time.Now()
	if verbose {
		fmt.Println("================================================================================")
		fmt.Println("🍆  Mohabbat Vegetable Builder (Go)")
		fmt.Println("================================================================================")
	}

	nextDir, err := findMohabbatDir()
	if err != nil {
		return "", err
	}

	repoRoot := filepath.Dir(nextDir)
	targetName := strings.TrimSpace(opts.Target)
	if runnerMode {
		if targetName != "" {
			return "", fmt.Errorf("--runner does not take a target argument")
		}
		if outputPath == "" {
			outputPath = filepath.Join(repoRoot, "dist", "mohabbat-runner.exe")
		}
	} else {
		if targetName == "" {
			return "", fmt.Errorf("an application target is required")
		}
		if outputPath == "" {
			outputPath = filepath.Join(repoRoot, "dist", targetName+".exe")
		}
	}
	outputPath, err = filepath.Abs(outputPath)
	if err != nil {
		return "", fmt.Errorf("resolve output path: %w", err)
	}

	workDir := filepath.Join(nextDir, ".build")
	zigBuildDir := filepath.Join(workDir, "zig")
	componentsDir := filepath.Join(workDir, "components")
	templatesDir := filepath.Join(nextDir, "build", "templates")
	unixOutDir := filepath.Join(nextDir, "brot", "unix", "out")
	windowsHostDir := filepath.Join(nextDir, "brot", "windows-host")

	for _, dir := range []string{workDir, zigBuildDir, componentsDir, unixOutDir, filepath.Dir(outputPath)} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return "", fmt.Errorf("create directory %s: %w", dir, err)
		}
	}

	// Step 1: Preflight
	step := beginStep(verbose, "🍆  [1/5] Checking build tools and prerequisites...")
	if err := checkTools(); err != nil {
		step.fail()
		return "", err
	}
	step.done()

	var brainWasmPath string
	var appConfigJsonPath string
	if !runnerMode {
		targetDir := filepath.Join(repoRoot, filepath.FromSlash(targetName))
		brainName := filepath.Base(targetDir)
		brainWasmPath = filepath.Join(componentsDir, brainName+".wasm")
		step = beginStep(verbose, "🍆  Compiling WASM brain %s -> %s...", targetName, brainWasmPath)
		if err := mohabbat.BuildProjectToWasm(repoRoot, targetDir, brainWasmPath, verbose); err != nil {
			step.fail()
			return "", fmt.Errorf("building %s.wasm: %w", targetName, err)
		}
		appConfigJsonPath, err = writeAppConfigIfNeeded(targetDir, filepath.Join(componentsDir, brainName+".app-config.json"))
		if err != nil {
			step.fail()
			return "", fmt.Errorf("reading app metadata in %s: %w", targetDir, err)
		}
		step.done()
	}

	// Step 2: Build Zig flat components, kwemu.wasm, and Windows CLR host/runner
	// in parallel. Only runZigBuild depends on prepareZwasmOverlay, so start
	// kwemu.wasm and dotnet build immediately without waiting for it.
	step = beginStep(verbose, "🍆  [2/5] Compiling Zig flat components and Unix Brot launchers in parallel...")

	darwinStubTbd := filepath.Join(nextDir, "brot", "unix", "darwin-stubs", "libSystem.tbd")
	palAbiPath := filepath.Join(nextDir, "pal", "abi", "guest.zig")

	var (
		compileWg         sync.WaitGroup
		zigErr            error
		rustPalsErr       error
		rustBrotErr       error
		nodeWasmErr       error
		dotnetErr         error
		dotnetX64Err      error
		nodeWasmPath      string
		windowsRunnerExe  string
		windowsHostExe    string
		windowsHostX64Exe string
	)

	zigStep := ""
	if runnerMode {
		zigStep = "runner"
	}
	compileWg.Add(1)
	go func() {
		defer compileWg.Done()
		zwasmRootPath, err := prepareZwasmOverlay(zigBuildDir, verbose)
		if err != nil {
			zigErr = fmt.Errorf("preparing zwasm source overlay: %w", err)
			return
		}
		var zigExtra []string
		if opts.RustPals {
			zigExtra = append(zigExtra, "-Dskip-zig-pals=true")
		}
		if opts.RustBrot && !runnerMode {
			zigExtra = append(zigExtra, "-Dskip-zig-brot=true")
		}
		zigErr = runZigBuildWithArgs(nextDir, zigStep, zwasmRootPath, zigExtra, verbose)
		if zigErr == nil && (opts.RustPals || (opts.RustBrot && !runnerMode)) {
			if err := ensureRustcCodegenSrk(repoRoot, nextDir, verbose); err != nil {
				rustPalsErr = err
				return
			}
		}
		if zigErr == nil && opts.RustPals {
			rustPalsErr = runZigBuild(nextDir, "rust-pals", zwasmRootPath, verbose)
		}
		if zigErr == nil && opts.RustBrot && !runnerMode {
			rustBrotErr = runZigBuild(nextDir, "rust-brot", zwasmRootPath, verbose)
		}
	}()

	// Unified ddlj.wasm (built by `zig build hourglass`) delivers both ARM64
	// emulation and Node.js emulation, replacing the separate Boa node.wasm.
	_ = buildNodeWasm

	if runnerMode {
		windowsRunnerExe = filepath.Join(workDir, "MohabbatWindowsRunner.exe")
		compileWg.Add(1)
		go func() {
			defer compileWg.Done()
			dotnetErr = buildWindowsRunnerExe(windowsHostDir, workDir, windowsRunnerExe, "anycpu", verbose)
		}()
	} else {
		windowsHostExe = filepath.Join(workDir, "MohabbatWindowsHost.exe")
		windowsHostX64Exe = filepath.Join(workDir, "MohabbatWindowsHost-x64.exe")
		compileWg.Add(2)
		go func() {
			defer compileWg.Done()
			dotnetErr = buildWindowsHostExe(windowsHostDir, workDir, windowsHostExe, "anycpu", verbose)
		}()
		go func() {
			defer compileWg.Done()
			dotnetX64Err = buildWindowsHostExe(windowsHostDir, workDir, windowsHostX64Exe, "x64", verbose)
		}()
	}

	palAbiDep := ZigDep{Name: "pal_abi", Path: palAbiPath}

	flatDefs := []ZigFlatConfig{
		// Movable literal zero-relocation Hourglass Runtime Slice (ISA-shared)
		{
			Name:         "runtime-x86_64",
			RootFile:     filepath.Join(nextDir, "hourglass", "host", "pal_entry.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "x86_64",
			Optimize:     "ReleaseFast",
			LinkerScript: filepath.Join(nextDir, "hourglass", "hourglass.ld"),
			EntrySymbol:  "hourglass_entry",
			MaxSize:      8 * 1024 * 1024,
			IsRuntime:    false,
			OutFileName:  "runtime-x86_64",
		},
		{
			Name:         "runtime-aarch64",
			RootFile:     filepath.Join(nextDir, "hourglass", "host", "pal_entry.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "aarch64",
			Optimize:     "ReleaseFast",
			LinkerScript: filepath.Join(nextDir, "hourglass", "hourglass.ld"),
			EntrySymbol:  "hourglass_entry",
			MaxSize:      8 * 1024 * 1024,
			IsRuntime:    false,
			OutFileName:  "runtime-aarch64",
		},
		// Windows PAL
		{
			Name:         "platform-windows-x86_64",
			RootFile:     filepath.Join(nextDir, "pal", "windows", "platform.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "x86_64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "windows", "platform.ld"),
			EntrySymbol:  "windows_platform_entry",
			MaxSize:      256 * 1024,
			OutFileName:  "platform-windows-x86_64",
		},
		{
			Name:         "platform-windows-aarch64",
			RootFile:     filepath.Join(nextDir, "pal", "windows", "platform.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "aarch64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "windows", "platform.ld"),
			EntrySymbol:  "windows_platform_entry",
			MaxSize:      256 * 1024,
			OutFileName:  "platform-windows-aarch64",
		},
		// Linux PAL
		{
			Name:         "platform-linux-x86_64",
			RootFile:     filepath.Join(nextDir, "pal", "unix", "platform_linux.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "x86_64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "unix", "platform.ld"),
			EntrySymbol:  "unix_platform_entry",
			MaxSize:      512 * 1024,
			OutFileName:  "platform-linux-x86_64",
		},
		{
			Name:         "platform-linux-aarch64",
			RootFile:     filepath.Join(nextDir, "pal", "unix", "platform_linux.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "aarch64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "unix", "platform.ld"),
			EntrySymbol:  "unix_platform_entry",
			MaxSize:      512 * 1024,
			OutFileName:  "platform-linux-aarch64",
		},
		// Darwin PAL
		{
			Name:         "platform-darwin-x86_64",
			RootFile:     filepath.Join(nextDir, "pal", "unix", "platform_darwin.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "x86_64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "unix", "platform.ld"),
			EntrySymbol:  "unix_platform_entry",
			MaxSize:      512 * 1024,
			OutFileName:  "platform-darwin-x86_64",
		},
		{
			Name:         "platform-darwin-aarch64",
			RootFile:     filepath.Join(nextDir, "pal", "unix", "platform_darwin.zig"),
			Deps:         []ZigDep{palAbiDep},
			Arch:         "aarch64",
			Optimize:     "ReleaseSmall",
			LinkerScript: filepath.Join(nextDir, "pal", "unix", "platform.ld"),
			EntrySymbol:  "unix_platform_entry",
			MaxSize:      512 * 1024,
			OutFileName:  "platform-darwin-aarch64",
		},
	}

	brotConfigs := []ZigBrotConfig{
		{
			Name:        "brot-x86_64-linux",
			ZigTarget:   "x86_64-linux",
			OutFileName: "brot-x86_64-unknown-linux-gnu",
		},
		{
			Name:        "brot-aarch64-linux",
			ZigTarget:   "aarch64-linux",
			OutFileName: "brot-aarch64-unknown-linux-gnu",
		},
		{
			Name:        "brot-x86_64-darwin",
			ZigTarget:   "x86_64-macos",
			DarwinStub:  darwinStubTbd,
			OutFileName: "brot-x86_64-apple-darwin",
		},
		{
			Name:        "brot-aarch64-darwin",
			ZigTarget:   "aarch64-macos",
			DarwinStub:  darwinStubTbd,
			OutFileName: "brot-aarch64-apple-darwin",
		},
	}

	nodePtyConfigs := []ZigNodePtyConfig{
		{Name: "nodepty-linux-x64", ZigTarget: "x86_64-linux", OutFileName: "nodepty-linux-x64.node"},
		{Name: "nodepty-linux-arm64", ZigTarget: "aarch64-linux", OutFileName: "nodepty-linux-arm64.node"},
		{Name: "nodepty-darwin-x64", ZigTarget: "x86_64-macos", DarwinStub: darwinStubTbd, OutFileName: "nodepty-darwin-x64.node"},
		{Name: "nodepty-darwin-arm64", ZigTarget: "aarch64-macos", DarwinStub: darwinStubTbd, OutFileName: "nodepty-darwin-arm64.node"},
		{Name: "nodepty-win32-x64", ZigTarget: "x86_64-windows", OutFileName: "nodepty-win32-x64.node"},
		{Name: "nodepty-win32-arm64", ZigTarget: "aarch64-windows", OutFileName: "nodepty-win32-arm64.node"},
	}

	compileWg.Wait()

	var errs []error
	if zigErr != nil {
		errs = append(errs, zigErr)
	}
	if rustPalsErr != nil {
		errs = append(errs, fmt.Errorf("building Rust PALs: %w", rustPalsErr))
	}
	if rustBrotErr != nil {
		errs = append(errs, fmt.Errorf("building Rust Linux brot: %w", rustBrotErr))
	}
	if nodeWasmErr != nil {
		errs = append(errs, fmt.Errorf("node.wasm: %w", nodeWasmErr))
	}
	if dotnetErr != nil {
		if runnerMode {
			errs = append(errs, fmt.Errorf("building Windows runner: %w", dotnetErr))
		} else {
			errs = append(errs, fmt.Errorf("building Windows host: %w", dotnetErr))
		}
	}
	if dotnetX64Err != nil {
		errs = append(errs, fmt.Errorf("building Windows x64 host: %w", dotnetX64Err))
	}
	if len(errs) > 0 {
		step.fail()
		for _, e := range errs {
			fmt.Fprintf(os.Stderr, "Error: %v\n", e)
		}
		return "", errs[0]
	}

	zigOutDir := filepath.Join(nextDir, "zig-out")
	builtBins := make(map[string]string)
	for _, def := range flatDefs {
		if runnerMode && !strings.HasPrefix(def.Name, "runtime-") && !strings.HasPrefix(def.Name, "platform-windows-") {
			continue
		}
		if opts.RustPals && strings.HasPrefix(def.Name, "platform-") {
			srcBin := filepath.Join(zigOutDir, "components", def.Name+".bin")
			dstBin := filepath.Join(componentsDir, def.OutFileName+".bin")
			binPath, err := stageZigArtifact(srcBin, dstBin, 0o644)
			if err != nil {
				errs = append(errs, fmt.Errorf("rust PAL %s: %w", def.Name, err))
				continue
			}
			builtBins[def.OutFileName] = binPath
			continue
		}
		binPath, err := finalizeZigFlatComponent(zigOutDir, componentsDir, def)
		if err != nil {
			errs = append(errs, fmt.Errorf("flat component %s: %w", def.Name, err))
			continue
		}
		builtBins[def.OutFileName] = binPath
	}

	nodeOutDir := filepath.Join(nextDir, "brot", "node", "out")
	var nodeZstdWasmPath string
	if !runnerMode {
		for _, bcfg := range brotConfigs {
			if opts.RustBrot {
				arch := "aarch64"
				if strings.Contains(bcfg.Name, "x86_64") {
					arch = "x86_64"
				}
				outPath := filepath.Join(unixOutDir, bcfg.OutFileName)
				if bcfg.DarwinStub != "" {
					flatPath := filepath.Join(zigOutDir, "components", "brot-darwin-"+arch+".bin")
					if err := packRustBrotDarwin(flatPath, outPath, arch); err != nil {
						errs = append(errs, fmt.Errorf("rust Darwin brot %s: %w", bcfg.Name, err))
					}
					continue
				}
				flatPath := filepath.Join(zigOutDir, "components", "brot-linux-"+arch+".bin")
				if err := packRustBrotLinux(flatPath, outPath, arch); err != nil {
					errs = append(errs, fmt.Errorf("rust brot %s: %w", bcfg.Name, err))
				}
				continue
			}
			if _, err := finalizeZigBrotRunner(zigOutDir, unixOutDir, bcfg); err != nil {
				errs = append(errs, fmt.Errorf("brot runner %s: %w", bcfg.Name, err))
			}
		}

		zstdSrc := filepath.Join(zigOutDir, "node", "zstd.wasm")
		if opts.RustBrot {
			zstdSrc = filepath.Join(zigOutDir, "node", "zstd-rust.wasm")
		}
		p, err := stageZigArtifact(zstdSrc, filepath.Join(nodeOutDir, "zstd.wasm"), 0o644)
		if err != nil {
			errs = append(errs, fmt.Errorf("zstd.wasm: %w", err))
		} else {
			nodeZstdWasmPath = p
		}

		for _, ncfg := range nodePtyConfigs {
			p, err := stageZigArtifact(filepath.Join(zigOutDir, "node", ncfg.OutFileName), filepath.Join(nodeOutDir, ncfg.OutFileName), 0o755)
			if err != nil {
				errs = append(errs, fmt.Errorf("%s: %w", ncfg.Name, err))
				continue
			}
			builtBins[ncfg.OutFileName] = p
		}
	}

	if len(errs) > 0 {
		step.fail()
		for _, e := range errs {
			fmt.Fprintf(os.Stderr, "Error: %v\n", e)
		}
		return "", errs[0]
	}
	step.done()

	// Step 3: Windows CLR host embeds only ZstdSharp; all native/WASM components live in the shared compressed pool.
	step = beginStep(verbose, "🍆  [3/5] Preparing Windows CLR Host (shared compressed pool will be appended)...")
	step.done()

	if runnerMode {
		step = beginStep(verbose, "🍆  [5/5] Assembling payload-free Windows runner...")
		runnerAssets := AssemblyAssets{
			PlatformWindowsX86_64:  builtBins["platform-windows-x86_64"],
			PlatformWindowsAarch64: builtBins["platform-windows-aarch64"],
			RuntimeX86_64:          builtBins["runtime-x86_64"],
			RuntimeAarch64:         builtBins["runtime-aarch64"],
			KwemuWasm:              filepath.Join(nextDir, "zig-out", "hourglass", "ddlj.wasm"),
			NodeWasm:               nodeWasmPath,
		}
		if err := assembleRunner(windowsRunnerExe, runnerAssets, outputPath); err != nil {
			step.fail()
			return "", fmt.Errorf("runner assembly: %w", err)
		}
		step.done()
	} else {
		// Step 5: Vegetable Assembly
		step = beginStep(verbose, "🍆  [5/5] Assembling unified single-file vegetable...")

		brotNames := []string{
			"brot-x86_64-unknown-linux-gnu",
			"brot-aarch64-unknown-linux-gnu",
			"brot-x86_64-apple-darwin",
			"brot-aarch64-apple-darwin",
		}

		brotPaths := make(map[string]string)
		for _, name := range brotNames {
			p := filepath.Join(unixOutDir, name)
			if _, err := os.Stat(p); err != nil {
				step.fail()
				return "", fmt.Errorf("missing required Brot runner: %s", p)
			}
			brotPaths[name] = p
		}

		meta := mohabbat.GetBuildMetadata(repoRoot)
		assemblyAssets := AssemblyAssets{
			BrotLinuxX86_64:        brotPaths["brot-x86_64-unknown-linux-gnu"],
			BrotLinuxAarch64:       brotPaths["brot-aarch64-unknown-linux-gnu"],
			BrotDarwinX86_64:       brotPaths["brot-x86_64-apple-darwin"],
			BrotDarwinAarch64:      brotPaths["brot-aarch64-apple-darwin"],
			PlatformWindowsX86_64:  builtBins["platform-windows-x86_64"],
			PlatformWindowsAarch64: builtBins["platform-windows-aarch64"],
			PlatformLinuxX86_64:    builtBins["platform-linux-x86_64"],
			PlatformLinuxAarch64:   builtBins["platform-linux-aarch64"],
			PlatformDarwinX86_64:   builtBins["platform-darwin-x86_64"],
			PlatformDarwinAarch64:  builtBins["platform-darwin-aarch64"],
			RuntimeX86_64:          builtBins["runtime-x86_64"],
			RuntimeAarch64:         builtBins["runtime-aarch64"],
			BrainWasm:              brainWasmPath,
			KwemuWasm:              filepath.Join(nextDir, "zig-out", "hourglass", "ddlj.wasm"),
			NodeWasm:               nodeWasmPath,
			NodeStarterJs:          filepath.Join(nextDir, "brot", "node", "starter.js"),
			NodeZstdWasm:           nodeZstdWasmPath,
			WashmhostNodeJs:         filepath.Join(nextDir, "js", "node", "index.js"),
			WashmhostBrowserJs:      filepath.Join(nextDir, "js", "browser", "index.js"),
			BrowserBootJs:           filepath.Join(templatesDir, "browser-boot.js"),
			BrowserTerminalJs:       filepath.Join(templatesDir, "browser-terminal.js"),
			BrowserCrtJs:            filepath.Join(templatesDir, "browser-crt.js"),
			BrowserMountJs:          filepath.Join(templatesDir, "browser-mount.js"),
			XtermJs:                 filepath.Join(nextDir, "build", "vendor", "xterm", "xterm.js"),
			XtermCss:                filepath.Join(nextDir, "build", "vendor", "xterm", "xterm.css"),
			AddonFitJs:              filepath.Join(nextDir, "build", "vendor", "xterm", "addon-fit.js"),
			AddonUnicodeGraphemesJs: filepath.Join(nextDir, "build", "vendor", "xterm", "addon-unicode-graphemes.js"),
			AddonWebglJs:            filepath.Join(nextDir, "build", "vendor", "xterm", "addon-webgl.js"),
			AppConfigJson:           appConfigJsonPath,
			NodePtyLinuxX64:         builtBins["nodepty-linux-x64.node"],
			NodePtyLinuxArm64:      builtBins["nodepty-linux-arm64.node"],
			NodePtyDarwinX64:       builtBins["nodepty-darwin-x64.node"],
			NodePtyDarwinArm64:     builtBins["nodepty-darwin-arm64.node"],
			NodePtyWin32X64:        builtBins["nodepty-win32-x64.node"],
			NodePtyWin32Arm64:      builtBins["nodepty-win32-arm64.node"],
			WindowsHostX64:         windowsHostX64Exe,
			Version:                meta.Version,
			BuildTime:              meta.Time,
		}

		if err := assembleVegetable(windowsHostExe, assemblyAssets, templatesDir, outputPath); err != nil {
			step.fail()
			return "", fmt.Errorf("vegetable assembly: %w", err)
		}
		step.done()
	}
	if verbose {
		outputBytes, err := os.ReadFile(outputPath)
		if err != nil {
			return "", fmt.Errorf("reading assembled output: %w", err)
		}
		hash := sha256.Sum256(outputBytes)
		hashHex := hex.EncodeToString(hash[:])

		duration := time.Since(totalStart).Round(time.Millisecond)
		fmt.Println("================================================================================")
		fmt.Printf("🍆  SUCCESS: Assembled unified vegetable: %s\n", outputPath)
		fmt.Printf("🍆  Size:     %d bytes\n", len(outputBytes))
		fmt.Printf("🍆  SHA-256:  %s\n", strings.ToUpper(hashHex))
		fmt.Printf("🍆  Duration: %v\n", duration)
		fmt.Println("================================================================================")
	}
	return outputPath, nil
}
