package main

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type resolvedDownload struct {
	url             string
	expectedSHA256  string
	stripComponents int
}

var mountHTTPClient = &http.Client{Timeout: 10 * time.Minute}

func httpGetBytes(u string) ([]byte, error) {
	resp, err := mountHTTPClient.Get(u)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, u)
	}
	return io.ReadAll(resp.Body)
}

func resolveZigDownload() ([]resolvedDownload, error) {
	raw, err := httpGetBytes("https://ziglang.org/download/index.json")
	if err != nil {
		return nil, err
	}
	var idx map[string]map[string]json.RawMessage
	if err := json.Unmarshal(raw, &idx); err != nil {
		return nil, err
	}
	bestVer := [3]int{-1, -1, -1}
	var bestURL, bestSHA string
	for ver, rel := range idx {
		if ver == "master" {
			continue
		}
		parts := strings.Split(ver, ".")
		if len(parts) != 3 {
			continue
		}
		maj, e1 := strconv.Atoi(parts[0])
		min, e2 := strconv.Atoi(parts[1])
		pat, e3 := strconv.Atoi(parts[2])
		if e1 != nil || e2 != nil || e3 != nil {
			continue
		}
		tgtRaw, ok := rel["aarch64-linux"]
		if !ok {
			continue
		}
		var tgt struct {
			Tarball string `json:"tarball"`
			Shasum  string `json:"shasum"`
		}
		if err := json.Unmarshal(tgtRaw, &tgt); err != nil || tgt.Tarball == "" {
			continue
		}
		cur := [3]int{maj, min, pat}
		if cur[0] > bestVer[0] ||
			(cur[0] == bestVer[0] && cur[1] > bestVer[1]) ||
			(cur[0] == bestVer[0] && cur[1] == bestVer[1] && cur[2] > bestVer[2]) {
			bestVer = cur
			bestURL = tgt.Tarball
			bestSHA = tgt.Shasum
		}
	}
	if bestURL == "" {
		return nil, fmt.Errorf("no aarch64-linux Zig tarball found")
	}
	return []resolvedDownload{{url: bestURL, expectedSHA256: bestSHA, stripComponents: 1}}, nil
}

func resolveGoDownload() ([]resolvedDownload, error) {
	raw, err := httpGetBytes("https://go.dev/dl/?mode=json")
	if err != nil {
		return nil, err
	}
	var releases []struct {
		Stable bool `json:"stable"`
		Files  []struct {
			Filename string `json:"filename"`
			OS       string `json:"os"`
			Arch     string `json:"arch"`
			Kind     string `json:"kind"`
			SHA256   string `json:"sha256"`
		} `json:"files"`
	}
	if err := json.Unmarshal(raw, &releases); err != nil {
		return nil, err
	}
	for _, rel := range releases {
		if !rel.Stable {
			continue
		}
		for _, f := range rel.Files {
			if f.OS == "linux" && f.Arch == "arm64" && f.Kind == "archive" && strings.HasSuffix(f.Filename, ".tar.gz") {
				return []resolvedDownload{{
					url:             "https://go.dev/dl/" + f.Filename,
					expectedSHA256:  f.SHA256,
					stripComponents: 1,
				}}, nil
			}
		}
	}
	return nil, fmt.Errorf("no stable linux-arm64 Go archive found")
}

func resolveRustDownloads() ([]resolvedDownload, error) {
	raw, err := httpGetBytes("https://static.rust-lang.org/dist/channel-rust-stable.toml")
	if err != nil {
		return nil, err
	}
	sections := []string{
		"[pkg.rustc.target.aarch64-unknown-linux-musl]",
		"[pkg.rust-std.target.aarch64-unknown-linux-musl]",
		"[pkg.cargo.target.aarch64-unknown-linux-musl]",
	}
	urls := make(map[string]string)
	hashes := make(map[string]string)
	var curSec string
	sc := bufio.NewScanner(bytes.NewReader(raw))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curSec = line
			continue
		}
		if strings.HasPrefix(line, "xz_url") {
			if _, v, ok := strings.Cut(line, "="); ok {
				urls[curSec] = strings.Trim(strings.TrimSpace(v), `"`)
			}
		} else if strings.HasPrefix(line, "xz_hash") {
			if _, v, ok := strings.Cut(line, "="); ok {
				hashes[curSec] = strings.Trim(strings.TrimSpace(v), `"`)
			}
		}
	}
	out := make([]resolvedDownload, 0, len(sections))
	for _, sec := range sections {
		u := urls[sec]
		if u == "" {
			return nil, fmt.Errorf("missing xz_url for %s", sec)
		}
		out = append(out, resolvedDownload{url: u, expectedSHA256: hashes[sec], stripComponents: 2})
	}
	return out, nil
}

