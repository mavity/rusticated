package usermount

import (
	"encoding/binary"
	"testing"
)

type stubFS struct {
	statFn     func(string, uint32) (Stat, uint32)
	openFn     func(string, uint32) (uint64, uint32, uint32)
	readFn     func(uint64, uint64, uint32) ([]byte, uint32)
	readdirFn  func(uint64) ([]DirEntry, uint32)
	readlinkFn func(string) (string, uint32)
	writeFn    func(uint64, uint64, []byte) (uint64, uint32)
	mkdirFn    func(string, uint32) uint32
	removeFn   func(string, uint32) uint32
	renameFn   func(string, string) uint32
	closedFIDs []uint64
}

func (s *stubFS) Stat(p string, f uint32) (Stat, uint32) {
	if s.statFn != nil {
		return s.statFn(p, f)
	}
	return Stat{}, ErrNoEnt
}
func (s *stubFS) Open(p string, f uint32) (uint64, uint32, uint32) {
	if s.openFn != nil {
		return s.openFn(p, f)
	}
	return 0, 0, ErrNoEnt
}
func (s *stubFS) Read(fid, off uint64, n uint32) ([]byte, uint32) {
	if s.readFn != nil {
		return s.readFn(fid, off, n)
	}
	return nil, ErrBadF
}
func (s *stubFS) ReadDir(fid uint64) ([]DirEntry, uint32) {
	if s.readdirFn != nil {
		return s.readdirFn(fid)
	}
	return nil, ErrNotDir
}
func (s *stubFS) ReadLink(p string) (string, uint32) {
	if s.readlinkFn != nil {
		return s.readlinkFn(p)
	}
	return "", ErrInvalid
}
func (s *stubFS) Write(fid, off uint64, d []byte) (uint64, uint32) {
	if s.writeFn != nil {
		return s.writeFn(fid, off, d)
	}
	return 0, ErrROFS
}
func (s *stubFS) Truncate(uint64, uint64) uint32 { return 0 }
func (s *stubFS) Mkdir(p string, m uint32) uint32 {
	if s.mkdirFn != nil {
		return s.mkdirFn(p, m)
	}
	return 0
}
func (s *stubFS) Remove(p string, f uint32) uint32 {
	if s.removeFn != nil {
		return s.removeFn(p, f)
	}
	return 0
}
func (s *stubFS) Rename(o, n string) uint32 {
	if s.renameFn != nil {
		return s.renameFn(o, n)
	}
	return 0
}
func (s *stubFS) Close(fid uint64) { s.closedFIDs = append(s.closedFIDs, fid) }

func encodeReq(reqID, fid, offset uint64, flags, maxLen uint32, op uint8, payload []byte) []byte {
	out := make([]byte, RequestHeaderSize+len(payload))
	binary.LittleEndian.PutUint64(out[0:8], reqID)
	binary.LittleEndian.PutUint64(out[8:16], fid)
	binary.LittleEndian.PutUint64(out[16:24], offset)
	binary.LittleEndian.PutUint32(out[24:28], flags)
	binary.LittleEndian.PutUint32(out[28:32], maxLen)
	binary.LittleEndian.PutUint32(out[32:36], uint32(len(payload)))
	out[36] = op
	copy(out[RequestHeaderSize:], payload)
	return out
}

