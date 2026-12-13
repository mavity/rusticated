// Command pack-toolchains repacks upstream aarch64-linux toolchain and CRT archives
// (.tar.gz, .tar.xz, .apk, .tar) into single ZIPs (crt-musl.zip, zig.zip, go.zip,
// rust.zip) with preserved POSIX modes and Unix symlinks.
//
// With no explicit source flags (or with -ensure), it checks outDir and
// automatically pulls & packs any missing toolchain or CRT ZIP from official
// upstream mirrors.
package main

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"compress/flate"
	"compress/gzip"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ulikunitz/xz"
)

type multiFlag []string

func (m *multiFlag) String() string { return strings.Join(*m, ",") }
func (m *multiFlag) Set(v string) error {
	for _, part := range strings.Split(v, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			*m = append(*m, part)
		}
	}
	return nil
}

var httpClient = &http.Client{Timeout: 10 * time.Minute}

func httpGetBytes(url string) ([]byte, error) {
	resp, err := httpClient.Get(url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, url)
	}
	return io.ReadAll(resp.Body)
}

func openSource(src string) (io.ReadCloser, string, error) {
	if strings.HasPrefix(src, "http://") || strings.HasPrefix(src, "https://") {
		resp, err := httpClient.Get(src)
		if err != nil {
			return nil, "", err
		}
		if resp.StatusCode != http.StatusOK {
			resp.Body.Close()
			return nil, "", fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, src)
		}
		return resp.Body, src, nil
	}
	f, err := os.Open(src)
	if err != nil {
		return nil, "", err
	}
	return f, src, nil
}

func wrapDecompressor(r io.Reader, name string) (io.Reader, func(), error) {
	low := strings.ToLower(name)
	switch {
	case strings.HasSuffix(low, ".tar.gz"), strings.HasSuffix(low, ".tgz"), strings.HasSuffix(low, ".apk"):
		gr, err := gzip.NewReader(r)
		if err != nil {
			return nil, nil, err
		}
		return gr, func() { _ = gr.Close() }, nil
	case strings.HasSuffix(low, ".tar.xz"), strings.HasSuffix(low, ".txz"):
		xr, err := xz.NewReader(r)
		if err != nil {
			return nil, nil, err
		}
		return xr, func() {}, nil
	default:
		return r, func() {}, nil
	}
}

func stripPath(raw string, strip int) string {
	clean := strings.TrimPrefix(strings.ReplaceAll(raw, "\\", "/"), "./")
	clean = strings.TrimLeft(clean, "/")
	if clean == "" {
		return ""
	}
	parts := strings.Split(clean, "/")
	if strip > 0 {
		if len(parts) <= strip {
			return ""
		}
		parts = parts[strip:]
	}
	return strings.Join(parts, "/")
}

