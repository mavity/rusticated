//! Relocation-free `no_std` Linux PAL compiled via host-native SRK+AOT
//! (`-Z codegen-backend=rustc_codegen_srk -C llvm-args=--emit-flat-pic`).
//!
//! Mirrors `mohabbat/pal/unix/platform_linux.zig` and `mohabbat/pal/abi/guest.zig`
//! with zero `.data.rel.ro` / `.rela.dyn` fixups and zero `applySelfRelocs`.

#![no_std]
#![no_main]

use core::ptr;

const PREFIX_ABI_OFFSET: usize = 0x20000;
const PREFIX_GLOBALS_OFFSET: usize = 0x10000;

const FLAG_COMPLETED: u32 = 1 << 0;
const READ_FLAG_POSITIONAL: u32 = 1 << 24;
const WRITE_FLAG_POSITIONAL: u32 = 1 << 25;

const MEM_READWRITE: u32 = 1;
#[allow(dead_code)]
const MEM_CODE_JIT_RW: u32 = 2;
const MEM_CODE_EXEC_RX: u32 = 3;
const MEM_RESERVE_ONLY: u32 = 4;

const ERROR_ACCES: u32 = 2;
const ERROR_AGAIN: u32 = 6;
const ERROR_BADF: u32 = 8;
const ERROR_CANCELED: u32 = 11;
const ERROR_CONNREFUSED: u32 = 14;
const ERROR_EXIST: u32 = 20;
const ERROR_INVALID: u32 = 28;
const ERROR_IO: u32 = 29;
const ERROR_ISDIR: u32 = 31;
const ERROR_NOENT: u32 = 44;
const ERROR_NOMEM: u32 = 48;
const ERROR_UNSUPPORTED: u32 = 52;
const ERROR_NOTDIR: u32 = 54;
const ERROR_NOTTY: u32 = 59;
const ERROR_PERM: u32 = 63;
const ERROR_PIPE: u32 = 64;
const ERROR_SPIPE: u32 = 70;
const ERROR_TIMEDOUT: u32 = 73;

const OS_KIND_LINUX: u16 = 2;
#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const CPU_TYPE_CUR: u16 = 1;
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const CPU_TYPE_CUR: u16 = 2;

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const BUILD_PLATFORM: &[u8] = b"linux-amd64";
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const BUILD_PLATFORM: &[u8] = b"linux-arm64";

const STAT_KIND_UNKNOWN: u32 = 0;
const STAT_KIND_FILE: u32 = 1;
const STAT_KIND_DIR: u32 = 2;
const STAT_KIND_SYMLINK: u32 = 3;
const STAT_KIND_CHAR: u32 = 4;
const STAT_KIND_FIFO: u32 = 5;
const STAT_KIND_SOCKET: u32 = 6;

const OPEN_FLAG_CREATE: u32 = 0x40;
const OPEN_FLAG_EXCL: u32 = 0x80;
const OPEN_FLAG_TRUNC: u32 = 0x200;
const OPEN_FLAG_APPEND: u32 = 0x400;
const OPEN_FLAG_DIRECTORY: u32 = 0x2000;

const PATH_STAT_FLAG_NOFOLLOW: u32 = 1 << 0;
const PATH_REMOVE_FLAG_DIR: u32 = 1 << 0;
const PATH_SET_TIMES_FLAG_NOFOLLOW: u32 = 1 << 4;

const AT_FDCWD: i64 = -100;
const AT_SYMLINK_NOFOLLOW: u64 = 0x100;
const AT_REMOVEDIR: u64 = 0x200;

const O_RDONLY: u32 = 0;
const O_WRONLY: u32 = 1;
const O_RDWR: u32 = 2;
const O_CREAT: u32 = 0o100;
const O_EXCL: u32 = 0o200;
const O_TRUNC: u32 = 0o1000;
const O_APPEND: u32 = 0o2000;
const O_NONBLOCK: u32 = 0o4000;
const O_CLOEXEC: u32 = 0o2000000;
#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const O_DIRECTORY: u32 = 0o200000;
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const O_DIRECTORY: u32 = 0o40000;

const AF_INET: u64 = 2;
const SOCK_STREAM: u64 = 1;
const SOCK_DGRAM: u64 = 2;
const IPPROTO_TCP: u64 = 6;
const IPPROTO_UDP: u64 = 17;
const SOL_SOCKET: u64 = 1;
const SO_REUSEADDR: u64 = 2;
const SO_ERROR: u64 = 4;
const MSG_NOSIGNAL: u64 = 0x4000;

const POLLIN: i16 = 0x0001;
const POLLOUT: i16 = 0x0004;
const POLLERR: i16 = 0x0008;
const POLLHUP: i16 = 0x0010;
const TCGETS: u64 = 0x5401;
const TCSETS: u64 = 0x5402;
const TIOCGWINSZ: u64 = 0x5413;
const TIOCSWINSZ: u64 = 0x5414;

const SIG_BLOCK: u64 = 0;
const SIGCHLD: u64 = 17;
const SFD_NONBLOCK: u64 = 0o4000;
const SFD_CLOEXEC: u64 = 0o2000000;
const IN_NONBLOCK: u64 = 0o4000;
const IN_CLOEXEC: u64 = 0o2000000;
const IN_ALL_EVENTS: u64 = 0x0000_0fff;

// Linux syscall numbers (matching `mohabbat/pal/unix/linux_sys.zig`).
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
mod nr {
    pub const GETCWD: u64 = 17;
    pub const DUP3: u64 = 24;
    pub const FCNTL: u64 = 25;
    pub const INOTIFY_INIT1: u64 = 26;
    pub const INOTIFY_ADD_WATCH: u64 = 27;
    pub const IOCTL: u64 = 29;
    pub const MKDIRAT: u64 = 34;
    pub const UNLINKAT: u64 = 35;
    pub const SYMLINKAT: u64 = 36;
    pub const LINKAT: u64 = 37;
    pub const RENAMEAT: u64 = 38;
    pub const FTRUNCATE: u64 = 46;
    pub const CHDIR: u64 = 49;
    pub const FCHMODAT: u64 = 53;
    pub const OPENAT: u64 = 56;
    pub const CLOSE: u64 = 57;
    pub const PIPE2: u64 = 59;
    pub const GETDENTS64: u64 = 61;
    pub const LSEEK: u64 = 62;
    pub const READ: u64 = 63;
    pub const WRITE: u64 = 64;
    pub const PWRITE64: u64 = 66;
    pub const PREAD64: u64 = 67;
    pub const PPOLL: u64 = 73;
    pub const SIGNALFD4: u64 = 74;
    pub const READLINKAT: u64 = 78;
    pub const NEWFSTATAT: u64 = 79;
    pub const UTIMENSAT: u64 = 88;
    pub const EXIT_GROUP: u64 = 94;
    pub const CLOCK_GETTIME: u64 = 113;
    pub const KILL: u64 = 129;
    pub const RT_SIGPROCMASK: u64 = 135;
    pub const SOCKET: u64 = 198;
    pub const BIND: u64 = 200;
    pub const LISTEN: u64 = 201;
    pub const CONNECT: u64 = 203;
    pub const GETSOCKNAME: u64 = 204;
    pub const SENDTO: u64 = 206;
    pub const SETSOCKOPT: u64 = 208;
    pub const GETSOCKOPT: u64 = 209;
    pub const MUNMAP: u64 = 215;
    pub const CLONE: u64 = 220;
    pub const EXECVE: u64 = 221;
    pub const MMAP: u64 = 222;
    pub const MPROTECT: u64 = 226;
    pub const ACCEPT4: u64 = 242;
    pub const WAIT4: u64 = 260;
    pub const GETRANDOM: u64 = 278;
    pub const IO_URING_SETUP: u64 = 425;
    pub const IO_URING_ENTER: u64 = 426;
}

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
mod nr {
    pub const READ: u64 = 0;
    pub const WRITE: u64 = 1;
    pub const CLOSE: u64 = 3;
    pub const LSEEK: u64 = 8;
    pub const MMAP: u64 = 9;
    pub const MPROTECT: u64 = 10;
    pub const MUNMAP: u64 = 11;
    pub const RT_SIGPROCMASK: u64 = 14;
    pub const IOCTL: u64 = 16;
    pub const PREAD64: u64 = 17;
    pub const PWRITE64: u64 = 18;
    pub const SOCKET: u64 = 41;
    pub const CONNECT: u64 = 42;
    pub const SENDTO: u64 = 44;
    pub const BIND: u64 = 49;
    pub const LISTEN: u64 = 50;
    pub const GETSOCKNAME: u64 = 51;
    pub const SETSOCKOPT: u64 = 54;
    pub const GETSOCKOPT: u64 = 55;
    pub const CLONE: u64 = 56;
    pub const EXECVE: u64 = 59;
    pub const WAIT4: u64 = 61;
    pub const KILL: u64 = 62;
    pub const FCNTL: u64 = 72;
    pub const FTRUNCATE: u64 = 77;
    pub const GETCWD: u64 = 79;
    pub const CHDIR: u64 = 80;
    pub const GETDENTS64: u64 = 217;
    pub const CLOCK_GETTIME: u64 = 228;
    pub const EXIT_GROUP: u64 = 231;
    pub const INOTIFY_ADD_WATCH: u64 = 254;
    pub const OPENAT: u64 = 257;
    pub const MKDIRAT: u64 = 258;
    pub const NEWFSTATAT: u64 = 262;
    pub const UNLINKAT: u64 = 263;
    pub const RENAMEAT: u64 = 264;
    pub const LINKAT: u64 = 265;
    pub const SYMLINKAT: u64 = 266;
    pub const READLINKAT: u64 = 267;
    pub const FCHMODAT: u64 = 268;
    pub const PPOLL: u64 = 271;
    pub const UTIMENSAT: u64 = 280;
    pub const ACCEPT4: u64 = 288;
    pub const SIGNALFD4: u64 = 289;
    pub const DUP3: u64 = 292;
    pub const PIPE2: u64 = 293;
    pub const INOTIFY_INIT1: u64 = 294;
    pub const GETRANDOM: u64 = 318;
    pub const IO_URING_SETUP: u64 = 425;
    pub const IO_URING_ENTER: u64 = 426;
}

use nr::{
    ACCEPT4 as NR_ACCEPT4, BIND as NR_BIND, CHDIR as NR_CHDIR, CLOCK_GETTIME as NR_CLOCK_GETTIME,
    CLONE as NR_CLONE, CLOSE as NR_CLOSE, CONNECT as NR_CONNECT, DUP3 as NR_DUP3,
    EXECVE as NR_EXECVE, EXIT_GROUP as NR_EXIT_GROUP, FCHMODAT as NR_FCHMODAT, FCNTL as NR_FCNTL,
    FTRUNCATE as NR_FTRUNCATE, GETCWD as NR_GETCWD, GETDENTS64 as NR_GETDENTS64,
    GETRANDOM as NR_GETRANDOM, GETSOCKNAME as NR_GETSOCKNAME, GETSOCKOPT as NR_GETSOCKOPT,
    INOTIFY_ADD_WATCH as NR_INOTIFY_ADD_WATCH, INOTIFY_INIT1 as NR_INOTIFY_INIT1,
    IO_URING_ENTER as NR_IO_URING_ENTER, IO_URING_SETUP as NR_IO_URING_SETUP,
    IOCTL as NR_IOCTL, KILL as NR_KILL, LINKAT as NR_LINKAT, LISTEN as NR_LISTEN, LSEEK as NR_LSEEK,
    MKDIRAT as NR_MKDIRAT, MMAP as NR_MMAP, MPROTECT as NR_MPROTECT, MUNMAP as NR_MUNMAP,
    NEWFSTATAT as NR_NEWFSTATAT, OPENAT as NR_OPENAT, PIPE2 as NR_PIPE2, PPOLL as NR_PPOLL,
    PREAD64 as NR_PREAD64, PWRITE64 as NR_PWRITE64, READ as NR_READ, READLINKAT as NR_READLINKAT,
    RENAMEAT as NR_RENAMEAT, RT_SIGPROCMASK as NR_RT_SIGPROCMASK, SENDTO as NR_SENDTO,
    SETSOCKOPT as NR_SETSOCKOPT,
    SIGNALFD4 as NR_SIGNALFD4, SOCKET as NR_SOCKET, SYMLINKAT as NR_SYMLINKAT,
    UNLINKAT as NR_UNLINKAT, UTIMENSAT as NR_UTIMENSAT, WAIT4 as NR_WAIT4, WRITE as NR_WRITE,
};

const CLOCK_REALTIME: u64 = 0;
const CLOCK_MONOTONIC: u64 = 1;

const PROT_NONE: u64 = 0;
const PROT_READ: u64 = 1;
const PROT_WRITE: u64 = 2;
const PROT_EXEC: u64 = 4;
const MAP_SHARED: u64 = 0x01;
const MAP_PRIVATE: u64 = 0x02;
const MAP_ANONYMOUS: u64 = 0x20;
const MAP_NORESERVE: u64 = 0x4000;
const MAP_POPULATE: u64 = 0x8000;

const IORING_OFF_SQ_RING: u64 = 0;
const IORING_OFF_CQ_RING: u64 = 0x8000_000;
const IORING_OFF_SQES: u64 = 0x1000_0000;
const IORING_FEAT_SINGLE_MMAP: u32 = 1 << 0;
const IORING_FEAT_EXT_ARG: u32 = 1 << 8;
const IORING_ENTER_GETEVENTS: u32 = 1 << 0;
const IORING_ENTER_EXT_ARG: u32 = 1 << 3;
const IORING_OP_NOP: u8 = 0;
const IORING_OP_POLL_ADD: u8 = 6;
const IORING_OP_POLL_REMOVE: u8 = 7;
const IORING_OP_TIMEOUT: u8 = 11;
const IORING_OP_READ: u8 = 22;
const IORING_OP_WRITE: u8 = 23;

const URING_TAG_IO: u64 = 1u64 << 60;
const URING_TAG_POLL: u64 = 2u64 << 60;
const URING_TAG_SIGNAL: u64 = 3u64 << 60;
const URING_TAG_TIMEOUT: u64 = 4u64 << 60;
const URING_TAG_MASK: u64 = 0xfu64 << 60;

const MAX_HANDLES: usize = 256;
const MAX_OPS: usize = 256;

const OP_NONE: u8 = 0;
const OP_TIMER: u8 = 1;
const OP_READ_FD: u8 = 2;
const OP_WRITE_FD: u8 = 3;
const OP_ACCEPT: u8 = 4;
const OP_NET_CONNECT: u8 = 5;
const OP_WAIT_PROC: u8 = 6;
const OP_SIGNAL_WAIT: u8 = 7;
const OP_DNS_LOOKUP: u8 = 8;
const OP_WATCH_READ: u8 = 9;
const OP_SYSTEM_INFO_WAIT: u8 = 10;
const OP_URING_IO: u8 = 11;

const HANDLE_FILE: u8 = 1;
const HANDLE_DIR: u8 = 2;
const HANDLE_SOCKET: u8 = 3;
const HANDLE_PIPE: u8 = 4;
const HANDLE_PROC: u8 = 5;

