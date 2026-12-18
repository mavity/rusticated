// This file replaces syscall/syscall_wasip1.go for the rusticated WASM host.
// It replaces the WASI clock import with the rusticated env.get_time ABI.

// Copyright 2023 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

//go:build wasip1

package syscall

import (
	"errors"
	"internal/oserror"
	"internal/strconv"
	"sync"
	"sync/atomic"
	"unsafe"
)

type Dircookie = uint64

type Filetype = uint8

const (
	FILETYPE_UNKNOWN Filetype = iota
	FILETYPE_BLOCK_DEVICE
	FILETYPE_CHARACTER_DEVICE
	FILETYPE_DIRECTORY
	FILETYPE_REGULAR_FILE
	FILETYPE_SOCKET_DGRAM
	FILETYPE_SOCKET_STREAM
	FILETYPE_SYMBOLIC_LINK
)

const (
	SHUT_RD   = 0
	SHUT_WR   = 1
	SHUT_RDWR = 2
)

type Dirent struct {
	// The offset of the next directory entry stored in this directory.
	Next Dircookie
	// The serial number of the file referred to by this directory entry.
	Ino uint64
	// The length of the name of the directory entry.
	Namlen uint32
	// The type of the file referred to by this directory entry.
	Type Filetype
	// Name of the directory entry.
	Name *byte
}

func direntIno(buf []byte) (uint64, bool) {
	return readInt(buf, unsafe.Offsetof(Dirent{}.Ino), unsafe.Sizeof(Dirent{}.Ino))
}

func direntReclen(buf []byte) (uint64, bool) {
	namelen, ok := direntNamlen(buf)
	return 24 + namelen, ok
}

func direntNamlen(buf []byte) (uint64, bool) {
	return readInt(buf, unsafe.Offsetof(Dirent{}.Namlen), unsafe.Sizeof(Dirent{}.Namlen))
}

// An Errno is an unsigned number describing an error condition.
// It implements the error interface. The zero Errno is by convention
// a non-error, so code to convert from Errno to error should use:
//
//	var err = nil
//	if errno != 0 {
//		err = errno
//	}
type Errno uint32

func (e Errno) Error() string {
	if 0 <= int(e) && int(e) < len(errorstr) {
		s := errorstr[e]
		if s != "" {
			return s
		}
	}
	return "errno " + strconv.Itoa(int(e))
}

func (e Errno) Is(target error) bool {
	switch target {
	case oserror.ErrPermission:
		return e == EACCES || e == EPERM
	case oserror.ErrExist:
		return e == EEXIST || e == ENOTEMPTY
	case oserror.ErrNotExist:
		return e == ENOENT
	case errors.ErrUnsupported:
		return e == ENOSYS
	}
	return false
}

func (e Errno) Temporary() bool {
	return e == EINTR || e == EMFILE || e.Timeout()
}

func (e Errno) Timeout() bool {
	return e == EAGAIN || e == ETIMEDOUT
}

// A Signal is a number describing a process signal.
// It implements the [os.Signal] interface.
type Signal uint8

//go:wasmimport env process_signal
func rusticated_process_signal(processHandle uint64, signum uint32)

// ProcessSignal sends a signal to a child process handle returned by process_spawn.
func ProcessSignal(processHandle uint64, signum Signal) {
	rusticated_process_signal(processHandle, uint32(signum))
}

const (
	SIGNONE Signal = iota
	SIGHUP
	SIGINT
	SIGQUIT
	SIGILL
	SIGTRAP
	SIGABRT
	SIGBUS
	SIGFPE
	SIGKILL
	SIGUSR1
	SIGSEGV
	SIGUSR2
	SIGPIPE
	SIGALRM
	SIGTERM
	SIGCHLD
	SIGCONT
	SIGSTOP
	SIGTSTP
	SIGTTIN
	SIGTTOU
	SIGURG
	SIGXCPU
	SIGXFSZ
	SIGVTARLM
	SIGPROF
	SIGWINCH
	SIGPOLL
	SIGPWR
	SIGSYS
)

