package update

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

const (
	// DefaultURL is the canonical published Kabibi vegetable URL (dist/index.html served at kabi.bi).
	DefaultURL = "https://kabi.bi/"
	// DefaultCheckInterval throttles automatic background update checks.
	DefaultCheckInterval = 24 * time.Hour
)

// CacheState persists background check throttling metadata in the user cache directory.
type CacheState struct {
	LastCheckUnix int64  `json:"last_check_unix"`
	LatestVersion string `json:"latest_version,omitempty"`
	PoolSHA256    string `json:"pool_sha256,omitempty"`
	Disabled      bool   `json:"disabled,omitempty"`
}

// ShouldCheck reports whether an automatic background check should run at now.
func (c CacheState) ShouldCheck(now time.Time) bool {
	if c.Disabled {
		return false
	}
	if c.LastCheckUnix <= 0 {
		return true
	}
	return now.Sub(time.Unix(c.LastCheckUnix, 0)) >= DefaultCheckInterval
}

func defaultCachePath() (string, error) {
	dir, err := os.UserCacheDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "kabibi", "update-check.json"), nil
}

// LoadCacheState reads the cached update-check state, returning a zero value if absent.
func LoadCacheState() CacheState {
	p, err := defaultCachePath()
	if err != nil {
		return CacheState{}
	}
	data, err := os.ReadFile(p)
	if err != nil {
		return CacheState{}
	}
	var st CacheState
	_ = json.Unmarshal(data, &st)
	return st
}

// SaveCacheState writes the cached update-check state atomically.
func SaveCacheState(st CacheState) error {
	p, err := defaultCachePath()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		return err
	}
	data, err := json.Marshal(st)
	if err != nil {
		return err
	}
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// CheckRemote fetches only the leading bytes of url (following redirects) and
// aborts the HTTP response body immediately once the Devanagari metadata marker is parsed.
func CheckRemote(ctx context.Context, client *http.Client, url string) (HeaderMarker, error) {
	if url == "" {
		url = DefaultURL
	}
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second}
	}
	reqCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, url, nil)
	if err != nil {
		return HeaderMarker{}, err
	}
	// Optimization hint only; correctness does not depend on Range being honored.
	req.Header.Set("Range", fmt.Sprintf("bytes=0-%d", MaxScanBytes-1))

	resp, err := client.Do(req)
	if err != nil {
		return HeaderMarker{}, err
	}
	defer func() {
		cancel()
		_ = resp.Body.Close()
	}()

	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return HeaderMarker{}, fmt.Errorf("unexpected HTTP status %s", resp.Status)
	}
	return ScanMarker(resp.Body, MaxScanBytes)
}

// DownloadToTemp downloads url to a temporary file inside targetDir (same filesystem for atomic rename).
func DownloadToTemp(ctx context.Context, client *http.Client, url, targetDir string) (string, error) {
	if url == "" {
		url = DefaultURL
	}
	if client == nil {
		client = &http.Client{Timeout: 5 * time.Minute}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download failed: HTTP %s", resp.Status)
	}

	var randBuf [8]byte
	_, _ = rand.Read(randBuf[:])
	tmpPath := filepath.Join(targetDir, ".kabibi.update."+hex.EncodeToString(randBuf[:])+".tmp")
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o755)
	if err != nil {
		return "", err
	}
	_, copyErr := io.Copy(f, resp.Body)
	closeErr := f.Close()
	if copyErr != nil || closeErr != nil {
		_ = os.Remove(tmpPath)
		if copyErr != nil {
			return "", copyErr
		}
		return "", closeErr
	}
	return tmpPath, nil
}
