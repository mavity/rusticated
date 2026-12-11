package main

import (
	"fmt"
	"path"
	"strings"
)

type mountSourceKind int

const (
	mountSourceLocalFile mountSourceKind = iota
	mountSourceURL
	mountSourceToolchainGo
	mountSourceToolchainRust
	mountSourceToolchainC
	mountSourceToolchainZig
)

func (k mountSourceKind) isToolchain() bool {
	return k == mountSourceToolchainGo ||
		k == mountSourceToolchainRust ||
		k == mountSourceToolchainC ||
		k == mountSourceToolchainZig
}

type MountSpec struct {
	MountPath string
	Source    string
	Kind      mountSourceKind
}

func isWindowsDrivePath(s string) bool {
	if len(s) < 3 {
		return false
	}
	c := s[0]
	isAlpha := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
	return isAlpha && s[1] == ':' && (s[2] == '\\' || s[2] == '/')
}

func hasURLScheme(s string) bool {
	idx := strings.Index(s, "://")
	if idx <= 0 {
		return false
	}
	c0 := s[0]
	if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')) {
		return false
	}
	for i := 1; i < idx; i++ {
		c := s[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'
		if !ok {
			return false
		}
	}
	return true
}

func classifyMountSource(source string) mountSourceKind {
	switch source {
	case "go", "golang":
		return mountSourceToolchainGo
	case "rust":
		return mountSourceToolchainRust
	case "c":
		return mountSourceToolchainC
	case "zig":
		return mountSourceToolchainZig
	}
	if hasURLScheme(source) {
		return mountSourceURL
	}
	return mountSourceLocalFile
}

func normalizePosixMountPath(raw string) (string, error) {
	if raw == "" {
		return "", fmt.Errorf("empty mount path")
	}
	parts := strings.FieldsFunc(raw, func(r rune) bool { return r == '/' || r == '\\' })
	stack := make([]string, 0, len(parts))
	for _, seg := range parts {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			if len(stack) == 0 {
				return "", fmt.Errorf("mount path escapes root: %q", raw)
			}
			stack = stack[:len(stack)-1]
			continue
		}
		stack = append(stack, seg)
	}
	if len(stack) == 0 {
		return "/", nil
	}
	return "/" + strings.Join(stack, "/"), nil
}

func stripCompressionExtensions(name string) string {
	exts := []string{
		".tar.gz",
		".tar.xz",
		".tar.zst",
		".tar.bz2",
		".tgz",
		".txz",
		".tzst",
		".tbz2",
		".zip",
		".apk",
		".tar",
		".gz",
		".xz",
		".zst",
		".bz2",
		".git",
	}
	low := strings.ToLower(name)
	for _, ext := range exts {
		if strings.HasSuffix(low, ext) && len(name) > len(ext) {
			return name[:len(name)-len(ext)]
		}
	}
	return name
}

func defaultMountPath(source string, kind mountSourceKind) string {
	switch kind {
	case mountSourceToolchainGo:
		return "/opt/go"
	case mountSourceToolchainRust:
		return "/opt/rust"
	case mountSourceToolchainZig:
		return "/opt/zig"
	case mountSourceToolchainC:
		return "/"
	default:
		s := source
		if kind == mountSourceURL {
			if q := strings.IndexByte(s, '?'); q >= 0 {
				s = s[:q]
			}
			if h := strings.IndexByte(s, '#'); h >= 0 {
				s = s[:h]
			}
		}
		s = strings.TrimRight(s, "/\\")
		base := s
		if idx := strings.LastIndexAny(s, "/\\"); idx >= 0 {
			base = s[idx+1:]
		}
		stripped := stripCompressionExtensions(base)
		if stripped == "" {
			stripped = "mount"
		}
		return path.Clean("/opt/" + stripped)
	}
}

func parseMountParam(param string) (MountSpec, error) {
	if param == "" {
		return MountSpec{}, fmt.Errorf("empty --mount parameter")
	}

	var explicitMount string
	sourceRaw := param

	if !isWindowsDrivePath(param) && !hasURLScheme(param) {
		if colon := strings.IndexByte(param, ':'); colon >= 0 {
			left := param[:colon]
			right := param[colon+1:]
			if left == "" || right == "" {
				return MountSpec{}, fmt.Errorf("invalid --mount parameter %q", param)
			}
			explicitMount = left
			sourceRaw = right
		}
	}

	kind := classifyMountSource(sourceRaw)
	var mountPath string
	if explicitMount != "" {
		var err error
		mountPath, err = normalizePosixMountPath(explicitMount)
		if err != nil {
			return MountSpec{}, err
		}
	} else {
		mountPath = defaultMountPath(sourceRaw, kind)
	}
	return MountSpec{
		MountPath: mountPath,
		Source:    sourceRaw,
		Kind:      kind,
	}, nil
}