func (s Signal) Signal() {}

func (s Signal) String() string {
	switch s {
	case SIGNONE:
		return "no signal"
	case SIGHUP:
		return "hangup"
	case SIGINT:
		return "interrupt"
	case SIGQUIT:
		return "quit"
	case SIGILL:
		return "illegal instruction"
	case SIGTRAP:
		return "trace/breakpoint trap"
	case SIGABRT:
		return "abort"
	case SIGBUS:
		return "bus error"
	case SIGFPE:
		return "floating point exception"
	case SIGKILL:
		return "killed"
	case SIGUSR1:
		return "user defined signal 1"
	case SIGSEGV:
		return "segmentation fault"
	case SIGUSR2:
		return "user defined signal 2"
	case SIGPIPE:
		return "broken pipe"
	case SIGALRM:
		return "alarm clock"
	case SIGTERM:
		return "terminated"
	case SIGCHLD:
		return "child exited"
	case SIGCONT:
		return "continued"
	case SIGSTOP:
		return "stopped (signal)"
	case SIGTSTP:
		return "stopped"
	case SIGTTIN:
		return "stopped (tty input)"
	case SIGTTOU:
		return "stopped (tty output)"
	case SIGURG:
		return "urgent I/O condition"
	case SIGXCPU:
		return "CPU time limit exceeded"
	case SIGXFSZ:
		return "file size limit exceeded"
	case SIGVTARLM:
		return "virtual timer expired"
	case SIGPROF:
		return "profiling timer expired"
	case SIGWINCH:
		return "window changed"
	case SIGPOLL:
		return "I/O possible"
	case SIGPWR:
		return "power failure"
	case SIGSYS:
		return "bad system call"
	default:
		return "signal " + strconv.Itoa(int(s))
	}
}

const (
	Stdin  = 0
	Stdout = 1
	Stderr = 2
)

const (
	O_RDONLY = 0
	O_WRONLY = 1
	O_RDWR   = 2

	O_CREAT     = 0100
	O_CREATE    = O_CREAT
	O_TRUNC     = 01000
	O_APPEND    = 02000
	O_EXCL      = 0200
	O_SYNC      = 010000
	O_DIRECTORY = 020000
	O_NOFOLLOW  = 0400

	O_CLOEXEC = 0
)

const (
	F_DUPFD   = 0
	F_GETFD   = 1
	F_SETFD   = 2
	F_GETFL   = 3
	F_SETFL   = 4
	F_GETOWN  = 5
	F_SETOWN  = 6
	F_GETLK   = 7
	F_SETLK   = 8
	F_SETLKW  = 9
	F_RGETLK  = 10
	F_RSETLK  = 11
	F_CNVT    = 12
	F_RSETLKW = 13

	F_RDLCK   = 1
	F_WRLCK   = 2
	F_UNLCK   = 3
	F_UNLKSYS = 4
)

const (
	S_IFMT        = 0000370000
	S_IFSHM_SYSV  = 0000300000
	S_IFSEMA      = 0000270000
	S_IFCOND      = 0000260000
	S_IFMUTEX     = 0000250000
	S_IFSHM       = 0000240000
	S_IFBOUNDSOCK = 0000230000
	S_IFSOCKADDR  = 0000220000
	S_IFDSOCK     = 0000210000

	S_IFSOCK = 0000140000
	S_IFLNK  = 0000120000
	S_IFREG  = 0000100000
	S_IFBLK  = 0000060000
	S_IFDIR  = 0000040000
	S_IFCHR  = 0000020000
	S_IFIFO  = 0000010000

	S_UNSUP = 0000370000

	S_ISUID = 0004000
	S_ISGID = 0002000
	S_ISVTX = 0001000

	S_IREAD  = 0400
	S_IWRITE = 0200
	S_IEXEC  = 0100

	S_IRWXU = 0700
	S_IRUSR = 0400
	S_IWUSR = 0200
	S_IXUSR = 0100

	S_IRWXG = 070
	S_IRGRP = 040
	S_IWGRP = 020
	S_IXGRP = 010

	S_IRWXO = 07
	S_IROTH = 04
	S_IWOTH = 02
	S_IXOTH = 01
)

