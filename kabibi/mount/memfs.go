package mount

import (
	"io"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/mavity/rusticated/kabibi/usermount"
)

const (
	memFSDev       uint64 = 0x4d484254
	maxSymlinkHops        = 40
)

type NodeKind uint8

const (
	NodeFile NodeKind = iota
	NodeDir
	NodeSymlink
)

type MemNode struct {
	Kind         NodeKind
	Mode         uint32
	MtimeNS      int64
	SizeOverride int64 // >= 0 when shallow placeholder or disk-backed file
	Ino          uint64
	Data         []byte
	DiskPath     string // non-empty when file contents are served on demand from host disk
	Target       string
	Children     map[string]*MemNode
}

// MemFS is a thread-safe, read-only in-memory filesystem implementing usermount.FS.
// It supports symlinks (up to 40 hops), unique (dev, ino) pairs for musl dlopen,
// and an optional on-demand LazyLoader invoked when accessing a shallow node.
type MemFS struct {
	mu      sync.RWMutex
	root    *MemNode
	nextIno atomic.Uint64

	// Optional dynamic loader called with the relative path when a shallow file is opened/read.
	LazyLoad   func(relPath string) error
	hasShallow bool
	lazyMu     sync.Mutex
	lazyDone   map[string]bool
	lazyFail   map[string]error

	handleMu      sync.Mutex
	nextFID       uint64
	openFiles     map[uint64]*MemNode
	openDiskFiles map[uint64]*os.File
	openDirs      map[uint64][]usermount.DirEntry
}

func NewMemFS() *MemFS {
	m := &MemFS{
		root: &MemNode{
			Kind:         NodeDir,
			Mode:         0o755,
			SizeOverride: -1,
			Ino:          1,
			Children:     make(map[string]*MemNode),
		},
		lazyDone:      make(map[string]bool),
		lazyFail:      make(map[string]error),
		nextFID:       1,
		openFiles:     make(map[uint64]*MemNode),
		openDiskFiles: make(map[uint64]*os.File),
		openDirs:      make(map[uint64][]usermount.DirEntry),
	}
	m.nextIno.Store(2)
	return m
}

func (m *MemFS) allocIno() uint64 {
	return m.nextIno.Add(1) - 1
}

func cleanRel(rel string) string {
	rel = strings.ReplaceAll(rel, "\\", "/")
	rel = strings.Trim(rel, "/")
	if rel == "" || rel == "." {
		return ""
	}
	return path.Clean(rel)
}

func (m *MemFS) ensureParentLocked(rel string, mtimeNS int64) (*MemNode, string) {
	parts := strings.Split(rel, "/")
	cur := m.root
	for i := 0; i < len(parts)-1; i++ {
		seg := parts[i]
		if seg == "" || seg == "." {
			continue
		}
		if cur.Kind != NodeDir {
			return nil, ""
		}
		child, ok := cur.Children[seg]
		if !ok {
			child = &MemNode{
				Kind:         NodeDir,
				Mode:         0o755,
				MtimeNS:      mtimeNS,
				SizeOverride: -1,
				Ino:          m.allocIno(),
				Children:     make(map[string]*MemNode),
			}
			cur.Children[seg] = child
		}
		if child.Kind != NodeDir {
			return nil, ""
		}
		cur = child
	}
	return cur, parts[len(parts)-1]
}

func (m *MemFS) InsertDir(rel string, mode uint32, mtimeNS int64) {
	rel = cleanRel(rel)
	if rel == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	parent, leaf := m.ensureParentLocked(rel, mtimeNS)
	if parent == nil || leaf == "" || leaf == "." {
		return
	}
	if mode == 0 {
		mode = 0o755
	}
	if existing, ok := parent.Children[leaf]; ok && existing.Kind == NodeDir {
		existing.Mode = mode
		if mtimeNS != 0 {
			existing.MtimeNS = mtimeNS
		}
		return
	}
	parent.Children[leaf] = &MemNode{
		Kind:         NodeDir,
		Mode:         mode,
		MtimeNS:      mtimeNS,
		SizeOverride: -1,
		Ino:          m.allocIno(),
		Children:     make(map[string]*MemNode),
	}
}

func (m *MemFS) InsertFile(rel string, data []byte, mode uint32, mtimeNS int64) {
	copied := make([]byte, len(data))
	copy(copied, data)
	m.InsertFileOwned(rel, copied, mode, mtimeNS)
}

