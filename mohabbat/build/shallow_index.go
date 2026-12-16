package build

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
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ulikunitz/xz"
)

const shallowIndexSchemaVersion = 2

type ShallowEntry struct {
	Path  string `json:"p"`
	Kind  uint8  `json:"k"` // 1=file, 2=dir, 3=symlink
	Mode  uint32 `json:"m"`
	Size  uint64 `json:"s,omitempty"`
	Mtime int64  `json:"t,omitempty"`
	Link  string `json:"l,omitempty"`
}

type ShallowMountSpec struct {
	Version   int            `json:"v,omitempty"`
	Toolchain string         `json:"toolchain"`
	MountPath string         `json:"mountPath"`
	Entries   []ShallowEntry `json:"entries"`
}

type shallowToolchainDef struct {
	canonical       string
	mountPath       string
	pathDirs        []string
	stripComponents int
}

func getShallowToolchainDef(raw string) (shallowToolchainDef, bool) {
	switch raw {
	case "c", "crt-musl":
		return shallowToolchainDef{canonical: "c", mountPath: "/", pathDirs: []string{"/usr/bin"}, stripComponents: 0}, true
	case "zig":
		return shallowToolchainDef{canonical: "zig", mountPath: "/opt/zig", pathDirs: []string{"/opt/zig"}, stripComponents: 1}, true
	case "go", "golang":
		return shallowToolchainDef{canonical: "go", mountPath: "/opt/go", pathDirs: []string{"/opt/go/bin"}, stripComponents: 1}, true
	case "rust":
		return shallowToolchainDef{canonical: "rust", mountPath: "/opt/rust", pathDirs: []string{"/opt/rust/bin"}, stripComponents: 2}, true
	case "python":
		return shallowToolchainDef{canonical: "python", mountPath: "/", pathDirs: []string{"/usr/bin"}, stripComponents: 0}, true
	case "node":
		return shallowToolchainDef{canonical: "node", mountPath: "/", pathDirs: []string{"/usr/bin"}, stripComponents: 0}, true
	default:
		return shallowToolchainDef{}, false
	}
}

func mohabbatMountsCacheDir() string {
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".cache", "mohabbat", "mounts")
	}
	return filepath.Join(os.TempDir(), "mohabbat-mounts")
}

func shouldIncludeShallowPath(guestPath string, def shallowToolchainDef) bool {
	parent := path.Dir(guestPath)
	if parent == def.mountPath {
		return true
	}
	for _, pd := range def.pathDirs {
		if parent == pd || guestPath == pd {
			return true
		}
		if strings.HasPrefix(pd, guestPath+"/") || (guestPath == "/" && strings.HasPrefix(pd, "/")) {
			return true
		}
	}
	return false
}

func stripTarComponents(rawName string, strip int) (string, bool) {
	parts := strings.Split(strings.ReplaceAll(rawName, "\\", "/"), "/")
	clean := make([]string, 0, len(parts))
	for _, p := range parts {
		if p == "" || p == "." {
			continue
		}
		if p == ".." {
			if len(clean) > 0 {
				clean = clean[:len(clean)-1]
			}
			continue
		}
		clean = append(clean, p)
	}
	if len(clean) <= strip {
		return "", false
	}
	return strings.Join(clean[strip:], "/"), true
}

