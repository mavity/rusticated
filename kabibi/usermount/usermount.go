package usermount

import (
	"encoding/binary"
	"errors"
	"fmt"
	"sync"
)

const (
	FlagReadOnly uint32 = 1 << 0

	OpStat     uint8 = 1
	OpOpen     uint8 = 2
	OpRead     uint8 = 3
	OpReaddir  uint8 = 4
	OpReadlink uint8 = 5
	OpClose    uint8 = 6
	OpWrite    uint8 = 7
	OpTruncate uint8 = 8
	OpMkdir    uint8 = 9
	OpRemove   uint8 = 10
	OpRename   uint8 = 11

	RequestHeaderSize = 40
	ReplyHeaderSize   = 24
	AbiStatSize       = 112

	StatKindUnknown uint32 = 0
	StatKindFile    uint32 = 1
	StatKindDir     uint32 = 2
	StatKindSymlink uint32 = 3

	OpenFlagCreate    uint32 = 0x40
	OpenFlagExcl      uint32 = 0x80
	OpenFlagTrunc     uint32 = 0x200
	OpenFlagAppend    uint32 = 0x400
	OpenFlagDirectory uint32 = 0x2000

	StatFlagNoFollow uint32 = 1 << 0
	RemoveFlagDir    uint32 = 0x200

	ErrAccess      uint32 = 2
	ErrBadF        uint32 = 8
	ErrCanceled    uint32 = 11
	ErrExist       uint32 = 20
	ErrInvalid     uint32 = 28
	ErrIO          uint32 = 29
	ErrIsDir       uint32 = 31
	ErrLoop        uint32 = 32
	ErrMsgSize     uint32 = 35
	ErrNoEnt       uint32 = 44
	ErrNoMem       uint32 = 48
	ErrUnsupported uint32 = 52
	ErrNotDir      uint32 = 54
	ErrNotEmpty    uint32 = 55
	ErrROFS        uint32 = 69

	StatValidUID     uint64 = 1 << 0
	StatValidGID     uint64 = 1 << 1
	StatValidAtime   uint64 = 1 << 2
	StatValidMtime   uint64 = 1 << 3
	StatValidCtime   uint64 = 1 << 4
	StatValidNlink   uint64 = 1 << 6
	StatValidInode   uint64 = 1 << 7
	StatValidDev     uint64 = 1 << 8
	StatValidBlksize uint64 = 1 << 10
	StatValidBlocks  uint64 = 1 << 11
)

// Stat mirrors Mohabbat's 112-byte AbiStat layout.
type Stat struct {
	Kind      uint32
	Mode      uint32
	UID       uint32
	GID       uint32
	Size      uint64
	MtimeNS   int64
	AtimeNS   int64
	CtimeNS   int64
	BtimeNS   int64
	Nlink     uint64
	Ino       uint64
	Dev       uint64
	Rdev      uint64
	Blksize   int64
	Blocks    int64
	ValidMask uint64
}

func (s Stat) Encode() []byte {
	out := make([]byte, AbiStatSize)
	binary.LittleEndian.PutUint32(out[0:4], s.Kind)
	binary.LittleEndian.PutUint32(out[4:8], s.Mode)
	binary.LittleEndian.PutUint32(out[8:12], s.UID)
	binary.LittleEndian.PutUint32(out[12:16], s.GID)
	binary.LittleEndian.PutUint64(out[16:24], s.Size)
	binary.LittleEndian.PutUint64(out[24:32], uint64(s.MtimeNS))
	binary.LittleEndian.PutUint64(out[32:40], uint64(s.AtimeNS))
	binary.LittleEndian.PutUint64(out[40:48], uint64(s.CtimeNS))
	binary.LittleEndian.PutUint64(out[48:56], uint64(s.BtimeNS))
	binary.LittleEndian.PutUint64(out[56:64], s.Nlink)
	binary.LittleEndian.PutUint64(out[64:72], s.Ino)
	binary.LittleEndian.PutUint64(out[72:80], s.Dev)
	binary.LittleEndian.PutUint64(out[80:88], s.Rdev)
	binary.LittleEndian.PutUint64(out[88:96], uint64(s.Blksize))
	binary.LittleEndian.PutUint64(out[96:104], uint64(s.Blocks))
	binary.LittleEndian.PutUint64(out[104:112], s.ValidMask)
	return out
}