unsafe extern "C" {
    fn __srk_blob_origin() -> *mut u8;
    fn __srk_dmb();
    fn __srk_isb();
    fn __srk_icache_invalidate(addr: *const u8);
    fn __srk_host_syscall1(nr: u64, a0: u64) -> i64;
    fn __srk_host_syscall2(nr: u64, a0: u64, a1: u64) -> i64;
    fn __srk_host_syscall3(nr: u64, a0: u64, a1: u64, a2: u64) -> i64;
    fn __srk_host_syscall4(nr: u64, a0: u64, a1: u64, a2: u64, a3: u64) -> i64;
    fn __srk_host_syscall6(nr: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) -> i64;
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    unsafe {
        let _ = __srk_host_syscall1(NR_EXIT_GROUP, 101);
    }
    loop {}
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct UnixPlatformHost {
    pub runtime_slice: *const u8,
    pub runtime_slice_size: usize,
    pub argv: *const *const u8,
    pub argc: usize,
    pub envp: *const *const u8,
    pub envc: usize,
    pub pid: u32,
    pub _pad: u32,
    pub wasm_bytes: *const u8,
    pub wasm_len: usize,
    pub kwemu_bytes: *const u8,
    pub kwemu_len: usize,
    pub node_bytes: *const u8,
    pub node_len: usize,
}

#[repr(C)]
pub struct Overlapped {
    pub flags: u32,
    pub error: u32,
    pub continued: u64,
    pub result_ext: u64,
}

const _: () = assert!(core::mem::size_of::<Overlapped>() == 24);

#[repr(C)]
pub struct ProcessSpawnOverlapped {
    pub header: Overlapped,
    pub child_handle: u64,
    pub pty_handle: u64,
    pub in_handle: u64,
    pub out_handle: u64,
    pub err_handle: u64,
}

const _: () = assert!(core::mem::size_of::<ProcessSpawnOverlapped>() == 64);

#[repr(C)]
pub struct SockAddrIn {
    pub family: u16,
    pub port_be: u16,
    pub addr: [u8; 4],
    pub zero: [u8; 8],
}

#[repr(C)]
pub struct Winsize {
    pub ws_row: u16,
    pub ws_col: u16,
    pub ws_xpixel: u16,
    pub ws_ypixel: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Termios {
    pub c_iflag: u32,
    pub c_oflag: u32,
    pub c_cflag: u32,
    pub c_lflag: u32,
    pub c_line: u8,
    pub c_cc: [u8; 32],
    pub c_ispeed: u32,
    pub c_ospeed: u32,
}

#[repr(C)]
pub struct Timespec {
    pub sec: i64,
    pub nsec: i64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringSqe {
    pub opcode: u8,
    pub flags: u8,
    pub ioprio: u16,
    pub fd: i32,
    pub off: u64,
    pub addr: u64,
    pub len: u32,
    pub op_flags: u32,
    pub user_data: u64,
    pub buf_index: u16,
    pub personality: u16,
    pub splice_fd_in: i32,
    pub addr3: u64,
    pub _pad2: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringCqe {
    pub user_data: u64,
    pub res: i32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringSqRingOffsets {
    pub head: u32,
    pub tail: u32,
    pub ring_mask: u32,
    pub ring_entries: u32,
    pub flags: u32,
    pub dropped: u32,
    pub array: u32,
    pub resv1: u32,
    pub user_addr: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringCqRingOffsets {
    pub head: u32,
    pub tail: u32,
    pub ring_mask: u32,
    pub ring_entries: u32,
    pub overflow: u32,
    pub cqes: u32,
    pub flags: u32,
    pub resv1: u32,
    pub user_addr: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringParams {
    pub sq_entries: u32,
    pub cq_entries: u32,
    pub flags: u32,
    pub sq_thread_cpu: u32,
    pub sq_thread_idle: u32,
    pub features: u32,
    pub wq_fd: u32,
    pub resv: [u32; 3],
    pub sq_off: IoUringSqRingOffsets,
    pub cq_off: IoUringCqRingOffsets,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoUringGetEventsArg {
    pub sigmask: u64,
    pub sigmask_sz: u32,
    pub pad: u32,
    pub ts: u64,
}

const _: () = assert!(core::mem::size_of::<IoUringSqe>() == 64);
const _: () = assert!(core::mem::size_of::<IoUringCqe>() == 16);
const _: () = assert!(core::mem::size_of::<IoUringParams>() == 120);
const _: () = assert!(core::mem::size_of::<IoUringGetEventsArg>() == 24);

#[repr(C)]
#[derive(Clone, Copy)]
struct IoUringState {
    ring_fd: i32,
    features: u32,
    usable: u8,
    single_mmap: u8,
    _pad0: [u8; 2],
    sq_mask: u32,
    sq_entries: u32,
    cq_mask: u32,
    cq_entries: u32,
    sq_pending: u32,
    poll_gen: u32,
    sq_head: *mut u32,
    sq_tail: *mut u32,
    sq_array: *mut u32,
    sqes: *mut IoUringSqe,
    cq_head: *mut u32,
    cq_tail: *mut u32,
    cqes: *const IoUringCqe,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PollFd {
    pub fd: i32,
    pub events: i16,
    pub revents: i16,
}

#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
#[repr(C)]
pub struct LinuxStat {
    pub dev: u64,
    pub ino: u64,
    pub mode: u32,
    pub nlink: u32,
    pub uid: u32,
    pub gid: u32,
    pub rdev: u64,
    pub _pad1: u64,
    pub size: i64,
    pub blksize: i32,
    pub _pad2: i32,
    pub blocks: i64,
    pub atime_sec: i64,
    pub atime_nsec: i64,
    pub mtime_sec: i64,
    pub mtime_nsec: i64,
    pub ctime_sec: i64,
    pub ctime_nsec: i64,
    pub _unused: [i32; 2],
}

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
#[repr(C)]
pub struct LinuxStat {
    pub dev: u64,
    pub ino: u64,
    pub nlink: u64,
    pub mode: u32,
    pub uid: u32,
    pub gid: u32,
    pub _pad0: u32,
    pub rdev: u64,
    pub size: i64,
    pub blksize: i64,
    pub blocks: i64,
    pub atime_sec: i64,
    pub atime_nsec: i64,
    pub mtime_sec: i64,
    pub mtime_nsec: i64,
    pub ctime_sec: i64,
    pub ctime_nsec: i64,
    pub _unused: [i64; 3],
}

#[repr(C)]
pub struct AbiStat {
    pub kind: u32,
    pub mode: u32,
    pub uid: u32,
    pub gid: u32,
    pub size: u64,
    pub mtime_ns: i64,
    pub atime_ns: i64,
    pub ctime_ns: i64,
    pub btime_ns: i64,
    pub nlink: u64,
    pub ino: u64,
    pub dev: u64,
    pub rdev: u64,
    pub blksize: i64,
    pub blocks: i64,
    pub valid_mask: u64,
}

const _: () = assert!(core::mem::size_of::<AbiStat>() == 112);

#[repr(C)]
pub struct PalAbiTable {
    pub wasm_bytes: *const u8,
    pub wasm_len: usize,
    pub kwemu_bytes: *const u8,
    pub kwemu_len: usize,

    pub alloc_mem: extern "C" fn(usize, usize, u32) -> *mut u8,
    pub protect_mem: extern "C" fn(*mut u8, usize, u32) -> i32,
    pub free_mem: extern "C" fn(*mut u8, usize),
    pub flush_icache: extern "C" fn(*const u8, usize),

    pub host_panic: extern "C" fn(*const u8, usize) -> !,
    pub rusticated_debug: extern "C" fn(i32),
    pub process_exit: extern "C" fn(i32, *const u8) -> u32,

    pub get_time: extern "C" fn() -> u64,
    pub get_random: extern "C" fn(*mut u8, usize),
    pub get_args: extern "C" fn(*mut u8, usize) -> u64,
    pub get_env: extern "C" fn(*mut u8, usize) -> u64,
    pub get_cwd: extern "C" fn(*mut u8, usize) -> u64,
    pub set_cwd: extern "C" fn(*const u8, usize) -> u32,
    pub get_platform_info: extern "C" fn(*mut u8, usize) -> u32,

    pub timer_set: extern "C" fn(*mut Overlapped, u32),
    pub cancel: extern "C" fn(*mut Overlapped),

    pub read: extern "C" fn(*mut Overlapped, u64, *mut u8, usize),
    pub write: extern "C" fn(*mut Overlapped, u64, *const u8, usize),
    pub seek: extern "C" fn(*mut Overlapped, u64, i64, u32),
    pub handle_truncate: extern "C" fn(*mut Overlapped, u64, i64),
    pub handle_close: extern "C" fn(u64),

    pub path_open: extern "C" fn(*mut Overlapped, *const u8, usize, u32),
    pub dir_read: extern "C" fn(*mut Overlapped, u64, *mut u8, usize),
    pub path_stat: extern "C" fn(*mut Overlapped, *const u8, usize, u32, *mut u8, usize),
    pub path_link: extern "C" fn(*mut Overlapped, *const u8, usize, *const u8, usize, u32),
    pub path_symlink: extern "C" fn(*mut Overlapped, *const u8, usize, *const u8, usize, u32),
    pub path_readlink: extern "C" fn(*mut Overlapped, *const u8, usize, *mut u8, usize),
    pub path_chmod: extern "C" fn(*mut Overlapped, *const u8, usize, u32),
    pub path_set_times: extern "C" fn(*mut Overlapped, *const u8, usize, i64, u32, i64, u32, u32),
    pub path_remove: extern "C" fn(*mut Overlapped, *const u8, usize, u32),
    pub path_mkdir: extern "C" fn(*mut Overlapped, *const u8, usize, u32),
    pub path_rename: extern "C" fn(*mut Overlapped, *const u8, usize, *const u8, usize),

    pub net_open: extern "C" fn(*mut Overlapped, *const u8, usize, u32, u32),
    pub net_accept: extern "C" fn(*mut Overlapped, u64),
    pub net_lookup: extern "C" fn(*mut Overlapped, *const u8, usize, *mut u8, usize),
    pub net_cert_verify: extern "C" fn(*mut Overlapped, *const u8, usize, *const u8, usize),

    pub process_spawn: extern "C" fn(*mut Overlapped, *const u8, usize),
    pub process_pipe: extern "C" fn(*mut Overlapped),
    pub process_wait: extern "C" fn(*mut Overlapped, u64),
    pub process_signal: extern "C" fn(u64, u32),
    pub signal_wait: extern "C" fn(*mut Overlapped, u32),

    pub tty_set_mode: extern "C" fn(u64, u32),
    pub tty_get_size: extern "C" fn(u64) -> u32,
    pub tty_set_size: extern "C" fn(u64, u32, u32) -> u32,
    pub fd_isatty: extern "C" fn(u32) -> u32,
    pub system_info_wait: extern "C" fn(*mut Overlapped),
    pub watch_read: extern "C" fn(*mut Overlapped, u64, *mut u8, usize),
    pub node_bytes: *const u8,
    pub node_len: usize,
}

const _: () = assert!(core::mem::size_of::<PalAbiTable>() == 424);

#[repr(C)]
#[derive(Clone, Copy)]
struct HandleEntry {
    token: u64,
    fd: i32,
    watch_fd: i32,
    used: u8,
    kind: u8,
    _pad: [u8; 6],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct PendingOp {
    guest_ov: *mut Overlapped,
    buf: *mut u8,
    len: usize,
    deadline_ns: u64,
    fd: i32,
    arg_u32: u32,
    kind: u8,
    used: u8,
    canceled: u8,
    _pad: u8,
}

#[repr(C)]
struct PalState {
    host: UnixPlatformHost,
    uring: IoUringState,
    next_token: u64,
    pending_count: usize,
    exited: u32,
    signal_fd: i32,
    signal_mask: u64,
    has_saved_termios: u32,
    _pad: u32,
    saved_termios: Termios,
    handles: [HandleEntry; MAX_HANDLES],
    ops: [PendingOp; MAX_OPS],
}

const _: () = assert!(core::mem::size_of::<PalState>() <= PREFIX_GLOBALS_OFFSET);

#[inline(always)]
fn page_align(n: usize) -> usize {
    (n.wrapping_add(4095)) & !4095usize
}

#[inline(always)]
fn sys_errno(res: i64) -> u32 {
    if res < 0 && res >= -4095 {
        (-res) as u32
    } else {
        0
    }
}

fn map_linux_errno(errno: u32) -> u32 {
    if errno == 0 {
        0
    } else if errno == 1 {
        ERROR_PERM
    } else if errno == 2 {
        ERROR_NOENT
    } else if errno == 9 {
        ERROR_BADF
    } else if errno == 11 {
        ERROR_AGAIN
    } else if errno == 12 {
        ERROR_NOMEM
    } else if errno == 13 {
        ERROR_ACCES
    } else if errno == 17 {
        ERROR_EXIST
    } else if errno == 20 {
        ERROR_NOTDIR
    } else if errno == 21 {
        ERROR_ISDIR
    } else if errno == 22 {
        ERROR_INVALID
    } else if errno == 25 {
        ERROR_NOTTY
    } else if errno == 29 {
        ERROR_SPIPE
    } else if errno == 32 {
        ERROR_PIPE
    } else if errno == 38 {
        ERROR_UNSUPPORTED
    } else if errno == 110 {
        ERROR_TIMEDOUT
    } else if errno == 111 {
        ERROR_CONNREFUSED
    } else if errno == 125 {
        ERROR_CANCELED
    } else {
        ERROR_IO
    }
}

#[inline(always)]
fn prot_from_mem_flags(flags: u32) -> u64 {
    if flags == MEM_RESERVE_ONLY {
        PROT_NONE
    } else if flags == MEM_CODE_EXEC_RX {
        PROT_READ | PROT_EXEC
    } else {
        PROT_READ | PROT_WRITE
    }
}

#[inline(always)]
unsafe fn state_ptr() -> *mut PalState {
    unsafe { __srk_blob_origin().sub(PREFIX_GLOBALS_OFFSET) as *mut PalState }
}

#[inline(always)]
unsafe fn host_ptr() -> *const UnixPlatformHost {
    unsafe { __srk_blob_origin().sub(PREFIX_ABI_OFFSET) as *const UnixPlatformHost }
}

#[inline(always)]
unsafe fn complete_inline(ov: *mut Overlapped, err: u32, continued: u64, result_ext: u64) {
    unsafe {
        (*ov).error = err;
        (*ov).continued = continued;
        (*ov).result_ext = result_ext;
        __srk_dmb();
        (*ov).flags = FLAG_COMPLETED;
    }
}

fn monotonic_ns() -> u64 {
    let mut ts = Timespec { sec: 0, nsec: 0 };
    let res = unsafe {
        __srk_host_syscall2(NR_CLOCK_GETTIME, CLOCK_MONOTONIC, (&raw mut ts) as usize as u64)
    };
    if res < 0 {
        0
    } else {
        (ts.sec as u64)
            .wrapping_mul(1_000_000_000)
            .wrapping_add(ts.nsec as u64)
    }
}

unsafe fn copy_c_path(path: *const u8, len: usize, dst: *mut u8, cap: usize) -> bool {
    if path.is_null() || len == 0 || len >= cap {
        return false;
    }
    let mut i = 0usize;
    while i < len {
        let b = unsafe { *path.add(i) };
        if b == 0 {
            return false;
        }
        unsafe { *dst.add(i) = b; }
        i = i.wrapping_add(1);
    }
    unsafe { *dst.add(len) = 0; }
    true
}

unsafe fn cstr_len(p: *const u8) -> usize {
    if p.is_null() {
        return 0;
    }
    let mut n = 0usize;
    while unsafe { *p.add(n) } != 0 {
        n = n.wrapping_add(1);
    }
    n
}

unsafe fn pack_cstr_list(items: *const *const u8, count: usize, buf: *mut u8, cap: usize) -> u64 {
    if items.is_null() || count == 0 {
        return 0;
    }
    let mut needed = 0usize;
    let mut i = 0usize;
    while i < count {
        let p = unsafe { *items.add(i) };
        needed = needed.wrapping_add(unsafe { cstr_len(p) }.wrapping_add(1));
        i = i.wrapping_add(1);
    }
    if needed > cap || buf.is_null() {
        return ((count as u64) << 32) | (needed as u64);
    }
    let mut off = 0usize;
    i = 0;
    while i < count {
        let p = unsafe { *items.add(i) };
        let l = unsafe { cstr_len(p) };
        let mut j = 0usize;
        while j < l {
            unsafe { *buf.add(off.wrapping_add(j)) = *p.add(j); }
            j = j.wrapping_add(1);
        }
        unsafe { *buf.add(off.wrapping_add(l)) = 0; }
        off = off.wrapping_add(l).wrapping_add(1);
        i = i.wrapping_add(1);
    }
    ((count as u64) << 32) | (off as u64)
}

unsafe fn alloc_handle(s: *mut PalState, fd: i32, kind: u8) -> Option<u64> {
    let mut i = 0usize;
    while i < MAX_HANDLES {
        let h = unsafe { &mut (*s).handles[i] };
        if h.used == 0 {
            let tok = unsafe { (*s).next_token };
            unsafe { (*s).next_token = tok.wrapping_add(1); }
            h.used = 1;
            h.token = tok;
            h.fd = fd;
            h.watch_fd = -1;
            h.kind = kind;
            return Some(tok);
        }
        i = i.wrapping_add(1);
    }
    None
}

unsafe fn find_handle_idx(s: *mut PalState, token: u64) -> Option<usize> {
    if token < 3 {
        return None;
    }
    let mut i = 0usize;
    while i < MAX_HANDLES {
        let h = unsafe { &(*s).handles[i] };
        if h.used != 0 && h.token == token {
            return Some(i);
        }
        i = i.wrapping_add(1);
    }
    None
}

unsafe fn alloc_op(s: *mut PalState) -> Option<usize> {
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used } == 0 {
            unsafe {
                (*s).ops[i].used = 1;
                (*s).ops[i].kind = OP_NONE;
                (*s).ops[i].canceled = 0;
                (*s).ops[i].guest_ov = ptr::null_mut();
                (*s).ops[i].buf = ptr::null_mut();
                (*s).ops[i].len = 0;
                (*s).ops[i].deadline_ns = 0;
                (*s).ops[i].fd = -1;
                (*s).ops[i].arg_u32 = 0;
                (*s).pending_count = (*s).pending_count.wrapping_add(1);
            }
            return Some(i);
        }
        i = i.wrapping_add(1);
    }
    None
}

unsafe fn free_op(s: *mut PalState, idx: usize) {
    if unsafe { (*s).ops[idx].used } != 0 {
        unsafe {
            (*s).ops[idx].used = 0;
            (*s).ops[idx].kind = OP_NONE;
            (*s).ops[idx].guest_ov = ptr::null_mut();
            if (*s).pending_count > 0 {
                (*s).pending_count = (*s).pending_count.wrapping_sub(1);
            }
        }
    }
}

extern "C" fn abi_alloc_mem(size: usize, _align: usize, flags: u32) -> *mut u8 {
    let aligned = if size < 4096 { 4096 } else { page_align(size) };
    let prot = prot_from_mem_flags(flags);
    let map_flags = if flags == MEM_RESERVE_ONLY {
        MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE
    } else {
        MAP_PRIVATE | MAP_ANONYMOUS
    };
    let res = unsafe {
        __srk_host_syscall6(
            NR_MMAP,
            0,
            aligned as u64,
            prot,
            map_flags,
            u64::MAX,
            0,
        )
    };
    if sys_errno(res) != 0 {
        ptr::null_mut()
    } else {
        res as usize as *mut u8
    }
}

extern "C" fn abi_protect_mem(base: *mut u8, size: usize, flags: u32) -> i32 {
    let aligned = if size < 4096 { 4096 } else { page_align(size) };
    let prot = prot_from_mem_flags(flags);
    let res = unsafe { __srk_host_syscall3(NR_MPROTECT, base as usize as u64, aligned as u64, prot) };
    if sys_errno(res) != 0 { -1 } else { 0 }
}

extern "C" fn abi_free_mem(base: *mut u8, size: usize) {
    if base.is_null() {
        return;
    }
    let aligned = if size < 4096 { 4096 } else { page_align(size) };
    unsafe {
        let _ = __srk_host_syscall2(NR_MUNMAP, base as usize as u64, aligned as u64);
    }
}

extern "C" fn abi_flush_icache(base: *const u8, len: usize) {
    let mut off: usize = 0;
    while off < len {
        unsafe {
            __srk_icache_invalidate(base.add(off));
        }
        off = off.wrapping_add(64);
    }
    unsafe {
        __srk_isb();
    }
}

unsafe fn restore_termios(s: *mut PalState) {
    if unsafe { (*s).has_saved_termios } != 0 {
        let saved = unsafe { (*s).saved_termios };
        unsafe {
            let _ = __srk_host_syscall3(NR_IOCTL, 0, TCSETS, (&raw const saved) as usize as u64);
            (*s).has_saved_termios = 0;
        }
    }
}

extern "C" fn abi_host_panic(msg: *const u8, len: usize) -> ! {
    let s = unsafe { state_ptr() };
    unsafe { restore_termios(s); }
    unsafe {
        if !msg.is_null() && len > 0 {
            let _ = __srk_host_syscall3(NR_WRITE, 2, msg as usize as u64, len as u64);
        }
        let _ = __srk_host_syscall1(NR_EXIT_GROUP, 99);
    }
    loop {}
}

extern "C" fn abi_rusticated_debug(_val: i32) {}

extern "C" fn abi_process_exit(code: i32, _reload: *const u8) -> u32 {
    let s = unsafe { state_ptr() };
    unsafe {
        restore_termios(s);
        (*s).exited = 1;
        let _ = __srk_host_syscall1(NR_EXIT_GROUP, (code as u32 & 0xff) as u64);
    }
    0
}

extern "C" fn abi_get_time() -> u64 {
    let mut ts = Timespec { sec: 0, nsec: 0 };
    let res = unsafe {
        __srk_host_syscall2(NR_CLOCK_GETTIME, CLOCK_REALTIME, (&raw mut ts) as usize as u64)
    };
    if res < 0 {
        0
    } else {
        (ts.sec as u64)
            .wrapping_mul(1_000_000_000)
            .wrapping_add(ts.nsec as u64)
    }
}

extern "C" fn abi_get_random(buf: *mut u8, len: usize) {
    if buf.is_null() || len == 0 {
        return;
    }
    let mut off = 0usize;
    while off < len {
        let res = unsafe {
            __srk_host_syscall3(
                NR_GETRANDOM,
                buf.add(off) as usize as u64,
                (len - off) as u64,
                0,
            )
        };
        if res <= 0 {
            break;
        }
        off = off.wrapping_add(res as usize);
    }
}

extern "C" fn abi_get_args(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    unsafe { pack_cstr_list((*s).host.argv, (*s).host.argc, buf, cap) }
}

extern "C" fn abi_get_env(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    unsafe { pack_cstr_list((*s).host.envp, (*s).host.envc, buf, cap) }
}

extern "C" fn abi_get_cwd(buf: *mut u8, cap: usize) -> u64 {
    let mut tmp = [0u8; 4096];
    let res = unsafe { __srk_host_syscall2(NR_GETCWD, tmp.as_mut_ptr() as usize as u64, 4096) };
    if res <= 0 {
        return 0;
    }
    let n = unsafe { cstr_len(tmp.as_ptr()) };
    if n > cap || buf.is_null() {
        return n as u64;
    }
    let mut i = 0usize;
    while i < n {
        unsafe { *buf.add(i) = tmp[i]; }
        i = i.wrapping_add(1);
    }
    n as u64
}

extern "C" fn abi_set_cwd(path: *const u8, len: usize) -> u32 {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        return ERROR_INVALID;
    }
    let res = unsafe { __srk_host_syscall1(NR_CHDIR, cbuf.as_ptr() as usize as u64) };
    let e = sys_errno(res);
    if e != 0 { map_linux_errno(e) } else { 0 }
}

unsafe fn copy_str_field(dst: *mut u8, src: &[u8]) {
    let mut i = 0usize;
    while i < src.len() {
        unsafe { *dst.add(i) = src[i]; }
        i = i.wrapping_add(1);
    }
}

unsafe fn find_env_val(s: *mut PalState, key: &[u8]) -> Option<(*const u8, usize)> {
    let envp = unsafe { (*s).host.envp };
    let envc = unsafe { (*s).host.envc };
    if envp.is_null() {
        return None;
    }
    let mut i = 0usize;
    while i < envc {
        let p = unsafe { *envp.add(i) };
        if !p.is_null() {
            let l = unsafe { cstr_len(p) };
            if l > key.len() && unsafe { *p.add(key.len()) } == b'=' {
                let mut eq = true;
                let mut k = 0usize;
                while k < key.len() {
                    if unsafe { *p.add(k) } != key[k] {
                        eq = false;
                        break;
                    }
                    k += 1;
                }
                if eq {
                    return Some((unsafe { p.add(key.len() + 1) }, l - key.len() - 1));
                }
            }
        }
        i += 1;
    }
    None
}

unsafe fn copy_ptr_field(dst: *mut u8, src: *const u8, len: usize, cap: usize) {
    let n = if len < cap - 1 { len } else { cap - 1 };
    let mut i = 0usize;
    while i < n {
        unsafe { *dst.add(i) = *src.add(i); }
        i += 1;
    }
    unsafe { *dst.add(n) = 0; }
}

extern "C" fn abi_get_platform_info(out: *mut u8, cap: usize) -> u32 {
    if out.is_null() || cap < 1328 {
        return ERROR_INVALID;
    }
    let mut i = 0usize;
    while i < 1328 {
        unsafe { *out.add(i) = 0; }
        i = i.wrapping_add(1);
    }
    let s = unsafe { state_ptr() };
    unsafe {
        // Matching `AbiPlatformInfo` layout in `mohabbat/pal/abi/guest.zig`.
        *out.add(4) = b'/';
        *out.add(5) = b':';
        *(out.add(6) as *mut u16) = OS_KIND_LINUX;
        *(out.add(8) as *mut u16) = 6;
        *(out.add(10) as *mut u16) = 6;
        *(out.add(16) as *mut u16) = CPU_TYPE_CUR;
        *out.add(18) = 64;
        copy_str_field(out.add(20), b"linux");
        copy_str_field(out.add(84), b"mohabbat-rust-srk");
        copy_str_field(out.add(220), b"rusticated");
        copy_str_field(out.add(484), BUILD_PLATFORM);
        if let Some((hp, hl)) = find_env_val(s, b"HOME") {
            copy_ptr_field(out.add(548), hp, hl, 64);
        }
        if let Some((tp, tl)) = find_env_val(s, b"TMPDIR") {
            copy_ptr_field(out.add(612), tp, tl, 64);
        } else {
            copy_str_field(out.add(612), b"/tmp");
        }
        *(out.add(1004) as *mut u32) = 1;
    }
    0
}

extern "C" fn abi_timer_set(ov: *mut Overlapped, ms: u32) {
    if ms == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let idx = match unsafe { alloc_op(s) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    let deadline = monotonic_ns().wrapping_add((ms as u64).wrapping_mul(1_000_000));
    unsafe {
        (*s).ops[idx].kind = OP_TIMER;
        (*s).ops[idx].guest_ov = ov;
        (*s).ops[idx].deadline_ns = deadline;
    }
}

unsafe fn uring_map_ring(fd: i32, size: usize, offset: u64) -> *mut u8 {
    let mut res = unsafe {
        __srk_host_syscall6(NR_MMAP, 0, size as u64, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd as u64, offset)
    };
    if sys_errno(res) != 0 {
        res = unsafe {
            __srk_host_syscall6(NR_MMAP, 0, size as u64, PROT_READ | PROT_WRITE, MAP_SHARED, fd as u64, offset)
        };
        if sys_errno(res) != 0 {
            return ptr::null_mut();
        }
    }
    res as usize as *mut u8
}

#[inline(always)]
fn empty_sqe() -> IoUringSqe {
    IoUringSqe {
        opcode: 0, flags: 0, ioprio: 0, fd: 0, off: 0, addr: 0, len: 0,
        op_flags: 0, user_data: 0, buf_index: 0, personality: 0,
        splice_fd_in: 0, addr3: 0, _pad2: 0,
    }
}

unsafe fn uring_push_sqe(u: *mut IoUringState, sqe: IoUringSqe) -> bool {
    if unsafe { (*u).usable } == 0 {
        return false;
    }
    let head = unsafe { ptr::read_volatile((*u).sq_head) };
    let tail = unsafe { ptr::read_volatile((*u).sq_tail) };
    let used = tail.wrapping_sub(head);
    if used >= unsafe { (*u).sq_entries } {
        return false;
    }
    let idx = tail & unsafe { (*u).sq_mask };
    unsafe {
        *(*u).sqes.add(idx as usize) = sqe;
        *(*u).sq_array.add(idx as usize) = idx;
        __srk_dmb();
        ptr::write_volatile((*u).sq_tail, tail.wrapping_add(1));
        (*u).sq_pending = (*u).sq_pending.wrapping_add(1);
    }
    true
}

unsafe fn uring_enter(u: *mut IoUringState, to_submit: u32, min_complete: u32, flags: u32, arg: u64, arg_sz: u64) -> i64 {
    unsafe {
        __srk_host_syscall6(
            NR_IO_URING_ENTER,
            (*u).ring_fd as u64,
            to_submit as u64,
            min_complete as u64,
            flags as u64,
            arg,
            arg_sz,
        )
    }
}

unsafe fn uring_init(u: *mut IoUringState, entries: u32) {
    unsafe {
        (*u).ring_fd = -1;
        (*u).usable = 0;
        (*u).sq_pending = 0;
        (*u).poll_gen = 1;
    }
    let mut params = IoUringParams {
        sq_entries: 0, cq_entries: 0, flags: 0, sq_thread_cpu: 0, sq_thread_idle: 0,
        features: 0, wq_fd: 0, resv: [0; 3],
        sq_off: IoUringSqRingOffsets { head: 0, tail: 0, ring_mask: 0, ring_entries: 0, flags: 0, dropped: 0, array: 0, resv1: 0, user_addr: 0 },
        cq_off: IoUringCqRingOffsets { head: 0, tail: 0, ring_mask: 0, ring_entries: 0, overflow: 0, cqes: 0, flags: 0, resv1: 0, user_addr: 0 },
    };
    let fd_res = unsafe { __srk_host_syscall2(NR_IO_URING_SETUP, entries as u64, (&raw mut params) as usize as u64) };
    if sys_errno(fd_res) != 0 || params.sq_entries == 0 || params.cq_entries == 0 {
        return;
    }
    let fd = fd_res as i32;
    let single_mmap = (params.features & IORING_FEAT_SINGLE_MMAP) != 0;
    let mut sq_sz = (params.sq_off.array as usize).wrapping_add((params.sq_entries as usize).wrapping_mul(4));
    let mut cq_sz = (params.cq_off.cqes as usize).wrapping_add((params.cq_entries as usize).wrapping_mul(16));
    if single_mmap {
        let m = if sq_sz > cq_sz { sq_sz } else { cq_sz };
        sq_sz = m;
        cq_sz = m;
    }
    let sqes_sz = (params.sq_entries as usize).wrapping_mul(64);
    let sq_ptr = unsafe { uring_map_ring(fd, sq_sz, IORING_OFF_SQ_RING) };
    if sq_ptr.is_null() {
        unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); }
        return;
    }
    let cq_ptr = if single_mmap { sq_ptr } else { unsafe { uring_map_ring(fd, cq_sz, IORING_OFF_CQ_RING) } };
    if cq_ptr.is_null() {
        unsafe {
            let _ = __srk_host_syscall2(NR_MUNMAP, sq_ptr as usize as u64, sq_sz as u64);
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
        }
        return;
    }
    let sqes_ptr = unsafe { uring_map_ring(fd, sqes_sz, IORING_OFF_SQES) };
    if sqes_ptr.is_null() {
        unsafe {
            if !single_mmap { let _ = __srk_host_syscall2(NR_MUNMAP, cq_ptr as usize as u64, cq_sz as u64); }
            let _ = __srk_host_syscall2(NR_MUNMAP, sq_ptr as usize as u64, sq_sz as u64);
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
        }
        return;
    }
    unsafe {
        (*u).ring_fd = fd;
        (*u).features = params.features;
        (*u).single_mmap = if single_mmap { 1 } else { 0 };
        (*u).sq_head = sq_ptr.add(params.sq_off.head as usize) as *mut u32;
        (*u).sq_tail = sq_ptr.add(params.sq_off.tail as usize) as *mut u32;
        (*u).sq_mask = *(sq_ptr.add(params.sq_off.ring_mask as usize) as *const u32);
        (*u).sq_entries = params.sq_entries;
        (*u).sq_array = sq_ptr.add(params.sq_off.array as usize) as *mut u32;
        (*u).sqes = sqes_ptr as *mut IoUringSqe;
        (*u).cq_head = cq_ptr.add(params.cq_off.head as usize) as *mut u32;
        (*u).cq_tail = cq_ptr.add(params.cq_off.tail as usize) as *mut u32;
        (*u).cq_mask = *(cq_ptr.add(params.cq_off.ring_mask as usize) as *const u32);
        (*u).cq_entries = params.cq_entries;
        (*u).cqes = cq_ptr.add(params.cq_off.cqes as usize) as *const IoUringCqe;
        (*u).usable = 1;
    }
    // Probe with NOP to confirm io_uring_enter is permitted.
    let mut nop = empty_sqe();
    nop.opcode = IORING_OP_NOP;
    nop.user_data = 0x5255_5354_494f_0001;
    if !unsafe { uring_push_sqe(u, nop) } {
        unsafe { (*u).usable = 0; }
        return;
    }
    let to_sub = unsafe { (*u).sq_pending };
    unsafe { (*u).sq_pending = 0; }
    let eres = unsafe { uring_enter(u, to_sub, 1, IORING_ENTER_GETEVENTS, 0, 0) };
    if sys_errno(eres) != 0 {
        unsafe { (*u).usable = 0; }
        return;
    }
    let head = unsafe { ptr::read_volatile((*u).cq_head) };
    let tail = unsafe { ptr::read_volatile((*u).cq_tail) };
    unsafe {
        __srk_dmb();
        ptr::write_volatile((*u).cq_head, tail);
    }
    if head == tail {
        unsafe { (*u).usable = 0; }
    }
}

extern "C" fn abi_cancel(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].guest_ov == ov } {
            let kind = unsafe { (*s).ops[i].kind };
            let fd = unsafe { (*s).ops[i].fd };
            if kind == OP_URING_IO {
                unsafe {
                    (*s).ops[i].canceled = 1;
                    (*s).ops[i].guest_ov = ptr::null_mut();
                    if (*s).pending_count > 0 {
                        (*s).pending_count = (*s).pending_count.wrapping_sub(1);
                    }
                    complete_inline(ov, ERROR_CANCELED, 0, 0);
                }
                return;
            }
            if (kind == OP_DNS_LOOKUP || kind == OP_NET_CONNECT) && fd >= 0 {
                unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); }
            }
            unsafe {
                free_op(s, i);
                complete_inline(ov, ERROR_CANCELED, 0, 0);
            }
            return;
        }
        i = i.wrapping_add(1);
    }
    // Op already completed or unknown: do NOT overwrite `ov`.
}

extern "C" fn abi_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    if len == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let mut is_file = false;
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        is_file = unsafe { (*s).handles[idx].kind } == HANDLE_FILE;
        unsafe { (*s).handles[idx].fd }
    } else {
        unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
        return;
    };
    let is_pos = (unsafe { (*ov).flags } & READ_FLAG_POSITIONAL) != 0;
    if is_file && unsafe { (*s).uring.usable } != 0 {
        let pos_off: i64 = if is_pos { unsafe { *((ov as *const u8).add(24) as *const i64) } } else { -1 };
        if is_pos && pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        if let Some(op_idx) = unsafe { alloc_op(s) } {
            let mut sqe = empty_sqe();
            sqe.opcode = IORING_OP_READ;
            sqe.fd = fd;
            sqe.addr = buf as usize as u64;
            sqe.len = if len > 0x7fff_ffff { 0x7fff_ffff } else { len as u32 };
            sqe.off = pos_off as u64; // u64::MAX (-1) uses current file offset in io_uring
            sqe.user_data = URING_TAG_IO | (op_idx as u64);
            if unsafe { uring_push_sqe(&raw mut (*s).uring, sqe) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_URING_IO;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                }
                return;
            }
            unsafe { free_op(s, op_idx); }
        }
    }
    if !is_pos && handle == 0 {
        // Stdin (fd 0) is blocking by default on Linux; always poll via ppoll so timers can fire.
        if let Some(op_idx) = unsafe { alloc_op(s) } {
            unsafe {
                (*s).ops[op_idx].kind = OP_READ_FD;
                (*s).ops[op_idx].guest_ov = ov;
                (*s).ops[op_idx].fd = fd;
                (*s).ops[op_idx].buf = buf;
                (*s).ops[op_idx].len = len;
            }
            return;
        }
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        return;
    }
    let res = if is_pos {
        let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
        if pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        unsafe { __srk_host_syscall4(NR_PREAD64, fd as u64, buf as usize as u64, len as u64, pos_off as u64) }
    } else {
        unsafe { __srk_host_syscall3(NR_READ, fd as u64, buf as usize as u64, len as u64) }
    };
    let e = sys_errno(res);
    if e != 0 {
        if e == 11 && !is_pos {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_READ_FD;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].buf = buf;
                    (*s).ops[op_idx].len = len;
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, res as u64); }
    }
}

