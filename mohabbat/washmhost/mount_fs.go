package main

import (
	"io"
	"path"
	"sort"
	"strings"
	"sync"
	"syscall"
)

type vfsNodeKind uint8

const (
	vfsNodeFile vfsNodeKind = iota
	vfsNodeDir
	vfsNodeSymlink
)

type vfsNode struct {
	kind     vfsNodeKind
	mode     uint32
	mtimeNs  int64
	data     []byte
	target   string
	children map[string]*vfsNode
}

type mountEntry struct {
	mountPath string
	root      *vfsNode
}

func (m *mountEntry) covers(normPath string) bool {
	if m.mountPath == "/" {
		return true
	}
	if normPath == m.mountPath {
		return true
	}
	return len(normPath) > len(m.mountPath) &&
		strings.HasPrefix(normPath, m.mountPath) &&
		normPath[len(m.mountPath)] == '/'
}

func (m *mountEntry) relPath(normPath string) (string, bool) {
	if !m.covers(normPath) {
		return "", false
	}
	if m.mountPath == "/" {
		if len(normPath) <= 1 {
			return "", true
		}
		return normPath[1:], true
	}
	if len(normPath) == len(m.mountPath) {
		return "", true
	}
	return normPath[len(m.mountPath)+1:], true
}

func (m *mountEntry) lookupDirect(rel string) *vfsNode {
	cur := m.root
	if rel == "" {
		return cur
	}
	for _, seg := range strings.Split(rel, "/") {
		if seg == "" || seg == "." {
			continue
		}
		if cur.kind != vfsNodeDir || cur.children == nil {
			return nil
		}
		cur = cur.children[seg]
		if cur == nil {
			return nil
		}
	}
	return cur
}

type MountTable struct {
	mu     sync.RWMutex
	mounts []*mountEntry
	specs  []MountSpec
}

func (t *MountTable) IsEmpty() bool {
	if t == nil {
		return true
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	return len(t.mounts) == 0
}

func (t *MountTable) AddMount(mountPath string) (*mountEntry, error) {
	norm, err := normalizePosixMountPath(mountPath)
	if err != nil {
		return nil, err
	}
	m := &mountEntry{
		mountPath: norm,
		root: &vfsNode{
			kind:     vfsNodeDir,
			mode:     0o755,
			children: make(map[string]*vfsNode),
		},
	}
	t.mu.Lock()
	t.mounts = append(t.mounts, m)
	t.mu.Unlock()
	return m, nil
}

func ensureMountParentDir(root *vfsNode, rel string, mtimeNs int64) (*vfsNode, string) {
	cur := root
	parts := strings.Split(rel, "/")
	var leaf string
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		if leaf != "" {
			if cur.children == nil {
				cur.children = make(map[string]*vfsNode)
			}
			next := cur.children[leaf]
			if next == nil {
				next = &vfsNode{
					kind:     vfsNodeDir,
					mode:     0o755,
					mtimeNs:  mtimeNs,
					children: make(map[string]*vfsNode),
				}
				cur.children[leaf] = next
			} else if next.kind != vfsNodeDir {
				return nil, ""
			}
			cur = next
		}
		leaf = seg
	}
	return cur, leaf
}

func insertMountDir(m *mountEntry, relPath string, mode uint32, mtimeNs int64) {
	trimmed := strings.Trim(relPath, "/")
	if trimmed == "" {
		return
	}
	parent, leaf := ensureMountParentDir(m.root, trimmed, mtimeNs)
	if parent == nil || leaf == "" {
		return
	}
	if parent.children == nil {
		parent.children = make(map[string]*vfsNode)
	}
	if existing := parent.children[leaf]; existing != nil {
		if existing.kind == vfsNodeDir && mode != 0 {
			existing.mode = mode
		}
		return
	}
	if mode == 0 {
		mode = 0o755
	}
	parent.children[leaf] = &vfsNode{
		kind:     vfsNodeDir,
		mode:     mode,
		mtimeNs:  mtimeNs,
		children: make(map[string]*vfsNode),
	}
}