func scanArchiveShallowEntries(archiveBytes []byte, def shallowToolchainDef, out map[string]ShallowEntry) error {
	var tarReader io.Reader
	if len(archiveBytes) >= 2 && archiveBytes[0] == 0x1f && archiveBytes[1] == 0x8b {
		gz, err := gzip.NewReader(bytes.NewReader(archiveBytes))
		if err != nil {
			return err
		}
		defer gz.Close()
		gz.Multistream(true)
		tarReader = gz
	} else if len(archiveBytes) >= 6 && bytes.Equal(archiveBytes[:6], []byte{0xfd, '7', 'z', 'X', 'Z', 0x00}) {
		xr, err := xz.NewReader(bytes.NewReader(archiveBytes))
		if err != nil {
			return err
		}
		tarReader = xr
	} else {
		tarReader = bytes.NewReader(archiveBytes)
	}

	tr := tar.NewReader(tarReader)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if strings.HasPrefix(path.Base(hdr.Name), ".PKGINFO") || strings.HasPrefix(path.Base(hdr.Name), ".SIGN.") {
			continue
		}
		rel, ok := stripTarComponents(hdr.Name, def.stripComponents)
		if !ok {
			continue
		}
		guestPath := def.mountPath
		if def.mountPath == "/" {
			guestPath = "/" + rel
		} else {
			guestPath = def.mountPath + "/" + rel
		}
		guestPath = path.Clean(guestPath)

		var kind uint8 = 1
		mode := uint32(hdr.Mode) & 0o777
		link := ""
		switch hdr.Typeflag {
		case tar.TypeDir:
			kind = 2
			if mode == 0 {
				mode = 0o755
			}
		case tar.TypeSymlink, tar.TypeLink:
			kind = 3
			mode = 0o777
			link = hdr.Linkname
			if hdr.Typeflag == tar.TypeLink {
				if lrel, lok := stripTarComponents(hdr.Linkname, def.stripComponents); lok {
					if def.mountPath == "/" {
						link = "/" + lrel
					} else {
						link = def.mountPath + "/" + lrel
					}
				}
			}
		default:
			kind = 1
			if mode == 0 {
				mode = 0o644
			}
		}
		out[guestPath] = ShallowEntry{
			Path:  guestPath,
			Kind:  kind,
			Mode:  mode,
			Size:  uint64(hdr.Size),
			Mtime: hdr.ModTime.Unix(),
			Link:  link,
		}
	}
	return nil
}

func filterShallowEntries(allEntries map[string]ShallowEntry, def shallowToolchainDef) []ShallowEntry {
	selected := map[string]ShallowEntry{}
	addWithAncestors := func(p string, e ShallowEntry) {
		selected[p] = e
		cur := path.Dir(p)
		for cur != "/" && cur != "." && (def.mountPath == "/" || strings.HasPrefix(cur, def.mountPath+"/") || cur == def.mountPath) {
			if _, ok := selected[cur]; !ok {
				if dirEnt, exists := allEntries[cur]; exists {
					selected[cur] = dirEnt
				} else {
					selected[cur] = ShallowEntry{Path: cur, Kind: 2, Mode: 0o755}
				}
			}
			if cur == def.mountPath {
				break
			}
			cur = path.Dir(cur)
		}
	}

	for p, e := range allEntries {
		if shouldIncludeShallowPath(p, def) {
			addWithAncestors(p, e)
		}
	}

	// Follow symlinks from included PATH entries (e.g. /usr/bin/npm -> ../lib/node_modules/npm/bin/npm-cli.js)
	// so their resolved targets are also present in the shallow index.
	var frontier []ShallowEntry
	for _, e := range selected {
		if e.Kind == 3 && e.Link != "" {
			frontier = append(frontier, e)
		}
	}
	for hop := 0; hop < 8 && len(frontier) > 0; hop++ {
		var next []ShallowEntry
		for _, sym := range frontier {
			target := sym.Link
			if !strings.HasPrefix(target, "/") {
				target = path.Clean(path.Dir(sym.Path) + "/" + target)
			} else {
				target = path.Clean(target)
			}
			if _, already := selected[target]; already {
				continue
			}
			if targetEnt, ok := allEntries[target]; ok {
				addWithAncestors(target, targetEnt)
				if targetEnt.Kind == 3 && targetEnt.Link != "" {
					next = append(next, targetEnt)
				}
			}
		}
		frontier = next
	}

	entries := make([]ShallowEntry, 0, len(selected))
	for _, e := range selected {
		entries = append(entries, e)
	}
	return entries
}

type shallowDownload struct {
	url    string
	sha256 string
}

func shallowHttpGet(url string) ([]byte, error) {
	client := &http.Client{Timeout: 120 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, url)
	}
	return io.ReadAll(resp.Body)
}

