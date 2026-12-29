package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

var (
	reSemverStrict   = regexp.MustCompile(`^(\d+)\.(\d+)\.(\d+)(?:[-+][0-9A-Za-z.-]+)?$`)
	reCargoPkgVer    = regexp.MustCompile(`(?m)^(\s*version\s*=\s*")([^"]+)(")`)
	rePkgJSONVer     = regexp.MustCompile(`(?m)^(\s*"version"\s*:\s*")([^"]+)(")`)
	rePkgLockRootVer = regexp.MustCompile(`(?m)^(\s*"version"\s*:\s*")([^"]+)(")`)
)

func incrementPatchVersion(current string) (string, error) {
	m := reSemverStrict.FindStringSubmatch(strings.TrimSpace(current))
	if m == nil {
		return "", fmt.Errorf("cannot increment non-semver version %q", current)
	}
	patch, err := strconv.Atoi(m[3])
	if err != nil {
		return "", fmt.Errorf("parse patch version in %q: %w", current, err)
	}
	return fmt.Sprintf("%s.%s.%d", m[1], m[2], patch+1), nil
}

func validateExplicitVersion(ver string) (string, error) {
	ver = strings.TrimSpace(ver)
	if !reSemverStrict.MatchString(ver) {
		return "", fmt.Errorf("invalid version %q (expected MAJOR.MINOR.PATCH)", ver)
	}
	return ver, nil
}

// applyWorkspaceVersion reads Cargo.toml as the canonical version source,
// computes the target version (incrementing patch if explicitVersion == ""),
// writes it to Cargo.toml, and propagates it to rusticated-test/Cargo.toml,
// kabibi/vscode/package.json, and their lockfiles.
func applyWorkspaceVersion(ws, explicitVersion string) (oldVer, newVer string, err error) {
	rootCargoPath := filepath.Join(ws, "Cargo.toml")
	rootCargoBytes, err := os.ReadFile(rootCargoPath)
	if err != nil {
		return "", "", fmt.Errorf("read %s: %w", rootCargoPath, err)
	}
	oldVer, err = extractCargoVersion(string(rootCargoBytes))
	if err != nil {
		return "", "", fmt.Errorf("parse %s: %w", rootCargoPath, err)
	}

	if explicitVersion != "" {
		newVer, err = validateExplicitVersion(explicitVersion)
		if err != nil {
			return "", "", err
		}
	} else {
		newVer, err = incrementPatchVersion(oldVer)
		if err != nil {
			return "", "", err
		}
	}

	if err := propagateVersionFiles(ws, newVer); err != nil {
		return "", "", err
	}
	if err := refreshVersionLockfiles(ws, newVer); err != nil {
		return "", "", err
	}
	return oldVer, newVer, nil
}

func propagateVersionFiles(ws, newVer string) error {
	cargoFiles := []string{
		filepath.Join(ws, "Cargo.toml"),
		filepath.Join(ws, "rusticated-test", "Cargo.toml"),
	}
	for _, p := range cargoFiles {
		if err := replaceFirstRegexGroup(p, reCargoPkgVer, newVer); err != nil {
			return err
		}
	}

	pkgJSONPath := filepath.Join(ws, "kabibi", "vscode", "package.json")
	if err := replaceFirstRegexGroup(pkgJSONPath, rePkgJSONVer, newVer); err != nil {
		return err
	}

	pkgLockPath := filepath.Join(ws, "kabibi", "vscode", "package-lock.json")
	if _, err := os.Stat(pkgLockPath); err == nil {
		if err := updatePackageLockVersion(pkgLockPath, newVer); err != nil {
			return err
		}
	}
	return nil
}

func refreshVersionLockfiles(ws, newVer string) error {
	if _, err := exec.LookPath("cargo"); err == nil {
		for _, dir := range []string{ws, filepath.Join(ws, "rusticated-test")} {
			cmd := exec.Command("cargo", "update", "--workspace", "--offline")
			cmd.Dir = dir
			if out, err := cmd.CombinedOutput(); err != nil {
				// Retry without --offline when the local crates.io index lacks a
				// workspace dependency (e.g., fresh worktree or alternate CARGO_HOME).
				onlineCmd := exec.Command("cargo", "update", "--workspace")
				onlineCmd.Dir = dir
				if onlineOut, onlineErr := onlineCmd.CombinedOutput(); onlineErr != nil {
					return fmt.Errorf("cargo update --workspace in %s failed (offline: %v\n%s; online: %w\n%s)",
						dir, err, strings.TrimSpace(string(out)), onlineErr, strings.TrimSpace(string(onlineOut)))
				}
			}
		}
	}
	_ = newVer
	return nil
}

func extractCargoVersion(content string) (string, error) {
	m := reCargoPkgVer.FindStringSubmatch(content)
	if len(m) < 3 {
		return "", fmt.Errorf("missing version = \"...\" field")
	}
	return m[2], nil
}

func replaceFirstRegexGroup(path string, re *regexp.Regexp, newVal string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	content := string(data)
	loc := re.FindStringSubmatchIndex(content)
	if loc == nil {
		return fmt.Errorf("version field not found in %s", path)
	}
	updated := content[:loc[4]] + newVal + content[loc[5]:]
	if updated == content {
		return nil
	}
	if err := os.WriteFile(path, []byte(updated), 0o644); err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}

// updatePackageLockVersion updates the top-level "version" and packages[""].version
// in package-lock.json without touching dependency entries.
func updatePackageLockVersion(path, newVal string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	content := string(data)
	updated := content
	offset := 0
	for i := 0; i < 2; i++ {
		loc := rePkgLockRootVer.FindStringSubmatchIndex(updated[offset:])
		if loc == nil {
			if i == 0 {
				return fmt.Errorf("top-level version field not found in %s", path)
			}
			break
		}
		start := offset + loc[4]
		end := offset + loc[5]
		updated = updated[:start] + newVal + updated[end:]
		offset = start + len(newVal)
	}
	if updated == content {
		return nil
	}
	if err := os.WriteFile(path, []byte(updated), 0o644); err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}