type WaitStatus uint32

func (w WaitStatus) Exited() bool       { return true }
func (w WaitStatus) ExitStatus() int    { return int(w) }
func (w WaitStatus) Signaled() bool     { return false }
func (w WaitStatus) Signal() Signal     { return 0 }
func (w WaitStatus) CoreDump() bool     { return false }
func (w WaitStatus) Stopped() bool      { return false }
func (w WaitStatus) Continued() bool    { return false }
func (w WaitStatus) StopSignal() Signal { return 0 }
func (w WaitStatus) TrapCause() int     { return 0 }

// Rusage is a placeholder to allow compilation of the [os/exec] package
// because we need Go programs to be portable across platforms. WASI does
// not have a mechanism to spawn processes so there is no reason for an
// application to take a dependency on this type.
type Rusage struct {
	Utime Timeval
	Stime Timeval
}

// ProcAttr holds attributes that will be applied to a new process started
// by StartProcess.
type ProcAttr struct {
	Dir   string
	Env   []string
	Files []uintptr
	Sys   *SysProcAttr
}

type SysProcAttr struct {
	Chroot     string
	Credential *Credential
	Ptrace     bool
	Setsid     bool
	Setpgid    bool
	Foreground bool
	Pgid       int
}

// Credential holds user and group identities to be assumed
// by a child process started by StartProcess.
type Credential struct {
	Uid         uint32   // User ID.
	Gid         uint32   // Group ID.
	Groups      []uint32 // Supplementary group IDs.
	NoSetGroups bool     // If true, don't set supplementary groups
}

const (
	SYS_IOCTL = 16
)

const (
	TCGETS     = 0x5401
	TCSETS     = 0x5402
	TCSETSW    = 0x5403
	TCSETSF    = 0x5404
	TIOCGWINSZ = 0x5413
	TIOCSWINSZ = 0x5414
)

type Winsize struct {
	Row    uint16
	Col    uint16
	Xpixel uint16
	Ypixel uint16
}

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

func Syscall(trap, a1, a2, a3 uintptr) (r1, r2 uintptr, err Errno) {
	if trap == SYS_IOCTL {
		handle, errno := fdToHandle(int32(a1))
		if errno != 0 {
			return 0, 0, errno
		}
		switch a2 {
		case TIOCGWINSZ:
			size := rusticated_tty_get_size(handle)
			ws := (*Winsize)(unsafe.Pointer(a3))
			ws.Row = uint16(size & 0xFFFF)
			ws.Col = uint16(size >> 16)
			return 0, 0, 0
		case TIOCSWINSZ:
			ws := (*Winsize)(unsafe.Pointer(a3))
			errCode := rusticated_tty_set_size(handle, uint32(ws.Col), uint32(ws.Row))
			if errCode != 0 {
				return 0, 0, Errno(errCode)
			}
			return 0, 0, 0
		case TCSETS, TCSETSW, TCSETSF:
			if !Isatty(a1) {
				return 0, 0, ENOTTY
			}
			// Inspect the requested termios to decide on raw mode.
			// Bubbletea/x/term turns off ICANON and ECHO for raw mode.
			t := (*Termios)(unsafe.Pointer(a3))
			mode := int32(0)
			if (t.Lflag & (0x02 | 0x08)) == 0 { // ICANON=0x02, ECHO=0x08
				mode = 1
			}
			rusticated_tty_set_mode(handle, mode)
			return 0, 0, 0
		case TCGETS:
			if !Isatty(a1) {
				return 0, 0, ENOTTY
			}
			t := (*Termios)(unsafe.Pointer(a3))
			*t = Termios{
				Iflag: 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x20 | 0x40 | 0x80 | 0x100 | 0x400, // various unix defaults
				Oflag: 0x01 | 0x04,
				Cflag: 0x30 | 0x80,
				Lflag: 0x01 | 0x02 | 0x08 | 0x10 | 0x20 | 0x40 | 0x80 | 0x100 | 0x8000,
			}
			t.Cc[6] = 1 // VMIN = 1 (block for at least one char)
			return 0, 0, 0
		}
	}
	return 0, 0, ENOSYS
}