func insertMountFile(m *mountEntry, relPath string, data []byte, mode uint32, mtimeNs int64) {
	trimmed := strings.Trim(relPath, "/")
	if trimmed == "" {
		return
	}
	parent, leaf := ensureMountParentDir(m.root, trimmed, mtimeNs)
	if parent == nil || leaf == "" {
		return
	}
	if parent.children == nil {
		parent.children = make(map[string]*vfsNode)
	}
	if mode == 0 {
		mode = 0o644
	}
	parent.children[leaf] = &vfsNode{
		kind:    vfsNodeFile,
		mode:    mode,
		mtimeNs: mtimeNs,
		data:    data,
	}
}

func insertMountSymlink(m *mountEntry, relPath string, target string, mode uint32, mtimeNs int64) {
	trimmed := strings.Trim(relPath, "/")
	if trimmed == "" {
		return
	}
	parent, leaf := ensureMountParentDir(m.root, trimmed, mtimeNs)
	if parent == nil || leaf == "" {
		return
	}
	if parent.children == nil {
		parent.children = make(map[string]*vfsNode)
	}
	if mode == 0 {
		mode = 0o777
	}
	parent.children[leaf] = &vfsNode{
		kind:    vfsNodeSymlink,
		mode:    mode,
		mtimeNs: mtimeNs,
		target:  target,
	}
}

func normalizeGuestPosixPath(raw, cwd string) string {
	if raw == "" {
		return ""
	}
	raw = strings.ReplaceAll(raw, "\\", "/")
	var joined string
	if strings.HasPrefix(raw, "/") {
		joined = raw
	} else {
		cwd = strings.ReplaceAll(cwd, "\\", "/")
		if cwd == "" {
			cwd = "/"
		}
		joined = cwd + "/" + raw
	}
	cleaned := path.Clean(joined)
	if !strings.HasPrefix(cleaned, "/") {
		cleaned = "/" + cleaned
	}
	return cleaned
}

func (t *MountTable) lookupDirectAnyLocked(normPath string) *vfsNode {
	for i := len(t.mounts) - 1; i >= 0; i-- {
		m := t.mounts[i]
		if rel, ok := m.relPath(normPath); ok {
			if node := m.lookupDirect(rel); node != nil {
				return node
			}
		}
	}
	return nil
}

func (t *MountTable) isAncestorOfAnyMountLocked(normPath string) bool {
	if normPath == "/" {
		return len(t.mounts) > 0
	}
	for _, m := range t.mounts {
		if m.mountPath == normPath {
			return true
		}
		if len(m.mountPath) > len(normPath) &&
			strings.HasPrefix(m.mountPath, normPath) &&
			m.mountPath[len(normPath)] == '/' {
			return true
		}
	}
	return false
}

type mountResolveResult struct {
	node         *vfsNode
	syntheticDir bool
	found        bool
	errno        uint32
}