// DirEntry represents a single entry returned by FS.ReadDir.
type DirEntry struct {
	Kind uint32
	Name string
}

// EncodeDirEntries packs entries as [kind: byte][name UTF-8][NUL] matching dir_read.
func EncodeDirEntries(entries []DirEntry, offset uint64, maxLen uint32) (data []byte, nextOffset uint64) {
	if maxLen == 0 || offset >= uint64(len(entries)) {
		return nil, offset
	}
	budget := int(maxLen)
	cur := int(offset)
	for cur < len(entries) {
		e := entries[cur]
		need := 1 + len(e.Name) + 1
		if len(data)+need > budget {
			break
		}
		data = append(data, byte(e.Kind))
		data = append(data, e.Name...)
		data = append(data, 0)
		cur++
	}
	return data, uint64(cur)
}

// Request is a decoded MountRequestHeader plus payload.
type Request struct {
	ReqID   uint64
	FID     uint64
	Offset  uint64
	Flags   uint32
	MaxLen  uint32
	Op      uint8
	Payload []byte
}

func DecodeRequest(buf []byte) (Request, error) {
	if len(buf) < RequestHeaderSize {
		return Request{}, fmt.Errorf("short mount request: %d < %d", len(buf), RequestHeaderSize)
	}
	payloadLen := binary.LittleEndian.Uint32(buf[32:36])
	if len(buf) < RequestHeaderSize+int(payloadLen) {
		return Request{}, fmt.Errorf("truncated mount request payload: %d < %d", len(buf), RequestHeaderSize+int(payloadLen))
	}
	return Request{
		ReqID:   binary.LittleEndian.Uint64(buf[0:8]),
		FID:     binary.LittleEndian.Uint64(buf[8:16]),
		Offset:  binary.LittleEndian.Uint64(buf[16:24]),
		Flags:   binary.LittleEndian.Uint32(buf[24:28]),
		MaxLen:  binary.LittleEndian.Uint32(buf[28:32]),
		Op:      buf[36],
		Payload: buf[RequestHeaderSize : RequestHeaderSize+int(payloadLen)],
	}, nil
}

// DecodeRenamePayload splits [old_len: u32 LE][old_rel][new_rel].
func DecodeRenamePayload(payload []byte) (oldPath, newPath string, err error) {
	if len(payload) < 4 {
		return "", "", errors.New("short rename payload")
	}
	oldLen := int(binary.LittleEndian.Uint32(payload[0:4]))
	if 4+oldLen > len(payload) {
		return "", "", errors.New("truncated rename payload")
	}
	return string(payload[4 : 4+oldLen]), string(payload[4+oldLen:]), nil
}

func EncodeReply(reqID uint64, errno uint32, aux uint64, payload []byte) []byte {
	return EncodeReplyInto(nil, reqID, errno, aux, payload)
}

func EncodeReplyInto(dst []byte, reqID uint64, errno uint32, aux uint64, payload []byte) []byte {
	need := ReplyHeaderSize + len(payload)
	var out []byte
	if cap(dst) >= need {
		out = dst[:need]
	} else {
		out = make([]byte, need)
	}
	binary.LittleEndian.PutUint64(out[0:8], reqID)
	binary.LittleEndian.PutUint64(out[8:16], aux)
	binary.LittleEndian.PutUint32(out[16:20], errno)
	binary.LittleEndian.PutUint32(out[20:24], uint32(len(payload)))
	copy(out[ReplyHeaderSize:], payload)
	return out
}

// FS is the userland filesystem backend served over mount_open/mount_read/mount_reply.
type FS interface {
	Stat(relPath string, flags uint32) (Stat, uint32)
	Open(relPath string, flags uint32) (fid uint64, kind uint32, errno uint32)
	Read(fid uint64, offset uint64, maxLen uint32) ([]byte, uint32)
	ReadDir(fid uint64) ([]DirEntry, uint32)
	ReadLink(relPath string) (string, uint32)
	Write(fid uint64, offset uint64, data []byte) (written uint64, errno uint32)
	Truncate(fid uint64, size uint64) uint32
	Mkdir(relPath string, mode uint32) uint32
	Remove(relPath string, flags uint32) uint32
	Rename(oldRel, newRel string) uint32
	Close(fid uint64)
}

