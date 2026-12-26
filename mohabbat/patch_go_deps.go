package mohabbat

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"unicode"

	regast "mohabbat/mohabbat/regast"
)

// jitDirName is the conventional subdirectory inside mohabbat that holds
// on-demand-hydrated, gate-flipped copies of third-party modules.
const jitDirName = "rusticated-jit"

// unixLikeBuildKeywords are Unix OS identifiers whose presence in a build
// constraint triggers a gate-flip to add wasip1.
var unixLikeBuildKeywords = []string{
	"unix", "linux", "darwin", "freebsd", "netbsd", "openbsd",
	"dragonfly", "solaris", "aix", "zos", "tamago",
}

// unixKeywordRe matches any Unix-like build keyword as a whole word.
var unixKeywordRe = regexp.MustCompile(`\b(unix|linux|darwin|freebsd|netbsd|openbsd|dragonfly|solaris|aix|zos|tamago)\b`)

// unixLikeSuffixes lists filename endings that correspond to actual Go GOOS
// values and are therefore excluded by Go's filename-based build constraints
// when GOOS=wasip1. These files need an overlay alias (_wasip1.go) to be
// visible to the wasip1 build.
//
// NOTE: _unix.go and _posix.go are intentionally NOT here. "unix" and
// "posix" are NOT Go GOOS values, so file names like foo_unix.go carry no
// implicit build constraint from the filename. Their build behaviour is
// governed entirely by their explicit //go:build tags, which flipGoFileTags
// handles directly.
var unixLikeSuffixes = []string{
	"_linux.go", "_darwin.go", "_freebsd.go",
	"_netbsd.go", "_openbsd.go", "_dragonfly.go", "_solaris.go", "_aix.go",
}

// jitTarget describes a module flagged for JIT hydration.
type jitTarget struct {
	module string // e.g. "github.com/u-root/u-root"
	jitDir string // absolute path to the JIT module directory
}

// depPatchResult holds the outputs of applyWasip1DepPatches.
type depPatchResult struct {
	overlayExtra map[string]string // additional overlay Replace entries for suffix-flip aliases
}