func (t *MountTable) Resolve(rawPath, cwd string, followFinal bool) mountResolveResult {
	if t == nil {
		return mountResolveResult{}
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	if len(t.mounts) == 0 {
		return mountResolveResult{}
	}

	curPath := normalizeGuestPosixPath(rawPath, cwd)
	if curPath == "" {
		return mountResolveResult{}
	}

	for hops := 0; hops <= 40; {
		if curPath == "/" {
			if n := t.lookupDirectAnyLocked("/"); n != nil {
				return mountResolveResult{node: n, found: true}
			}
			if t.isAncestorOfAnyMountLocked("/") {
				return mountResolveResult{syntheticDir: true, found: true}
			}
			return mountResolveResult{}
		}

		segs := strings.Split(curPath[1:], "/")
		prefix := ""
		restarted := false
		var finalNode *vfsNode

		for i, seg := range segs {
			if seg == "" {
				continue
			}
			prefix += "/" + seg
			hasMore := i < len(segs)-1
			node := t.lookupDirectAnyLocked(prefix)
			if node != nil {
				if node.kind == vfsNodeSymlink && (hasMore || followFinal) {
					hops++
					if hops > 40 {
						return mountResolveResult{errno: wasiELOOP}
					}
					parent := path.Dir(prefix)
					var targetPath string
					if strings.HasPrefix(node.target, "/") {
						targetPath = normalizeGuestPosixPath(node.target, "/")
					} else {
						targetPath = normalizeGuestPosixPath(node.target, parent)
					}
					if hasMore {
						rest := strings.Join(segs[i+1:], "/")
						if targetPath == "/" {
							curPath = normalizeGuestPosixPath("/"+rest, "/")
						} else {
							curPath = normalizeGuestPosixPath(targetPath+"/"+rest, "/")
						}
					} else {
						curPath = targetPath
					}
					restarted = true
					break
				}
				if hasMore && node.kind != vfsNodeDir {
					return mountResolveResult{errno: wasiENOTDIR}
				}
				if !hasMore {
					finalNode = node
				}
			} else {
				finalNode = nil
			}
		}

		if restarted {
			continue
		}
		if finalNode != nil {
			return mountResolveResult{node: finalNode, found: true}
		}
		if t.isAncestorOfAnyMountLocked(curPath) {
			return mountResolveResult{syntheticDir: true, found: true}
		}
		return mountResolveResult{}
	}
	return mountResolveResult{errno: wasiELOOP}
}

func (t *MountTable) IsReadOnlyTarget(rawPath, cwd string) bool {
	if t == nil {
		return false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	if len(t.mounts) == 0 {
		return false
	}
	norm := normalizeGuestPosixPath(rawPath, cwd)
	for _, m := range t.mounts {
		if m.mountPath == "/" {
			if rel, ok := m.relPath(norm); ok && m.lookupDirect(rel) != nil {
				return true
			}
		} else if m.covers(norm) {
			return true
		}
	}
	return false
}

func (t *MountTable) DirEntries(rawPath, cwd string) ([]dirEntryInfo, bool) {
	if t == nil {
		return nil, false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	if len(t.mounts) == 0 {
		return nil, false
	}
	norm := normalizeGuestPosixPath(rawPath, cwd)
	seen := make(map[string]uint32)
	matchedAny := false

	for i := len(t.mounts) - 1; i >= 0; i-- {
		m := t.mounts[i]
		if rel, ok := m.relPath(norm); ok {
			if node := m.lookupDirect(rel); node != nil && node.kind == vfsNodeDir {
				matchedAny = true
				for name, child := range node.children {
					if _, exists := seen[name]; !exists {
						switch child.kind {
						case vfsNodeFile:
							seen[name] = statKindFile
						case vfsNodeDir:
							seen[name] = statKindDir
						case vfsNodeSymlink:
							seen[name] = statKindSymlink
						}
					}
				}
			}
		}
	}

	for _, m := range t.mounts {
		if m.mountPath == "/" {
			continue
		}
		var rest string
		if norm == "/" {
			rest = m.mountPath[1:]
		} else if len(m.mountPath) > len(norm) && strings.HasPrefix(m.mountPath, norm) && m.mountPath[len(norm)] == '/' {
			rest = m.mountPath[len(norm)+1:]
		} else {
			continue
		}
		child := rest
		if sl := strings.IndexByte(rest, '/'); sl >= 0 {
			child = rest[:sl]
		}
		if child != "" {
			matchedAny = true
			if _, exists := seen[child]; !exists {
				seen[child] = statKindDir
			}
		}
	}

	if !matchedAny {
		return nil, false
	}
	out := make([]dirEntryInfo, 0, len(seen))
	for name, kind := range seen {
		out = append(out, dirEntryInfo{Name: name, Kind: kind})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, true
}

func makeMountAbiStat(node *vfsNode, syntheticDir bool) AbiStat {
	if syntheticDir {
		return AbiStat{
			Kind:      statKindDir,
			Mode:      0o040755,
			Nlink:     1,
			Blksize:   4096,
			ValidMask: statValidNlink | statValidBlksize,
		}
	}
	st := AbiStat{
		ModifiedNs: node.mtimeNs,
		Nlink:      1,
		Blksize:    4096,
		ValidMask:  statValidMtime | statValidNlink | statValidBlksize,
	}
	switch node.kind {
	case vfsNodeFile:
		st.Kind = statKindFile
		st.Mode = (node.mode & 0o777) | 0o100000
		st.Size = uint64(len(node.data))
		st.Blocks = int64((len(node.data) + 511) / 512)
		st.ValidMask |= statValidBlocks
	case vfsNodeDir:
		st.Kind = statKindDir
		st.Mode = (node.mode & 0o777) | 0o040000
	case vfsNodeSymlink:
		st.Kind = statKindSymlink
		st.Mode = (node.mode & 0o777) | 0o120000
		st.Size = uint64(len(node.target))
	}
	return st
}

// memFileHandle provides an in-memory file handle compatible with sys_read (both
// sequential and READ_FLAG_POSITIONAL via io.ReaderAt), sys_seek, and close.
type memFileHandle struct {
	mu     sync.Mutex
	data   []byte
	offset int64
}

func (f *memFileHandle) Read(p []byte) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.offset >= int64(len(f.data)) {
		return 0, io.EOF
	}
	n := copy(p, f.data[f.offset:])
	f.offset += int64(n)
	return n, nil
}

func (f *memFileHandle) ReadAt(p []byte, off int64) (int, error) {
	if off < 0 {
		return 0, syscall.EINVAL
	}
	if off >= int64(len(f.data)) {
		return 0, io.EOF
	}
	n := copy(p, f.data[off:])
	if n < len(p) {
		return n, io.EOF
	}
	return n, nil
}

func (f *memFileHandle) Seek(offset int64, whence int) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var base int64
	switch whence {
	case io.SeekStart:
		base = 0
	case io.SeekCurrent:
		base = f.offset
	case io.SeekEnd:
		base = int64(len(f.data))
	default:
		return 0, syscall.EINVAL
	}
	target := base + offset
	if target < 0 {
		return 0, syscall.EINVAL
	}
	f.offset = target
	return target, nil
}

func (f *memFileHandle) Close() error { return nil }

func mergeMountEnv(baseEnv []string, specs []MountSpec) []string {
	if len(specs) == 0 {
		return baseEnv
	}
	ordered := make([]string, 0, len(baseEnv)+8)
	values := make(map[string]string, len(baseEnv)+8)
	seen := make(map[string]bool, len(baseEnv)+8)

	for _, kv := range baseEnv {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			continue
		}
		if !seen[k] {
			seen[k] = true
			ordered = append(ordered, k)
		}
		values[k] = v
	}

	setIfMissing := func(k, v string) {
		for _, ek := range ordered {
			if strings.EqualFold(ek, k) {
				return
			}
		}
		ordered = append(ordered, k)
		values[k] = v
	}

	var extraBins []string
	for _, sp := range specs {
		mp := strings.TrimRight(sp.MountPath, "/")
		switch sp.Kind {
		case mountSourceToolchainZig:
			extraBins = append(extraBins, sp.MountPath)
			setIfMissing("ZIG_GLOBAL_CACHE_DIR", "/tmp/zig-cache")
		case mountSourceToolchainGo:
			extraBins = append(extraBins, mp+"/bin")
			setIfMissing("GOROOT", sp.MountPath)
			setIfMissing("CGO_ENABLED", "0")
			setIfMissing("GOCACHE", "/tmp/go-cache")
			setIfMissing("GOPATH", "/home/user/go")
		case mountSourceToolchainRust:
			extraBins = append(extraBins, mp+"/bin", "/usr/bin")
			setIfMissing("CARGO_HOME", "/home/user/.cargo")
			setIfMissing("LD_LIBRARY_PATH", "/lib:/usr/lib:"+mp+"/lib")
		case mountSourceToolchainC:
			if mp == "" {
				extraBins = append(extraBins, "/usr/bin")
			} else {
				extraBins = append(extraBins, mp+"/usr/bin")
			}
		}
	}

	if len(extraBins) > 0 {
		prefix := strings.Join(extraBins, ":")
		pathKey := ""
		for _, ek := range ordered {
			if strings.EqualFold(ek, "PATH") {
				pathKey = ek
				break
			}
		}
		if pathKey != "" {
			if values[pathKey] != "" {
				values[pathKey] = prefix + ":" + values[pathKey]
			} else {
				values[pathKey] = prefix
			}
		} else {
			ordered = append(ordered, "PATH")
			values["PATH"] = prefix
		}
	}

	out := make([]string, 0, len(ordered))
	for _, k := range ordered {
		out = append(out, k+"="+values[k])
	}
	return out
}