func TestHandleRequestReadOnlyAndOps(t *testing.T) {
	fs := &stubFS{
		statFn: func(p string, _ uint32) (Stat, uint32) {
			if p != "hello.txt" {
				return Stat{}, ErrNoEnt
			}
			return Stat{Kind: StatKindFile, Mode: 0o644, Size: 5}, 0
		},
		openFn: func(p string, _ uint32) (uint64, uint32, uint32) {
			return 42, StatKindFile, 0
		},
		readFn: func(fid, off uint64, n uint32) ([]byte, uint32) {
			if fid != 42 {
				return nil, ErrBadF
			}
			return []byte("hello world"), 0
		},
		readdirFn: func(uint64) ([]DirEntry, uint32) {
			return []DirEntry{
				{Kind: StatKindFile, Name: "a"},
				{Kind: StatKindDir, Name: "b"},
			}, 0
		},
	}

	req, err := DecodeRequest(encodeReq(1, 0, 0, 0, AbiStatSize, OpStat, []byte("hello.txt")))
	if err != nil {
		t.Fatal(err)
	}
	rep := HandleRequest(fs, req, true)
	if gotErr := binary.LittleEndian.Uint32(rep[16:20]); gotErr != 0 {
		t.Fatalf("stat errno = %d, want 0", gotErr)
	}
	if gotLen := binary.LittleEndian.Uint32(rep[20:24]); gotLen != AbiStatSize {
		t.Fatalf("stat len = %d, want %d", gotLen, AbiStatSize)
	}
	if gotSize := binary.LittleEndian.Uint64(rep[ReplyHeaderSize+16 : ReplyHeaderSize+24]); gotSize != 5 {
		t.Fatalf("stat size = %d, want 5", gotSize)
	}

	req, _ = DecodeRequest(encodeReq(2, 42, 0, 0, 5, OpRead, nil))
	rep = HandleRequest(fs, req, true)
	if string(rep[ReplyHeaderSize:]) != "hello" {
		t.Fatalf("read = %q, want %q", string(rep[ReplyHeaderSize:]), "hello")
	}

	req, _ = DecodeRequest(encodeReq(3, 1, 0, 0, 64, OpReaddir, nil))
	rep = HandleRequest(fs, req, true)
	if next := binary.LittleEndian.Uint64(rep[8:16]); next != 2 {
		t.Fatalf("readdir next = %d, want 2", next)
	}
	wantDir := []byte{byte(StatKindFile), 'a', 0, byte(StatKindDir), 'b', 0}
	if string(rep[ReplyHeaderSize:]) != string(wantDir) {
		t.Fatalf("readdir bytes = %v, want %v", rep[ReplyHeaderSize:], wantDir)
	}

	req, _ = DecodeRequest(encodeReq(4, 42, 0, 0, 3, OpWrite, []byte("abc")))
	rep = HandleRequest(fs, req, true)
	if gotErr := binary.LittleEndian.Uint32(rep[16:20]); gotErr != ErrROFS {
		t.Fatalf("write errno = %d, want %d", gotErr, ErrROFS)
	}

	req, _ = DecodeRequest(encodeReq(5, 42, 0, 0, 0, OpClose, nil))
	if rep := HandleRequest(fs, req, true); rep != nil {
		t.Fatalf("close reply = %v, want nil", rep)
	}
	if len(fs.closedFIDs) != 1 || fs.closedFIDs[0] != 42 {
		t.Fatalf("closedFIDs = %v, want [42]", fs.closedFIDs)
	}
}

func TestHandleRequestRenamePayload(t *testing.T) {
	var gotOld, gotNew string
	fs := &stubFS{
		renameFn: func(o, n string) uint32 {
			gotOld, gotNew = o, n
			return 0
		},
	}
	payload := make([]byte, 4+3+3)
	binary.LittleEndian.PutUint32(payload[0:4], 3)
	copy(payload[4:7], "foo")
	copy(payload[7:10], "bar")

	req, err := DecodeRequest(encodeReq(9, 0, 0, 0, 0, OpRename, payload))
	if err != nil {
		t.Fatal(err)
	}
	rep := HandleRequest(fs, req, false)
	if gotErr := binary.LittleEndian.Uint32(rep[16:20]); gotErr != 0 {
		t.Fatalf("rename errno = %d, want 0", gotErr)
	}
	if gotOld != "foo" || gotNew != "bar" {
		t.Fatalf("rename(%q, %q), want (foo, bar)", gotOld, gotNew)
	}
}