extern "C" fn abi_write(ov: *mut Overlapped, handle: u64, buf: *const u8, len: usize) {
    if len == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let mut is_sock = false;
    let mut is_file = false;
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        let hk = unsafe { (*s).handles[idx].kind };
        is_sock = hk == HANDLE_SOCKET;
        is_file = hk == HANDLE_FILE;
        unsafe { (*s).handles[idx].fd }
    } else {
        unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
        return;
    };
    let is_pos = (unsafe { (*ov).flags } & WRITE_FLAG_POSITIONAL) != 0;
    if is_file && unsafe { (*s).uring.usable } != 0 {
        let pos_off: i64 = if is_pos { unsafe { *((ov as *const u8).add(24) as *const i64) } } else { -1 };
        if is_pos && pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        if let Some(op_idx) = unsafe { alloc_op(s) } {
            let mut sqe = empty_sqe();
            sqe.opcode = IORING_OP_WRITE;
            sqe.fd = fd;
            sqe.addr = buf as usize as u64;
            sqe.len = if len > 0x7fff_ffff { 0x7fff_ffff } else { len as u32 };
            sqe.off = pos_off as u64;
            sqe.user_data = URING_TAG_IO | (op_idx as u64);
            if unsafe { uring_push_sqe(&raw mut (*s).uring, sqe) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_URING_IO;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                }
                return;
            }
            unsafe { free_op(s, op_idx); }
        }
    }
    let res = if is_pos {
        let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
        if pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        unsafe { __srk_host_syscall4(NR_PWRITE64, fd as u64, buf as usize as u64, len as u64, pos_off as u64) }
    } else if is_sock {
        unsafe { __srk_host_syscall6(NR_SENDTO, fd as u64, buf as usize as u64, len as u64, MSG_NOSIGNAL, 0, 0) }
    } else {
        unsafe { __srk_host_syscall3(NR_WRITE, fd as u64, buf as usize as u64, len as u64) }
    };
    let e = sys_errno(res);
    if e != 0 {
        if e == 11 && !is_pos {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_WRITE_FD;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].buf = buf as *mut u8;
                    (*s).ops[op_idx].len = len;
                    (*s).ops[op_idx].arg_u32 = if is_sock { 1 } else { 0 };
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, res as u64); }
    }
}

