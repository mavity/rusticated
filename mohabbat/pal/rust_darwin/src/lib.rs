//! Relocation-free `no_std` Darwin (macOS) PAL compiled via host-native SRK+AOT
//! (`-Z codegen-backend=rustc_codegen_srk -C llvm-args=--emit-flat-pic`).
//!
//! Mirrors `mohabbat/pal/unix/platform_darwin.zig` and `mohabbat/pal/abi/guest.zig`
//! with zero `.data.rel.ro` / `.rela.dyn` fixups, resolving `libSystem.B.dylib`
//! via `UnixPlatformHost.load_library` / `get_proc_address`.

#![no_std]
#![no_main]

use core::ptr;

const PREFIX_ABI_OFFSET: usize = 0x20000;
const PREFIX_GLOBALS_OFFSET: usize = 0x10000;

const FLAG_COMPLETED: u32 = 1 << 0;
const READ_FLAG_POSITIONAL: u32 = 1 << 24;
const WRITE_FLAG_POSITIONAL: u32 = 1 << 25;

#[allow(dead_code)]
const MEM_READWRITE: u32 = 1;
#[allow(dead_code)]
const MEM_CODE_JIT_RW: u32 = 2;
const MEM_CODE_EXEC_RX: u32 = 3;
const MEM_RESERVE_ONLY: u32 = 4;

const ERROR_ACCES: u32 = 2;
const ERROR_AGAIN: u32 = 6;
const ERROR_BADF: u32 = 8;
const ERROR_CANCELED: u32 = 11;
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

const OS_KIND_DARWIN: u16 = 3;
#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const CPU_TYPE_CUR: u16 = 1;
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const CPU_TYPE_CUR: u16 = 2;

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const BUILD_PLATFORM: &[u8] = b"darwin-amd64";
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const BUILD_PLATFORM: &[u8] = b"darwin-arm64";

const AF_INET: i32 = 2;
const AF_INET6_DARWIN: i32 = 30;
const SOCK_STREAM: i32 = 1;
const SOCK_DGRAM: i32 = 2;
const IPPROTO_TCP: i32 = 6;
const IPPROTO_UDP: i32 = 17;
const SOL_SOCKET: i32 = 0xffff;
const SO_REUSEADDR: i32 = 0x0004;
const SO_ERROR: i32 = 0x1007;
const SO_NOSIGPIPE: i32 = 0x1022;

const OPEN_FLAG_CREATE: u32 = 0x40;
const OPEN_FLAG_EXCL: u32 = 0x80;
const OPEN_FLAG_TRUNC: u32 = 0x200;
const OPEN_FLAG_APPEND: u32 = 0x400;
const OPEN_FLAG_DIRECTORY: u32 = 0x2000;
const PATH_REMOVE_FLAG_DIR: u32 = 1 << 0;

// Darwin `open()` flags.
const DARWIN_O_RDONLY: i32 = 0x0000;
const DARWIN_O_WRONLY: i32 = 0x0001;
const DARWIN_O_RDWR: i32 = 0x0002;
const DARWIN_O_APPEND: i32 = 0x0008;
const DARWIN_O_CREAT: i32 = 0x0200;
const DARWIN_O_TRUNC: i32 = 0x0400;
const DARWIN_O_EXCL: i32 = 0x0800;
const DARWIN_O_DIRECTORY: i32 = 0x100000;

// Darwin `mmap()` / `mprotect()` constants.
const PROT_NONE: i32 = 0;
const PROT_READ: i32 = 1;
const PROT_WRITE: i32 = 2;
const PROT_EXEC: i32 = 4;
const MAP_PRIVATE: i32 = 0x0002;
const MAP_ANON: i32 = 0x1000;
const MAP_JIT: i32 = 0x0800;
const RTLD_LAZY: i32 = 1;

const CLOCK_REALTIME: i32 = 0;
const CLOCK_MONOTONIC: i32 = 6;

const MAX_HANDLES: usize = 256;
const MAX_OPS: usize = 256;
const OP_NONE: u8 = 0;
const OP_TIMER: u8 = 1;
const OP_WAIT_PROC: u8 = 2;
const OP_READ_FD: u8 = 3;
const OP_WRITE_FD: u8 = 4;
const OP_ACCEPT: u8 = 5;
const OP_NET_CONNECT: u8 = 6;
const OP_SIGNAL_WAIT: u8 = 7;
const OP_WATCH: u8 = 8;
const OP_SYSTEM_INFO_WAIT: u8 = 9;

const EVFILT_READ: i16 = -1;
const EVFILT_WRITE: i16 = -2;
const EVFILT_VNODE: i16 = -4;
const EVFILT_SIGNAL: i16 = -6;
const EV_ADD: u16 = 0x0001;
const EV_DELETE: u16 = 0x0002;
const EV_ENABLE: u16 = 0x0004;
const EV_ONESHOT: u16 = 0x0010;
const NOTE_VNODE_ALL: u32 = 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0020; // DELETE|WRITE|EXTEND|ATTRIB|RENAME
const AT_FDCWD_DARWIN: i32 = -2;
const AT_SYMLINK_NOFOLLOW_DARWIN: i32 = 0x0020;
const PATH_SET_TIMES_FLAG_NOFOLLOW: u32 = 1 << 4;
const TIOCGWINSZ_DARWIN: usize = 0x4008_7468;
const TIOCSWINSZ_DARWIN: usize = 0x8008_7467;
const WNOHANG: i32 = 1;
const F_GETFL: i32 = 3;
const F_SETFL: i32 = 4;
const DARWIN_O_NONBLOCK: i32 = 0x0004;
const DARWIN_EAGAIN: i32 = 35;
const DARWIN_EINPROGRESS: i32 = 36;

const STAT_KIND_UNKNOWN: u32 = 0;
const STAT_KIND_FILE: u32 = 1;
const STAT_KIND_DIR: u32 = 2;
const STAT_KIND_SYMLINK: u32 = 3;
const STAT_KIND_CHAR: u32 = 4;
const STAT_KIND_FIFO: u32 = 5;
const STAT_KIND_SOCKET: u32 = 6;

const PATH_STAT_FLAG_NOFOLLOW: u32 = 1 << 0;

const HANDLE_FILE: u8 = 1;
const HANDLE_DIR: u8 = 2;
const HANDLE_PIPE: u8 = 3;
const HANDLE_SOCKET: u8 = 4;
const HANDLE_PROC: u8 = 5;

unsafe extern "C" {
    fn __srk_blob_origin() -> *mut u8;
    fn __srk_dmb();
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}

pub type DlHandle = *mut u8;
pub type LoadLibraryFn = extern "C" fn(*const u8, i32) -> DlHandle;
pub type GetProcAddressFn = extern "C" fn(DlHandle, *const u8) -> *const u8;
pub type HostAllocFn = extern "C" fn(usize) -> *mut u8;
pub type HostFreeFn = extern "C" fn(*mut u8, usize);
pub type FlushCacheFn = extern "C" fn(*const u8, usize);
pub type SetJitWpFn = extern "C" fn(i32);

pub type MmapFn = extern "C" fn(*mut u8, usize, i32, i32, i32, i64) -> *mut u8;
pub type MprotectFn = extern "C" fn(*mut u8, usize, i32) -> i32;
pub type MunmapFn = extern "C" fn(*mut u8, usize) -> i32;
pub type ReadFn = extern "C" fn(i32, *mut u8, usize) -> isize;
pub type WriteFn = extern "C" fn(i32, *const u8, usize) -> isize;
pub type PreadFn = extern "C" fn(i32, *mut u8, usize, i64) -> isize;
pub type PwriteFn = extern "C" fn(i32, *const u8, usize, i64) -> isize;
pub type OpenFn = extern "C" fn(*const u8, i32, u32) -> i32;
pub type LseekFn = extern "C" fn(i32, i64, i32) -> i64;
pub type FtruncateFn = extern "C" fn(i32, i64) -> i32;
pub type CloseFn = extern "C" fn(i32) -> i32;
pub type MkdirFn = extern "C" fn(*const u8, u32) -> i32;
pub type UnlinkFn = extern "C" fn(*const u8) -> i32;
pub type RmdirFn = extern "C" fn(*const u8) -> i32;
pub type RenameFn = extern "C" fn(*const u8, *const u8) -> i32;
pub type LinkFn = extern "C" fn(*const u8, *const u8) -> i32;
pub type SymlinkFn = extern "C" fn(*const u8, *const u8) -> i32;
pub type ReadlinkFn = extern "C" fn(*const u8, *mut u8, usize) -> isize;
pub type ChmodFn = extern "C" fn(*const u8, u32) -> i32;
pub type GetcwdFn = extern "C" fn(*mut u8, usize) -> *mut u8;
pub type ChdirFn = extern "C" fn(*const u8) -> i32;
pub type PipeFn = extern "C" fn(*mut i32) -> i32;
pub type IsattyFn = extern "C" fn(i32) -> i32;
pub type ClockGettimeFn = extern "C" fn(i32, *mut Timespec) -> i32;
pub type Arc4RandomBufFn = extern "C" fn(*mut u8, usize);
pub type PollFn = extern "C" fn(*mut u8, u32, i32) -> i32;
pub type ExitFn = extern "C" fn(i32) -> !;
pub type ErrnoPtrFn = extern "C" fn() -> *const i32;
pub type SocketFn = extern "C" fn(i32, i32, i32) -> i32;
pub type SetSockOptFn = extern "C" fn(i32, i32, i32, *const u8, u32) -> i32;
pub type GetSockOptFn = extern "C" fn(i32, i32, i32, *mut u8, *mut u32) -> i32;
pub type BindFn = extern "C" fn(i32, *const u8, u32) -> i32;
pub type ListenFn = extern "C" fn(i32, i32) -> i32;
pub type GetSockNameFn = extern "C" fn(i32, *mut u8, *mut u32) -> i32;
pub type ConnectFn = extern "C" fn(i32, *const u8, u32) -> i32;
pub type AcceptFn = extern "C" fn(i32, *mut u8, *mut u32) -> i32;
pub type StatFn = extern "C" fn(*const u8, *mut DarwinStat) -> i32;
pub type FdOpenDirFn = extern "C" fn(i32) -> *mut u8;
pub type ReadDirFn = extern "C" fn(*mut u8) -> *const DarwinDirent;
pub type CloseDirFn = extern "C" fn(*mut u8) -> i32;
pub type PosixSpawnpFn = extern "C" fn(*mut i32, *const u8, *const u8, *const u8, *const *const u8, *const *const u8) -> i32;
pub type WaitpidFn = extern "C" fn(i32, *mut i32, i32) -> i32;
pub type KillFn = extern "C" fn(i32, i32) -> i32;
pub type KqueueFn = extern "C" fn() -> i32;
pub type KeventFn = extern "C" fn(i32, *const u8, i32, *mut u8, i32, *const Timespec) -> i32;
pub type FcntlFn = extern "C" fn(i32, i32, i32) -> i32;
pub type UtimensatFn = extern "C" fn(i32, *const u8, *const Timespec, i32) -> i32;
pub type SignalFn = extern "C" fn(i32, usize) -> usize;
pub type IoctlFn = extern "C" fn(i32, usize, *mut u8) -> i32;
pub type TcgetattrFn = extern "C" fn(i32, *mut u8) -> i32;
pub type TcsetattrFn = extern "C" fn(i32, i32, *const u8) -> i32;
pub type SpawnFaInitFn = extern "C" fn(*mut *mut u8) -> i32;
pub type SpawnFaDestroyFn = extern "C" fn(*mut *mut u8) -> i32;
pub type SpawnFaAddDup2Fn = extern "C" fn(*mut *mut u8, i32, i32) -> i32;
pub type SpawnFaAddCloseFn = extern "C" fn(*mut *mut u8, i32) -> i32;
pub type SpawnFaAddChdirFn = extern "C" fn(*mut *mut u8, *const u8) -> i32;
pub type NsGetEnvironFn = extern "C" fn() -> *const *const *const u8;
pub type GetAddrInfoFn = extern "C" fn(*const u8, *const u8, *const u8, *mut *mut u8) -> i32;
pub type FreeAddrInfoFn = extern "C" fn(*mut u8);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Kevent {
    pub ident: usize,
    pub filter: i16,
    pub flags: u16,
    pub fflags: u32,
    pub data: isize,
    pub udata: usize,
}

