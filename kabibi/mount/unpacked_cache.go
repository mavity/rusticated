package mount

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"bytes"
	"compress/bzip2"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

const unpackedIndexVersion = 1

type unpackedEntry struct {
	Rel     string `json:"p"`
	Kind    uint8  `json:"k"` // 1=file, 2=dir, 3=symlink
	Mode    uint32 `json:"m"`
	Size    int64  `json:"s,omitempty"`
	MtimeNS int64  `json:"t,omitempty"`
	Target  string `json:"l,omitempty"`
}

type unpackedIndex struct {
	Version int             `json:"v"`
	Stamp   string          `json:"stamp"`
	Entries []unpackedEntry `json:"entries"`
}

func computeArchivesStamp(archiveDir string) (string, []string, error) {
	entries, err := os.ReadDir(archiveDir)
	if err != nil {
		return "", nil, err
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() || strings.HasSuffix(e.Name(), ".sha256") || strings.HasSuffix(e.Name(), ".tmp") {
			continue
		}
		names = append(names, e.Name())
	}
	sort.Strings(names)
	var b strings.Builder
	paths := make([]string, 0, len(names))
	for i, name := range names {
		p := filepath.Join(archiveDir, name)
		info, serr := os.Stat(p)
		if serr != nil {
			continue
		}
		if i > 0 {
			b.WriteByte('|')
		}
		b.WriteString(name)
		b.WriteByte(':')
		b.WriteString(strconv.FormatInt(info.Size(), 10))
		paths = append(paths, p)
	}
	return b.String(), paths, nil
}

func populateMemFSFromUnpackedIndex(fs *MemFS, unpackedDir string, entries []unpackedEntry) {
	for _, e := range entries {
		switch e.Kind {
		case 2:
			fs.InsertDir(e.Rel, e.Mode, e.MtimeNS)
		case 3:
			fs.InsertSymlink(e.Rel, e.Target, e.Mode, e.MtimeNS)
		default:
			diskPath := filepath.Join(unpackedDir, filepath.FromSlash(e.Rel))
			fs.InsertDiskFile(e.Rel, diskPath, e.Size, e.Mode, e.MtimeNS)
		}
	}
}

// LoadOrBuildUnpackedToolchainCache serves cached toolchain archives from a
// persistent disk-backed unpacked directory (<cacheBase>/<name>.unpacked/) with
// a JSON metadata index (.index.json). On a warm hit, archives are never
// re-decompressed and regular file contents are streamed from disk on demand
// instead of occupying the in-memory WASM heap.
func LoadOrBuildUnpackedToolchainCache(cacheBase, name string, strip int, fs *MemFS) (int, error) {
	archiveDir := filepath.Join(cacheBase, name)
	stamp, files, err := computeArchivesStamp(archiveDir)
	if err != nil || len(files) == 0 {
		return 0, err
	}

	unpackedDir := filepath.Join(cacheBase, name+".unpacked")
	indexPath := filepath.Join(unpackedDir, ".index.json")

	if raw, rerr := os.ReadFile(indexPath); rerr == nil {
		var idx unpackedIndex
		if json.Unmarshal(raw, &idx) == nil &&
			idx.Version == unpackedIndexVersion &&
			idx.Stamp == stamp &&
			len(idx.Entries) > 0 {
			populateMemFSFromUnpackedIndex(fs, unpackedDir, idx.Entries)
			return len(files), nil
		}
	}

	if err := os.MkdirAll(unpackedDir, 0o755); err != nil {
		// Fall back to in-memory unpack if the cache directory is read-only.
		return unpackFilesInMemory(files, strip, fs)
	}

	entryMap := make(map[string]unpackedEntry, 512)
	for _, ap := range files {
		if err := unpackArchiveToDisk(ap, unpackedDir, strip, entryMap); err != nil {
			return 0, fmt.Errorf("unpack cached %s: %w", filepath.Base(ap), err)
		}
	}

	entries := make([]unpackedEntry, 0, len(entryMap))
	for _, e := range entryMap {
		entries = append(entries, e)
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].Kind != entries[j].Kind {
			// Insert directories before files/symlinks.
			order := func(k uint8) int {
				if k == 2 {
					return 0
				}
				return int(k)
			}
			return order(entries[i].Kind) < order(entries[j].Kind)
		}
		return entries[i].Rel < entries[j].Rel
	})

	idx := unpackedIndex{
		Version: unpackedIndexVersion,
		Stamp:   stamp,
		Entries: entries,
	}
	if enc, merr := json.Marshal(idx); merr == nil {
		tmp := indexPath + ".tmp"
		if os.WriteFile(tmp, enc, 0o644) == nil {
			_ = os.Rename(tmp, indexPath)
		}
	}

	populateMemFSFromUnpackedIndex(fs, unpackedDir, entries)
	return len(files), nil
}

func unpackFilesInMemory(files []string, strip int, fs *MemFS) (int, error) {
	count := 0
	for _, ap := range files {
		if err := UnpackArchiveFileIntoMount(fs, ap, strip); err != nil {
			return count, fmt.Errorf("unpack cached %s: %w", filepath.Base(ap), err)
		}
		count++
	}
	return count, nil
}