extern "C" fn abi_seek(ov: *mut Overlapped, handle: u64, off: i64, whence: u32) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    if whence > 2 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let fd = unsafe { (*s).handles[idx].fd };
    let res = unsafe { __srk_host_syscall3(NR_LSEEK, fd as u64, off as u64, whence as u64) };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, res as u64); }
    }
}

extern "C" fn abi_handle_truncate(ov: *mut Overlapped, handle: u64, sz: i64) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let fd = unsafe { (*s).handles[idx].fd };
    let res = unsafe { __srk_host_syscall2(NR_FTRUNCATE, fd as u64, sz as u64) };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, 0); }
    }
}

extern "C" fn abi_handle_close(handle: u64) {
    let s = unsafe { state_ptr() };
    if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        let fd = unsafe { (*s).handles[idx].fd };
        let wfd = unsafe { (*s).handles[idx].watch_fd };
        let kind = unsafe { (*s).handles[idx].kind };
        if wfd >= 0 {
            unsafe { let _ = __srk_host_syscall1(NR_CLOSE, wfd as u64); }
        }
        if fd >= 0 && kind != HANDLE_PROC {
            unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); }
        }
        unsafe {
            (*s).handles[idx].used = 0;
            (*s).handles[idx].token = 0;
            (*s).handles[idx].fd = -1;
            (*s).handles[idx].watch_fd = -1;
            (*s).handles[idx].kind = 0;
        }
    }
}

extern "C" fn abi_path_open(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let acc = flags & 3;
    let mut oflags: u32 = if acc == 0 {
        O_RDONLY
    } else if acc == 1 {
        O_WRONLY
    } else {
        O_RDWR
    };
    if (flags & OPEN_FLAG_CREATE) != 0 { oflags |= O_CREAT; }
    if (flags & OPEN_FLAG_EXCL) != 0 { oflags |= O_EXCL; }
    if (flags & OPEN_FLAG_TRUNC) != 0 { oflags |= O_TRUNC; }
    if (flags & OPEN_FLAG_APPEND) != 0 { oflags |= O_APPEND; }
    if (flags & OPEN_FLAG_DIRECTORY) != 0 { oflags |= O_DIRECTORY; }

    let res = unsafe {
        __srk_host_syscall4(
            NR_OPENAT,
            AT_FDCWD as u64,
            cbuf.as_ptr() as usize as u64,
            oflags as u64,
            0o666,
        )
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
        return;
    }
    let fd = res as i32;
    let s = unsafe { state_ptr() };
    let kind = if (flags & OPEN_FLAG_DIRECTORY) != 0 { HANDLE_DIR } else { HANDLE_FILE };
    match unsafe { alloc_handle(s, fd, kind) } {
        Some(tok) => unsafe { complete_inline(ov, 0, 0, tok); },
        None => {
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                complete_inline(ov, ERROR_NOMEM, 0, 0);
            }
        }
    }
}

extern "C" fn abi_dir_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let fd = unsafe { (*s).handles[idx].fd };
    let mut raw = [0u8; 4096];
    let res = unsafe {
        __srk_host_syscall3(NR_GETDENTS64, fd as u64, raw.as_mut_ptr() as usize as u64, 4096)
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
        return;
    }
    let total = res as usize;
    if total == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let mut pos = 0usize;
    let mut out_pos = 0usize;
    while pos.wrapping_add(19) <= total {
        let lo = raw[pos + 16] as usize;
        let hi = raw[pos + 17] as usize;
        let reclen = lo | (hi << 8);
        if reclen < 19 || pos.wrapping_add(reclen) > total {
            break;
        }
        let d_type = raw[pos + 18];
        let name_ptr = unsafe { raw.as_ptr().add(pos + 19) };
        let nlen = unsafe { cstr_len(name_ptr) };
        let is_dot = nlen == 1 && unsafe { *name_ptr } == b'.';
        let is_dotdot = nlen == 2 && unsafe { *name_ptr } == b'.' && unsafe { *name_ptr.add(1) } == b'.';
        if !is_dot && !is_dotdot {
            let rec_len = nlen.wrapping_add(2);
            if out_pos.wrapping_add(rec_len) > len {
                break;
            }
            let kind: u8 = if d_type == 4 {
                STAT_KIND_DIR as u8
            } else if d_type == 10 {
                STAT_KIND_SYMLINK as u8
            } else if d_type == 8 {
                STAT_KIND_FILE as u8
            } else {
                STAT_KIND_UNKNOWN as u8
            };
            unsafe { *buf.add(out_pos) = kind; }
            let mut j = 0usize;
            while j < nlen {
                unsafe { *buf.add(out_pos + 1 + j) = *name_ptr.add(j); }
                j = j.wrapping_add(1);
            }
            unsafe { *buf.add(out_pos + 1 + nlen) = 0; }
            out_pos = out_pos.wrapping_add(rec_len);
        }
        pos = pos.wrapping_add(reclen);
    }
    unsafe { complete_inline(ov, 0, 0, out_pos as u64); }
}

extern "C" fn abi_path_stat(
    ov: *mut Overlapped,
    path: *const u8,
    len: usize,
    flags: u32,
    out: *mut u8,
    cap: usize,
) {
    if out.is_null() || cap < core::mem::size_of::<AbiStat>() {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut lst_raw = core::mem::MaybeUninit::<LinuxStat>::uninit();
    let at_flags = if (flags & PATH_STAT_FLAG_NOFOLLOW) != 0 { AT_SYMLINK_NOFOLLOW } else { 0 };
    let res = unsafe {
        __srk_host_syscall4(
            NR_NEWFSTATAT,
            AT_FDCWD as u64,
            cbuf.as_ptr() as usize as u64,
            lst_raw.as_mut_ptr() as usize as u64,
            at_flags,
        )
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
        return;
    }
    let lst = unsafe { &*lst_raw.as_ptr() };
    let ftype = lst.mode & 0o170000;
    let kind = if ftype == 0o100000 {
        STAT_KIND_FILE
    } else if ftype == 0o040000 {
        STAT_KIND_DIR
    } else if ftype == 0o120000 {
        STAT_KIND_SYMLINK
    } else if ftype == 0o020000 {
        STAT_KIND_CHAR
    } else if ftype == 0o010000 {
        STAT_KIND_FIFO
    } else if ftype == 0o140000 {
        STAT_KIND_SOCKET
    } else {
        STAT_KIND_UNKNOWN
    };
    let st_out = out as *mut AbiStat;
    unsafe {
        (*st_out).kind = kind;
        (*st_out).mode = lst.mode & 0o7777;
        (*st_out).uid = lst.uid;
        (*st_out).gid = lst.gid;
        (*st_out).size = if lst.size > 0 { lst.size as u64 } else { 0 };
        (*st_out).mtime_ns = lst.mtime_sec.wrapping_mul(1_000_000_000).wrapping_add(lst.mtime_nsec);
        (*st_out).atime_ns = lst.atime_sec.wrapping_mul(1_000_000_000).wrapping_add(lst.atime_nsec);
        (*st_out).ctime_ns = lst.ctime_sec.wrapping_mul(1_000_000_000).wrapping_add(lst.ctime_nsec);
        (*st_out).btime_ns = 0;
        (*st_out).nlink = lst.nlink as u64;
        (*st_out).ino = lst.ino;
        (*st_out).dev = lst.dev;
        (*st_out).rdev = lst.rdev;
        (*st_out).blksize = lst.blksize as i64;
        (*st_out).blocks = lst.blocks;
        (*st_out).valid_mask = 0x1f;
        complete_inline(ov, 0, 0, 0);
    }
}

extern "C" fn abi_path_link(
    ov: *mut Overlapped,
    src: *const u8,
    s_len: usize,
    dst: *const u8,
    d_len: usize,
    _flags: u32,
) {
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(src, s_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(dst, d_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall6(
            NR_LINKAT,
            AT_FDCWD as u64,
            b1.as_ptr() as usize as u64,
            AT_FDCWD as u64,
            b2.as_ptr() as usize as u64,
            0,
            0,
        )
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_symlink(
    ov: *mut Overlapped,
    target: *const u8,
    t_len: usize,
    link: *const u8,
    l_len: usize,
    _flags: u32,
) {
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(target, t_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(link, l_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall3(
            NR_SYMLINKAT,
            b1.as_ptr() as usize as u64,
            AT_FDCWD as u64,
            b2.as_ptr() as usize as u64,
        )
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_readlink(
    ov: *mut Overlapped,
    path: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall4(
            NR_READLINKAT,
            AT_FDCWD as u64,
            cbuf.as_ptr() as usize as u64,
            out as usize as u64,
            cap as u64,
        )
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, res as u64); }
    }
}

extern "C" fn abi_path_chmod(ov: *mut Overlapped, path: *const u8, len: usize, mode: u32) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall4(NR_FCHMODAT, AT_FDCWD as u64, cbuf.as_ptr() as usize as u64, mode as u64, 0)
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_set_times(
    ov: *mut Overlapped,
    path: *const u8,
    len: usize,
    at_sec: i64,
    at_nsec: u32,
    mt_sec: i64,
    mt_nsec: u32,
    flags: u32,
) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let times = [
        Timespec { sec: at_sec, nsec: at_nsec as i64 },
        Timespec { sec: mt_sec, nsec: mt_nsec as i64 },
    ];
    let at_flags = if (flags & PATH_SET_TIMES_FLAG_NOFOLLOW) != 0 { AT_SYMLINK_NOFOLLOW } else { 0 };
    let res = unsafe {
        __srk_host_syscall4(
            NR_UTIMENSAT,
            AT_FDCWD as u64,
            cbuf.as_ptr() as usize as u64,
            times.as_ptr() as usize as u64,
            at_flags,
        )
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_remove(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let at_flags = if (flags & (PATH_REMOVE_FLAG_DIR | 0x200)) != 0 { AT_REMOVEDIR } else { 0 };
    let res = unsafe {
        __srk_host_syscall3(NR_UNLINKAT, AT_FDCWD as u64, cbuf.as_ptr() as usize as u64, at_flags)
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_mkdir(ov: *mut Overlapped, path: *const u8, len: usize, mode: u32) {
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall3(NR_MKDIRAT, AT_FDCWD as u64, cbuf.as_ptr() as usize as u64, mode as u64)
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn abi_path_rename(
    ov: *mut Overlapped,
    old_p: *const u8,
    old_len: usize,
    new_p: *const u8,
    new_len: usize,
) {
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(old_p, old_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(new_p, new_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let res = unsafe {
        __srk_host_syscall4(
            NR_RENAMEAT,
            AT_FDCWD as u64,
            b1.as_ptr() as usize as u64,
            AT_FDCWD as u64,
            b2.as_ptr() as usize as u64,
        )
    };
    let e = sys_errno(res);
    let err = if e != 0 { map_linux_errno(e) } else { 0 };
    unsafe { complete_inline(ov, err, 0, 0); }
}

fn set_nonblock(fd: i32) {
    let fl = unsafe { __srk_host_syscall3(NR_FCNTL, fd as u64, 3, 0) };
    if sys_errno(fl) == 0 {
        unsafe {
            let _ = __srk_host_syscall3(NR_FCNTL, fd as u64, 4, (fl as u64) | (O_NONBLOCK as u64));
        }
    }
}

unsafe fn parse_ipv4(ptr: *const u8, len: usize, out: &mut [u8; 4]) -> bool {
    if ptr.is_null() || len == 0 || len > 15 {
        return false;
    }
    let mut part: usize = 0;
    let mut val: u32 = 0;
    let mut digits: u32 = 0;
    let mut i = 0usize;
    while i < len {
        let b = unsafe { *ptr.add(i) };
        if b == b'.' {
            if digits == 0 || part >= 3 || val > 255 {
                return false;
            }
            out[part] = val as u8;
            part = part.wrapping_add(1);
            val = 0;
            digits = 0;
        } else if b >= b'0' && b <= b'9' {
            val = val.wrapping_mul(10).wrapping_add((b - b'0') as u32);
            if val > 255 {
                return false;
            }
            digits = digits.wrapping_add(1);
        } else {
            return false;
        }
        i = i.wrapping_add(1);
    }
    if digits == 0 || part != 3 || val > 255 {
        return false;
    }
    out[3] = val as u8;
    true
}

extern "C" fn abi_net_open(ov: *mut Overlapped, addr_ptr: *const u8, addr_len: usize, port: u32, flags: u32) {
    let s = unsafe { state_ptr() };
    let is_udp = (flags & (1 << 2)) != 0;
    let mut ip4 = [0u8; 4];
    if addr_len > 0 && !unsafe { parse_ipv4(addr_ptr, addr_len, &mut ip4) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut sa = SockAddrIn {
        family: AF_INET as u16,
        port_be: ((port as u16) & 0xff).wrapping_shl(8) | (((port as u16) >> 8) & 0xff),
        addr: ip4,
        zero: [0u8; 8],
    };
    let sock_type = if is_udp { SOCK_DGRAM } else { SOCK_STREAM } | (O_CLOEXEC as u64);
    let proto = if is_udp { IPPROTO_UDP } else { IPPROTO_TCP };
    let sock_res = unsafe { __srk_host_syscall3(NR_SOCKET, AF_INET, sock_type, proto) };
    let se = sys_errno(sock_res);
    if se != 0 {
        unsafe { complete_inline(ov, map_linux_errno(se), 0, 0); }
        return;
    }
    let fd = sock_res as i32;
    let listen_mode = (flags & 1) != 0;
    if listen_mode {
        let one: i32 = 1;
        unsafe {
            let _ = __srk_host_syscall6(
                NR_SETSOCKOPT,
                fd as u64,
                SOL_SOCKET,
                SO_REUSEADDR,
                (&raw const one) as usize as u64,
                4,
                0,
            );
        }
        let bres = unsafe {
            __srk_host_syscall3(NR_BIND, fd as u64, (&raw const sa) as usize as u64, 16)
        };
        let be = sys_errno(bres);
        if be != 0 {
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                complete_inline(ov, map_linux_errno(be), 0, 0);
            }
            return;
        }
        if !is_udp {
            let lres = unsafe { __srk_host_syscall2(NR_LISTEN, fd as u64, 128) };
            let le = sys_errno(lres);
            if le != 0 {
                unsafe {
                    let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                    complete_inline(ov, map_linux_errno(le), 0, 0);
                }
                return;
            }
        }
        let mut eff_port: u64 = port as u64;
        let mut slen: u32 = 16;
        let gres = unsafe {
            __srk_host_syscall3(
                NR_GETSOCKNAME,
                fd as u64,
                (&raw mut sa) as usize as u64,
                (&raw mut slen) as usize as u64,
            )
        };
        if sys_errno(gres) == 0 {
            eff_port = ((((sa.port_be & 0xff) << 8) | ((sa.port_be >> 8) & 0xff)) as u16) as u64;
        }
        set_nonblock(fd);
        match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
            Some(tok) => unsafe { complete_inline(ov, 0, eff_port, tok); },
            None => unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                complete_inline(ov, ERROR_NOMEM, 0, 0);
            },
        }
        return;
    }

    set_nonblock(fd);
    let cres = unsafe {
        __srk_host_syscall3(NR_CONNECT, fd as u64, (&raw const sa) as usize as u64, 16)
    };
    let ce = sys_errno(cres);
    if ce != 0 {
        if ce == 115 {
            // EINPROGRESS
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_NET_CONNECT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].arg_u32 = port;
                }
                return;
            }
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                complete_inline(ov, ERROR_NOMEM, 0, 0);
            }
            return;
        }
        unsafe {
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
            complete_inline(ov, map_linux_errno(ce), 0, 0);
        }
        return;
    }
    match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
        Some(tok) => unsafe { complete_inline(ov, 0, port as u64, tok); },
        None => unsafe {
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
            complete_inline(ov, ERROR_NOMEM, 0, 0);
        },
    }
}

extern "C" fn abi_net_accept(ov: *mut Overlapped, listener: u64) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, listener) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let lfd = unsafe { (*s).handles[idx].fd };
    let ares = unsafe {
        __srk_host_syscall4(NR_ACCEPT4, lfd as u64, 0, 0, (O_NONBLOCK | O_CLOEXEC) as u64)
    };
    let ae = sys_errno(ares);
    if ae != 0 {
        if ae == 11 {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_ACCEPT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = lfd;
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_linux_errno(ae), 0, 0); }
        return;
    }
    let cfd = ares as i32;
    match unsafe { alloc_handle(s, cfd, HANDLE_SOCKET) } {
        Some(tok) => unsafe { complete_inline(ov, 0, 0, tok); },
        None => unsafe {
            let _ = __srk_host_syscall1(NR_CLOSE, cfd as u64);
            complete_inline(ov, ERROR_NOMEM, 0, 0);
        },
    }
}

