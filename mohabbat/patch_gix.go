package mohabbat

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
)

const (
	gixUpstreamRepo   = "https://github.com/GitoxideLabs/gitoxide.git"
	gixUpstreamCommit = "7e894a279fc49a6b084e521c6dc37698cc0f47fe"
	gixOverlayVersion = "7e894a27-rusticated-4"
)

var gixOverlayMu sync.Mutex

type gixPatchedCrate struct {
	name    string
	version string
}

var gixPatchedCrates = []gixPatchedCrate{
	{name: "bstr", version: "1.14.0"},
	{name: "jiff", version: "1.1.1"},
	{name: "once_cell", version: "1.21.4"},
	{name: "sha1dc", version: "0.1.5"},
	{name: "smallvec", version: "1.16.7"},
}

var gixShimCrates = []string{
	"adler32furious",
	"filetime",
	"memmap2",
	"unicode-bom",
}

// ApplyGixOverlay hydrates `mohabbat/rusticated-jit/gix` and
// `mohabbat/rusticated-jit/gix-patches` from upstream gitoxide + crates.io
// and applies the tracked async/rusticated patches from `mohabbat/gix-overlay/`.
func ApplyGixOverlay(ws string, verbose bool) error {
	gixOverlayMu.Lock()
	defer gixOverlayMu.Unlock()

	gixDst := filepath.Join(ws, "mohabbat", jitDirName, "gix")
	patchesDst := filepath.Join(ws, "mohabbat", jitDirName, "gix-patches")
	gixStamp := filepath.Join(gixDst, ".mohabbat-gix-stamp")
	patchesStamp := filepath.Join(patchesDst, ".mohabbat-gix-stamp")

	if gixStampMatches(gixStamp, filepath.Join(gixDst, "gix-odb", "src", "lib.rs")) &&
		gixStampMatches(patchesStamp, filepath.Join(patchesDst, "bstr", "src", "lib.rs")) {
		return nil
	}

	overlayDir := filepath.Join(ws, "mohabbat", "gix-overlay")
	if err := hydrateGixWorkspace(ws, overlayDir, gixDst, verbose); err != nil {
		return err
	}
	if err := hydrateGixPatches(ws, overlayDir, patchesDst, verbose); err != nil {
		return err
	}

	if err := writeFileIfChanged(gixStamp, []byte(gixOverlayVersion+"\n")); err != nil {
		return fmt.Errorf("write gix stamp: %w", err)
	}
	if err := writeFileIfChanged(patchesStamp, []byte(gixOverlayVersion+"\n")); err != nil {
		return fmt.Errorf("write gix-patches stamp: %w", err)
	}
	return nil
}

func gixStampMatches(stampPath, sentinel string) bool {
	b, err := os.ReadFile(stampPath)
	if err != nil || strings.TrimSpace(string(b)) != gixOverlayVersion {
		return false
	}
	_, err = os.Stat(sentinel)
	return err == nil
}

