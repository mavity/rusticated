// Command pack-toolchains repacks upstream aarch64-linux toolchain and CRT archives
// (.tar.gz, .tar.xz, .apk, .tar) into <45 MiB split ZIPs with preserved POSIX modes
// and Unix symlinks, and emits a manifest.json for washmhost/browser.
//
// With no explicit source flags (or with -ensure), it checks release/dist/toolchains/
// and automatically pulls & packs any missing toolchain or CRT ZIPs from official
// upstream mirrors.
package main

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"bytes"
	"compress/flate"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ulikunitz/xz"
)

type Manifest struct {
	Version    int                        `json:"version"`
	Generated  string                     `json:"generated"`
	Toolchains map[string]*ToolchainEntry `json:"toolchains"`
}

type ToolchainEntry struct {
	MountPoint string            `json:"mountPoint"`
	Depends    []string          `json:"depends,omitempty"`
	BinDirs    []string          `json:"binDirs,omitempty"`
	Env        map[string]string `json:"env,omitempty"`
	Zips       []ZipAsset        `json:"zips"`
}

type ZipAsset struct {
	File   string `json:"file"`
	Bytes  int64  `json:"bytes"`
	SHA256 string `json:"sha256"`
}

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

type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}

type splitZipWriter struct {
	outDir   string
	prefix   string
	maxBytes int64
	partIdx  int
	curFile  *os.File
	curCW    *countingWriter
	curZW    *zip.Writer
	curPath  string
	cdEst    int64
	assets   []ZipAsset
}

func newSplitZipWriter(outDir, prefix string, maxBytes int64) *splitZipWriter {
	return &splitZipWriter{outDir: outDir, prefix: prefix, maxBytes: maxBytes}
}

func (s *splitZipWriter) rotate() error {
	if err := s.finishCurrent(); err != nil {
		return err
	}
	s.partIdx++
	name := fmt.Sprintf("%s-%d.zip", s.prefix, s.partIdx)
	fullPath := filepath.Join(s.outDir, name)
	f, err := os.Create(fullPath)
	if err != nil {
		return err
	}
	cw := &countingWriter{w: f}
	zw := zip.NewWriter(cw)
	zw.RegisterCompressor(zip.Deflate, func(out io.Writer) (io.WriteCloser, error) {
		return flate.NewWriter(out, flate.BestCompression)
	})
	s.curFile = f
	s.curCW = cw
	s.curZW = zw
	s.curPath = fullPath
	s.cdEst = 64 // EOCD + slack
	return nil
}

func (s *splitZipWriter) finishCurrent() error {
	if s.curZW == nil {
		return nil
	}
	if err := s.curZW.Close(); err != nil {
		_ = s.curFile.Close()
		return err
	}
	if err := s.curFile.Close(); err != nil {
		return err
	}
	s.curZW = nil
	s.curCW = nil
	s.curFile = nil

	data, err := os.ReadFile(s.curPath)
	if err != nil {
		return err
	}
	sum := sha256.Sum256(data)
	s.assets = append(s.assets, ZipAsset{
		File:   filepath.Base(s.curPath),
		Bytes:  int64(len(data)),
		SHA256: hex.EncodeToString(sum[:]),
	})
	return nil
}

func (s *splitZipWriter) addSingleEntry(relPath string, mode fs.FileMode, modTime time.Time, data []byte) error {
	// For non-tiny entries, measure compressed bytes accurately so we never exceed maxBytes.
	var preComp []byte
	estEntryBytes := int64(len(data)) + int64(len(relPath)) + 96
	useStore := mode&fs.ModeSymlink != 0 || len(data) < 64
	if !useStore && len(data) > 64*1024 {
		var buf bytes.Buffer
		fw, err := flate.NewWriter(&buf, flate.BestCompression)
		if err == nil {
			_, _ = fw.Write(data)
			_ = fw.Close()
			preComp = buf.Bytes()
			estEntryBytes = int64(len(preComp)) + int64(len(relPath)) + 96
		}
	}

	// If a single file's compressed size exceeds maxBytes, split it into raw chunks + .__parts descriptor.
	const chunkRawMax = 24 * 1024 * 1024
	if int64(len(preComp)) > s.maxBytes-256*1024 && len(data) > chunkRawMax {
		nParts := (len(data) + chunkRawMax - 1) / chunkRawMax
		for i := 0; i < nParts; i++ {
			start := i * chunkRawMax
			end := start + chunkRawMax
			if end > len(data) {
				end = len(data)
			}
			partName := fmt.Sprintf("%s.__part.%d", relPath, i)
			if err := s.addSingleEntry(partName, 0o644, modTime, data[start:end]); err != nil {
				return err
			}
		}
		descBytes, _ := json.Marshal(struct {
			Size  int   `json:"size"`
			Parts int   `json:"parts"`
			Mode  int64 `json:"mode"`
		}{
			Size:  len(data),
			Parts: nParts,
			Mode:  int64(mode & fs.ModePerm),
		})
		return s.addSingleEntry(relPath+".__parts", mode, modTime, descBytes)
	}

	if s.curZW != nil {
		_ = s.curZW.Flush()
		curTotal := s.curCW.n + s.cdEst
		if curTotal > 0 && curTotal+estEntryBytes > s.maxBytes {
			if err := s.rotate(); err != nil {
				return err
			}
		}
	} else {
		if err := s.rotate(); err != nil {
			return err
		}
	}

	hdr := &zip.FileHeader{
		Name:     relPath,
		Method:   zip.Deflate,
		Modified: modTime,
	}
	hdr.SetMode(mode)
	if useStore {
		hdr.Method = zip.Store
	}
	w, err := s.curZW.CreateHeader(hdr)
	if err != nil {
		return err
	}
	if len(data) > 0 {
		if _, err := w.Write(data); err != nil {
			return err
		}
	}
	_ = s.curZW.Flush()
	s.cdEst += int64(46 + len(relPath) + 16)
	return nil
}

