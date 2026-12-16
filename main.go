package main

import (
	"fmt"
	"os"
	"time"

	"github.com/spf13/pflag"
	"mohabbat/mohabbat/build"
	"mohabbat/mohabbat/test"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "-t" {
		if err := runTestCLI(os.Args[2:]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	build.Main()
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
