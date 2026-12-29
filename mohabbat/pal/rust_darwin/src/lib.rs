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
const ERROR_PERM: u32 = 63;
const ERROR_PIPE: u32 = 64;

const OS_KIND_DARWIN: u16 = 3;
#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const CPU_TYPE_CUR: u16 = 1;
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const CPU_TYPE_CUR: u16 = 2;

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const BUILD_PLATFORM: &[u8] = b"darwin-x64";
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const BUILD_PLATFORM: &[u8] = b"darwin-arm64";

const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOCK_DGRAM: i32 = 2;
const IPPROTO_TCP: i32 = 6;
const IPPROTO_UDP: i32 = 17;
const SOL_SOCKET: i32 = 0xffff;
const SO_REUSEADDR: i32 = 0x0004;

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

const EVFILT_READ: i16 = -1;
const EVFILT_WRITE: i16 = -2;
const EV_ADD: u16 = 0x0001;
const EV_ENABLE: u16 = 0x0004;
const EV_ONESHOT: u16 = 0x0010;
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
    kq_fd: i32,
    _pad_kq: i32,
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

extern "C" fn abi_host_panic(msg: *const u8, len: usize) -> ! {
    let s = unsafe { state_ptr() };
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
    unsafe { (*s).exited = 1; }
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

extern "C" fn abi_get_env(_buf: *mut u8, _cap: usize) -> u64 { 0 }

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

extern "C" fn abi_cancel(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].guest_ov == ov } {
            unsafe {
                free_op(s, i);
                complete_inline(ov, ERROR_CANCELED, 0, 0);
            }
            return;
        }
        i = i.wrapping_add(1);
    }
    unsafe { complete_inline(ov, ERROR_CANCELED, 0, 0); }
}

extern "C" fn abi_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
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
    let n = if is_pos {
        let raw = unsafe { (*s).p_pread };
        if raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let f: PreadFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len, (unsafe { (*ov).continued }) as i64)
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
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, n as u64); }
    }
}

extern "C" fn abi_write(ov: *mut Overlapped, handle: u64, buf: *const u8, len: usize) {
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
        let f: PwriteFn = unsafe { core::mem::transmute(raw) };
        f(fd, buf, len, (unsafe { (*ov).continued }) as i64)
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
        unsafe { complete_inline(ov, last_errno(s), 0, 0); }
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
    let mut pid: i32 = 0;
    let ps_fn: PosixSpawnpFn = unsafe { core::mem::transmute(ps_raw) };
    let rc = ps_fn(&raw mut pid, argv_ptrs[0], ptr::null(), ptr::null(), argv_ptrs.as_ptr(), ptr::null());
    if rc != 0 {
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
    let pso = ov as *mut ProcessSpawnOverlapped;
    unsafe {
        (*pso).child_handle = proc_tok;
        (*pso).pty_handle = 0;
        (*pso).in_handle = 0;
        (*pso).out_handle = 0;
        (*pso).err_handle = 0;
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
    let mut sa = DarwinSockAddrIn {
        len: 16,
        family: AF_INET as u8,
        port_be: ((port as u16) & 0xff).wrapping_shl(8) | (((port as u16) >> 8) & 0xff),
        addr: ip4,
        zero: [0u8; 8],
    };
    let listen_mode = (flags & 1) == 0;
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
    } else if !unsafe { parse_ipv4(name_ptr, name_len, &mut ip4) } {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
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
    let f: IsattyFn = unsafe { core::mem::transmute(raw) };
    if f(fd as i32) != 0 { 1 } else { 0 }
}

extern "C" fn abi_unsup_ov_u64_m_u(ov: *mut Overlapped, _: u64, _: *mut u8, _: usize) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}
extern "C" fn abi_unsup_ov_set_times(ov: *mut Overlapped, _: *const u8, _: usize, _: i64, _: u32, _: i64, _: u32, _: u32) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}
extern "C" fn abi_unsup_ov_2p(ov: *mut Overlapped, _: *const u8, _: usize, _: *const u8, _: usize) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}
extern "C" fn abi_unsup_ov(ov: *mut Overlapped) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}
extern "C" fn abi_unsup_ov_u32(ov: *mut Overlapped, _: u32) {
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
}
extern "C" fn abi_noop_u64_u32(_: u64, _: u32) {}
extern "C" fn abi_zero_u64(_: u64) -> u32 { 0 }
extern "C" fn abi_zero_u64_2u32(_: u64, _: u32, _: u32) -> u32 { 0 }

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
        let wait_ns = if has_min { min_wait_ns } else { 50_000_000 };
        let ts = Timespec {
            sec: (wait_ns / 1_000_000_000) as i64,
            nsec: (wait_ns % 1_000_000_000) as i64,
        };
        let mut evs = core::mem::MaybeUninit::<[Kevent; 8]>::uninit();
        let nev = ke_fn(kq, ptr::null(), 0, evs.as_mut_ptr() as *mut u8, 8, &raw const ts);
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
                            unsafe { free_op(s, oi); }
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
                            unsafe { free_op(s, oi); }
                            if n < 0 {
                                unsafe { complete_inline(gov, last_errno(s), 0, 0); }
                            } else {
                                unsafe { complete_inline(gov, 0, 0, n as u64); }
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
            path_set_times: abi_unsup_ov_set_times,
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
            signal_wait: abi_unsup_ov_u32,
            tty_set_mode: abi_noop_u64_u32,
            tty_get_size: abi_zero_u64,
            tty_set_size: abi_zero_u64_2u32,
            fd_isatty: abi_fd_isatty,
            system_info_wait: abi_unsup_ov,
            watch_read: abi_unsup_ov_u64_m_u,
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