func resolveShallowDownloads(tc string) ([]shallowDownload, error) {
	switch tc {
	case "zig":
		raw, err := shallowHttpGet("https://ziglang.org/download/index.json")
		if err != nil {
			return nil, err
		}
		var idx map[string]map[string]json.RawMessage
		if err := json.Unmarshal(raw, &idx); err != nil {
			return nil, err
		}
		var bestVer [3]int
		var bestURL, bestSHA string
		for ver, entry := range idx {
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
			tgtRaw, ok := entry["aarch64-linux"]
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
			if maj > bestVer[0] || (maj == bestVer[0] && (min > bestVer[1] || (min == bestVer[1] && pat > bestVer[2]))) {
				bestVer = [3]int{maj, min, pat}
				bestURL = tgt.Tarball
				bestSHA = tgt.Shasum
			}
		}
		if bestURL == "" {
			return nil, fmt.Errorf("no aarch64-linux Zig release found")
		}
		return []shallowDownload{{url: bestURL, sha256: bestSHA}}, nil

	case "go":
		raw, err := shallowHttpGet("https://go.dev/dl/?mode=json")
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
					return []shallowDownload{{url: "https://go.dev/dl/" + f.Filename, sha256: f.SHA256}}, nil
				}
			}
		}
		return nil, fmt.Errorf("no stable linux-arm64 Go archive found")

	case "rust":
		raw, err := shallowHttpGet("https://static.rust-lang.org/dist/channel-rust-stable.toml")
		if err != nil {
			return nil, err
		}
		sections := []string{
			"[pkg.rustc.target.aarch64-unknown-linux-musl]",
			"[pkg.rust-std.target.aarch64-unknown-linux-musl]",
			"[pkg.cargo.target.aarch64-unknown-linux-musl]",
		}
		urls, hashes := map[string]string{}, map[string]string{}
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
		out := make([]shallowDownload, 0, len(sections))
		for _, sec := range sections {
			if urls[sec] == "" {
				return nil, fmt.Errorf("missing xz_url for %s", sec)
			}
			out = append(out, shallowDownload{url: urls[sec], sha256: hashes[sec]})
		}
		return out, nil

	case "c", "python", "node":
		repos := []string{
			"https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/",
			"https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/",
		}
		type apkPkg struct {
			name, ver, base string
			deps, prov      []string
		}
		pkgs := map[string]apkPkg{}
		provides := map[string]string{}
		for _, base := range repos {
			gzBytes, err := shallowHttpGet(base + "APKINDEX.tar.gz")
			if err != nil {
				return nil, err
			}
			gz, err := gzip.NewReader(bytes.NewReader(gzBytes))
			if err != nil {
				return nil, err
			}
			gz.Multistream(true)
			tr := tar.NewReader(gz)
			var idxTxt string
			for {
				hdr, err := tr.Next()
				if err == io.EOF {
					break
				}
				if err != nil {
					_ = gz.Close()
					return nil, err
				}
				if hdr.Name == "APKINDEX" {
					b, err := io.ReadAll(tr)
					if err != nil {
						_ = gz.Close()
						return nil, err
					}
					idxTxt = string(b)
					break
				}
			}
			_ = gz.Close()

			var cur apkPkg
			flush := func() {
				if cur.name != "" && cur.ver != "" {
					if _, exists := pkgs[cur.name]; !exists {
						cur.base = base
						pkgs[cur.name] = cur
						if _, ok := provides[cur.name]; !ok {
							provides[cur.name] = cur.name
						}
						for _, p := range cur.prov {
							pn, _, _ := strings.Cut(p, "=")
							if pn != "" {
								if _, ok := provides[pn]; !ok {
									provides[pn] = cur.name
								}
							}
						}
					}
				}
				cur = apkPkg{}
			}
			for _, rawLine := range strings.Split(idxTxt, "\n") {
				line := strings.TrimRight(rawLine, "\r")
				if line == "" {
					flush()
					continue
				}
				switch {
				case strings.HasPrefix(line, "P:"):
					cur.name = line[2:]
				case strings.HasPrefix(line, "V:"):
					cur.ver = line[2:]
				case strings.HasPrefix(line, "D:"):
					cur.deps = strings.Fields(line[2:])
				case strings.HasPrefix(line, "p:"):
					cur.prov = strings.Fields(line[2:])
				}
			}
			flush()
		}
		roots := []string{"musl", "musl-dev", "libgcc", "binutils", "gcc", "ca-certificates-bundle"}
		if tc == "python" {
			roots = []string{"python3", "ca-certificates-bundle"}
		} else if tc == "node" {
			roots = []string{"nodejs", "npm", "ca-certificates-bundle"}
		}
		stack := append([]string(nil), roots...)
		resolved := map[string]bool{}
		var out []shallowDownload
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
			out = append(out, shallowDownload{url: fmt.Sprintf("%s%s-%s.apk", pkg.base, pkg.name, pkg.ver)})
			for _, dep := range pkg.deps {
				if strings.HasPrefix(dep, "!") {
					continue
				}
				if idx := strings.IndexAny(dep, "=<>~"); idx >= 0 {
					dep = dep[:idx]
				}
				if target, ok := provides[dep]; ok && !resolved[target] {
					stack = append(stack, target)
				}
			}
		}
		return out, nil
	}
	return nil, fmt.Errorf("unknown toolchain %q", tc)
}