unsafe fn lookup_hosts_file(name_ptr: *const u8, name_len: usize, out_ip: &mut [u8; 4]) -> bool {
    let fd = unsafe {
        __srk_host_syscall4(
            NR_OPENAT,
            AT_FDCWD as u64,
            b"/etc/hosts\0".as_ptr() as usize as u64,
            O_RDONLY as u64,
            0,
        )
    };
    if sys_errno(fd) != 0 {
        return false;
    }
    let mut buf = [0u8; 4096];
    let n = unsafe { __srk_host_syscall3(NR_READ, fd as u64, buf.as_mut_ptr() as usize as u64, 4096) };
    unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); }
    if n <= 0 {
        return false;
    }
    let len = n as usize;
    let mut pos = 0usize;
    while pos < len {
        let line_start = pos;
        while pos < len && buf[pos] != b'\n' {
            pos = pos.wrapping_add(1);
        }
        let mut line_end = pos;
        if pos < len {
            pos = pos.wrapping_add(1);
        }
        let mut c = line_start;
        while c < line_end {
            if buf[c] == b'#' {
                line_end = c;
                break;
            }
            c = c.wrapping_add(1);
        }
        let mut p = line_start;
        while p < line_end && (buf[p] == b' ' || buf[p] == b'\t' || buf[p] == b'\r') {
            p = p.wrapping_add(1);
        }
        let ip_start = p;
        while p < line_end && buf[p] != b' ' && buf[p] != b'\t' && buf[p] != b'\r' {
            p = p.wrapping_add(1);
        }
        let ip_len = p - ip_start;
        if ip_len == 0 || !unsafe { parse_ipv4(buf.as_ptr().add(ip_start), ip_len, out_ip) } {
            continue;
        }
        while p < line_end {
            while p < line_end && (buf[p] == b' ' || buf[p] == b'\t' || buf[p] == b'\r') {
                p = p.wrapping_add(1);
            }
            let h_start = p;
            while p < line_end && buf[p] != b' ' && buf[p] != b'\t' && buf[p] != b'\r' {
                p = p.wrapping_add(1);
            }
            let h_len = p - h_start;
            if h_len == name_len {
                let mut eq = true;
                let mut k = 0usize;
                while k < name_len {
                    let a = buf[h_start + k];
                    let b = unsafe { *name_ptr.add(k) };
                    let al = if a >= b'A' && a <= b'Z' { a + 32 } else { a };
                    let bl = if b >= b'A' && b <= b'Z' { b + 32 } else { b };
                    if al != bl {
                        eq = false;
                        break;
                    }
                    k = k.wrapping_add(1);
                }
                if eq {
                    return true;
                }
            }
        }
    }
    false
}

fn read_resolv_ns() -> [u8; 4] {
    let mut buf = [0u8; 1024];
    let fd = unsafe {
        __srk_host_syscall4(
            NR_OPENAT,
            AT_FDCWD as u64,
            b"/etc/resolv.conf\0".as_ptr() as usize as u64,
            O_RDONLY as u64,
            0,
        )
    };
    if sys_errno(fd) != 0 {
        return [1, 1, 1, 1];
    }
    let n = unsafe { __srk_host_syscall3(NR_READ, fd as u64, buf.as_mut_ptr() as usize as u64, 1024) };
    unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); }
    if n <= 0 {
        return [1, 1, 1, 1];
    }
    let len = n as usize;
    let mut pos = 0usize;
    while pos < len {
        let line_start = pos;
        while pos < len && buf[pos] != b'\n' {
            pos = pos.wrapping_add(1);
        }
        let line_end = pos;
        if pos < len {
            pos = pos.wrapping_add(1);
        }
        let mut p = line_start;
        while p < line_end && (buf[p] == b' ' || buf[p] == b'\t') {
            p = p.wrapping_add(1);
        }
        if line_end - p > 11
            && buf[p] == b'n' && buf[p + 1] == b'a' && buf[p + 2] == b'm' && buf[p + 3] == b'e'
            && buf[p + 4] == b's' && buf[p + 5] == b'e' && buf[p + 6] == b'r' && buf[p + 7] == b'v'
            && buf[p + 8] == b'e' && buf[p + 9] == b'r' && (buf[p + 10] == b' ' || buf[p + 10] == b'\t')
        {
            p = p.wrapping_add(11);
            while p < line_end && (buf[p] == b' ' || buf[p] == b'\t') {
                p = p.wrapping_add(1);
            }
            let ip_start = p;
            while p < line_end && buf[p] != b' ' && buf[p] != b'\t' && buf[p] != b'\r' && buf[p] != b'#' {
                p = p.wrapping_add(1);
            }
            let mut ip4 = [0u8; 4];
            if unsafe { parse_ipv4(buf.as_ptr().add(ip_start), p - ip_start, &mut ip4) } {
                return ip4;
            }
        }
    }
    [1, 1, 1, 1]
}

unsafe fn skip_dns_name(pkt: *const u8, len: usize, mut pos: usize) -> Option<usize> {
    while pos < len {
        let b = unsafe { *pkt.add(pos) };
        if b == 0 {
            return Some(pos.wrapping_add(1));
        }
        if (b & 0xc0) == 0xc0 {
            if pos.wrapping_add(1) >= len {
                return None;
            }
            return Some(pos.wrapping_add(2));
        }
        pos = pos.wrapping_add(1).wrapping_add(b as usize);
    }
    None
}

unsafe fn parse_dns_a_response(pkt: *const u8, len: usize, out: *mut u8, cap: usize) -> u32 {
    if len < 12 || cap < 13 {
        return 0;
    }
    let qd = ((unsafe { *pkt.add(4) } as usize) << 8) | (unsafe { *pkt.add(5) } as usize);
    let an = ((unsafe { *pkt.add(6) } as usize) << 8) | (unsafe { *pkt.add(7) } as usize);
    let mut pos = 12usize;
    let mut qi = 0usize;
    while qi < qd {
        pos = match unsafe { skip_dns_name(pkt, len, pos) } {
            Some(p) => p,
            None => return 0,
        };
        if pos.wrapping_add(4) > len {
            return 0;
        }
        pos = pos.wrapping_add(4);
        qi = qi.wrapping_add(1);
    }
    let mut ai = 0usize;
    while ai < an {
        pos = match unsafe { skip_dns_name(pkt, len, pos) } {
            Some(p) => p,
            None => return 0,
        };
        if pos.wrapping_add(10) > len {
            return 0;
        }
        let rtype = ((unsafe { *pkt.add(pos) } as u16) << 8) | (unsafe { *pkt.add(pos + 1) } as u16);
        let rdlen = ((unsafe { *pkt.add(pos + 8) } as usize) << 8) | (unsafe { *pkt.add(pos + 9) } as usize);
        pos = pos.wrapping_add(10);
        if pos.wrapping_add(rdlen) > len {
            return 0;
        }
        if rtype == 1 && rdlen == 4 {
            unsafe {
                *(out as *mut u32) = 13;
                *(out.add(4) as *mut u32) = 1;
                *out.add(8) = 4;
                *out.add(9) = *pkt.add(pos);
                *out.add(10) = *pkt.add(pos + 1);
                *out.add(11) = *pkt.add(pos + 2);
                *out.add(12) = *pkt.add(pos + 3);
            }
            return 13;
        }
        pos = pos.wrapping_add(rdlen);
        ai = ai.wrapping_add(1);
    }
    0
}

extern "C" fn abi_net_lookup(
    ov: *mut Overlapped,
    name_ptr: *const u8,
    name_len: usize,
    out: *mut u8,
    cap: usize,
) {
    if name_ptr.is_null() || name_len == 0 || name_len > 255 || out.is_null() || cap < 13 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut ip4 = [0u8; 4];
    let is_localhost = name_len == 9
        && unsafe { *name_ptr.add(0) == b'l' && *name_ptr.add(1) == b'o' && *name_ptr.add(2) == b'c'
            && *name_ptr.add(3) == b'a' && *name_ptr.add(4) == b'l' && *name_ptr.add(5) == b'h'
            && *name_ptr.add(6) == b'o' && *name_ptr.add(7) == b's' && *name_ptr.add(8) == b't' };
    if is_localhost {
        ip4 = [127, 0, 0, 1];
        unsafe {
            *(out as *mut u32) = 13;
            *(out.add(4) as *mut u32) = 1;
            *out.add(8) = 4;
            *out.add(9) = ip4[0];
            *out.add(10) = ip4[1];
            *out.add(11) = ip4[2];
            *out.add(12) = ip4[3];
            complete_inline(ov, 0, 0, 13);
        }
        return;
    }
    if unsafe { parse_ipv4(name_ptr, name_len, &mut ip4) }
        || unsafe { lookup_hosts_file(name_ptr, name_len, &mut ip4) }
    {
        unsafe {
            *(out as *mut u32) = 13;
            *(out.add(4) as *mut u32) = 1;
            *out.add(8) = 4;
            *out.add(9) = ip4[0];
            *out.add(10) = ip4[1];
            *out.add(11) = ip4[2];
            *out.add(12) = ip4[3];
            complete_inline(ov, 0, 0, 13);
        }
        return;
    }

    // Build UDP DNS A query
    let mut pkt = [0u8; 512];
    let txid = ((monotonic_ns() >> 8) as u16) | 1;
    pkt[0] = (txid >> 8) as u8;
    pkt[1] = (txid & 0xff) as u8;
    pkt[2] = 0x01; // RD=1
    pkt[5] = 0x01; // QDCOUNT=1
    let mut pos = 12usize;
    let mut start = 0usize;
    let mut i = 0usize;
    while i <= name_len {
        let is_sep = i == name_len || unsafe { *name_ptr.add(i) } == b'.';
        if is_sep {
            let seg = i - start;
            if seg > 0 {
                if seg > 63 || pos.wrapping_add(1).wrapping_add(seg) >= 500 {
                    unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
                    return;
                }
                pkt[pos] = seg as u8;
                pos = pos.wrapping_add(1);
                let mut k = 0usize;
                while k < seg {
                    pkt[pos + k] = unsafe { *name_ptr.add(start + k) };
                    k = k.wrapping_add(1);
                }
                pos = pos.wrapping_add(seg);
            }
            start = i.wrapping_add(1);
        }
        i = i.wrapping_add(1);
    }
    pkt[pos] = 0;
    pkt[pos + 1] = 0;
    pkt[pos + 2] = 1; // QTYPE A
    pkt[pos + 3] = 0;
    pkt[pos + 4] = 1; // QCLASS IN
    let pkt_len = pos.wrapping_add(5);

    let ns = read_resolv_ns();
    let sfd = unsafe {
        __srk_host_syscall3(
            NR_SOCKET,
            AF_INET,
            SOCK_DGRAM | (O_NONBLOCK | O_CLOEXEC) as u64,
            IPPROTO_UDP,
        )
    };
    if sys_errno(sfd) != 0 {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
    let fd = sfd as i32;
    let sa = SockAddrIn {
        family: AF_INET as u16,
        port_be: (53u16 << 8) | (53u16 >> 8),
        addr: ns,
        zero: [0u8; 8],
    };
    let cr = unsafe { __srk_host_syscall3(NR_CONNECT, fd as u64, (&raw const sa) as usize as u64, 16) };
    let wr = unsafe { __srk_host_syscall3(NR_WRITE, fd as u64, pkt.as_ptr() as usize as u64, pkt_len as u64) };
    if sys_errno(cr) != 0 || sys_errno(wr) != 0 {
        unsafe {
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
            complete_inline(ov, ERROR_NOENT, 0, 0);
        }
        return;
    }
    let s = unsafe { state_ptr() };
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_DNS_LOOKUP;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].fd = fd;
            (*s).ops[op_idx].buf = out;
            (*s).ops[op_idx].len = cap;
            (*s).ops[op_idx].arg_u32 = txid as u32;
            (*s).ops[op_idx].deadline_ns = monotonic_ns().wrapping_add(1_500_000_000);
        }
    } else {
        unsafe {
            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
            complete_inline(ov, ERROR_NOMEM, 0, 0);
        }
    }
}

unsafe fn fmt_proc_self_fd(fd: i32, dst: *mut u8) -> bool {
    if fd < 0 {
        return false;
    }
    let prefix = b"/proc/self/fd/";
    let mut pos = 0usize;
    while pos < prefix.len() {
        unsafe { *dst.add(pos) = prefix[pos]; }
        pos = pos.wrapping_add(1);
    }
    let mut digits = [0u8; 16];
    let mut dlen = 0usize;
    let mut v = fd as u32;
    if v == 0 {
        digits[0] = b'0';
        dlen = 1;
    } else {
        while v > 0 && dlen < 16 {
            digits[dlen] = b'0' + (v % 10) as u8;
            dlen = dlen.wrapping_add(1);
            v /= 10;
        }
    }
    while dlen > 0 {
        dlen = dlen.wrapping_sub(1);
        unsafe { *dst.add(pos) = digits[dlen]; }
        pos = pos.wrapping_add(1);
    }
    unsafe { *dst.add(pos) = 0; }
    true
}

extern "C" fn abi_watch_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let mut ifd = unsafe { (*s).handles[idx].watch_fd };
    if ifd < 0 {
        let dir_fd = unsafe { (*s).handles[idx].fd };
        let mut link_path = [0u8; 64];
        if !unsafe { fmt_proc_self_fd(dir_fd, link_path.as_mut_ptr()) } {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
        let mut real_path = [0u8; 4096];
        let rl = unsafe {
            __srk_host_syscall4(
                NR_READLINKAT,
                AT_FDCWD as u64,
                link_path.as_ptr() as usize as u64,
                real_path.as_mut_ptr() as usize as u64,
                4095,
            )
        };
        let re = sys_errno(rl);
        if re != 0 || rl <= 0 {
            unsafe { complete_inline(ov, map_linux_errno(re), 0, 0); }
            return;
        }
        real_path[rl as usize] = 0;

        let ifd_res = unsafe { __srk_host_syscall1(NR_INOTIFY_INIT1, IN_NONBLOCK | IN_CLOEXEC) };
        let ie = sys_errno(ifd_res);
        if ie != 0 {
            unsafe { complete_inline(ov, map_linux_errno(ie), 0, 0); }
            return;
        }
        ifd = ifd_res as i32;
        let wr = unsafe {
            __srk_host_syscall3(
                NR_INOTIFY_ADD_WATCH,
                ifd as u64,
                real_path.as_ptr() as usize as u64,
                IN_ALL_EVENTS,
            )
        };
        let we = sys_errno(wr);
        if we != 0 {
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, ifd as u64);
                complete_inline(ov, map_linux_errno(we), 0, 0);
            }
            return;
        }
        unsafe { (*s).handles[idx].watch_fd = ifd; }
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_WATCH_READ;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].fd = ifd;
            (*s).ops[op_idx].buf = buf;
            (*s).ops[op_idx].len = len;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

unsafe fn next_nul_span(buf: *const u8, len: usize, pos: &mut usize) -> Option<(*const u8, usize)> {
    if *pos >= len {
        return None;
    }
    let start = *pos;
    let mut end = start;
    while end < len && unsafe { *buf.add(end) } != 0 {
        end = end.wrapping_add(1);
    }
    *pos = if end < len { end.wrapping_add(1) } else { len };
    Some((unsafe { buf.add(start) }, end - start))
}

extern "C" fn abi_process_pipe(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut fds: [i32; 2] = [-1, -1];
    let res = unsafe {
        __srk_host_syscall2(
            NR_PIPE2,
            fds.as_mut_ptr() as usize as u64,
            (O_CLOEXEC | O_NONBLOCK) as u64,
        )
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
        return;
    }
    let r_tok = match unsafe { alloc_handle(s, fds[0], HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fds[0] as u64);
                let _ = __srk_host_syscall1(NR_CLOSE, fds[1] as u64);
                complete_inline(ov, ERROR_NOMEM, 0, 0);
            }
            return;
        }
    };
    let w_tok = match unsafe { alloc_handle(s, fds[1], HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            abi_handle_close(r_tok);
            unsafe {
                let _ = __srk_host_syscall1(NR_CLOSE, fds[1] as u64);
                complete_inline(ov, ERROR_NOMEM, 0, 0);
            }
            return;
        }
    };
    unsafe { complete_inline(ov, 0, 0, (w_tok << 32) | (r_tok & 0xffff_ffff)); }
}

