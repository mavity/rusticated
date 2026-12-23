// Command mohabbat is the root CLI for building vegetables, running targets
// with -r/--run, and executing the unified test launcher with -t/--test.
//
// In -r mode on Windows (default, without --vegetable or --platform=node),
// the guest project is compiled to a standalone .wasm file while the
// payload-free runner (target/test-host/mohabbat-runner.exe, shared with -t)
// is built in parallel. Because the runner embeds only the Windows PAL, zwasm
// runtimes, and kwemu.wasm (never the guest brain.wasm), editing a project
// does not invalidate its pool or trigger zstd recompression.
package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/spf13/pflag"
	"mohabbat/mohabbat/build"
	"mohabbat/mohabbat/test"
)

func printRootHelp() {
	fmt.Println(`Usage:
  go run . [flags] <target>                      Build a vegetable (default: dist/<target>.exe)
  go run . -r [flags] <target> [guest args...]   Build and run a target (or .wasm file)
  go run . <target> -r [guest args...]           Build and run a target (post-positional form)
  go run . -t [filters...] [flags]               Run the unified test launcher
  go run . --runner [-o <out.exe>]               Build the payload-free Windows WASM runner

Build flags:
  -o, --out string        Output executable path
      --runner            Build payload-free Windows WASM runner
  -v, --verbose           Verbose build output

Run flags (-r, --run):
      --platform string   Host platform override (node)
      --vegetable         Build and run the full vegetable instead of the cached runner
  -v, --verbose           Verbose build output

Test flags (-t, --test):
      --test-platform strings        Platforms (native, x64-emulated, wasm, wasm-mohabbat, wasm-node, rust, zig, node)
      --stdio-idle-timeout duration  Fail a runner after this long without output (default 3m0s)
      --suite-timeout duration       Maximum duration of one test suite (default 30m0s)`)
}

func main() {
	args := os.Args[1:]
	if len(args) > 0 {
		switch args[0] {
		case "-h", "--help":
			printRootHelp()
			return
		case "-t", "--test":
			if err := runTestCLI(args[1:]); err != nil {
				fmt.Fprintln(os.Stderr, err)
				os.Exit(1)
			}
			return
		case "-r", "--run":
			exitForRun(runTargetCLI(args[1:]))
			return
		}
		if len(args) >= 2 && !strings.HasPrefix(args[0], "-") && (args[1] == "-r" || args[1] == "--run") {
			reordered := append([]string{args[0]}, args[2:]...)
			exitForRun(runTargetCLI(reordered))
			return
		}
	}
	build.Main()
}