func buildShallowMountSpec(rawName string) (ShallowMountSpec, error) {
	def, ok := getShallowToolchainDef(rawName)
	if !ok {
		return ShallowMountSpec{}, fmt.Errorf("unknown shallow toolchain %q", rawName)
	}
	cacheRoot := mohabbatMountsCacheDir()
	shallowCachePath := filepath.Join(cacheRoot, def.canonical+".shallow.json")
	if data, err := os.ReadFile(shallowCachePath); err == nil {
		var cached ShallowMountSpec
		if json.Unmarshal(data, &cached) == nil &&
			cached.Version == shallowIndexSchemaVersion &&
			cached.Toolchain == def.canonical &&
			len(cached.Entries) > 0 {
			return cached, nil
		}
	}

	tcDir := filepath.Join(cacheRoot, def.canonical)
	var archivePaths []string
	if dls, err := resolveShallowDownloads(def.canonical); err == nil && len(dls) > 0 {
		if err := os.MkdirAll(tcDir, 0o755); err != nil {
			return ShallowMountSpec{}, err
		}
		for _, dl := range dls {
			fname := path.Base(strings.Split(dl.url, "?")[0])
			dst := filepath.Join(tcDir, fname)
			needDownload := true
			if existing, err := os.ReadFile(dst); err == nil {
				sum := sha256.Sum256(existing)
				actual := hex.EncodeToString(sum[:])
				if dl.sha256 == "" || strings.EqualFold(actual, dl.sha256) {
					needDownload = false
				}
			}
			if needDownload {
				b, err := shallowHttpGet(dl.url)
				if err != nil {
					return ShallowMountSpec{}, err
				}
				sum := sha256.Sum256(b)
				actual := hex.EncodeToString(sum[:])
				if dl.sha256 != "" && !strings.EqualFold(actual, dl.sha256) {
					return ShallowMountSpec{}, fmt.Errorf("SHA-256 mismatch for %s", dl.url)
				}
				tmp := dst + ".tmp"
				if err := os.WriteFile(tmp, b, 0o644); err == nil {
					if os.Rename(tmp, dst) == nil {
						_ = os.WriteFile(dst+".sha256", []byte(actual), 0o644)
					} else {
						_ = os.Remove(tmp)
					}
				}
			}
			archivePaths = append(archivePaths, dst)
		}
	} else {
		// Offline fallback: use existing cached archives if upstream metadata is unreachable.
		if ents, rerr := os.ReadDir(tcDir); rerr == nil {
			for _, e := range ents {
				if e.IsDir() || strings.HasSuffix(e.Name(), ".sha256") || strings.HasSuffix(e.Name(), ".tmp") {
					continue
				}
				archivePaths = append(archivePaths, filepath.Join(tcDir, e.Name()))
			}
		}
		if len(archivePaths) == 0 && err != nil {
			return ShallowMountSpec{}, err
		}
	}

	allEntries := map[string]ShallowEntry{}
	for _, ap := range archivePaths {
		b, err := os.ReadFile(ap)
		if err != nil {
			return ShallowMountSpec{}, err
		}
		if err := scanArchiveShallowEntries(b, def, allEntries); err != nil {
			return ShallowMountSpec{}, fmt.Errorf("scan %s: %w", ap, err)
		}
	}

	entries := filterShallowEntries(allEntries, def)
	spec := ShallowMountSpec{
		Version:   shallowIndexSchemaVersion,
		Toolchain: def.canonical,
		MountPath: def.mountPath,
		Entries:   entries,
	}
	if enc, err := json.Marshal(spec); err == nil {
		_ = writeFileIfChanged(shallowCachePath, enc, 0o644)
	}
	return spec, nil
}