func packTarIntoZip(zw *zip.Writer, src string, strip int) error {
	rc, name, err := openSource(src)
	if err != nil {
		return err
	}
	defer rc.Close()

	dec, closeDec, err := wrapDecompressor(rc, name)
	if err != nil {
		return err
	}
	defer closeDec()

	tr := tar.NewReader(dec)
	for {
		th, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return fmt.Errorf("read tar %s: %w", src, err)
		}
		rel := stripPath(th.Name, strip)
		if rel == "" || strings.HasPrefix(rel, ".PKGINFO") || strings.HasPrefix(rel, ".SIGN.") {
			continue
		}
		switch th.Typeflag {
		case tar.TypeDir:
			continue
		case tar.TypeSymlink:
			hdr := &zip.FileHeader{Name: rel, Method: zip.Store, Modified: th.ModTime}
			hdr.SetMode(fs.ModeSymlink | 0o777)
			w, err := zw.CreateHeader(hdr)
			if err != nil {
				return err
			}
			if _, err := w.Write([]byte(th.Linkname)); err != nil {
				return err
			}
		case tar.TypeLink:
			target := stripPath(th.Linkname, strip)
			if target == "" {
				continue
			}
			hdr := &zip.FileHeader{Name: rel, Method: zip.Store, Modified: th.ModTime}
			hdr.SetMode(fs.ModeSymlink | 0o777)
			w, err := zw.CreateHeader(hdr)
			if err != nil {
				return err
			}
			if _, err := w.Write([]byte("/" + target)); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			perm := fs.FileMode(th.Mode) & fs.ModePerm
			if perm == 0 {
				perm = 0o644
			}
			hdr := &zip.FileHeader{Name: rel, Method: zip.Deflate, Modified: th.ModTime}
			if th.Size < 64 {
				hdr.Method = zip.Store
			}
			hdr.SetMode(perm)
			w, err := zw.CreateHeader(hdr)
			if err != nil {
				return err
			}
			if _, err := io.Copy(w, tr); err != nil {
				return err
			}
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// Upstream mirror resolvers for automatic -ensure mode
// ---------------------------------------------------------------------------

func resolveAlpinePackages(roots []string) ([]string, error) {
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
		rc, _, err := openSource(base + "APKINDEX.tar.gz")
		if err != nil {
			return nil, err
		}
		gr, err := gzip.NewReader(rc)
		if err != nil {
			_ = rc.Close()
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
				_ = rc.Close()
				return nil, err
			}
			if th.Name == "APKINDEX" {
				indexData, err = io.ReadAll(tr)
				if err != nil {
					_ = gr.Close()
					_ = rc.Close()
					return nil, err
				}
				break
			}
		}
		_ = gr.Close()
		_ = rc.Close()
		if len(indexData) == 0 {
			return nil, fmt.Errorf("APKINDEX not found in %sAPKINDEX.tar.gz", base)
		}

		var cur apkPkg
		sc := bufio.NewScanner(strings.NewReader(string(indexData)))
		sc.Buffer(make([]byte, 64*1024), 1024*1024)
		flush := func() {
			if cur.name != "" && cur.version != "" {
				if _, exists := pkgs[cur.name]; !exists {
					cur.repoBase = base
					pkgs[cur.name] = cur
					provides[cur.name] = cur.name
					for _, pr := range cur.provides {
						prName := strings.SplitN(pr, "=", 2)[0]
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
		for sc.Scan() {
			line := sc.Text()
			if line == "" {
				flush()
				continue
			}
			if strings.HasPrefix(line, "P:") {
				cur.name = line[2:]
			} else if strings.HasPrefix(line, "V:") {
				cur.version = line[2:]
			} else if strings.HasPrefix(line, "D:") {
				cur.deps = strings.Fields(line[2:])
			} else if strings.HasPrefix(line, "p:") {
				cur.provides = strings.Fields(line[2:])
			}
		}
		flush()
	}

	resolved := make(map[string]bool)
	var order []string
	stack := append([]string(nil), roots...)
	for len(stack) > 0 {
		n := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		if resolved[n] {
			continue
		}
		pkg, ok := pkgs[n]
		if !ok {
			return nil, fmt.Errorf("package %q not found in Alpine APKINDEX", n)
		}
		resolved[n] = true
		order = append(order, n)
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

	var out []string
	for _, name := range order {
		pkg := pkgs[name]
		out = append(out, fmt.Sprintf("%s%s-%s.apk", pkg.repoBase, pkg.name, pkg.version))
	}
	return out, nil
}

func resolveAlpineMuslCRTs() ([]string, error) {
	return resolveAlpinePackages([]string{"musl", "musl-dev", "libgcc", "binutils", "gcc", "ca-certificates-bundle"})
}

func resolvePythonUpstream() ([]string, error) {
	return resolveAlpinePackages([]string{"python3"})
}

func resolveNodeUpstream() ([]string, error) {
	return resolveAlpinePackages([]string{"nodejs", "npm"})
}

func resolveZigUpstream() ([]string, error) {
	raw, err := httpGetBytes("https://ziglang.org/download/index.json")
	if err != nil {
		return nil, err
	}
	var idx map[string]map[string]json.RawMessage
	if err := json.Unmarshal(raw, &idx); err != nil {
		return nil, err
	}
	pick := func(ver string) string {
		rel, ok := idx[ver]
		if !ok {
			return ""
		}
		tgtRaw, ok := rel["aarch64-linux"]
		if !ok {
			return ""
		}
		var tgt struct {
			Tarball string `json:"tarball"`
		}
		if err := json.Unmarshal(tgtRaw, &tgt); err == nil {
			return tgt.Tarball
		}
		return ""
	}
	bestVer := [3]int{-1, -1, -1}
	bestURL := ""
	for ver := range idx {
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
		url := pick(ver)
		if url == "" {
			continue
		}
		cur := [3]int{maj, min, pat}
		if cur[0] > bestVer[0] ||
			(cur[0] == bestVer[0] && cur[1] > bestVer[1]) ||
			(cur[0] == bestVer[0] && cur[1] == bestVer[1] && cur[2] > bestVer[2]) {
			bestVer = cur
			bestURL = url
		}
	}
	if bestURL != "" {
		return []string{bestURL}, nil
	}
	if url := pick("master"); url != "" {
		return []string{url}, nil
	}
	return nil, fmt.Errorf("no aarch64-linux tarball found in ziglang.org/download/index.json")
}

func resolveGoUpstream() ([]string, error) {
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
				return []string{"https://go.dev/dl/" + f.Filename}, nil
			}
		}
	}
	return nil, fmt.Errorf("no stable linux-arm64 archive found in go.dev/dl/?mode=json")
}

func resolveRustUpstream() ([]string, error) {
	raw, err := httpGetBytes("https://static.rust-lang.org/dist/channel-rust-stable.toml")
	if err != nil {
		return nil, err
	}
	components := []string{
		"[pkg.rustc.target.aarch64-unknown-linux-musl]",
		"[pkg.rust-std.target.aarch64-unknown-linux-musl]",
		"[pkg.cargo.target.aarch64-unknown-linux-musl]",
	}
	found := make(map[string]string)
	var curSection string
	sc := bufio.NewScanner(strings.NewReader(string(raw)))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curSection = line
			continue
		}
		if strings.HasPrefix(line, "xz_url") {
			if eq := strings.IndexByte(line, '='); eq >= 0 {
				val := strings.Trim(strings.TrimSpace(line[eq+1:]), `"`)
				if val != "" {
					found[curSection] = val
				}
			}
		}
	}
	var out []string
	for _, sec := range components {
		u := found[sec]
		if u == "" {
			return nil, fmt.Errorf("missing xz_url for %s in channel-rust-stable.toml", sec)
		}
		out = append(out, u)
	}
	return out, nil
}