extern "C" fn abi_process_spawn(ov: *mut Overlapped, cfg_ptr: *const u8, cfg_len: usize) {
    let s = unsafe { state_ptr() };
    if cfg_ptr.is_null() || cfg_len == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut pos = 0usize;
    let (prog_ptr, prog_len) = match unsafe { next_nul_span(cfg_ptr, cfg_len, &mut pos) } {
        Some(p) if p.1 > 0 && p.1 < 4095 => p,
        _ => {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
    };

    let mut arg_storage = [0u8; 4096];
    let mut argv_ptrs: [*const u8; 64] = [ptr::null(); 64];

    let mut k = 0usize;
    while k < prog_len {
        arg_storage[k] = unsafe { *prog_ptr.add(k) };
        k = k.wrapping_add(1);
    }
    arg_storage[prog_len] = 0;
    argv_ptrs[0] = arg_storage.as_ptr();
    let mut arg_off = prog_len.wrapping_add(1);
    let mut argc = 1usize;

    while let Some((ap, al)) = unsafe { next_nul_span(cfg_ptr, cfg_len, &mut pos) } {
        if al == 0 {
            break;
        }
        if argc < 63 && arg_off.wrapping_add(al).wrapping_add(1) <= 4096 {
            let mut j = 0usize;
            while j < al {
                arg_storage[arg_off + j] = unsafe { *ap.add(j) };
                j = j.wrapping_add(1);
            }
            arg_storage[arg_off + al] = 0;
            argv_ptrs[argc] = unsafe { arg_storage.as_ptr().add(arg_off) };
            arg_off = arg_off.wrapping_add(al).wrapping_add(1);
            argc = argc.wrapping_add(1);
        }
    }
    argv_ptrs[argc] = ptr::null();

    // Parse optional env section (NUL-separated until empty segment)
    let mut env_storage = [0u8; 4096];
    let mut envp_ptrs: [*const u8; 64] = [ptr::null(); 64];
    let mut env_off = 0usize;
    let mut envc = 0usize;
    while let Some((ep, el)) = unsafe { next_nul_span(cfg_ptr, cfg_len, &mut pos) } {
        if el == 0 {
            break;
        }
        if envc < 63 && env_off.wrapping_add(el).wrapping_add(1) <= 4096 {
            let mut j = 0usize;
            while j < el {
                env_storage[env_off + j] = unsafe { *ep.add(j) };
                j = j.wrapping_add(1);
            }
            env_storage[env_off + el] = 0;
            envp_ptrs[envc] = unsafe { env_storage.as_ptr().add(env_off) };
            env_off = env_off.wrapping_add(el).wrapping_add(1);
            envc = envc.wrapping_add(1);
        }
    }
    envp_ptrs[envc] = ptr::null();

    let mut cwd_buf = [0u8; 4096];
    let mut has_cwd = false;
    if let Some((cp, cl)) = unsafe { next_nul_span(cfg_ptr, cfg_len, &mut pos) } {
        if cl > 0 && cl < 4095 {
            let mut j = 0usize;
            while j < cl {
                cwd_buf[j] = unsafe { *cp.add(j) };
                j = j.wrapping_add(1);
            }
            cwd_buf[cl] = 0;
            has_cwd = true;
            if pos < cfg_len && unsafe { *cfg_ptr.add(pos) } == 0 {
                pos = pos.wrapping_add(1);
            }
        }
    }

    // Parse optional stdio specs (pipe / null / fd:<tok> / inherit); default to pipe if omitted for backwards compat.
    let mut stdio_kind = [1u8; 3]; // 0=inherit, 1=pipe, 2=null, 3=fd
    let mut stdio_fd = [0u64; 3];
    let mut sidx = 0usize;
    let mut saw_stdio = false;
    while let Some((sp, sl)) = unsafe { next_nul_span(cfg_ptr, cfg_len, &mut pos) } {
        if sl == 0 || sidx >= 3 {
            break;
        }
        if !saw_stdio {
            stdio_kind = [0u8; 3];
            saw_stdio = true;
        }
        if sl == 4 && unsafe { *sp == b'p' && *sp.add(1) == b'i' && *sp.add(2) == b'p' && *sp.add(3) == b'e' } {
            stdio_kind[sidx] = 1;
        } else if sl == 4 && unsafe { *sp == b'n' && *sp.add(1) == b'u' && *sp.add(2) == b'l' && *sp.add(3) == b'l' } {
            stdio_kind[sidx] = 2;
        } else if sl > 3 && unsafe { *sp == b'f' && *sp.add(1) == b'd' && *sp.add(2) == b':' } {
            stdio_kind[sidx] = 3;
            let mut v: u64 = 0;
            let mut k = 3usize;
            while k < sl {
                let b = unsafe { *sp.add(k) };
                if b >= b'0' && b <= b'9' { v = v.wrapping_mul(10).wrapping_add((b - b'0') as u64); } else { break; }
                k += 1;
            }
            stdio_fd[sidx] = v;
        }
        sidx += 1;
    }

    let mut in_fds: [i32; 2] = [-1, -1];
    let mut out_fds: [i32; 2] = [-1, -1];
    let mut err_fds: [i32; 2] = [-1, -1];
    let mut pipe_err = false;
    if stdio_kind[0] == 1 && sys_errno(unsafe { __srk_host_syscall2(NR_PIPE2, in_fds.as_mut_ptr() as usize as u64, 0) }) != 0 {
        pipe_err = true;
    }
    if !pipe_err && stdio_kind[1] == 1 && sys_errno(unsafe { __srk_host_syscall2(NR_PIPE2, out_fds.as_mut_ptr() as usize as u64, 0) }) != 0 {
        pipe_err = true;
    }
    if !pipe_err && stdio_kind[2] == 1 && sys_errno(unsafe { __srk_host_syscall2(NR_PIPE2, err_fds.as_mut_ptr() as usize as u64, 0) }) != 0 {
        pipe_err = true;
    }
    if pipe_err {
        unsafe {
            if in_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[0] as u64); }
            if in_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[1] as u64); }
            if out_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[0] as u64); }
            if out_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[1] as u64); }
            if err_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[0] as u64); }
            if err_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[1] as u64); }
            complete_inline(ov, ERROR_IO, 0, 0);
        }
        return;
    }

    let pid_res = unsafe { __srk_host_syscall2(NR_CLONE, SIGCHLD, 0) };
    let pe = sys_errno(pid_res);
    if pe != 0 {
        unsafe {
            if in_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[0] as u64); }
            if in_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[1] as u64); }
            if out_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[0] as u64); }
            if out_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[1] as u64); }
            if err_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[0] as u64); }
            if err_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[1] as u64); }
            complete_inline(ov, map_linux_errno(pe), 0, 0);
        }
        return;
    }

    let pid = pid_res as i32;
    if pid == 0 {
        unsafe {
            if in_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[1] as u64); }
            if out_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[0] as u64); }
            if err_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[0] as u64); }
            if in_fds[0] >= 0 {
                let _ = __srk_host_syscall3(NR_DUP3, in_fds[0] as u64, 0, 0);
                let _ = __srk_host_syscall1(NR_CLOSE, in_fds[0] as u64);
            } else if stdio_kind[0] == 2 {
                let nfd = __srk_host_syscall4(NR_OPENAT, AT_FDCWD as u64, b"/dev/null\0".as_ptr() as usize as u64, O_RDONLY as u64, 0);
                if nfd >= 0 { let _ = __srk_host_syscall3(NR_DUP3, nfd as u64, 0, 0); let _ = __srk_host_syscall1(NR_CLOSE, nfd as u64); }
            } else if stdio_kind[0] == 3 {
                if let Some(hi) = find_handle_idx(s, stdio_fd[0]) {
                    let _ = __srk_host_syscall3(NR_DUP3, (*s).handles[hi].fd as u64, 0, 0);
                }
            }
            if out_fds[1] >= 0 {
                let _ = __srk_host_syscall3(NR_DUP3, out_fds[1] as u64, 1, 0);
                let _ = __srk_host_syscall1(NR_CLOSE, out_fds[1] as u64);
            } else if stdio_kind[1] == 2 {
                let nfd = __srk_host_syscall4(NR_OPENAT, AT_FDCWD as u64, b"/dev/null\0".as_ptr() as usize as u64, O_WRONLY as u64, 0);
                if nfd >= 0 { let _ = __srk_host_syscall3(NR_DUP3, nfd as u64, 1, 0); let _ = __srk_host_syscall1(NR_CLOSE, nfd as u64); }
            } else if stdio_kind[1] == 3 {
                if let Some(hi) = find_handle_idx(s, stdio_fd[1]) {
                    let _ = __srk_host_syscall3(NR_DUP3, (*s).handles[hi].fd as u64, 1, 0);
                }
            }
            if err_fds[1] >= 0 {
                let _ = __srk_host_syscall3(NR_DUP3, err_fds[1] as u64, 2, 0);
                let _ = __srk_host_syscall1(NR_CLOSE, err_fds[1] as u64);
            } else if stdio_kind[2] == 2 {
                let nfd = __srk_host_syscall4(NR_OPENAT, AT_FDCWD as u64, b"/dev/null\0".as_ptr() as usize as u64, O_WRONLY as u64, 0);
                if nfd >= 0 { let _ = __srk_host_syscall3(NR_DUP3, nfd as u64, 2, 0); let _ = __srk_host_syscall1(NR_CLOSE, nfd as u64); }
            } else if stdio_kind[2] == 3 {
                if let Some(hi) = find_handle_idx(s, stdio_fd[2]) {
                    let _ = __srk_host_syscall3(NR_DUP3, (*s).handles[hi].fd as u64, 2, 0);
                }
            }
            if has_cwd {
                let _ = __srk_host_syscall1(NR_CHDIR, cwd_buf.as_ptr() as usize as u64);
            }
            let envp = if envc > 0 { envp_ptrs.as_ptr() as usize as u64 } else { (*s).host.envp as usize as u64 };
            let _ = __srk_host_syscall3(
                NR_EXECVE,
                argv_ptrs[0] as usize as u64,
                argv_ptrs.as_ptr() as usize as u64,
                envp,
            );
            // Search $PATH (plus /usr/bin, /bin) when prog has no '/'
            let mut has_slash = false;
            let mut si = 0usize;
            while si < prog_len {
                if arg_storage[si] == b'/' {
                    has_slash = true;
                    break;
                }
                si = si.wrapping_add(1);
            }
            if !has_slash {
                let mut fb = [0u8; 4096];
                if let Some((path_ptr, path_len)) = find_env_val(s, b"PATH") {
                    let mut p = 0usize;
                    while p <= path_len {
                        let start = p;
                        while p < path_len && *path_ptr.add(p) != b':' {
                            p += 1;
                        }
                        let dlen = p - start;
                        if dlen > 0 && dlen + 1 + prog_len < 4095 {
                            let mut j = 0usize;
                            while j < dlen { fb[j] = *path_ptr.add(start + j); j += 1; }
                            fb[dlen] = b'/';
                            j = 0;
                            while j < prog_len { fb[dlen + 1 + j] = arg_storage[j]; j += 1; }
                            fb[dlen + 1 + prog_len] = 0;
                            let _ = __srk_host_syscall3(NR_EXECVE, fb.as_ptr() as usize as u64, argv_ptrs.as_ptr() as usize as u64, envp);
                        }
                        p += 1;
                    }
                }
                if prog_len + 10 < 4096 {
                    fb[0] = b'/'; fb[1] = b'b'; fb[2] = b'i'; fb[3] = b'n'; fb[4] = b'/';
                    let mut j = 0usize;
                    while j < prog_len { fb[5 + j] = arg_storage[j]; j += 1; }
                    fb[5 + prog_len] = 0;
                    let _ = __srk_host_syscall3(NR_EXECVE, fb.as_ptr() as usize as u64, argv_ptrs.as_ptr() as usize as u64, envp);
                    fb[0] = b'/'; fb[1] = b'u'; fb[2] = b's'; fb[3] = b'r';
                    fb[4] = b'/'; fb[5] = b'b'; fb[6] = b'i'; fb[7] = b'n'; fb[8] = b'/';
                    j = 0;
                    while j < prog_len { fb[9 + j] = arg_storage[j]; j += 1; }
                    fb[9 + prog_len] = 0;
                    let _ = __srk_host_syscall3(NR_EXECVE, fb.as_ptr() as usize as u64, argv_ptrs.as_ptr() as usize as u64, envp);
                }
            }
            let _ = __srk_host_syscall1(NR_EXIT_GROUP, 127);
        }
        loop {}
    }

    unsafe {
        if in_fds[0] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, in_fds[0] as u64); }
        if out_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, out_fds[1] as u64); }
        if err_fds[1] >= 0 { let _ = __srk_host_syscall1(NR_CLOSE, err_fds[1] as u64); }
    }
    if in_fds[1] >= 0 { set_nonblock(in_fds[1]); }
    if out_fds[0] >= 0 { set_nonblock(out_fds[0]); }
    if err_fds[0] >= 0 { set_nonblock(err_fds[0]); }

    let proc_tok = match unsafe { alloc_handle(s, pid, HANDLE_PROC) } {
        Some(t) => t,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    let in_tok = if in_fds[1] >= 0 { unsafe { alloc_handle(s, in_fds[1], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };
    let out_tok = if out_fds[0] >= 0 { unsafe { alloc_handle(s, out_fds[0], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };
    let err_tok = if err_fds[0] >= 0 { unsafe { alloc_handle(s, err_fds[0], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };

    let pso = ov as *mut ProcessSpawnOverlapped;
    unsafe {
        (*pso).child_handle = proc_tok;
        (*pso).pty_handle = 0;
        (*pso).in_handle = in_tok;
        (*pso).out_handle = out_tok;
        (*pso).err_handle = err_tok;
        complete_inline(ov, 0, 0, proc_tok);
    }
}

extern "C" fn abi_process_wait(ov: *mut Overlapped, proc_handle: u64) {
    let s = unsafe { state_ptr() };
    let idx = match unsafe { find_handle_idx(s, proc_handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    if unsafe { (*s).handles[idx].kind } != HANDLE_PROC {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let pid = unsafe { (*s).handles[idx].fd };
    let mut status: i32 = 0;
    let res = unsafe {
        __srk_host_syscall4(NR_WAIT4, pid as u64, (&raw mut status) as usize as u64, 1, 0)
    };
    let e = sys_errno(res);
    if e != 0 {
        unsafe { complete_inline(ov, map_linux_errno(e), 0, 0); }
        return;
    }
    if res == 0 {
        if let Some(op_idx) = unsafe { alloc_op(s) } {
            unsafe {
                (*s).ops[op_idx].kind = OP_WAIT_PROC;
                (*s).ops[op_idx].guest_ov = ov;
                (*s).ops[op_idx].fd = pid;
            }
            return;
        }
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        return;
    }
    let code = ((status >> 8) & 0xff) as u64;
    unsafe { complete_inline(ov, 0, 0, code); }
}

extern "C" fn abi_process_signal(proc_handle: u64, signum: u32) {
    let s = unsafe { state_ptr() };
    if let Some(idx) = unsafe { find_handle_idx(s, proc_handle) } {
        if unsafe { (*s).handles[idx].kind } == HANDLE_PROC {
            let pid = unsafe { (*s).handles[idx].fd };
            unsafe { let _ = __srk_host_syscall2(NR_KILL, pid as u64, signum as u64); }
        }
    }
}

extern "C" fn abi_signal_wait(ov: *mut Overlapped, signum: u32) {
    if signum == 0 || signum > 64 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    // Cancel/replace any existing waiter for the same signal number.
    let mut wi = 0usize;
    while wi < MAX_OPS {
        if unsafe { (*s).ops[wi].used != 0 && (*s).ops[wi].kind == OP_SIGNAL_WAIT && (*s).ops[wi].arg_u32 == signum } {
            let prev_ov = unsafe { (*s).ops[wi].guest_ov };
            unsafe {
                free_op(s, wi);
                complete_inline(prev_ov, ERROR_CANCELED, 0, 0);
            }
        }
        wi = wi.wrapping_add(1);
    }
    unsafe {
        (*s).signal_mask |= 1u64 << (signum - 1);
        let mask = (*s).signal_mask;
        let mr = __srk_host_syscall4(NR_RT_SIGPROCMASK, SIG_BLOCK, (&raw const mask) as usize as u64, 0, 8);
        if sys_errno(mr) != 0 {
            complete_inline(ov, ERROR_IO, 0, 0);
            return;
        }
        let sfd_res = __srk_host_syscall4(
            NR_SIGNALFD4,
            (*s).signal_fd as u64,
            (&raw const mask) as usize as u64,
            8,
            SFD_NONBLOCK | SFD_CLOEXEC,
        );
        if sys_errno(sfd_res) != 0 {
            complete_inline(ov, ERROR_IO, 0, 0);
            return;
        }
        (*s).signal_fd = sfd_res as i32;
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_SIGNAL_WAIT;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].arg_u32 = signum;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_tty_set_mode(handle: u64, raw_mode: u32) {
    let s = unsafe { state_ptr() };
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        unsafe { (*s).handles[idx].fd }
    } else {
        return;
    };
    if fd != 0 {
        return;
    }
    let mut t = Termios {
        c_iflag: 0, c_oflag: 0, c_cflag: 0, c_lflag: 0,
        c_line: 0, c_cc: [0u8; 32], c_ispeed: 0, c_ospeed: 0,
    };
    let r = unsafe { __srk_host_syscall3(NR_IOCTL, 0, TCGETS, (&raw mut t) as usize as u64) };
    if sys_errno(r) != 0 {
        return;
    }
    unsafe {
        if (*s).has_saved_termios == 0 {
            (*s).saved_termios = t;
            (*s).has_saved_termios = 1;
        }
        if raw_mode != 0 {
            t.c_lflag &= !0x800bu32;
            t.c_iflag &= !0x0500u32;
            t.c_cc[6] = 1;
            t.c_cc[5] = 0;
            let _ = __srk_host_syscall3(NR_IOCTL, 0, TCSETS, (&raw const t) as usize as u64);
        } else if (*s).has_saved_termios != 0 {
            let saved = (*s).saved_termios;
            let _ = __srk_host_syscall3(NR_IOCTL, 0, TCSETS, (&raw const saved) as usize as u64);
        }
    }
}

extern "C" fn abi_tty_get_size(handle: u64) -> u32 {
    let s = unsafe { state_ptr() };
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        unsafe { (*s).handles[idx].fd }
    } else {
        return (80 << 16) | 24;
    };
    let mut ws = Winsize { ws_row: 0, ws_col: 0, ws_xpixel: 0, ws_ypixel: 0 };
    let r = unsafe { __srk_host_syscall3(NR_IOCTL, fd as u64, TIOCGWINSZ, (&raw mut ws) as usize as u64) };
    if sys_errno(r) != 0 {
        return (80 << 16) | 24;
    }
    let cols = if ws.ws_col > 0 { ws.ws_col as u32 } else { 80 };
    let rows = if ws.ws_row > 0 { ws.ws_row as u32 } else { 24 };
    (cols << 16) | (rows & 0xffff)
}

extern "C" fn abi_tty_set_size(handle: u64, cols: u32, rows: u32) -> u32 {
    let s = unsafe { state_ptr() };
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        unsafe { (*s).handles[idx].fd }
    } else {
        return ERROR_BADF;
    };
    let ws = Winsize {
        ws_row: rows as u16,
        ws_col: cols as u16,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let r = unsafe { __srk_host_syscall3(NR_IOCTL, fd as u64, TIOCSWINSZ, (&raw const ws) as usize as u64) };
    let e = sys_errno(r);
    if e != 0 { map_linux_errno(e) } else { 0 }
}

extern "C" fn abi_fd_isatty(fd: u32) -> u32 {
    let mut term = [0u8; 64];
    let res = unsafe { __srk_host_syscall3(NR_IOCTL, fd as u64, TCGETS, term.as_mut_ptr() as usize as u64) };
    if res == 0 { 1 } else { 0 }
}

extern "C" fn abi_system_info_wait(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_SYSTEM_INFO_WAIT;
            (*s).ops[op_idx].guest_ov = ov;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_unsup_ov_2p(ov: *mut Overlapped, _: *const u8, _: usize, _: *const u8, _: usize) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}

unsafe fn poll_pending_ops(s: *mut PalState) {
    let mut pfds_raw = core::mem::MaybeUninit::<[PollFd; MAX_OPS]>::uninit();
    let mut pfd_op_idx_raw = core::mem::MaybeUninit::<[usize; MAX_OPS]>::uninit();
    let pfds = pfds_raw.as_mut_ptr() as *mut PollFd;
    let pfd_op_idx = pfd_op_idx_raw.as_mut_ptr() as *mut usize;
    let mut pfd_count = 0usize;

    let now = monotonic_ns();
    let mut has_min_wait = false;
    let mut min_wait_ns: u64 = 0;
    let mut fired_any = false;
    let mut added_signal_fd = false;

    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used } != 0 {
            let kind = unsafe { (*s).ops[i].kind };
            if kind == OP_TIMER {
                let dl = unsafe { (*s).ops[i].deadline_ns };
                if now >= dl {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    unsafe {
                        free_op(s, i);
                        complete_inline(gov, 0, 0, 0);
                    }
                    fired_any = true;
                } else {
                    let rem = dl - now;
                    if !has_min_wait || rem < min_wait_ns {
                        has_min_wait = true;
                        min_wait_ns = rem;
                    }
                }
            } else if kind == OP_READ_FD
                || kind == OP_WRITE_FD
                || kind == OP_ACCEPT
                || kind == OP_NET_CONNECT
                || kind == OP_DNS_LOOKUP
                || kind == OP_WATCH_READ
            {
                if kind == OP_DNS_LOOKUP {
                    let dl = unsafe { (*s).ops[i].deadline_ns };
                    if now >= dl {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        let dfd = unsafe { (*s).ops[i].fd };
                        unsafe {
                            let _ = __srk_host_syscall1(NR_CLOSE, dfd as u64);
                            free_op(s, i);
                            complete_inline(gov, ERROR_TIMEDOUT, 0, 0);
                        }
                        fired_any = true;
                        i = i.wrapping_add(1);
                        continue;
                    } else {
                        let rem = dl - now;
                        if !has_min_wait || rem < min_wait_ns {
                            has_min_wait = true;
                            min_wait_ns = rem;
                        }
                    }
                }
                unsafe {
                    (*pfds.add(pfd_count)).fd = (*s).ops[i].fd;
                    (*pfds.add(pfd_count)).events =
                        if kind == OP_WRITE_FD || kind == OP_NET_CONNECT {
                            POLLOUT
                        } else {
                            POLLIN
                        };
                    (*pfds.add(pfd_count)).revents = 0;
                    *pfd_op_idx.add(pfd_count) = i;
                }
                pfd_count = pfd_count.wrapping_add(1);
            } else if kind == OP_WAIT_PROC {
                let pid = unsafe { (*s).ops[i].fd };
                let mut status: i32 = 0;
                let wr = unsafe {
                    __srk_host_syscall4(NR_WAIT4, pid as u64, (&raw mut status) as usize as u64, 1, 0)
                };
                let we = sys_errno(wr);
                if we != 0 {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    unsafe {
                        free_op(s, i);
                        complete_inline(gov, map_linux_errno(we), 0, 0);
                    }
                    fired_any = true;
                } else if wr > 0 {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    let code = ((status >> 8) & 0xff) as u64;
                    unsafe {
                        free_op(s, i);
                        complete_inline(gov, 0, 0, code);
                    }
                    fired_any = true;
                } else if !has_min_wait || min_wait_ns > 5_000_000 {
                    has_min_wait = true;
                    min_wait_ns = 5_000_000;
                }
            } else if kind == OP_SIGNAL_WAIT {
                let sfd = unsafe { (*s).signal_fd };
                if sfd >= 0 && !added_signal_fd {
                    unsafe {
                        (*pfds.add(pfd_count)).fd = sfd;
                        (*pfds.add(pfd_count)).events = POLLIN;
                        (*pfds.add(pfd_count)).revents = 0;
                        *pfd_op_idx.add(pfd_count) = usize::MAX;
                    }
                    pfd_count = pfd_count.wrapping_add(1);
                    added_signal_fd = true;
                }
            }
        }
        i = i.wrapping_add(1);
    }

    if unsafe { (*s).uring.usable } != 0 {
        let u = unsafe { &raw mut (*s).uring };
        let pgen = unsafe {
            (*u).poll_gen = (*u).poll_gen.wrapping_add(1);
            if (*u).poll_gen == 0 { (*u).poll_gen = 1; }
            (*u).poll_gen
        };
        let mut has_uring_io = false;
        let mut ui = 0usize;
        while ui < MAX_OPS {
            if unsafe { (*s).ops[ui].used != 0 && (*s).ops[ui].kind == OP_URING_IO } {
                has_uring_io = true;
                break;
            }
            ui += 1;
        }
        let mut poll_uds = [0u64; MAX_OPS];
        let mut poll_fired = [0u8; MAX_OPS];
        let mut poll_submitted = 0usize;
        if !fired_any {
            let mut pi = 0usize;
            while pi < pfd_count {
                let fd = unsafe { (*pfds.add(pi)).fd };
                let ev = unsafe { (*pfds.add(pi)).events } as u16 as u32;
                let oi = unsafe { *pfd_op_idx.add(pi) };
                let ud = if oi == usize::MAX {
                    URING_TAG_SIGNAL | ((pgen as u64) << 16) | (pi as u64)
                } else {
                    URING_TAG_POLL | ((pgen as u64) << 16) | (oi as u64)
                };
                let mut sqe = empty_sqe();
                sqe.opcode = IORING_OP_POLL_ADD;
                sqe.fd = fd;
                sqe.op_flags = ev;
                sqe.user_data = ud;
                if unsafe { uring_push_sqe(u, sqe) } {
                    poll_uds[poll_submitted] = ud;
                    poll_submitted += 1;
                }
                pi += 1;
            }
        }
        let mut ts = Timespec {
            sec: (min_wait_ns / 1_000_000_000) as i64,
            nsec: (min_wait_ns % 1_000_000_000) as i64,
        };
        let should_wait = !fired_any && (pfd_count > 0 || has_min_wait || has_uring_io);
        let use_ext_arg = should_wait && has_min_wait && (unsafe { (*u).features } & IORING_FEAT_EXT_ARG) != 0;
        if should_wait && has_min_wait && !use_ext_arg {
            let mut tsqe = empty_sqe();
            tsqe.opcode = IORING_OP_TIMEOUT;
            tsqe.addr = (&raw const ts) as usize as u64;
            tsqe.len = 1;
            tsqe.user_data = URING_TAG_TIMEOUT | ((pgen as u64) << 16);
            let _ = unsafe { uring_push_sqe(u, tsqe) };
        }
        let to_sub = unsafe { (*u).sq_pending };
        unsafe { (*u).sq_pending = 0; }
        let min_comp: u32 = if should_wait { 1 } else { 0 };
        if to_sub > 0 || min_comp > 0 {
            if use_ext_arg {
                let ext = IoUringGetEventsArg {
                    sigmask: 0,
                    sigmask_sz: 0,
                    pad: 0,
                    ts: (&raw mut ts) as usize as u64,
                };
                let _ = unsafe {
                    uring_enter(
                        u,
                        to_sub,
                        min_comp,
                        IORING_ENTER_GETEVENTS | IORING_ENTER_EXT_ARG,
                        (&raw const ext) as usize as u64,
                        24,
                    )
                };
            } else {
                let flags = if min_comp > 0 { IORING_ENTER_GETEVENTS } else { 0 };
                let _ = unsafe { uring_enter(u, to_sub, min_comp, flags, 0, 0) };
            }
        }
        // Drain all completed CQEs in a single batch!
        let mut cq_h = unsafe { ptr::read_volatile((*u).cq_head) };
        let cq_t = unsafe { ptr::read_volatile((*u).cq_tail) };
        unsafe { __srk_dmb(); }
        let cq_mask = unsafe { (*u).cq_mask };
        while cq_h != cq_t {
            let cqe = unsafe { *(*u).cqes.add((cq_h & cq_mask) as usize) };
            cq_h = cq_h.wrapping_add(1);
            let tag = cqe.user_data & URING_TAG_MASK;
            if tag == URING_TAG_IO {
                let oi = (cqe.user_data & 0xffff) as usize;
                if oi < MAX_OPS && unsafe { (*s).ops[oi].used != 0 && (*s).ops[oi].kind == OP_URING_IO } {
                    let canceled = unsafe { (*s).ops[oi].canceled };
                    let gov = unsafe { (*s).ops[oi].guest_ov };
                    if canceled != 0 || gov.is_null() {
                        unsafe {
                            (*s).ops[oi].used = 0;
                            (*s).ops[oi].kind = OP_NONE;
                            (*s).ops[oi].canceled = 0;
                        }
                    } else {
                        unsafe { free_op(s, oi); }
                        if cqe.res < 0 {
                            unsafe { complete_inline(gov, map_linux_errno((-cqe.res) as u32), 0, 0); }
                        } else {
                            unsafe { complete_inline(gov, 0, 0, cqe.res as u64); }
                        }
                    }
                }
            } else if tag == URING_TAG_SIGNAL {
                let cgen = ((cqe.user_data >> 16) & 0xffff_ffff) as u32;
                if cgen == pgen && cqe.res > 0 {
                    let mut fi = 0usize;
                    while fi < poll_submitted {
                        if poll_uds[fi] == cqe.user_data { poll_fired[fi] = 1; break; }
                        fi += 1;
                    }
                    let sfd = unsafe { (*s).signal_fd };
                    loop {
                        let mut sinfo = [0u8; 128];
                        let sr = unsafe { __srk_host_syscall3(NR_READ, sfd as u64, sinfo.as_mut_ptr() as usize as u64, 128) };
                        if sr < 4 { break; }
                        let got_sig = unsafe { *(sinfo.as_ptr() as *const u32) };
                        let mut si = 0usize;
                        while si < MAX_OPS {
                            if unsafe { (*s).ops[si].used != 0 && (*s).ops[si].kind == OP_SIGNAL_WAIT && (*s).ops[si].arg_u32 == got_sig } {
                                let gov = unsafe { (*s).ops[si].guest_ov };
                                unsafe { free_op(s, si); complete_inline(gov, 0, 0, 0); }
                                break;
                            }
                            si += 1;
                        }
                    }
                }
            } else if tag == URING_TAG_POLL {
                let cgen = ((cqe.user_data >> 16) & 0xffff_ffff) as u32;
                if cgen == pgen && cqe.res > 0 {
                    let mut fi = 0usize;
                    while fi < poll_submitted {
                        if poll_uds[fi] == cqe.user_data { poll_fired[fi] = 1; break; }
                        fi += 1;
                    }
                    let oi = (cqe.user_data & 0xffff) as usize;
                    if oi < MAX_OPS && unsafe { (*s).ops[oi].used } != 0 {
                    let kind = unsafe { (*s).ops[oi].kind };
                    let fd = unsafe { (*s).ops[oi].fd };
                    let buf = unsafe { (*s).ops[oi].buf };
                    let len = unsafe { (*s).ops[oi].len };
                    let arg_u32 = unsafe { (*s).ops[oi].arg_u32 };
                    let gov = unsafe { (*s).ops[oi].guest_ov };
                    if kind == OP_READ_FD || kind == OP_WRITE_FD {
                        let io_res = if kind == OP_READ_FD {
                            unsafe { __srk_host_syscall3(NR_READ, fd as u64, buf as usize as u64, len as u64) }
                        } else if arg_u32 != 0 {
                            unsafe { __srk_host_syscall6(NR_SENDTO, fd as u64, buf as usize as u64, len as u64, MSG_NOSIGNAL, 0, 0) }
                        } else {
                            unsafe { __srk_host_syscall3(NR_WRITE, fd as u64, buf as usize as u64, len as u64) }
                        };
                        let e = sys_errno(io_res);
                        if e != 11 {
                            unsafe { free_op(s, oi); }
                            if e != 0 { unsafe { complete_inline(gov, map_linux_errno(e), 0, 0); } }
                            else { unsafe { complete_inline(gov, 0, 0, io_res as u64); } }
                        }
                    } else if kind == OP_ACCEPT {
                        let ares = unsafe { __srk_host_syscall4(NR_ACCEPT4, fd as u64, 0, 0, (O_NONBLOCK | O_CLOEXEC) as u64) };
                        let ae = sys_errno(ares);
                        if ae != 11 {
                            unsafe { free_op(s, oi); }
                            if ae != 0 { unsafe { complete_inline(gov, map_linux_errno(ae), 0, 0); } }
                            else {
                                let cfd = ares as i32;
                                match unsafe { alloc_handle(s, cfd, HANDLE_SOCKET) } {
                                    Some(tok) => unsafe { complete_inline(gov, 0, 0, tok); },
                                    None => unsafe { let _ = __srk_host_syscall1(NR_CLOSE, cfd as u64); complete_inline(gov, ERROR_NOMEM, 0, 0); },
                                }
                            }
                        }
                    } else if kind == OP_NET_CONNECT {
                        let mut so_err: i32 = 0;
                        let mut slen: u32 = 4;
                        let _ = unsafe { __srk_host_syscall6(NR_GETSOCKOPT, fd as u64, SOL_SOCKET, SO_ERROR, (&raw mut so_err) as usize as u64, (&raw mut slen) as usize as u64, 0) };
                        unsafe { free_op(s, oi); }
                        if so_err != 0 {
                            unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); complete_inline(gov, map_linux_errno(so_err as u32), 0, 0); }
                        } else {
                            match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
                                Some(tok) => unsafe { complete_inline(gov, 0, arg_u32 as u64, tok); },
                                None => unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); complete_inline(gov, ERROR_NOMEM, 0, 0); },
                            }
                        }
                    } else if kind == OP_DNS_LOOKUP {
                        let mut resp = [0u8; 512];
                        let rn = unsafe { __srk_host_syscall3(NR_READ, fd as u64, resp.as_mut_ptr() as usize as u64, 512) };
                        unsafe { let _ = __srk_host_syscall1(NR_CLOSE, fd as u64); free_op(s, oi); }
                        if rn >= 12 {
                            let total = unsafe { parse_dns_a_response(resp.as_ptr(), rn as usize, buf, len) };
                            if total > 0 { unsafe { complete_inline(gov, 0, 0, total as u64); } }
                            else { unsafe { complete_inline(gov, ERROR_NOENT, 0, 0); } }
                        } else {
                            unsafe { complete_inline(gov, ERROR_NOENT, 0, 0); }
                        }
                    } else if kind == OP_WATCH_READ {
                        let mut raw = [0u8; 4096];
                        let rn = unsafe { __srk_host_syscall3(NR_READ, fd as u64, raw.as_mut_ptr() as usize as u64, 4096) };
                        if sys_errno(rn) != 11 {
                            unsafe { free_op(s, oi); }
                            if rn <= 0 || len < 16 {
                                unsafe { complete_inline(gov, ERROR_IO, 0, 0); }
                            } else {
                                let total = rn as usize;
                                let mut pos = 0usize;
                                let mut out_pos = 0usize;
                                while pos.wrapping_add(16) <= total {
                                    let mask = unsafe { *(raw.as_ptr().add(pos + 4) as *const u32) };
                                    let cookie = unsafe { *(raw.as_ptr().add(pos + 8) as *const u32) };
                                    let nfield = unsafe { *(raw.as_ptr().add(pos + 12) as *const u32) } as usize;
                                    let rec_end = pos.wrapping_add(16).wrapping_add(nfield);
                                    if rec_end > total { break; }
                                    let mut ev_flags: u32 = 0;
                                    if (mask & 0x0000_0100) != 0 { ev_flags |= 1 << 0; }
                                    if (mask & 0x0000_0002) != 0 || (mask & 0x0000_0008) != 0 { ev_flags |= 1 << 1; }
                                    if (mask & 0x0000_0200) != 0 { ev_flags |= 1 << 2; }
                                    if (mask & 0x0000_0040) != 0 { ev_flags |= 1 << 3; }
                                    if (mask & 0x0000_0080) != 0 { ev_flags |= 1 << 4; }
                                    if (mask & 0x0000_0004) != 0 { ev_flags |= 1 << 5; }
                                    if (mask & 0x4000_0000) != 0 { ev_flags |= 1 << 6; }
                                    if (mask & 0x0000_4000) != 0 { ev_flags |= 1 << 31; }
                                    if ev_flags == 0 { ev_flags = 1 << 31; }
                                    let name_ptr = unsafe { raw.as_ptr().add(pos + 16) };
                                    let mut plen = 0usize;
                                    while plen < nfield && unsafe { *name_ptr.add(plen) } != 0 { plen += 1; }
                                    let need = (16usize.wrapping_add(plen).wrapping_add(3)) & !3usize;
                                    if out_pos.wrapping_add(need) > len { break; }
                                    unsafe {
                                        *(buf.add(out_pos) as *mut u32) = ev_flags;
                                        *(buf.add(out_pos + 4) as *mut u32) = cookie;
                                        *(buf.add(out_pos + 8) as *mut u32) = plen as u32;
                                        *(buf.add(out_pos + 12) as *mut u32) = 0;
                                        let mut k = 0usize;
                                        while k < plen { *buf.add(out_pos + 16 + k) = *name_ptr.add(k); k += 1; }
                                        while 16 + k < need { *buf.add(out_pos + 16 + k) = 0; k += 1; }
                                    }
                                    out_pos = out_pos.wrapping_add(need);
                                    pos = rec_end;
                                }
                                if out_pos == 0 {
                                    unsafe {
                                        *(buf as *mut u32) = 1u32 << 31;
                                        *(buf.add(4) as *mut u32) = 0;
                                        *(buf.add(8) as *mut u32) = 0;
                                        *(buf.add(12) as *mut u32) = 0;
                                        complete_inline(gov, 0, 0, 16);
                                    }
                                } else {
                                    unsafe { complete_inline(gov, 0, 0, out_pos as u64); }
                                }
                            }
                        }
                    }
                    }
                }
            }
        }
        unsafe {
            __srk_dmb();
            ptr::write_volatile((*u).cq_head, cq_h);
        }
        // Cancel any unfired POLL_ADD SQEs so they don't accumulate in the kernel ring.
        let mut cancel_n: u32 = 0;
        let mut fi = 0usize;
        while fi < poll_submitted {
            if poll_fired[fi] == 0 {
                let mut rsqe = empty_sqe();
                rsqe.opcode = IORING_OP_POLL_REMOVE;
                rsqe.addr = poll_uds[fi];
                rsqe.user_data = URING_TAG_TIMEOUT;
                if unsafe { uring_push_sqe(u, rsqe) } {
                    cancel_n += 1;
                }
            }
            fi += 1;
        }
        if cancel_n > 0 {
            let to_sub_c = unsafe { (*u).sq_pending };
            unsafe { (*u).sq_pending = 0; }
            let _ = unsafe { uring_enter(u, to_sub_c, 0, 0, 0, 0) };
        }
        let after = monotonic_ns();
        i = 0;
        while i < MAX_OPS {
            if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].kind == OP_TIMER } {
                let dl = unsafe { (*s).ops[i].deadline_ns };
                if after >= dl {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    unsafe { free_op(s, i); complete_inline(gov, 0, 0, 0); }
                }
            }
            i = i.wrapping_add(1);
        }
        return;
    }

    if fired_any || (pfd_count == 0 && !has_min_wait) {
        return;
    }

    let ts = Timespec {
        sec: (min_wait_ns / 1_000_000_000) as i64,
        nsec: (min_wait_ns % 1_000_000_000) as i64,
    };
    let ts_ptr = if has_min_wait {
        (&raw const ts) as usize as u64
    } else {
        0
    };
    let p_res = unsafe {
        __srk_host_syscall4(
            NR_PPOLL,
            if pfd_count > 0 { pfds as usize as u64 } else { 0 },
            pfd_count as u64,
            ts_ptr,
            0,
        )
    };

    if p_res > 0 {
        let mut pi = 0usize;
        while pi < pfd_count {
            let rev = unsafe { (*pfds.add(pi)).revents };
            if (rev & (POLLIN | POLLOUT | POLLERR | POLLHUP)) != 0 {
                let oi = unsafe { *pfd_op_idx.add(pi) };
                if oi == usize::MAX {
                    // Drain signalfd and dispatch each received signal to its matching waiter.
                    let sfd = unsafe { (*s).signal_fd };
                    loop {
                        let mut sinfo = [0u8; 128];
                        let sr = unsafe {
                            __srk_host_syscall3(NR_READ, sfd as u64, sinfo.as_mut_ptr() as usize as u64, 128)
                        };
                        if sr < 4 {
                            break;
                        }
                        let got_sig = unsafe { *(sinfo.as_ptr() as *const u32) };
                        let mut si = 0usize;
                        while si < MAX_OPS {
                            if unsafe { (*s).ops[si].used != 0 && (*s).ops[si].kind == OP_SIGNAL_WAIT && (*s).ops[si].arg_u32 == got_sig } {
                                let gov = unsafe { (*s).ops[si].guest_ov };
                                unsafe {
                                    free_op(s, si);
                                    complete_inline(gov, 0, 0, 0);
                                }
                                break;
                            }
                            si = si.wrapping_add(1);
                        }
                    }
                    pi = pi.wrapping_add(1);
                    continue;
                }
                if unsafe { (*s).ops[oi].used } != 0 {
                    let kind = unsafe { (*s).ops[oi].kind };
                    let fd = unsafe { (*s).ops[oi].fd };
                    let buf = unsafe { (*s).ops[oi].buf };
                    let len = unsafe { (*s).ops[oi].len };
                    let arg_u32 = unsafe { (*s).ops[oi].arg_u32 };
                    let gov = unsafe { (*s).ops[oi].guest_ov };
                    if kind == OP_READ_FD || kind == OP_WRITE_FD {
                        let io_res = if kind == OP_READ_FD {
                            unsafe { __srk_host_syscall3(NR_READ, fd as u64, buf as usize as u64, len as u64) }
                        } else if arg_u32 != 0 {
                            unsafe { __srk_host_syscall6(NR_SENDTO, fd as u64, buf as usize as u64, len as u64, MSG_NOSIGNAL, 0, 0) }
                        } else {
                            unsafe { __srk_host_syscall3(NR_WRITE, fd as u64, buf as usize as u64, len as u64) }
                        };
                        let e = sys_errno(io_res);
                        if e == 11 {
                            // Spurious wakeup / EAGAIN: keep pending.
                        } else {
                            unsafe { free_op(s, oi); }
                            if e != 0 {
                                unsafe { complete_inline(gov, map_linux_errno(e), 0, 0); }
                            } else {
                                unsafe { complete_inline(gov, 0, 0, io_res as u64); }
                            }
                        }
                    } else if kind == OP_ACCEPT {
                        let ares = unsafe {
                            __srk_host_syscall4(NR_ACCEPT4, fd as u64, 0, 0, (O_NONBLOCK | O_CLOEXEC) as u64)
                        };
                        let ae = sys_errno(ares);
                        if ae != 11 {
                            unsafe { free_op(s, oi); }
                            if ae != 0 {
                                unsafe { complete_inline(gov, map_linux_errno(ae), 0, 0); }
                            } else {
                                let cfd = ares as i32;
                                match unsafe { alloc_handle(s, cfd, HANDLE_SOCKET) } {
                                    Some(tok) => unsafe { complete_inline(gov, 0, 0, tok); },
                                    None => unsafe {
                                        let _ = __srk_host_syscall1(NR_CLOSE, cfd as u64);
                                        complete_inline(gov, ERROR_NOMEM, 0, 0);
                                    },
                                }
                            }
                        }
                    } else if kind == OP_NET_CONNECT {
                        let mut so_err: i32 = 0;
                        let mut slen: u32 = 4;
                        let _ = unsafe {
                            __srk_host_syscall6(
                                NR_GETSOCKOPT,
                                fd as u64,
                                SOL_SOCKET,
                                SO_ERROR,
                                (&raw mut so_err) as usize as u64,
                                (&raw mut slen) as usize as u64,
                                0,
                            )
                        };
                        unsafe { free_op(s, oi); }
                        if so_err != 0 {
                            unsafe {
                                let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                                complete_inline(gov, map_linux_errno(so_err as u32), 0, 0);
                            }
                        } else {
                            match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
                                Some(tok) => unsafe { complete_inline(gov, 0, arg_u32 as u64, tok); },
                                None => unsafe {
                                    let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                                    complete_inline(gov, ERROR_NOMEM, 0, 0);
                                },
                            }
                        }
                    } else if kind == OP_DNS_LOOKUP {
                        let mut resp = [0u8; 512];
                        let rn = unsafe {
                            __srk_host_syscall3(NR_READ, fd as u64, resp.as_mut_ptr() as usize as u64, 512)
                        };
                        unsafe {
                            let _ = __srk_host_syscall1(NR_CLOSE, fd as u64);
                            free_op(s, oi);
                        }
                        if rn >= 12 {
                            let total = unsafe { parse_dns_a_response(resp.as_ptr(), rn as usize, buf, len) };
                            if total > 0 {
                                unsafe { complete_inline(gov, 0, 0, total as u64); }
                            } else {
                                unsafe { complete_inline(gov, ERROR_NOENT, 0, 0); }
                            }
                        } else {
                            unsafe { complete_inline(gov, ERROR_NOENT, 0, 0); }
                        }
                    } else if kind == OP_WATCH_READ {
                        let mut raw = [0u8; 4096];
                        let rn = unsafe {
                            __srk_host_syscall3(NR_READ, fd as u64, raw.as_mut_ptr() as usize as u64, 4096)
                        };
                        let re = sys_errno(rn);
                        if re == 11 {
                            pi = pi.wrapping_add(1);
                            continue;
                        }
                        unsafe { free_op(s, oi); }
                        if rn <= 0 || len < 16 {
                            unsafe { complete_inline(gov, ERROR_IO, 0, 0); }
                        } else {
                            let total = rn as usize;
                            let mut pos = 0usize;
                            let mut out_pos = 0usize;
                            while pos.wrapping_add(16) <= total {
                                let mask = unsafe { *(raw.as_ptr().add(pos + 4) as *const u32) };
                                let cookie = unsafe { *(raw.as_ptr().add(pos + 8) as *const u32) };
                                let nfield = unsafe { *(raw.as_ptr().add(pos + 12) as *const u32) } as usize;
                                let rec_end = pos.wrapping_add(16).wrapping_add(nfield);
                                if rec_end > total {
                                    break;
                                }
                                let mut ev_flags: u32 = 0;
                                if (mask & 0x0000_0100) != 0 { ev_flags |= 1 << 0; } // IN_CREATE
                                if (mask & 0x0000_0002) != 0 || (mask & 0x0000_0008) != 0 { ev_flags |= 1 << 1; } // IN_MODIFY | IN_CLOSE_WRITE
                                if (mask & 0x0000_0200) != 0 { ev_flags |= 1 << 2; } // IN_DELETE
                                if (mask & 0x0000_0040) != 0 { ev_flags |= 1 << 3; } // IN_MOVED_FROM
                                if (mask & 0x0000_0080) != 0 { ev_flags |= 1 << 4; } // IN_MOVED_TO
                                if (mask & 0x0000_0004) != 0 { ev_flags |= 1 << 5; } // IN_ATTRIB
                                if (mask & 0x4000_0000) != 0 { ev_flags |= 1 << 6; } // IN_ISDIR
                                if (mask & 0x0000_4000) != 0 { ev_flags |= 1 << 31; } // IN_Q_OVERFLOW -> RESCAN
                                if ev_flags == 0 {
                                    ev_flags = 1 << 31;
                                }
                                let name_ptr = unsafe { raw.as_ptr().add(pos + 16) };
                                let mut plen = 0usize;
                                while plen < nfield && unsafe { *name_ptr.add(plen) } != 0 {
                                    plen = plen.wrapping_add(1);
                                }
                                let need = (16usize.wrapping_add(plen).wrapping_add(3)) & !3usize;
                                if out_pos.wrapping_add(need) > len {
                                    break;
                                }
                                unsafe {
                                    *(buf.add(out_pos) as *mut u32) = ev_flags;
                                    *(buf.add(out_pos + 4) as *mut u32) = cookie;
                                    *(buf.add(out_pos + 8) as *mut u32) = plen as u32;
                                    *(buf.add(out_pos + 12) as *mut u32) = 0;
                                    let mut k = 0usize;
                                    while k < plen {
                                        *buf.add(out_pos + 16 + k) = *name_ptr.add(k);
                                        k = k.wrapping_add(1);
                                    }
                                    while 16 + k < need {
                                        *buf.add(out_pos + 16 + k) = 0;
                                        k = k.wrapping_add(1);
                                    }
                                }
                                out_pos = out_pos.wrapping_add(need);
                                pos = rec_end;
                            }
                            if out_pos == 0 {
                                unsafe {
                                    *(buf as *mut u32) = 1u32 << 31; // WATCH_EVENT_RESCAN
                                    *(buf.add(4) as *mut u32) = 0;
                                    *(buf.add(8) as *mut u32) = 0;
                                    *(buf.add(12) as *mut u32) = 0;
                                    complete_inline(gov, 0, 0, 16);
                                }
                            } else {
                                unsafe { complete_inline(gov, 0, 0, out_pos as u64); }
                            }
                        }
                    }
                }
            }
            pi = pi.wrapping_add(1);
        }
    }

    let after = monotonic_ns();
    i = 0;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].kind == OP_TIMER } {
            let dl = unsafe { (*s).ops[i].deadline_ns };
            if after >= dl {
                let gov = unsafe { (*s).ops[i].guest_ov };
                unsafe {
                    free_op(s, i);
                    complete_inline(gov, 0, 0, 0);
                }
            }
        }
        i = i.wrapping_add(1);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn unix_platform_entry() -> i32 {
    let s = unsafe { state_ptr() };
    let host = unsafe { *host_ptr() };
    unsafe {
        (*s).host = host;
        (*s).next_token = 3;
        (*s).pending_count = 0;
        (*s).exited = 0;
        (*s).signal_fd = -1;
        (*s).signal_mask = 0;
        (*s).has_saved_termios = 0;
        uring_init(&raw mut (*s).uring, 256);
        let mut i = 0usize;
        while i < MAX_HANDLES {
            (*s).handles[i].used = 0;
            (*s).handles[i].fd = -1;
            (*s).handles[i].watch_fd = -1;
            i = i.wrapping_add(1);
        }
        i = 0;
        while i < MAX_OPS {
            (*s).ops[i].used = 0;
            (*s).ops[i].kind = OP_NONE;
            i = i.wrapping_add(1);
        }
    }

    if host.runtime_slice.is_null()
        || host.runtime_slice_size == 0
        || host.wasm_bytes.is_null()
        || host.wasm_len == 0
    {
        return 12;
    }

    let code_aligned = page_align(host.runtime_slice_size);
    let total_size = PREFIX_ABI_OFFSET.wrapping_add(code_aligned);
    let mem_base = abi_alloc_mem(total_size, 4096, MEM_READWRITE);
    if mem_base.is_null() {
        return 13;
    }

    let table = mem_base as *mut PalAbiTable;
    unsafe {
        *table = PalAbiTable {
            wasm_bytes: host.wasm_bytes,
            wasm_len: host.wasm_len,
            kwemu_bytes: host.kwemu_bytes,
            kwemu_len: host.kwemu_len,
            alloc_mem: abi_alloc_mem,
            protect_mem: abi_protect_mem,
            free_mem: abi_free_mem,
            flush_icache: abi_flush_icache,
            host_panic: abi_host_panic,
            rusticated_debug: abi_rusticated_debug,
            process_exit: abi_process_exit,
            get_time: abi_get_time,
            get_random: abi_get_random,
            get_args: abi_get_args,
            get_env: abi_get_env,
            get_cwd: abi_get_cwd,
            set_cwd: abi_set_cwd,
            get_platform_info: abi_get_platform_info,
            timer_set: abi_timer_set,
            cancel: abi_cancel,
            read: abi_read,
            write: abi_write,
            seek: abi_seek,
            handle_truncate: abi_handle_truncate,
            handle_close: abi_handle_close,
            path_open: abi_path_open,
            dir_read: abi_dir_read,
            path_stat: abi_path_stat,
            path_link: abi_path_link,
            path_symlink: abi_path_symlink,
            path_readlink: abi_path_readlink,
            path_chmod: abi_path_chmod,
            path_set_times: abi_path_set_times,
            path_remove: abi_path_remove,
            path_mkdir: abi_path_mkdir,
            path_rename: abi_path_rename,
            net_open: abi_net_open,
            net_accept: abi_net_accept,
            net_lookup: abi_net_lookup,
            net_cert_verify: abi_unsup_ov_2p,
            process_spawn: abi_process_spawn,
            process_pipe: abi_process_pipe,
            process_wait: abi_process_wait,
            process_signal: abi_process_signal,
            signal_wait: abi_signal_wait,
            tty_set_mode: abi_tty_set_mode,
            tty_get_size: abi_tty_get_size,
            tty_set_size: abi_tty_set_size,
            fd_isatty: abi_fd_isatty,
            system_info_wait: abi_system_info_wait,
            watch_read: abi_watch_read,
            node_bytes: host.node_bytes,
            node_len: host.node_len,
        };
    }

    let code_ptr = unsafe { mem_base.add(PREFIX_ABI_OFFSET) };
    let mut i: usize = 0;
    while i < host.runtime_slice_size {
        unsafe {
            *code_ptr.add(i) = *host.runtime_slice.add(i);
        }
        i = i.wrapping_add(1);
    }
    if abi_protect_mem(code_ptr, code_aligned, MEM_CODE_EXEC_RX) != 0 {
        return 14;
    }
    abi_flush_icache(code_ptr, host.runtime_slice_size);

    let runtime_entry: extern "C" fn() = unsafe { core::mem::transmute(code_ptr) };

    loop {
        runtime_entry();
        if unsafe { (*s).exited } != 0 {
            break;
        }
        if unsafe { (*s).pending_count } == 0 {
            break;
        }
        unsafe { poll_pending_ops(s); }
    }
    0
}
