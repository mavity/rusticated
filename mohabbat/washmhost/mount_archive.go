package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/bzip2"
	"compress/gzip"
	"fmt"
	"io"
	"io/fs"
	"strings"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

type archiveFormat int

const (
	archiveUnknown archiveFormat = iota
	archiveZip
	archiveGzip
	archiveXz
	archiveZstd
	archiveBzip2
	archiveTar
)

func detectArchiveFormat(data []byte) archiveFormat {
	if len(data) >= 4 && data[0] == 'P' && data[1] == 'K' &&
		((data[2] == 3 && data[3] == 4) || (data[2] == 5 && data[3] == 6)) {
		return archiveZip
	}
	if len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b {
		return archiveGzip
	}
	if len(data) >= 6 && bytes.Equal(data[:6], []byte{0xfd, '7', 'z', 'X', 'Z', 0x00}) {
		return archiveXz
	}
	if len(data) >= 4 && bytes.Equal(data[:4], []byte{0x28, 0xb5, 0x2f, 0xfd}) {
		return archiveZstd
	}
	if len(data) >= 3 && data[0] == 'B' && data[1] == 'Z' && data[2] == 'h' {
		return archiveBzip2
	}
	if len(data) >= 263 && string(data[257:262]) == "ustar" {
		return archiveTar
	}
	return archiveUnknown
}

func stripArchivePath(raw string, strip int) string {
	clean := strings.ReplaceAll(raw, "\\", "/")
	parts := strings.Split(clean, "/")
	stack := make([]string, 0, len(parts))
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			if len(stack) > 0 {
				stack = stack[:len(stack)-1]
			}
			continue
		}
		stack = append(stack, seg)
	}
	if len(stack) <= strip {
		return ""
	}
	return strings.Join(stack[strip:], "/")
}

func unpackZipIntoMount(m *mountEntry, data []byte, strip int) error {
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return fmt.Errorf("open zip: %w", err)
	}
	for _, f := range zr.File {
		rel := stripArchivePath(f.Name, strip)
		if rel == "" {
			continue
		}
		mode := f.Mode()
		perm := uint32(mode & fs.ModePerm)
		mtimeNs := f.Modified.UnixNano()
		if mode.IsDir() || strings.HasSuffix(f.Name, "/") {
			if perm == 0 {
				perm = 0o755
			}
			insertMountDir(m, rel, perm, mtimeNs)
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return fmt.Errorf("open zip entry %s: %w", f.Name, err)
		}
		content, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			return fmt.Errorf("read zip entry %s: %w", f.Name, err)
		}
		if mode&fs.ModeSymlink != 0 {
			insertMountSymlink(m, rel, string(content), 0o777, mtimeNs)
			continue
		}
		if perm == 0 {
			perm = 0o644
		}
		insertMountFile(m, rel, content, perm, mtimeNs)
	}
	return nil
}

func unpackTarStreamIntoMount(m *mountEntry, r io.Reader, strip int) error {
	tr := tar.NewReader(r)
	for {
		th, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read tar: %w", err)
		}
		rel := stripArchivePath(th.Name, strip)
		if rel == "" || strings.HasPrefix(rel, ".PKGINFO") || strings.HasPrefix(rel, ".SIGN.") {
			continue
		}
		perm := uint32(fs.FileMode(th.Mode) & fs.ModePerm)
		mtimeNs := th.ModTime.UnixNano()
		switch th.Typeflag {
		case tar.TypeDir:
			if perm == 0 {
				perm = 0o755
			}
			insertMountDir(m, rel, perm, mtimeNs)
		case tar.TypeSymlink:
			insertMountSymlink(m, rel, th.Linkname, 0o777, mtimeNs)
		case tar.TypeLink:
			targetRel := stripArchivePath(th.Linkname, strip)
			if targetRel == "" {
				continue
			}
			base := strings.TrimRight(m.mountPath, "/")
			absTarget := "/" + targetRel
			if base != "" {
				absTarget = base + "/" + targetRel
			}
			insertMountSymlink(m, rel, absTarget, 0o777, mtimeNs)
		case tar.TypeReg, tar.TypeRegA:
			content, err := io.ReadAll(tr)
			if err != nil {
				return fmt.Errorf("read tar entry %s: %w", th.Name, err)
			}
			if perm == 0 {
				perm = 0o644
			}
			insertMountFile(m, rel, content, perm, mtimeNs)
		}
	}
}

func unpackArchiveIntoMount(m *mountEntry, data []byte, strip int) error {
	switch detectArchiveFormat(data) {
	case archiveZip:
		return unpackZipIntoMount(m, data, strip)
	case archiveTar:
		return unpackTarStreamIntoMount(m, bytes.NewReader(data), strip)
	case archiveGzip:
		gr, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("gzip reader: %w", err)
		}
		defer gr.Close()
		return unpackTarStreamIntoMount(m, gr, strip)
	case archiveXz:
		xr, err := xz.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("xz reader: %w", err)
		}
		return unpackTarStreamIntoMount(m, xr, strip)
	case archiveZstd:
		zr, err := zstd.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("zstd reader: %w", err)
		}
		defer zr.Close()
		return unpackTarStreamIntoMount(m, zr, strip)
	case archiveBzip2:
		br := bzip2.NewReader(bytes.NewReader(data))
		return unpackTarStreamIntoMount(m, br, strip)
	default:
		return fmt.Errorf("unsupported archive format")
	}
}
