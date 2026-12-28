package mount

import (
	"archive/tar"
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
	"strings"
)

type ResolvedDownload struct {
	URL      string
	SHA256   string
	Filename string
	Strip    int
}

func CacheBaseDir() string {
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".cache", "mohabbat", "mounts")
	}
	return filepath.Join(os.TempDir(), "mohabbat-mounts")
}

func sha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func urlBasename(u string) string {
	s := u
	if q := strings.IndexByte(s, '?'); q >= 0 {
		s = s[:q]
	}
	if idx := strings.LastIndexByte(s, '/'); idx >= 0 {
		return s[idx+1:]
	}
	return s
}

func ParseZigIndexJSON(data []byte) (ResolvedDownload, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return ResolvedDownload{}, fmt.Errorf("parse zig index json: %w", err)
	}
	for ver, entryRaw := range raw {
		if ver == "master" {
			continue
		}
		var entry map[string]struct {
			Tarball string `json:"tarball"`
			Shasum  string `json:"shasum"`
		}
		if err := json.Unmarshal(entryRaw, &entry); err != nil {
			continue
		}
		if arch, ok := entry["aarch64-linux"]; ok && arch.Tarball != "" {
			return ResolvedDownload{
				URL:      arch.Tarball,
				SHA256:   strings.ToLower(arch.Shasum),
				Filename: urlBasename(arch.Tarball),
				Strip:    1,
			}, nil
		}
	}
	return ResolvedDownload{}, fmt.Errorf("no stable aarch64-linux Zig release found")
}

func ParseGoDLJSON(data []byte) (ResolvedDownload, error) {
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
	if err := json.Unmarshal(data, &releases); err != nil {
		return ResolvedDownload{}, fmt.Errorf("parse go dl json: %w", err)
	}
	for _, rel := range releases {
		if !rel.Stable {
			continue
		}
		for _, f := range rel.Files {
			if f.OS == "linux" && f.Arch == "arm64" && f.Kind == "archive" && strings.HasSuffix(f.Filename, ".tar.gz") {
				return ResolvedDownload{
					URL:      "https://go.dev/dl/" + f.Filename,
					SHA256:   strings.ToLower(f.SHA256),
					Filename: f.Filename,
					Strip:    1,
				}, nil
			}
		}
	}
	return ResolvedDownload{}, fmt.Errorf("no stable linux/arm64 Go archive found")
}

func ParseRustChannelTOML(data []byte) ([]ResolvedDownload, error) {
	wantSections := map[string]bool{
		"[pkg.rustc.target.aarch64-unknown-linux-musl]":    true,
		"[pkg.rust-std.target.aarch64-unknown-linux-musl]": true,
		"[pkg.cargo.target.aarch64-unknown-linux-musl]":    true,
	}
	var out []ResolvedDownload
	section := ""
	var curURL, curHash string
	flush := func() {
		if wantSections[section] && curURL != "" {
			out = append(out, ResolvedDownload{
				URL:      curURL,
				SHA256:   strings.ToLower(curHash),
				Filename: urlBasename(curURL),
				Strip:    2,
			})
		}
		curURL = ""
		curHash = ""
	}
	for _, rawLine := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			flush()
			section = line
			continue
		}
		if !wantSections[section] {
			continue
		}
		if strings.HasPrefix(line, "xz_url") {
			if _, v, ok := strings.Cut(line, "="); ok {
				curURL = strings.Trim(strings.TrimSpace(v), `"`)
			}
		} else if strings.HasPrefix(line, "xz_hash") {
			if _, v, ok := strings.Cut(line, "="); ok {
				curHash = strings.Trim(strings.TrimSpace(v), `"`)
			}
		}
	}
	flush()
	if len(out) == 0 {
		return nil, fmt.Errorf("no aarch64-unknown-linux-musl Rust components found")
	}
	return out, nil
}

type apkPkg struct {
	name     string
	version  string
	depends  []string
	provides []string
}

