package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

type ZigFlatConfig struct {
	Name         string
	RootFile     string
	Deps         []ZigDep
	Arch         string // "x86_64" or "aarch64"
	Optimize     string // "ReleaseFast" or "ReleaseSmall"
	LinkerScript string
	EntrySymbol  string
	MaxSize      int64
	IsRuntime    bool
	OutFileName  string
}

type ZigDep struct {
	Name string
	Path string
	Deps []ZigDep
}

type ZigBrotConfig struct {
	Name        string
	ZigTarget   string
	DarwinStub  string
	OutFileName string
}

type ZigNodePtyConfig struct {
	Name        string
	ZigTarget   string
	DarwinStub  string
	OutFileName string
}

func appendZigModuleArgs(args []string, deps []ZigDep) []string {
	for _, d := range deps {
		for _, sub := range d.Deps {
			args = append(args, "--dep", sub.Name)
		}
		args = append(args, fmt.Sprintf("-M%s=%s", d.Name, d.Path))
		if len(d.Deps) > 0 {
			args = appendZigModuleArgs(args, d.Deps)
		}
	}
	return args
}

func buildZigFlatComponent(nextDir, zigBuildDir, outDir string, cfg ZigFlatConfig, verbose bool) (string, error) {
	triple := cfg.Arch + "-freestanding"
	opt := cfg.Optimize
	if opt == "" {
		opt = "ReleaseFast"
	}

	compDir := filepath.Join(zigBuildDir, cfg.Name)
	if err := os.MkdirAll(compDir, 0o755); err != nil {
		return "", fmt.Errorf("create build dir %s: %w", compDir, err)
	}
	objPath := filepath.Join(compDir, cfg.OutFileName+".o")
	elfPath := filepath.Join(outDir, cfg.OutFileName+".elf")
	binPath := filepath.Join(outDir, cfg.OutFileName+".bin")

	args := []string{
		"build-obj",
		"-target", triple,
		"-O", opt,
		"-fPIC",
		"-fno-stack-protector",
		"-fno-omit-frame-pointer",
		"-femit-bin=" + objPath,
	}
	if cfg.Arch == "aarch64" {
		args = append(args, "-mcpu=baseline+reserve_x18")
	}
	if cfg.IsRuntime {
		args = append(args, "-fsingle-threaded")
	}
	for _, d := range cfg.Deps {
		args = append(args, "--dep", d.Name)
	}
	args = append(args, fmt.Sprintf("-Mroot=%s", cfg.RootFile))
	args = appendZigModuleArgs(args, cfg.Deps)

	cmd := exec.Command("zig", args...)
	cmd.Dir = nextDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return "", fmt.Errorf("zig build-obj %s (%s): %w\n%s", cfg.Name, triple, err, string(out))
	}

	lldArgs := []string{
		"ld.lld",
		"-T", cfg.LinkerScript,
		"--build-id=none",
		"--gc-sections",
		"--no-undefined",
		"-o", elfPath,
		objPath,
	}
	if out, err := exec.Command("zig", lldArgs...).CombinedOutput(); err != nil {
		return "", fmt.Errorf("zig ld.lld linking %s: %w\n%s", cfg.Name, err, string(out))
	}

	finalBytes, err := validateFlatELF(elfPath, cfg)
	if err != nil {
		return "", err
	}

	if cfg.IsRuntime {
		footer, err := buildZigRuntimeRwPrefixRelocs(cfg.LinkerScript, objPath, outDir, cfg.OutFileName)
		if err != nil {
			return "", fmt.Errorf("append RW-prefix relocs for %s: %w", cfg.Name, err)
		}
		finalBytes = append(finalBytes, footer...)
	}

	if err := writeFileIfChanged(binPath, finalBytes, 0o644); err != nil {
		return "", fmt.Errorf("write binary %s: %w", binPath, err)
	}

	info, err := os.Stat(binPath)
	if err != nil {
		return "", fmt.Errorf("stat binary %s: %w", binPath, err)
	}
	maxSize := cfg.MaxSize
	if maxSize <= 0 {
		maxSize = 4096
	}
	if info.Size() == 0 || info.Size() > maxSize {
		return "", fmt.Errorf("component %s must fit within %d bytes (got %d bytes)", cfg.Name, maxSize, info.Size())
	}
	return binPath, nil
}

