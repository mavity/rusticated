package browser

import (
	"encoding/base64"
	"encoding/json"
	"strconv"
	"sync"

	"github.com/mavity/rusticated/kabibi/usermount"
)

// DirRPC executes a single File System Access API operation against a JS-owned
// directory handle identified by id. The JS side owns only picker and handle access.
type DirRPC interface {
	Call(dirID, op string, args map[string]any) ([]byte, error)
}

type dirStatResp struct {
	Kind    uint32 `json:"kind"`
	Mode    uint32 `json:"mode"`
	Size    uint64 `json:"size"`
	MtimeMS int64  `json:"mtimeMs"`
	Errno   uint32 `json:"errno"`
}

type dirOpenResp struct {
	FID   uint64 `json:"fid"`
	Kind  uint32 `json:"kind"`
	Errno uint32 `json:"errno"`
}

type dirReadResp struct {
	DataB64 string `json:"data"`
	Errno   uint32 `json:"errno"`
}

type dirWriteResp struct {
	Written uint64 `json:"written"`
	Errno   uint32 `json:"errno"`
}

type dirListResp struct {
	Entries []struct {
		Kind uint32 `json:"kind"`
		Name string `json:"name"`
	} `json:"entries"`
	Errno uint32 `json:"errno"`
}

type dirErrnoResp struct {
	Errno uint32 `json:"errno"`
}

// BrowserDirFS implements usermount.FS on top of a JS-owned File System Access API
// directory handle so Go owns mount lifecycle and VFS semantics.
type BrowserDirFS struct {
	dirID string
	rpc   DirRPC
}

func NewBrowserDirFS(dirID string, rpc DirRPC) *BrowserDirFS {
	return &BrowserDirFS{dirID: dirID, rpc: rpc}
}

func (b *BrowserDirFS) Stat(relPath string, flags uint32) (usermount.Stat, uint32) {
	raw, err := b.rpc.Call(b.dirID, "stat", map[string]any{"path": relPath, "flags": flags})
	if err != nil {
		return usermount.Stat{}, usermount.ErrIO
	}
	var resp dirStatResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return usermount.Stat{}, usermount.ErrIO
	}
	if resp.Errno != 0 {
		return usermount.Stat{}, resp.Errno
	}
	mode := resp.Mode
	if mode == 0 {
		if resp.Kind == usermount.StatKindDir {
			mode = 0o040755
		} else {
			mode = 0o100644
		}
	}
	mtimeNS := resp.MtimeMS * 1_000_000
	return usermount.Stat{
		Kind:      resp.Kind,
		Mode:      mode,
		Size:      resp.Size,
		MtimeNS:   mtimeNS,
		AtimeNS:   mtimeNS,
		CtimeNS:   mtimeNS,
		Nlink:     1,
		Blksize:   4096,
		Blocks:    int64((resp.Size + 511) / 512),
		ValidMask: usermount.StatValidMtime | usermount.StatValidNlink | usermount.StatValidBlksize,
	}, 0
}

func (b *BrowserDirFS) Open(relPath string, flags uint32) (uint64, uint32, uint32) {
	raw, err := b.rpc.Call(b.dirID, "open", map[string]any{"path": relPath, "flags": flags})
	if err != nil {
		return 0, 0, usermount.ErrIO
	}
	var resp dirOpenResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return 0, 0, usermount.ErrIO
	}
	return resp.FID, resp.Kind, resp.Errno
}

func (b *BrowserDirFS) Read(fid, offset uint64, maxLen uint32) ([]byte, uint32) {
	raw, err := b.rpc.Call(b.dirID, "read", map[string]any{"fid": fid, "offset": offset, "maxLen": maxLen})
	if err != nil {
		return nil, usermount.ErrIO
	}
	var resp dirReadResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, usermount.ErrIO
	}
	if resp.Errno != 0 {
		return nil, resp.Errno
	}
	if resp.DataB64 == "" {
		return nil, 0
	}
	data, err := base64.StdEncoding.DecodeString(resp.DataB64)
	if err != nil {
		return nil, usermount.ErrIO
	}
	return data, 0
}

