package mount

import (
	"errors"
	"os"
	"path"
	"strings"
)

type SourceKind uint8

const (
	SourceToolchainGo SourceKind = iota
	SourceToolchainRust
	SourceToolchainC
	SourceToolchainZig
	SourceToolchainPython
	SourceToolchainNode
	SourceURL
	SourceLocalFile
)

func (k SourceKind) IsToolchain() bool {
	switch k {
	case SourceToolchainGo, SourceToolchainRust, SourceToolchainC, SourceToolchainZig, SourceToolchainPython, SourceToolchainNode:
		return true
	default:
		return false
	}
}

func (k SourceKind) String() string {
	switch k {
	case SourceToolchainGo:
		return "toolchain_go"
	case SourceToolchainRust:
		return "toolchain_rust"
	case SourceToolchainC:
		return "toolchain_c"
	case SourceToolchainZig:
		return "toolchain_zig"
	case SourceToolchainPython:
		return "toolchain_python"
	case SourceToolchainNode:
		return "toolchain_node"
	case SourceURL:
		return "url"
	case SourceLocalFile:
		return "local_file"
	default:
		return "unknown"
	}
}

type MountSpec struct {
	MountPath string
	Source    string
	Kind      SourceKind
}

var (
	ErrInvalidMountPath = errors.New("invalid mount path")
	ErrInvalidMountSpec = errors.New("invalid mount spec")
	ErrMissingMountVal  = errors.New("missing value for --mount")
)

func IsWindowsDrivePath(s string) bool {
	if len(s) < 3 {
		return false
	}
	c := s[0]
	isAlpha := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
	return isAlpha && s[1] == ':' && (s[2] == '\\' || s[2] == '/')
}

func HasURLScheme(s string) bool {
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
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'
		if !ok {
			return false
		}
	}
	return true
}

func ClassifySource(source string) SourceKind {
	switch source {
	case "go", "golang":
		return SourceToolchainGo
	case "rust":
		return SourceToolchainRust
	case "c", "crt-musl":
		return SourceToolchainC
	case "zig":
		return SourceToolchainZig
	case "python":
		return SourceToolchainPython
	case "node":
		return SourceToolchainNode
	}
	if HasURLScheme(source) {
		return SourceURL
	}
	return SourceLocalFile
}

func NormalizePosixMountPath(raw string) (string, error) {
	if raw == "" {
		return "", ErrInvalidMountPath
	}
	var parts []string
	for _, seg := range strings.FieldsFunc(raw, func(r rune) bool { return r == '/' || r == '\\' }) {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			if len(parts) == 0 {
				return "", ErrInvalidMountPath
			}
			parts = parts[:len(parts)-1]
			continue
		}
		parts = append(parts, seg)
	}
	if len(parts) == 0 {
		return "/", nil
	}
	return "/" + strings.Join(parts, "/"), nil
}

func StripCompressionExtensions(name string) string {
	exts := []string{
		".tar.gz", ".tar.xz", ".tar.zst", ".tar.bz2",
		".tgz", ".txz", ".tzst", ".tbz2",
		".zip", ".apk", ".tar", ".gz", ".xz", ".zst", ".bz2", ".git",
	}
	lower := strings.ToLower(name)
	for _, ext := range exts {
		if strings.HasSuffix(lower, ext) && len(name) > len(ext) {
			return name[:len(name)-len(ext)]
		}
	}
	return name
}