func (m *MemFS) InsertFileOwned(rel string, data []byte, mode uint32, mtimeNS int64) {
	rel = cleanRel(rel)
	if rel == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	parent, leaf := m.ensureParentLocked(rel, mtimeNS)
	if parent == nil || leaf == "" || leaf == "." {
		return
	}
	if mode == 0 {
		mode = 0o644
	}
	parent.Children[leaf] = &MemNode{
		Kind:         NodeFile,
		Mode:         mode,
		MtimeNS:      mtimeNS,
		SizeOverride: -1,
		Ino:          m.allocIno(),
		Data:         data,
	}
}

// InsertDiskFile inserts a regular file whose contents are served directly from
// diskPath on Read, keeping file bodies off the in-memory WASM heap.
func (m *MemFS) InsertDiskFile(rel, diskPath string, size int64, mode uint32, mtimeNS int64) {
	rel = cleanRel(rel)
	if rel == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	parent, leaf := m.ensureParentLocked(rel, mtimeNS)
	if parent == nil || leaf == "" || leaf == "." {
		return
	}
	if mode == 0 {
		mode = 0o644
	}
	parent.Children[leaf] = &MemNode{
		Kind:         NodeFile,
		Mode:         mode,
		MtimeNS:      mtimeNS,
		SizeOverride: size,
		Ino:          m.allocIno(),
		DiskPath:     diskPath,
	}
}

func (m *MemFS) InsertSymlink(rel, target string, mode uint32, mtimeNS int64) {
	rel = cleanRel(rel)
	if rel == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	parent, leaf := m.ensureParentLocked(rel, mtimeNS)
	if parent == nil || leaf == "" || leaf == "." {
		return
	}
	if mode == 0 {
		mode = 0o777
	}
	parent.Children[leaf] = &MemNode{
		Kind:         NodeSymlink,
		Mode:         mode,
		MtimeNS:      mtimeNS,
		SizeOverride: -1,
		Ino:          m.allocIno(),
		Target:       target,
	}
}

func (m *MemFS) InsertShallowNode(rel string, kind NodeKind, mode uint32, size int64, mtimeNS int64, target string) {
	m.mu.Lock()
	m.hasShallow = true
	m.mu.Unlock()
	rel = cleanRel(rel)
	if rel == "" {
		m.mu.Lock()
		if mode != 0 {
			m.root.Mode = mode
		}
		if mtimeNS != 0 {
			m.root.MtimeNS = mtimeNS
		}
		m.mu.Unlock()
		return
	}
	switch kind {
	case NodeDir:
		m.InsertDir(rel, mode, mtimeNS)
	case NodeSymlink:
		m.InsertSymlink(rel, target, mode, mtimeNS)
	case NodeFile:
		m.mu.Lock()
		defer m.mu.Unlock()
		parent, leaf := m.ensureParentLocked(rel, mtimeNS)
		if parent == nil || leaf == "" || leaf == "." {
			return
		}
		if existing, ok := parent.Children[leaf]; ok && existing.Kind == NodeFile && len(existing.Data) > 0 {
			return
		}
		if mode == 0 {
			mode = 0o644
		}
		parent.Children[leaf] = &MemNode{
			Kind:         NodeFile,
			Mode:         mode,
			MtimeNS:      mtimeNS,
			SizeOverride: size,
			Ino:          m.allocIno(),
		}
	}
}

func (m *MemFS) lookupDirectLocked(rel string) *MemNode {
	rel = cleanRel(rel)
	cur := m.root
	if rel == "" {
		return cur
	}
	for _, seg := range strings.Split(rel, "/") {
		if seg == "" || seg == "." {
			continue
		}
		if cur.Kind != NodeDir {
			return nil
		}
		next, ok := cur.Children[seg]
		if !ok {
			return nil
		}
		cur = next
	}
	return cur
}

func (m *MemFS) resolveLocked(rel string, followFinal bool) (*MemNode, string, uint32) {
	curPath := cleanRel(rel)
	for hop := 0; hop < maxSymlinkHops; hop++ {
		if curPath == "" {
			return m.root, "", 0
		}
		parts := strings.Split(curPath, "/")
		cur := m.root
		restarted := false
		for i, seg := range parts {
			if seg == "" || seg == "." {
				continue
			}
			if cur.Kind != NodeDir {
				return nil, "", usermount.ErrNotDir
			}
			next, ok := cur.Children[seg]
			if !ok {
				return nil, "", usermount.ErrNoEnt
			}
			isLast := i == len(parts)-1
			if next.Kind == NodeSymlink && (!isLast || followFinal) {
				target := next.Target
				if strings.HasPrefix(target, "/") {
					base := strings.TrimPrefix(target, "/")
					if !isLast {
						curPath = cleanRel(path.Join(base, strings.Join(parts[i+1:], "/")))
					} else {
						curPath = cleanRel(base)
					}
				} else {
					dirPrefix := ""
					if i > 0 {
						dirPrefix = strings.Join(parts[:i], "/")
					}
					rest := ""
					if !isLast {
						rest = strings.Join(parts[i+1:], "/")
					}
					curPath = cleanRel(path.Join(dirPrefix, target, rest))
				}
				restarted = true
				break
			}
			cur = next
		}
		if !restarted {
			return cur, curPath, 0
		}
	}
	return nil, "", usermount.ErrLoop
}