func (b *BrowserDirFS) Write(fid, offset uint64, data []byte) (uint64, uint32) {
	raw, err := b.rpc.Call(b.dirID, "write", map[string]any{
		"fid":    fid,
		"offset": offset,
		"data":   base64.StdEncoding.EncodeToString(data),
	})
	if err != nil {
		return 0, usermount.ErrIO
	}
	var resp dirWriteResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return 0, usermount.ErrIO
	}
	return resp.Written, resp.Errno
}

func (b *BrowserDirFS) ReadDir(fid uint64) ([]usermount.DirEntry, uint32) {
	raw, err := b.rpc.Call(b.dirID, "readdir", map[string]any{"fid": fid})
	if err != nil {
		return nil, usermount.ErrIO
	}
	var resp dirListResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, usermount.ErrIO
	}
	if resp.Errno != 0 {
		return nil, resp.Errno
	}
	out := make([]usermount.DirEntry, 0, len(resp.Entries))
	for _, e := range resp.Entries {
		out = append(out, usermount.DirEntry{Kind: e.Kind, Name: e.Name})
	}
	return out, 0
}

func (b *BrowserDirFS) ReadLink(string) (string, uint32) {
	// Browser File System Access API does not expose symbolic links.
	return "", usermount.ErrUnsupported
}

func (b *BrowserDirFS) Truncate(fid, size uint64) uint32 {
	raw, err := b.rpc.Call(b.dirID, "truncate", map[string]any{"fid": fid, "size": size})
	if err != nil {
		return usermount.ErrIO
	}
	var resp dirErrnoResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return usermount.ErrIO
	}
	return resp.Errno
}

func (b *BrowserDirFS) Mkdir(relPath string, mode uint32) uint32 {
	raw, err := b.rpc.Call(b.dirID, "mkdir", map[string]any{"path": relPath, "mode": mode})
	if err != nil {
		return usermount.ErrIO
	}
	var resp dirErrnoResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return usermount.ErrIO
	}
	return resp.Errno
}

func (b *BrowserDirFS) Remove(relPath string, flags uint32) uint32 {
	raw, err := b.rpc.Call(b.dirID, "remove", map[string]any{"path": relPath, "flags": flags})
	if err != nil {
		return usermount.ErrIO
	}
	var resp dirErrnoResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return usermount.ErrIO
	}
	return resp.Errno
}

func (b *BrowserDirFS) Rename(oldRel, newRel string) uint32 {
	raw, err := b.rpc.Call(b.dirID, "rename", map[string]any{"oldPath": oldRel, "newPath": newRel})
	if err != nil {
		return usermount.ErrIO
	}
	var resp dirErrnoResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return usermount.ErrIO
	}
	return resp.Errno
}

func (b *BrowserDirFS) Close(fid uint64) {
	_, _ = b.rpc.Call(b.dirID, "close", map[string]any{"fid": fid})
}

var (
	activeMountsMu sync.Mutex
	activeMounts   []*usermount.Mount
)

func registerActiveMount(m *usermount.Mount) {
	activeMountsMu.Lock()
	activeMounts = append(activeMounts, m)
	activeMountsMu.Unlock()
}

// CloseMounts unmounts all active browser directory mounts cleanly.
func CloseMounts() {
	activeMountsMu.Lock()
	list := activeMounts
	activeMounts = nil
	activeMountsMu.Unlock()
	for _, m := range list {
		_ = m.Close()
	}
}

func buildMountRPCExpr(dirID, op string, args map[string]any) (string, error) {
	payload, err := json.Marshal(args)
	if err != nil {
		return "", err
	}
	return `Promise.resolve((globalThis.MohabbatBrowser || globalThis.KabibiBrowser).mountedDirOp(` +
		strconv.Quote(dirID) + `, ` + strconv.Quote(op) + `, ` + string(payload) + `)).then(JSON.stringify)`, nil
}