// applyWasip1DepPatches scans the project go.mod for replace directives whose
// target path contains the mohabbat rusticated-jit convention. For each one it
// finds, it hydrates (or reuses a valid cached copy of) the module from
// GOMODCACHE, applies generic build-tag gate flips, and returns the extra
// overlay Replace entries needed for suffix-flip aliases.
func applyWasip1DepPatches(ws, projectDir, goroot string) (*depPatchResult, error) {
	jitBase := filepath.Join(ws, "mohabbat", jitDirName)

	gomodPath := filepath.Join(projectDir, "go.mod")
	gomodContent, err := os.ReadFile(gomodPath)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", gomodPath, err)
	}

	targets := parseJitTargets(string(gomodContent), jitBase)
	if len(targets) == 0 {
		return &depPatchResult{}, nil
	}

	goBin := goBinFromRoot(goroot)
	gomodcache, err := getGoModCache(goBin)
	if err != nil {
		return nil, err
	}

	overlayExtra := map[string]string{}

	for _, target := range targets {
		version, ok := modVersionFromGomod(string(gomodContent), target.module)
		if !ok {
			fmt.Printf("🍆  wasip1 JIT: %s not in go.mod require, skipping\n", target.module)
			continue
		}

		encoded := encodeModPath(target.module)
		srcDir := filepath.Join(gomodcache, encoded+"@"+version)
		if _, err := os.Stat(srcDir); err != nil {
			fmt.Printf("🍆  wasip1 JIT: downloading %s@%s\n", target.module, version)
			dlCmd := exec.Command(goBin, "mod", "download", target.module+"@"+version)
			if out, dlErr := dlCmd.CombinedOutput(); dlErr != nil {
				fmt.Printf("🍆  wasip1 JIT: failed to download %s@%s: %v\n%s\n", target.module, version, dlErr, string(out))
				continue
			}
			if _, err := os.Stat(srcDir); err != nil {
				if _, err := os.Stat(srcDir); err != nil {
					fmt.Printf("🍆 wasip1 JIT: %s@%s not in GOMODCACHE, skipping\n", target.module, version)
					continue
				}

				fmt.Printf("🍆 wasip1 JIT: downloading %s@%s\n", target.module, version)
				dlCmd := exec.Command(goBin, "mod", "download", target.module+"@"+version)
				if out, dlErr := dlCmd.CombinedOutput(); dlErr != nil {
					fmt.Printf("🍆 wasip1 JIT: failed to download %s@%s: %v\n%s\n", target.module, version, dlErr, string(out))
					continue
				}
			}

			if _, err := os.Stat(srcDir); err != nil {
				fmt.Printf("🍆 wasip1 JIT: %s@%s not in GOMODCACHE, skipping\n", target.module, version)
				continue
			}
		}

		// Load source files from srcDir into memory, apply all patches and gate flips
		// in memory, and flush each resulting file to target.jitDir once via writeFileIfChanged.
		files, err := loadDirIntoMemory(srcDir)
		if err != nil {
			return nil, fmt.Errorf("load %s: %w", target.module, err)
		}

		// Phase 1: Structural API translations using regast.
		var patches []regastPatch
		patches = append(patches, regastPatch{pat: `⦅unix \. Major⦆`, repl: `syscall.Major`})
		patches = append(patches, regastPatch{pat: `⦅unix \. Minor⦆`, repl: `syscall.Minor`})
		if target.module == "github.com/u-root/u-root" {
			patches = append(patches, regastPatch{pat: `⦅"golang.org/x/sys/unix"⦆`, repl: `"syscall"`})
		}

		for rel, data := range files {
			if strings.HasSuffix(rel, ".go") {
				if patched, err := patchGoStr(string(data), patches); err == nil {
					files[rel] = []byte(patched)
				}
			}
		}

		if isKabibiClipboardDependency(target.module, string(gomodContent)) {
			if err := patchAtottoClipboardInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s for Kabibi: %w", target.module, err)
			}
		}

		if target.module == "github.com/go-git/go-git/v5" {
			addGoGitWasip1Compatibility(files)
		}

		if target.module == "github.com/adrianliechti/go-git" {
			if err := patchAdrianLiechtiGoGitInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s: %w", target.module, err)
			}
		}

		if target.module == "github.com/go-git/go-billy/v5" {
			if err := patchGoBillyInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s: %w", target.module, err)
			}
		}

		if target.module == "github.com/cyphar/filepath-securejoin" {
			if err := patchFilepathSecurejoinInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s: %w", target.module, err)
			}
		}

		if target.module == "mvdan.cc/sh/v3" {
			if err := patchMvdanEjectInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s for shell ejection: %w", target.module, err)
			}
			if err := patchMvdanKillBuiltinInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s: %w", target.module, err)
			}
			if err := patchMvdanUmaskBuiltinInMemory(files); err != nil {
				return nil, fmt.Errorf("patch %s: %w", target.module, err)
			}
		}

		// SPECIAL CASE: go-isatty
		if strings.HasSuffix(filepath.ToSlash(target.jitDir), "github.com/mattn/go-isatty") {
			for _, fname := range []string{
				"isatty_others.go", "isatty_bsd.go",
				"isatty_tcgets.go", "isatty_tiocgwinsz.go",
				"isatty_solaris.go", "isatty_plan9.go",
			} {
				if data, ok := files[fname]; ok {
					files[fname] = []byte(addWasip1ExclusionToTag(string(data)))
				}
			}
			wasip1Src := "//go:build wasip1\n\npackage isatty\n\nimport \"syscall\"\n\n" +
				"// IsTerminal reports whether fd is a terminal, using rusticated-go's Isatty.\n" +
				"func IsTerminal(fd uintptr) bool {\n\treturn syscall.Isatty(fd)\n}\n\n" +
				"// IsCygwinTerminal always returns false on wasip1.\n" +
				"func IsCygwinTerminal(fd uintptr) bool {\n\treturn false\n}\n"
			files["isatty_rusticated_wasip1.go"] = []byte(wasip1Src)
		}

		// SPECIAL CASE: termenv constants_solaris.go
		if strings.Contains(target.jitDir, "termenv") {
			if data, ok := files["constants_solaris.go"]; ok {
				content := string(data)
				if !strings.Contains(content, "//go:build") {
					files["constants_solaris.go"] = []byte("//go:build solaris\n\n" + content)
				}
			}
			patchTermenvColorProfileInMemory(files)
		}

		// SPECIAL CASE: golang.org/x/sys/unix — inject rusticated constants and types for wasip1.
		if strings.HasSuffix(filepath.ToSlash(target.jitDir), "golang.org/x/sys") {
			if err := removeStaleXSysCPUAliases(target.jitDir, files); err != nil {
				return nil, fmt.Errorf("clean stale x/sys/cpu aliases: %w", err)
			}
			zerrorsRel := "unix/zerrors_rusticated_wasip1.go"
			zerrorsContent := `// Code generated by mohabbat JIT. DO NOT EDIT.

//go:build wasip1

package unix

import (
	"syscall"
	"unsafe"
)

const (
	IGNBRK = 0x1
	BRKINT = 0x2
	IGNPAR = 0x4
	PARMRK = 0x8
	INPCK  = 0x10
	ISTRIP = 0x20
	INLCR  = 0x40
	IGNCR  = 0x80
	ICRNL  = 0x100
	IUCLC  = 0x200
	IXON   = 0x400
	IXANY  = 0x800
	IXOFF  = 0x1000
	IMAXBEL = 0x2000
	IUTF8  = 0x4000
	OPOST  = 0x1
	OLCUC  = 0x2
	ONLCR  = 0x4
	OCRNL  = 0x8
	ONOCR  = 0x10
	ONLRET = 0x20
	OFILL  = 0x40
	OFDEL  = 0x80
	B0     = 0x0
	B50    = 0x1
	B75    = 0x2
	B110   = 0x3
	B134   = 0x4
	B150   = 0x5
	B200   = 0x6
	B300   = 0x7
	B600   = 0x8
	B1200  = 0x9
	B1800  = 0xa
	B2400  = 0xb
	B4800  = 0xc
	B9600  = 0xd
	B19200 = 0xe
	B38400 = 0xf
	CSIZE  = 0x30
	CS5    = 0x0
	CS6    = 0x10
	CS7    = 0x20
	CS8    = 0x30
	CSTOPB = 0x40
	CREAD  = 0x80
	PARENB = 0x100
	PARODD = 0x200
	HUPCL  = 0x400
	CLOCAL = 0x800
	ISIG   = 0x1
	ICANON = 0x2
	ECHO   = 0x8
	ECHOE  = 0x10
	ECHOK  = 0x20
	ECHONL = 0x40
	NOFLSH = 0x80
	TOSTOP = 0x100
	IEXTEN = 0x8000
	VMIN   = 0x6
	VTIME  = 0x5
	TCGETS      = 0x5401
	TCSETS      = 0x5402
	TCSETSW     = 0x5403
	TCSETSF     = 0x5404
	TIOCGWINSZ  = 0x5413
	TIOCSWINSZ  = 0x5414
	TIOCGETA = 0x5401
	TIOCSETA = 0x5402
	TCGPGRP = 0x5414
	TIOCGPGRP = 0x5414
	SYS_IOCTL = 16
	ioctlReadTermios = 0x5401
	ioctlWriteTermios = 0x5402
)

func Read(fd int, p []byte) (n int, err error) { return syscall.Read(fd, p) }
func Write(fd int, p []byte) (n int, err error) { return syscall.Write(fd, p) }
func Close(fd int) error { return syscall.Close(fd) }

func Getpgrp() (pgrp int) { return 0 }

type FdSet struct { Bits [32]int32 }
func (s *FdSet) Set(fd int) { s.Bits[fd/31] |= (1 << (uint(fd) % 31)) }
func Select(nfd int, r *FdSet, w *FdSet, e *FdSet, timeout *Timeval) (n int, err error) { return 0, nil }
func NsecToTimeval(nsec int64) Timeval { return Timeval{Sec: nsec / 1e9, Usec: (nsec % 1e9) / 1e3} }

type Termios struct {
	Iflag  uint32
	Oflag  uint32
	Cflag  uint32
	Lflag  uint32
	Line   uint8
	Cc     [32]uint8
	Ispeed uint32
	Ospeed uint32
}

type Winsize struct {
	Row    uint16
	Col    uint16
	Xpixel uint16
	Ypixel uint16
}

type Errno = syscall.Errno
const (
	EINVAL = syscall.EINVAL
	ENOTTY = syscall.ENOTTY
	EAGAIN = syscall.EAGAIN
	ENOENT = syscall.ENOENT
	EINTR  = syscall.EINTR
	Eintr  = syscall.EINTR
)
type Iovec struct { Base *byte; Len uint64 }
type Rlimit struct { Cur uint64; Max uint64 }
type Timeval struct { Sec int64; Usec int64 }
type Timespec struct { Sec int64; Nsec int64 }
type Stat_t = syscall.Stat_t
func Stat(path string, stat *Stat_t) error { return syscall.Stat(path, stat) }
func Lstat(path string, stat *Stat_t) error { return syscall.Lstat(path, stat) }
func Fstat(fd int, stat *Stat_t) error { return syscall.Fstat(fd, stat) }
func Fstatat(dirfd int, path string, stat *Stat_t, flags int) error {
	return syscall.Fstatat(dirfd, path, stat, flags)
}
func setTimespec(sec, nsec int64) Timespec { return Timespec{Sec: sec, Nsec: nsec} }
func NsecToTimespec(nsec int64) Timespec {
	sec := nsec / 1e9
	nsec %= 1e9
	if nsec < 0 { nsec += 1e9; sec-- }
	return Timespec{Sec: sec, Nsec: nsec}
}
func TimespecToNsec(ts Timespec) int64 { return ts.Sec*1e9 + ts.Nsec }
var errorList = [...]struct {
	num  Errno
	name string
	desc string
}{}
var signalList = [...]struct {
	num  syscall.Signal
	name string
	desc string
}{}

type _Socklen uint32
type RawSockaddrInet4 struct {
	Family uint16
	Port   uint16
	Addr   [4]byte
	Zero   [8]uint8
}
type RawSockaddrInet6 struct {
	Family   uint16
	Port     uint16
	Flowinfo uint32
	Addr     [16]byte
	Scope_id uint32
}
type RawSockaddrUnix struct {
	Family uint16
	Path   [108]int8
}
type RawSockaddr struct {
	Family uint16
	Data   [14]int8
}
type RawSockaddrAny struct {
	Addr RawSockaddr
	Pad  [96]int8
}
type _RawSockaddrAny struct {
	Addr RawSockaddr
	Pad  [96]int8
}
type IPMreq struct {
	Multiaddr [4]byte
	Interface [4]byte
}
type IPv6Mreq struct {
	Multiaddr [16]byte
	Interface uint32
}
type IPv6MTUInfo struct {
	Addr RawSockaddrInet6
	Mtu  uint32
}
type ICMPv6Filter struct {
	Data [8]uint32
}
type Linger struct {
	Onoff  int32
	Linger int32
}

func itoa(v int) string {
	if v == 0 { return "0" }
	var buf [20]byte
	i := len(buf) - 1
	for v > 0 {
		buf[i] = byte(v%10) + '0'
		v /= 10
		i--
	}
	return string(buf[i+1:])
}

func ioctl(fd int, req uint, arg uintptr) error {
	_, _, err := RawSyscall(SYS_IOCTL, uintptr(fd), uintptr(req), arg)
	if err != 0 { return err }
	return nil
}
func ioctlPtr(fd int, req uint, arg unsafe.Pointer) error { return ioctl(fd, req, uintptr(arg)) }
func RawSyscall(trap, a1, a2, a3 uintptr) (r1, r2 uintptr, err Errno) {
	r1, r2, e := syscall.RawSyscall(trap, a1, a2, a3)
	return r1, r2, Errno(e)
}
`
			files[zerrorsRel] = []byte(zerrorsContent)
		}

		// SPECIAL CASE: u-root pkg/ls platform files sometimes lack build guards.
		if strings.HasSuffix(filepath.ToSlash(target.jitDir), "github.com/u-root/u-root") {
			for _, f := range []string{"fileinfo_linux.go", "fileinfo_openbsd.go", "fileinfo_unix.go"} {
				rel := "pkg/ls/" + f
				if data, ok := files[rel]; ok {
					content := string(data)
					if !strings.Contains(content, "//go:build") && !strings.Contains(content, "// +build") {
						tag := "!plan9 && !windows && !tamago"
						if f == "fileinfo_linux.go" {
							tag = "linux"
						} else if f == "fileinfo_openbsd.go" {
							tag = "openbsd"
						}
						files[rel] = []byte("//go:build " + tag + "\n\n" + content)
					}
				}
			}
			fsRel := "pkg/ls/filestring_unix.go"
			if data, ok := files[fsRel]; ok {
				content := string(data)
				if strings.Contains(content, "syscall.Major") {
					content = strings.ReplaceAll(content, "syscall.Major(fi.Rdev)", "uint32((fi.Rdev>>24)&0xff)")
					content = strings.ReplaceAll(content, "syscall.Minor(fi.Rdev)", "uint32(fi.Rdev&0xffffff)")
					content = strings.ReplaceAll(content, "\t\"syscall\"\n", "")
					files[fsRel] = []byte(content)
				}
			}
		}

		var sfx [][2]string
		// mvdan/sh's !unix implementations work for wasip1; broadening its
		// Unix-only tags also selects implementations that need Unix syscalls.
		if target.module != "github.com/go-git/go-git/v5" &&
			target.module != "github.com/adrianliechti/go-git" &&
			target.module != "github.com/go-git/go-billy/v5" &&
			target.module != "github.com/mattn/go-isatty" &&
			target.module != "mvdan.cc/sh/v3" {
			sfx = applyGateFlipsInMemory(target.jitDir, files)
		}
		for _, sf := range sfx {
			overlayExtra[sf[0]] = sf[1]
		}

		changedCount, err := flushJitFilesIfChanged(target.jitDir, files)
		if err != nil {
			return nil, fmt.Errorf("flush %s: %w", target.module, err)
		}
		if changedCount > 0 {
			fmt.Printf("🍆  wasip1 JIT: target module %s -> %s (%d files updated)\n", target.module, target.jitDir, changedCount)
		}
	}

	return &depPatchResult{overlayExtra: overlayExtra}, nil
}

func parseJitTargets(gomodContent, jitBase string) []jitTarget {
	marker := "/rusticated-jit/"
	var targets []jitTarget
	inReplace := false
	for _, raw := range strings.Split(gomodContent, "\n") {
		line := strings.TrimSpace(raw)
		if line == "" {
			continue
		}
		if line == "replace (" {
			inReplace = true
			continue
		}
		if inReplace && line == ")" {
			inReplace = false
			continue
		}

		if inReplace {
			parts := strings.SplitN(line, " => ", 2)
			if len(parts) == 2 {
				replacePath := strings.TrimSpace(parts[1])
				if strings.Contains(filepath.ToSlash(replacePath), marker) {
					lhs := strings.Fields(parts[0])
					if len(lhs) > 0 {
						mod := lhs[0]
						jitDir := filepath.Join(jitBase, filepath.FromSlash(mod))
						targets = append(targets, jitTarget{module: mod, jitDir: jitDir})
					}
				}
			}
		} else if strings.HasPrefix(line, "replace ") {
			parts := strings.SplitN(line, " => ", 2)
			if len(parts) == 2 {
				replacePath := strings.TrimSpace(parts[1])
				if strings.Contains(filepath.ToSlash(replacePath), marker) {
					lhs := strings.Fields(strings.TrimPrefix(parts[0], "replace "))
					if len(lhs) > 0 {
						mod := lhs[0]
						jitDir := filepath.Join(jitBase, filepath.FromSlash(mod))
						targets = append(targets, jitTarget{module: mod, jitDir: jitDir})
					}
				}
			}
		}
	}
	return targets
}