func resolveAlpineMuslDownloads() ([]resolvedDownload, error) {
	repos := []string{
		"https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/",
		"https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/",
	}
	type apkPkg struct {
		name     string
		version  string
		repoBase string
		deps     []string
		provides []string
	}
	pkgs := make(map[string]apkPkg)
	provides := make(map[string]string)

	for _, base := range repos {
		raw, err := httpGetBytes(base + "APKINDEX.tar.gz")
		if err != nil {
			return nil, err
		}
		gr, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			return nil, err
		}
		var indexData []byte
		tr := tar.NewReader(gr)
		for {
			th, err := tr.Next()
			if err == io.EOF {
				break
			}
			if err != nil {
				_ = gr.Close()
				return nil, err
			}
			if th.Name == "APKINDEX" {
				indexData, err = io.ReadAll(tr)
				if err != nil {
					_ = gr.Close()
					return nil, err
				}
				break
			}
		}
		_ = gr.Close()

		var cur apkPkg
		flush := func() {
			if cur.name != "" && cur.version != "" {
				if _, exists := pkgs[cur.name]; !exists {
					cur.repoBase = base
					pkgs[cur.name] = cur
					provides[cur.name] = cur.name
					for _, pr := range cur.provides {
						prName, _, _ := strings.Cut(pr, "=")
						if prName != "" {
							if _, ok := provides[prName]; !ok {
								provides[prName] = cur.name
							}
						}
					}
				}
			}
			cur = apkPkg{}
		}
		sc := bufio.NewScanner(bytes.NewReader(indexData))
		sc.Buffer(make([]byte, 64*1024), 1024*1024)
		for sc.Scan() {
			line := sc.Text()
			if line == "" {
				flush()
				continue
			}
			switch {
			case strings.HasPrefix(line, "P:"):
				cur.name = line[2:]
			case strings.HasPrefix(line, "V:"):
				cur.version = line[2:]
			case strings.HasPrefix(line, "D:"):
				cur.deps = strings.Fields(line[2:])
			case strings.HasPrefix(line, "p:"):
				cur.provides = strings.Fields(line[2:])
			}
		}
		flush()
	}

	roots := []string{"musl", "musl-dev", "libgcc", "binutils", "gcc", "ca-certificates-bundle"}
	resolved := make(map[string]bool)
	stack := append([]string(nil), roots...)
	var out []resolvedDownload
	for len(stack) > 0 {
		n := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		if resolved[n] {
			continue
		}
		pkg, ok := pkgs[n]
		if !ok {
			continue
		}
		resolved[n] = true
		out = append(out, resolvedDownload{
			url:             fmt.Sprintf("%s%s-%s.apk", pkg.repoBase, pkg.name, pkg.version),
			stripComponents: 0,
		})
		for _, dep := range pkg.deps {
			if strings.HasPrefix(dep, "!") {
				continue
			}
			dname := dep
			if idx := strings.IndexAny(dname, "=<>~"); idx >= 0 {
				dname = dname[:idx]
			}
			if target, ok := provides[dname]; ok && !resolved[target] {
				stack = append(stack, target)
			}
		}
	}
	return out, nil
}

func mountCacheBaseDir() string {
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".cache", "mohabbat", "mounts")
	}
	if base, err := os.UserCacheDir(); err == nil && base != "" {
		return filepath.Join(base, "mohabbat", "mounts")
	}
	return filepath.Join(os.TempDir(), "mohabbat-mounts")
}