func DefaultMountPath(source string, kind SourceKind) string {
	switch kind {
	case SourceToolchainGo:
		return "/opt/go"
	case SourceToolchainRust:
		return "/opt/rust"
	case SourceToolchainZig:
		return "/opt/zig"
	case SourceToolchainC, SourceToolchainPython, SourceToolchainNode:
		return "/"
	default:
		s := source
		if kind == SourceURL {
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
		stripped := StripCompressionExtensions(base)
		if stripped == "" {
			stripped = "mount"
		}
		return path.Join("/opt", stripped)
	}
}

func ParseMountParam(param string) (MountSpec, error) {
	if param == "" {
		return MountSpec{}, ErrInvalidMountSpec
	}
	explicitMount := ""
	sourceRaw := param
	if !IsWindowsDrivePath(param) && !HasURLScheme(param) {
		if colon := strings.IndexByte(param, ':'); colon >= 0 {
			left := param[:colon]
			right := param[colon+1:]
			if left == "" || right == "" {
				return MountSpec{}, ErrInvalidMountSpec
			}
			explicitMount = left
			sourceRaw = right
		}
	}
	kind := ClassifySource(sourceRaw)
	var mountPath string
	var err error
	if explicitMount != "" {
		mountPath, err = NormalizePosixMountPath(explicitMount)
		if err != nil {
			return MountSpec{}, err
		}
	} else {
		mountPath = DefaultMountPath(sourceRaw, kind)
	}
	return MountSpec{
		MountPath: mountPath,
		Source:    sourceRaw,
		Kind:      kind,
	}, nil
}

// SplitMountArgs extracts --mount <val> / --mount=<val> from args (preserving
// argv[0] and anything after "--").
func SplitMountArgs(args []string) (specs []string, filtered []string, err error) {
	passthrough := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if i == 0 {
			filtered = append(filtered, arg)
			continue
		}
		if !passthrough && arg == "--" {
			passthrough = true
			filtered = append(filtered, arg)
			continue
		}
		if !passthrough && arg == "--mount" {
			if i+1 >= len(args) {
				return nil, nil, ErrMissingMountVal
			}
			specs = append(specs, args[i+1])
			i++
			continue
		}
		if !passthrough && strings.HasPrefix(arg, "--mount=") {
			specs = append(specs, strings.TrimPrefix(arg, "--mount="))
			continue
		}
		filtered = append(filtered, arg)
	}
	return specs, filtered, nil
}

// MergeMountEnv applies toolchain environment variables and prepends mount bin
// directories to PATH using pathListSep (defaults to os.PathListSeparator).
func MergeMountEnv(base map[string]string, specs []MountSpec, pathListSep byte) map[string]string {
	out := make(map[string]string, len(base)+8)
	for k, v := range base {
		out[k] = v
	}
	if pathListSep == 0 {
		pathListSep = os.PathListSeparator
	}
	sep := string(pathListSep)

	var pathPrefixes []string
	var ldPaths []string
	addPath := func(p string) {
		for _, existing := range pathPrefixes {
			if existing == p {
				return
			}
		}
		pathPrefixes = append(pathPrefixes, p)
	}
	addLD := func(p string) {
		for _, existing := range ldPaths {
			if existing == p {
				return
			}
		}
		ldPaths = append(ldPaths, p)
	}

	for _, sp := range specs {
		switch sp.Kind {
		case SourceToolchainC:
			addPath(path.Join(sp.MountPath, "usr/bin"))
		case SourceToolchainZig:
			addPath(sp.MountPath)
			if out["ZIG_GLOBAL_CACHE_DIR"] == "" {
				out["ZIG_GLOBAL_CACHE_DIR"] = "/tmp/zig-cache"
			}
		case SourceToolchainGo:
			addPath(path.Join(sp.MountPath, "bin"))
			if out["GOROOT"] == "" {
				out["GOROOT"] = sp.MountPath
			}
			if out["CGO_ENABLED"] == "" {
				out["CGO_ENABLED"] = "0"
			}
			if out["GOCACHE"] == "" {
				out["GOCACHE"] = "/tmp/go-cache"
			}
			if out["GOPATH"] == "" {
				out["GOPATH"] = "/home/user/go"
			}
		case SourceToolchainRust:
			addPath(path.Join(sp.MountPath, "bin"))
			if out["CARGO_HOME"] == "" {
				out["CARGO_HOME"] = "/home/user/.cargo"
			}
			addLD("/lib")
			addLD("/usr/lib")
			addLD(path.Join(sp.MountPath, "lib"))
		case SourceToolchainPython:
			addPath("/usr/bin")
			if out["PYTHONDONTWRITEBYTECODE"] == "" {
				out["PYTHONDONTWRITEBYTECODE"] = "1"
			}
			if out["SSL_CERT_FILE"] == "" {
				out["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
			}
			addLD("/lib")
			addLD("/usr/lib")
		case SourceToolchainNode:
			addPath("/usr/bin")
			if out["SSL_CERT_FILE"] == "" {
				out["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
			}
			addLD("/lib")
			addLD("/usr/lib")
		}
	}

	if len(pathPrefixes) > 0 {
		existing := out["PATH"]
		if existing != "" {
			out["PATH"] = strings.Join(pathPrefixes, sep) + sep + existing
		} else {
			out["PATH"] = strings.Join(pathPrefixes, sep)
		}
	}
	if len(ldPaths) > 0 {
		existing := out["LD_LIBRARY_PATH"]
		if existing != "" {
			out["LD_LIBRARY_PATH"] = strings.Join(ldPaths, ":") + ":" + existing
		} else {
			out["LD_LIBRARY_PATH"] = strings.Join(ldPaths, ":")
		}
	}
	return out
}
