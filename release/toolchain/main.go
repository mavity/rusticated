// Command toolchain stages aarch64-linux Zig, Go, Rust, and Alpine musl CRT
// single-file ZIPs + manifest.json in release/dist/toolchain/ (gitignored)
// for manual upload to the Cloudflare R2 assets bucket.
package main

import (
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"

	"mohabbat/mohabbat"
)

func main() {
	ws, err := mohabbat.ResolveWorkspace("")
	if err != nil {
		fmt.Fprintf(os.Stderr, "error locating workspace root: %v\n", err)
		os.Exit(1)
	}

	var (
		outDir string
		force  bool
		only   string
	)
	defaultOut := filepath.Join(ws, "release", "dist", "toolchain")
	flag.StringVar(&outDir, "out", defaultOut, "Output directory for toolchain ZIPs and manifest.json")
	flag.BoolVar(&force, "force", false, "Re-download and repack all selected toolchains")
	flag.StringVar(&only, "only", "", "Comma-separated subset of toolchains (crt-musl,zig,go,rust)")
	flag.Parse()

	args := []string{
		"run", "./mohabbat/cmd/pack-toolchains",
		"-out", outDir,
	}
	if force {
		args = append(args, "-force")
	}
	if only != "" {
		args = append(args, "-only", only)
	}
	args = append(args, flag.Args()...)

	cmd := exec.Command("go", args...)
	cmd.Dir = ws
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		os.Exit(1)
	}

	fmt.Printf("\nReady for R2 upload from: %s\n", outDir)
}