func zipPresentOnDisk(outDir, zipName string) bool {
	info, err := os.Stat(filepath.Join(outDir, zipName))
	return err == nil && !info.IsDir() && info.Size() > 0
}

func main() {
	var (
		outDir    string
		ensure    bool
		force     bool
		onlyRaw   string
		crtSrcs    multiFlag
		zigSrcs    multiFlag
		goSrcs     multiFlag
		rustSrcs   multiFlag
		pythonSrcs multiFlag
		nodeSrcs   multiFlag
		zigStrip   int
		goStrip    int
		rustStrip  int
		crtStrip   int
	)

	flag.StringVar(&outDir, "out", filepath.Join("release", "dist", "toolchain"), "Output directory for toolchain ZIPs")
	flag.BoolVar(&ensure, "ensure", true, "Automatically pull upstream archives for any missing toolchain or ZIP in outDir")
	flag.BoolVar(&force, "force", false, "Re-download and repack all selected toolchains even if already present")
	flag.StringVar(&onlyRaw, "only", "", "Comma-separated subset of toolchains (crt-musl,zig,go,rust,python,node)")
	flag.Var(&crtSrcs, "crt-musl", "Comma-separated or repeated musl CRT .apk/.tar.gz/.tar.xz sources")
	flag.Var(&zigSrcs, "zig", "Comma-separated or repeated Zig aarch64-linux archive sources")
	flag.Var(&goSrcs, "go", "Comma-separated or repeated Go linux-arm64 archive sources")
	flag.Var(&rustSrcs, "rust", "Comma-separated or repeated Rust aarch64-unknown-linux-musl archive sources")
	flag.Var(&pythonSrcs, "python", "Comma-separated or repeated Python aarch64-linux archive sources")
	flag.Var(&nodeSrcs, "node", "Comma-separated or repeated Node.js aarch64-linux archive sources")
	flag.IntVar(&crtStrip, "crt-strip", 0, "Path components to strip from CRT archives")
	flag.IntVar(&zigStrip, "zig-strip", 1, "Path components to strip from Zig archives")
	flag.IntVar(&goStrip, "go-strip", 1, "Path components to strip from Go archives")
	flag.IntVar(&rustStrip, "rust-strip", 2, "Path components to strip from Rust component archives")
	flag.Parse()

	if err := os.MkdirAll(outDir, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "mkdir %s: %v\n", outDir, err)
		os.Exit(1)
	}

	explicitMode := len(crtSrcs) > 0 || len(zigSrcs) > 0 || len(goSrcs) > 0 || len(rustSrcs) > 0 || len(pythonSrcs) > 0 || len(nodeSrcs) > 0
	onlySet := map[string]bool{}
	if strings.TrimSpace(onlyRaw) != "" {
		for _, part := range strings.Split(onlyRaw, ",") {
			if p := strings.TrimSpace(part); p != "" {
				onlySet[p] = true
			}
		}
	}
	wantTC := func(name string) bool {
		return len(onlySet) == 0 || onlySet[name]
	}

	_ = os.Remove(filepath.Join(outDir, "manifest.json"))

	packGroup := func(name string, explicitSrcs []string, resolveFn func() ([]string, error), strip int) error {
		if !wantTC(name) {
			return nil
		}
		zipName := name + ".zip"
		srcs := explicitSrcs
		if len(srcs) == 0 {
			if explicitMode || !ensure {
				return nil
			}
			if !force && zipPresentOnDisk(outDir, zipName) {
				fmt.Printf("ok %s (%s present)\n", name, zipName)
				return nil
			}
			var err error
			srcs, err = resolveFn()
			if err != nil {
				return fmt.Errorf("resolve upstream %s: %w", name, err)
			}
		}

		// Clean up any legacy numbered chunks (e.g. rust-1.zip) before writing <name>.zip.
		if oldMatches, _ := filepath.Glob(filepath.Join(outDir, name+"-*.zip")); len(oldMatches) > 0 {
			for _, p := range oldMatches {
				_ = os.Remove(p)
			}
		}

		zipPath := filepath.Join(outDir, zipName)
		f, err := os.Create(zipPath)
		if err != nil {
			return err
		}
		zw := zip.NewWriter(f)
		zw.RegisterCompressor(zip.Deflate, func(out io.Writer) (io.WriteCloser, error) {
			return flate.NewWriter(out, flate.DefaultCompression)
		})
		for _, src := range srcs {
			fmt.Printf("packing %s <- %s (strip=%d)...\n", zipName, src, strip)
			if err := packTarIntoZip(zw, src, strip); err != nil {
				_ = zw.Close()
				_ = f.Close()
				return err
			}
		}
		if err := zw.Close(); err != nil {
			_ = f.Close()
			return err
		}
		if err := f.Close(); err != nil {
			return err
		}

		info, err := os.Stat(zipPath)
		if err != nil {
			return err
		}
		fmt.Printf("wrote %s (%d bytes)\n", zipPath, info.Size())
		return nil
	}

	if err := packGroup("crt-musl", crtSrcs, resolveAlpineMuslCRTs, crtStrip); err != nil {
		fmt.Fprintf(os.Stderr, "pack crt-musl: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("zig", zigSrcs, resolveZigUpstream, zigStrip); err != nil {
		fmt.Fprintf(os.Stderr, "pack zig: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("go", goSrcs, resolveGoUpstream, goStrip); err != nil {
		fmt.Fprintf(os.Stderr, "pack go: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("rust", rustSrcs, resolveRustUpstream, rustStrip); err != nil {
		fmt.Fprintf(os.Stderr, "pack rust: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("python", pythonSrcs, resolvePythonUpstream, 0); err != nil {
		fmt.Fprintf(os.Stderr, "pack python: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("node", nodeSrcs, resolveNodeUpstream, 0); err != nil {
		fmt.Fprintf(os.Stderr, "pack node: %v\n", err)
		os.Exit(1)
	}
}
