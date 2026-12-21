package browser

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/mavity/rusticated/kabibi/usermount"
)

type fakeDirRPC struct {
	files map[string][]byte
	fids  map[uint64]string
	next  uint64
}

func newFakeDirRPC() *fakeDirRPC {
	return &fakeDirRPC{
		files: map[string][]byte{"note.txt": []byte("hello")},
		fids:  make(map[uint64]string),
		next:  1,
	}
}

func (f *fakeDirRPC) Call(_ string, op string, args map[string]any) ([]byte, error) {
	switch op {
	case "stat":
		p := args["path"].(string)
		if p == "" {
			return json.Marshal(map[string]any{"kind": usermount.StatKindDir, "mode": 0o040755, "size": 0, "mtimeMs": 1000})
		}
		data, ok := f.files[p]
		if !ok {
			return json.Marshal(map[string]any{"errno": usermount.ErrNoEnt})
		}
		return json.Marshal(map[string]any{"kind": usermount.StatKindFile, "mode": 0o100644, "size": len(data), "mtimeMs": 2000})
	case "open":
		p := args["path"].(string)
		fid := f.next
		f.next++
		f.fids[fid] = p
		if p == "" {
			return json.Marshal(map[string]any{"fid": fid, "kind": usermount.StatKindDir})
		}
		if _, ok := f.files[p]; !ok {
			f.files[p] = nil
		}
		return json.Marshal(map[string]any{"fid": fid, "kind": usermount.StatKindFile})
	case "read":
		fid := uint64(args["fid"].(uint64))
		off := int(args["offset"].(uint64))
		data := f.files[f.fids[fid]]
		if off >= len(data) {
			return json.Marshal(map[string]any{"data": ""})
		}
		return json.Marshal(map[string]any{"data": base64.StdEncoding.EncodeToString(data[off:])})
	case "write":
		fid := uint64(args["fid"].(uint64))
		data, _ := base64.StdEncoding.DecodeString(args["data"].(string))
		f.files[f.fids[fid]] = data
		return json.Marshal(map[string]any{"written": len(data)})
	case "readdir":
		var ents []map[string]any
		for name := range f.files {
			ents = append(ents, map[string]any{"kind": usermount.StatKindFile, "name": name})
		}
		return json.Marshal(map[string]any{"entries": ents})
	case "truncate":
		fid := uint64(args["fid"].(uint64))
		sz := int(args["size"].(uint64))
		cur := f.files[f.fids[fid]]
		if sz < len(cur) {
			cur = cur[:sz]
		}
		f.files[f.fids[fid]] = cur
		return json.Marshal(map[string]any{"errno": 0})
	case "mkdir", "remove":
		return json.Marshal(map[string]any{"errno": 0})
	case "rename":
		oldP, newP := args["oldPath"].(string), args["newPath"].(string)
		f.files[newP] = f.files[oldP]
		delete(f.files, oldP)
		return json.Marshal(map[string]any{"errno": 0})
	case "close":
		delete(f.fids, uint64(args["fid"].(uint64)))
		return json.Marshal(map[string]any{"errno": 0})
	default:
		return json.Marshal(map[string]any{"errno": usermount.ErrUnsupported})
	}
}

func TestBrowserDirFSRoundTrip(t *testing.T) {
	rpc := newFakeDirRPC()
	fs := NewBrowserDirFS("dir-1", rpc)

	st, errno := fs.Stat("note.txt", 0)
	if errno != 0 || st.Size != 5 || st.Kind != usermount.StatKindFile {
		t.Fatalf("Stat = (%+v, %d)", st, errno)
	}
	if _, errno := fs.ReadLink("note.txt"); errno != usermount.ErrUnsupported {
		t.Fatalf("ReadLink errno = %d, want ErrUnsupported", errno)
	}

	fid, kind, errno := fs.Open("note.txt", 2)
	if errno != 0 || kind != usermount.StatKindFile {
		t.Fatalf("Open = (%d, %d, %d)", fid, kind, errno)
	}
	data, errno := fs.Read(fid, 0, 16)
	if errno != 0 || string(data) != "hello" {
		t.Fatalf("Read = (%q, %d)", string(data), errno)
	}
	n, errno := fs.Write(fid, 0, []byte("updated"))
	if errno != 0 || n != 7 {
		t.Fatalf("Write = (%d, %d)", n, errno)
	}
	if errno := fs.Truncate(fid, 3); errno != 0 {
		t.Fatalf("Truncate errno = %d", errno)
	}
	data, errno = fs.Read(fid, 0, 16)
	if errno != 0 || string(data) != "upd" {
		t.Fatalf("Read after truncate = (%q, %d)", string(data), errno)
	}
	fs.Close(fid)

	if errno := fs.Rename("note.txt", "renamed.txt"); errno != 0 {
		t.Fatalf("Rename errno = %d", errno)
	}
	if _, errno := fs.Stat("renamed.txt", 0); errno != 0 {
		t.Fatalf("Stat(renamed.txt) errno = %d", errno)
	}

	expr, err := buildMountRPCExpr("dir-1", "read", map[string]any{"fid": 1})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(expr, "Promise.resolve(") || !strings.HasSuffix(expr, ").then(JSON.stringify)") {
		t.Fatalf("buildMountRPCExpr must await async mountedDirOp before JSON.stringify, got: %s", expr)
	}
}