func getGoModCache(goBin string) (string, error) {
	out, err := exec.Command(goBin, "env", "GOMODCACHE").Output()
	if err != nil {
		return "", fmt.Errorf("go env GOMODCACHE: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

func writeFileIfChanged(path string, content []byte) error {
	return writeFileIfChangedMode(path, content, 0o644)
}

func writeFileIfChangedMode(path string, content []byte, perm os.FileMode) error {
	if existing, err := os.ReadFile(path); err == nil && bytes.Equal(existing, content) {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	_ = os.Chmod(path, perm)
	return os.WriteFile(path, content, perm)
}

func loadDirIntoMemory(srcDir string) (map[string][]byte, error) {
	files := make(map[string][]byte)
	err := filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		files[filepath.ToSlash(rel)] = data
		return nil
	})
	return files, err
}

func flushJitFilesIfChanged(dstDir string, files map[string][]byte) (int, error) {
	// Clean up any leftover stamp file if present from an older run.
	_ = os.Remove(filepath.Join(dstDir, ".mohabbat-jit-stamp.json"))

	changed := 0
	for rel, content := range files {
		dst := filepath.Join(dstDir, filepath.FromSlash(rel))
		if existing, err := os.ReadFile(dst); err == nil && bytes.Equal(existing, content) {
			continue
		}
		if err := writeFileIfChanged(dst, content); err != nil {
			return changed, err
		}
		changed++
	}
	return changed, nil
}

func applyGateFlipsInMemory(jitDir string, files map[string][]byte) [][2]string {
	var keys []string
	for rel := range files {
		if strings.HasSuffix(rel, ".go") {
			keys = append(keys, rel)
		}
	}
	for i := 0; i < len(keys); i++ {
		for j := i + 1; j < len(keys); j++ {
			if keys[i] > keys[j] {
				keys[i], keys[j] = keys[j], keys[i]
			}
		}
	}

	var flips [][2]string
	for _, rel := range keys {
		if virtualRel := suffixFlipTargetInMemory(jitDir, rel, files); virtualRel != "" {
			files[virtualRel] = append([]byte(nil), files[rel]...)
			virtualAbs := filepath.Join(jitDir, filepath.FromSlash(virtualRel))
			origAbs := filepath.Join(jitDir, filepath.FromSlash(rel))
			flips = append(flips, [2]string{canonPath(virtualAbs), canonPath(origAbs)})
		}
		flipGoFileTagsInMemory(jitDir, rel, files)
	}
	return flips
}

func joinSlashRel(dir, base string) string {
	if dir == "." || dir == "" {
		return base
	}
	return dir + "/" + base
}

func suffixFlipTargetInMemory(jitDir, rel string, files map[string][]byte) string {
	fullSlash := filepath.ToSlash(filepath.Join(jitDir, filepath.FromSlash(rel)))
	if strings.Contains(fullSlash, "golang.org/x/sys/unix") {
		return ""
	}
	if isXSysCPUFile(jitDir, rel) {
		return ""
	}
	base := pathBaseSlash(rel)
	dir := pathDirSlash(rel)
	for _, sfx := range unixLikeSuffixes {
		if strings.HasSuffix(base, sfx) {
			stem := base[:len(base)-len(sfx)]
			otherFiles := []string{stem + "_other.go", stem + "_stub.go", stem + "_stubs.go", stem + "_unix.go"}
			for _, of := range otherFiles {
				if _, ok := files[joinSlashRel(dir, of)]; ok {
					return ""
				}
			}
			return joinSlashRel(dir, stem+"_wasip1.go")
		}
	}
	return ""
}

func pathBaseSlash(rel string) string {
	if idx := strings.LastIndexByte(rel, '/'); idx >= 0 {
		return rel[idx+1:]
	}
	return rel
}

func pathDirSlash(rel string) string {
	if idx := strings.LastIndexByte(rel, '/'); idx >= 0 {
		return rel[:idx]
	}
	return ""
}

func flipGoFileTagsInMemory(jitDir, rel string, files map[string][]byte) {
	fullSlash := filepath.ToSlash(filepath.Join(jitDir, filepath.FromSlash(rel)))
	base := pathBaseSlash(rel)
	dir := pathDirSlash(rel)

	if isXSysCPUFile(jitDir, rel) || strings.Contains(fullSlash, "github.com/mattn/go-isatty") {
		return
	}

	if strings.Contains(fullSlash, "golang.org/x/sys/unix") {
		isGeneric := false
		for _, g := range []string{
			"syscall.go", "ioctl_unsigned.go", "pagesize_unix.go",
			"env_unix.go", "mmap_unix.go", "race0.go",
		} {
			if base == g {
				isGeneric = true
				break
			}
		}
		if !isGeneric {
			return
		}
	}

	if strings.HasSuffix(base, "_unix.go") || base == "ioctl_unsigned.go" || base == "syscall_unix.go" {
		stem := base
		if strings.HasSuffix(base, "_unix.go") {
			stem = base[:len(base)-len("_unix.go")]
		} else {
			stem = strings.TrimSuffix(base, ".go")
		}

		if !strings.Contains(fullSlash, "golang.org/x/sys/unix") {
			sisters := []string{"_other.go", "_unsupported.go", "_stub.go", "_stubs.go", "_plan9.go", "_windows.go", "_wasm.go", "_tamago.go"}
			if base == "term_unix.go" {
				bsdRel := joinSlashRel(dir, "term_unix_bsd.go")
				if data, ok := files[bsdRel]; ok {
					files[bsdRel] = []byte(addWasip1ExclusionToTag(string(data)))
				}
			}
			for _, s := range sisters {
				sisterRel := joinSlashRel(dir, stem+s)
				if sisterRel != rel {
					if data, ok := files[sisterRel]; ok {
						files[sisterRel] = []byte(addWasip1ExclusionToTag(string(data)))
					}
				}
			}
		} else {
			sisters := []string{"_other.go", "_unsupported.go", "_stub.go", "_stubs.go", "_plan9.go", "_windows.go", "_wasm.go", "_tamago.go", "_bsd.go", "_unix_other.go", "_unix_bsd.go"}
			if base == "ioctl_unsigned.go" {
				sisters = append(sisters, "ioctl_signed.go")
			}
			for _, s := range sisters {
				sisterRel := joinSlashRel(dir, stem+s)
				if s == "ioctl_signed.go" {
					sisterRel = joinSlashRel(dir, "ioctl_signed.go")
				}
				if sisterRel != rel {
					if data, ok := files[sisterRel]; ok {
						files[sisterRel] = []byte(addWasip1ExclusionToTag(string(data)))
					}
				}
			}
		}
	}

	if strings.HasSuffix(fullSlash, "u-root/pkg/ls/fileinfo_unix.go") {
		tamagoRel := joinSlashRel(dir, "fileinfo_tamago.go")
		if data, ok := files[tamagoRel]; ok {
			files[tamagoRel] = []byte(addWasip1ExclusionToTag(string(data)))
		}
	}

	if data, ok := files[rel]; ok {
		files[rel] = []byte(flipTagsStr(string(data)))
	}
}

func isXSysCPUFile(jitDir, rel string) bool {
	fullSlash := filepath.ToSlash(filepath.Join(jitDir, filepath.FromSlash(rel)))
	return strings.Contains(fullSlash, "golang.org/x/sys/cpu/")
}

func removeStaleXSysCPUAliases(jitDir string, files map[string][]byte) error {
	for rel, source := range files {
		if !strings.HasPrefix(rel, "cpu/") {
			continue
		}
		base := pathBaseSlash(rel)
		dir := pathDirSlash(rel)
		for _, suffix := range unixLikeSuffixes {
			if !strings.HasSuffix(base, suffix) {
				continue
			}
			stem := base[:len(base)-len(suffix)]
			aliasRel := joinSlashRel(dir, stem+"_wasip1.go")
			if _, exists := files[aliasRel]; exists {
				continue
			}
			aliasPath := filepath.Join(jitDir, filepath.FromSlash(aliasRel))
			alias, err := os.ReadFile(aliasPath)
			if os.IsNotExist(err) || (err == nil && !bytes.Equal(alias, source)) {
				continue
			}
			if err != nil {
				return err
			}
			if err := os.Remove(aliasPath); err != nil {
				return err
			}
		}
	}
	return nil
}

// patchAdrianLiechtiGoGitInMemory applies deterministic wasip1/async-I/O
// performance and compatibility patches to github.com/adrianliechti/go-git:
//
//   - porcelain.go: add `git rm --ignore-unmatch`; switch (*repo).stage to
//     single-pass walkFilesTopDown, reuse unmergedPaths, and use stageFileCached
//     with shared idxByPath/now; switch (*gitRun).rm to indexEntriesByPath +
//     worktreeEntryCached.
//   - files.go: switch (*gitRun).clean to single-pass walkFilesTopDown.
//   - stash.go: switch (*repo).stashPush to worktreeSideCached, single-pass
//     walkFilesTopDown, and worktreeEntryCached.
//   - merge.go: switch (*repo).applyMerge to indexEntriesByPath +
//     worktreeEntryCached.
//   - worktree.go: add indexEntriesByPath, setEntryCached, and stageFileCached
//     (O(1) stage-0 index lookups/updates + stat-cache reuse); switch
//     addIgnored to walkFilesTopDown; switch switchTo and resetHard to
//     stat-cached worktree reads and O(1) index updates; optimize computeStatus
//     with single-pass walkFilesTopDown.
//   - diff.go / rename.go / inspect.go: stat-cache fast path (2s racy-clean
//     guard), rename hash index, and diff pre-filtering.
func patchAdrianLiechtiGoGitInMemory(files map[string][]byte) error {
	type textReplacement struct {
		old     string
		patched string
		label   string
	}
	applyReplacements := func(sourcePath string, replacements []textReplacement) error {
		data, ok := files[sourcePath]
		if !ok {
			return fmt.Errorf("%s is missing", sourcePath)
		}
		content := string(data)
		for _, r := range replacements {
			if n := strings.Count(content, r.old); n != 1 {
				return fmt.Errorf("expected exactly one %s in %s, found %d", r.label, sourcePath, n)
			}
			content = strings.Replace(content, r.old, r.patched, 1)
		}
		files[sourcePath] = []byte(content)
		return nil
	}

	if err := applyReplacements("porcelain.go", []textReplacement{
		{
			old:     "\t\"strings\"\n",
			patched: "\t\"strings\"\n\t\"time\"\n",
			label:   "porcelain.go time import",
		},
		{
			old: `	m, err := r.ignoreMatcher()
	if err != nil {
		return err
	}
	files, err := r.walkFiles("", m, force)
	if err != nil {
		return err
	}
	tracked := r.indexSide(idx)
	for p := range unmergedPaths(idx) {
		tracked[p] = entry{}
	}`,
			patched: `	files, err := r.walkFilesTopDown("", force)
	if err != nil {
		return err
	}
	tracked := r.indexSide(idx)
	unmerged := unmergedPaths(idx)
	for p := range unmerged {
		tracked[p] = entry{}
	}`,
			label: "stage single-pass top-down ignore walk and unmerged reuse",
		},
		{
			old: `	for p := range selected {
		if err := r.stageFile(idx, p); err != nil {
			return err
		}
	}`,
			patched: `	idxByPath := indexEntriesByPath(idx)
	now := time.Now()
	for p := range selected {
		if err := r.stageFileCached(idx, idxByPath, unmerged, now, p); err != nil {
			return err
		}
	}`,
			label: "stage stat-cached and O(1) index staging loop",
		},
		{
			old:     "cached, recursive, force, quiet := false, false, false, false",
			patched: "cached, recursive, force, quiet, ignoreUnmatch := false, false, false, false, false",
			label:   "git rm flag variables",
		},
		{
			old:     "case \"-q\", \"--quiet\":\n\t\t\tquiet = true\n\t\tcase \"-rf\", \"-fr\":\n\t\t\trecursive, force = true, true",
			patched: "case \"-q\", \"--quiet\":\n\t\t\tquiet = true\n\t\tcase \"--ignore-unmatch\":\n\t\t\tignoreUnmatch = true\n\t\tcase \"-rf\", \"-fr\":\n\t\t\trecursive, force = true, true",
			label:   "git rm --ignore-unmatch option",
		},
		{
			old:     "if !found {\n\t\t\treturn fatalf(\"pathspec '%s' did not match any files\", paths[i])\n\t\t}",
			patched: "if !found && !ignoreUnmatch {\n\t\t\treturn fatalf(\"pathspec '%s' did not match any files\", paths[i])\n\t\t}",
			label:   "git rm unmatched pathspec guard",
		},
		{
			old: `	if !force {
		var staged, local, both []string
		for _, p := range targets {
			if _, conflicted := unmerged[p]; conflicted {
				continue // removing resolves the conflict
			}
			ie, _ := idx.Entry(p)
			he, inHead := headSide[p]
			we, inWork, err := r.worktreeEntry(p)`,
			patched: `	if !force {
		idxByPath := indexEntriesByPath(idx)
		now := time.Now()
		var staged, local, both []string
		for _, p := range targets {
			if _, conflicted := unmerged[p]; conflicted {
				continue // removing resolves the conflict
			}
			ie := idxByPath[p]
			he, inHead := headSide[p]
			we, inWork, err := r.worktreeEntryCached(p, ie, now, true)`,
			label: "git rm O(1) index lookup and stat-cached worktreeEntry",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("files.go", []textReplacement{
		{
			old: `	m, err := r.ignoreMatcher()
	if err != nil {
		return err
	}
	files, err := r.walkFiles("", m, true)
	if err != nil {
		return err
	}`,
			patched: `	files, err := r.walkFilesTopDown("", true)
	if err != nil {
		return err
	}`,
			label: "git clean single-pass top-down ignore walk",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("stash.go", []textReplacement{
		{
			old:     "\t\"strings\"\n",
			patched: "\t\"strings\"\n\t\"time\"\n",
			label:   "stash.go time import",
		},
		{
			old: `	work, err := r.worktreeSide(paths2)
	if err != nil {
		return err
	}`,
			patched: `	work, err := r.worktreeSideCached(paths2, idx, true)
	if err != nil {
		return err
	}`,
			label: "stashPush stat-cached worktreeSide",
		},
		{
			old: `	if untracked {
		m, err := r.ignoreMatcher()
		if err != nil {
			return err
		}
		files, err := r.walkFiles("", m, all)
		if err != nil {
			return err
		}`,
			patched: `	if untracked {
		files, err := r.walkFilesTopDown("", all)
		if err != nil {
			return err
		}`,
			label: "stashPush single-pass top-down ignore walk",
		},
		{
			old: `	if len(untrackedFiles) > 0 {
		uSide := side{}
		for _, p := range untrackedFiles {
			e, _, err := r.worktreeEntry(p)`,
			patched: `	if len(untrackedFiles) > 0 {
		now := time.Now()
		uSide := side{}
		for _, p := range untrackedFiles {
			e, _, err := r.worktreeEntryCached(p, nil, now, true)`,
			label: "stashPush explicit worktreeEntryCached call",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("merge.go", []textReplacement{
		{
			old:     "\t\"strings\"\n",
			patched: "\t\"strings\"\n\t\"time\"\n",
			label:   "merge.go time import",
		},
		{
			old: `	cur := r.indexSide(idx)
	var dirty, untracked []string
	for _, mp := range tm.paths {
		o := ours[mp.path]
		oursEntry := &o
		if _, ok := ours[mp.path]; !ok {
			oursEntry = nil
		}
		if mp.conflict == "" && sameEntry(mp.result, oursEntry) {
			continue
		}
		ie, inIndex := cur[mp.path]
		we, inWork, err := r.worktreeEntry(mp.path)`,
			patched: `	cur := r.indexSide(idx)
	idxByPath := indexEntriesByPath(idx)
	now := time.Now()
	var dirty, untracked []string
	for _, mp := range tm.paths {
		o := ours[mp.path]
		oursEntry := &o
		if _, ok := ours[mp.path]; !ok {
			oursEntry = nil
		}
		if mp.conflict == "" && sameEntry(mp.result, oursEntry) {
			continue
		}
		ie, inIndex := cur[mp.path]
		we, inWork, err := r.worktreeEntryCached(mp.path, idxByPath[mp.path], now, true)`,
			label: "applyMerge stat-cached worktreeEntry",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("worktree.go", []textReplacement{
		{
			old:     "\t\"strings\"\n",
			patched: "\t\"strings\"\n\t\"time\"\n",
			label:   "worktree.go time import",
		},
		{
			old: `	m, err := r.ignoreMatcher()
	if err != nil {
		return err
	}
	files, err := r.walkFiles("", m, true)
	if err != nil {
		return err
	}`,
			patched: `	files, err := r.walkFilesTopDown("", true)
	if err != nil {
		return err
	}`,
			label: "addIgnored single-pass top-down ignore walk",
		},
		{
			old: `// stageFile writes the worktree file p to the object store and index.
func (r *repo) stageFile(idx *index.Index, p string) error {
	e, ok, err := r.worktreeEntry(p)
	if err != nil {
		return err
	}
	if !ok {
		removeEntry(idx, p)
		return nil
	}
	if cur, err := idx.Entry(p); err == nil && cur.Hash == e.hash && cur.Mode == e.mode {
		return nil
	}
	if e.mode == filemode.Submodule {
		if !e.unknown && !e.hash.IsZero() {
			setEntry(idx, p, e, nil)
		}
		return nil
	}
	data, _ := e.data()
	if _, err := r.writeBlob(data, e.mode); err != nil {
		return err
	}
	info, _ := r.wt.Stat(p)
	setEntry(idx, p, e, info)
	return nil
}`,
			patched: `// indexEntriesByPath builds an O(1) lookup map for stage-0 index entries so
// hot loops avoid O(N^2) linear scans via idx.Entry(p) and setEntry.
func indexEntriesByPath(idx *index.Index) map[string]*index.Entry {
	out := make(map[string]*index.Entry, len(idx.Entries))
	for _, e := range idx.Entries {
		if e.Stage == stageMerged {
			out[e.Name] = e
		}
	}
	return out
}

// setEntryCached updates p at stage 0 in O(1) when p has no conflict stages,
// falling back to setEntry when clearing conflict entries.
func setEntryCached(idx *index.Index, idxByPath map[string]*index.Entry, unmerged map[string][4]bool, p string, e entry, info os.FileInfo) {
	if unmerged != nil {
		if _, conflicted := unmerged[p]; conflicted {
			setEntry(idx, p, e, info)
			delete(unmerged, p)
			if idxByPath != nil {
				if ie, err := idx.Entry(p); err == nil {
					idxByPath[p] = ie
				}
			}
			return
		}
	}
	if idxByPath == nil {
		setEntry(idx, p, e, info)
		return
	}
	ie := idxByPath[p]
	if ie == nil {
		ie = &index.Entry{Name: p}
		idx.Entries = append(idx.Entries, ie)
		idxByPath[p] = ie
	}
	ie.Hash, ie.Mode = e.hash, e.mode
	ie.Size = 0
	if info != nil {
		ie.Size = uint32(info.Size())
		ie.ModifiedAt = info.ModTime()
	}
}

// stageFile writes the worktree file p to the object store and index.
func (r *repo) stageFile(idx *index.Index, p string) error {
	return r.stageFileCached(idx, nil, nil, time.Time{}, p)
}

// stageFileCached writes the worktree file p to the object store and index,
// reusing cached stage-0 index hashes when stat metadata matches (non-racy).
func (r *repo) stageFileCached(idx *index.Index, idxByPath map[string]*index.Entry, unmerged map[string][4]bool, now time.Time, p string) error {
	var cur *index.Entry
	if idxByPath != nil {
		cur = idxByPath[p]
	} else {
		cur, _ = idx.Entry(p)
	}
	e, ok, err := r.worktreeEntryCached(p, cur, now, true)
	if err != nil {
		return err
	}
	if !ok {
		removeEntry(idx, p)
		if idxByPath != nil {
			delete(idxByPath, p)
		}
		if unmerged != nil {
			delete(unmerged, p)
		}
		return nil
	}
	if cur != nil && cur.Hash == e.hash && cur.Mode == e.mode {
		return nil
	}
	if e.mode == filemode.Submodule {
		if !e.unknown && !e.hash.IsZero() {
			setEntryCached(idx, idxByPath, unmerged, p, e, nil)
		}
		return nil
	}
	data, _ := e.data()
	if _, err := r.writeBlob(data, e.mode); err != nil {
		return err
	}
	info, _ := r.wt.Stat(p)
	setEntryCached(idx, idxByPath, unmerged, p, e, info)
	return nil
}`,
			label: "stageFile stat-cache and O(1) index update helpers",
		},
		{
			old: `	cur := r.indexSide(idx)
	moves := changes(from, to, nil)
	if !force {
		var dirty, untracked []string
		for _, c := range moves {
			if (c.from != nil && c.from.mode == filemode.Submodule) || (c.to != nil && c.to.mode == filemode.Submodule) {
				continue // checkout leaves submodule contents alone
			}
			ie, inIndex := cur[c.path]
			we, inWork, err := r.worktreeEntry(c.path)`,
			patched: `	cur := r.indexSide(idx)
	idxByPath := indexEntriesByPath(idx)
	unmerged := unmergedPaths(idx)
	now := time.Now()
	moves := changes(from, to, nil)
	if !force {
		var dirty, untracked []string
		for _, c := range moves {
			if (c.from != nil && c.from.mode == filemode.Submodule) || (c.to != nil && c.to.mode == filemode.Submodule) {
				continue // checkout leaves submodule contents alone
			}
			ie, inIndex := cur[c.path]
			we, inWork, err := r.worktreeEntryCached(c.path, idxByPath[c.path], now, true)`,
			label: "switchTo stat-cached worktreeEntry",
		},
		{
			old: `		if c.to == nil {
			removeEntry(idx, c.path)
			if err := r.removeFile(c.path); err != nil {
				return err
			}
			continue
		}
		info, err := r.writeFile(c.path, *c.to)
		if err != nil {
			return err
		}
		setEntry(idx, c.path, *c.to, info)`,
			patched: `		if c.to == nil {
			removeEntry(idx, c.path)
			delete(idxByPath, c.path)
			delete(unmerged, c.path)
			if err := r.removeFile(c.path); err != nil {
				return err
			}
			continue
		}
		info, err := r.writeFile(c.path, *c.to)
		if err != nil {
			return err
		}
		setEntryCached(idx, idxByPath, unmerged, c.path, *c.to, info)`,
			label: "switchTo O(1) index updates",
		},
		{
			old: `	idx.Entries = nil
	for p := range paths {
		e, ok := to[p]
		if !ok {
			if err := r.removeFile(p); err != nil {
				return err
			}
			continue
		}
		we, inWork, err := r.worktreeEntry(p)
		if err != nil {
			return err
		}
		var info os.FileInfo
		if inWork && we.hash == e.hash && we.mode == e.mode {
			info, _ = r.wt.Stat(p)
		} else if info, err = r.writeFile(p, e); err != nil {
			return err
		}
		setEntry(idx, p, e, info)
	}`,
			patched: `	prevIdx := indexEntriesByPath(idx)
	now := time.Now()
	newIdxByPath := make(map[string]*index.Entry, len(to))
	idx.Entries = make([]*index.Entry, 0, len(to))
	for p := range paths {
		e, ok := to[p]
		if !ok {
			if err := r.removeFile(p); err != nil {
				return err
			}
			continue
		}
		we, inWork, err := r.worktreeEntryCached(p, prevIdx[p], now, true)
		if err != nil {
			return err
		}
		var info os.FileInfo
		if inWork && we.hash == e.hash && we.mode == e.mode {
			info, _ = r.wt.Stat(p)
		} else if info, err = r.writeFile(p, e); err != nil {
			return err
		}
		setEntryCached(idx, newIdxByPath, nil, p, e, info)
	}`,
			label: "resetHard stat-cached worktreeEntry and O(1) index rebuild",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("diff.go", []textReplacement{
		{
			old:     "\t\"strings\"\n",
			patched: "\t\"strings\"\n\t\"time\"\n",
			label:   "time import",
		},
		{
			old: `// worktreeSide reads the given repository paths from the worktree; missing
// files are omitted.
func (r *repo) worktreeSide(paths []string) (side, error) {
	s := side{}
	for _, p := range paths {
		e, ok, err := r.worktreeEntry(p)
		if err != nil {
			return nil, err
		}
		if ok {
			s[p] = e
		}
	}
	return s, nil
}

func (r *repo) worktreeEntry(p string) (entry, bool, error) {
	info, err := r.wt.Stat(p)
	if err != nil {
		return entry{}, false, nil
	}
	if info.IsDir() {
		return r.submoduleEntry(p)
	}
	full, _ := r.wt.full(p)
	data, err := fs.ReadFile(r.g.fsys, full)
	if err != nil {
		return entry{}, false, err
	}
	mode := filemode.Regular
	if info.Mode().Perm()&0111 != 0 {
		mode = filemode.Executable
	}
	return entry{
		hash: plumbing.ComputeHash(plumbing.BlobObject, data),
		mode: mode,
		data: func() ([]byte, error) { return data, nil },
	}, true, nil
}`,
			patched: `// worktreeSide reads the given repository paths from the worktree; missing
// files are omitted.
func (r *repo) worktreeSide(paths []string) (side, error) {
	return r.worktreeSideCached(paths, nil, true)
}

// worktreeSideCached reads the given repository paths from the worktree, reusing
// index hashes when stat metadata matches and is not racy-clean.
func (r *repo) worktreeSideCached(paths []string, idx *index.Index, withUntracked bool) (side, error) {
	var idxByPath map[string]*index.Entry
	if idx != nil {
		idxByPath = make(map[string]*index.Entry, len(idx.Entries))
		for _, e := range idx.Entries {
			if e.Stage == stageMerged && (e.Mode == filemode.Regular || e.Mode == filemode.Executable) {
				idxByPath[e.Name] = e
			}
		}
	}
	now := time.Now()
	s := side{}
	for _, p := range paths {
		var cached *index.Entry
		if idxByPath != nil {
			cached = idxByPath[p]
		}
		e, ok, err := r.worktreeEntryCached(p, cached, now, withUntracked)
		if err != nil {
			return nil, err
		}
		if ok {
			s[p] = e
		}
	}
	return s, nil
}

func (r *repo) worktreeEntry(p string) (entry, bool, error) {
	return r.worktreeEntryCached(p, nil, time.Time{}, true)
}

func (r *repo) worktreeEntryCached(p string, cached *index.Entry, now time.Time, withUntracked bool) (entry, bool, error) {
	info, err := r.wt.Stat(p)
	if err != nil {
		return entry{}, false, nil
	}
	if info.IsDir() {
		return r.submoduleEntryWithStatus(p, withUntracked)
	}
	full, _ := r.wt.full(p)
	mode := filemode.Regular
	if info.Mode().Perm()&0111 != 0 {
		mode = filemode.Executable
	}
	if cached != nil &&
		cached.Mode == mode &&
		info.Size() >= 0 && info.Size() < (1<<32) &&
		uint64(info.Size()) == uint64(cached.Size) &&
		!cached.ModifiedAt.IsZero() &&
		info.ModTime().Equal(cached.ModifiedAt) &&
		now.Sub(info.ModTime()) >= 2*time.Second {
		return entry{
			hash: cached.Hash,
			mode: mode,
			data: func() ([]byte, error) { return fs.ReadFile(r.g.fsys, full) },
		}, true, nil
	}
	data, err := fs.ReadFile(r.g.fsys, full)
	if err != nil {
		return entry{}, false, err
	}
	return entry{
		hash: plumbing.ComputeHash(plumbing.BlobObject, data),
		mode: mode,
		data: func() ([]byte, error) { return data, nil },
	}, true, nil
}`,
			label:   "worktreeSide stat-cache fast path",
		},
		{
			old: `func (r *repo) submoduleEntry(p string) (entry, bool, error) {
	if _, err := r.wt.Stat(path.Join(p, ".git")); err != nil {
		return entry{mode: filemode.Submodule, unknown: true}, true, nil
	}
	sub, err := r.g.openAt2(path.Join(r.top, p))
	if err != nil {
		return entry{mode: filemode.Submodule, unknown: true}, true, nil
	}
	e := entry{mode: filemode.Submodule, hash: sub.refHash(plumbing.HEAD)}
	if st, err := sub.computeStatus(nil, false, true); err == nil {
		e.dirtyModified = st.hasStaged() || st.hasUnstaged() || st.hasUnmerged()
		e.dirtyUntracked = len(st.untracked) > 0
	}
	suffix := ""
	if e.dirtyModified {
		suffix = "-dirty"
	}
	e.data = gitlinkData(e.hash, suffix)
	return e, true, nil
}`,
			patched: `func (r *repo) submoduleEntry(p string) (entry, bool, error) {
	return r.submoduleEntryWithStatus(p, true)
}

func (r *repo) submoduleEntryWithStatus(p string, withUntracked bool) (entry, bool, error) {
	if _, err := r.wt.Stat(path.Join(p, ".git")); err != nil {
		return entry{mode: filemode.Submodule, unknown: true}, true, nil
	}
	sub, err := r.g.openAt2(path.Join(r.top, p))
	if err != nil {
		return entry{mode: filemode.Submodule, unknown: true}, true, nil
	}
	e := entry{mode: filemode.Submodule, hash: sub.refHash(plumbing.HEAD)}
	if st, err := sub.computeStatus(nil, false, withUntracked); err == nil {
		e.dirtyModified = st.hasStaged() || st.hasUnstaged() || st.hasUnmerged()
		if withUntracked {
			e.dirtyUntracked = len(st.untracked) > 0
		}
	}
	suffix := ""
	if e.dirtyModified {
		suffix = "-dirty"
	}
	e.data = gitlinkData(e.hash, suffix)
	return e, true, nil
}`,
			label:   "submoduleEntry withUntracked flag",
		},
		{
			old: `func computeDiffs(cs []change, noRenames bool) ([]*fileDiff, error) {
	if !noRenames {
		var err error
		if cs, err = detectRenames(cs); err != nil {
			return nil, err
		}
	}
	out := make([]*fileDiff, 0, len(cs))
	for _, c := range cs {
		d, err := computeDiff(c)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, nil
}`,
			patched: `func computeDiffs(cs []change, noRenames bool) ([]*fileDiff, error) {
	if !noRenames {
		var err error
		if cs, err = detectRenames(cs); err != nil {
			return nil, err
		}
	}
	out := make([]*fileDiff, 0, len(cs))
	for _, c := range cs {
		d, err := computeDiff(c)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, nil
}

func computeDiffsNoContent(cs []change, noRenames bool) ([]*fileDiff, error) {
	if !noRenames {
		var err error
		if cs, err = detectRenames(cs); err != nil {
			return nil, err
		}
	}
	out := make([]*fileDiff, 0, len(cs))
	for _, c := range cs {
		out = append(out, &fileDiff{change: c})
	}
	return out, nil
}`,
			label:   "computeDiffsNoContent helper",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("rename.go", []textReplacement{
		{
			old:     "\t\"github.com/go-git/go-git/v5/plumbing/filemode\"\n",
			patched: "\t\"github.com/go-git/go-git/v5/plumbing\"\n\t\"github.com/go-git/go-git/v5/plumbing/filemode\"\n",
			label:   "plumbing import in rename.go",
		},
		{
			old: `	// Exact renames, preferring a source with the same basename.
	for _, d := range dsts {
		best := -1
		for _, s := range srcs {
			if usedSrc[s] || cs[s].from.hash != cs[d].to.hash {
				continue
			}
			if best == -1 || (path.Base(cs[s].path) == path.Base(cs[d].path) && path.Base(cs[best].path) != path.Base(cs[d].path)) {
				best = s
			}
		}
		if best >= 0 {
			usedSrc[best] = true
			pairs[d] = best
			scores[d] = maxScore
		}
	}

	// Inexact renames among the rest.
	type candidate struct{ dst, src, score, nameScore int }
	var cands []candidate
	spans := map[int]map[uint32]int{}
	spanOf := func(i int, e *entry) (map[uint32]int, int, error) {
		data, err := e.data()
		if err != nil {
			return nil, 0, err
		}
		if spans[i] == nil {
			spans[i] = hashChars(data, !isBinary(data))
		}
		return spans[i], len(data), nil
	}`,
			patched: `	// Exact renames, indexed by hash and preferring a source with the same basename.
	srcByHash := make(map[plumbing.Hash][]int, len(srcs))
	for _, s := range srcs {
		h := cs[s].from.hash
		srcByHash[h] = append(srcByHash[h], s)
	}
	for _, d := range dsts {
		dstBase := path.Base(cs[d].path)
		best := -1
		for _, s := range srcByHash[cs[d].to.hash] {
			if usedSrc[s] {
				continue
			}
			if best == -1 || (path.Base(cs[s].path) == dstBase && path.Base(cs[best].path) != dstBase) {
				best = s
			}
		}
		if best >= 0 {
			usedSrc[best] = true
			pairs[d] = best
			scores[d] = maxScore
		}
	}

	// Inexact renames among the rest.
	type candidate struct{ dst, src, score, nameScore int }
	var cands []candidate
	spans := map[int]map[uint32]int{}
	sizes := map[int]int{}
	spanOf := func(i int, e *entry) (map[uint32]int, int, error) {
		if sp := spans[i]; sp != nil {
			return sp, sizes[i], nil
		}
		data, err := e.data()
		if err != nil {
			return nil, 0, err
		}
		sp := hashChars(data, !isBinary(data))
		spans[i] = sp
		sizes[i] = len(data)
		return sp, len(data), nil
	}`,
			label:   "detectRenames hash index and span cache",
		},
	}); err != nil {
		return err
	}

	if err := applyReplacements("inspect.go", []textReplacement{
		{
			old: `		var paths []string
		for p := range a {
			paths = append(paths, p)
		}
		for p := range indexSide {
			if _, ok := a[p]; !ok {
				paths = append(paths, p)
			}
		}
		if b, err = r.worktreeSide(paths); err != nil {
			return err
		}
	}
	diffs, err := computeDiffs(changes(a, b, specs), noRenames)`,
			patched: `		var paths []string
		for p := range a {
			if matchAny(specs, p) {
				paths = append(paths, p)
			}
		}
		for p := range indexSide {
			if _, ok := a[p]; !ok && matchAny(specs, p) {
				paths = append(paths, p)
			}
		}
		if b, err = r.worktreeSideCached(paths, idx, false); err != nil {
			return err
		}
	}
	needContent := !quiet && (stat || numstat || shortstat || (!nameOnly && !nameStat && !summary))
	var diffs []*fileDiff
	if needContent {
		diffs, err = computeDiffs(changes(a, b, specs), noRenames)
	} else {
		diffs, err = computeDiffsNoContent(changes(a, b, specs), noRenames)
	}`,
			label:   "git diff pathspec pre-filter, stat cache, and no-content fast path",
		},
	}); err != nil {
		return err
	}

	return applyReplacements("worktree.go", []textReplacement{
		{
			old: `	paths := make([]string, 0, len(indexSide))
	for p := range indexSide {
		paths = append(paths, p)
	}
	work, err := r.worktreeSide(paths)`,
			patched: `	paths := make([]string, 0, len(indexSide))
	for p := range indexSide {
		if matchAny(specs, p) {
			paths = append(paths, p)
		}
	}
	work, err := r.worktreeSideCached(paths, idx, withUntracked)`,
			label:   "git status pathspec pre-filter and stat cache",
		},
		{
			old: `	// Unmerged paths replace whatever the stage-0 comparison found.
	for p, stages := range unmergedPaths(idx) {
		if !matchAny(specs, p) {
			continue
		}
		code, label := unmergedCode(stages)
		byPath[p] = &fileStatus{path: p, staged: code[0], unstaged: code[1], unmerged: label}
	}
	for _, f := range byPath {
		st.tracked = append(st.tracked, *f)
	}
	sort.Slice(st.tracked, func(i, j int) bool { return st.tracked[i].path < st.tracked[j].path })
	if !withUntracked {
		return st, nil
	}

	m, err := r.ignoreMatcher()
	if err != nil {
		return nil, err
	}
	files, err := r.walkFiles("", m, false)
	if err != nil {
		return nil, err
	}
	unmerged := unmergedPaths(idx)`,
			patched: `	// Unmerged paths replace whatever the stage-0 comparison found.
	unmerged := unmergedPaths(idx)
	for p, stages := range unmerged {
		if !matchAny(specs, p) {
			continue
		}
		code, label := unmergedCode(stages)
		byPath[p] = &fileStatus{path: p, staged: code[0], unstaged: code[1], unmerged: label}
	}
	for _, f := range byPath {
		st.tracked = append(st.tracked, *f)
	}
	sort.Slice(st.tracked, func(i, j int) bool { return st.tracked[i].path < st.tracked[j].path })
	if !withUntracked {
		return st, nil
	}

	files, err := r.walkFilesTopDown("", false)
	if err != nil {
		return nil, err
	}`,
			label:   "git status single-pass ignore walk and unmerged reuse",
		},
		{
			old: `func (r *repo) isNestedRepo(p string) bool {`,
			patched: `// walkFilesTopDown performs a single top-down walk loading .gitignore files
// only for directories it actually enters (skipping ignored subtrees).
func (r *repo) walkFilesTopDown(startDir string, withIgnored bool) ([]wtFile, error) {
	var basePatterns []gitignore.Pattern
	if data, err := fs.ReadFile(r.g.fsys, fsName(path.Join(r.commonDir, "info/exclude"))); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "#") {
				basePatterns = append(basePatterns, gitignore.ParsePattern(line, nil))
			}
		}
	}
	var out []wtFile
	var walk func(dir string, ignored bool, patterns []gitignore.Pattern, m gitignore.Matcher) error
	walk = func(dir string, ignored bool, patterns []gitignore.Pattern, m gitignore.Matcher) error {
		infos, err := r.wt.ReadDir(dirOrDot(dir))
		if err != nil {
			return err
		}
		hasGitignore := false
		for _, info := range infos {
			if info.Name() == ".gitignore" && !info.IsDir() {
				hasGitignore = true
				break
			}
		}
		if hasGitignore {
			full := path.Join(dir, ".gitignore")
			if data, err := fs.ReadFile(r.g.fsys, fsName(path.Join(r.top, full))); err == nil {
				var domain []string
				if dir != "" {
					domain = strings.Split(dir, "/")
				}
				next := make([]gitignore.Pattern, len(patterns))
				copy(next, patterns)
				for _, line := range strings.Split(string(data), "\n") {
					if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "#") {
						next = append(next, gitignore.ParsePattern(line, domain))
					}
				}
				patterns = next
				m = gitignore.NewMatcher(patterns)
			}
		}
		for _, info := range infos {
			name := info.Name()
			if name == ".git" {
				continue
			}
			p := path.Join(dir, name)
			ign := ignored
			if !ign && m != nil {
				ign = m.Match(strings.Split(p, "/"), info.IsDir())
			}
			if info.IsDir() {
				if ign && !withIgnored {
					continue
				}
				if r.isNestedRepo(p) {
					out = append(out, wtFile{path: p, ignored: ign, repo: true})
					continue
				}
				if err := walk(p, ign, patterns, m); err != nil {
					return err
				}
			} else if info.Mode().IsRegular() {
				out = append(out, wtFile{path: p, ignored: ign})
			}
		}
		return nil
	}
	var m gitignore.Matcher
	if len(basePatterns) > 0 {
		m = gitignore.NewMatcher(basePatterns)
	}
	return out, walk(startDir, false, basePatterns, m)
}

func (r *repo) isNestedRepo(p string) bool {`,
			label:   "walkFilesTopDown single-pass ignore walker",
		},
	})
}

func patchFilepathSecurejoinInMemory(files map[string][]byte) error {
	const old = "strings.IndexRune(remainingPath, filepath.Separator)"
	const patched = "strings.IndexByte(remainingPath, filepath.Separator)"
	data, ok := files["join.go"]
	if !ok {
		return fmt.Errorf("join.go is missing")
	}
	content := string(data)
	if strings.Count(content, old) != 1 {
		return fmt.Errorf("expected exactly one filepath separator scan, found %d", strings.Count(content, old))
	}
	files["join.go"] = []byte(strings.Replace(content, old, patched, 1))
	return nil
}

func patchGoBillyInMemory(files map[string][]byte) error {
	const sourcePath = "memfs/memory.go"
	const old = "const separator = filepath.Separator"
	const patched = "var separator = filepath.Separator"
	data, ok := files[sourcePath]
	if !ok {
		return fmt.Errorf("%s is missing", sourcePath)
	}
	content := string(data)
	if strings.Count(content, old) != 1 {
		return fmt.Errorf("expected exactly one separator constant in %s, found %d", sourcePath, strings.Count(content, old))
	}
	files[sourcePath] = []byte(strings.Replace(content, old, patched, 1))
	return nil
}

func patchMvdanKillBuiltinInMemory(files map[string][]byte) error {
	const sourcePath = "interp/builtin.go"
	const killBuiltin = "\t\t\"kill\",\n"

	data, ok := files[sourcePath]
	if !ok {
		return fmt.Errorf("%s is missing", sourcePath)
	}

	content := string(data)
	if strings.Count(content, killBuiltin) != 1 {
		return fmt.Errorf("expected exactly one kill builtin entry, found %d", strings.Count(content, killBuiltin))
	}

	files[sourcePath] = []byte(strings.Replace(content, killBuiltin, "", 1))
	return nil
}

func patchMvdanEjectInMemory(files map[string][]byte) error {
	const runnerPath = "interp/runner.go"
	const apiPath = "interp/api.go"

	apiData, ok := files[apiPath]
	if !ok {
		return fmt.Errorf("%s is missing", apiPath)
	}
	runnerData, ok := files[runnerPath]
	if !ok {
		return fmt.Errorf("%s is missing", runnerPath)
	}
	if _, exists := files["interp/kabibi_eject.go"]; exists {
		return fmt.Errorf("interp/kabibi_eject.go already exists")
	}

	api := string(apiData)
	runner := string(runnerData)

	api, err := replaceExactlyOnce(api, "\tinLoop       bool\n\tinFunc       bool\n",
		"\tinLoop       bool\n\tinFunc       bool\n"+
			"\tejectParent     *Runner\n"+
			"\tejectConcurrent bool\n"+
			"\tejectRestores   [][]restoreVar\n"+
			"\tejectFrames     []ejectFrame\n"+
			"\tejectStopCount  uint16\n",
		"runner state fields")
	if err != nil {
		return err
	}

	api, err = replaceExactlyOnce(api,
		"\tr2.fillExpandConfig(r.ectx)\n\tr2.didReset = true\n\treturn r2\n",
		"\tr2.fillExpandConfig(r.ectx)\n"+
			"\tr2.didReset = true\n"+
			"\tr2.ejectParent = r\n"+
			"\tr2.ejectConcurrent = background\n"+
			"\treturn r2\n",
		"subshell ancestry")
	if err != nil {
		return err
	}

	runner, err = replaceExactlyOnce(runner,
		"\t\ttype restoreVar struct {\n\t\t\tname string\n\t\t\tvr   expand.Variable\n\t\t}\n",
		"",
		"prefix assignment restore type")
	if err != nil {
		return err
	}

	runner, err = replaceExactlyOnce(runner,
		"\t\tr.call(ctx, cm.Args[0].Pos(), fields)\n\t\tfor _, restore := range restores {\n",
		"\t\tr.ejectRestores = append(r.ejectRestores, restores)\n"+
			"\t\tr.call(ctx, cm.Args[0].Pos(), fields)\n"+
			"\t\tr.ejectRestores = r.ejectRestores[:len(r.ejectRestores)-1]\n"+
			"\t\tfor _, restore := range restores {\n",
		"prefix assignment restore tracking")
	if err != nil {
		return err
	}

	runner, err = replaceExactlyOnce(runner,
		"\t\torigEnv := r.writeEnv\n"+
			"\t\tr.writeEnv = &overlayEnviron{parent: r.writeEnv, funcScope: true}\n\n"+
			"\t\tr.stmt(ctx, body)\n\n"+
			"\t\tr.writeEnv = origEnv\n",
		"\t\torigEnv := r.writeEnv\n"+
			"\t\tr.ejectFrames = append(r.ejectFrames, ejectFrame{params: oldParams, writeEnv: origEnv})\n"+
			"\t\tr.writeEnv = &overlayEnviron{parent: r.writeEnv, funcScope: true}\n\n"+
			"\t\tr.stmt(ctx, body)\n\n"+
			"\t\tr.writeEnv = origEnv\n"+
			"\t\tr.ejectFrames = r.ejectFrames[:len(r.ejectFrames)-1]\n",
		"function frame tracking")
	if err != nil {
		return err
	}

	runner, err = replaceExactlyOnce(runner,
		"\tif !r.handlingTrap && (r.exit.returning || r.exit.exiting) {\n",
		"\tif runtime.GOOS == \"wasip1\" {\n"+
			"\t\tr.ejectStopCount++\n"+
			"\t\tif r.ejectStopCount >= 256 {\n"+
			"\t\t\tr.ejectStopCount = 0\n"+
			"\t\t\t// Yield to the host so async timers can deliver cancellation during a busy loop.\n"+
			"\t\t\ttime.Sleep(time.Millisecond)\n"+
			"\t\t}\n"+
			"\t}\n"+
			"\tif !r.handlingTrap && (r.exit.returning || r.exit.exiting) {\n",
		"wasip1 cooperative cancellation yield")
	if err != nil {
		return err
	}

	files[apiPath] = []byte(api)
	files[runnerPath] = []byte(runner)
	files["interp/kabibi_eject.go"] = []byte(mvdanEjectSource)
	return nil
}

func replaceExactlyOnce(source, old, replacement, description string) (string, error) {
	count := strings.Count(source, old)
	if count != 1 {
		return "", fmt.Errorf("expected exactly one %s, found %d", description, count)
	}
	return strings.Replace(source, old, replacement, 1), nil
}

const mvdanEjectSource = `package interp

import (
	"maps"

	"mvdan.cc/sh/v3/expand"
)

type restoreVar struct {
	name string
	vr   expand.Variable
}

type ejectFrame struct {
	params   []string
	writeEnv expand.WriteEnviron
}

func (hc HandlerContext) PausedIn(target *Runner) bool {
	for current := hc.runner; current != nil; current = current.ejectParent {
		if current == target {
			return true
		}
		if current.ejectConcurrent {
			return false
		}
	}
	return false
}

func (r *Runner) Detach() *Runner {
	sourceEnv := r.writeEnv
	sourceParams := r.Params
	if len(r.ejectFrames) > 0 {
		frame := r.ejectFrames[0]
		sourceEnv = frame.writeEnv
		sourceParams = frame.params
	}

	originalEnv := r.writeEnv
	originalParams := r.Params
	var detached *Runner
	func() {
		defer func() {
			r.writeEnv = originalEnv
			r.Params = originalParams
		}()
		r.writeEnv = sourceEnv
		r.Params = sourceParams
		detached = r.subshell(true)
	}()

	for i := len(r.ejectRestores) - 1; i >= 0; i-- {
		for _, restore := range r.ejectRestores[i] {
			if !restore.vr.Local {
				detached.setVar(restore.name, restore.vr)
			}
		}
	}
	detached.callbackErr = r.callbackErr
	detached.callbackExit = r.callbackExit
	detached.ejectParent = nil
	detached.ejectConcurrent = false
	maps.Insert(detached.Vars, detached.writeEnv.Each)
	return detached
}
`

func patchMvdanUmaskBuiltinInMemory(files map[string][]byte) error {
	const sourcePath = "interp/builtin.go"
	const dispatch = "\tcase \"shift\":\n"

	data, ok := files[sourcePath]
	if !ok {
		return fmt.Errorf("%s is missing", sourcePath)
	}

	content := string(data)
	if strings.Count(content, dispatch) != 1 {
		return fmt.Errorf("expected exactly one shift builtin dispatch, found %d", strings.Count(content, dispatch))
	}
	content = strings.Replace(content, dispatch, "\tcase \"umask\":\n\t\texit.code = uint8(r.runUmask(args))\n"+dispatch, 1)
	files[sourcePath] = []byte(content)
	files["interp/umask.go"] = []byte(umaskSource)
	files["interp/umask_unix.go"] = []byte(umaskUnixSource)
	files["interp/umask_wasip1.go"] = []byte(umaskWasip1Source)
	files["interp/umask_unsupported.go"] = []byte(umaskUnsupportedSource)
	return nil
}

const umaskSource = `package interp

import (
	"fmt"
	"strconv"
	"strings"
)

func (r *Runner) runUmask(args []string) int {
	symbolic := false
	printCommand := false
	var mode string
	hasMode := false
	endOptions := false

	for _, arg := range args {
		if !endOptions && arg == "--" {
			endOptions = true
			continue
		}
		if !endOptions {
			switch arg {
			case "-S":
				symbolic = true
				continue
			case "-p":
				printCommand = true
				continue
			}
			if strings.HasPrefix(arg, "-") {
				r.errf("umask: invalid option %q\n", arg)
				return 2
			}
		}
		if hasMode {
			r.errf("umask: too many arguments\n")
			return 2
		}
		mode = arg
		hasMode = true
	}

	if !hasMode {
		mask, err := currentUmask()
		if err != nil {
			r.errf("umask: %v\n", err)
			return 2
		}
		if symbolic {
			if printCommand {
				r.out("umask -S " + symbolicUmask(mask) + "\n")
			} else {
				r.out(symbolicUmask(mask) + "\n")
			}
		} else if printCommand {
			r.outf("umask %04o\n", mask)
		} else {
			r.outf("%04o\n", mask)
		}
		return 0
	}
	if symbolic || printCommand {
		r.errf("umask: -S and -p cannot be used when setting the mask\n")
		return 2
	}

	mask, err := strconv.ParseUint(mode, 8, 12)
	if err != nil || mask > 0o777 {
		r.errf("umask: invalid mask %q\n", mode)
		return 2
	}
	if _, err := setUmask(int(mask)); err != nil {
		r.errf("umask: %v\n", err)
		return 2
	}
	return 0
}

func symbolicUmask(mask int) string {
	allowed := 0o777 &^ mask
	class := func(shift uint) string {
		bits := (allowed >> shift) & 0o7
		var permissions strings.Builder
		if bits&0o4 != 0 {
			permissions.WriteByte('r')
		}
		if bits&0o2 != 0 {
			permissions.WriteByte('w')
		}
		if bits&0o1 != 0 {
			permissions.WriteByte('x')
		}
		return permissions.String()
	}
	return fmt.Sprintf("u=%s,g=%s,o=%s", class(6), class(3), class(0))
}
`

const umaskUnixSource = `//go:build unix

package interp

import "syscall"

func currentUmask() (int, error) {
	mask := syscall.Umask(0)
	syscall.Umask(mask)
	return mask, nil
}

func setUmask(mask int) (int, error) {
	return syscall.Umask(mask), nil
}
`

const umaskWasip1Source = `//go:build wasip1

package interp

import "syscall"

func currentUmask() (int, error) {
	return syscall.GetUmask(), nil
}

func setUmask(mask int) (int, error) {
	return syscall.Umask(mask), nil
}
`

const umaskUnsupportedSource = `//go:build !unix && !wasip1

package interp

import "fmt"

func currentUmask() (int, error) {
	return 0, fmt.Errorf("umask is unsupported on this platform")
}

func setUmask(int) (int, error) {
	return 0, fmt.Errorf("umask is unsupported on this platform")
}
`

func addGoGitWasip1Compatibility(files map[string][]byte) {
	files["worktree_rusticated_wasip1.go"] = []byte(`//go:build wasip1

package git

import (
	"syscall"
	"time"

	"github.com/go-git/go-git/v5/plumbing/format/index"
)

func init() {
	fillSystemInfo = func(e *index.Entry, sys interface{}) {
		st, ok := sys.(*syscall.Stat_t)
		if !ok || st == nil {
			return
		}

		switch {
		case st.ValidMask&syscall.STAT_VALID_CTIME != 0:
			e.CreatedAt = time.Unix(st.Ctim.Sec, st.Ctim.Nsec)
		case st.ValidMask&syscall.STAT_VALID_BIRTHTIME != 0:
			e.CreatedAt = time.Unix(st.Btim.Sec, st.Btim.Nsec)
		case st.ValidMask&syscall.STAT_VALID_MTIME != 0:
			e.CreatedAt = time.Unix(st.Mtim.Sec, st.Mtim.Nsec)
		}
		if st.ValidMask&syscall.STAT_VALID_DEV != 0 {
			e.Dev = uint32(st.Dev)
		}
		if st.ValidMask&syscall.STAT_VALID_INODE != 0 {
			e.Inode = uint32(st.Ino)
		}
		if st.ValidMask&syscall.STAT_VALID_UID != 0 {
			e.UID = st.Uid
		}
		if st.ValidMask&syscall.STAT_VALID_GID != 0 {
			e.GID = st.Gid
		}
	}
}

func isSymlinkWindowsNonAdmin(error) bool { return false }
`)
}

func flipTagsStr(content string) string {
	re, err := regast.Compile(`(?m)^//(?:go:|\s*\+)build.*[\r\n]+\s*`)
	if err != nil {
		return content
	}
	return re.ReplaceAllStringFunc(content, func(m string) string {
		matches := unixKeywordRe.FindAllStringIndex(m, -1)
		hasPositive := false
		for _, match := range matches {
			start := match[0]
			if start > 0 && m[start-1] == '!' {
				continue
			}
			hasPositive = true
			break
		}
		if hasPositive && !strings.Contains(m, "wasip1") {
			if strings.HasPrefix(m, "//go:build ") {
				return strings.TrimSpace(m) + " || wasip1\n\n"
			}
			if strings.Contains(m, " ") {
				return strings.TrimSpace(m) + " wasip1\n\n"
			}
			return strings.TrimSpace(m) + ",wasip1\n\n"
		}
		return m
	})
}

func patchTermenvColorProfileInMemory(files map[string][]byte) {
	replaceInMap := func(name string, repls [][2]string) {
		data, ok := files[name]
		if !ok {
			return
		}
		content := string(data)
		for _, r := range repls {
			if strings.Contains(content, r[0]) {
				content = strings.Replace(content, r[0], r[1], 1)
			}
		}
		files[name] = []byte(content)
	}

	replaceInMap("termenv.go", [][2]string{
		{
			"\tif len(o.environ.Getenv(\"CI\")) > 0 {\n\t\treturn false\n\t}\n\tif f, ok := o.Writer().(*os.File); ok {",
			"\tif f, ok := o.Writer().(*os.File); ok {",
		},
	})
	replaceInMap("termenv_unix.go", [][2]string{
		{
			"\tif !o.isTTY() {\n\t\treturn Ascii\n\t}\n\n\tif o.environ.Getenv(\"GOOGLE_CLOUD_SHELL\") == \"true\" {",
			"\tif o.environ.Getenv(\"GOOGLE_CLOUD_SHELL\") == \"true\" {",
		},
		{
			"\tif strings.Contains(term, \"ansi\") {\n\t\treturn ANSI\n\t}\n\n\treturn Ascii\n}",
			"\tif strings.Contains(term, \"ansi\") {\n\t\treturn ANSI\n\t}\n\n\treturn TrueColor\n}",
		},
	})
	replaceInMap("termenv_windows.go", [][2]string{
		{
			"\tif !o.isTTY() {\n\t\treturn Ascii\n\t}\n\n\tif o.environ.Getenv(\"ConEmuANSI\") == \"ON\" {",
			"\tif o.environ.Getenv(\"ConEmuANSI\") == \"ON\" {",
		},
	})
}

func addWasip1ExclusionToTag(content string) string {
	// Clean up any existing wasip1 additions first
	reWasip1 := regexp.MustCompile(`\s*(\|\||,)\s*wasip1|wasip1\s*(\|\||,)\s*|\s*(\|\||,)?\s*\bwasip1\b`)

	re, err := regast.Compile(`(?m)^//(?:go:|\s*\+)build.*[\r\n]+\s*`)
	if err != nil {
		return content
	}
	found := false
	newContent := re.ReplaceAllStringFunc(content, func(m string) string {
		found = true
		if strings.Contains(m, "wasip1") {
			m = reWasip1.ReplaceAllString(m, "")
		}
		if !strings.Contains(m, "!wasip1") {
			if strings.HasPrefix(m, "//go:build ") {
				inner := strings.TrimSpace(strings.TrimPrefix(m, "//go:build "))
				return fmt.Sprintf("//go:build (%s) && !wasip1\n\n", inner)
			}
			// // +build style
			return strings.TrimSpace(m) + ",!wasip1\n\n"
		}
		return m
	})

	if !found {
		return "//go:build !wasip1\n\n" + content
	}
	return newContent
}

func mergeOverlay(srcOverlay string, extra map[string]string, dstPath string) (string, error) {
	data, err := os.ReadFile(srcOverlay)
	if err != nil {
		return "", err
	}
	var overlay struct {
		Replace map[string]string `json:"Replace"`
	}
	if err := json.Unmarshal(data, &overlay); err != nil {
		return "", err
	}
	if overlay.Replace == nil {
		overlay.Replace = map[string]string{}
	}
	for k, v := range extra {
		overlay.Replace[k] = v
	}

	// Sort keys to ensure deterministic JSON output so we don't bust the Go build cache
	var keys []string
	for k := range overlay.Replace {
		keys = append(keys, k)
	}
	// A simple bubble sort since we just need it to be deterministic and it's small
	for i := 0; i < len(keys); i++ {
		for j := i + 1; j < len(keys); j++ {
			if keys[i] > keys[j] {
				keys[i], keys[j] = keys[j], keys[i]
			}
		}
	}

	var buf bytes.Buffer
	buf.WriteString("{\n  \"Replace\": {\n")
	for i, k := range keys {
		v := overlay.Replace[k]
		kJSON, _ := json.Marshal(k)
		vJSON, _ := json.Marshal(v)
		buf.WriteString("    ")
		buf.Write(kJSON)
		buf.WriteString(": ")
		buf.Write(vJSON)
		if i < len(keys)-1 {
			buf.WriteString(",")
		}
		buf.WriteString("\n")
	}
	buf.WriteString("  }\n}\n")

	_ = writeFileIfChanged(dstPath, buf.Bytes())
	return dstPath, nil
}

func modVersionFromGomod(content, mod string) (string, bool) {
	for _, raw := range strings.Split(content, "\n") {
		line := strings.TrimSpace(raw)
		if strings.HasPrefix(line, mod+" ") || strings.HasPrefix(line, mod+"\t") {
			parts := strings.Fields(line)
			if len(parts) >= 2 && strings.HasPrefix(parts[1], "v") {
				return parts[1], true
			}
		}
	}
	return "", false
}

func encodeModPath(mod string) string {
	var b strings.Builder
	for _, r := range mod {
		if unicode.IsUpper(r) {
			b.WriteRune('!')
			b.WriteRune(unicode.ToLower(r))
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func canonPath(p string) string {
	abs, err := filepath.EvalSymlinks(p)
	if err != nil {
		abs = p
	}
	return filepath.ToSlash(cleanWindowsPath(abs))
}