func unpackArchiveToDisk(filePath, unpackedDir string, strip int, entryMap map[string]unpackedEntry) error {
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
		return unpackZipToDisk(data, unpackedDir, strip, entryMap)
	case FormatTar:
		return unpackTarToDisk(br, unpackedDir, strip, entryMap)
	case FormatGzip:
		gr, err := gzip.NewReader(br)
		if err != nil {
			return fmt.Errorf("open gzip: %w", err)
		}
		defer gr.Close()
		gr.Multistream(true)
		return unpackTarToDisk(gr, unpackedDir, strip, entryMap)
	case FormatXZ:
		xr, err := xz.NewReader(br)
		if err != nil {
			return fmt.Errorf("open xz: %w", err)
		}
		return unpackTarToDisk(xr, unpackedDir, strip, entryMap)
	case FormatZstd:
		zr, err := zstd.NewReader(br)
		if err != nil {
			return fmt.Errorf("open zstd: %w", err)
		}
		defer zr.Close()
		return unpackTarToDisk(zr, unpackedDir, strip, entryMap)
	case FormatBzip2:
		return unpackTarToDisk(bzip2.NewReader(br), unpackedDir, strip, entryMap)
	default:
		return fmt.Errorf("unsupported or unrecognized archive format: %s", filePath)
	}
}

func writeStreamToDisk(dstPath string, r io.Reader) (int64, error) {
	if err := os.MkdirAll(filepath.Dir(dstPath), 0o755); err != nil {
		return 0, err
	}
	out, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return 0, err
	}
	bw := bufio.NewWriterSize(out, 256*1024)
	n, cerr := io.Copy(bw, r)
	ferr := bw.Flush()
	clErr := out.Close()
	if cerr != nil {
		return n, cerr
	}
	if ferr != nil {
		return n, ferr
	}
	return n, clErr
}

func unpackTarToDisk(r io.Reader, unpackedDir string, strip int, entryMap map[string]unpackedEntry) error {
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
		if !ok || rel == "" {
			continue
		}
		mode := uint32(hdr.Mode & 0o7777)
		mtime := hdr.ModTime.UnixNano()
		switch hdr.Typeflag {
		case tar.TypeDir:
			if mode == 0 {
				mode = 0o755
			}
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 2, Mode: mode, MtimeNS: mtime}
		case tar.TypeSymlink:
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 3, Mode: 0o777, MtimeNS: mtime, Target: hdr.Linkname}
		case tar.TypeLink:
			targetRel, tok := StripComponentsPath(hdr.Linkname, strip)
			if tok {
				srcPath := filepath.Join(unpackedDir, filepath.FromSlash(targetRel))
				if sf, serr := os.Open(srcPath); serr == nil {
					dstPath := filepath.Join(unpackedDir, filepath.FromSlash(rel))
					sz, werr := writeStreamToDisk(dstPath, sf)
					_ = sf.Close()
					if werr == nil {
						if mode == 0 {
							mode = 0o644
						}
						entryMap[rel] = unpackedEntry{Rel: rel, Kind: 1, Mode: mode, Size: sz, MtimeNS: mtime}
						continue
					}
				}
			}
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 3, Mode: 0o777, MtimeNS: mtime, Target: hdr.Linkname}
		case tar.TypeReg, tar.TypeRegA:
			dstPath := filepath.Join(unpackedDir, filepath.FromSlash(rel))
			sz, werr := writeStreamToDisk(dstPath, tr)
			if werr != nil {
				return fmt.Errorf("extract %q: %w", hdr.Name, werr)
			}
			if mode == 0 {
				mode = 0o644
			}
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 1, Mode: mode, Size: sz, MtimeNS: mtime}
		}
	}
}

func unpackZipToDisk(data []byte, unpackedDir string, strip int, entryMap map[string]unpackedEntry) error {
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return fmt.Errorf("open zip: %w", err)
	}
	for _, f := range zr.File {
		rel, ok := StripComponentsPath(f.Name, strip)
		if !ok || rel == "" {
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
			if mode == 0 {
				mode = 0o755
			}
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 2, Mode: mode, MtimeNS: mtime}
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return fmt.Errorf("open zip entry %q: %w", f.Name, err)
		}
		if f.Mode()&0o170000 == 0o120000 || (unixMode&0o170000) == 0o120000 {
			body, rerr := io.ReadAll(rc)
			_ = rc.Close()
			if rerr != nil {
				return rerr
			}
			entryMap[rel] = unpackedEntry{Rel: rel, Kind: 3, Mode: 0o777, MtimeNS: mtime, Target: string(body)}
			continue
		}
		dstPath := filepath.Join(unpackedDir, filepath.FromSlash(rel))
		sz, werr := writeStreamToDisk(dstPath, rc)
		_ = rc.Close()
		if werr != nil {
			return fmt.Errorf("extract zip entry %q: %w", f.Name, werr)
		}
		if mode == 0 {
			mode = 0o644
		}
		entryMap[rel] = unpackedEntry{Rel: rel, Kind: 1, Mode: mode, Size: sz, MtimeNS: mtime}
	}
	return nil
}