func (s *splitZipWriter) addEntry(relPath string, mode fs.FileMode, modTime time.Time, data []byte) error {
	return s.addSingleEntry(relPath, mode, modTime, data)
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

func packTarIntoSplitZip(szw *splitZipWriter, src string, strip int) error {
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
			if err := szw.addEntry(rel, fs.ModeSymlink|0o777, th.ModTime, []byte(th.Linkname)); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			data, err := io.ReadAll(tr)
			if err != nil {
				return err
			}
			perm := fs.FileMode(th.Mode) & fs.ModePerm
			if perm == 0 {
				perm = 0o644
			}
			if err := szw.addEntry(rel, perm, th.ModTime, data); err != nil {
				return err
			}
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// Upstream mirror resolvers for automatic -ensure mode
// ---------------------------------------------------------------------------

func resolveAlpineMuslCRTs() ([]string, error) {
	const base = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64/"
	rc, _, err := openSource(base + "APKINDEX.tar.gz")
	if err != nil {
		return nil, err
	}
	defer rc.Close()
	gr, err := gzip.NewReader(rc)
	if err != nil {
		return nil, err
	}
	defer gr.Close()

	var indexData []byte
	tr := tar.NewReader(gr)
	for {
		th, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		if th.Name == "APKINDEX" {
			indexData, err = io.ReadAll(tr)
			if err != nil {
				return nil, err
			}
			break
		}
	}
	if len(indexData) == 0 {
		return nil, fmt.Errorf("APKINDEX not found in %sAPKINDEX.tar.gz", base)
	}

	want := map[string]string{"musl": "", "musl-dev": "", "libgcc": ""}
	var curP, curV string
	sc := bufio.NewScanner(strings.NewReader(string(indexData)))
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	flush := func() {
		if _, ok := want[curP]; ok && curV != "" && want[curP] == "" {
			want[curP] = fmt.Sprintf("%s%s-%s.apk", base, curP, curV)
		}
		curP, curV = "", ""
	}
	for sc.Scan() {
		line := sc.Text()
		if line == "" {
			flush()
			continue
		}
		if strings.HasPrefix(line, "P:") {
			curP = line[2:]
		} else if strings.HasPrefix(line, "V:") {
			curV = line[2:]
		}
	}
	flush()

	var out []string
	for _, pkg := range []string{"musl", "musl-dev", "libgcc"} {
		if want[pkg] == "" {
			return nil, fmt.Errorf("package %q not found in Alpine APKINDEX", pkg)
		}
		out = append(out, want[pkg])
	}
	return out, nil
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
	// Prefer latest stable semver release over master
	for ver := range idx {
		if ver == "master" {
			continue
		}
		if url := pick(ver); url != "" {
			return []string{url}, nil
		}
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

func toolchainCompleteOnDisk(outDir string, entry *ToolchainEntry) bool {
	if entry == nil || len(entry.Zips) == 0 {
		return false
	}
	for _, z := range entry.Zips {
		info, err := os.Stat(filepath.Join(outDir, z.File))
		if err != nil || info.IsDir() || info.Size() != z.Bytes {
			return false
		}
	}
	return true
}

func removeOldPrefixZips(outDir, prefix string) {
	matches, _ := filepath.Glob(filepath.Join(outDir, prefix+"-*.zip"))
	for _, p := range matches {
		_ = os.Remove(p)
	}
}

func main() {
	var (
		outDir    string
		maxZipMB  int64
		ensure    bool
		force     bool
		onlyRaw   string
		crtSrcs   multiFlag
		zigSrcs   multiFlag
		goSrcs    multiFlag
		rustSrcs  multiFlag
		zigStrip  int
		goStrip   int
		rustStrip int
		crtStrip  int
	)

	flag.StringVar(&outDir, "out", filepath.Join("release", "dist", "toolchains"), "Output directory for split ZIPs and manifest.json")
	flag.Int64Var(&maxZipMB, "max-zip-mb", 45, "Maximum size per split ZIP in MiB (keep <50 to avoid GitHub 50 MiB warning and stay jsDelivr-compatible)")
	flag.BoolVar(&ensure, "ensure", true, "Automatically pull upstream archives for any missing toolchain or missing ZIP in outDir")
	flag.BoolVar(&force, "force", false, "Re-download and repack all selected toolchains even if already present")
	flag.StringVar(&onlyRaw, "only", "", "Comma-separated subset of toolchains to sync/pack (crt-musl,zig,go,rust)")
	flag.Var(&crtSrcs, "crt-musl", "Comma-separated or repeated musl CRT .apk/.tar.gz/.tar.xz sources")
	flag.Var(&zigSrcs, "zig", "Comma-separated or repeated Zig aarch64-linux archive sources")
	flag.Var(&goSrcs, "go", "Comma-separated or repeated Go linux-arm64 archive sources")
	flag.Var(&rustSrcs, "rust", "Comma-separated or repeated Rust aarch64-unknown-linux-musl archive sources")
	flag.IntVar(&crtStrip, "crt-strip", 0, "Path components to strip from CRT archives")
	flag.IntVar(&zigStrip, "zig-strip", 1, "Path components to strip from Zig archives")
	flag.IntVar(&goStrip, "go-strip", 1, "Path components to strip from Go archives")
	flag.IntVar(&rustStrip, "rust-strip", 2, "Path components to strip from Rust component archives")
	flag.Parse()

	if err := os.MkdirAll(outDir, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "mkdir %s: %v\n", outDir, err)
		os.Exit(1)
	}

	explicitMode := len(crtSrcs) > 0 || len(zigSrcs) > 0 || len(goSrcs) > 0 || len(rustSrcs) > 0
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

	manifestPath := filepath.Join(outDir, "manifest.json")
	manifest := Manifest{
		Version:    1,
		Generated:  time.Now().UTC().Format(time.RFC3339),
		Toolchains: map[string]*ToolchainEntry{},
	}
	if existingBytes, err := os.ReadFile(manifestPath); err == nil {
		var prev Manifest
		if json.Unmarshal(existingBytes, &prev) == nil && prev.Toolchains != nil {
			manifest.Toolchains = prev.Toolchains
		}
	}

	maxBytes := maxZipMB * 1024 * 1024
	changed := false

	packGroup := func(name, mountPoint string, explicitSrcs []string, resolveFn func() ([]string, error), strip int, depends, binDirs []string, env map[string]string) error {
		if !wantTC(name) {
			return nil
		}
		srcs := explicitSrcs
		if len(srcs) == 0 {
			if explicitMode || !ensure {
				return nil
			}
			if !force && toolchainCompleteOnDisk(outDir, manifest.Toolchains[name]) {
				fmt.Printf("ok %s (%d zip(s) present)\n", name, len(manifest.Toolchains[name].Zips))
				return nil
			}
			var err error
			srcs, err = resolveFn()
			if err != nil {
				return fmt.Errorf("resolve upstream %s: %w", name, err)
			}
		}
		removeOldPrefixZips(outDir, name)
		szw := newSplitZipWriter(outDir, name, maxBytes)
		for _, src := range srcs {
			fmt.Printf("packing %s <- %s (strip=%d)...\n", name, src, strip)
			if err := packTarIntoSplitZip(szw, src, strip); err != nil {
				return err
			}
		}
		if err := szw.finishCurrent(); err != nil {
			return err
		}
		manifest.Toolchains[name] = &ToolchainEntry{
			MountPoint: mountPoint,
			Depends:    depends,
			BinDirs:    binDirs,
			Env:        env,
			Zips:       szw.assets,
		}
		changed = true
		return nil
	}

	if err := packGroup("crt-musl", "/", crtSrcs, resolveAlpineMuslCRTs, crtStrip, nil, nil, nil); err != nil {
		fmt.Fprintf(os.Stderr, "pack crt-musl: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("zig", "/opt/zig", zigSrcs, resolveZigUpstream, zigStrip, nil, []string{"/opt/zig"}, map[string]string{
		"ZIG_GLOBAL_CACHE_DIR": "/tmp/zig-cache",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack zig: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("go", "/opt/go", goSrcs, resolveGoUpstream, goStrip, nil, []string{"/opt/go/bin"}, map[string]string{
		"GOROOT":      "/opt/go",
		"CGO_ENABLED": "0",
		"GOCACHE":     "/tmp/go-cache",
		"GOPATH":      "/home/user/go",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack go: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("rust", "/opt/rust", rustSrcs, resolveRustUpstream, rustStrip, []string{"crt-musl"}, []string{"/opt/rust/bin"}, map[string]string{
		"CARGO_HOME":      "/home/user/.cargo",
		"LD_LIBRARY_PATH": "/lib:/usr/lib:/opt/rust/lib",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack rust: %v\n", err)
		os.Exit(1)
	}

	if _, statErr := os.Stat(manifestPath); changed || statErr != nil {
		manifest.Generated = time.Now().UTC().Format(time.RFC3339)
		encoded, err := json.MarshalIndent(manifest, "", "  ")
		if err != nil {
			fmt.Fprintf(os.Stderr, "marshal manifest: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(manifestPath, append(encoded, '\n'), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "write %s: %v\n", manifestPath, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %s (%d toolchains)\n", manifestPath, len(manifest.Toolchains))
	} else {
		fmt.Printf("up to date: %s\n", manifestPath)
	}
}