func (m *MemFS) Resolve(rel string, followFinal bool) (*MemNode, uint32) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	node, _, errno := m.resolveLocked(rel, followFinal)
	return node, errno
}

func nodeToStat(n *MemNode) usermount.Stat {
	var kind uint32
	var size uint64
	var mode uint32
	switch n.Kind {
	case NodeFile:
		kind = usermount.StatKindFile
		mode = 0o100000 | (n.Mode & 0o7777)
		if n.SizeOverride >= 0 {
			size = uint64(n.SizeOverride)
		} else {
			size = uint64(len(n.Data))
		}
	case NodeDir:
		kind = usermount.StatKindDir
		mode = 0o040000 | (n.Mode & 0o7777)
	case NodeSymlink:
		kind = usermount.StatKindSymlink
		mode = 0o120000 | (n.Mode & 0o7777)
		size = uint64(len(n.Target))
	}
	return usermount.Stat{
		Kind:      kind,
		Mode:      mode,
		Size:      size,
		MtimeNS:   n.MtimeNS,
		AtimeNS:   n.MtimeNS,
		CtimeNS:   n.MtimeNS,
		Nlink:     1,
		Ino:       n.Ino,
		Dev:       memFSDev,
		Blksize:   4096,
		Blocks:    int64((size + 511) / 512),
		ValidMask: usermount.StatValidMtime | usermount.StatValidInode | usermount.StatValidDev | usermount.StatValidNlink | usermount.StatValidBlksize,
	}
}

func (m *MemFS) maybeLazyLoad(rel string, node *MemNode) uint32 {
	if m.LazyLoad == nil {
		return 0
	}
	if node != nil && node.Kind == NodeFile && node.SizeOverride < 0 {
		return 0
	}
	// Avoid triggering a full toolchain download on speculative .so probes.
	if strings.Contains(rel, ".so") && node == nil {
		return 0
	}
	m.lazyMu.Lock()
	defer m.lazyMu.Unlock()
	if m.lazyDone[rel] {
		return 0
	}
	if err := m.LazyLoad(rel); err != nil {
		m.lazyFail[rel] = err
		return usermount.ErrIO
	}
	m.lazyDone[rel] = true
	return 0
}

func (m *MemFS) Stat(relPath string, flags uint32) (usermount.Stat, uint32) {
	follow := (flags & usermount.StatFlagNoFollow) == 0
	m.mu.RLock()
	node, _, errno := m.resolveLocked(relPath, follow)
	hasShallow := m.hasShallow
	m.mu.RUnlock()
	if errno == usermount.ErrNoEnt && !hasShallow && m.LazyLoad != nil {
		if lerr := m.maybeLazyLoad(cleanRel(relPath), nil); lerr != 0 {
			return usermount.Stat{}, lerr
		}
		m.mu.RLock()
		node, _, errno = m.resolveLocked(relPath, follow)
		m.mu.RUnlock()
	}
	if errno != 0 {
		return usermount.Stat{}, errno
	}
	return nodeToStat(node), 0
}

