package mohabbat

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

type nodeCompatManifest struct {
	UpstreamRepo string   `json:"upstreamRepo"`
	UpstreamTag  string   `json:"upstreamTag"`
	Tests        []string `json:"tests"`
}

func findRepoRootForNodeTest(t *testing.T) string {
	t.Helper()
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	for dir := wd; ; dir = filepath.Dir(dir) {
		if _, err := os.Stat(filepath.Join(dir, "Cargo.toml")); err == nil {
			if _, err2 := os.Stat(filepath.Join(dir, "mohabbat", "node", "Cargo.toml")); err2 == nil {
				return dir
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Fatalf("could not locate repository root from %s", wd)
		}
	}
}

func buildNodeWasmForTest(t *testing.T, repoRoot string) (nodeWasm string, runnerExe string) {
	t.Helper()
	nodeDir := filepath.Join(repoRoot, "mohabbat", "node")
	nodeWasm = filepath.Join(repoRoot, "mohabbat", ".build", "components", "builtin-node.wasm")
	if err := BuildProjectToWasm(repoRoot, nodeDir, nodeWasm, false); err != nil {
		t.Fatalf("BuildProjectToWasm(mohabbat/node): %v", err)
	}
	runnerExe = filepath.Join(repoRoot, "target", "mohabbat-runner.exe")
	if runtime.GOOS == "windows" {
		if _, err := os.Stat(runnerExe); err != nil {
			cmd := exec.Command("go", "run", ".", "--runner", "-o", runnerExe)
			cmd.Dir = repoRoot
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("build mohabbat-runner.exe: %v\n%s", err, string(out))
			}
		}
	}
	return nodeWasm, runnerExe
}

func runNodeWasmScript(t *testing.T, repoRoot, nodeWasm, runnerExe string, args ...string) (string, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	var cmd *exec.Cmd
	if runtime.GOOS == "windows" {
		allArgs := append([]string{nodeWasm}, args...)
		cmd = exec.CommandContext(ctx, runnerExe, allArgs...)
	} else {
		allArgs := append([]string{"run", ".", "-r", "mohabbat/node"}, args...)
		cmd = exec.CommandContext(ctx, "go", allArgs...)
	}
	cmd.Dir = repoRoot
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func ensureNodeCompatUpstream(t *testing.T, repoRoot string, m nodeCompatManifest) string {
	t.Helper()
	upstreamDir := filepath.Join(repoRoot, "target", "node-compat-upstream")
	stampPath := filepath.Join(upstreamDir, ".source-stamp")
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == m.UpstreamTag {
		if _, err := os.Stat(filepath.Join(upstreamDir, "test", "parallel")); err == nil {
			return upstreamDir
		}
	}
	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(filepath.Dir(upstreamDir), 0o755); err != nil {
		t.Fatalf("mkdir target: %v", err)
	}
	clone := exec.Command("git", "clone", "--depth", "1", "--filter=blob:none", "--sparse", "--branch", m.UpstreamTag, m.UpstreamRepo, upstreamDir)
	if out, err := clone.CombinedOutput(); err != nil {
		t.Skipf("skipping upstream node_compat tests (git clone failed): %v\n%s", err, string(out))
	}
	sparse := exec.Command("git", "-C", upstreamDir, "sparse-checkout", "set", "test/parallel", "test/common")
	if out, err := sparse.CombinedOutput(); err != nil {
		t.Fatalf("git sparse-checkout node test/parallel: %v\n%s", err, string(out))
	}
	if err := os.WriteFile(stampPath, []byte(m.UpstreamTag+"\n"), 0o644); err != nil {
		t.Fatalf("write stamp: %v", err)
	}
	return upstreamDir
}

func TestNodeMohabbatSuite(t *testing.T) {
	repoRoot := findRepoRootForNodeTest(t)
	nodeWasm, runnerExe := buildNodeWasmForTest(t, repoRoot)

	testsDir := filepath.Join(repoRoot, "mohabbat", "node", "tests")
	entries, err := os.ReadDir(testsDir)
	if err != nil {
		t.Fatalf("readdir %s: %v", testsDir, err)
	}
	for _, e := range entries {
		if e.IsDir() || (!strings.HasSuffix(e.Name(), ".js") && !strings.HasSuffix(e.Name(), ".mjs")) {
			continue
		}
		name := e.Name()
		scriptPath := filepath.Join(testsDir, name)
		t.Run(name, func(t *testing.T) {
			out, err := runNodeWasmScript(t, repoRoot, nodeWasm, runnerExe, scriptPath)
			if err != nil {
				t.Fatalf("node.wasm %s failed: %v\n%s", name, err, out)
			}
		})
	}
}

func TestNodeUpstreamCompatSuite(t *testing.T) {
	repoRoot := findRepoRootForNodeTest(t)
	manifestPath := filepath.Join(repoRoot, "mohabbat", "node", "compat", "manifest.json")
	raw, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatalf("read manifest: %v", err)
	}
	var m nodeCompatManifest
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatalf("parse manifest: %v", err)
	}
	if len(m.Tests) == 0 {
		t.Skip("no upstream compat tests enabled in manifest.json")
	}

	upstreamDir := ensureNodeCompatUpstream(t, repoRoot, m)
	nodeWasm, runnerExe := buildNodeWasmForTest(t, repoRoot)
	commonShim := filepath.Join(repoRoot, "mohabbat", "node", "compat", "common_shim.js")

	for _, rel := range m.Tests {
		testFile := filepath.Join(upstreamDir, "test", filepath.FromSlash(rel))
		t.Run(rel, func(t *testing.T) {
			if _, err := os.Stat(testFile); err != nil {
				t.Fatalf("upstream test not found: %s (%v)", testFile, err)
			}
			out, err := runNodeWasmScript(t, repoRoot, nodeWasm, runnerExe, "-r", commonShim, testFile)
			if err != nil {
				t.Fatalf("upstream %s failed: %v\n%s", rel, err, fmt.Sprintf("%s", out))
			}
		})
	}
}