func buildZigRuntimeRwPrefixRelocs(linkerScript, objPath, outDir, outName string) ([]byte, error) {
	preElfPath := filepath.Join(outDir, ".pre-"+outName+".elf")
	defer os.Remove(preElfPath)

	lldArgs := []string{
		"ld.lld",
		"-T", linkerScript,
		"--build-id=none",
		"--gc-sections",
		"--no-undefined",
		"--emit-relocs",
		"-o", preElfPath,
		objPath,
	}
	if out, err := exec.Command("zig", lldArgs...).CombinedOutput(); err != nil {
		return nil, fmt.Errorf("zig ld.lld --emit-relocs: %w\n%s", err, string(out))
	}

	rwInitBytes, offsets, err := extractRuntimeRwInitAndRelocs(preElfPath)
	if err != nil {
		return nil, err
	}

	var buf bytes.Buffer
	_ = binary.Write(&buf, binary.LittleEndian, uint32(0x52454C4F))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(len(rwInitBytes)))
	_ = binary.Write(&buf, binary.LittleEndian, uint32(len(offsets)))
	buf.Write(rwInitBytes)
	for _, off := range offsets {
		_ = binary.Write(&buf, binary.LittleEndian, off)
	}
	return buf.Bytes(), nil
}

func buildZigBrotRunner(nextDir, outDir string, cfg ZigBrotConfig, verbose bool) (string, error) {
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return "", fmt.Errorf("create brot out dir %s: %w", outDir, err)
	}
	outPath := filepath.Join(outDir, cfg.OutFileName)
	mainZig := filepath.Join(nextDir, "brot", "unix", "src", "main.zig")

	args := []string{
		"build-exe",
		"-target", cfg.ZigTarget,
		"-O", "ReleaseSmall",
		"-fno-stack-protector",
		"-fPIE",
		"-fsingle-threaded",
		"-femit-bin=" + outPath,
		mainZig,
	}
	if cfg.DarwinStub != "" {
		args = append(args, cfg.DarwinStub)
	}

	cmd := exec.Command("zig", args...)
	cmd.Dir = nextDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return "", fmt.Errorf("zig build-exe %s (%s): %w\n%s", cfg.Name, cfg.ZigTarget, err, string(out))
	}

	if cfg.DarwinStub == "" {
		if err := validateBrotRunnerELF(outPath, cfg.Name); err != nil {
			return "", err
		}
	}
	return outPath, nil
}

func buildZigZstdWasm(nextDir, outDir string, verbose bool) (string, error) {
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return "", fmt.Errorf("create node out dir %s: %w", outDir, err)
	}
	outPath := filepath.Join(outDir, "zstd.wasm")
	rootZig := filepath.Join(nextDir, "brot", "node", "zstd_wasm.zig")
	base122Zig := filepath.Join(nextDir, "brot", "unix", "src", "base122.zig")
	decompZig := filepath.Join(nextDir, "brot", "unix", "src", "decompress.zig")
	poolZig := filepath.Join(nextDir, "brot", "unix", "src", "pool.zig")

	args := []string{
		"build-exe",
		"-target", "wasm32-freestanding",
		"-fno-entry",
		"-OReleaseSmall",
		"-fstrip",
		"--export=zstd_alloc",
		"--export=b122_decode_inplace",
		"--export=zstd_decompress",
		"--export=pool_ptr",
		"--export=pool_len",
		"--export=browser_boot",
		"--dep", "base122",
		"--dep", "decompress",
		"--dep", "pool",
		"-Mroot=" + rootZig,
		"-Mbase122=" + base122Zig,
		"-Mdecompress=" + decompZig,
		"-Mpool=" + poolZig,
		"-femit-bin=" + outPath,
	}
	cmd := exec.Command("zig", args...)
	cmd.Dir = nextDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return "", fmt.Errorf("zig build-exe zstd.wasm: %w\n%s", err, string(out))
	}
	return outPath, nil
}

func buildZigNodePty(nextDir, outDir string, cfg ZigNodePtyConfig, verbose bool) (string, error) {
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return "", fmt.Errorf("create nodepty out dir %s: %w", outDir, err)
	}
	outPath := filepath.Join(outDir, cfg.OutFileName)
	libZig := filepath.Join(nextDir, "nodepty", "src", "lib.zig")

	args := []string{
		"build-lib",
		"-dynamic",
		"-target", cfg.ZigTarget,
		"-OReleaseSmall",
		"-fstrip",
		"-femit-bin=" + outPath,
		libZig,
	}
	if cfg.DarwinStub != "" {
		args = append(args, cfg.DarwinStub, "-fallow-shlib-undefined")
	} else if !strings.Contains(cfg.ZigTarget, "windows") {
		args = append(args, "-fallow-shlib-undefined")
	}

	cmd := exec.Command("zig", args...)
	cmd.Dir = nextDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return "", fmt.Errorf("zig build-lib %s (%s): %w\n%s", cfg.Name, cfg.ZigTarget, err, string(out))
	}
	return outPath, nil
}