func ParseAlpineAPKIndex(apkIndexGz []byte, repoBaseURL string, rootPkgs []string) ([]ResolvedDownload, error) {
	gr, err := gzip.NewReader(bytes.NewReader(apkIndexGz))
	if err != nil {
		return nil, fmt.Errorf("open APKINDEX gzip: %w", err)
	}
	defer gr.Close()
	gr.Multistream(true)

	tr := tar.NewReader(gr)
	var idxBytes []byte
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("read APKINDEX tar: %w", err)
		}
		if hdr.Name == "APKINDEX" {
			idxBytes, err = io.ReadAll(tr)
			if err != nil {
				return nil, err
			}
			break
		}
	}
	if len(idxBytes) == 0 {
		return nil, fmt.Errorf("APKINDEX entry not found")
	}

	byName := make(map[string]*apkPkg)
	byProvide := make(map[string]*apkPkg)
	for _, block := range strings.Split(string(idxBytes), "\n\n") {
		if strings.TrimSpace(block) == "" {
			continue
		}
		pkg := &apkPkg{}
		for _, line := range strings.Split(block, "\n") {
			if len(line) < 2 || line[1] != ':' {
				continue
			}
			val := line[2:]
			switch line[0] {
			case 'P':
				pkg.name = val
			case 'V':
				pkg.version = val
			case 'D':
				pkg.depends = strings.Fields(val)
			case 'p':
				pkg.provides = strings.Fields(val)
			}
		}
		if pkg.name == "" || pkg.version == "" {
			continue
		}
		byName[pkg.name] = pkg
		for _, prov := range pkg.provides {
			if eq := strings.IndexByte(prov, '='); eq >= 0 {
				prov = prov[:eq]
			}
			if _, exists := byProvide[prov]; !exists {
				byProvide[prov] = pkg
			}
		}
	}

	visited := make(map[string]bool)
	queue := append([]string(nil), rootPkgs...)
	var out []ResolvedDownload
	repoBaseURL = strings.TrimRight(repoBaseURL, "/")
	for len(queue) > 0 {
		dep := queue[0]
		queue = queue[1:]
		if strings.HasPrefix(dep, "!") {
			continue
		}
		for _, op := range []string{"<=", ">=", "<", ">", "=", "~"} {
			if idx := strings.Index(dep, op); idx >= 0 {
				dep = dep[:idx]
				break
			}
		}
		if dep == "" || visited[dep] {
			continue
		}
		pkg := byName[dep]
		if pkg == nil {
			pkg = byProvide[dep]
		}
		if pkg == nil || visited[pkg.name] {
			continue
		}
		visited[dep] = true
		visited[pkg.name] = true
		fname := fmt.Sprintf("%s-%s.apk", pkg.name, pkg.version)
		out = append(out, ResolvedDownload{
			URL:      repoBaseURL + "/" + fname,
			Filename: fname,
			Strip:    0,
		})
		for _, sub := range pkg.depends {
			queue = append(queue, sub)
		}
	}
	return out, nil
}

// DownloadCached returns the bytes of dl, using cacheDir for persistence.
// New downloads write atomically via .tmp rename and verify SHA-256 when provided.
func DownloadCached(client *http.Client, cacheDir string, dl ResolvedDownload) ([]byte, error) {
	if client == nil {
		client = http.DefaultClient
	}
	cachePath := filepath.Join(cacheDir, dl.Filename)
	if data, err := os.ReadFile(cachePath); err == nil {
		if dl.SHA256 == "" || sha256Hex(data) == dl.SHA256 {
			return data, nil
		}
	}
	resp, err := client.Get(dl.URL)
	if err != nil {
		return nil, fmt.Errorf("download %s: %w", dl.URL, err)
	}
	data, readErr := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if readErr != nil {
		return nil, fmt.Errorf("read %s: %w", dl.URL, readErr)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download %s: HTTP %d", dl.URL, resp.StatusCode)
	}
	if dl.SHA256 != "" {
		if got := sha256Hex(data); got != dl.SHA256 {
			return nil, fmt.Errorf("sha256 mismatch for %s: got %s, want %s", dl.Filename, got, dl.SHA256)
		}
	}
	if err := os.MkdirAll(cacheDir, 0o755); err == nil {
		tmp := cachePath + ".tmp"
		if err := os.WriteFile(tmp, data, 0o644); err == nil {
			_ = os.Rename(tmp, cachePath)
			if dl.SHA256 != "" {
				_ = os.WriteFile(cachePath+".sha256", []byte(dl.SHA256), 0o644)
			}
		}
	}
	return data, nil
}

// LoadCachedToolchainArchives loads already-cached archives for a toolchain preset
// from cacheBase/<name> without requiring network access.
func LoadCachedToolchainArchives(cacheBase, name string, strip int, fs *MemFS) (int, error) {
	dir := filepath.Join(cacheBase, name)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0, err
	}
	count := 0
	for _, e := range entries {
		if e.IsDir() || strings.HasSuffix(e.Name(), ".sha256") || strings.HasSuffix(e.Name(), ".tmp") {
			continue
		}
		if err := UnpackArchiveFileIntoMount(fs, filepath.Join(dir, e.Name()), strip); err != nil {
			return count, fmt.Errorf("unpack cached %s: %w", e.Name(), err)
		}
		count++
	}
	return count, nil
}