func exitForRun(err error) {
	if err == nil {
		return
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		os.Exit(exitErr.ExitCode())
	}
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

func runTargetCLI(args []string) error {
	var (
		verbose   bool
		platform  string
		vegetable bool
	)
	fs := pflag.NewFlagSet("mohabbat -r", pflag.ContinueOnError)
	fs.SetInterspersed(false)
	fs.BoolVarP(&verbose, "verbose", "v", false, "Verbose build output")
	fs.StringVar(&platform, "platform", "", "Host platform override (node)")
	fs.BoolVar(&vegetable, "vegetable", false, "Build and run the full vegetable instead of the cached runner")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "Usage: go run . -r [flags] <target> [guest args...]")
		fmt.Fprintln(os.Stderr, "       go run . <target> -r [guest args...]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, pflag.ErrHelp) {
			return nil
		}
		return err
	}
	if fs.NArg() < 1 || strings.TrimSpace(fs.Arg(0)) == "" {
		fs.Usage()
		return fmt.Errorf("a target or .wasm path is required")
	}
	target := strings.TrimSpace(fs.Arg(0))
	guestArgs := fs.Args()[1:]

	repoRoot, err := os.Getwd()
	if err != nil {
		return err
	}

	platform = strings.ToLower(strings.TrimSpace(platform))
	if platform != "" && platform != "node" {
		return fmt.Errorf("unsupported --platform %q (supported: node)", platform)
	}

	isWasmFile := strings.HasSuffix(strings.ToLower(target), ".wasm")
	if isWasmFile {
		if _, err := os.Stat(target); err != nil {
			return fmt.Errorf("locate wasm module %s: %w", target, err)
		}
	}

	if vegetable && platform == "" && !isWasmFile {
		outPath, err := build.Build(build.Options{
			Verbose: verbose,
			Target:  target,
		})
		if err != nil {
			return err
		}
		return execAttached(runVegetableCommand(outPath, guestArgs), repoRoot)
	}

	var wasmPath, targetDir string
	if isWasmFile {
		wasmPath, err = filepath.Abs(target)
		if err != nil {
			return err
		}
	} else {
		targetDir = filepath.Join(repoRoot, filepath.FromSlash(target))
		wasmPath = filepath.Join(repoRoot, "target", "run", filepath.Base(targetDir)+".wasm")
	}

	if platform == "node" {
		if !isWasmFile {
			if err := build.BuildWasmWithConfig(repoRoot, targetDir, wasmPath, verbose); err != nil {
				return err
			}
		}
		nodeEntry := filepath.Join(repoRoot, "mohabbat", "js", "node", "index.js")
		cmdArgs := append([]string{nodeEntry, wasmPath}, guestArgs...)
		return execAttached(exec.Command("node", cmdArgs...), repoRoot)
	}

	if runtime.GOOS != "windows" {
		if isWasmFile {
			return fmt.Errorf("native payload-free runner is currently Windows-only; use --platform=node on %s", runtime.GOOS)
		}
		outPath, err := build.Build(build.Options{
			Verbose: verbose,
			Target:  target,
		})
		if err != nil {
			return err
		}
		return execAttached(runVegetableCommand(outPath, guestArgs), repoRoot)
	}

	// Build the guest WASM and payload-free runner concurrently; neither
	// depends on the other's output (ApplyKwemuOverlay is mutex-guarded).
	runnerPath := filepath.Join(repoRoot, "target", "test-host", "mohabbat-runner.exe")
	var (
		wg        sync.WaitGroup
		wasmErr   error
		runnerErr error
	)
	if !isWasmFile {
		wg.Add(1)
		go func() {
			defer wg.Done()
			wasmErr = build.BuildWasmWithConfig(repoRoot, targetDir, wasmPath, verbose)
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		_, runnerErr = build.Build(build.Options{
			Verbose:    verbose,
			RunnerMode: true,
			OutputPath: runnerPath,
		})
	}()
	wg.Wait()
	if wasmErr != nil {
		return wasmErr
	}
	if runnerErr != nil {
		return fmt.Errorf("build payload-free runner: %w", runnerErr)
	}
	cmdArgs := append([]string{wasmPath}, guestArgs...)
	return execAttached(exec.Command(runnerPath, cmdArgs...), repoRoot)
}

func runVegetableCommand(vegPath string, guestArgs []string) *exec.Cmd {
	if runtime.GOOS == "windows" {
		return exec.Command(vegPath, guestArgs...)
	}
	return exec.Command("sh", append([]string{vegPath}, guestArgs...)...)
}

func execAttached(cmd *exec.Cmd, dir string) error {
	cmd.Dir = dir
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func runTestCLI(args []string) error {
	var (
		platforms    []string
		idleTimeout  time.Duration
		suiteTimeout time.Duration
	)
	fs := pflag.NewFlagSet("mohabbat -t", pflag.ContinueOnError)
	fs.StringSliceVar(&platforms, "test-platform", nil, "Comma-separated or repeated test platforms (native, x64-emulated, wasm, wasm-mohabbat, wasm-node, rust, zig, node)")
	fs.DurationVar(&idleTimeout, "stdio-idle-timeout", 3*time.Minute, "Fail a runner after this long without output")
	fs.DurationVar(&suiteTimeout, "suite-timeout", 30*time.Minute, "Maximum duration of one test suite")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "Usage: go run . -t [project-or-filter...] [flags]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		if err == pflag.ErrHelp {
			return nil
		}
		return err
	}
	return test.Run(test.Options{
		Filters:      fs.Args(),
		Platforms:    platforms,
		IdleTimeout:  idleTimeout,
		SuiteTimeout: suiteTimeout,
	})
}