func sha256HexString(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func fetchCachedArchive(tcName string, dl resolvedDownload) ([]byte, error) {
	cacheDir := filepath.Join(mountCacheBaseDir(), tcName)
	fname := filepath.Base(dl.url)
	if q := strings.IndexByte(fname, '?'); q >= 0 {
		fname = fname[:q]
	}
	if fname == "" || fname == "." || fname == "/" {
		fname = "archive.bin"
	}
	cacheFile := filepath.Join(cacheDir, fname)
	shaFile := cacheFile + ".sha256"

	if rawSHA, err := os.ReadFile(shaFile); err == nil {
		savedSHA := strings.TrimSpace(string(rawSHA))
		if len(savedSHA) == 64 && (dl.expectedSHA256 == "" || strings.EqualFold(savedSHA, dl.expectedSHA256)) {
			if cachedBytes, err := os.ReadFile(cacheFile); err == nil {
				if strings.EqualFold(sha256HexString(cachedBytes), savedSHA) {
					return cachedBytes, nil
				}
			}
		}
	}

	data, err := httpGetBytes(dl.url)
	if err != nil {
		return nil, err
	}
	actualSHA := sha256HexString(data)
	if dl.expectedSHA256 != "" && !strings.EqualFold(actualSHA, dl.expectedSHA256) {
		return nil, fmt.Errorf("SHA-256 mismatch for %s: got %s want %s", dl.url, actualSHA, dl.expectedSHA256)
	}

	if err := os.MkdirAll(cacheDir, 0o755); err == nil {
		tmpFile := cacheFile + ".tmp"
		if err := os.WriteFile(tmpFile, data, 0o644); err == nil {
			if err := os.Rename(tmpFile, cacheFile); err == nil {
				_ = os.WriteFile(shaFile, []byte(actualSHA), 0o644)
			} else {
				_ = os.Remove(tmpFile)
			}
		}
	}
	return data, nil
}

func loadMounts(rawSpecs []string) (*MountTable, error) {
	if len(rawSpecs) == 0 {
		return nil, nil
	}
	specs := make([]MountSpec, 0, len(rawSpecs)+1)
	hasRust := false
	hasCRoot := false
	for _, raw := range rawSpecs {
		sp, err := parseMountParam(raw)
		if err != nil {
			return nil, err
		}
		if sp.Kind == mountSourceToolchainRust {
			hasRust = true
		}
		if sp.Kind == mountSourceToolchainC && sp.MountPath == "/" {
			hasCRoot = true
		}
		specs = append(specs, sp)
	}
	if hasRust && !hasCRoot {
		specs = append([]MountSpec{{MountPath: "/", Source: "c", Kind: mountSourceToolchainC}}, specs...)
	}

	table := &MountTable{specs: specs}
	for _, sp := range specs {
		m, err := table.AddMount(sp.MountPath)
		if err != nil {
			return nil, err
		}
		switch sp.Kind {
		case mountSourceLocalFile:
			data, err := os.ReadFile(sp.Source)
			if err != nil {
				return nil, fmt.Errorf("mount %s: %w", sp.Source, err)
			}
			if err := unpackArchiveIntoMount(m, data, 0); err != nil {
				return nil, fmt.Errorf("mount %s: %w", sp.Source, err)
			}
		case mountSourceURL:
			isGit, err := tryMountGitHTTP(mountHTTPClient, sp.Source, m)
			if err != nil {
				return nil, fmt.Errorf("mount git %s: %w", sp.Source, err)
			}
			if !isGit {
				data, err := httpGetBytes(sp.Source)
				if err != nil {
					return nil, fmt.Errorf("mount url %s: %w", sp.Source, err)
				}
				if err := unpackArchiveIntoMount(m, data, 0); err != nil {
					return nil, fmt.Errorf("mount url %s: %w", sp.Source, err)
				}
			}
		case mountSourceToolchainZig:
			dls, err := resolveZigDownload()
			if err != nil {
				return nil, err
			}
			for _, dl := range dls {
				data, err := fetchCachedArchive("zig", dl)
				if err != nil {
					return nil, err
				}
				if err := unpackArchiveIntoMount(m, data, dl.stripComponents); err != nil {
					return nil, err
				}
			}
		case mountSourceToolchainGo:
			dls, err := resolveGoDownload()
			if err != nil {
				return nil, err
			}
			for _, dl := range dls {
				data, err := fetchCachedArchive("go", dl)
				if err != nil {
					return nil, err
				}
				if err := unpackArchiveIntoMount(m, data, dl.stripComponents); err != nil {
					return nil, err
				}
			}
		case mountSourceToolchainRust:
			dls, err := resolveRustDownloads()
			if err != nil {
				return nil, err
			}
			for _, dl := range dls {
				data, err := fetchCachedArchive("rust", dl)
				if err != nil {
					return nil, err
				}
				if err := unpackArchiveIntoMount(m, data, dl.stripComponents); err != nil {
					return nil, err
				}
			}
		case mountSourceToolchainC:
			dls, err := resolveAlpineMuslDownloads()
			if err != nil {
				return nil, err
			}
			for _, dl := range dls {
				data, err := fetchCachedArchive("c", dl)
				if err != nil {
					return nil, err
				}
				if err := unpackArchiveIntoMount(m, data, dl.stripComponents); err != nil {
					return nil, err
				}
			}
		}
	}
	return table, nil
}