const _: () = assert!(core::mem::size_of::<Kevent>() == 32);

#[repr(C)]
pub struct DarwinStat {
    pub st_dev: i32,
    pub st_mode: u16,
    pub st_nlink: u16,
    pub st_ino: u64,
    pub st_uid: u32,
    pub st_gid: u32,
    pub st_rdev: i32,
    pub _pad0: i32,
    pub atime_sec: i64,
    pub atime_nsec: i64,
    pub mtime_sec: i64,
    pub mtime_nsec: i64,
    pub ctime_sec: i64,
    pub ctime_nsec: i64,
    pub btime_sec: i64,
    pub btime_nsec: i64,
    pub st_size: i64,
    pub st_blocks: i64,
    pub st_blksize: i32,
    pub st_flags: u32,
    pub st_gen: u32,
    pub st_lspare: i32,
    pub st_qspare: [i64; 2],
}

#[repr(C)]
pub struct DarwinDirent {
    pub d_ino: u64,
    pub d_seekoff: u64,
    pub d_reclen: u16,
    pub d_namlen: u16,
    pub d_type: u8,
    pub d_name: [u8; 256],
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

#[repr(C)]
pub struct ProcessSpawnOverlapped {
    pub header: Overlapped,
    pub child_handle: u64,
    pub pty_handle: u64,
    pub in_handle: u64,
    pub out_handle: u64,
    pub err_handle: u64,
}

#[repr(C)]
pub struct DarwinSockAddrIn {
    pub len: u8,
    pub family: u8,
    pub port_be: u16,
    pub addr: [u8; 4],
    pub zero: [u8; 8],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct UnixPlatformHost {
    pub load_library: Option<LoadLibraryFn>,
    pub get_proc_address: Option<GetProcAddressFn>,
    pub alloc: Option<HostAllocFn>,
    pub free: Option<HostFreeFn>,
    pub flush_cache: Option<FlushCacheFn>,
    pub set_jit_write_protect: Option<SetJitWpFn>,
    pub runtime_slice: *const u8,
    pub runtime_slice_size: usize,
    pub argv: *const *const u8,
    pub argc: usize,
    pub wasm_bytes: *const u8,
    pub wasm_len: usize,
    pub kwemu_bytes: *const u8,
    pub kwemu_len: usize,
    pub node_bytes: *const u8,
    pub node_len: usize,
}

#[repr(C)]
pub struct Timespec {
    pub sec: i64,
    pub nsec: i64,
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
    dir_ptr: *mut u8,
    fd: i32,
    used: u8,
    kind: u8,
    _pad: [u8; 2],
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
    _pad: [u8; 6],
}

#[repr(C)]
struct PalState {
    host: UnixPlatformHost,
    libsystem: DlHandle,
    p_mmap: *const u8,
    p_mprotect: *const u8,
    p_munmap: *const u8,
    p_read: *const u8,
    p_write: *const u8,
    p_pread: *const u8,
    p_pwrite: *const u8,
    p_open: *const u8,
    p_lseek: *const u8,
    p_ftruncate: *const u8,
    p_close: *const u8,
    p_mkdir: *const u8,
    p_unlink: *const u8,
    p_rmdir: *const u8,
    p_rename: *const u8,
    p_link: *const u8,
    p_symlink: *const u8,
    p_readlink: *const u8,
    p_chmod: *const u8,
    p_getcwd: *const u8,
    p_chdir: *const u8,
    p_pipe: *const u8,
    p_isatty: *const u8,
    p_clock_gettime: *const u8,
    p_arc4random_buf: *const u8,
    p_poll: *const u8,
    p_exit: *const u8,
    p_errno: *const u8,
    p_socket: *const u8,
    p_setsockopt: *const u8,
    p_getsockopt: *const u8,
    p_bind: *const u8,
    p_listen: *const u8,
    p_getsockname: *const u8,
    p_connect: *const u8,
    p_accept: *const u8,
    p_stat: *const u8,
    p_lstat: *const u8,
    p_fdopendir: *const u8,
    p_readdir: *const u8,
    p_closedir: *const u8,
    p_posix_spawnp: *const u8,
    p_waitpid: *const u8,
    p_kill: *const u8,
    p_kevent: *const u8,
    p_fcntl: *const u8,
    p_utimensat: *const u8,
    p_signal: *const u8,
    p_ioctl: *const u8,
    p_tcgetattr: *const u8,
    p_tcsetattr: *const u8,
    p_fa_init: *const u8,
    p_fa_destroy: *const u8,
    p_fa_dup2: *const u8,
    p_fa_close: *const u8,
    p_fa_chdir: *const u8,
    p_ns_get_environ: *const u8,
    p_getaddrinfo: *const u8,
    p_freeaddrinfo: *const u8,
    kq_fd: i32,
    has_saved_termios: u32,
    saved_termios: [u8; 72],
    has_system_info_hash: u32,
    system_info_version: u32,
    system_info_hash: u64,
    next_token: u64,
    pending_count: usize,
    exited: u32,
    _pad: u32,
    handles: [HandleEntry; MAX_HANDLES],
    ops: [PendingOp; MAX_OPS],
}

const _: () = assert!(core::mem::size_of::<PalState>() <= PREFIX_GLOBALS_OFFSET);

#[inline(always)]
fn page_align(n: usize) -> usize {
    (n.wrapping_add(16383)) & !16383usize // Apple Silicon 16 KB page alignment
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

fn map_darwin_errno(e: i32) -> u32 {
    if e == 0 {
        0
    } else if e == 1 {
        ERROR_PERM
    } else if e == 2 {
        ERROR_NOENT
    } else if e == 9 {
        ERROR_BADF
    } else if e == 12 {
        ERROR_NOMEM
    } else if e == 13 {
        ERROR_ACCES
    } else if e == 17 {
        ERROR_EXIST
    } else if e == 20 {
        ERROR_NOTDIR
    } else if e == 21 {
        ERROR_ISDIR
    } else if e == 22 {
        ERROR_INVALID
    } else if e == 32 {
        ERROR_PIPE
    } else if e == 35 {
        ERROR_AGAIN
    } else {
        ERROR_IO
    }
}

unsafe fn last_errno(s: *mut PalState) -> u32 {
    let raw = unsafe { (*s).p_errno };
    if raw.is_null() {
        return ERROR_IO;
    }
    let f: ErrnoPtrFn = unsafe { core::mem::transmute(raw) };
    let p = f();
    if p.is_null() {
        ERROR_IO
    } else {
        map_darwin_errno(unsafe { *p })
    }
}

unsafe fn monotonic_ns(s: *mut PalState) -> u64 {
    let raw = unsafe { (*s).p_clock_gettime };
    if raw.is_null() {
        return 0;
    }
    let f: ClockGettimeFn = unsafe { core::mem::transmute(raw) };
    let mut ts = Timespec { sec: 0, nsec: 0 };
    if f(CLOCK_MONOTONIC, &raw mut ts) != 0 {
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

unsafe fn alloc_handle(s: *mut PalState, fd: i32, kind: u8) -> Option<u64> {
    let mut i = 0usize;
    while i < MAX_HANDLES {
        let h = unsafe { &mut (*s).handles[i] };
        if h.used == 0 {
            let tok = unsafe { (*s).next_token };
            unsafe { (*s).next_token = tok.wrapping_add(1); }
            h.used = 1;
            h.token = tok;
            h.dir_ptr = ptr::null_mut();
            h.fd = fd;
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

unsafe fn resolve_fd(s: *mut PalState, handle: u64) -> Option<i32> {
    if handle < 3 {
        return Some(handle as i32);
    }
    if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        Some(unsafe { (*s).handles[idx].fd })
    } else {
        None
    }
}

unsafe fn alloc_op(s: *mut PalState) -> Option<usize> {
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used } == 0 {
            unsafe {
                (*s).ops[i].used = 1;
                (*s).ops[i].kind = OP_NONE;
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
    let s = unsafe { state_ptr() };
    let mm_raw = unsafe { (*s).p_mmap };
    if mm_raw.is_null() {
        return ptr::null_mut();
    }
    let mm: MmapFn = unsafe { core::mem::transmute(mm_raw) };
    let aligned = if size < 16384 { 16384 } else { page_align(size) };
    let (prot, mflags) = if flags == MEM_RESERVE_ONLY {
        (PROT_NONE, MAP_PRIVATE | MAP_ANON)
    } else if flags == MEM_CODE_JIT_RW || flags == MEM_CODE_EXEC_RX {
        (PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT)
    } else {
        (PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON)
    };
    let p = mm(ptr::null_mut(), aligned, prot, mflags, -1, 0);
    if (p as usize) == usize::MAX {
        ptr::null_mut()
    } else {
        if flags == MEM_CODE_JIT_RW {
            if let Some(wp) = unsafe { (*s).host.set_jit_write_protect } {
                wp(0);
            }
        }
        p
    }
}

extern "C" fn abi_protect_mem(base: *mut u8, size: usize, flags: u32) -> i32 {
    let s = unsafe { state_ptr() };
    if flags == MEM_CODE_JIT_RW {
        if let Some(wp) = unsafe { (*s).host.set_jit_write_protect } {
            wp(0);
            return 0;
        }
    } else if flags == MEM_CODE_EXEC_RX {
        if let Some(wp) = unsafe { (*s).host.set_jit_write_protect } {
            wp(1);
            if let Some(fc) = unsafe { (*s).host.flush_cache } {
                fc(base, size);
            }
            return 0;
        }
    }
    let mp_raw = unsafe { (*s).p_mprotect };
    if mp_raw.is_null() {
        return -1;
    }
    let mp: MprotectFn = unsafe { core::mem::transmute(mp_raw) };
    let aligned = if size < 16384 { 16384 } else { page_align(size) };
    let prot = if flags == MEM_RESERVE_ONLY {
        PROT_NONE
    } else if flags == MEM_CODE_EXEC_RX {
        PROT_READ | PROT_EXEC
    } else {
        PROT_READ | PROT_WRITE
    };
    mp(base, aligned, prot)
}

extern "C" fn abi_free_mem(base: *mut u8, size: usize) {
    if base.is_null() {
        return;
    }
    let s = unsafe { state_ptr() };
    let mu_raw = unsafe { (*s).p_munmap };
    if !mu_raw.is_null() {
        let mu: MunmapFn = unsafe { core::mem::transmute(mu_raw) };
        let aligned = if size < 16384 { 16384 } else { page_align(size) };
        let _ = mu(base, aligned);
    }
}

extern "C" fn abi_flush_icache(base: *const u8, len: usize) {
    let s = unsafe { state_ptr() };
    if let Some(fc) = unsafe { (*s).host.flush_cache } {
        fc(base, len);
    }
}

unsafe fn restore_darwin_termios(s: *mut PalState) {
    if unsafe { (*s).has_saved_termios } != 0 {
        let s_raw = unsafe { (*s).p_tcsetattr };
        if !s_raw.is_null() {
            let tcs: TcsetattrFn = unsafe { core::mem::transmute(s_raw) };
            let _ = tcs(0, 0, unsafe { (*s).saved_termios.as_ptr() });
        }
        unsafe { (*s).has_saved_termios = 0; }
    }
}

extern "C" fn abi_host_panic(msg: *const u8, len: usize) -> ! {
    let s = unsafe { state_ptr() };
    unsafe { restore_darwin_termios(s); }
    let wr_raw = unsafe { (*s).p_write };
    if !wr_raw.is_null() && !msg.is_null() && len > 0 {
        let wr: WriteFn = unsafe { core::mem::transmute(wr_raw) };
        let _ = wr(2, msg, len);
    }
    let ex_raw = unsafe { (*s).p_exit };
    if !ex_raw.is_null() {
        let ex: ExitFn = unsafe { core::mem::transmute(ex_raw) };
        ex(99);
    }
    loop {}
}

extern "C" fn abi_rusticated_debug(_val: i32) {}

extern "C" fn abi_process_exit(code: i32, _reload: *const u8) -> u32 {
    let s = unsafe { state_ptr() };
    unsafe {
        restore_darwin_termios(s);
        (*s).exited = 1;
    }
    let ex_raw = unsafe { (*s).p_exit };
    if !ex_raw.is_null() {
        let ex: ExitFn = unsafe { core::mem::transmute(ex_raw) };
        ex(code);
    }
    0
}

extern "C" fn abi_get_time() -> u64 {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_clock_gettime };
    if raw.is_null() {
        return 0;
    }
    let f: ClockGettimeFn = unsafe { core::mem::transmute(raw) };
    let mut ts = Timespec { sec: 0, nsec: 0 };
    if f(CLOCK_REALTIME, &raw mut ts) != 0 {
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
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_arc4random_buf };
    if !raw.is_null() {
        let f: Arc4RandomBufFn = unsafe { core::mem::transmute(raw) };
        f(buf, len);
    }
}

extern "C" fn abi_get_args(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    let items = unsafe { (*s).host.argv };
    let count = unsafe { (*s).host.argc };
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
            unsafe { *buf.add(off + j) = *p.add(j); }
            j = j.wrapping_add(1);
        }
        unsafe { *buf.add(off + l) = 0; }
        off = off.wrapping_add(l).wrapping_add(1);
        i = i.wrapping_add(1);
    }
    ((count as u64) << 32) | (off as u64)
}

unsafe fn darwin_environ(s: *mut PalState) -> *const *const u8 {
    let raw = unsafe { (*s).p_ns_get_environ };
    if raw.is_null() {
        return ptr::null();
    }
    let f: NsGetEnvironFn = unsafe { core::mem::transmute(raw) };
    let pp = f();
    if pp.is_null() { ptr::null() } else { unsafe { *pp } }
}

unsafe fn find_darwin_env(s: *mut PalState, key: &[u8]) -> Option<(*const u8, usize)> {
    let envp = unsafe { darwin_environ(s) };
    if envp.is_null() {
        return None;
    }
    let mut i = 0usize;
    loop {
        let p = unsafe { *envp.add(i) };
        if p.is_null() {
            break;
        }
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

extern "C" fn abi_get_env(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    let envp = unsafe { darwin_environ(s) };
    if envp.is_null() {
        return 0;
    }
    let mut count: usize = 0;
    let mut needed: usize = 0;
    loop {
        let p = unsafe { *envp.add(count) };
        if p.is_null() {
            break;
        }
        needed = needed.wrapping_add(unsafe { cstr_len(p) }.wrapping_add(1));
        count = count.wrapping_add(1);
    }
    if count == 0 {
        return 0;
    }
    if needed > cap || buf.is_null() {
        return ((count as u64) << 32) | (needed as u64);
    }
    let mut off = 0usize;
    let mut i = 0usize;
    while i < count {
        let p = unsafe { *envp.add(i) };
        let l = unsafe { cstr_len(p) };
        let mut j = 0usize;
        while j < l {
            unsafe { *buf.add(off + j) = *p.add(j); }
            j = j.wrapping_add(1);
        }
        unsafe { *buf.add(off + l) = 0; }
        off = off.wrapping_add(l).wrapping_add(1);
        i = i.wrapping_add(1);
    }
    ((count as u64) << 32) | (off as u64)
}

extern "C" fn abi_get_cwd(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_getcwd };
    if raw.is_null() {
        return 0;
    }
    let f: GetcwdFn = unsafe { core::mem::transmute(raw) };
    let mut tmp = [0u8; 4096];
    if f(tmp.as_mut_ptr(), 4096).is_null() {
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
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_chdir };
    if raw.is_null() {
        return ERROR_UNSUPPORTED;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        return ERROR_INVALID;
    }
    let f: ChdirFn = unsafe { core::mem::transmute(raw) };
    if f(cbuf.as_ptr()) == 0 { 0 } else { unsafe { last_errno(s) } }
}

unsafe fn copy_str_field(dst: *mut u8, src: &[u8]) {
    let mut i = 0usize;
    while i < src.len() {
        unsafe { *dst.add(i) = src[i]; }
        i = i.wrapping_add(1);
    }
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
    unsafe {
        *out.add(4) = b'/';
        *out.add(5) = b':';
        *(out.add(6) as *mut u16) = OS_KIND_DARWIN;
        *(out.add(8) as *mut u16) = 15;
        *(out.add(16) as *mut u16) = CPU_TYPE_CUR;
        *out.add(18) = 64;
        copy_str_field(out.add(20), b"darwin");
        copy_str_field(out.add(84), b"mohabbat-rust-srk");
        copy_str_field(out.add(220), b"rusticated");
        copy_str_field(out.add(484), BUILD_PLATFORM);
        let s = state_ptr();
        if let Some((hp, hl)) = find_darwin_env(s, b"HOME") {
            copy_ptr_field(out.add(548), hp, hl, 64);
        }
        if let Some((tp, tl)) = find_darwin_env(s, b"TMPDIR") {
            copy_ptr_field(out.add(612), tp, tl, 64);
        } else {
            copy_str_field(out.add(612), b"/tmp");
        }
        *(out.add(1004) as *mut u32) = (*s).system_info_version;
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
    let dl = unsafe { monotonic_ns(s) }.wrapping_add((ms as u64).wrapping_mul(1_000_000));
    unsafe {
        (*s).ops[idx].kind = OP_TIMER;
        (*s).ops[idx].guest_ov = ov;
        (*s).ops[idx].deadline_ns = dl;
    }
}

unsafe fn kq_del(s: *mut PalState, ident: usize, filter: i16) {
    let kq = unsafe { (*s).kq_fd };
    let ke_raw = unsafe { (*s).p_kevent };
    if kq < 0 || ke_raw.is_null() {
        return;
    }
    let ke_fn: KeventFn = unsafe { core::mem::transmute(ke_raw) };
    let ev = Kevent {
        ident,
        filter,
        flags: EV_DELETE,
        fflags: 0,
        data: 0,
        udata: 0,
    };
    let _ = ke_fn(kq, (&raw const ev) as *const u8, 1, ptr::null_mut(), 0, ptr::null());
}

extern "C" fn abi_cancel(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].guest_ov == ov } {
            let kind = unsafe { (*s).ops[i].kind };
            let fd = unsafe { (*s).ops[i].fd };
            let arg_u32 = unsafe { (*s).ops[i].arg_u32 };
            if kind == OP_READ_FD || kind == OP_ACCEPT {
                if fd >= 0 { unsafe { kq_del(s, fd as usize, EVFILT_READ); } }
            } else if kind == OP_WRITE_FD {
                if fd >= 0 { unsafe { kq_del(s, fd as usize, EVFILT_WRITE); } }
            } else if kind == OP_NET_CONNECT {
                if fd >= 0 {
                    unsafe { kq_del(s, fd as usize, EVFILT_WRITE); }
                    let cl_raw = unsafe { (*s).p_close };
                    if !cl_raw.is_null() {
                        let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                        let _ = cl_fn(fd);
                    }
                }
            } else if kind == OP_WATCH {
                if fd >= 0 { unsafe { kq_del(s, fd as usize, EVFILT_VNODE); } }
            } else if kind == OP_SIGNAL_WAIT {
                if arg_u32 > 0 && arg_u32 < 32 {
                    unsafe { kq_del(s, arg_u32 as usize, EVFILT_SIGNAL); }
                }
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
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        unsafe { (*s).handles[idx].fd }
    } else {
        unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
        return;
    };
    let is_pos = (unsafe { (*ov).flags } & READ_FLAG_POSITIONAL) != 0;
    if !is_pos && handle == 0 {
        // Stdin (fd 0) is blocking by default; always poll via kqueue EVFILT_READ so timers fire.
        if let Some(op_idx) = unsafe { alloc_op(s) } {
            unsafe {
                (*s).ops[op_idx].kind = OP_READ_FD;
                (*s).ops[op_idx].guest_ov = ov;
                (*s).ops[op_idx].fd = fd;
                (*s).ops[op_idx].buf = buf;
                (*s).ops[op_idx].len = len;
                kq_reg(s, fd, EVFILT_READ, op_idx);
            }
            return;
        }
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        return;
    }
    let n = if is_pos {
        let raw = unsafe { (*s).p_pread };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
        if pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        let f: PreadFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len, pos_off)
    } else {
        let raw = unsafe { (*s).p_read };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let f: ReadFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len)
    };
    if n < 0 {
        let re = unsafe { raw_errno(s) };
        if !is_pos && re == DARWIN_EAGAIN {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_READ_FD;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].buf = buf;
                    (*s).ops[op_idx].len = len;
                    kq_reg(s, fd, EVFILT_READ, op_idx);
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_darwin_errno(re), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, n as u64); }
    }
}

extern "C" fn abi_write(ov: *mut Overlapped, handle: u64, buf: *const u8, len: usize) {
    if len == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let fd: i32 = if handle <= 2 {
        handle as i32
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        unsafe { (*s).handles[idx].fd }
    } else {
        unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
        return;
    };
    let is_pos = (unsafe { (*ov).flags } & WRITE_FLAG_POSITIONAL) != 0;
    let n = if is_pos {
        let raw = unsafe { (*s).p_pwrite };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
        if pos_off < 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        let f: PwriteFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len, pos_off)
    } else {
        let raw = unsafe { (*s).p_write };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let f: WriteFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len)
    };
    if n < 0 {
        let re = unsafe { raw_errno(s) };
        if !is_pos && re == DARWIN_EAGAIN {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_WRITE_FD;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].buf = buf as *mut u8;
                    (*s).ops[op_idx].len = len;
                    kq_reg(s, fd, EVFILT_WRITE, op_idx);
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_darwin_errno(re), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, n as u64); }
    }
}