func ensureGixUpstream(upstreamDir string, verbose bool) error {
	stampPath := filepath.Join(upstreamDir, ".source-stamp")
	sentinel := filepath.Join(upstreamDir, "gix-odb", "src", "lib.rs")
	if b, err := os.ReadFile(stampPath); err == nil && strings.TrimSpace(string(b)) == gixUpstreamCommit {
		if _, err := os.Stat(sentinel); err == nil {
			return nil
		}
	}
	// If already cloned at the right commit without a stamp, stamp and reuse it.
	if _, err := os.Stat(filepath.Join(upstreamDir, ".git")); err == nil {
		if out, err := exec.Command("git", "-C", upstreamDir, "rev-parse", "HEAD").Output(); err == nil {
			if strings.TrimSpace(string(out)) == gixUpstreamCommit {
				return writeFileIfChanged(stampPath, []byte(gixUpstreamCommit+"\n"))
			}
		}
	}

	_ = os.RemoveAll(upstreamDir)
	if err := os.MkdirAll(upstreamDir, 0o755); err != nil {
		return err
	}
	vlogf(verbose, "🍆  Fetching upstream gitoxide (%s) from %s...\n", gixUpstreamCommit[:12], gixUpstreamRepo)
	steps := [][]string{
		{"init"},
		{"remote", "add", "origin", gixUpstreamRepo},
		{"fetch", "--depth", "1", "origin", gixUpstreamCommit},
		{"checkout", "--force", "FETCH_HEAD"},
	}
	for _, args := range steps {
		cmd := exec.Command("git", append([]string{"-C", upstreamDir}, args...)...)
		if out, err := cmd.CombinedOutput(); err != nil {
			return fmt.Errorf("git %s for gix upstream: %w\n%s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
		}
	}
	return writeFileIfChanged(stampPath, []byte(gixUpstreamCommit+"\n"))
}

func hydrateGixWorkspace(ws, overlayDir, dstDir string, verbose bool) error {
	upstreamDir := filepath.Join(ws, "target", "gix-upstream")
	if err := ensureGixUpstream(upstreamDir, verbose); err != nil {
		return err
	}

	if err := os.RemoveAll(dstDir); err != nil {
		return fmt.Errorf("clean %s: %w", dstDir, err)
	}
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return err
	}

	// Copy root Cargo.toml so `lints.workspace = true` in gix-* crates resolves.
	rootToml, err := os.ReadFile(filepath.Join(upstreamDir, "Cargo.toml"))
	if err != nil {
		return fmt.Errorf("read upstream gix Cargo.toml: %w", err)
	}
	if err := writeFileIfChanged(filepath.Join(dstDir, "Cargo.toml"), rootToml); err != nil {
		return err
	}

	entries, err := os.ReadDir(upstreamDir)
	if err != nil {
		return fmt.Errorf("read upstream gix dir: %w", err)
	}
	stagedCount := 0
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name != "gix" && !strings.HasPrefix(name, "gix-") {
			continue
		}
		srcCrate := filepath.Join(upstreamDir, name)
		dstCrate := filepath.Join(dstDir, name)
		if err := copyCrateTree(srcCrate, dstCrate, map[string]bool{
			".git":     true,
			"target":   true,
			"tests":    true,
			"benches":  true,
			"examples": true,
		}); err != nil {
			return fmt.Errorf("stage %s: %w", name, err)
		}
		stagedCount++
	}

	patchGzPath := filepath.Join(overlayDir, "gix.patch.gz")
	patchBytes, err := readGzipFile(patchGzPath)
	if err != nil {
		return fmt.Errorf("read %s: %w", patchGzPath, err)
	}
	if err := applyGitPatch(dstDir, patchBytes); err != nil {
		return fmt.Errorf("apply gix.patch.gz: %w", err)
	}
	vlogf(verbose, "🍆  gix overlay: hydrated %d crates into %s\n", stagedCount, dstDir)
	return nil
}

func hydrateGixPatches(ws, overlayDir, dstDir string, verbose bool) error {
	if err := os.RemoveAll(dstDir); err != nil {
		return fmt.Errorf("clean %s: %w", dstDir, err)
	}
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return err
	}

	for _, c := range gixPatchedCrates {
		crateDst := filepath.Join(dstDir, c.name)
		if err := extractOrCopyCrate(ws, c.name, c.version, crateDst, verbose); err != nil {
			return fmt.Errorf("hydrate patched crate %s-%s: %w", c.name, c.version, err)
		}
		patchPath := filepath.Join(overlayDir, "crate-patches", fmt.Sprintf("%s-%s.patch", c.name, c.version))
		patchBytes, err := os.ReadFile(patchPath)
		if err != nil {
			return fmt.Errorf("read crate patch %s: %w", patchPath, err)
		}
		if len(bytes.TrimSpace(patchBytes)) > 0 {
			if err := applyGitPatch(crateDst, patchBytes); err != nil {
				return fmt.Errorf("apply patch for %s-%s: %w", c.name, c.version, err)
			}
		}
	}

	for _, shim := range gixShimCrates {
		srcShim := filepath.Join(overlayDir, "shims", shim)
		dstShim := filepath.Join(dstDir, shim)
		if err := copyCrateTree(srcShim, dstShim, map[string]bool{".git": true, "target": true}); err != nil {
			return fmt.Errorf("copy shim crate %s: %w", shim, err)
		}
	}
	vlogf(verbose, "🍆  gix-patches overlay: hydrated %d patched + %d shim crates into %s\n",
		len(gixPatchedCrates), len(gixShimCrates), dstDir)
	return nil
}

