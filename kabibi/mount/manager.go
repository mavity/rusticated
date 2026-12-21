package mount

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync"

	"github.com/mavity/rusticated/kabibi/usermount"
)

// Manager owns active userland mounts created from --mount / ?mount specs.
// Toolchains load dynamically on first file access into CacheDir (never up-front).
type Manager struct {
	mu       sync.Mutex
	CacheDir string
	Client   *http.Client
	specs    []MountSpec
	mounts   []*usermount.Mount
	filesys  map[string]*MemFS
}

func NewManager(cacheDir string, client *http.Client) *Manager {
	if cacheDir == "" {
		cacheDir = CacheBaseDir()
	}
	if client == nil {
		client = http.DefaultClient
	}
	return &Manager{
		CacheDir: cacheDir,
		Client:   client,
		filesys:  make(map[string]*MemFS),
	}
}

func (m *Manager) Specs() []MountSpec {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]MountSpec, len(m.specs))
	copy(out, m.specs)
	return out
}

func (m *Manager) MountSpecs(rawSpecs []string) error {
	var parsed []MountSpec
	needsC := false
	hasCRoot := false
	for _, raw := range rawSpecs {
		sp, err := ParseMountParam(raw)
		if err != nil {
			return err
		}
		if sp.Kind == SourceToolchainRust || sp.Kind == SourceToolchainPython || sp.Kind == SourceToolchainNode {
			needsC = true
		}
		if sp.Kind == SourceToolchainC && sp.MountPath == "/" {
			hasCRoot = true
		}
		parsed = append(parsed, sp)
	}
	if needsC && !hasCRoot {
		parsed = append([]MountSpec{{MountPath: "/", Source: "c", Kind: SourceToolchainC}}, parsed...)
	}

	// Group specs that share the same MountPath (e.g. c + python + node at "/")
	// into a single MemFS / usermount.Start handle so they overlay without colliding.
	var order []string
	grouped := make(map[string][]MountSpec)
	for _, sp := range parsed {
		if _, exists := grouped[sp.MountPath]; !exists {
			order = append(order, sp.MountPath)
		}
		grouped[sp.MountPath] = append(grouped[sp.MountPath], sp)
	}

	for _, mp := range order {
		if err := m.mountGroup(mp, grouped[mp]); err != nil {
			return err
		}
	}
	return nil
}

func (m *Manager) mountGroup(mountPath string, specs []MountSpec) error {
	fs := NewMemFS()
	var lazyKinds []SourceKind
	for _, sp := range specs {
		if sp.Kind.IsToolchain() {
			lazyKinds = append(lazyKinds, sp.Kind)
		} else if sp.Kind == SourceLocalFile {
			data, err := os.ReadFile(sp.Source)
			if err != nil {
				return fmt.Errorf("read local mount %q: %w", sp.Source, err)
			}
			if err := UnpackArchiveIntoMount(fs, data, 0); err != nil {
				return fmt.Errorf("unpack local mount %q: %w", sp.Source, err)
			}
		} else if sp.Kind == SourceURL {
			isGit, err := TryMountGitHTTP(sp.Source, fs, m.Client)
			if err != nil {
				return fmt.Errorf("mount git url %q: %w", sp.Source, err)
			}
			if !isGit {
				dl := ResolvedDownload{
					URL:      sp.Source,
					Filename: urlBasename(sp.Source),
					Strip:    0,
				}
				cacheDir := filepath.Join(m.CacheDir, "url")
				data, err := DownloadCached(m.Client, cacheDir, dl)
				if err != nil {
					return fmt.Errorf("download mount %q: %w", sp.Source, err)
				}
				if err := UnpackArchiveIntoMount(fs, data, 0); err != nil {
					return fmt.Errorf("unpack url mount %q: %w", sp.Source, err)
				}
			}
		}
	}
	if len(lazyKinds) > 0 {
		kinds := append([]SourceKind(nil), lazyKinds...)
		fs.LazyLoad = func(_ string) error {
			for _, k := range kinds {
				if err := LoadToolchainDynamic(m.Client, m.CacheDir, k, fs); err != nil {
					return err
				}
			}
			return nil
		}
	}

	um, err := usermount.Start(mountPath, fs, true)
	if err != nil {
		return fmt.Errorf("start userland mount at %q: %w", mountPath, err)
	}
	m.mu.Lock()
	m.specs = append(m.specs, specs...)
	m.mounts = append(m.mounts, um)
	m.filesys[mountPath] = fs
	m.mu.Unlock()
	return nil
}

func (m *Manager) Close() error {
	m.mu.Lock()
	mounts := m.mounts
	m.mounts = nil
	m.mu.Unlock()
	var firstErr error
	for _, um := range mounts {
		if err := um.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// FetchURL is a small helper reused by tests.
func FetchURL(client *http.Client, u string) ([]byte, error) {
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Get(u)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(resp.Body)
}