func Syscall6(trap, a1, a2, a3, a4, a5, a6 uintptr) (r1, r2 uintptr, err Errno) {
	return 0, 0, ENOSYS
}

func RawSyscall(trap, a1, a2, a3 uintptr) (r1, r2 uintptr, err Errno) {
	return Syscall(trap, a1, a2, a3)
}

func RawSyscall6(trap, a1, a2, a3, a4, a5, a6 uintptr) (r1, r2 uintptr, err Errno) {
	return Syscall6(trap, a1, a2, a3, a4, a5, a6)
}

func Sysctl(key string) (string, error) {
	if key == "kern.hostname" {
		if pi := GetPlatformInfo(); pi != nil && pi.Hostname != "" {
			return pi.Hostname, nil
		}
		return "localhost", nil
	}
	return "", ENOSYS
}

func Getuid() int {
	return 1
}

func Getgid() int {
	return 1
}

func Geteuid() int {
	return 1
}

func Getegid() int {
	return 1
}

func Getgroups() ([]int, error) {
	return []int{1}, nil
}

func Getpid() int {
	return 1
}

func Getppid() int {
	return 0
}

var (
	childProcsMu sync.Mutex
	childProcs   = map[uint64]struct{}{}
)

func Gettimeofday(tv *Timeval) error {
	var time timestamp
	if errno := clock_time_get(clockRealtime, 1e3, &time); errno != 0 {
		return errno
	}
	tv.setTimestamp(time)
	return nil
}

func Kill(pid int, signum Signal) error {
	if pid > 0 && pid != Getpid() {
		h := uint64(pid)
		childProcsMu.Lock()
		_, ok := childProcs[h]
		childProcsMu.Unlock()
		if !ok {
			return ESRCH
		}
		if signum == 0 {
			return nil
		}
		rusticated_process_signal(h, uint32(signum))
		return nil
	}
	if signum == 0 {
		return nil
	}
	ProcExit(128 + int32(signum))
	return nil
}

func Sendfile(outfd int, infd int, offset *int64, count int) (written int, err error) {
	return 0, ENOSYS
}

func StartProcess(argv0 string, argv []string, attr *ProcAttr) (pid int, handle uintptr, err error) {
	// Build the null-separated config for process_spawn:
	// program\0arg1\0arg2\0\0env1=val\0env2=val\0\0cwd\0\0stdio0\0stdio1\0stdio2\0...stdioN\0\0
	var cfg []byte
	appendStr := func(s string) {
		cfg = append(cfg, s...)
		cfg = append(cfg, 0)
	}
	appendStr(argv0)
	// argv[0] is the program name by convention — skip it, pass argv[1:] as real args.
	for _, a := range argv[1:] {
		appendStr(a)
	}
	cfg = append(cfg, 0) // end of args section

	if attr != nil && len(attr.Env) > 0 {
		for _, e := range attr.Env {
			appendStr(e)
		}
	}
	cfg = append(cfg, 0) // end of env section

	if attr != nil && attr.Dir != "" {
		appendStr(attr.Dir)
	}
	cfg = append(cfg, 0) // end of cwd section

	if attr != nil && len(attr.Files) > 0 {
		for i, h := range attr.Files {
			// In standard Go, passing 0/1/2 to StartProcess implies inheritance
			// if they represent the existing standard streams.
			if h == uintptr(i) && i < 3 {
				appendStr("inherit")
			} else if h == ^uintptr(0) {
				appendStr("null")
			} else {
				// Translate guest FD number to host handle number.
				// attr.Files contains guest FDs, but the host process_spawn
				// "fd:X" spec expects host handle IDs, which are a separate namespace.
				hostH, errno := fdToHandle(int32(h))
				if errno != 0 {
					return 0, 0, errnoErr(errno)
				}
				appendStr("fd:" + strconv.Itoa(int(hostH)))
			}
		}
	} else {
		// Default to inherit for 0,1,2
		appendStr("inherit") // stdin
		appendStr("inherit") // stdout
		appendStr("inherit") // stderr
	}
	cfg = append(cfg, 0) // end of stdio section

	var ctx overlappedContext
	rusticated_process_spawn(unsafe.Pointer(&ctx.o), &cfg[0], uint32(len(cfg)))
	awaitOverlapped(&ctx)
	if ctx.o.hostError != 0 {
		return 0, 0, errnoErr(Errno(ctx.o.hostError))
	}
	// resultExt is the process handle in the low 32 bits.
	h_child := ctx.o.resultExt & 0xFFFFFFFF

	childProcsMu.Lock()
	childProcs[h_child] = struct{}{}
	childProcsMu.Unlock()

	return int(h_child), uintptr(h_child), nil
}