// LoadToolchainDynamic resolves a toolchain preset, preferring local cache
// and downloading dynamically on the fly into cacheBase/<name> on miss.
func LoadToolchainDynamic(client *http.Client, cacheBase string, kind SourceKind, fs *MemFS) error {
	if client == nil {
		client = http.DefaultClient
	}
	var name string
	var strip int
	switch kind {
	case SourceToolchainC:
		name, strip = "c", 0
	case SourceToolchainZig:
		name, strip = "zig", 1
	case SourceToolchainGo:
		name, strip = "go", 1
	case SourceToolchainRust:
		name, strip = "rust", 2
	case SourceToolchainPython:
		name, strip = "python", 0
	default:
		return fmt.Errorf("not a toolchain kind: %v", kind)
	}

	if n, err := LoadCachedToolchainArchives(cacheBase, name, strip, fs); err == nil && n > 0 {
		return nil
	}

	cacheDir := filepath.Join(cacheBase, name)
	fetch := func(u string) ([]byte, error) {
		resp, err := client.Get(u)
		if err != nil {
			return nil, err
		}
		b, err := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if err != nil {
			return nil, err
		}
		if resp.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("GET %s: HTTP %d", u, resp.StatusCode)
		}
		return b, nil
	}

	var dls []ResolvedDownload
	switch kind {
	case SourceToolchainZig:
		raw, err := fetch("https://ziglang.org/download/index.json")
		if err != nil {
			return err
		}
		dl, err := ParseZigIndexJSON(raw)
		if err != nil {
			return err
		}
		dls = []ResolvedDownload{dl}
	case SourceToolchainGo:
		raw, err := fetch("https://go.dev/dl/?mode=json")
		if err != nil {
			return err
		}
		dl, err := ParseGoDLJSON(raw)
		if err != nil {
			return err
		}
		dls = []ResolvedDownload{dl}
	case SourceToolchainRust:
		raw, err := fetch("https://static.rust-lang.org/dist/channel-rust-stable.toml")
		if err != nil {
			return err
		}
		var err2 error
		dls, err2 = ParseRustChannelTOML(raw)
		if err2 != nil {
			return err2
		}
	case SourceToolchainC, SourceToolchainPython:
		const mainRepo = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64"
		raw, err := fetch(mainRepo + "/APKINDEX.tar.gz")
		if err != nil {
			return err
		}
		var roots []string
		switch kind {
		case SourceToolchainC:
			roots = []string{"musl", "musl-dev", "libgcc", "binutils", "gcc", "ca-certificates-bundle"}
		case SourceToolchainPython:
			roots = []string{"python3"}
		}
		dls, err = ParseAlpineAPKIndex(raw, mainRepo, roots)
		if err != nil {
			return err
		}
	}

	for _, dl := range dls {
		data, err := DownloadCached(client, cacheDir, dl)
		if err != nil {
			return err
		}
		if err := UnpackArchiveIntoMount(fs, data, dl.Strip); err != nil {
			return fmt.Errorf("unpack %s: %w", dl.Filename, err)
		}
	}
	return nil
}

func ToolchainCacheName(kind SourceKind) string {
	switch kind {
	case SourceToolchainC:
		return "c"
	case SourceToolchainZig:
		return "zig"
	case SourceToolchainGo:
		return "go"
	case SourceToolchainRust:
		return "rust"
	case SourceToolchainPython:
		return "python"
	default:
		return ""
	}
}

type shallowManifest struct {
	Entries []struct {
		P string `json:"p"`
		K int    `json:"k"`
		M uint32 `json:"m"`
		S int64  `json:"s"`
		T int64  `json:"t"`
		L string `json:"l"`
	} `json:"entries"`
}

// LoadShallowManifest populates fs with cached shallow placeholder entries from
// <cacheBase>/<name>.shallow.json so Stat/which/ls work immediately without
// unpacking full archives up front.
func LoadShallowManifest(cacheBase, name, mountPath string, fs *MemFS) bool {
	if cacheBase == "" || name == "" {
		return false
	}
	data, err := os.ReadFile(filepath.Join(cacheBase, name+".shallow.json"))
	if err != nil {
		return false
	}
	var mf shallowManifest
	if err := json.Unmarshal(data, &mf); err != nil || len(mf.Entries) == 0 {
		return false
	}
	prefix := strings.TrimRight(strings.ReplaceAll(mountPath, "\\", "/"), "/")
	loaded := 0
	for _, e := range mf.Entries {
		p := strings.ReplaceAll(e.P, "\\", "/")
		var rel string
		if prefix == "" {
			rel = strings.TrimPrefix(p, "/")
		} else if p == prefix {
			rel = ""
		} else if strings.HasPrefix(p, prefix+"/") {
			rel = p[len(prefix)+1:]
		} else {
			continue
		}
		var kind NodeKind
		switch e.K {
		case 2:
			kind = NodeDir
		case 3:
			kind = NodeSymlink
		default:
			kind = NodeFile
		}
		fs.InsertShallowNode(rel, kind, e.M, e.S, e.T*1_000_000_000, e.L)
		loaded++
	}
	return loaded > 0
}