func (m *MemFS) Open(relPath string, flags uint32) (uint64, uint32, uint32) {
	access := flags & 3
	isWrite := access != 0 || (flags&(usermount.OpenFlagCreate|usermount.OpenFlagTrunc|usermount.OpenFlagAppend)) != 0

	m.mu.RLock()
	node, resolvedRel, errno := m.resolveLocked(relPath, true)
	hasShallow := m.hasShallow
	emptyDir := errno == 0 && node != nil && node.Kind == NodeDir && len(node.Children) == 0
	m.mu.RUnlock()

	if ((errno == usermount.ErrNoEnt) || (emptyDir && !hasShallow)) && !isWrite && m.LazyLoad != nil {
		if lerr := m.maybeLazyLoad(cleanRel(relPath), nil); lerr != 0 {
			return 0, 0, lerr
		}
		m.mu.RLock()
		node, resolvedRel, errno = m.resolveLocked(relPath, true)
		m.mu.RUnlock()
	}

	if errno != 0 || node == nil {
		if errno == 0 {
			errno = usermount.ErrNoEnt
		}
		if isWrite {
			return 0, 0, usermount.ErrROFS
		}
		return 0, 0, errno
	}
	if (flags&usermount.OpenFlagCreate) != 0 && (flags&usermount.OpenFlagExcl) != 0 {
		return 0, 0, usermount.ErrExist
	}
	if isWrite {
		return 0, 0, usermount.ErrROFS
	}
	if node.Kind == NodeDir {
		m.mu.RLock()
		names := make([]string, 0, len(node.Children))
		for k := range node.Children {
			names = append(names, k)
		}
		sort.Strings(names)
		entries := make([]usermount.DirEntry, 0, len(names))
		for _, name := range names {
			ch := node.Children[name]
			if ch == nil {
				continue
			}
			var k uint32 = usermount.StatKindFile
			switch ch.Kind {
			case NodeDir:
				k = usermount.StatKindDir
			case NodeSymlink:
				k = usermount.StatKindSymlink
			}
			entries = append(entries, usermount.DirEntry{Kind: k, Name: name})
		}
		m.mu.RUnlock()

		m.handleMu.Lock()
		fid := m.nextFID
		m.nextFID++
		m.openDirs[fid] = entries
		m.handleMu.Unlock()
		return fid, usermount.StatKindDir, 0
	}
	if (flags & usermount.OpenFlagDirectory) != 0 {
		return 0, 0, usermount.ErrNotDir
	}

	if node.SizeOverride >= 0 && node.DiskPath == "" && m.LazyLoad != nil {
		if lerr := m.maybeLazyLoad(resolvedRel, node); lerr != 0 {
			return 0, 0, lerr
		}
		m.mu.RLock()
		node, _, errno = m.resolveLocked(resolvedRel, true)
		m.mu.RUnlock()
		if errno != 0 {
			return 0, 0, errno
		}
	}

	var diskFile *os.File
	if node.DiskPath != "" {
		f, err := os.Open(node.DiskPath)
		if err != nil {
			if os.IsNotExist(err) {
				return 0, 0, usermount.ErrNoEnt
			}
			return 0, 0, usermount.ErrIO
		}
		diskFile = f
	}

	m.handleMu.Lock()
	fid := m.nextFID
	m.nextFID++
	m.openFiles[fid] = node
	if diskFile != nil {
		m.openDiskFiles[fid] = diskFile
	}
	m.handleMu.Unlock()
	return fid, usermount.StatKindFile, 0
}

func (m *MemFS) Read(fid, offset uint64, maxLen uint32) ([]byte, uint32) {
	m.handleMu.Lock()
	node, ok := m.openFiles[fid]
	df := m.openDiskFiles[fid]
	m.handleMu.Unlock()
	if !ok {
		return nil, usermount.ErrBadF
	}
	if df != nil {
		if maxLen == 0 {
			return nil, 0
		}
		if maxLen > 1<<20 {
			maxLen = 1 << 20
		}
		buf := make([]byte, maxLen)
		n, err := df.ReadAt(buf, int64(offset))
		if n > 0 {
			return buf[:n], 0
		}
		if err == io.EOF {
			return nil, 0
		}
		if err != nil {
			return nil, usermount.ErrIO
		}
		return nil, 0
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	if offset >= uint64(len(node.Data)) {
		return nil, 0
	}
	rem := node.Data[offset:]
	if uint64(len(rem)) > uint64(maxLen) {
		rem = rem[:maxLen]
	}
	return rem, 0
}

func (m *MemFS) ReadDir(fid uint64) ([]usermount.DirEntry, uint32) {
	m.handleMu.Lock()
	entries, ok := m.openDirs[fid]
	m.handleMu.Unlock()
	if !ok {
		return nil, usermount.ErrNotDir
	}
	return entries, 0
}

func (m *MemFS) ReadLink(relPath string) (string, uint32) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	node, _, errno := m.resolveLocked(relPath, false)
	if errno != 0 {
		return "", errno
	}
	if node.Kind != NodeSymlink {
		return "", usermount.ErrInvalid
	}
	return node.Target, 0
}

func (m *MemFS) Write(uint64, uint64, []byte) (uint64, uint32) { return 0, usermount.ErrROFS }
func (m *MemFS) Truncate(uint64, uint64) uint32                { return usermount.ErrROFS }
func (m *MemFS) Mkdir(string, uint32) uint32                   { return usermount.ErrROFS }
func (m *MemFS) Remove(string, uint32) uint32                  { return usermount.ErrROFS }
func (m *MemFS) Rename(string, string) uint32                  { return usermount.ErrROFS }

func (m *MemFS) Close(fid uint64) {
	m.handleMu.Lock()
	df := m.openDiskFiles[fid]
	delete(m.openDiskFiles, fid)
	delete(m.openFiles, fid)
	delete(m.openDirs, fid)
	m.handleMu.Unlock()
	if df != nil {
		_ = df.Close()
	}
}