func Wait4(pid int, wstatus *WaitStatus, options int, rusage *Rusage) (wpid int, err error) {
	var ctx overlappedContext
	rusticated_process_wait(unsafe.Pointer(&ctx.o), uint64(pid))
	awaitOverlapped(&ctx)
	if ctx.o.hostError != 0 {
		return 0, errnoErr(Errno(ctx.o.hostError))
	}
	childProcsMu.Lock()
	delete(childProcs, uint64(pid))
	childProcsMu.Unlock()
	// resultExt packs: (exitCode << 32) | exitCode
	exitCode := int(uint32(ctx.o.resultExt))
	if wstatus != nil {
		*wstatus = WaitStatus(exitCode)
	}
	return pid, nil
}

var rusticatedUmask atomic.Uint32

func init() {
	rusticatedUmask.Store(0o022)
}

func Umask(mask int) int {
	return int(rusticatedUmask.Swap(uint32(mask) & 0o777))
}

func GetUmask() int {
	return int(rusticatedUmask.Load())
}

type Timespec struct {
	Sec  int64
	Nsec int64
}

func (ts *Timespec) timestamp() timestamp {
	return timestamp(ts.Sec*1e9) + timestamp(ts.Nsec)
}

func Major(dev uint64) uint32 {
	return uint32((dev>>8)&0xfff) | uint32((dev>>32)&0xfffff000)
}

func Minor(dev uint64) uint32 {
	return uint32(dev&0xff) | uint32((dev>>12)&0xffffff00)
}

func (ts *Timespec) setTimestamp(t timestamp) {
	ts.Sec = int64(t / 1e9)
	ts.Nsec = int64(t % 1e9)
}

type Timeval struct {
	Sec  int64
	Usec int64
}

func (tv *Timeval) timestamp() timestamp {
	return timestamp(tv.Sec*1e9) + timestamp(tv.Usec*1e3)
}

func (tv *Timeval) setTimestamp(t timestamp) {
	tv.Sec = int64(t / 1e9)
	tv.Usec = int64((t % 1e9) / 1e3)
}

func setTimespec(sec, nsec int64) Timespec {
	return Timespec{Sec: sec, Nsec: nsec}
}

func setTimeval(sec, usec int64) Timeval {
	return Timeval{Sec: sec, Usec: usec}
}

type clockid = uint32

const (
	clockRealtime clockid = iota
	clockMonotonic
	clockProcessCPUTimeID
	clockThreadCPUTimeID
)

//go:wasmimport env get_time
func rusticated_clock() uint64

func clock_time_get(id clockid, precision timestamp, time *timestamp) Errno {
	*time = rusticated_clock()
	return 0
}

// SetNonblock is provided by fs_rusticated.go

type Rlimit struct {
	Cur uint64
	Max uint64
}

const (
	RLIMIT_NOFILE = iota
)

func Getrlimit(which int, lim *Rlimit) error {
	return ENOSYS
}
