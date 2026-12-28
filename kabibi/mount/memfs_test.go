package mount

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/mavity/rusticated/kabibi/usermount"
)

func TestMemFSOverlaySymlinksUniqueInodeAndROFS(t *testing.T) {
	fs := NewMemFS()
	fs.InsertFile("bin/go", []byte("GO-ELF"), 0o755, 100)
	fs.InsertSymlink("bin/go-link", "go", 0o777, 100)
	fs.InsertFile("lib/libc.so", []byte("MUSL"), 0o755, 100)
	fs.InsertFile("lib/libgcc.so", []byte("GCC"), 0o755, 100)

	// Symlink resolves on stat with follow=true and returns target on readlink.
	st, errno := fs.Stat("bin/go-link", 0)
	if errno != 0 || st.Kind != usermount.StatKindFile || st.Size != 6 {
		t.Fatalf("Stat(go-link) = (%+v, %d)", st, errno)
	}
	target, errno := fs.ReadLink("bin/go-link")
	if errno != 0 || target != "go" {
		t.Fatalf("ReadLink(go-link) = (%q, %d)", target, errno)
	}

	// Unique (dev, ino) for distinct .so files (musl dlopen requirement).
	st1, _ := fs.Stat("lib/libc.so", 0)
	st2, _ := fs.Stat("lib/libgcc.so", 0)
	if st1.Dev != st2.Dev || st1.Ino == st2.Ino {
		t.Fatalf("expected same dev and unique ino: %+v vs %+v", st1, st2)
	}

	// Symlink cycle returns ErrLoop.
	fs.InsertSymlink("loop/a", "b", 0o777, 0)
	fs.InsertSymlink("loop/b", "a", 0o777, 0)
	if _, errno := fs.Stat("loop/a", 0); errno != usermount.ErrLoop {
		t.Fatalf("Stat(loop/a) errno = %d, want ErrLoop", errno)
	}

	// Read-only enforcement.
	if errno := fs.Mkdir("new", 0o755); errno != usermount.ErrROFS {
		t.Fatalf("Mkdir errno = %d, want ErrROFS", errno)
	}
	if _, errno := fs.Write(1, 0, []byte("x")); errno != usermount.ErrROFS {
		t.Fatalf("Write errno = %d, want ErrROFS", errno)
	}
	if errno := fs.Remove("bin/go", 0); errno != usermount.ErrROFS {
		t.Fatalf("Remove errno = %d, want ErrROFS", errno)
	}
}

func TestMemFSLazyLoadSkipsSoProbesAndTriggersOnOpen(t *testing.T) {
	fs := NewMemFS()
	loads := 0
	fs.InsertShallowNode("bin/tool", NodeFile, 0o755, 12, 0, "")
	fs.LazyLoad = func(rel string) error {
		loads++
		fs.InsertFile("bin/tool", []byte("REAL-CONTENT"), 0o755, 0)
		return nil
	}

	// Stat returns shallow placeholder size without triggering download.
	st, errno := fs.Stat("bin/tool", 0)
	if errno != 0 || st.Size != 12 {
		t.Fatalf("Stat(bin/tool) = (%+v, %d)", st, errno)
	}
	if loads != 0 {
		t.Fatalf("Stat should not trigger lazy load, got %d", loads)
	}

	// Speculative .so open must not trigger download.
	if _, _, errno := fs.Open("lib/missing.so", 0); errno != usermount.ErrNoEnt {
		t.Fatalf("Open(missing.so) errno = %d, want ErrNoEnt", errno)
	}
	if loads != 0 {
		t.Fatalf(".so probe should not trigger lazy load, got %d", loads)
	}

	// Opening the shallow executable triggers lazy load and serves real content.
	fid, kind, errno := fs.Open("bin/tool", 0)
	if errno != 0 || kind != usermount.StatKindFile {
		t.Fatalf("Open(bin/tool) = (%d, %d, %d)", fid, kind, errno)
	}
	if loads != 1 {
		t.Fatalf("expected 1 lazy load, got %d", loads)
	}
	data, errno := fs.Read(fid, 0, 64)
	if errno != 0 || string(data) != "REAL-CONTENT" {
		t.Fatalf("Read = (%q, %d)", string(data), errno)
	}
	fs.Close(fid)
}

func TestMemFSStatLazyLoadsWithoutShallowAndLoadShallowManifestPopulates(t *testing.T) {
	// Without shallow nodes, Stat triggers LazyLoad once.
	fs := NewMemFS()
	loads := 0
	fs.LazyLoad = func(_ string) error {
		loads++
		fs.InsertFile("bin/py", []byte("PY"), 0o755, 0)
		return nil
	}
	st, errno := fs.Stat("bin/py", 0)
	if errno != 0 || st.Size != 2 || loads != 1 {
		t.Fatalf("Stat(bin/py) = (%+v, %d, loads=%d)", st, errno, loads)
	}

	// With a cached shallow manifest, Stat resolves immediately without LazyLoad.
	dir := t.TempDir()
	manifest := `{"v":2,"toolchain":"rust","mountPath":"/opt/rust","entries":[{"p":"/opt/rust/bin","k":2,"m":493},{"p":"/opt/rust/bin/rustc","k":1,"m":493,"s":72280,"t":1700000000}]}`
	if err := os.WriteFile(filepath.Join(dir, "rust.shallow.json"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}
	fs2 := NewMemFS()
	if !LoadShallowManifest(dir, "rust", "/opt/rust", fs2) {
		t.Fatal("LoadShallowManifest returned false")
	}
	loads2 := 0
	fs2.LazyLoad = func(_ string) error {
		loads2++
		return nil
	}
	st2, errno2 := fs2.Stat("bin/rustc", 0)
	if errno2 != 0 || st2.Size != 72280 || loads2 != 0 {
		t.Fatalf("Stat(bin/rustc) = (%+v, %d, loads=%d)", st2, errno2, loads2)
	}
}
