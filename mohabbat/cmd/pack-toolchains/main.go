// Command pack-toolchains repacks upstream aarch64-linux toolchain and CRT archives
// (.tar.gz, .tar.xz, .apk, .tar) into <45 MiB split ZIPs with preserved POSIX modes
// and Unix symlinks, and emits a manifest.json for washmhost/browser.
package main

import (
	"archive/tar"
	"archive/zip"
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

type splitZipWriter struct {
	outDir   string
	prefix   string
	maxBytes int64
	partIdx  int
	curFile  *os.File
	curZW    *zip.Writer
	curPath  string
	curBytes int64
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
	s.curFile = f
	s.curZW = zip.NewWriter(f)
	s.curPath = fullPath
	s.curBytes = 0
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

func (s *splitZipWriter) addEntry(relPath string, mode fs.FileMode, modTime time.Time, data []byte) error {
	est := int64(len(data))
	if est > 4096 {
		est = (est * 65) / 100
	}
	if s.curZW == nil || (s.curBytes > 0 && s.curBytes+est > s.maxBytes) {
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
	if mode&fs.ModeSymlink != 0 || len(data) < 64 {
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
	if info, err := s.curFile.Stat(); err == nil {
		s.curBytes = info.Size()
	} else {
		s.curBytes += est
	}
	return nil
}

func openSource(src string) (io.ReadCloser, string, error) {
	if strings.HasPrefix(src, "http://") || strings.HasPrefix(src, "https://") {
		resp, err := http.Get(src)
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

func main() {
	var (
		outDir    string
		maxZipMB  int64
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
	flag.Int64Var(&maxZipMB, "max-zip-mb", 45, "Maximum size per split ZIP in MiB (keep <50 for jsDelivr / <100 for GitHub)")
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

	maxBytes := maxZipMB * 1024 * 1024
	manifest := Manifest{
		Version:    1,
		Generated:  time.Now().UTC().Format(time.RFC3339),
		Toolchains: map[string]*ToolchainEntry{},
	}

	packGroup := func(name, mountPoint string, srcs []string, strip int, depends, binDirs []string, env map[string]string) error {
		if len(srcs) == 0 {
			return nil
		}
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
		return nil
	}

	if err := packGroup("crt-musl", "/", crtSrcs, crtStrip, nil, nil, nil); err != nil {
		fmt.Fprintf(os.Stderr, "pack crt-musl: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("zig", "/opt/zig", zigSrcs, zigStrip, nil, []string{"/opt/zig"}, map[string]string{
		"ZIG_GLOBAL_CACHE_DIR": "/tmp/zig-cache",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack zig: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("go", "/opt/go", goSrcs, goStrip, nil, []string{"/opt/go/bin"}, map[string]string{
		"GOROOT":      "/opt/go",
		"CGO_ENABLED": "0",
		"GOCACHE":     "/tmp/go-cache",
		"GOPATH":      "/home/user/go",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack go: %v\n", err)
		os.Exit(1)
	}
	if err := packGroup("rust", "/opt/rust", rustSrcs, rustStrip, []string{"crt-musl"}, []string{"/opt/rust/bin"}, map[string]string{
		"CARGO_HOME":      "/home/user/.cargo",
		"LD_LIBRARY_PATH": "/lib:/opt/rust/lib",
	}); err != nil {
		fmt.Fprintf(os.Stderr, "pack rust: %v\n", err)
		os.Exit(1)
	}

	manifestPath := filepath.Join(outDir, "manifest.json")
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
}
