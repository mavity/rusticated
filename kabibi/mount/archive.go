package mount

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"bytes"
	"compress/bzip2"
	"compress/gzip"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

type ArchiveFormat uint8

const (
	FormatUnknown ArchiveFormat = iota
	FormatZip
	FormatGzip
	FormatXZ
	FormatZstd
	FormatBzip2
	FormatTar
)

func DetectFormat(data []byte) ArchiveFormat {
	if len(data) >= 4 {
		if data[0] == 0x50 && data[1] == 0x4b && ((data[2] == 0x03 && data[3] == 0x04) || (data[2] == 0x05 && data[3] == 0x06)) {
			return FormatZip
		}
		if data[0] == 0x28 && data[1] == 0xb5 && data[2] == 0x2f && data[3] == 0xfd {
			return FormatZstd
		}
	}
	if len(data) >= 6 && data[0] == 0xfd && data[1] == 0x37 && data[2] == 0x7a && data[3] == 0x58 && data[4] == 0x5a && data[5] == 0x00 {
		return FormatXZ
	}
	if len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b {
		return FormatGzip
	}
	if len(data) >= 3 && data[0] == 0x42 && data[1] == 0x5a && data[2] == 0x68 {
		return FormatBzip2
	}
	if len(data) >= 263 && string(data[257:262]) == "ustar" {
		return FormatTar
	}
	return FormatUnknown
}

func StripComponentsPath(raw string, strip int) (string, bool) {
	raw = strings.ReplaceAll(raw, "\\", "/")
	var segs []string
	for _, s := range strings.Split(raw, "/") {
		if s == "" || s == "." || s == ".." {
			continue
		}
		segs = append(segs, s)
	}
	if strip >= len(segs) {
		return "", false
	}
	return strings.Join(segs[strip:], "/"), true
}

func UnpackZipIntoMount(fs *MemFS, data []byte, strip int) error {
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return fmt.Errorf("open zip: %w", err)
	}
	for _, f := range zr.File {
		rel, ok := StripComponentsPath(f.Name, strip)
		if !ok {
			continue
		}
		unixMode := (f.ExternalAttrs >> 16) & 0o177777
		var mode uint32
		if unixMode != 0 {
			mode = unixMode & 0o7777
		} else {
			mode = uint32(f.Mode().Perm())
		}
		mtime := f.Modified.UnixNano()
		if f.FileInfo().IsDir() || (unixMode&0o170000) == 0o040000 {
			fs.InsertDir(rel, mode, mtime)
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return fmt.Errorf("open zip entry %q: %w", f.Name, err)
		}
		body, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			return fmt.Errorf("read zip entry %q: %w", f.Name, err)
		}
		if f.Mode()&0o170000 == 0o120000 || (unixMode&0o170000) == 0o120000 {
			fs.InsertSymlink(rel, string(body), 0o777, mtime)
			continue
		}
		fs.InsertFileOwned(rel, body, mode, mtime)
	}
	return nil
}

func UnpackTarReaderIntoMount(fs *MemFS, r io.Reader, strip int) error {
	tr := tar.NewReader(r)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read tar entry: %w", err)
		}
		rel, ok := StripComponentsPath(hdr.Name, strip)
		if !ok {
			continue
		}
		mode := uint32(hdr.Mode & 0o7777)
		mtime := hdr.ModTime.UnixNano()
		switch hdr.Typeflag {
		case tar.TypeDir:
			fs.InsertDir(rel, mode, mtime)
		case tar.TypeSymlink:
			fs.InsertSymlink(rel, hdr.Linkname, 0o777, mtime)
		case tar.TypeLink:
			targetRel, tok := StripComponentsPath(hdr.Linkname, strip)
			if tok {
				if node, errno := fs.Resolve(targetRel, true); errno == 0 && node.Kind == NodeFile {
					fs.InsertFile(rel, node.Data, node.Mode, mtime)
					continue
				}
			}
			fs.InsertSymlink(rel, hdr.Linkname, 0o777, mtime)
		case tar.TypeReg, tar.TypeRegA:
			body, err := io.ReadAll(tr)
			if err != nil {
				return fmt.Errorf("read tar file %q: %w", hdr.Name, err)
			}
			fs.InsertFileOwned(rel, body, mode, mtime)
		}
	}
}

func UnpackArchiveFileIntoMount(fs *MemFS, filePath string, strip int) error {
	f, err := os.Open(filePath)
	if err != nil {
		return err
	}
	defer f.Close()

	var magic [263]byte
	n, _ := io.ReadFull(f, magic[:])
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	br := bufio.NewReaderSize(f, 2*1024*1024)
	switch DetectFormat(magic[:n]) {
	case FormatZip:
		data, err := io.ReadAll(br)
		if err != nil {
			return err
		}
		return UnpackZipIntoMount(fs, data, strip)
	case FormatTar:
		return UnpackTarReaderIntoMount(fs, br, strip)
	case FormatGzip:
		gr, err := gzip.NewReader(br)
		if err != nil {
			return fmt.Errorf("open gzip: %w", err)
		}
		defer gr.Close()
		gr.Multistream(true)
		return UnpackTarReaderIntoMount(fs, gr, strip)
	case FormatXZ:
		xr, err := xz.NewReader(br)
		if err != nil {
			return fmt.Errorf("open xz: %w", err)
		}
		return UnpackTarReaderIntoMount(fs, xr, strip)
	case FormatZstd:
		zr, err := zstd.NewReader(br)
		if err != nil {
			return fmt.Errorf("open zstd: %w", err)
		}
		defer zr.Close()
		return UnpackTarReaderIntoMount(fs, zr, strip)
	case FormatBzip2:
		return UnpackTarReaderIntoMount(fs, bzip2.NewReader(br), strip)
	default:
		return fmt.Errorf("unsupported or unrecognized archive format: %s", filePath)
	}
}

func UnpackArchiveIntoMount(fs *MemFS, data []byte, strip int) error {
	switch DetectFormat(data) {
	case FormatZip:
		return UnpackZipIntoMount(fs, data, strip)
	case FormatTar:
		return UnpackTarReaderIntoMount(fs, bytes.NewReader(data), strip)
	case FormatGzip:
		// Alpine APK files are concatenated gzip streams; klauspost/compress or
		// stdlib gzip.Multistream(true) handles both single and multi-member streams.
		gr, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("open gzip: %w", err)
		}
		defer gr.Close()
		gr.Multistream(true)
		return UnpackTarReaderIntoMount(fs, gr, strip)
	case FormatXZ:
		xr, err := xz.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("open xz: %w", err)
		}
		return UnpackTarReaderIntoMount(fs, xr, strip)
	case FormatZstd:
		zr, err := zstd.NewReader(bytes.NewReader(data))
		if err != nil {
			return fmt.Errorf("open zstd: %w", err)
		}
		defer zr.Close()
		return UnpackTarReaderIntoMount(fs, zr, strip)
	case FormatBzip2:
		return UnpackTarReaderIntoMount(fs, bzip2.NewReader(bytes.NewReader(data)), strip)
	default:
		return fmt.Errorf("unsupported or unrecognized archive format (%d bytes)", len(data))
	}
}