extern "C" fn abi_seek(ov: *mut Overlapped, handle: u64, off: i64, whence: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_lseek };
    if raw.is_null() || whence > 2 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let f: LseekFn = unsafe { core::mem::transmute(raw) };
    let pos = f(unsafe { (*s).handles[idx].fd }, off, whence as i32);
    if pos < 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, pos as u64); }
    }
}

extern "C" fn abi_handle_truncate(ov: *mut Overlapped, handle: u64, sz: i64) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_ftruncate };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let f: FtruncateFn = unsafe { core::mem::transmute(raw) };
    if f(unsafe { (*s).handles[idx].fd }, sz) != 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, 0); }
    }
}

extern "C" fn abi_handle_close(handle: u64) {
    let s = unsafe { state_ptr() };
    if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        let dir_ptr = unsafe { (*s).handles[idx].dir_ptr };
        let fd = unsafe { (*s).handles[idx].fd };
        let kind = unsafe { (*s).handles[idx].kind };
        if !dir_ptr.is_null() {
            let cd_raw = unsafe { (*s).p_closedir };
            if !cd_raw.is_null() {
                let cd: CloseDirFn = unsafe { core::mem::transmute(cd_raw) };
                let _ = cd(dir_ptr);
            }
        } else if fd >= 0 && kind != HANDLE_PROC {
            let cl_raw = unsafe { (*s).p_close };
            if !cl_raw.is_null() {
                let cl: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                let _ = cl(fd);
            }
        }
        unsafe {
            (*s).handles[idx].used = 0;
            (*s).handles[idx].token = 0;
            (*s).handles[idx].dir_ptr = ptr::null_mut();
            (*s).handles[idx].fd = -1;
            (*s).handles[idx].kind = 0;
        }
    }
}