func extractOrCopyCrate(ws, name, version, dstDir string, verbose bool) error {
	dirName := name + "-" + version
	if cached := findCargoCachedCrate(dirName); cached != "" {
		return copyCrateTree(cached, dstDir, map[string]bool{".git": true, "target": true})
	}

	// Fallback: download from crates.io and cache in target/gix-crate-cache/.
	cacheDir := filepath.Join(ws, "target", "gix-crate-cache")
	if err := os.MkdirAll(cacheDir, 0o755); err != nil {
		return err
	}
	tarPath := filepath.Join(cacheDir, dirName+".crate")
	if _, err := os.Stat(tarPath); err != nil {
		url := fmt.Sprintf("https://static.crates.io/crates/%s/%s.crate", name, dirName)
		vlogf(verbose, "🍆  Downloading %s...\n", url)
		resp, err := http.Get(url)
		if err != nil {
			return fmt.Errorf("download %s: %w", url, err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("download %s: HTTP %d", url, resp.StatusCode)
		}
		data, err := io.ReadAll(resp.Body)
		if err != nil {
			return fmt.Errorf("read %s: %w", url, err)
		}
		if err := os.WriteFile(tarPath, data, 0o644); err != nil {
			return err
		}
	}
	return extractCrateTarGz(tarPath, dirName+"/", dstDir)
}

func findCargoCachedCrate(dirName string) string {
	cargoHome := os.Getenv("CARGO_HOME")
	if cargoHome == "" {
		if home, err := os.UserHomeDir(); err == nil {
			cargoHome = filepath.Join(home, ".cargo")
		}
	}
	if cargoHome == "" {
		return ""
	}
	entries, err := os.ReadDir(filepath.Join(cargoHome, "registry", "src"))
	if err != nil {
		return ""
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		cand := filepath.Join(cargoHome, "registry", "src", e.Name(), dirName)
		if _, err := os.Stat(filepath.Join(cand, "Cargo.toml")); err == nil {
			return cand
		}
	}
	return ""
}

func extractCrateTarGz(tarPath, stripPrefix, dstDir string) error {
	f, err := os.Open(tarPath)
	if err != nil {
		return err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gz.Close()

	tr := tar.NewReader(gz)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		rel := strings.TrimPrefix(filepath.ToSlash(hdr.Name), stripPrefix)
		if rel == "" || strings.HasPrefix(rel, "..") {
			continue
		}
		target := filepath.Join(dstDir, filepath.FromSlash(rel))
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			data, err := io.ReadAll(tr)
			if err != nil {
				return err
			}
			if err := os.WriteFile(target, data, 0o644); err != nil {
				return err
			}
		}
	}
	return nil
}

func copyCrateTree(srcDir, dstDir string, skipDirs map[string]bool) error {
	return filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return os.MkdirAll(dstDir, 0o755)
		}
		if d.IsDir() {
			if skipDirs[d.Name()] {
				return filepath.SkipDir
			}
			return os.MkdirAll(filepath.Join(dstDir, rel), 0o755)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(dstDir, rel), data, 0o644)
	})
}

func readGzipFile(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return nil, err
	}
	defer gz.Close()
	return io.ReadAll(gz)
}

func applyGitPatch(dir string, patchBytes []byte) error {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		absDir = dir
	}
	cmd := exec.Command("git", "apply", "--whitespace=nowarn", "--ignore-whitespace", "-")
	cmd.Dir = absDir
	cmd.Env = upsertEnv(os.Environ(), "GIT_CEILING_DIRECTORIES", filepath.Dir(absDir))
	cmd.Stdin = bytes.NewReader(patchBytes)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git apply in %s: %w\n%s", dir, err, strings.TrimSpace(string(out)))
	}
	return nil
}