// HandleRequest dispatches a single decoded request against fs and returns the encoded reply.
// For OpClose (fire-and-forget), returns nil.
func HandleRequest(fs FS, req Request, readonly bool) []byte {
	return HandleRequestInto(fs, req, readonly, nil)
}

func HandleRequestInto(fs FS, req Request, readonly bool, scratch *[]byte) []byte {
	var dst []byte
	if scratch != nil {
		dst = *scratch
	}
	encode := func(reqID uint64, errno uint32, aux uint64, payload []byte) []byte {
		out := EncodeReplyInto(dst, reqID, errno, aux, payload)
		if scratch != nil {
			*scratch = out
		}
		return out
	}
	switch req.Op {
	case OpStat:
		st, errno := fs.Stat(string(req.Payload), req.Flags)
		if errno != 0 {
			return encode(req.ReqID, errno, 0, nil)
		}
		return encode(req.ReqID, 0, 0, st.Encode())
	case OpOpen:
		fid, kind, errno := fs.Open(string(req.Payload), req.Flags)
		if errno != 0 {
			return encode(req.ReqID, errno, 0, nil)
		}
		var kb [4]byte
		binary.LittleEndian.PutUint32(kb[:], kind)
		return encode(req.ReqID, 0, fid, kb[:])
	case OpRead:
		data, errno := fs.Read(req.FID, req.Offset, req.MaxLen)
		if errno != 0 {
			return encode(req.ReqID, errno, 0, nil)
		}
		if uint32(len(data)) > req.MaxLen {
			data = data[:req.MaxLen]
		}
		return encode(req.ReqID, 0, uint64(len(data)), data)
	case OpReaddir:
		entries, errno := fs.ReadDir(req.FID)
		if errno != 0 {
			return encode(req.ReqID, errno, 0, nil)
		}
		data, next := EncodeDirEntries(entries, req.Offset, req.MaxLen)
		return encode(req.ReqID, 0, next, data)
	case OpReadlink:
		target, errno := fs.ReadLink(string(req.Payload))
		if errno != 0 {
			return encode(req.ReqID, errno, 0, nil)
		}
		return encode(req.ReqID, 0, uint64(len(target)), []byte(target))
	case OpClose:
		fs.Close(req.FID)
		return nil
	case OpWrite:
		if readonly {
			return encode(req.ReqID, ErrROFS, 0, nil)
		}
		n, errno := fs.Write(req.FID, req.Offset, req.Payload)
		return encode(req.ReqID, errno, n, nil)
	case OpTruncate:
		if readonly {
			return encode(req.ReqID, ErrROFS, 0, nil)
		}
		errno := fs.Truncate(req.FID, req.Offset)
		return encode(req.ReqID, errno, 0, nil)
	case OpMkdir:
		if readonly {
			return encode(req.ReqID, ErrROFS, 0, nil)
		}
		errno := fs.Mkdir(string(req.Payload), req.Flags)
		return encode(req.ReqID, errno, 0, nil)
	case OpRemove:
		if readonly {
			return encode(req.ReqID, ErrROFS, 0, nil)
		}
		errno := fs.Remove(string(req.Payload), req.Flags)
		return encode(req.ReqID, errno, 0, nil)
	case OpRename:
		if readonly {
			return encode(req.ReqID, ErrROFS, 0, nil)
		}
		oldRel, newRel, err := DecodeRenamePayload(req.Payload)
		if err != nil {
			return encode(req.ReqID, ErrInvalid, 0, nil)
		}
		errno := fs.Rename(oldRel, newRel)
		return encode(req.ReqID, errno, 0, nil)
	default:
		return encode(req.ReqID, ErrUnsupported, 0, nil)
	}
}

// Mount represents an active userland mount registered with the host runtime.
type Mount struct {
	mu     sync.Mutex
	path   string
	closed bool
	close  func() error
}

func (m *Mount) Path() string { return m.path }

func (m *Mount) Close() error {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil
	}
	m.closed = true
	fn := m.close
	m.mu.Unlock()
	if fn != nil {
		return fn()
	}
	return nil
}