extern "C" fn abi_path_open(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_open };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let acc = flags & 3;
    let mut oflags: i32 = if acc == 0 {
        DARWIN_O_RDONLY
    } else if acc == 1 {
        DARWIN_O_WRONLY
    } else {
        DARWIN_O_RDWR
    };
    if (flags & OPEN_FLAG_CREATE) != 0 { oflags |= DARWIN_O_CREAT; }
    if (flags & OPEN_FLAG_EXCL) != 0 { oflags |= DARWIN_O_EXCL; }
    if (flags & OPEN_FLAG_TRUNC) != 0 { oflags |= DARWIN_O_TRUNC; }
    if (flags & OPEN_FLAG_APPEND) != 0 { oflags |= DARWIN_O_APPEND; }
    if (flags & OPEN_FLAG_DIRECTORY) != 0 { oflags |= DARWIN_O_DIRECTORY; }
    let f: OpenFn = unsafe { core::mem::transmute(raw) };
    let fd = f(cbuf.as_ptr(), oflags, 0o666);
    if fd < 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
        return;
    }
    let kind = if (flags & OPEN_FLAG_DIRECTORY) != 0 { HANDLE_DIR } else { HANDLE_FILE };
    match unsafe { alloc_handle(s, fd, kind) } {
        Some(tok) => unsafe { complete_inline(ov, 0, 0, tok); },
        None => {
            let cl_raw = unsafe { (*s).p_close };
            if !cl_raw.is_null() {
                let cl: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                let _ = cl(fd);
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
}

extern "C" fn abi_dir_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    let fo_raw = unsafe { (*s).p_fdopendir };
    let rd_raw = unsafe { (*s).p_readdir };
    if fo_raw.is_null() || rd_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let idx = match unsafe { find_handle_idx(s, handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let mut dir_ptr = unsafe { (*s).handles[idx].dir_ptr };
    if dir_ptr.is_null() {
        let fo_fn: FdOpenDirFn = unsafe { core::mem::transmute(fo_raw) };
        dir_ptr = fo_fn(unsafe { (*s).handles[idx].fd });
        if dir_ptr.is_null() {
            unsafe { complete_inline(ov, last_errno(s), 0, 0); }
            return;
        }
        unsafe { (*s).handles[idx].dir_ptr = dir_ptr; }
    }
    let rd_fn: ReadDirFn = unsafe { core::mem::transmute(rd_raw) };
    let mut out_pos = 0usize;
    loop {
        let ent = rd_fn(dir_ptr);
        if ent.is_null() {
            break;
        }
        let nlen = unsafe { (*ent).d_namlen } as usize;
        let d_type = unsafe { (*ent).d_type };
        let name_ptr = unsafe { (*ent).d_name.as_ptr() };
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
    let s = unsafe { state_ptr() };
    let raw = if (flags & PATH_STAT_FLAG_NOFOLLOW) != 0 {
        unsafe { (*s).p_lstat }
    } else {
        unsafe { (*s).p_stat }
    };
    if raw.is_null() || out.is_null() || cap < core::mem::size_of::<AbiStat>() {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut dst_raw = core::mem::MaybeUninit::<DarwinStat>::uninit();
    let st_fn: StatFn = unsafe { core::mem::transmute(raw) };
    if st_fn(cbuf.as_ptr(), dst_raw.as_mut_ptr()) != 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
        return;
    }
    let dst = unsafe { &*dst_raw.as_ptr() };
    let ftype = (dst.st_mode as u32) & 0o170000;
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
        (*st_out).mode = (dst.st_mode as u32) & 0o7777;
        (*st_out).uid = dst.st_uid;
        (*st_out).gid = dst.st_gid;
        (*st_out).size = if dst.st_size > 0 { dst.st_size as u64 } else { 0 };
        (*st_out).mtime_ns = dst.mtime_sec.wrapping_mul(1_000_000_000).wrapping_add(dst.mtime_nsec);
        (*st_out).atime_ns = dst.atime_sec.wrapping_mul(1_000_000_000).wrapping_add(dst.atime_nsec);
        (*st_out).ctime_ns = dst.ctime_sec.wrapping_mul(1_000_000_000).wrapping_add(dst.ctime_nsec);
        (*st_out).btime_ns = dst.btime_sec.wrapping_mul(1_000_000_000).wrapping_add(dst.btime_nsec);
        (*st_out).nlink = dst.st_nlink as u64;
        (*st_out).ino = dst.st_ino;
        (*st_out).dev = dst.st_dev as u64;
        (*st_out).rdev = dst.st_rdev as u64;
        (*st_out).blksize = dst.st_blksize as i64;
        (*st_out).blocks = dst.st_blocks;
        (*st_out).valid_mask = 0x3f;
        complete_inline(ov, 0, 0, 0);
    }
}

extern "C" fn abi_process_spawn(ov: *mut Overlapped, cfg_ptr: *const u8, cfg_len: usize) {
    let s = unsafe { state_ptr() };
    let ps_raw = unsafe { (*s).p_posix_spawnp };
    if ps_raw.is_null() || cfg_ptr.is_null() || cfg_len == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut arg_storage = [0u8; 4096];
    let mut argv_ptrs: [*const u8; 64] = [ptr::null(); 64];
    let mut arg_off = 0usize;
    let mut argc = 0usize;
    let mut pos = 0usize;
    while pos < cfg_len && argc < 63 {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg == 0 {
            if argc > 0 {
                break;
            }
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        if arg_off.wrapping_add(seg).wrapping_add(1) > 4096 {
            break;
        }
        let mut j = 0usize;
        while j < seg {
            arg_storage[arg_off + j] = unsafe { *cfg_ptr.add(start + j) };
            j = j.wrapping_add(1);
        }
        arg_storage[arg_off + seg] = 0;
        argv_ptrs[argc] = unsafe { arg_storage.as_ptr().add(arg_off) };
        arg_off = arg_off.wrapping_add(seg).wrapping_add(1);
        argc = argc.wrapping_add(1);
    }
    argv_ptrs[argc] = ptr::null();
    if argc == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }

    // Parse optional env vars (NUL-separated until empty segment)
    let mut env_storage = [0u8; 4096];
    let mut env_off = 0usize;
    let mut envp_ptrs: [*const u8; 64] = [ptr::null(); 64];
    let mut envc = 0usize;
    while pos < cfg_len && envc < 63 {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg == 0 {
            break;
        }
        if env_off.wrapping_add(seg).wrapping_add(1) > 4096 {
            break;
        }
        let mut j = 0usize;
        while j < seg {
            env_storage[env_off + j] = unsafe { *cfg_ptr.add(start + j) };
            j = j.wrapping_add(1);
        }
        env_storage[env_off + seg] = 0;
        envp_ptrs[envc] = unsafe { env_storage.as_ptr().add(env_off) };
        env_off = env_off.wrapping_add(seg).wrapping_add(1);
        envc = envc.wrapping_add(1);
    }
    envp_ptrs[envc] = ptr::null();

    // Parse optional cwd
    let mut cwd_buf = [0u8; 4096];
    let mut has_cwd = false;
    if pos < cfg_len {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg > 0 && seg < 4095 {
            let mut j = 0usize;
            while j < seg { cwd_buf[j] = unsafe { *cfg_ptr.add(start + j) }; j += 1; }
            cwd_buf[seg] = 0;
            has_cwd = true;
            if pos < cfg_len && unsafe { *cfg_ptr.add(pos) } == 0 {
                pos = pos.wrapping_add(1);
            }
        }
    }

    // Parse optional stdio specs (pipe / null / fd:<tok> / inherit)
    let mut stdio_kind = [0u8; 3]; // 0=inherit, 1=pipe, 2=null, 3=fd
    let mut stdio_fd = [0u64; 3];
    let mut sidx = 0usize;
    while pos < cfg_len && sidx < 3 {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg == 0 {
            break;
        }
        let sp = unsafe { cfg_ptr.add(start) };
        if seg == 4 && unsafe { *sp == b'p' && *sp.add(1) == b'i' && *sp.add(2) == b'p' && *sp.add(3) == b'e' } {
            stdio_kind[sidx] = 1;
        } else if seg == 4 && unsafe { *sp == b'n' && *sp.add(1) == b'u' && *sp.add(2) == b'l' && *sp.add(3) == b'l' } {
            stdio_kind[sidx] = 2;
        } else if seg > 3 && unsafe { *sp == b'f' && *sp.add(1) == b'd' && *sp.add(2) == b':' } {
            stdio_kind[sidx] = 3;
            let mut v: u64 = 0;
            let mut k = 3usize;
            while k < seg {
                let b = unsafe { *sp.add(k) };
                if b >= b'0' && b <= b'9' { v = v.wrapping_mul(10).wrapping_add((b - b'0') as u64); } else { break; }
                k += 1;
            }
            stdio_fd[sidx] = v;
        }
        sidx += 1;
    }

    let need_fa = has_cwd || stdio_kind[0] != 0 || stdio_kind[1] != 0 || stdio_kind[2] != 0;
    let mut fa_ptr: *mut u8 = ptr::null_mut();
    let mut fa_inited = false;
    let mut parent_fds: [i32; 3] = [-1, -1, -1];
    let mut child_close: [i32; 4] = [-1, -1, -1, -1];
    let mut child_close_n = 0usize;

    if need_fa {
        let init_raw = unsafe { (*s).p_fa_init };
        let dup2_raw = unsafe { (*s).p_fa_dup2 };
        let clfa_raw = unsafe { (*s).p_fa_close };
        let pipe_raw = unsafe { (*s).p_pipe };
        let open_raw = unsafe { (*s).p_open };
        if !init_raw.is_null() && !dup2_raw.is_null() && !clfa_raw.is_null() {
            let fa_init: SpawnFaInitFn = unsafe { core::mem::transmute(init_raw) };
            let fa_dup2: SpawnFaAddDup2Fn = unsafe { core::mem::transmute(dup2_raw) };
            let fa_close: SpawnFaAddCloseFn = unsafe { core::mem::transmute(clfa_raw) };
            if fa_init(&raw mut fa_ptr) == 0 {
                fa_inited = true;
                if has_cwd {
                    let ch_raw = unsafe { (*s).p_fa_chdir };
                    if !ch_raw.is_null() {
                        let fa_ch: SpawnFaAddChdirFn = unsafe { core::mem::transmute(ch_raw) };
                        let _ = fa_ch(&raw mut fa_ptr, cwd_buf.as_ptr());
                    }
                }
                let mut si = 0usize;
                while si < 3 {
                    if stdio_kind[si] == 1 && !pipe_raw.is_null() {
                        let pfn: PipeFn = unsafe { core::mem::transmute(pipe_raw) };
                        let mut fds: [i32; 2] = [-1, -1];
                        if pfn(fds.as_mut_ptr()) == 0 {
                            let (p_end, c_end) = if si == 0 { (fds[1], fds[0]) } else { (fds[0], fds[1]) };
                            unsafe { set_darwin_nonblock(s, p_end); }
                            let _ = fa_dup2(&raw mut fa_ptr, c_end, si as i32);
                            let _ = fa_close(&raw mut fa_ptr, p_end);
                            let _ = fa_close(&raw mut fa_ptr, c_end);
                            parent_fds[si] = p_end;
                            if child_close_n < 4 { child_close[child_close_n] = c_end; child_close_n += 1; }
                        }
                    } else if stdio_kind[si] == 2 && !open_raw.is_null() {
                        let ofn: OpenFn = unsafe { core::mem::transmute(open_raw) };
                        let nfd = ofn(b"/dev/null\0".as_ptr(), if si == 0 { DARWIN_O_RDONLY } else { DARWIN_O_WRONLY }, 0);
                        if nfd >= 0 {
                            let _ = fa_dup2(&raw mut fa_ptr, nfd, si as i32);
                            let _ = fa_close(&raw mut fa_ptr, nfd);
                            if child_close_n < 4 { child_close[child_close_n] = nfd; child_close_n += 1; }
                        }
                    } else if stdio_kind[si] == 3 {
                        if let Some(tfd) = unsafe { resolve_fd(s, stdio_fd[si]) } {
                            let _ = fa_dup2(&raw mut fa_ptr, tfd, si as i32);
                        }
                    }
                    si += 1;
                }
            }
        }
    }

    let mut pid: i32 = 0;
    let ps_fn: PosixSpawnpFn = unsafe { core::mem::transmute(ps_raw) };
    let fa_arg = if fa_inited { (&raw const fa_ptr) as *const u8 } else { ptr::null() };
    let env_arg = if envc > 0 { envp_ptrs.as_ptr() } else { unsafe { darwin_environ(s) } };
    let rc = ps_fn(&raw mut pid, argv_ptrs[0], fa_arg, ptr::null(), argv_ptrs.as_ptr(), env_arg);

    if fa_inited {
        let dest_raw = unsafe { (*s).p_fa_destroy };
        if !dest_raw.is_null() {
            let fa_dest: SpawnFaDestroyFn = unsafe { core::mem::transmute(dest_raw) };
            let _ = fa_dest(&raw mut fa_ptr);
        }
    }
    let cl_raw = unsafe { (*s).p_close };
    if !cl_raw.is_null() {
        let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
        let mut ci = 0usize;
        while ci < child_close_n {
            if child_close[ci] >= 0 { let _ = cl_fn(child_close[ci]); }
            ci += 1;
        }
    }

    if rc != 0 {
        if !cl_raw.is_null() {
            let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
            let mut si = 0usize;
            while si < 3 {
                if parent_fds[si] >= 0 { let _ = cl_fn(parent_fds[si]); }
                si += 1;
            }
        }
        unsafe { complete_inline(ov, map_darwin_errno(rc), 0, 0); }
        return;
    }
    let proc_tok = match unsafe { alloc_handle(s, pid, HANDLE_PROC) } {
        Some(t) => t,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    let in_tok = if parent_fds[0] >= 0 { unsafe { alloc_handle(s, parent_fds[0], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };
    let out_tok = if parent_fds[1] >= 0 { unsafe { alloc_handle(s, parent_fds[1], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };
    let err_tok = if parent_fds[2] >= 0 { unsafe { alloc_handle(s, parent_fds[2], HANDLE_PIPE) }.unwrap_or(0) } else { 0 };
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

unsafe fn kq_reg(s: *mut PalState, fd: i32, filter: i16, op_idx: usize) {
    let kq = unsafe { (*s).kq_fd };
    let ke_raw = unsafe { (*s).p_kevent };
    if kq < 0 || ke_raw.is_null() || fd < 0 {
        return;
    }
    let ke_fn: KeventFn = unsafe { core::mem::transmute(ke_raw) };
    let ev = Kevent {
        ident: fd as usize,
        filter,
        flags: EV_ADD | EV_ENABLE | EV_ONESHOT,
        fflags: 0,
        data: 0,
        udata: op_idx.wrapping_add(1),
    };
    let _ = ke_fn(kq, (&raw const ev) as *const u8, 1, ptr::null_mut(), 0, ptr::null());
}

unsafe fn set_darwin_nonblock(s: *mut PalState, fd: i32) {
    let raw = unsafe { (*s).p_fcntl };
    if raw.is_null() || fd < 0 {
        return;
    }
    let f: FcntlFn = unsafe { core::mem::transmute(raw) };
    let fl = f(fd, F_GETFL, 0);
    if fl >= 0 {
        let _ = f(fd, F_SETFL, fl | DARWIN_O_NONBLOCK);
    }
}

unsafe fn raw_errno(s: *mut PalState) -> i32 {
    let raw = unsafe { (*s).p_errno };
    if raw.is_null() {
        return 0;
    }
    let f: ErrnoPtrFn = unsafe { core::mem::transmute(raw) };
    let p = f();
    if p.is_null() { 0 } else { unsafe { *p } }
}

extern "C" fn abi_process_wait(ov: *mut Overlapped, proc_handle: u64) {
    let s = unsafe { state_ptr() };
    let wp_raw = unsafe { (*s).p_waitpid };
    if wp_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let idx = match unsafe { find_handle_idx(s, proc_handle) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let pid = unsafe { (*s).handles[idx].fd };
    let wp_fn: WaitpidFn = unsafe { core::mem::transmute(wp_raw) };
    let mut status: i32 = 0;
    let wr = wp_fn(pid, &raw mut status, WNOHANG);
    if wr < 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
        return;
    }
    if wr > 0 {
        let code = ((status >> 8) & 0xff) as u64;
        unsafe { complete_inline(ov, 0, 0, code); }
        return;
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_WAIT_PROC;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].fd = pid;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_process_signal(proc_handle: u64, signum: u32) {
    let s = unsafe { state_ptr() };
    let k_raw = unsafe { (*s).p_kill };
    if k_raw.is_null() {
        return;
    }
    if let Some(idx) = unsafe { find_handle_idx(s, proc_handle) } {
        if unsafe { (*s).handles[idx].kind } == HANDLE_PROC {
            let k_fn: KillFn = unsafe { core::mem::transmute(k_raw) };
            let _ = k_fn(unsafe { (*s).handles[idx].fd }, signum as i32);
        }
    }
}

extern "C" fn abi_path_mkdir(ov: *mut Overlapped, path: *const u8, len: usize, mode: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_mkdir };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: MkdirFn = unsafe { core::mem::transmute(raw) };
    if f(cbuf.as_ptr(), mode) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_path_remove(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let s = unsafe { state_ptr() };
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let rc = if (flags & (PATH_REMOVE_FLAG_DIR | 0x200)) != 0 {
        let raw = unsafe { (*s).p_rmdir };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let f: RmdirFn = unsafe { core::mem::transmute(raw) };
        f(cbuf.as_ptr())
    } else {
        let raw = unsafe { (*s).p_unlink };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let f: UnlinkFn = unsafe { core::mem::transmute(raw) };
        f(cbuf.as_ptr())
    };
    if rc == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_path_rename(ov: *mut Overlapped, old_p: *const u8, old_len: usize, new_p: *const u8, new_len: usize) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_rename };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(old_p, old_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(new_p, new_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: RenameFn = unsafe { core::mem::transmute(raw) };
    if f(b1.as_ptr(), b2.as_ptr()) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_path_link(ov: *mut Overlapped, src: *const u8, s_len: usize, dst: *const u8, d_len: usize, _flags: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_link };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(src, s_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(dst, d_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: LinkFn = unsafe { core::mem::transmute(raw) };
    if f(b1.as_ptr(), b2.as_ptr()) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_path_symlink(ov: *mut Overlapped, target: *const u8, t_len: usize, link: *const u8, l_len: usize, _flags: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_symlink };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut b1 = [0u8; 4096];
    let mut b2 = [0u8; 4096];
    if !unsafe { copy_c_path(target, t_len, b1.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(link, l_len, b2.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: SymlinkFn = unsafe { core::mem::transmute(raw) };
    if f(b1.as_ptr(), b2.as_ptr()) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_path_readlink(ov: *mut Overlapped, path: *const u8, len: usize, out: *mut u8, cap: usize) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_readlink };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: ReadlinkFn = unsafe { core::mem::transmute(raw) };
    let n = f(cbuf.as_ptr(), out, cap);
    if n < 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, n as u64); }
    }
}

extern "C" fn abi_path_chmod(ov: *mut Overlapped, path: *const u8, len: usize, mode: u32) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_chmod };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let f: ChmodFn = unsafe { core::mem::transmute(raw) };
    if f(cbuf.as_ptr(), mode) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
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
    let sk_raw = unsafe { (*s).p_socket };
    let bd_raw = unsafe { (*s).p_bind };
    let ls_raw = unsafe { (*s).p_listen };
    let cn_raw = unsafe { (*s).p_connect };
    let cl_raw = unsafe { (*s).p_close };
    if sk_raw.is_null() || bd_raw.is_null() || ls_raw.is_null() || cn_raw.is_null() || cl_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut ip4 = [0u8; 4];
    if addr_len > 0 && !unsafe { parse_ipv4(addr_ptr, addr_len, &mut ip4) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let is_udp = (flags & (1 << 2)) != 0;
    let sk_fn: SocketFn = unsafe { core::mem::transmute(sk_raw) };
    let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
    let fd = sk_fn(
        AF_INET,
        if is_udp { SOCK_DGRAM } else { SOCK_STREAM },
        if is_udp { IPPROTO_UDP } else { IPPROTO_TCP },
    );
    if fd < 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
        return;
    }
    unsafe { set_darwin_nonblock(s, fd); }
    let so_raw_np = unsafe { (*s).p_setsockopt };
    if !so_raw_np.is_null() {
        let so_fn: SetSockOptFn = unsafe { core::mem::transmute(so_raw_np) };
        let one: i32 = 1;
        let _ = so_fn(fd, SOL_SOCKET, SO_NOSIGPIPE, (&raw const one) as *const u8, 4);
    }
    let mut sa = DarwinSockAddrIn {
        len: 16,
        family: AF_INET as u8,
        port_be: ((port as u16) & 0xff).wrapping_shl(8) | (((port as u16) >> 8) & 0xff),
        addr: ip4,
        zero: [0u8; 8],
    };
    let listen_mode = (flags & 1) != 0;
    if listen_mode {
        let so_raw = unsafe { (*s).p_setsockopt };
        if !so_raw.is_null() {
            let so_fn: SetSockOptFn = unsafe { core::mem::transmute(so_raw) };
            let one: i32 = 1;
            let _ = so_fn(fd, SOL_SOCKET, SO_REUSEADDR, (&raw const one) as *const u8, 4);
        }
        let bd_fn: BindFn = unsafe { core::mem::transmute(bd_raw) };
        if bd_fn(fd, (&raw const sa) as *const u8, 16) != 0 {
            let e = unsafe { last_errno(s) };
            let _ = cl_fn(fd);
            unsafe { complete_inline(ov, e, 0, 0); }
            return;
        }
        if !is_udp {
            let ls_fn: ListenFn = unsafe { core::mem::transmute(ls_raw) };
            if ls_fn(fd, 128) != 0 {
                let e = unsafe { last_errno(s) };
                let _ = cl_fn(fd);
                unsafe { complete_inline(ov, e, 0, 0); }
                return;
            }
        }
        let mut eff_port = port as u64;
        let gsn_raw = unsafe { (*s).p_getsockname };
        if !gsn_raw.is_null() {
            let gsn_fn: GetSockNameFn = unsafe { core::mem::transmute(gsn_raw) };
            let mut slen: u32 = 16;
            if gsn_fn(fd, (&raw mut sa) as *mut u8, &raw mut slen) == 0 {
                eff_port = ((((sa.port_be & 0xff) << 8) | ((sa.port_be >> 8) & 0xff)) as u16) as u64;
            }
        }
        match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
            Some(tok) => unsafe { complete_inline(ov, 0, eff_port, tok); },
            None => {
                let _ = cl_fn(fd);
                unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            }
        }
        return;
    }

    let cn_fn: ConnectFn = unsafe { core::mem::transmute(cn_raw) };
    if cn_fn(fd, (&raw const sa) as *const u8, 16) != 0 {
        let re = unsafe { raw_errno(s) };
        if re == DARWIN_EINPROGRESS {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_NET_CONNECT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = fd;
                    (*s).ops[op_idx].arg_u32 = port;
                    kq_reg(s, fd, EVFILT_WRITE, op_idx);
                }
                return;
            }
            let _ = cl_fn(fd);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        let e = map_darwin_errno(re);
        let _ = cl_fn(fd);
        unsafe { complete_inline(ov, e, 0, 0); }
        return;
    }
    match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
        Some(tok) => unsafe { complete_inline(ov, 0, port as u64, tok); },
        None => {
            let _ = cl_fn(fd);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
}

extern "C" fn abi_net_accept(ov: *mut Overlapped, listener: u64) {
    let s = unsafe { state_ptr() };
    let ac_raw = unsafe { (*s).p_accept };
    let cl_raw = unsafe { (*s).p_close };
    if ac_raw.is_null() || cl_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let idx = match unsafe { find_handle_idx(s, listener) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let lfd = unsafe { (*s).handles[idx].fd };
    let ac_fn: AcceptFn = unsafe { core::mem::transmute(ac_raw) };
    let cfd = ac_fn(lfd, ptr::null_mut(), ptr::null_mut());
    if cfd < 0 {
        let re = unsafe { raw_errno(s) };
        if re == DARWIN_EAGAIN {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_ACCEPT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].fd = lfd;
                    kq_reg(s, lfd, EVFILT_READ, op_idx);
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, map_darwin_errno(re), 0, 0); }
        return;
    }
    unsafe { set_darwin_nonblock(s, cfd); }
    match unsafe { alloc_handle(s, cfd, HANDLE_SOCKET) } {
        Some(tok) => unsafe { complete_inline(ov, 0, 0, tok); },
        None => {
            let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
            let _ = cl_fn(cfd);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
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
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_utimensat };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let eff_flags = if (flags & 0x0f) == 0 { 0x01 | 0x04 } else { flags };
    let at_ts = if (eff_flags & 0x02) != 0 {
        Timespec { sec: 0, nsec: -1 } // UTIME_NOW
    } else if (eff_flags & 0x01) != 0 {
        Timespec { sec: at_sec, nsec: at_nsec as i64 }
    } else {
        Timespec { sec: 0, nsec: -2 } // UTIME_OMIT
    };
    let mt_ts = if (eff_flags & 0x08) != 0 {
        Timespec { sec: 0, nsec: -1 } // UTIME_NOW
    } else if (eff_flags & 0x04) != 0 {
        Timespec { sec: mt_sec, nsec: mt_nsec as i64 }
    } else {
        Timespec { sec: 0, nsec: -2 } // UTIME_OMIT
    };
    let times = [at_ts, mt_ts];
    let uflags = if (flags & PATH_SET_TIMES_FLAG_NOFOLLOW) != 0 {
        AT_SYMLINK_NOFOLLOW_DARWIN
    } else {
        0
    };
    let f: UtimensatFn = unsafe { core::mem::transmute(raw) };
    if f(AT_FDCWD_DARWIN, cbuf.as_ptr(), times.as_ptr(), uflags) == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    }
}

extern "C" fn abi_net_lookup(ov: *mut Overlapped, name_ptr: *const u8, name_len: usize, out: *mut u8, cap: usize) {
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
    if unsafe { parse_ipv4(name_ptr, name_len, &mut ip4) } {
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
    let s = unsafe { state_ptr() };
    let gai_raw = unsafe { (*s).p_getaddrinfo };
    let fai_raw = unsafe { (*s).p_freeaddrinfo };
    if gai_raw.is_null() || fai_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
    let mut host_c = [0u8; 256];
    let mut i = 0usize;
    while i < name_len {
        let b = unsafe { *name_ptr.add(i) };
        if b == 0 {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        host_c[i] = b;
        i = i.wrapping_add(1);
    }
    host_c[name_len] = 0;
    // Darwin 64-bit `struct addrinfo` (48 bytes):
    // +0 flags(i32), +4 family(i32), +8 socktype(i32), +12 protocol(i32),
    // +16 addrlen(u32), +24 canonname(*u8), +32 addr(*u8), +40 next(*u8)
    let mut hints = [0u8; 48];
    unsafe {
        *(hints.as_mut_ptr().add(4) as *mut i32) = 0; // AF_UNSPEC
        *(hints.as_mut_ptr().add(8) as *mut i32) = SOCK_STREAM;
    }
    let mut res: *mut u8 = ptr::null_mut();
    let gai: GetAddrInfoFn = unsafe { core::mem::transmute(gai_raw) };
    if gai(host_c.as_ptr(), ptr::null(), hints.as_ptr(), &raw mut res) != 0 || res.is_null() {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
    let mut fams = [0u8; 32];
    let mut addrs = [[0u8; 16]; 32];
    let mut count: usize = 0;
    let mut payload_bytes: usize = 0;
    let mut cur = res;
    while !cur.is_null() && count < 32 {
        let fam = unsafe { *(cur.add(4) as *const i32) };
        let sa = unsafe { *(cur.add(32) as *const *const u8) };
        if fam == AF_INET && !sa.is_null() {
            if 8usize.wrapping_add(count + 1).wrapping_add(payload_bytes + 4) <= cap {
                fams[count] = 4;
                let mut k = 0usize;
                while k < 4 { addrs[count][k] = unsafe { *sa.add(4 + k) }; k += 1; }
                count += 1;
                payload_bytes += 4;
            }
        } else if fam == AF_INET6_DARWIN && !sa.is_null() {
            if 8usize.wrapping_add(count + 1).wrapping_add(payload_bytes + 16) <= cap {
                fams[count] = 6;
                let mut k = 0usize;
                while k < 16 { addrs[count][k] = unsafe { *sa.add(8 + k) }; k += 1; }
                count += 1;
                payload_bytes += 16;
            }
        }
        cur = unsafe { *(cur.add(40) as *const *mut u8) };
    }
    let fai: FreeAddrInfoFn = unsafe { core::mem::transmute(fai_raw) };
    fai(res);
    if count == 0 {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
    let total = 8usize.wrapping_add(count).wrapping_add(payload_bytes);
    unsafe {
        *(out as *mut u32) = total as u32;
        *(out.add(4) as *mut u32) = count as u32;
        let mut idx = 0usize;
        while idx < count { *out.add(8 + idx) = fams[idx]; idx += 1; }
        let mut pos = 8usize.wrapping_add(count);
        idx = 0;
        while idx < count {
            let alen = if fams[idx] == 6 { 16usize } else { 4usize };
            let mut k = 0usize;
            while k < alen { *out.add(pos + k) = addrs[idx][k]; k += 1; }
            pos = pos.wrapping_add(alen);
            idx += 1;
        }
        complete_inline(ov, 0, 0, total as u64);
    }
}

extern "C" fn abi_net_cert_verify(
    ov: *mut Overlapped,
    host_name: *const u8,
    host_len: usize,
    der: *const u8,
    der_len: usize,
) {
    if der.is_null() || der_len < 4 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let host = unsafe { *host_ptr() };
    let (load_lib, get_proc) = match (host.load_library, host.get_proc_address) {
        (Some(l), Some(g)) => (l, g),
        _ => {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
    };
    let cf = load_lib(b"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation\0".as_ptr(), RTLD_LAZY);
    let sec = load_lib(b"/System/Library/Frameworks/Security.framework/Security\0".as_ptr(), RTLD_LAZY);
    if cf.is_null() || sec.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let p_cf_data = get_proc(cf, b"CFDataCreate\0".as_ptr());
    let p_cf_rel = get_proc(cf, b"CFRelease\0".as_ptr());
    let p_cf_str = get_proc(cf, b"CFStringCreateWithBytes\0".as_ptr());
    let p_cf_arr = get_proc(cf, b"CFArrayCreate\0".as_ptr());
    let p_sec_cert = get_proc(sec, b"SecCertificateCreateWithData\0".as_ptr());
    let p_sec_ssl = get_proc(sec, b"SecPolicyCreateSSL\0".as_ptr());
    let p_sec_pol = get_proc(sec, b"SecPolicyCreateBasicX509\0".as_ptr());
    let p_sec_trust = get_proc(sec, b"SecTrustCreateWithCertificates\0".as_ptr());
    let p_sec_eval = get_proc(sec, b"SecTrustEvaluateWithError\0".as_ptr());
    if p_cf_data.is_null() || p_cf_rel.is_null() || p_sec_cert.is_null() || p_sec_pol.is_null() || p_sec_trust.is_null() || p_sec_eval.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    type CfDataCreateFn = extern "C" fn(*mut u8, *const u8, isize) -> *mut u8;
    type CfReleaseFn = extern "C" fn(*mut u8);
    type CfStrBytesFn = extern "C" fn(*mut u8, *const u8, isize, u32, u8) -> *mut u8;
    type CfArrayCreateFn = extern "C" fn(*mut u8, *const *mut u8, isize, *const u8) -> *mut u8;
    type SecCertCreateFn = extern "C" fn(*mut u8, *mut u8) -> *mut u8;
    type SecPolicySslFn = extern "C" fn(u8, *mut u8) -> *mut u8;
    type SecPolicyBasicFn = extern "C" fn() -> *mut u8;
    type SecTrustCreateFn = extern "C" fn(*mut u8, *mut u8, *mut *mut u8) -> i32;
    type SecTrustEvalFn = extern "C" fn(*mut u8, *mut *mut u8) -> u8;

    let cf_data: CfDataCreateFn = unsafe { core::mem::transmute(p_cf_data) };
    let cf_rel: CfReleaseFn = unsafe { core::mem::transmute(p_cf_rel) };
    let sec_cert: SecCertCreateFn = unsafe { core::mem::transmute(p_sec_cert) };
    let sec_trust: SecTrustCreateFn = unsafe { core::mem::transmute(p_sec_trust) };
    let sec_eval: SecTrustEvalFn = unsafe { core::mem::transmute(p_sec_eval) };

    let mut certs: [*mut u8; 16] = [ptr::null_mut(); 16];
    let mut cert_n: usize = 0;

    if unsafe { *der } == 0x30 {
        let data = cf_data(ptr::null_mut(), der, der_len as isize);
        if !data.is_null() {
            let c = sec_cert(ptr::null_mut(), data);
            cf_rel(data);
            if !c.is_null() { certs[0] = c; cert_n = 1; }
        }
    } else if der_len >= 8 {
        let count = unsafe { *(der as *const u32) } as usize;
        let hdr_bytes = 4usize.wrapping_add(count.wrapping_mul(4));
        if count > 0 && count <= 16 && hdr_bytes <= der_len {
            let mut off = hdr_bytes;
            let mut idx = 0usize;
            while idx < count {
                let clen = unsafe { *(der.add(4 + idx * 4) as *const u32) } as usize;
                if off.wrapping_add(clen) > der_len { break; }
                let data = cf_data(ptr::null_mut(), unsafe { der.add(off) }, clen as isize);
                if !data.is_null() {
                    let c = sec_cert(ptr::null_mut(), data);
                    cf_rel(data);
                    if !c.is_null() { certs[cert_n] = c; cert_n += 1; }
                }
                off = off.wrapping_add(clen);
                idx += 1;
            }
        }
    }
    if cert_n == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }

    let mut cf_host: *mut u8 = ptr::null_mut();
    let pol = if !host_name.is_null() && host_len > 0 && !p_cf_str.is_null() && !p_sec_ssl.is_null() {
        let cf_str: CfStrBytesFn = unsafe { core::mem::transmute(p_cf_str) };
        let sec_ssl: SecPolicySslFn = unsafe { core::mem::transmute(p_sec_ssl) };
        // kCFStringEncodingUTF8 = 0x08000100
        cf_host = cf_str(ptr::null_mut(), host_name, host_len as isize, 0x0800_0100, 0);
        sec_ssl(1, cf_host)
    } else {
        let sec_pol: SecPolicyBasicFn = unsafe { core::mem::transmute(p_sec_pol) };
        sec_pol()
    };

    let cert_arg = if cert_n > 1 && !p_cf_arr.is_null() {
        let cf_arr: CfArrayCreateFn = unsafe { core::mem::transmute(p_cf_arr) };
        cf_arr(ptr::null_mut(), certs.as_ptr(), cert_n as isize, ptr::null())
    } else {
        certs[0]
    };

    let mut trust: *mut u8 = ptr::null_mut();
    let st = sec_trust(cert_arg, pol, &raw mut trust);
    if cert_n > 1 && cert_arg != certs[0] && !cert_arg.is_null() {
        cf_rel(cert_arg);
    }
    let mut ci = 0usize;
    while ci < cert_n { cf_rel(certs[ci]); ci += 1; }
    if !pol.is_null() { cf_rel(pol); }
    if !cf_host.is_null() { cf_rel(cf_host); }
    if st != 0 || trust.is_null() {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let mut err_ref: *mut u8 = ptr::null_mut();
    let ok = sec_eval(trust, &raw mut err_ref) != 0;
    if !err_ref.is_null() { cf_rel(err_ref); }
    cf_rel(trust);
    unsafe { complete_inline(ov, 0, 0, if ok { 1 } else { 0 }); }
}

extern "C" fn abi_signal_wait(ov: *mut Overlapped, signum: u32) {
    if signum == 0 || signum >= 32 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let kq = unsafe { (*s).kq_fd };
    let ke_raw = unsafe { (*s).p_kevent };
    if kq < 0 || ke_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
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
    let op_idx = match unsafe { alloc_op(s) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    unsafe {
        (*s).ops[op_idx].kind = OP_SIGNAL_WAIT;
        (*s).ops[op_idx].guest_ov = ov;
        (*s).ops[op_idx].arg_u32 = signum;
    }
    let sig_raw = unsafe { (*s).p_signal };
    if !sig_raw.is_null() {
        let sig_fn: SignalFn = unsafe { core::mem::transmute(sig_raw) };
        let _ = sig_fn(signum as i32, 1); // SIG_IGN = 1 so kqueue receives EVFILT_SIGNAL
    }
    let ke_fn: KeventFn = unsafe { core::mem::transmute(ke_raw) };
    let ev = Kevent {
        ident: signum as usize,
        filter: EVFILT_SIGNAL,
        flags: EV_ADD | EV_ENABLE | EV_ONESHOT,
        fflags: 0,
        data: 0,
        udata: op_idx.wrapping_add(1),
    };
    let _ = ke_fn(kq, (&raw const ev) as *const u8, 1, ptr::null_mut(), 0, ptr::null());
}

extern "C" fn abi_watch_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    let kq = unsafe { (*s).kq_fd };
    let ke_raw = unsafe { (*s).p_kevent };
    if kq < 0 || ke_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    if buf.is_null() || len < 16 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let fd = match unsafe { resolve_fd(s, handle) } {
        Some(f) => f,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let op_idx = match unsafe { alloc_op(s) } {
        Some(i) => i,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    unsafe {
        (*s).ops[op_idx].kind = OP_WATCH;
        (*s).ops[op_idx].guest_ov = ov;
        (*s).ops[op_idx].fd = fd;
        (*s).ops[op_idx].buf = buf;
        (*s).ops[op_idx].len = len;
    }
    let ke_fn: KeventFn = unsafe { core::mem::transmute(ke_raw) };
    let ev = Kevent {
        ident: fd as usize,
        filter: EVFILT_VNODE,
        flags: EV_ADD | EV_ENABLE | EV_ONESHOT,
        fflags: NOTE_VNODE_ALL,
        data: 0,
        udata: op_idx.wrapping_add(1),
    };
    let _ = ke_fn(kq, (&raw const ev) as *const u8, 1, ptr::null_mut(), 0, ptr::null());
}

extern "C" fn abi_tty_set_mode(handle: u64, raw_mode: u32) {
    let s = unsafe { state_ptr() };
    let g_raw = unsafe { (*s).p_tcgetattr };
    let s_raw = unsafe { (*s).p_tcsetattr };
    if g_raw.is_null() || s_raw.is_null() {
        return;
    }
    let fd = match unsafe { resolve_fd(s, handle) } {
        Some(f) => f,
        None => return,
    };
    let tcg: TcgetattrFn = unsafe { core::mem::transmute(g_raw) };
    let tcs: TcsetattrFn = unsafe { core::mem::transmute(s_raw) };
    let mut tio = [0u8; 72]; // Darwin struct termios is 72 bytes on 64-bit
    if tcg(fd, tio.as_mut_ptr()) != 0 {
        return;
    }
    unsafe {
        if (*s).has_saved_termios == 0 {
            let mut i = 0usize;
            while i < 72 { (*s).saved_termios[i] = tio[i]; i += 1; }
            (*s).has_saved_termios = 1;
        }
        if raw_mode != 0 {
            // Darwin 64-bit termios: c_iflag(+0, u64), c_oflag(+8, u64), c_cflag(+16, u64), c_lflag(+24, u64), c_cc(+32, [u8;20])
            let iflag = *(tio.as_ptr() as *const u64);
            let lflag = *(tio.as_ptr().add(24) as *const u64);
            // Clear ICRNL(0x100) | IXON(0x200) on c_iflag; ECHO(0x08) | ICANON(0x100) | ISIG(0x80) | IEXTEN(0x400) on c_lflag
            *(tio.as_mut_ptr() as *mut u64) = iflag & !(0x100u64 | 0x200u64);
            *(tio.as_mut_ptr().add(24) as *mut u64) = lflag & !(0x08u64 | 0x80u64 | 0x100u64 | 0x400u64);
            tio[32 + 16] = 1; // VMIN = 16 on Darwin
            tio[32 + 17] = 0; // VTIME = 17 on Darwin
            let _ = tcs(fd, 0, tio.as_ptr()); // TCSANOW = 0
        } else {
            let _ = tcs(fd, 0, (*s).saved_termios.as_ptr());
        }
    }
}

extern "C" fn abi_tty_get_size(handle: u64) -> u32 {
    let s = unsafe { state_ptr() };
    let io_raw = unsafe { (*s).p_ioctl };
    if io_raw.is_null() {
        return (80 << 16) | 24;
    }
    let fd = match unsafe { resolve_fd(s, handle) } {
        Some(f) => f,
        None => return (80 << 16) | 24,
    };
    let ioctl: IoctlFn = unsafe { core::mem::transmute(io_raw) };
    let mut ws = [0u16; 4]; // winsize: row, col, xpixel, ypixel
    if ioctl(fd, TIOCGWINSZ_DARWIN, ws.as_mut_ptr() as *mut u8) != 0 {
        return (80 << 16) | 24;
    }
    let cols = if ws[1] > 0 { ws[1] as u32 } else { 80 };
    let rows = if ws[0] > 0 { ws[0] as u32 } else { 24 };
    (cols << 16) | (rows & 0xffff)
}

extern "C" fn abi_tty_set_size(handle: u64, cols: u32, rows: u32) -> u32 {
    if cols == 0 || rows == 0 || cols > 32767 || rows > 32767 {
        return ERROR_INVALID;
    }
    let s = unsafe { state_ptr() };
    let io_raw = unsafe { (*s).p_ioctl };
    if io_raw.is_null() {
        return ERROR_NOTTY;
    }
    let fd = match unsafe { resolve_fd(s, handle) } {
        Some(f) => f,
        None => return ERROR_BADF,
    };
    let ioctl: IoctlFn = unsafe { core::mem::transmute(io_raw) };
    let mut ws = [rows as u16, cols as u16, 0u16, 0u16];
    if ioctl(fd, TIOCSWINSZ_DARWIN, ws.as_mut_ptr() as *mut u8) == 0 {
        0
    } else {
        ERROR_NOTTY
    }
}

unsafe fn capture_system_info_hash(s: *mut PalState) -> u64 {
    let raw = unsafe { (*s).p_lstat };
    if raw.is_null() {
        return 0;
    }
    let f: StatFn = unsafe { core::mem::transmute(raw) };
    let mut st = core::mem::MaybeUninit::<DarwinStat>::uninit();
    if f(b"/etc/localtime\0".as_ptr(), st.as_mut_ptr()) != 0 {
        return 0;
    }
    let st_ref = unsafe { &*st.as_ptr() };
    (st_ref.st_ino ^ (st_ref.mtime_sec as u64)).wrapping_mul(0x100000001b3)
}

extern "C" fn abi_system_info_wait(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    if unsafe { (*s).has_system_info_hash } == 0 {
        unsafe {
            (*s).system_info_hash = capture_system_info_hash(s);
            (*s).has_system_info_hash = 1;
        }
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_SYSTEM_INFO_WAIT;
            (*s).ops[op_idx].guest_ov = ov;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_process_pipe(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_pipe };
    if raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let f: PipeFn = unsafe { core::mem::transmute(raw) };
    let mut fds: [i32; 2] = [-1, -1];
    if f(fds.as_mut_ptr()) != 0 {
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
        return;
    }
    let r_tok = match unsafe { alloc_handle(s, fds[0], HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    let w_tok = match unsafe { alloc_handle(s, fds[1], HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            abi_handle_close(r_tok);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    unsafe { complete_inline(ov, 0, 0, (w_tok << 32) | (r_tok & 0xffff_ffff)); }
}

extern "C" fn abi_fd_isatty(fd: u32) -> u32 {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_isatty };
    if raw.is_null() {
        return 0;
    }
    let real_fd = match unsafe { resolve_fd(s, fd as u64) } {
        Some(f) => f,
        None => return 0,
    };
    let f: IsattyFn = unsafe { core::mem::transmute(raw) };
    if f(real_fd) != 0 { 1 } else { 0 }
}

unsafe fn poll_pending_ops(s: *mut PalState) {
    let now = unsafe { monotonic_ns(s) };
    let mut has_min = false;
    let mut min_wait_ns: u64 = 0;
    let mut fired = false;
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
                    fired = true;
                } else {
                    let rem = dl - now;
                    if !has_min || rem < min_wait_ns {
                        has_min = true;
                        min_wait_ns = rem;
                    }
                }
            } else if kind == OP_WAIT_PROC {
                let wp_raw = unsafe { (*s).p_waitpid };
                if !wp_raw.is_null() {
                    let wp_fn: WaitpidFn = unsafe { core::mem::transmute(wp_raw) };
                    let pid = unsafe { (*s).ops[i].fd };
                    let mut status: i32 = 0;
                    let wr = wp_fn(pid, &raw mut status, WNOHANG);
                    if wr != 0 {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe { free_op(s, i); }
                        if wr < 0 {
                            unsafe { complete_inline(gov, last_errno(s), 0, 0); }
                        } else {
                            let code = ((status >> 8) & 0xff) as u64;
                            unsafe { complete_inline(gov, 0, 0, code); }
                        }
                        fired = true;
                    } else if !has_min || min_wait_ns > 5_000_000 {
                        has_min = true;
                        min_wait_ns = 5_000_000;
                    }
                }
            } else if kind == OP_SYSTEM_INFO_WAIT {
                let cur_h = unsafe { capture_system_info_hash(s) };
                if cur_h != unsafe { (*s).system_info_hash } {
                    unsafe {
                        (*s).system_info_hash = cur_h;
                        (*s).system_info_version = (*s).system_info_version.wrapping_add(1);
                    }
                    let mut wi = 0usize;
                    while wi < MAX_OPS {
                        if unsafe { (*s).ops[wi].used != 0 && (*s).ops[wi].kind == OP_SYSTEM_INFO_WAIT } {
                            let gov = unsafe { (*s).ops[wi].guest_ov };
                            unsafe {
                                free_op(s, wi);
                                complete_inline(gov, 0, 0, 0);
                            }
                        }
                        wi = wi.wrapping_add(1);
                    }
                    fired = true;
                } else if !has_min || min_wait_ns > 100_000_000 {
                    has_min = true;
                    min_wait_ns = 100_000_000;
                }
            }
        }
        i = i.wrapping_add(1);
    }
    if fired {
        return;
    }
    let kq = unsafe { (*s).kq_fd };
    let ke_raw = unsafe { (*s).p_kevent };
    if kq >= 0 && !ke_raw.is_null() {
        let ke_fn: KeventFn = unsafe { core::mem::transmute(ke_raw) };
        let ts = Timespec {
            sec: (min_wait_ns / 1_000_000_000) as i64,
            nsec: (min_wait_ns % 1_000_000_000) as i64,
        };
        let ts_ptr = if has_min { &raw const ts } else { ptr::null() };
        let mut evs = core::mem::MaybeUninit::<[Kevent; 8]>::uninit();
        let nev = ke_fn(kq, ptr::null(), 0, evs.as_mut_ptr() as *mut u8, 8, ts_ptr);
        if nev > 0 {
            let ev_ptr = evs.as_ptr() as *const Kevent;
            let mut ei = 0isize;
            while ei < nev as isize {
                let udata = unsafe { (*ev_ptr.offset(ei)).udata };
                if udata > 0 && udata <= MAX_OPS {
                    let oi = udata - 1;
                    if unsafe { (*s).ops[oi].used } != 0 {
                        let kind = unsafe { (*s).ops[oi].kind };
                        let fd = unsafe { (*s).ops[oi].fd };
                        let gov = unsafe { (*s).ops[oi].guest_ov };
                        let arg_u32 = unsafe { (*s).ops[oi].arg_u32 };
                        if kind == OP_ACCEPT {
                            let ac_raw = unsafe { (*s).p_accept };
                            let cl_raw = unsafe { (*s).p_close };
                            if !ac_raw.is_null() && !cl_raw.is_null() {
                                let ac_fn: AcceptFn = unsafe { core::mem::transmute(ac_raw) };
                                let cfd = ac_fn(fd, ptr::null_mut(), ptr::null_mut());
                                if cfd >= 0 {
                                    unsafe { set_darwin_nonblock(s, cfd); }
                                    unsafe { free_op(s, oi); }
                                    match unsafe { alloc_handle(s, cfd, HANDLE_SOCKET) } {
                                        Some(tok) => unsafe { complete_inline(gov, 0, 0, tok); },
                                        None => {
                                            let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                                            let _ = cl_fn(cfd);
                                            unsafe { complete_inline(gov, ERROR_NOMEM, 0, 0); }
                                        }
                                    }
                                } else if unsafe { raw_errno(s) } != DARWIN_EAGAIN {
                                    unsafe {
                                        free_op(s, oi);
                                        complete_inline(gov, last_errno(s), 0, 0);
                                    }
                                } else {
                                    unsafe { kq_reg(s, fd, EVFILT_READ, oi); }
                                }
                            }
                        } else if kind == OP_NET_CONNECT {
                            let mut so_err: i32 = 0;
                            let mut slen: u32 = 4;
                            let gso_raw = unsafe { (*s).p_getsockopt };
                            if !gso_raw.is_null() {
                                let gso: GetSockOptFn = unsafe { core::mem::transmute(gso_raw) };
                                let _ = gso(fd, SOL_SOCKET, SO_ERROR, (&raw mut so_err) as *mut u8, &raw mut slen);
                            }
                            unsafe { free_op(s, oi); }
                            if so_err != 0 {
                                let cl_raw = unsafe { (*s).p_close };
                                if !cl_raw.is_null() {
                                    let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                                    let _ = cl_fn(fd);
                                }
                                unsafe { complete_inline(gov, map_darwin_errno(so_err), 0, 0); }
                            } else {
                                match unsafe { alloc_handle(s, fd, HANDLE_SOCKET) } {
                                    Some(tok) => unsafe { complete_inline(gov, 0, arg_u32 as u64, tok); },
                                    None => {
                                        let cl_raw = unsafe { (*s).p_close };
                                        if !cl_raw.is_null() {
                                            let cl_fn: CloseFn = unsafe { core::mem::transmute(cl_raw) };
                                            let _ = cl_fn(fd);
                                        }
                                        unsafe { complete_inline(gov, ERROR_NOMEM, 0, 0); }
                                    }
                                }
                            }
                        } else if kind == OP_SIGNAL_WAIT {
                            unsafe {
                                free_op(s, oi);
                                complete_inline(gov, 0, 0, 0);
                            }
                        } else if kind == OP_WATCH {
                            let buf = unsafe { (*s).ops[oi].buf };
                            let len = unsafe { (*s).ops[oi].len };
                            unsafe { free_op(s, oi); }
                            if !buf.is_null() && len >= 16 {
                                unsafe {
                                    *(buf as *mut u32) = 1u32 << 31; // WATCH_EVENT_RESCAN
                                    *(buf.add(4) as *mut u32) = 0;
                                    *(buf.add(8) as *mut u32) = 0;
                                    *(buf.add(12) as *mut u32) = 0;
                                    complete_inline(gov, 0, 0, 16);
                                }
                            } else {
                                unsafe { complete_inline(gov, ERROR_IO, 0, 0); }
                            }
                        } else if kind == OP_READ_FD || kind == OP_WRITE_FD {
                            let buf = unsafe { (*s).ops[oi].buf };
                            let len = unsafe { (*s).ops[oi].len };
                            let n = if kind == OP_READ_FD {
                                let rr = unsafe { (*s).p_read };
                                if !rr.is_null() {
                                    let f: ReadFn = unsafe { core::mem::transmute(rr) };
                                    f(fd, buf, len)
                                } else { -1 }
                            } else {
                                let wr = unsafe { (*s).p_write };
                                if !wr.is_null() {
                                    let f: WriteFn = unsafe { core::mem::transmute(wr) };
                                    f(fd, buf, len)
                                } else { -1 }
                            };
                            if n < 0 {
                                let re = unsafe { raw_errno(s) };
                                if re == DARWIN_EAGAIN {
                                    unsafe { kq_reg(s, fd, if kind == OP_READ_FD { EVFILT_READ } else { EVFILT_WRITE }, oi); }
                                } else {
                                    unsafe {
                                        free_op(s, oi);
                                        complete_inline(gov, map_darwin_errno(re), 0, 0);
                                    }
                                }
                            } else {
                                unsafe {
                                    free_op(s, oi);
                                    complete_inline(gov, 0, 0, n as u64);
                                }
                            }
                        }
                    }
                }
                ei = ei.wrapping_add(1);
            }
        }
    } else if has_min {
        let poll_raw = unsafe { (*s).p_poll };
        if !poll_raw.is_null() {
            let pfn: PollFn = unsafe { core::mem::transmute(poll_raw) };
            let ms = (min_wait_ns / 1_000_000) as i32;
            let _ = pfn(ptr::null_mut(), 0, if ms < 1 { 1 } else { ms });
        }
    }
    let after = unsafe { monotonic_ns(s) };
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
        let mut idx = 0usize;
        while idx < MAX_HANDLES {
            (*s).handles[idx].used = 0;
            (*s).handles[idx].fd = -1;
            idx = idx.wrapping_add(1);
        }
        idx = 0;
        while idx < MAX_OPS {
            (*s).ops[idx].used = 0;
            (*s).ops[idx].kind = OP_NONE;
            idx = idx.wrapping_add(1);
        }
    }

    let load_lib = match host.load_library {
        Some(f) => f,
        None => return 10,
    };
    let get_proc = match host.get_proc_address {
        Some(f) => f,
        None => return 11,
    };

    let libsys = load_lib(b"/usr/lib/libSystem.B.dylib\0".as_ptr(), RTLD_LAZY);
    if libsys.is_null() {
        return 12;
    }
    unsafe {
        (*s).libsystem = libsys;
        (*s).p_mmap = get_proc(libsys, b"mmap\0".as_ptr());
        (*s).p_mprotect = get_proc(libsys, b"mprotect\0".as_ptr());
        (*s).p_munmap = get_proc(libsys, b"munmap\0".as_ptr());
        (*s).p_read = get_proc(libsys, b"read\0".as_ptr());
        (*s).p_write = get_proc(libsys, b"write\0".as_ptr());
        (*s).p_pread = get_proc(libsys, b"pread\0".as_ptr());
        (*s).p_pwrite = get_proc(libsys, b"pwrite\0".as_ptr());
        (*s).p_open = get_proc(libsys, b"open\0".as_ptr());
        (*s).p_lseek = get_proc(libsys, b"lseek\0".as_ptr());
        (*s).p_ftruncate = get_proc(libsys, b"ftruncate\0".as_ptr());
        (*s).p_close = get_proc(libsys, b"close\0".as_ptr());
        (*s).p_mkdir = get_proc(libsys, b"mkdir\0".as_ptr());
        (*s).p_unlink = get_proc(libsys, b"unlink\0".as_ptr());
        (*s).p_rmdir = get_proc(libsys, b"rmdir\0".as_ptr());
        (*s).p_rename = get_proc(libsys, b"rename\0".as_ptr());
        (*s).p_link = get_proc(libsys, b"link\0".as_ptr());
        (*s).p_symlink = get_proc(libsys, b"symlink\0".as_ptr());
        (*s).p_readlink = get_proc(libsys, b"readlink\0".as_ptr());
        (*s).p_chmod = get_proc(libsys, b"chmod\0".as_ptr());
        (*s).p_getcwd = get_proc(libsys, b"getcwd\0".as_ptr());
        (*s).p_chdir = get_proc(libsys, b"chdir\0".as_ptr());
        (*s).p_pipe = get_proc(libsys, b"pipe\0".as_ptr());
        (*s).p_isatty = get_proc(libsys, b"isatty\0".as_ptr());
        (*s).p_clock_gettime = get_proc(libsys, b"clock_gettime\0".as_ptr());
        (*s).p_arc4random_buf = get_proc(libsys, b"arc4random_buf\0".as_ptr());
        (*s).p_poll = get_proc(libsys, b"poll\0".as_ptr());
        (*s).p_exit = get_proc(libsys, b"_exit\0".as_ptr());
        (*s).p_errno = get_proc(libsys, b"__error\0".as_ptr());
        (*s).p_socket = get_proc(libsys, b"socket\0".as_ptr());
        (*s).p_setsockopt = get_proc(libsys, b"setsockopt\0".as_ptr());
        (*s).p_getsockopt = get_proc(libsys, b"getsockopt\0".as_ptr());
        (*s).p_bind = get_proc(libsys, b"bind\0".as_ptr());
        (*s).p_listen = get_proc(libsys, b"listen\0".as_ptr());
        (*s).p_getsockname = get_proc(libsys, b"getsockname\0".as_ptr());
        (*s).p_connect = get_proc(libsys, b"connect\0".as_ptr());
        (*s).p_accept = get_proc(libsys, b"accept\0".as_ptr());
        #[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
        {
            (*s).p_stat = get_proc(libsys, b"stat$INODE64\0".as_ptr());
            (*s).p_lstat = get_proc(libsys, b"lstat$INODE64\0".as_ptr());
            (*s).p_readdir = get_proc(libsys, b"readdir$INODE64\0".as_ptr());
        }
        #[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
        {
            (*s).p_stat = get_proc(libsys, b"stat\0".as_ptr());
            (*s).p_lstat = get_proc(libsys, b"lstat\0".as_ptr());
            (*s).p_readdir = get_proc(libsys, b"readdir\0".as_ptr());
        }
        (*s).p_fdopendir = get_proc(libsys, b"fdopendir\0".as_ptr());
        (*s).p_closedir = get_proc(libsys, b"closedir\0".as_ptr());
        (*s).p_posix_spawnp = get_proc(libsys, b"posix_spawnp\0".as_ptr());
        (*s).p_waitpid = get_proc(libsys, b"waitpid\0".as_ptr());
        (*s).p_kill = get_proc(libsys, b"kill\0".as_ptr());
        (*s).p_kevent = get_proc(libsys, b"kevent\0".as_ptr());
        (*s).p_fcntl = get_proc(libsys, b"fcntl\0".as_ptr());
        (*s).p_utimensat = get_proc(libsys, b"utimensat\0".as_ptr());
        (*s).p_signal = get_proc(libsys, b"signal\0".as_ptr());
        (*s).p_ioctl = get_proc(libsys, b"ioctl\0".as_ptr());
        (*s).p_tcgetattr = get_proc(libsys, b"tcgetattr\0".as_ptr());
        (*s).p_tcsetattr = get_proc(libsys, b"tcsetattr\0".as_ptr());
        (*s).p_fa_init = get_proc(libsys, b"posix_spawn_file_actions_init\0".as_ptr());
        (*s).p_fa_destroy = get_proc(libsys, b"posix_spawn_file_actions_destroy\0".as_ptr());
        (*s).p_fa_dup2 = get_proc(libsys, b"posix_spawn_file_actions_adddup2\0".as_ptr());
        (*s).p_fa_close = get_proc(libsys, b"posix_spawn_file_actions_addclose\0".as_ptr());
        (*s).p_fa_chdir = get_proc(libsys, b"posix_spawn_file_actions_addchdir_np\0".as_ptr());
        (*s).p_ns_get_environ = get_proc(libsys, b"_NSGetEnviron\0".as_ptr());
        (*s).p_getaddrinfo = get_proc(libsys, b"getaddrinfo\0".as_ptr());
        (*s).p_freeaddrinfo = get_proc(libsys, b"freeaddrinfo\0".as_ptr());
        (*s).has_saved_termios = 0;
        (*s).has_system_info_hash = 0;
        (*s).system_info_version = 1;
        (*s).system_info_hash = 0;
        (*s).kq_fd = -1;
        let kq_raw = get_proc(libsys, b"kqueue\0".as_ptr());
        if !kq_raw.is_null() {
            let kq_fn: KqueueFn = core::mem::transmute(kq_raw);
            (*s).kq_fd = kq_fn();
        }
    }

    if host.runtime_slice.is_null()
        || host.runtime_slice_size == 0
        || host.wasm_bytes.is_null()
        || host.wasm_len == 0
    {
        return 13;
    }

    let code_aligned = page_align(host.runtime_slice_size);
    let total_size = PREFIX_ABI_OFFSET.wrapping_add(code_aligned);
    let mem_base = abi_alloc_mem(total_size, 16384, MEM_CODE_JIT_RW);
    if mem_base.is_null() {
        return 14;
    }
    let _ = abi_protect_mem(mem_base, total_size, MEM_CODE_JIT_RW);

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
            net_cert_verify: abi_net_cert_verify,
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
        unsafe { *code_ptr.add(i) = *host.runtime_slice.add(i); }
        i = i.wrapping_add(1);
    }
    let _ = abi_protect_mem(code_ptr, code_aligned, MEM_CODE_EXEC_RX);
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
