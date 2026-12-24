package update

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/mavity/rusticated/platform"
)

// ResolveTargetPath resolves the installed vegetable path from argv[0].
// Unix Brot launchers unlink /proc/self/exe immediately and pass $ME as argv[0],
// so os.Executable() must NOT be used for Unix vegetables.
func ResolveTargetPath(argv0 string) (string, error) {
	if argv0 == "" {
		return "", fmt.Errorf("empty executable path")
	}
	abs, err := filepath.Abs(argv0)
	if err != nil {
		return "", err
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", fmt.Errorf("resolve executable %q: %w", argv0, err)
	}
	return resolved, nil
}

// ReplaceBinary atomically replaces targetPath with tmpPath (which should reside
// in the same directory as targetPath). On Windows, targetPath is renamed to
// targetPath + ".old" first with rollback if installing tmpPath fails.
func ReplaceBinary(targetPath, tmpPath string, isWindows bool) error {
	if isWindows {
		oldPath := targetPath + ".old"
		_ = os.Remove(oldPath)
		if err := os.Rename(targetPath, oldPath); err != nil {
			return fmt.Errorf("rename existing binary to .old: %w", err)
		}
		if err := os.Rename(tmpPath, targetPath); err != nil {
			if rbErr := os.Rename(oldPath, targetPath); rbErr != nil {
				return fmt.Errorf("install new binary failed (%w) and rollback failed (%v)", err, rbErr)
			}
			return fmt.Errorf("install new binary: %w", err)
		}
		return nil
	}

	mode := os.FileMode(0o755)
	if st, err := os.Stat(targetPath); err == nil {
		mode = st.Mode().Perm() | 0o111
	}
	if err := os.Chmod(tmpPath, mode); err != nil {
		return fmt.Errorf("chmod staged binary: %w", err)
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		return fmt.Errorf("replace binary: %w", err)
	}
	return nil
}

// ReplaceCurrentBinary calls ReplaceBinary using the current platform semantics.
func ReplaceCurrentBinary(targetPath, tmpPath string) error {
	return ReplaceBinary(targetPath, tmpPath, platform.HostOS() == "windows")
}

// CleanupOldBinary performs best-effort removal of a leftover .old binary from a prior Windows update.
func CleanupOldBinary(targetPath string) {
	if targetPath == "" {
		return
	}
	_ = os.Remove(targetPath + ".old")
}
