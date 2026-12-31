package build

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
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

func runZigBuild(nextDir, step, zwasmRootPath string, verbose bool) error {
	return runZigBuildWithArgs(nextDir, step, zwasmRootPath, nil, verbose)
}

func runZigBuildWithArgs(nextDir, step, zwasmRootPath string, extraArgs []string, verbose bool) error {
	args := []string{"build"}
	if step != "" {
		args = append(args, step)
	}
	if zwasmRootPath != "" {
		args = append(args, "-Dzwasm-root="+zwasmRootPath)
	}
	args = append(args, extraArgs...)
	cmd := exec.Command("zig", args...)
	cmd.Dir = nextDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			return fmt.Errorf("zig %s: %w", strings.Join(args, " "), err)
		}
		return nil
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("zig %s: %w\n%s", strings.Join(args, " "), err, string(out))
	}
	return nil
}

func finalizeZigFlatComponent(zigOutDir, outDir string, cfg ZigFlatConfig) (string, error) {
	elfPath := filepath.Join(zigOutDir, "components", cfg.OutFileName+".elf")
	binPath := filepath.Join(outDir, cfg.OutFileName+".bin")

	finalBytes, err := validateFlatELF(elfPath, cfg)
	if err != nil {
		return "", err
	}

	if cfg.IsRuntime {
		preElfPath := filepath.Join(zigOutDir, "components", ".pre-"+cfg.OutFileName+".elf")
		rwInitBytes, offsets, err := extractRuntimeRwInitAndRelocs(preElfPath)
		if err != nil {
			return "", fmt.Errorf("append RW-prefix relocs for %s: %w", cfg.Name, err)
		}
		var buf bytes.Buffer
		_ = binary.Write(&buf, binary.LittleEndian, uint32(0x52454C4F))
		_ = binary.Write(&buf, binary.LittleEndian, uint32(len(rwInitBytes)))
		_ = binary.Write(&buf, binary.LittleEndian, uint32(len(offsets)))
		buf.Write(rwInitBytes)
		for _, off := range offsets {
			_ = binary.Write(&buf, binary.LittleEndian, off)
		}
		finalBytes = append(finalBytes, buf.Bytes()...)
	} else if strings.HasPrefix(cfg.Name, "platform-linux-") {
		preElfPath := filepath.Join(zigOutDir, "components", ".pre-"+cfg.OutFileName+".elf")
		offsets, err := extractPayloadAbs64Relocs(preElfPath)
		if err != nil {
			return "", fmt.Errorf("append payload relocs for %s: %w", cfg.Name, err)
		}
		if len(offsets) > 0 {
			var buf bytes.Buffer
			_ = binary.Write(&buf, binary.LittleEndian, uint32(0x52454C4F))
			_ = binary.Write(&buf, binary.LittleEndian, uint32(len(offsets)))
			for _, off := range offsets {
				_ = binary.Write(&buf, binary.LittleEndian, off)
			}
			finalBytes = append(finalBytes, buf.Bytes()...)
		}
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

func stageZigArtifact(srcPath, dstPath string, perm os.FileMode) (string, error) {
	data, err := os.ReadFile(srcPath)
	if err != nil {
		return "", fmt.Errorf("read zig-out artifact %s: %w", srcPath, err)
	}
	if err := writeFileIfChanged(dstPath, data, perm); err != nil {
		return "", fmt.Errorf("stage %s: %w", dstPath, err)
	}
	return dstPath, nil
}

func finalizeZigBrotRunner(zigOutDir, outDir string, cfg ZigBrotConfig) (string, error) {
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return "", fmt.Errorf("create brot out dir %s: %w", outDir, err)
	}
	srcPath := filepath.Join(zigOutDir, "unix", cfg.OutFileName)
	outPath := filepath.Join(outDir, cfg.OutFileName)
	if _, err := stageZigArtifact(srcPath, outPath, 0o755); err != nil {
		return "", err
	}
	if cfg.DarwinStub == "" {
		if err := validateBrotRunnerELF(outPath, cfg.Name); err != nil {
			return "", err
		}
	}
	return outPath, nil
}

func buildZigZstdWasm(nextDir, outDir string, verbose bool) (string, error) {
	if err := runZigBuild(nextDir, "zstd-wasm", "", verbose); err != nil {
		return "", err
	}
	srcPath := filepath.Join(nextDir, "zig-out", "node", "zstd.wasm")
	outPath := filepath.Join(outDir, "zstd.wasm")
	return stageZigArtifact(srcPath, outPath, 0o644)
}

func buildRustZstdWasm(nextDir, outDir string, verbose bool) (string, error) {
	if err := runZigBuild(nextDir, "rust-zstd-wasm", "", verbose); err != nil {
		return "", err
	}
	srcPath := filepath.Join(nextDir, "zig-out", "node", "zstd-rust.wasm")
	outPath := filepath.Join(outDir, "zstd.wasm")
	return stageZigArtifact(srcPath, outPath, 0o644)
}

func rustcCodegenSrkLibName() string {
	switch runtime.GOOS {
	case "windows":
		return "rustc_codegen_srk.dll"
	case "darwin":
		return "librustc_codegen_srk.dylib"
	default:
		return "librustc_codegen_srk.so"
	}
}

func ensureRustcCodegenSrk(repoRoot, nextDir string, verbose bool) error {
	cgDir := filepath.Join(repoRoot, "rustc_codegen_srk")
	libPath := filepath.Join(cgDir, "target", "release", rustcCodegenSrkLibName())
	needBuild := false
	libInfo, err := os.Stat(libPath)
	if err != nil {
		needBuild = true
	} else {
		libMod := libInfo.ModTime()
		watchPaths := []string{
			filepath.Join(cgDir, "Cargo.toml"),
			filepath.Join(cgDir, "build.rs"),
			filepath.Join(nextDir, "hourglass", "jit", "compile.zig"),
			filepath.Join(nextDir, "hourglass", "jit", "regalloc.zig"),
			filepath.Join(nextDir, "hourglass", "backend", "aarch64.zig"),
			filepath.Join(nextDir, "hourglass", "backend", "x86_64.zig"),
			filepath.Join(nextDir, "hourglass", "backend", "srk_aot.zig"),
		}
		if entries, rerr := os.ReadDir(filepath.Join(cgDir, "src")); rerr == nil {
			for _, e := range entries {
				if !e.IsDir() {
					watchPaths = append(watchPaths, filepath.Join(cgDir, "src", e.Name()))
				}
			}
		}
		for _, wp := range watchPaths {
			if wi, serr := os.Stat(wp); serr == nil && wi.ModTime().After(libMod) {
				needBuild = true
				break
			}
		}
	}
	if !needBuild {
		return nil
	}
	cmd := exec.Command("cargo", "build", "--release")
	cmd.Dir = cgDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			return fmt.Errorf("cargo build --release in rustc_codegen_srk: %w", err)
		}
		return nil
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("cargo build --release in rustc_codegen_srk: %w\n%s", err, string(out))
	}
	return nil
}
