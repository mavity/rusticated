//! Relocation-free `no_std` Windows PAL compiled via host-native SRK+AOT
//! (`-Z codegen-backend=rustc_codegen_srk -C llvm-args=--emit-flat-pic`).
//!
//! Mirrors `mohabbat/pal/windows/platform.zig` and `mohabbat/pal/abi/guest.zig`
//! with zero `.data.rel.ro` / `.rela.dyn` fixups, calling Win32 FFI pointers
//! resolved from `WindowsPlatformHost` and registering a PC-relative VEH callback.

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
const ERROR_PIPE: u32 = 64;
const ERROR_TIMEDOUT: u32 = 73;

const OS_KIND_WINDOWS: u16 = 1;
#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const CPU_TYPE_CUR: u16 = 1;
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const CPU_TYPE_CUR: u16 = 2;

#[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
const BUILD_PLATFORM: &[u8] = b"windows-amd64";
#[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
const BUILD_PLATFORM: &[u8] = b"windows-arm64";

const STAT_KIND_FILE: u32 = 1;
const STAT_KIND_DIR: u32 = 2;
const STAT_KIND_SYMLINK: u32 = 3;
const PATH_STAT_FLAG_NOFOLLOW: u32 = 1 << 0;
const PATH_SET_TIMES_FLAG_NOFOLLOW: u32 = 1 << 4;

const OPEN_FLAG_CREATE: u32 = 0x40;
const OPEN_FLAG_EXCL: u32 = 0x80;
const OPEN_FLAG_TRUNC: u32 = 0x200;
const OPEN_FLAG_APPEND: u32 = 0x400;
const OPEN_FLAG_DIRECTORY: u32 = 0x2000;
const PATH_REMOVE_FLAG_DIR: u32 = 1 << 0;

const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const FILE_SHARE_ALL: u32 = 0x0000_0007;
const CREATE_NEW: u32 = 1;
const CREATE_ALWAYS: u32 = 2;
const OPEN_EXISTING: u32 = 3;
const OPEN_ALWAYS: u32 = 4;
const TRUNCATE_EXISTING: u32 = 5;
const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;
const FSCTL_GET_REPARSE_POINT: u32 = 0x0009_00A8;
const FILE_TYPE_DISK: u32 = 1;
const AF_INET6: i32 = 23;
const WSA_FLAG_OVERLAPPED: u32 = 0x01;
const PIPE_ACCESS_INBOUND_OV: u32 = 0x0000_0001 | FILE_FLAG_OVERLAPPED;
const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
const SYMBOLIC_LINK_FLAG_DIRECTORY: u32 = 0x1;
const SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE: u32 = 0x2;
const HANDLE_FLAG_INHERIT: u32 = 0x1;
const STARTF_USESTDHANDLES: u32 = 0x0000_0100;
const EXTENDED_STARTUPINFO_PRESENT: u32 = 0x0008_0000;
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x0002_0016;

const MAX_HANDLES: usize = 256;
const MAX_OPS: usize = 192;
const OP_NONE: u8 = 0;
const OP_TIMER: u8 = 1;
const OP_WATCH: u8 = 2;
const OP_WAIT_PROC: u8 = 3;
const OP_ACCEPT: u8 = 4;
const OP_NET_CONNECT: u8 = 5;
const OP_SOCK_READ: u8 = 6;
const OP_SOCK_WRITE: u8 = 7;
const OP_PIPE_READ: u8 = 8;
const OP_SIGNAL_WAIT: u8 = 9;
const OP_SYSTEM_INFO_WAIT: u8 = 10;
const OP_STDIN_READ: u8 = 11;
const OP_ASYNC_WORKER: u8 = 12;
const OP_IOCP_READ: u8 = 13;
const OP_IOCP_WRITE: u8 = 14;
const OP_IOCP_WATCH: u8 = 15;

const WORK_NONE: u8 = 0;
const WORK_PATH_OPEN: u8 = 1;
const WORK_PATH_STAT: u8 = 2;
const WORK_DIR_READ: u8 = 3;

const WORKER_THREADS: usize = 4;
const WORK_Q_CAP: usize = 256;

const FIONBIO: u32 = 0x8004_667E;
const WSAEWOULDBLOCK: i32 = 10035;
const WSAEINPROGRESS: i32 = 10036;
const WSAEISCONN: i32 = 10056;

const FILE_WRITE_ATTRIBUTES: u32 = 0x0100;

const HANDLE_FILE: u8 = 1;
const HANDLE_DIR: u8 = 2;
const HANDLE_PIPE: u8 = 3;
const HANDLE_SOCKET: u8 = 4;
const HANDLE_PROC: u8 = 5;
const HANDLE_PTY: u8 = 6;

const EXCEPTION_ACCESS_VIOLATION: u32 = 0xC000_0005;
const EXCEPTION_CONTINUE_EXECUTION: i32 = -1;
const EXCEPTION_CONTINUE_SEARCH: i32 = 0;

const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOCK_DGRAM: i32 = 2;
const IPPROTO_TCP: i32 = 6;
const IPPROTO_UDP: i32 = 17;
const SOL_SOCKET: i32 = 0xffff;
const SO_REUSEADDR: i32 = 0x0004;
const WAIT_OBJECT_0: u32 = 0;
const STILL_ACTIVE: u32 = 259;

const MAX_RESERVES: usize = 16;

const INVALID_HANDLE_VALUE: usize = usize::MAX;

const MEM_COMMIT: u32 = 0x1000;
const MEM_RESERVE: u32 = 0x2000;
const MEM_RELEASE: u32 = 0x8000;
const PAGE_NOACCESS: u32 = 0x01;
const PAGE_READWRITE: u32 = 0x04;
const PAGE_EXECUTE_READ: u32 = 0x20;

const STD_INPUT_HANDLE: u32 = (-10i32) as u32;
const STD_OUTPUT_HANDLE: u32 = (-11i32) as u32;
const STD_ERROR_HANDLE: u32 = (-12i32) as u32;

unsafe extern "C" {
    fn __srk_blob_origin() -> *mut u8;
    fn __srk_dmb();
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}

pub type Handle = *mut u8;

pub type LoadLibraryFn = extern "C" fn(*const u8) -> Handle;
pub type GetProcAddressFn = extern "C" fn(Handle, *const u8) -> *const u8;
pub type AllocFn = extern "C" fn(usize) -> *mut u8;
pub type FreeFn = extern "C" fn(*mut u8);

pub type VirtualAllocFn = extern "C" fn(*mut u8, usize, u32, u32) -> *mut u8;
pub type VirtualProtectFn = extern "C" fn(*mut u8, usize, u32, *mut u32) -> i32;
pub type VirtualFreeFn = extern "C" fn(*mut u8, usize, u32) -> i32;
pub type GetCurrentProcessFn = extern "C" fn() -> Handle;
pub type FlushInstructionCacheFn = extern "C" fn(Handle, *const u8, usize) -> i32;
pub type GetStdHandleFn = extern "C" fn(u32) -> Handle;
pub type ReadFileFn = extern "C" fn(Handle, *mut u8, u32, *mut u32, *mut u8) -> i32;
pub type WriteFileFn = extern "C" fn(Handle, *const u8, u32, *mut u32, *mut u8) -> i32;
pub type CloseHandleFn = extern "C" fn(Handle) -> i32;
pub type GetSystemTimeAsFileTimeFn = extern "C" fn(*mut u64);
pub type SleepFn = extern "C" fn(u32);
pub type ExitProcessFn = extern "C" fn(u32) -> !;
pub type VehHandlerFn = extern "C" fn(*mut u8) -> i32;
pub type AddVehFn = extern "C" fn(u32, VehHandlerFn) -> Handle;
pub type RemoveVehFn = extern "C" fn(Handle) -> u32;
pub type GetLastErrorFn = extern "C" fn() -> u32;
pub type GetTickCount64Fn = extern "C" fn() -> u64;
pub type CreateFileAFn = extern "C" fn(*const u8, u32, u32, *mut u8, u32, u32, Handle) -> Handle;
pub type SetFilePointerExFn = extern "C" fn(Handle, i64, *mut i64, u32) -> i32;
pub type SetEndOfFileFn = extern "C" fn(Handle) -> i32;
pub type GetFileAttributesExAFn = extern "C" fn(*const u8, u32, *mut u8) -> i32;
pub type CreateDirectoryAFn = extern "C" fn(*const u8, *mut u8) -> i32;
pub type RemoveDirectoryAFn = extern "C" fn(*const u8) -> i32;
pub type DeleteFileAFn = extern "C" fn(*const u8) -> i32;
pub type MoveFileExAFn = extern "C" fn(*const u8, *const u8, u32) -> i32;
pub type CreateHardLinkAFn = extern "C" fn(*const u8, *const u8, *mut u8) -> i32;
pub type GetCurrentDirectoryAFn = extern "C" fn(u32, *mut u8) -> u32;
pub type SetCurrentDirectoryAFn = extern "C" fn(*const u8) -> i32;
pub type CreatePipeFn = extern "C" fn(*mut Handle, *mut Handle, *mut u8, u32) -> i32;
pub type GetConsoleModeFn = extern "C" fn(Handle, *mut u32) -> i32;
pub type CreateIoCompletionPortFn = extern "C" fn(Handle, Handle, usize, u32) -> Handle;
pub type GetQueuedCompletionStatusFn = extern "C" fn(Handle, *mut u32, *mut usize, *mut *mut u8, u32) -> i32;
pub type GetQueuedCompletionStatusExFn = extern "C" fn(Handle, *mut OverlappedEntry, u32, *mut u32, u32, i32) -> i32;
pub type GetOverlappedResultFn = extern "C" fn(Handle, *mut WinOverlapped, *mut u32, i32) -> i32;
pub type CancelIoExFn = extern "C" fn(Handle, *mut WinOverlapped) -> i32;
pub type GetFileSizeExFn = extern "C" fn(Handle, *mut i64) -> i32;
pub type CreateNamedPipeAFn = extern "C" fn(*const u8, u32, u32, u32, u32, u32, u32, *mut u8) -> Handle;
pub type ReadDirChangesWFn = extern "C" fn(Handle, *mut u8, u32, i32, u32, *mut u32, *mut WinOverlapped, *mut u8) -> i32;
pub type GetCurrentProcessIdFn = extern "C" fn() -> u32;
pub type WsaSocketAFn = extern "C" fn(i32, i32, i32, *mut u8, u32, u32) -> usize;
pub type WsaRecvFn = extern "C" fn(usize, *mut WsaBuf, u32, *mut u32, *mut u32, *mut WinOverlapped, *mut u8) -> i32;
pub type WsaSendFn = extern "C" fn(usize, *mut WsaBuf, u32, *mut u32, u32, *mut WinOverlapped, *mut u8) -> i32;
pub type BCryptGenRandomFn = extern "C" fn(Handle, *mut u8, u32, u32) -> i32;
pub type GetEnvStringsAFn = extern "C" fn() -> *const u8;
pub type FreeEnvStringsAFn = extern "C" fn(*const u8) -> i32;
pub type WsaStartupFn = extern "C" fn(u16, *mut u8) -> i32;
pub type SocketFn = extern "C" fn(i32, i32, i32) -> usize;
pub type SetSockOptFn = extern "C" fn(usize, i32, i32, *const u8, i32) -> i32;
pub type BindFn = extern "C" fn(usize, *const u8, i32) -> i32;
pub type ListenFn = extern "C" fn(usize, i32) -> i32;
pub type GetSockNameFn = extern "C" fn(usize, *mut u8, *mut i32) -> i32;
pub type ConnectFn = extern "C" fn(usize, *const u8, i32) -> i32;
pub type AcceptFn = extern "C" fn(usize, *mut u8, *mut i32) -> usize;
pub type SendFn = extern "C" fn(usize, *const u8, i32, i32) -> i32;
pub type RecvFn = extern "C" fn(usize, *mut u8, i32, i32) -> i32;
pub type CloseSocketFn = extern "C" fn(usize) -> i32;
pub type IoctlSocketFn = extern "C" fn(usize, u32, *mut u32) -> i32;
pub type WsaGetLastErrorFn = extern "C" fn() -> i32;
pub type CreateProcessAFn = extern "C" fn(
    *const u8, *mut u8, *mut u8, *mut u8, i32, u32, *mut u8, *const u8, *mut u8, *mut u8,
) -> i32;
pub type WaitForSingleObjectFn = extern "C" fn(Handle, u32) -> u32;
pub type GetExitCodeProcessFn = extern "C" fn(Handle, *mut u32) -> i32;
pub type TerminateProcessFn = extern "C" fn(Handle, u32) -> i32;
pub type FindFirstFileAFn = extern "C" fn(*const u8, *mut u8) -> Handle;
pub type FindNextFileAFn = extern "C" fn(Handle, *mut u8) -> i32;
pub type FindCloseFn = extern "C" fn(Handle) -> i32;
pub type GetFinalPathNameByHandleAFn = extern "C" fn(Handle, *mut u8, u32, u32) -> u32;
pub type SetFileTimeFn = extern "C" fn(Handle, *const u64, *const u64, *const u64) -> i32;
pub type FindFirstChangeNotifAFn = extern "C" fn(*const u8, i32, u32) -> Handle;
pub type FindCloseChangeNotifFn = extern "C" fn(Handle) -> i32;
pub type SetHandleInformationFn = extern "C" fn(Handle, u32, u32) -> i32;
pub type PeekNamedPipeFn = extern "C" fn(Handle, *mut u8, u32, *mut u32, *mut u32, *mut u32) -> i32;
pub type GetFileAttributesAFn = extern "C" fn(*const u8) -> u32;
pub type SetFileAttributesAFn = extern "C" fn(*const u8, u32) -> i32;
pub type CreateSymbolicLinkAFn = extern "C" fn(*const u8, *const u8, u32) -> u8;
pub type SetConsoleModeFn = extern "C" fn(Handle, u32) -> i32;
pub type GetConsoleScreenBufInfoFn = extern "C" fn(Handle, *mut u8) -> i32;
pub type CtrlHandlerFn = extern "C" fn(u32) -> i32;
pub type SetConsoleCtrlHandlerFn = extern "C" fn(CtrlHandlerFn, i32) -> i32;
pub type GetTimeZoneInfoFn = extern "C" fn(*mut u8) -> u32;
pub type GetAddrInfoFn = extern "C" fn(*const u8, *const u8, *const u8, *mut *mut u8) -> i32;
pub type FreeAddrInfoFn = extern "C" fn(*mut u8);
pub type CreatePseudoConsoleFn = extern "C" fn(u32, Handle, Handle, u32, *mut Handle) -> i32;
pub type ResizePseudoConsoleFn = extern "C" fn(Handle, u32) -> i32;
pub type ClosePseudoConsoleFn = extern "C" fn(Handle);
pub type InitProcThreadAttrListFn = extern "C" fn(*mut u8, u32, u32, *mut usize) -> i32;
pub type UpdateProcThreadAttrFn = extern "C" fn(*mut u8, u32, usize, *mut u8, usize, *mut u8, *mut usize) -> i32;
pub type DeleteProcThreadAttrListFn = extern "C" fn(*mut u8);
pub type CertCreateCertCtxFn = extern "C" fn(u32, *const u8, u32) -> Handle;
pub type CertFreeCertCtxFn = extern "C" fn(Handle) -> i32;
pub type CertGetCertChainFn = extern "C" fn(Handle, Handle, *mut u8, Handle, *mut u8, u32, *mut u8, *mut Handle) -> i32;
pub type CertVerifyCertChainPolicyFn = extern "C" fn(usize, Handle, *mut u8, *mut u8) -> i32;
pub type CertFreeCertChainFn = extern "C" fn(Handle);
pub type CertOpenStoreFn = extern "C" fn(usize, u32, usize, u32, *const u8) -> Handle;
pub type CertAddEncodedCertFn = extern "C" fn(Handle, u32, *const u8, u32, u32, *mut Handle) -> i32;
pub type CertCloseStoreFn = extern "C" fn(Handle, u32) -> i32;
pub type CreateEventAFn = extern "C" fn(*mut u8, i32, i32, *const u8) -> Handle;
pub type SetEventFn = extern "C" fn(Handle) -> i32;
pub type ThreadStartFn = extern "C" fn(*mut u8) -> u32;
pub type CreateThreadFn = extern "C" fn(*mut u8, usize, ThreadStartFn, *mut u8, u32, *mut u32) -> Handle;
pub type PostQueuedCsFn = extern "C" fn(Handle, u32, usize, *mut u8) -> i32;
pub type CancelSynchronousIoFn = extern "C" fn(Handle) -> i32;
pub type GetFileTypeFn = extern "C" fn(Handle) -> u32;
pub type DeviceIoControlFn = extern "C" fn(Handle, u32, *mut u8, u32, *mut u8, u32, *mut u32, *mut u8) -> i32;
pub type GetEnvVarAFn = extern "C" fn(*const u8, *mut u8, u32) -> u32;
pub type GetTempPathAFn = extern "C" fn(u32, *mut u8) -> u32;
pub type GetComputerNameAFn = extern "C" fn(*mut u8, *mut u32) -> i32;
pub type WaitOrTimerCallbackFn = extern "C" fn(*mut u8, u8);
pub type RegisterWaitFn = extern "C" fn(*mut Handle, Handle, WaitOrTimerCallbackFn, *mut u8, u32, u32) -> i32;
pub type UnregisterWaitExFn = extern "C" fn(Handle, Handle) -> i32;
pub type CreateSemaphoreAFn = extern "C" fn(*mut u8, i32, i32, *const u8) -> Handle;
pub type ReleaseSemaphoreFn = extern "C" fn(Handle, i32, *mut i32) -> i32;
pub type SrwLockFn = extern "C" fn(*mut usize);
pub type ClassifyFaultFn = extern "C" fn(usize, usize) -> usize;

#[repr(C)]
pub struct SecurityAttributes {
    pub n_length: u32,
    pub _pad: u32,
    pub lp_security_descriptor: *mut u8,
    pub b_inherit_handle: i32,
    pub _pad2: u32,
}

#[repr(C)]
pub struct SockAddrIn {
    pub family: u16,
    pub port_be: u16,
    pub addr: [u8; 4],
    pub zero: [u8; 8],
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
#[derive(Clone, Copy)]
struct ReserveRange {
    base: usize,
    len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct WinOverlapped {
    pub internal: usize,
    pub internal_high: usize,
    pub offset: u32,
    pub offset_high: u32,
    pub h_event: Handle,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct OverlappedEntry {
    pub completion_key: usize,
    pub overlapped: *mut WinOverlapped,
    pub internal: usize,
    pub bytes_transferred: u32,
    pub _pad: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct WsaBuf {
    pub len: u32,
    pub _pad: u32,
    pub buf: *mut u8,
}

#[repr(C)]
pub struct Win32FileAttributeData {
    pub file_attributes: u32,
    pub creation_time_lo: u32,
    pub creation_time_hi: u32,
    pub last_access_time_lo: u32,
    pub last_access_time_hi: u32,
    pub last_write_time_lo: u32,
    pub last_write_time_hi: u32,
    pub file_size_hi: u32,
    pub file_size_lo: u32,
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
#[derive(Clone, Copy)]
pub struct WindowsPlatformHost {
    pub load_library: Option<LoadLibraryFn>,
    pub get_proc_address: Option<GetProcAddressFn>,
    pub alloc: Option<AllocFn>,
    pub free: Option<FreeFn>,
    pub runtime_slice: *const u8,
    pub runtime_slice_size: usize,
    pub argv: *const *const u8,
    pub argc: usize,
    pub wasm_payload: *const u8,
    pub wasm_payload_size: usize,
    pub kwemu_payload: *const u8,
    pub kwemu_payload_size: usize,
    pub node_payload: *const u8,
    pub node_payload_size: usize,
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
    raw: Handle,
    find_h: Handle,
    aux: Handle,
    watch_h: Handle,
    pty_tok: u64,
    seq_pos: u64,
    used: u8,
    kind: u8,
    is_overlapped: u8,
    append_mode: u8,
    dir_done: u8,
    dir_has_pending: u8,
    dir_pending_kind: u8,
    dir_pending_len: u8,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct PendingOp {
    win_ov: WinOverlapped,
    wsa_buf: WsaBuf,
    guest_ov: *mut Overlapped,
    buf: *mut u8,
    len: usize,
    buf2: *const u8,
    len2: usize,
    handle: Handle,
    wait_reg: Handle,
    deadline_ms: u64,
    handle_tok: u64,
    file_offset: u64,
    arg_u32: u32,
    wsa_flags: u32,
    worker_err: u32,
    worker_canceled: u32,
    worker_result: u64,
    kind: u8,
    work_kind: u8,
    advance_seq: u8,
    append_write: u8,
    used: u8,
    _pad: [u8; 3],
}

#[repr(C)]
struct PalState {
    host: WindowsPlatformHost,
    kernel32: Handle,
    iocp: Handle,
    p_virtual_alloc: *const u8,
    p_virtual_protect: *const u8,
    p_virtual_free: *const u8,
    p_get_current_process: *const u8,
    p_flush_icache: *const u8,
    p_read_file: *const u8,
    p_write_file: *const u8,
    p_close_handle: *const u8,
    p_get_time_ft: *const u8,
    p_sleep: *const u8,
    p_exit_process: *const u8,
    p_remove_veh: *const u8,
    p_get_last_error: *const u8,
    p_get_tick_count64: *const u8,
    p_create_file_a: *const u8,
    p_set_file_ptr_ex: *const u8,
    p_set_end_of_file: *const u8,
    p_get_file_attr_ex_a: *const u8,
    p_create_dir_a: *const u8,
    p_remove_dir_a: *const u8,
    p_delete_file_a: *const u8,
    p_move_file_ex_a: *const u8,
    p_create_hard_link_a: *const u8,
    p_get_cur_dir_a: *const u8,
    p_set_cur_dir_a: *const u8,
    p_create_pipe: *const u8,
    p_get_console_mode: *const u8,
    p_get_queued_cs: *const u8,
    p_bcrypt_gen_random: *const u8,
    p_get_env_strings_a: *const u8,
    p_free_env_strings_a: *const u8,
    p_create_process_a: *const u8,
    p_wait_single: *const u8,
    p_get_exit_code: *const u8,
    p_terminate_proc: *const u8,
    p_socket: *const u8,
    p_setsockopt: *const u8,
    p_bind: *const u8,
    p_listen: *const u8,
    p_getsockname: *const u8,
    p_connect: *const u8,
    p_accept: *const u8,
    p_send: *const u8,
    p_recv: *const u8,
    p_closesocket: *const u8,
    p_ioctlsocket: *const u8,
    p_wsa_last_err: *const u8,
    p_find_first_a: *const u8,
    p_find_next_a: *const u8,
    p_find_close: *const u8,
    p_get_final_path_a: *const u8,
    p_set_file_time: *const u8,
    p_find_first_change_a: *const u8,
    p_find_close_change: *const u8,
    p_set_handle_info: *const u8,
    p_peek_named_pipe: *const u8,
    p_get_file_attr_a: *const u8,
    p_set_file_attr_a: *const u8,
    p_create_symlink_a: *const u8,
    p_set_console_mode: *const u8,
    p_get_console_sbi: *const u8,
    p_set_ctrl_handler: *const u8,
    p_get_tz_info: *const u8,
    p_getaddrinfo: *const u8,
    p_freeaddrinfo: *const u8,
    p_create_pcon: *const u8,
    p_resize_pcon: *const u8,
    p_close_pcon: *const u8,
    p_init_attr_list: *const u8,
    p_update_attr: *const u8,
    p_delete_attr_list: *const u8,
    p_cert_create_ctx: *const u8,
    p_cert_free_ctx: *const u8,
    p_cert_get_chain: *const u8,
    p_cert_verify_policy: *const u8,
    p_cert_free_chain: *const u8,
    p_cert_open_store: *const u8,
    p_cert_add_encoded: *const u8,
    p_cert_close_store: *const u8,
    p_create_event_a: *const u8,
    p_set_event: *const u8,
    p_create_thread: *const u8,
    p_post_queued_cs: *const u8,
    p_cancel_sync_io: *const u8,
    p_get_file_type: *const u8,
    p_device_io_ctrl: *const u8,
    p_get_env_var_a: *const u8,
    p_get_temp_path_a: *const u8,
    p_get_computer_name_a: *const u8,
    p_register_wait: *const u8,
    p_unregister_wait_ex: *const u8,
    p_create_sem_a: *const u8,
    p_release_sem: *const u8,
    p_acquire_srw: *const u8,
    p_release_srw: *const u8,
    p_create_iocp: *const u8,
    p_get_queued_ex: *const u8,
    p_get_ov_res: *const u8,
    p_cancel_io_ex: *const u8,
    p_get_file_size_ex: *const u8,
    p_create_named_pipe_a: *const u8,
    p_read_dir_changes_w: *const u8,
    p_get_cur_pid: *const u8,
    p_wsa_socket_a: *const u8,
    p_wsa_recv: *const u8,
    p_wsa_send: *const u8,
    pipe_seq: u32,
    _pad_pseq: u32,
    work_sem: Handle,
    work_lock: usize,
    work_q_head: usize,
    work_q_tail: usize,
    work_inited: u32,
    _pad_wk: u32,
    work_q: [u16; WORK_Q_CAP],
    rt_header_addr: usize,
    stdin_thread: Handle,
    stdin_req_event: Handle,
    stdin_active_op: usize, // 0 = none, else op_idx + 1
    shutting_down: u32,
    has_saved_stdout_mode: u32,
    saved_stdout_mode: u32,
    system_info_version: u64,
    dir_pending_tok: u64,
    dir_pending_name: [u8; 264],
    veh_handle: Handle,
    stdin_h: Handle,
    stdout_h: Handle,
    stderr_h: Handle,
    next_token: u64,
    pending_count: usize,
    exited: u32,
    reserve_count: u32,
    pending_signals: u32,
    has_saved_console_mode: u32,
    saved_console_mode: u32,
    has_system_info_hash: u32,
    system_info_hash: u64,
    reserves: [ReserveRange; MAX_RESERVES],
    handles: [HandleEntry; MAX_HANDLES],
    ops: [PendingOp; MAX_OPS],
}

const _: () = assert!(core::mem::size_of::<PalState>() <= PREFIX_GLOBALS_OFFSET);

#[inline(always)]
fn page_align(n: usize) -> usize {
    (n.wrapping_add(4095)) & !4095usize
}

#[inline(always)]
unsafe fn state_ptr() -> *mut PalState {
    unsafe { __srk_blob_origin().sub(PREFIX_GLOBALS_OFFSET) as *mut PalState }
}

#[inline(always)]
unsafe fn host_ptr() -> *const WindowsPlatformHost {
    unsafe { __srk_blob_origin().sub(PREFIX_ABI_OFFSET) as *const WindowsPlatformHost }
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

extern "C" fn guard_veh_handler(info: *mut u8) -> i32 {
    if info.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let rec = unsafe { *(info as *const *const u8) };
    if rec.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let code = unsafe { *(rec as *const u32) };
    if code != EXCEPTION_ACCESS_VIOLATION {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let n_params = unsafe { *(rec.add(24) as *const u32) };
    if n_params < 2 {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let fault_addr = unsafe { *(rec.add(40) as *const usize) };
    let s = unsafe { state_ptr() };
    let rt_hdr = unsafe { (*s).rt_header_addr };
    if rt_hdr != 0 {
        let cb_raw = unsafe { ptr::read_volatile((rt_hdr + 64) as *const u64) };
        if cb_raw != 0 {
            let ctx = unsafe { *(info.add(8) as *const *mut u8) };
            if !ctx.is_null() {
                #[cfg(any(target_arch = "x86_64", srk_arch = "x86_64"))]
                let pc_off: usize = 248; // CONTEXT.Rip on Windows x64
                #[cfg(not(any(target_arch = "x86_64", srk_arch = "x86_64")))]
                let pc_off: usize = 264; // CONTEXT.Pc on Windows ARM64
                let pc = unsafe { *(ctx.add(pc_off) as *const usize) };
                let cb: ClassifyFaultFn = unsafe { core::mem::transmute(cb_raw as usize) };
                let stub = cb(fault_addr, pc);
                if stub != 0 {
                    unsafe { *(ctx.add(pc_off) as *mut usize) = stub; }
                    return EXCEPTION_CONTINUE_EXECUTION;
                }
            }
        }
    }
    let rc = unsafe { (*s).reserve_count } as usize;
    let mut i = 0usize;
    while i < rc && i < MAX_RESERVES {
        let base = unsafe { (*s).reserves[i].base };
        let len = unsafe { (*s).reserves[i].len };
        if fault_addr >= base && fault_addr < base.wrapping_add(len) {
            let va_raw = unsafe { (*s).p_virtual_alloc };
            if !va_raw.is_null() {
                let va: VirtualAllocFn = unsafe { core::mem::transmute(va_raw) };
                let page_base = (fault_addr & !0xffffusize) as *mut u8;
                if !va(page_base, 65536, MEM_COMMIT, PAGE_READWRITE).is_null() {
                    return EXCEPTION_CONTINUE_EXECUTION;
                }
            }
            return EXCEPTION_CONTINUE_SEARCH;
        }
        i = i.wrapping_add(1);
    }
    EXCEPTION_CONTINUE_SEARCH
}

extern "C" fn abi_alloc_mem(size: usize, _align: usize, flags: u32) -> *mut u8 {
    let s = unsafe { state_ptr() };
    let va_raw = unsafe { (*s).p_virtual_alloc };
    if va_raw.is_null() {
        return ptr::null_mut();
    }
    let va: VirtualAllocFn = unsafe { core::mem::transmute(va_raw) };
    let aligned = if size < 4096 { 4096 } else { page_align(size) };
    if flags == MEM_RESERVE_ONLY {
        let p = va(ptr::null_mut(), aligned, MEM_RESERVE, PAGE_NOACCESS);
        if !p.is_null() {
            let idx = unsafe { (*s).reserve_count } as usize;
            if idx < MAX_RESERVES {
                unsafe {
                    (*s).reserves[idx].base = p as usize;
                    (*s).reserves[idx].len = aligned;
                    (*s).reserve_count = (idx + 1) as u32;
                }
            }
        }
        p
    } else {
        let prot = if flags == MEM_CODE_EXEC_RX {
            PAGE_EXECUTE_READ
        } else {
            PAGE_READWRITE
        };
        va(ptr::null_mut(), aligned, MEM_COMMIT | MEM_RESERVE, prot)
    }
}

extern "C" fn abi_protect_mem(base: *mut u8, size: usize, flags: u32) -> i32 {
    let s = unsafe { state_ptr() };
    let aligned = if size < 4096 { 4096 } else { page_align(size) };
    if flags == MEM_READWRITE {
        let va_raw = unsafe { (*s).p_virtual_alloc };
        if va_raw.is_null() {
            return -1;
        }
        let va: VirtualAllocFn = unsafe { core::mem::transmute(va_raw) };
        let res = va(base, aligned, MEM_COMMIT, PAGE_READWRITE);
        return if res.is_null() { -1 } else { 0 };
    }
    let vp_raw = unsafe { (*s).p_virtual_protect };
    if vp_raw.is_null() {
        return -1;
    }
    let vp: VirtualProtectFn = unsafe { core::mem::transmute(vp_raw) };
    let prot = if flags == MEM_CODE_EXEC_RX {
        PAGE_EXECUTE_READ
    } else {
        PAGE_READWRITE
    };
    let mut old_prot: u32 = 0;
    if vp(base, aligned, prot, &raw mut old_prot) != 0 {
        0
    } else {
        -1
    }
}

extern "C" fn abi_free_mem(base: *mut u8, _size: usize) {
    if base.is_null() {
        return;
    }
    let s = unsafe { state_ptr() };
    let vf_raw = unsafe { (*s).p_virtual_free };
    if !vf_raw.is_null() {
        let vf: VirtualFreeFn = unsafe { core::mem::transmute(vf_raw) };
        let _ = vf(base, 0, MEM_RELEASE);
    }
}

extern "C" fn abi_flush_icache(base: *const u8, len: usize) {
    let s = unsafe { state_ptr() };
    let fi_raw = unsafe { (*s).p_flush_icache };
    let gcp_raw = unsafe { (*s).p_get_current_process };
    if !fi_raw.is_null() && !gcp_raw.is_null() {
        let fi: FlushInstructionCacheFn = unsafe { core::mem::transmute(fi_raw) };
        let gcp: GetCurrentProcessFn = unsafe { core::mem::transmute(gcp_raw) };
        let _ = fi(gcp(), base, len);
    }
}

unsafe fn restore_console_modes(s: *mut PalState) {
    let scm_raw = unsafe { (*s).p_set_console_mode };
    if scm_raw.is_null() {
        return;
    }
    let scm: SetConsoleModeFn = unsafe { core::mem::transmute(scm_raw) };
    if unsafe { (*s).has_saved_console_mode } != 0 {
        let _ = scm(unsafe { (*s).stdin_h }, unsafe { (*s).saved_console_mode });
    }
    if unsafe { (*s).has_saved_stdout_mode } != 0 {
        let _ = scm(unsafe { (*s).stdout_h }, unsafe { (*s).saved_stdout_mode });
    }
}

extern "C" fn abi_host_panic(msg: *const u8, len: usize) -> ! {
    let s = unsafe { state_ptr() };
    unsafe {
        ptr::write_volatile(&raw mut (*s).shutting_down, 1);
        restore_console_modes(s);
    }
    let wf_raw = unsafe { (*s).p_write_file };
    if !wf_raw.is_null() && !msg.is_null() && len > 0 {
        let wf: WriteFileFn = unsafe { core::mem::transmute(wf_raw) };
        let mut written: u32 = 0;
        let _ = wf(unsafe { (*s).stderr_h }, msg, len as u32, &raw mut written, ptr::null_mut());
    }
    let ep_raw = unsafe { (*s).p_exit_process };
    if !ep_raw.is_null() {
        let ep: ExitProcessFn = unsafe { core::mem::transmute(ep_raw) };
        ep(99);
    }
    loop {}
}

extern "C" fn abi_rusticated_debug(_val: i32) {}

extern "C" fn abi_process_exit(code: i32, _reload: *const u8) -> u32 {
    let s = unsafe { state_ptr() };
    unsafe {
        ptr::write_volatile(&raw mut (*s).shutting_down, 1);
        (*s).exited = 1;
        restore_console_modes(s);
    }
    let rveh_raw = unsafe { (*s).p_remove_veh };
    let veh = unsafe { (*s).veh_handle };
    if !rveh_raw.is_null() && !veh.is_null() {
        let rveh: RemoveVehFn = unsafe { core::mem::transmute(rveh_raw) };
        let _ = rveh(veh);
    }
    let ep_raw = unsafe { (*s).p_exit_process };
    if !ep_raw.is_null() {
        let ep: ExitProcessFn = unsafe { core::mem::transmute(ep_raw) };
        ep(code as u32);
    }
    0
}

extern "C" fn abi_get_time() -> u64 {
    let s = unsafe { state_ptr() };
    let gt_raw = unsafe { (*s).p_get_time_ft };
    if gt_raw.is_null() {
        return 0;
    }
    let gt: GetSystemTimeAsFileTimeFn = unsafe { core::mem::transmute(gt_raw) };
    let mut ft: u64 = 0;
    gt(&raw mut ft);
    // Windows FILETIME (100ns since 1601-01-01) -> Unix ns.
    const EPOCH_DIFF_100NS: u64 = 116_444_736_000_000_000;
    if ft >= EPOCH_DIFF_100NS {
        (ft - EPOCH_DIFF_100NS).wrapping_mul(100)
    } else {
        0
    }
}

fn map_win32_error(err: u32) -> u32 {
    if err == 0 {
        0
    } else if err == 2 || err == 3 {
        ERROR_NOENT
    } else if err == 5 {
        ERROR_ACCES
    } else if err == 6 {
        ERROR_BADF
    } else if err == 8 || err == 14 {
        ERROR_NOMEM
    } else if err == 32 || err == 33 || err == 80 || err == 183 {
        ERROR_EXIST
    } else if err == 87 || err == 123 || err == 131 || err == 161 {
        ERROR_INVALID
    } else if err == 109 || err == 232 || err == 233 {
        ERROR_PIPE
    } else if err == 145 {
        ERROR_ISDIR
    } else if err == 267 {
        ERROR_NOTDIR
    } else if err == 995 {
        ERROR_CANCELED
    } else if err == 997 || err == 10035 {
        ERROR_AGAIN
    } else if err == 10060 {
        ERROR_TIMEDOUT
    } else if err == 10061 {
        ERROR_CONNREFUSED
    } else {
        ERROR_IO
    }
}

unsafe fn last_err(s: *mut PalState) -> u32 {
    let raw = unsafe { (*s).p_get_last_error };
    if raw.is_null() {
        return ERROR_IO;
    }
    let f: GetLastErrorFn = unsafe { core::mem::transmute(raw) };
    map_win32_error(f())
}

fn filetime_to_unix_ns(lo: u32, hi: u32) -> i64 {
    let ft = ((hi as u64) << 32) | (lo as u64);
    const EPOCH_DIFF_100NS: u64 = 116_444_736_000_000_000;
    if ft >= EPOCH_DIFF_100NS {
        (ft - EPOCH_DIFF_100NS).wrapping_mul(100) as i64
    } else {
        0
    }
}

unsafe fn tick_ms(s: *mut PalState) -> u64 {
    let raw = unsafe { (*s).p_get_tick_count64 };
    if raw.is_null() {
        return 0;
    }
    let f: GetTickCount64Fn = unsafe { core::mem::transmute(raw) };
    f()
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

unsafe fn alloc_handle(s: *mut PalState, raw: Handle, kind: u8) -> Option<u64> {
    let mut i = 0usize;
    while i < MAX_HANDLES {
        let h = unsafe { &mut (*s).handles[i] };
        if h.used == 0 {
            let tok = unsafe { (*s).next_token };
            unsafe { (*s).next_token = tok.wrapping_add(1); }
            h.used = 1;
            h.token = tok;
            h.raw = raw;
            h.find_h = ptr::null_mut();
            h.aux = ptr::null_mut();
            h.watch_h = ptr::null_mut();
            h.pty_tok = 0;
            h.seq_pos = 0;
            h.kind = kind;
            h.is_overlapped = 0;
            h.append_mode = 0;
            h.dir_done = 0;
            h.dir_has_pending = 0;
            h.dir_pending_kind = 0;
            h.dir_pending_len = 0;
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

unsafe fn resolve_win_handle(s: *mut PalState, handle: u64) -> Option<Handle> {
    if handle == 0 {
        Some(unsafe { (*s).stdin_h })
    } else if handle == 1 {
        Some(unsafe { (*s).stdout_h })
    } else if handle == 2 {
        Some(unsafe { (*s).stderr_h })
    } else if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        Some(unsafe { (*s).handles[idx].raw })
    } else {
        None
    }
}

unsafe fn alloc_op(s: *mut PalState) -> Option<usize> {
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used } == 0 {
            unsafe {
                (*s).ops[i].win_ov = WinOverlapped {
                    internal: 0, internal_high: 0, offset: 0, offset_high: 0, h_event: ptr::null_mut(),
                };
                (*s).ops[i].wsa_buf = WsaBuf { len: 0, _pad: 0, buf: ptr::null_mut() };
                (*s).ops[i].used = 1;
                (*s).ops[i].kind = OP_NONE;
                (*s).ops[i].guest_ov = ptr::null_mut();
                (*s).ops[i].buf = ptr::null_mut();
                (*s).ops[i].len = 0;
                (*s).ops[i].buf2 = ptr::null();
                (*s).ops[i].len2 = 0;
                (*s).ops[i].handle = ptr::null_mut();
                (*s).ops[i].wait_reg = ptr::null_mut();
                (*s).ops[i].deadline_ms = 0;
                (*s).ops[i].handle_tok = 0;
                (*s).ops[i].file_offset = 0;
                (*s).ops[i].arg_u32 = 0;
                (*s).ops[i].wsa_flags = 0;
                (*s).ops[i].worker_err = 0;
                (*s).ops[i].worker_canceled = 0;
                (*s).ops[i].worker_result = 0;
                (*s).ops[i].work_kind = WORK_NONE;
                (*s).ops[i].advance_seq = 0;
                (*s).ops[i].append_write = 0;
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

extern "C" fn abi_get_random(buf: *mut u8, len: usize) {
    if buf.is_null() || len == 0 {
        return;
    }
    let s = unsafe { state_ptr() };
    let br_raw = unsafe { (*s).p_bcrypt_gen_random };
    if !br_raw.is_null() {
        let br: BCryptGenRandomFn = unsafe { core::mem::transmute(br_raw) };
        if br(ptr::null_mut(), buf, len as u32, 2) == 0 {
            return;
        }
    }
    let mut i = 0usize;
    while i < len {
        unsafe { *buf.add(i) = (i as u8).wrapping_mul(37).wrapping_add(13); }
        i = i.wrapping_add(1);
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

extern "C" fn abi_get_env(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    let ge_raw = unsafe { (*s).p_get_env_strings_a };
    let fe_raw = unsafe { (*s).p_free_env_strings_a };
    if ge_raw.is_null() {
        return 0;
    }
    let ge: GetEnvStringsAFn = unsafe { core::mem::transmute(ge_raw) };
    let env_blk = ge();
    if env_blk.is_null() {
        return 0;
    }
    let mut count = 0usize;
    let mut total = 0usize;
    let mut p = env_blk;
    while unsafe { *p } != 0 {
        let l = unsafe { cstr_len(p) }.wrapping_add(1);
        // Filter out Windows hidden drive pseudo-variables (`=C:=...`)
        if unsafe { *p } != b'=' {
            count = count.wrapping_add(1);
            total = total.wrapping_add(l);
        }
        p = unsafe { p.add(l) };
    }
    if total <= cap && !buf.is_null() {
        let mut out_off = 0usize;
        p = env_blk;
        while unsafe { *p } != 0 {
            let l = unsafe { cstr_len(p) }.wrapping_add(1);
            if unsafe { *p } != b'=' {
                let mut j = 0usize;
                while j < l {
                    unsafe { *buf.add(out_off + j) = *p.add(j); }
                    j = j.wrapping_add(1);
                }
                out_off = out_off.wrapping_add(l);
            }
            p = unsafe { p.add(l) };
        }
    }
    if !fe_raw.is_null() {
        let fe: FreeEnvStringsAFn = unsafe { core::mem::transmute(fe_raw) };
        let _ = fe(env_blk);
    }
    ((count as u64) << 32) | (total as u64)
}

extern "C" fn abi_get_cwd(buf: *mut u8, cap: usize) -> u64 {
    let s = unsafe { state_ptr() };
    let raw = unsafe { (*s).p_get_cur_dir_a };
    if raw.is_null() {
        return 0;
    }
    let f: GetCurrentDirectoryAFn = unsafe { core::mem::transmute(raw) };
    let mut tmp = [0u8; 4096];
    let n = f(4096, tmp.as_mut_ptr()) as usize;
    if n == 0 || n >= 4096 {
        return 0;
    }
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
    let raw = unsafe { (*s).p_set_cur_dir_a };
    if raw.is_null() {
        return ERROR_UNSUPPORTED;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        return ERROR_INVALID;
    }
    let f: SetCurrentDirectoryAFn = unsafe { core::mem::transmute(raw) };
    if f(cbuf.as_ptr()) != 0 { 0 } else { unsafe { last_err(s) } }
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
    let s = unsafe { state_ptr() };
    unsafe {
        *out.add(4) = b'\\';
        *out.add(5) = b';';
        *(out.add(6) as *mut u16) = OS_KIND_WINDOWS;
        *(out.add(8) as *mut u16) = 10;
        *(out.add(10) as *mut u16) = 0;
        *(out.add(12) as *mut u16) = 26100;
        *(out.add(16) as *mut u16) = CPU_TYPE_CUR;
        *out.add(18) = 64;
        copy_str_field(out.add(20), b"windows");
        copy_str_field(out.add(84), b"mohabbat-rust-srk");
        copy_str_field(out.add(220), b"rusticated");
        copy_str_field(out.add(484), BUILD_PLATFORM);
        // user_home_dir: [64]u8 at offset 548
        let gev_raw = (*s).p_get_env_var_a;
        if !gev_raw.is_null() {
            let gev: GetEnvVarAFn = core::mem::transmute(gev_raw);
            let mut tmp = [0u8; 260];
            let n = gev(b"USERPROFILE\0".as_ptr(), tmp.as_mut_ptr(), 259) as usize;
            if n > 0 && n < 260 {
                let c = if n < 63 { n } else { 63 };
                let mut k = 0usize;
                while k < c { *out.add(548 + k) = tmp[k]; k += 1; }
                *out.add(548 + c) = 0;
            }
        }
        // temp_dir: [64]u8 at offset 612
        let gtp_raw = (*s).p_get_temp_path_a;
        if !gtp_raw.is_null() {
            let gtp: GetTempPathAFn = core::mem::transmute(gtp_raw);
            let mut tmp = [0u8; 260];
            let n = gtp(259, tmp.as_mut_ptr()) as usize;
            if n > 0 && n < 260 {
                let c = if n < 63 { n } else { 63 };
                let mut k = 0usize;
                while k < c { *out.add(612 + k) = tmp[k]; k += 1; }
                *out.add(612 + c) = 0;
            }
        }
        // system_context_version: u32 at offset 1004
        *(out.add(1004) as *mut u32) = (*s).system_info_version as u32;
        // hostname: [64]u8 at offset 1264
        let gcn_raw = (*s).p_get_computer_name_a;
        if !gcn_raw.is_null() {
            let gcn: GetComputerNameAFn = core::mem::transmute(gcn_raw);
            let mut hlen: u32 = 63;
            let _ = gcn(out.add(1264), &raw mut hlen);
        }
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
    let dl = unsafe { tick_ms(s) }.wrapping_add(ms as u64);
    unsafe {
        (*s).ops[idx].kind = OP_TIMER;
        (*s).ops[idx].guest_ov = ov;
        (*s).ops[idx].deadline_ms = dl;
    }
}

extern "C" fn abi_cancel(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].guest_ov == ov } {
            let kind = unsafe { (*s).ops[i].kind };
            let h = unsafe { (*s).ops[i].handle };
            let wreg = unsafe { (*s).ops[i].wait_reg };
            if !wreg.is_null() {
                unsafe { (*s).ops[i].wait_reg = ptr::null_mut(); }
                let ur_raw = unsafe { (*s).p_unregister_wait_ex };
                if !ur_raw.is_null() {
                    let ur: UnregisterWaitExFn = unsafe { core::mem::transmute(ur_raw) };
                    let _ = ur(wreg, ptr::null_mut());
                }
            }
            if kind == OP_WATCH {
                let cc_raw = unsafe { (*s).p_find_close_change };
                if !h.is_null() && !cc_raw.is_null() {
                    let cc: FindCloseChangeNotifFn = unsafe { core::mem::transmute(cc_raw) };
                    let _ = cc(h);
                }
            } else if kind == OP_NET_CONNECT {
                let cs_raw = unsafe { (*s).p_closesocket };
                if !h.is_null() && !cs_raw.is_null() {
                    let cs: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
                    let _ = cs(h as usize);
                }
            } else if kind == OP_STDIN_READ {
                unsafe {
                    ptr::write_volatile(&raw mut (*s).ops[i].worker_canceled, 1);
                    (*s).ops[i].guest_ov = ptr::null_mut();
                    if (*s).pending_count > 0 {
                        (*s).pending_count = (*s).pending_count.wrapping_sub(1);
                    }
                    if ptr::read_volatile(&raw const (*s).stdin_active_op) == i + 1 {
                        ptr::write_volatile(&raw mut (*s).stdin_active_op, 0);
                    }
                    let csio_raw = (*s).p_cancel_sync_io;
                    let th = (*s).stdin_thread;
                    if !csio_raw.is_null() && !th.is_null() {
                        let csio: CancelSynchronousIoFn = core::mem::transmute(csio_raw);
                        let _ = csio(th);
                    }
                    complete_inline(ov, ERROR_CANCELED, 0, 0);
                }
                return;
            } else if kind == OP_ASYNC_WORKER {
                unsafe {
                    ptr::write_volatile(&raw mut (*s).ops[i].worker_canceled, 1);
                    (*s).ops[i].guest_ov = ptr::null_mut();
                    if (*s).pending_count > 0 {
                        (*s).pending_count = (*s).pending_count.wrapping_sub(1);
                    }
                    complete_inline(ov, ERROR_CANCELED, 0, 0);
                }
                return;
            } else if kind == OP_IOCP_READ || kind == OP_IOCP_WRITE || kind == OP_IOCP_WATCH {
                unsafe {
                    ptr::write_volatile(&raw mut (*s).ops[i].worker_canceled, 1);
                    (*s).ops[i].guest_ov = ptr::null_mut();
                    if (*s).pending_count > 0 {
                        (*s).pending_count = (*s).pending_count.wrapping_sub(1);
                    }
                    let cie_raw = (*s).p_cancel_io_ex;
                    if !cie_raw.is_null() && !h.is_null() {
                        let cie: CancelIoExFn = core::mem::transmute(cie_raw);
                        let _ = cie(h, &raw mut (*s).ops[i].win_ov);
                    }
                    complete_inline(ov, ERROR_CANCELED, 0, 0);
                }
                return;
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

extern "C" fn fs_worker_loop(_: *mut u8) -> u32 {
    let s = unsafe { state_ptr() };
    let wf_raw = unsafe { (*s).p_wait_single };
    let acq_raw = unsafe { (*s).p_acquire_srw };
    let rel_raw = unsafe { (*s).p_release_srw };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    if wf_raw.is_null() || acq_raw.is_null() || rel_raw.is_null() || pq_raw.is_null() {
        return 0;
    }
    let wf: WaitForSingleObjectFn = unsafe { core::mem::transmute(wf_raw) };
    let acq: SrwLockFn = unsafe { core::mem::transmute(acq_raw) };
    let rel: SrwLockFn = unsafe { core::mem::transmute(rel_raw) };
    let pq: PostQueuedCsFn = unsafe { core::mem::transmute(pq_raw) };
    let sem = unsafe { (*s).work_sem };
    let iocp = unsafe { (*s).iocp };
    while unsafe { ptr::read_volatile(&raw const (*s).shutting_down) } == 0 {
        if wf(sem, 0xffff_ffff) != 0 {
            break;
        }
        if unsafe { ptr::read_volatile(&raw const (*s).shutting_down) } != 0 {
            break;
        }
        acq(unsafe { &raw mut (*s).work_lock });
        let head = unsafe { (*s).work_q_head };
        let tail = unsafe { (*s).work_q_tail };
        let op_tag = if head != tail {
            let t = unsafe { (*s).work_q[head] } as usize;
            unsafe { (*s).work_q_head = (head + 1) % WORK_Q_CAP; }
            t
        } else {
            0
        };
        rel(unsafe { &raw mut (*s).work_lock });
        if op_tag == 0 || op_tag > MAX_OPS {
            continue;
        }
        let op_idx = op_tag - 1;
        if unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) } == 0 {
            unsafe { exec_fs_work_item(s, op_idx); }
        }
        unsafe { __srk_dmb(); }
        let _ = pq(iocp, 0, op_tag, ptr::null_mut());
    }
    0
}

unsafe fn submit_fs_work(s: *mut PalState, op_idx: usize) -> bool {
    if unsafe { (*s).work_inited } == 0 {
        let cs_raw = unsafe { (*s).p_create_sem_a };
        let rs_raw = unsafe { (*s).p_release_sem };
        let acq_raw = unsafe { (*s).p_acquire_srw };
        let rel_raw = unsafe { (*s).p_release_srw };
        let ct_raw = unsafe { (*s).p_create_thread };
        let pq_raw = unsafe { (*s).p_post_queued_cs };
        if cs_raw.is_null() || rs_raw.is_null() || acq_raw.is_null() || rel_raw.is_null() || ct_raw.is_null() || pq_raw.is_null() || unsafe { (*s).iocp }.is_null() {
            return false;
        }
        let cs: CreateSemaphoreAFn = unsafe { core::mem::transmute(cs_raw) };
        let sem = cs(ptr::null_mut(), 0, 0x7fff_ffff, ptr::null());
        if sem.is_null() {
            return false;
        }
        unsafe {
            (*s).work_sem = sem;
            (*s).work_inited = 1;
        }
        let ct: CreateThreadFn = unsafe { core::mem::transmute(ct_raw) };
        let ch_raw = unsafe { (*s).p_close_handle };
        let mut t = 0usize;
        while t < WORKER_THREADS {
            let th = ct(ptr::null_mut(), 0, fs_worker_loop, ptr::null_mut(), 0, ptr::null_mut());
            if !th.is_null() && !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(th);
            }
            t += 1;
        }
    }
    let acq: SrwLockFn = unsafe { core::mem::transmute((*s).p_acquire_srw) };
    let rel: SrwLockFn = unsafe { core::mem::transmute((*s).p_release_srw) };
    let rs: ReleaseSemaphoreFn = unsafe { core::mem::transmute((*s).p_release_sem) };
    acq(unsafe { &raw mut (*s).work_lock });
    let tail = unsafe { (*s).work_q_tail };
    let next_tail = (tail + 1) % WORK_Q_CAP;
    let pushed = if next_tail != unsafe { (*s).work_q_head } {
        unsafe {
            (*s).work_q[tail] = (op_idx + 1) as u16;
            (*s).work_q_tail = next_tail;
        }
        true
    } else {
        false
    };
    rel(unsafe { &raw mut (*s).work_lock });
    if pushed {
        let _ = rs(unsafe { (*s).work_sem }, 1, ptr::null_mut());
    }
    pushed
}

unsafe fn bind_handle_iocp(s: *mut PalState, h: Handle) -> bool {
    let ci_raw = unsafe { (*s).p_create_iocp };
    let iocp = unsafe { (*s).iocp };
    if ci_raw.is_null() || iocp.is_null() || h.is_null() || (h as usize) == INVALID_HANDLE_VALUE {
        return false;
    }
    let ci: CreateIoCompletionPortFn = unsafe { core::mem::transmute(ci_raw) };
    !ci(h, iocp, 0, 0).is_null()
}

unsafe fn create_overlapped_pipe(
    s: *mut PalState,
    sa_read: *mut u8,
    sa_write: *mut u8,
    ov_read: bool,
    ov_write: bool,
) -> Option<(Handle, Handle)> {
    let cnp_raw = unsafe { (*s).p_create_named_pipe_a };
    let cf_raw = unsafe { (*s).p_create_file_a };
    let ch_raw = unsafe { (*s).p_close_handle };
    if cnp_raw.is_null() || cf_raw.is_null() {
        return None;
    }
    let pid = if !unsafe { (*s).p_get_cur_pid }.is_null() {
        let gp: GetCurrentProcessIdFn = unsafe { core::mem::transmute((*s).p_get_cur_pid) };
        gp()
    } else {
        1
    };
    let seq = unsafe {
        (*s).pipe_seq = (*s).pipe_seq.wrapping_add(1);
        (*s).pipe_seq
    };
    // Format `\\.\pipe\mohabbat-r-<pid>-<seq>`
    let mut name = [0u8; 64];
    let pfx = b"\\\\.\\pipe\\mohabbat-r-";
    let mut pos = 0usize;
    while pos < pfx.len() { name[pos] = pfx[pos]; pos += 1; }
    let mut v = pid;
    let mut tmp = [0u8; 12];
    let mut n = 0usize;
    if v == 0 { tmp[0] = b'0'; n = 1; } else { while v > 0 { tmp[n] = b'0' + (v % 10) as u8; v /= 10; n += 1; } }
    while n > 0 { n -= 1; name[pos] = tmp[n]; pos += 1; }
    name[pos] = b'-'; pos += 1;
    v = seq;
    n = 0;
    if v == 0 { tmp[0] = b'0'; n = 1; } else { while v > 0 { tmp[n] = b'0' + (v % 10) as u8; v /= 10; n += 1; } }
    while n > 0 { n -= 1; name[pos] = tmp[n]; pos += 1; }
    name[pos] = 0;

    let cnp: CreateNamedPipeAFn = unsafe { core::mem::transmute(cnp_raw) };
    let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
    let open_mode = if ov_read { PIPE_ACCESS_INBOUND_OV } else { 0x0000_0001 };
    let r_h = cnp(name.as_ptr(), open_mode, 0, 1, 65536, 65536, 0, sa_read);
    if (r_h as usize) == INVALID_HANDLE_VALUE || r_h.is_null() {
        return None;
    }
    let w_flags = if ov_write { FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED } else { FILE_ATTRIBUTE_NORMAL };
    let w_h = cf(name.as_ptr(), GENERIC_WRITE, 0, sa_write, OPEN_EXISTING, w_flags, ptr::null_mut());
    if (w_h as usize) == INVALID_HANDLE_VALUE || w_h.is_null() {
        if !ch_raw.is_null() {
            let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
            let _ = ch(r_h);
        }
        return None;
    }
    Some((r_h, w_h))
}

unsafe fn exec_fs_work_item(s: *mut PalState, op_idx: usize) {
    let wk = unsafe { (*s).ops[op_idx].work_kind };
    let mut err: u32 = 0;
    let mut res: u64 = 0;
    if wk == WORK_PATH_OPEN {
        let path = unsafe { (*s).ops[op_idx].buf2 };
        let len = unsafe { (*s).ops[op_idx].len2 };
        let flags = unsafe { (*s).ops[op_idx].arg_u32 };
        let cf_raw = unsafe { (*s).p_create_file_a };
        let mut cbuf = [0u8; 4096];
        if cf_raw.is_null() {
            err = ERROR_UNSUPPORTED;
        } else if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
            err = ERROR_INVALID;
        } else {
            let acc = flags & 3;
            let access: u32 = if acc == 0 { GENERIC_READ } else if acc == 1 { GENERIC_WRITE } else { GENERIC_READ | GENERIC_WRITE };
            let is_create = (flags & OPEN_FLAG_CREATE) != 0;
            let is_excl = (flags & OPEN_FLAG_EXCL) != 0;
            let is_trunc = (flags & OPEN_FLAG_TRUNC) != 0;
            let mut is_dir = (flags & OPEN_FLAG_DIRECTORY) != 0;
            let gfa_raw = unsafe { (*s).p_get_file_attr_a };
            if !is_dir && !is_create && !gfa_raw.is_null() {
                let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
                let attrs = gfa(cbuf.as_ptr());
                if attrs != u32::MAX && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
                    is_dir = true;
                }
            }
            if is_dir && !gfa_raw.is_null() {
                let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
                let attrs = gfa(cbuf.as_ptr());
                if attrs != u32::MAX && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 {
                    err = ERROR_NOTDIR;
                }
            }
            if err == 0 {
                let disp = if is_create && is_excl { CREATE_NEW } else if is_create && is_trunc { CREATE_ALWAYS } else if is_create { OPEN_ALWAYS } else if is_trunc { TRUNCATE_EXISTING } else { OPEN_EXISTING };
                let attrs = if is_dir { FILE_FLAG_BACKUP_SEMANTICS } else { FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED };
                let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
                let h = cf(cbuf.as_ptr(), access, FILE_SHARE_ALL, ptr::null_mut(), disp, attrs, ptr::null_mut());
                if (h as usize) == INVALID_HANDLE_VALUE {
                    err = unsafe { last_err(s) };
                } else {
                    let mut ov_flag: u64 = 0;
                    if !is_dir && unsafe { bind_handle_iocp(s, h) } {
                        ov_flag = 1 << 8;
                    }
                    let app_flag: u64 = if (flags & OPEN_FLAG_APPEND) != 0 { 1 << 9 } else { 0 };
                    unsafe { (*s).ops[op_idx].handle = h; }
                    res = (if is_dir { HANDLE_DIR as u64 } else { HANDLE_FILE as u64 }) | ov_flag | app_flag;
                }
            }
        }
    } else if wk == WORK_PATH_STAT {
        let path = unsafe { (*s).ops[op_idx].buf2 };
        let len = unsafe { (*s).ops[op_idx].len2 };
        let flags = unsafe { (*s).ops[op_idx].arg_u32 };
        let out = unsafe { (*s).ops[op_idx].buf };
        let cap = unsafe { (*s).ops[op_idx].len };
        let ga_raw = unsafe { (*s).p_get_file_attr_ex_a };
        let mut cbuf = [0u8; 4096];
        if ga_raw.is_null() || out.is_null() || cap < core::mem::size_of::<AbiStat>() || !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
            err = ERROR_INVALID;
        } else {
            let mut fad = Win32FileAttributeData {
                file_attributes: 0, creation_time_lo: 0, creation_time_hi: 0,
                last_access_time_lo: 0, last_access_time_hi: 0,
                last_write_time_lo: 0, last_write_time_hi: 0,
                file_size_hi: 0, file_size_lo: 0,
            };
            let ga: GetFileAttributesExAFn = unsafe { core::mem::transmute(ga_raw) };
            if ga(cbuf.as_ptr(), 0, (&raw mut fad) as *mut u8) == 0 {
                err = unsafe { last_err(s) };
            } else {
                let st_out = out as *mut AbiStat;
                let is_reparse = (fad.file_attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
                let is_dir = (fad.file_attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
                let is_ro = (fad.file_attributes & FILE_ATTRIBUTE_READONLY) != 0;
                let size = ((fad.file_size_hi as u64) << 32) | (fad.file_size_lo as u64);
                let mtime_ns = filetime_to_unix_ns(fad.last_write_time_lo, fad.last_write_time_hi);
                let atime_ns = filetime_to_unix_ns(fad.last_access_time_lo, fad.last_access_time_hi);
                let btime_ns = filetime_to_unix_ns(fad.creation_time_lo, fad.creation_time_hi);
                unsafe {
                    (*st_out).kind = if (flags & PATH_STAT_FLAG_NOFOLLOW) != 0 && is_reparse {
                        STAT_KIND_SYMLINK
                    } else if is_dir {
                        STAT_KIND_DIR
                    } else {
                        STAT_KIND_FILE
                    };
                    (*st_out).mode = if is_dir { if is_ro { 0o555 } else { 0o755 } } else if is_ro { 0o444 } else { 0o644 };
                    (*st_out).uid = 0; (*st_out).gid = 0;
                    (*st_out).size = size;
                    (*st_out).mtime_ns = mtime_ns; (*st_out).atime_ns = atime_ns;
                    (*st_out).ctime_ns = mtime_ns; (*st_out).btime_ns = btime_ns;
                    (*st_out).nlink = 1; (*st_out).ino = 0; (*st_out).dev = 0; (*st_out).rdev = 0;
                    (*st_out).blksize = 4096;
                    (*st_out).blocks = (size.wrapping_add(511) / 512) as i64;
                    (*st_out).valid_mask = 0x1f;
                }
            }
        }
    } else if wk == WORK_DIR_READ {
        // Serialize dir_read handle state under work_lock during state read/update; FindFirst/Next runs off main thread.
        let handle = unsafe { (*s).ops[op_idx].deadline_ms };
        let buf = unsafe { (*s).ops[op_idx].buf };
        let len = unsafe { (*s).ops[op_idx].len };
        let ff_raw = unsafe { (*s).p_find_first_a };
        let fn_raw = unsafe { (*s).p_find_next_a };
        let fc_raw = unsafe { (*s).p_find_close };
        let fp_raw = unsafe { (*s).p_get_final_path_a };
        let idx_opt = unsafe { find_handle_idx(s, handle) };
        if ff_raw.is_null() || fn_raw.is_null() || fc_raw.is_null() || fp_raw.is_null() {
            err = ERROR_UNSUPPORTED;
        } else if let Some(idx) = idx_opt {
            if unsafe { (*s).handles[idx].kind } != HANDLE_DIR {
                err = ERROR_NOTDIR;
            } else {
                let mut out_pos = 0usize;
                let mut done_early = false;
                if unsafe { (*s).handles[idx].dir_has_pending != 0 && (*s).dir_pending_tok == handle } {
                    let plen = unsafe { (*s).handles[idx].dir_pending_len } as usize;
                    let rec_len = plen.wrapping_add(2);
                    if rec_len <= len {
                        unsafe {
                            *buf.add(0) = (*s).handles[idx].dir_pending_kind;
                            let mut j = 0usize;
                            while j < plen { *buf.add(1 + j) = (*s).dir_pending_name[j]; j += 1; }
                            *buf.add(1 + plen) = 0;
                            (*s).handles[idx].dir_has_pending = 0;
                            (*s).dir_pending_tok = 0;
                        }
                        out_pos = rec_len;
                    } else {
                        err = ERROR_INVALID;
                        done_early = true;
                    }
                }
                if !done_early && unsafe { (*s).handles[idx].dir_done } == 0 {
                    let mut fd_buf = [0u8; 320];
                    let mut find_h = unsafe { (*s).handles[idx].find_h };
                    let mut have_entry = false;
                    if find_h.is_null() {
                        let mut pbuf = [0u8; 4096];
                        let fp_fn: GetFinalPathNameByHandleAFn = unsafe { core::mem::transmute(fp_raw) };
                        let plen = fp_fn(unsafe { (*s).handles[idx].raw }, pbuf.as_mut_ptr(), 4090, 0) as usize;
                        if plen == 0 || plen >= 4090 {
                            err = unsafe { last_err(s) };
                            done_early = true;
                        } else {
                            pbuf[plen] = b'\\'; pbuf[plen + 1] = b'*'; pbuf[plen + 2] = 0;
                            let ff_fn: FindFirstFileAFn = unsafe { core::mem::transmute(ff_raw) };
                            let h = ff_fn(pbuf.as_ptr(), fd_buf.as_mut_ptr());
                            if (h as usize) == INVALID_HANDLE_VALUE {
                                unsafe { (*s).handles[idx].dir_done = 1; }
                                done_early = true;
                            } else {
                                find_h = h;
                                unsafe { (*s).handles[idx].find_h = find_h; }
                                have_entry = true;
                            }
                        }
                    }
                    if !done_early {
                        let fn_fn: FindNextFileAFn = unsafe { core::mem::transmute(fn_raw) };
                        let fc_fn: FindCloseFn = unsafe { core::mem::transmute(fc_raw) };
                        loop {
                            if !have_entry {
                                if fn_fn(find_h, fd_buf.as_mut_ptr()) == 0 {
                                    let _ = fc_fn(find_h);
                                    unsafe { (*s).handles[idx].find_h = ptr::null_mut(); (*s).handles[idx].dir_done = 1; }
                                    break;
                                }
                            }
                            have_entry = false;
                            let attrs = unsafe { *(fd_buf.as_ptr() as *const u32) };
                            let name_ptr = unsafe { fd_buf.as_ptr().add(44) };
                            let nlen = unsafe { cstr_len(name_ptr) };
                            let is_dot = nlen == 1 && unsafe { *name_ptr } == b'.';
                            let is_dotdot = nlen == 2 && unsafe { *name_ptr } == b'.' && unsafe { *name_ptr.add(1) } == b'.';
                            if !is_dot && !is_dotdot {
                                let kind: u8 = if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
                                    STAT_KIND_SYMLINK as u8
                                } else if (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
                                    STAT_KIND_DIR as u8
                                } else {
                                    STAT_KIND_FILE as u8
                                };
                                let rec_len = nlen.wrapping_add(2);
                                if out_pos.wrapping_add(rec_len) > len {
                                    if nlen <= 255 {
                                        unsafe {
                                            (*s).handles[idx].dir_has_pending = 1;
                                            (*s).handles[idx].dir_pending_kind = kind;
                                            (*s).handles[idx].dir_pending_len = nlen as u8;
                                            (*s).dir_pending_tok = handle;
                                            let mut j = 0usize;
                                            while j < nlen { (*s).dir_pending_name[j] = *name_ptr.add(j); j += 1; }
                                        }
                                    }
                                    break;
                                }
                                unsafe { *buf.add(out_pos) = kind; }
                                let mut j = 0usize;
                                while j < nlen { unsafe { *buf.add(out_pos + 1 + j) = *name_ptr.add(j); } j += 1; }
                                unsafe { *buf.add(out_pos + 1 + nlen) = 0; }
                                out_pos = out_pos.wrapping_add(rec_len);
                            }
                        }
                    }
                }
                if err == 0 {
                    res = out_pos as u64;
                }
            }
        } else {
            err = ERROR_BADF;
        }
    }
    unsafe {
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_err, err);
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_result, res);
    }
}

extern "C" fn stdin_thread_loop(_: *mut u8) -> u32 {
    let s = unsafe { state_ptr() };
    let wf_raw = unsafe { (*s).p_wait_single };
    let rf_raw = unsafe { (*s).p_read_file };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    if wf_raw.is_null() || rf_raw.is_null() || pq_raw.is_null() {
        return 0;
    }
    let wf: WaitForSingleObjectFn = unsafe { core::mem::transmute(wf_raw) };
    let rf: ReadFileFn = unsafe { core::mem::transmute(rf_raw) };
    let pq: PostQueuedCsFn = unsafe { core::mem::transmute(pq_raw) };
    let ev = unsafe { (*s).stdin_req_event };
    let iocp = unsafe { (*s).iocp };
    let stdin_h = unsafe { (*s).stdin_h };
    while unsafe { ptr::read_volatile(&raw const (*s).shutting_down) } == 0 {
        if wf(ev, 0xffff_ffff) != 0 {
            break;
        }
        if unsafe { ptr::read_volatile(&raw const (*s).shutting_down) } != 0 {
            break;
        }
        let op_tag = unsafe { ptr::read_volatile(&raw const (*s).stdin_active_op) };
        if op_tag == 0 || op_tag > MAX_OPS {
            continue;
        }
        let op_idx = op_tag - 1;
        let buf = unsafe { (*s).ops[op_idx].buf };
        let len = unsafe { (*s).ops[op_idx].len };
        let mut read_n: u32 = 0;
        let ok = rf(stdin_h, buf, len as u32, &raw mut read_n, ptr::null_mut()) != 0;
        let err = if ok {
            0
        } else {
            let gle_raw = unsafe { (*s).p_get_last_error };
            let raw_err = if !gle_raw.is_null() {
                let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                gle()
            } else {
                109
            };
            if raw_err == 109 || raw_err == 232 || raw_err == 233 {
                read_n = 0;
                0
            } else {
                map_win32_error(raw_err)
            }
        };
        if unsafe { ptr::read_volatile(&raw const (*s).shutting_down) } != 0 {
            break;
        }
        unsafe {
            ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_err, err);
            ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_result, read_n as u64);
            if ptr::read_volatile(&raw const (*s).stdin_active_op) == op_tag {
                ptr::write_volatile(&raw mut (*s).stdin_active_op, 0);
            }
            __srk_dmb();
        }
        let _ = pq(iocp, read_n, op_tag, ptr::null_mut());
    }
    0
}

unsafe fn dispatch_stdin_read(s: *mut PalState, op_idx: usize) -> bool {
    if unsafe { (*s).stdin_thread }.is_null() {
        let ce_raw = unsafe { (*s).p_create_event_a };
        let ct_raw = unsafe { (*s).p_create_thread };
        if ce_raw.is_null() || ct_raw.is_null() || unsafe { (*s).p_set_event }.is_null() || unsafe { (*s).p_post_queued_cs }.is_null() {
            return false;
        }
        let ce: CreateEventAFn = unsafe { core::mem::transmute(ce_raw) };
        let ct: CreateThreadFn = unsafe { core::mem::transmute(ct_raw) };
        let ev = ce(ptr::null_mut(), 0, 0, ptr::null());
        if ev.is_null() {
            return false;
        }
        unsafe { (*s).stdin_req_event = ev; }
        let th = ct(ptr::null_mut(), 0, stdin_thread_loop, ptr::null_mut(), 0, ptr::null_mut());
        if th.is_null() {
            let ch_raw = unsafe { (*s).p_close_handle };
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(ev);
            }
            unsafe { (*s).stdin_req_event = ptr::null_mut(); }
            return false;
        }
        unsafe { (*s).stdin_thread = th; }
    }
    if unsafe { ptr::read_volatile(&raw const (*s).stdin_active_op) } != 0 {
        return false;
    }
    unsafe {
        ptr::write_volatile(&raw mut (*s).stdin_active_op, op_idx + 1);
        __srk_dmb();
    }
    let se: SetEventFn = unsafe { core::mem::transmute((*s).p_set_event) };
    if se(unsafe { (*s).stdin_req_event }) == 0 {
        unsafe { ptr::write_volatile(&raw mut (*s).stdin_active_op, 0); }
        return false;
    }
    true
}

extern "C" fn abi_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    if len == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    if handle == 0 {
        let stdin_h = unsafe { (*s).stdin_h };
        let gft_raw = unsafe { (*s).p_get_file_type };
        let ftype = if !gft_raw.is_null() {
            let gft: GetFileTypeFn = unsafe { core::mem::transmute(gft_raw) };
            gft(stdin_h)
        } else {
            0
        };
        if ftype != FILE_TYPE_DISK {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_STDIN_READ;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].handle = stdin_h;
                    (*s).ops[op_idx].buf = buf;
                    (*s).ops[op_idx].len = len;
                }
                if unsafe { dispatch_stdin_read(s, op_idx) } {
                    return;
                }
                unsafe {
                    free_op(s, op_idx);
                    complete_inline(ov, ERROR_IO, 0, 0);
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    }
    if handle >= 3 {
        let idx = match unsafe { find_handle_idx(s, handle) } {
            Some(i) => i,
            None => {
                unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
                return;
            }
        };
        let kind = unsafe { (*s).handles[idx].kind };
        let is_ov = unsafe { (*s).handles[idx].is_overlapped } != 0;
        if kind == HANDLE_SOCKET {
            let sock = unsafe { (*s).handles[idx].raw } as usize;
            let wr_raw = unsafe { (*s).p_wsa_recv };
            if is_ov && !wr_raw.is_null() {
                let op_idx = match unsafe { alloc_op(s) } {
                    Some(i) => i,
                    None => {
                        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                        return;
                    }
                };
                unsafe {
                    (*s).ops[op_idx].kind = OP_IOCP_READ;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].handle = sock as Handle;
                    (*s).ops[op_idx].handle_tok = handle;
                    (*s).ops[op_idx].buf = buf;
                    (*s).ops[op_idx].len = len;
                    (*s).ops[op_idx].wsa_buf = WsaBuf { len: len as u32, _pad: 0, buf };
                    (*s).ops[op_idx].wsa_flags = 0;
                }
                let wr: WsaRecvFn = unsafe { core::mem::transmute(wr_raw) };
                let rc = wr(
                    sock,
                    unsafe { &raw mut (*s).ops[op_idx].wsa_buf },
                    1,
                    ptr::null_mut(),
                    unsafe { &raw mut (*s).ops[op_idx].wsa_flags },
                    unsafe { &raw mut (*s).ops[op_idx].win_ov },
                    ptr::null_mut(),
                );
                if rc == 0 || unsafe { wsa_last_err(s) } == 997 {
                    return; // IOCP will deliver completion
                }
                let we = unsafe { wsa_last_err(s) };
                unsafe {
                    free_op(s, op_idx);
                    complete_inline(ov, if we > 0 { map_win32_error(we as u32) } else { ERROR_IO }, 0, 0);
                }
                return;
            }
            let rv_raw = unsafe { (*s).p_recv };
            if rv_raw.is_null() {
                unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
                return;
            }
            let rv: RecvFn = unsafe { core::mem::transmute(rv_raw) };
            let n = rv(sock, buf, len as i32, 0);
            if n < 0 {
                let we = unsafe { wsa_last_err(s) };
                if we == WSAEWOULDBLOCK {
                    if let Some(op_idx) = unsafe { alloc_op(s) } {
                        unsafe {
                            (*s).ops[op_idx].kind = OP_SOCK_READ;
                            (*s).ops[op_idx].guest_ov = ov;
                            (*s).ops[op_idx].handle = sock as Handle;
                            (*s).ops[op_idx].buf = buf;
                            (*s).ops[op_idx].len = len;
                        }
                        return;
                    }
                    unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                    return;
                }
                unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            } else {
                unsafe { complete_inline(ov, 0, 0, n as u64); }
            }
            return;
        }
        let rf_raw = unsafe { (*s).p_read_file };
        if rf_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            return;
        }
        let h = unsafe { (*s).handles[idx].raw };
        if is_ov && (kind == HANDLE_FILE || kind == HANDLE_PIPE || kind == HANDLE_PTY) {
            let is_pos = kind == HANDLE_FILE && (unsafe { (*ov).flags } & READ_FLAG_POSITIONAL) != 0;
            let file_off: u64 = if kind != HANDLE_FILE {
                0
            } else if is_pos {
                let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
                if pos_off < 0 {
                    unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
                    return;
                }
                pos_off as u64
            } else {
                unsafe { (*s).handles[idx].seq_pos }
            };
            let op_idx = match unsafe { alloc_op(s) } {
                Some(i) => i,
                None => {
                    unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                    return;
                }
            };
            unsafe {
                (*s).ops[op_idx].kind = OP_IOCP_READ;
                (*s).ops[op_idx].guest_ov = ov;
                (*s).ops[op_idx].handle = h;
                (*s).ops[op_idx].handle_tok = handle;
                (*s).ops[op_idx].buf = buf;
                (*s).ops[op_idx].len = len;
                (*s).ops[op_idx].file_offset = file_off;
                (*s).ops[op_idx].advance_seq = if kind == HANDLE_FILE && !is_pos { 1 } else { 0 };
                (*s).ops[op_idx].win_ov.offset = file_off as u32;
                (*s).ops[op_idx].win_ov.offset_high = (file_off >> 32) as u32;
            }
            let rf: ReadFileFn = unsafe { core::mem::transmute(rf_raw) };
            let ok = rf(h, buf, len as u32, ptr::null_mut(), unsafe { (&raw mut (*s).ops[op_idx].win_ov) as *mut u8 });
            if ok != 0 {
                return; // IOCP will deliver completion
            }
            let gle_raw = unsafe { (*s).p_get_last_error };
            let raw_err = if !gle_raw.is_null() {
                let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                gle()
            } else {
                5
            };
            if raw_err == 997 {
                return; // ERROR_IO_PENDING -> IOCP
            }
            unsafe { free_op(s, op_idx); }
            if raw_err == 38 || raw_err == 109 || raw_err == 232 || raw_err == 233 {
                unsafe { complete_inline(ov, 0, 0, 0); }
            } else {
                unsafe { complete_inline(ov, map_win32_error(raw_err), 0, 0); }
            }
            return;
        }
        if kind == HANDLE_PIPE || kind == HANDLE_PTY {
            let pnp_raw = unsafe { (*s).p_peek_named_pipe };
            if !pnp_raw.is_null() {
                let pnp: PeekNamedPipeFn = unsafe { core::mem::transmute(pnp_raw) };
                let mut avail: u32 = 0;
                if pnp(h, ptr::null_mut(), 0, ptr::null_mut(), &raw mut avail, ptr::null_mut()) == 0 {
                    let gle_raw = unsafe { (*s).p_get_last_error };
                    let raw_err = if !gle_raw.is_null() {
                        let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                        gle()
                    } else {
                        0
                    };
                    if raw_err == 109 || raw_err == 233 {
                        unsafe { complete_inline(ov, 0, 0, 0); }
                    } else {
                        unsafe { complete_inline(ov, map_win32_error(raw_err), 0, 0); }
                    }
                    return;
                }
                if avail == 0 {
                    if let Some(op_idx) = unsafe { alloc_op(s) } {
                        unsafe {
                            (*s).ops[op_idx].kind = OP_PIPE_READ;
                            (*s).ops[op_idx].guest_ov = ov;
                            (*s).ops[op_idx].handle = h;
                            (*s).ops[op_idx].buf = buf;
                            (*s).ops[op_idx].len = len;
                        }
                        return;
                    }
                    unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                    return;
                }
                let to_read = if (avail as usize) < len { avail } else { len as u32 };
                let rf: ReadFileFn = unsafe { core::mem::transmute(rf_raw) };
                let mut read_n: u32 = 0;
                if rf(h, buf, to_read, &raw mut read_n, ptr::null_mut()) != 0 {
                    unsafe { complete_inline(ov, 0, 0, read_n as u64); }
                } else {
                    unsafe { complete_inline(ov, last_err(s), 0, 0); }
                }
                return;
            }
        }
    }
    let rf_raw = unsafe { (*s).p_read_file };
    if rf_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    let h = match unsafe { resolve_win_handle(s, handle) } {
        Some(h) => h,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let is_pos = (unsafe { (*ov).flags } & READ_FLAG_POSITIONAL) != 0;
    let pos_off: i64 = if is_pos {
        unsafe { *((ov as *const u8).add(24) as *const i64) }
    } else {
        0
    };
    if is_pos && pos_off < 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let rf: ReadFileFn = unsafe { core::mem::transmute(rf_raw) };
    let mut wov = WinOverlapped {
        internal: 0,
        internal_high: 0,
        offset: if is_pos { (pos_off as u64) as u32 } else { 0 },
        offset_high: if is_pos { ((pos_off as u64) >> 32) as u32 } else { 0 },
        h_event: ptr::null_mut(),
    };
    let ov_ptr = if is_pos { (&raw mut wov) as *mut u8 } else { ptr::null_mut() };
    let mut read_n: u32 = 0;
    if rf(h, buf, len as u32, &raw mut read_n, ov_ptr) != 0 {
        unsafe { complete_inline(ov, 0, 0, read_n as u64); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_write(ov: *mut Overlapped, handle: u64, buf: *const u8, len: usize) {
    if len == 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    if handle >= 3 {
        let idx = match unsafe { find_handle_idx(s, handle) } {
            Some(i) => i,
            None => {
                unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
                return;
            }
        };
        let kind = unsafe { (*s).handles[idx].kind };
        let is_ov = unsafe { (*s).handles[idx].is_overlapped } != 0;
        if kind == HANDLE_SOCKET {
            let sock = unsafe { (*s).handles[idx].raw } as usize;
            let ws_raw = unsafe { (*s).p_wsa_send };
            if is_ov && !ws_raw.is_null() {
                let op_idx = match unsafe { alloc_op(s) } {
                    Some(i) => i,
                    None => {
                        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                        return;
                    }
                };
                unsafe {
                    (*s).ops[op_idx].kind = OP_IOCP_WRITE;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].handle = sock as Handle;
                    (*s).ops[op_idx].handle_tok = handle;
                    (*s).ops[op_idx].buf = buf as *mut u8;
                    (*s).ops[op_idx].len = len;
                    (*s).ops[op_idx].wsa_buf = WsaBuf { len: len as u32, _pad: 0, buf: buf as *mut u8 };
                }
                let ws: WsaSendFn = unsafe { core::mem::transmute(ws_raw) };
                let rc = ws(
                    sock,
                    unsafe { &raw mut (*s).ops[op_idx].wsa_buf },
                    1,
                    ptr::null_mut(),
                    0,
                    unsafe { &raw mut (*s).ops[op_idx].win_ov },
                    ptr::null_mut(),
                );
                if rc == 0 || unsafe { wsa_last_err(s) } == 997 {
                    return; // IOCP will deliver completion
                }
                let we = unsafe { wsa_last_err(s) };
                unsafe {
                    free_op(s, op_idx);
                    complete_inline(ov, if we > 0 { map_win32_error(we as u32) } else { ERROR_IO }, 0, 0);
                }
                return;
            }
            let sn_raw = unsafe { (*s).p_send };
            if sn_raw.is_null() {
                unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
                return;
            }
            let sn: SendFn = unsafe { core::mem::transmute(sn_raw) };
            let n = sn(sock, buf, len as i32, 0);
            if n < 0 {
                let we = unsafe { wsa_last_err(s) };
                if we == WSAEWOULDBLOCK {
                    if let Some(op_idx) = unsafe { alloc_op(s) } {
                        unsafe {
                            (*s).ops[op_idx].kind = OP_SOCK_WRITE;
                            (*s).ops[op_idx].guest_ov = ov;
                            (*s).ops[op_idx].handle = sock as Handle;
                            (*s).ops[op_idx].buf = buf as *mut u8;
                            (*s).ops[op_idx].len = len;
                        }
                        return;
                    }
                    unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                    return;
                }
                unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            } else {
                unsafe { complete_inline(ov, 0, 0, n as u64); }
            }
            return;
        }
        let wf_raw = unsafe { (*s).p_write_file };
        if wf_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            return;
        }
        let h = if kind == HANDLE_PTY {
            unsafe { (*s).handles[idx].find_h }
        } else {
            unsafe { (*s).handles[idx].raw }
        };
        if is_ov && (kind == HANDLE_FILE || kind == HANDLE_PIPE || kind == HANDLE_PTY) {
            let is_pos = kind == HANDLE_FILE && (unsafe { (*ov).flags } & WRITE_FLAG_POSITIONAL) != 0;
            let is_append = kind == HANDLE_FILE && unsafe { (*s).handles[idx].append_mode } != 0;
            let file_off: u64 = if kind != HANDLE_FILE || is_append {
                0
            } else if is_pos {
                let pos_off: i64 = unsafe { *((ov as *const u8).add(24) as *const i64) };
                if pos_off < 0 {
                    unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
                    return;
                }
                pos_off as u64
            } else {
                unsafe { (*s).handles[idx].seq_pos }
            };
            let op_idx = match unsafe { alloc_op(s) } {
                Some(i) => i,
                None => {
                    unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                    return;
                }
            };
            unsafe {
                (*s).ops[op_idx].kind = OP_IOCP_WRITE;
                (*s).ops[op_idx].guest_ov = ov;
                (*s).ops[op_idx].handle = h;
                (*s).ops[op_idx].handle_tok = handle;
                (*s).ops[op_idx].buf = buf as *mut u8;
                (*s).ops[op_idx].len = len;
                (*s).ops[op_idx].file_offset = file_off;
                (*s).ops[op_idx].advance_seq = if kind == HANDLE_FILE && !is_pos { 1 } else { 0 };
                (*s).ops[op_idx].append_write = if is_append { 1 } else { 0 };
                if is_append {
                    (*s).ops[op_idx].win_ov.offset = 0xffff_ffff;
                    (*s).ops[op_idx].win_ov.offset_high = 0xffff_ffff;
                } else {
                    (*s).ops[op_idx].win_ov.offset = file_off as u32;
                    (*s).ops[op_idx].win_ov.offset_high = (file_off >> 32) as u32;
                }
            }
            let wf: WriteFileFn = unsafe { core::mem::transmute(wf_raw) };
            let ok = wf(h, buf, len as u32, ptr::null_mut(), unsafe { (&raw mut (*s).ops[op_idx].win_ov) as *mut u8 });
            if ok != 0 {
                return; // IOCP will deliver completion
            }
            let gle_raw = unsafe { (*s).p_get_last_error };
            let raw_err = if !gle_raw.is_null() {
                let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                gle()
            } else {
                5
            };
            if raw_err == 997 {
                return; // ERROR_IO_PENDING -> IOCP
            }
            unsafe {
                free_op(s, op_idx);
                complete_inline(ov, map_win32_error(raw_err), 0, 0);
            }
            return;
        }
    }
    let wf_raw = unsafe { (*s).p_write_file };
    if wf_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    let h = if handle >= 3 {
        if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
            if unsafe { (*s).handles[idx].kind } == HANDLE_PTY {
                unsafe { (*s).handles[idx].find_h }
            } else {
                unsafe { (*s).handles[idx].raw }
            }
        } else {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    } else {
        match unsafe { resolve_win_handle(s, handle) } {
            Some(h) => h,
            None => {
                unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
                return;
            }
        }
    };
    let is_pos = (unsafe { (*ov).flags } & WRITE_FLAG_POSITIONAL) != 0;
    let pos_off: i64 = if is_pos {
        unsafe { *((ov as *const u8).add(24) as *const i64) }
    } else {
        0
    };
    if is_pos && pos_off < 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let wf: WriteFileFn = unsafe { core::mem::transmute(wf_raw) };
    let mut wov = WinOverlapped {
        internal: 0,
        internal_high: 0,
        offset: if is_pos { (pos_off as u64) as u32 } else { 0 },
        offset_high: if is_pos { ((pos_off as u64) >> 32) as u32 } else { 0 },
        h_event: ptr::null_mut(),
    };
    let ov_ptr = if is_pos { (&raw mut wov) as *mut u8 } else { ptr::null_mut() };
    let mut written: u32 = 0;
    if wf(h, buf, len as u32, &raw mut written, ov_ptr) != 0 {
        unsafe { complete_inline(ov, 0, 0, written as u64); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_seek(ov: *mut Overlapped, handle: u64, off: i64, whence: u32) {
    let s = unsafe { state_ptr() };
    if whence > 2 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    if handle >= 3 {
        let idx = match unsafe { find_handle_idx(s, handle) } {
            Some(i) => i,
            None => {
                unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
                return;
            }
        };
        if unsafe { (*s).handles[idx].is_overlapped != 0 && (*s).handles[idx].kind == HANDLE_FILE } {
            let base: i64 = if whence == 0 {
                0
            } else if whence == 1 {
                unsafe { (*s).handles[idx].seq_pos as i64 }
            } else {
                let gfs_raw = unsafe { (*s).p_get_file_size_ex };
                if gfs_raw.is_null() {
                    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
                    return;
                }
                let gfs: GetFileSizeExFn = unsafe { core::mem::transmute(gfs_raw) };
                let mut sz: i64 = 0;
                if gfs(unsafe { (*s).handles[idx].raw }, &raw mut sz) == 0 {
                    unsafe { complete_inline(ov, last_err(s), 0, 0); }
                    return;
                }
                sz
            };
            let next = base.wrapping_add(off);
            if next < 0 {
                unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
                return;
            }
            unsafe {
                (*s).handles[idx].seq_pos = next as u64;
                complete_inline(ov, 0, 0, next as u64);
            }
            return;
        }
    }
    let sp_raw = unsafe { (*s).p_set_file_ptr_ex };
    if sp_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let h = match unsafe { resolve_win_handle(s, handle) } {
        Some(h) => h,
        None => {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    };
    let sp: SetFilePointerExFn = unsafe { core::mem::transmute(sp_raw) };
    let mut new_pos: i64 = 0;
    if sp(h, off, &raw mut new_pos, whence) != 0 {
        unsafe { complete_inline(ov, 0, 0, new_pos as u64); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_handle_truncate(ov: *mut Overlapped, handle: u64, sz: i64) {
    let s = unsafe { state_ptr() };
    let sp_raw = unsafe { (*s).p_set_file_ptr_ex };
    let se_raw = unsafe { (*s).p_set_end_of_file };
    if sp_raw.is_null() || se_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let h = if handle >= 3 {
        if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
            if unsafe { (*s).handles[idx].kind } == HANDLE_PTY {
                unsafe { (*s).handles[idx].find_h }
            } else {
                unsafe { (*s).handles[idx].raw }
            }
        } else {
            unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
            return;
        }
    } else {
        match unsafe { resolve_win_handle(s, handle) } {
            Some(h) => h,
            None => {
                unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
                return;
            }
        }
    };
    let sp: SetFilePointerExFn = unsafe { core::mem::transmute(sp_raw) };
    let se: SetEndOfFileFn = unsafe { core::mem::transmute(se_raw) };
    let mut cur: i64 = 0;
    if sp(h, sz, &raw mut cur, 0) == 0 || se(h) == 0 {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    } else {
        unsafe { complete_inline(ov, 0, 0, 0); }
    }
}

extern "C" fn abi_handle_close(handle: u64) {
    let s = unsafe { state_ptr() };
    if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        let raw = unsafe { (*s).handles[idx].raw };
        let find_h = unsafe { (*s).handles[idx].find_h };
        let aux = unsafe { (*s).handles[idx].aux };
        let watch_h = unsafe { (*s).handles[idx].watch_h };
        let kind = unsafe { (*s).handles[idx].kind };
        if !watch_h.is_null() {
            let ch_raw = unsafe { (*s).p_close_handle };
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(watch_h);
            }
        }
        if kind == HANDLE_PTY {
            let cp_raw = unsafe { (*s).p_close_pcon };
            if !aux.is_null() && !cp_raw.is_null() {
                let cp: ClosePseudoConsoleFn = unsafe { core::mem::transmute(cp_raw) };
                cp(aux);
            }
            let ch_raw = unsafe { (*s).p_close_handle };
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                if !raw.is_null() { let _ = ch(raw); }
                if !find_h.is_null() { let _ = ch(find_h); }
            }
        } else {
            if !find_h.is_null() {
                let fc_raw = unsafe { (*s).p_find_close };
                if !fc_raw.is_null() {
                    let fc: FindCloseFn = unsafe { core::mem::transmute(fc_raw) };
                    let _ = fc(find_h);
                }
            }
            if kind == HANDLE_SOCKET {
                let cs_raw = unsafe { (*s).p_closesocket };
                if !cs_raw.is_null() {
                    let cs: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
                    let _ = cs(raw as usize);
                }
            } else {
                let ch_raw = unsafe { (*s).p_close_handle };
                if !raw.is_null() && !ch_raw.is_null() {
                    let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                    let _ = ch(raw);
                }
            }
        }
        unsafe {
            (*s).handles[idx].used = 0;
            (*s).handles[idx].token = 0;
            (*s).handles[idx].raw = ptr::null_mut();
            (*s).handles[idx].find_h = ptr::null_mut();
            (*s).handles[idx].aux = ptr::null_mut();
            (*s).handles[idx].watch_h = ptr::null_mut();
            (*s).handles[idx].kind = 0;
            (*s).handles[idx].is_overlapped = 0;
            (*s).handles[idx].append_mode = 0;
            (*s).handles[idx].seq_pos = 0;
            (*s).handles[idx].dir_done = 0;
        }
    }
}

extern "C" fn abi_path_open(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let s = unsafe { state_ptr() };
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_ASYNC_WORKER;
            (*s).ops[op_idx].work_kind = WORK_PATH_OPEN;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].buf2 = path;
            (*s).ops[op_idx].len2 = len;
            (*s).ops[op_idx].arg_u32 = flags;
        }
        if unsafe { submit_fs_work(s, op_idx) } {
            return;
        }
        unsafe { free_op(s, op_idx); }
    }
    let cf_raw = unsafe { (*s).p_create_file_a };
    if cf_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let acc = flags & 3;
    let access: u32 = if acc == 0 {
        GENERIC_READ
    } else if acc == 1 {
        GENERIC_WRITE
    } else {
        GENERIC_READ | GENERIC_WRITE
    };
    let is_create = (flags & OPEN_FLAG_CREATE) != 0;
    let is_excl = (flags & OPEN_FLAG_EXCL) != 0;
    let is_trunc = (flags & OPEN_FLAG_TRUNC) != 0;
    let mut is_dir = (flags & OPEN_FLAG_DIRECTORY) != 0;
    let gfa_raw = unsafe { (*s).p_get_file_attr_a };
    if !is_dir && !is_create && !gfa_raw.is_null() {
        let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
        let attrs = gfa(cbuf.as_ptr());
        if attrs != u32::MAX && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
            is_dir = true;
        }
    }
    let disp = if is_create && is_excl {
        CREATE_NEW
    } else if is_create && is_trunc {
        CREATE_ALWAYS
    } else if is_create {
        OPEN_ALWAYS
    } else if is_trunc {
        TRUNCATE_EXISTING
    } else {
        OPEN_EXISTING
    };
    let attrs = if is_dir { FILE_FLAG_BACKUP_SEMANTICS } else { FILE_ATTRIBUTE_NORMAL };
    let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
    let h = cf(cbuf.as_ptr(), access, FILE_SHARE_ALL, ptr::null_mut(), disp, attrs, ptr::null_mut());
    if (h as usize) == INVALID_HANDLE_VALUE {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
        return;
    }
    if (flags & OPEN_FLAG_APPEND) != 0 {
        let sp_raw = unsafe { (*s).p_set_file_ptr_ex };
        if !sp_raw.is_null() {
            let sp: SetFilePointerExFn = unsafe { core::mem::transmute(sp_raw) };
            let mut end_pos: i64 = 0;
            let _ = sp(h, 0, &raw mut end_pos, 2);
        }
    }
    let kind = if is_dir { HANDLE_DIR } else { HANDLE_FILE };
    match unsafe { alloc_handle(s, h, kind) } {
        Some(tok) => unsafe { complete_inline(ov, 0, 0, tok); },
        None => {
            let ch_raw = unsafe { (*s).p_close_handle };
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(h);
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
}

fn unix_ns_to_filetime(sec: i64, nsec: u32) -> u64 {
    const EPOCH_DIFF_100NS: u64 = 116_444_736_000_000_000;
    let s100 = (sec as u64).wrapping_mul(10_000_000);
    let n100 = (nsec as u64) / 100;
    EPOCH_DIFF_100NS.wrapping_add(s100).wrapping_add(n100)
}

extern "C" fn abi_dir_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_ASYNC_WORKER;
            (*s).ops[op_idx].work_kind = WORK_DIR_READ;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].deadline_ms = handle;
            (*s).ops[op_idx].buf = buf;
            (*s).ops[op_idx].len = len;
        }
        if unsafe { submit_fs_work(s, op_idx) } {
            return;
        }
        unsafe { free_op(s, op_idx); }
    }
    let ff_raw = unsafe { (*s).p_find_first_a };
    let fn_raw = unsafe { (*s).p_find_next_a };
    let fc_raw = unsafe { (*s).p_find_close };
    let fp_raw = unsafe { (*s).p_get_final_path_a };
    if ff_raw.is_null() || fn_raw.is_null() || fc_raw.is_null() || fp_raw.is_null() {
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
    if unsafe { (*s).handles[idx].kind } != HANDLE_DIR {
        unsafe { complete_inline(ov, ERROR_NOTDIR, 0, 0); }
        return;
    }
    let mut out_pos = 0usize;
    if unsafe { (*s).handles[idx].dir_has_pending != 0 && (*s).dir_pending_tok == handle } {
        let plen = unsafe { (*s).handles[idx].dir_pending_len } as usize;
        let rec_len = plen.wrapping_add(2);
        if rec_len <= len {
            unsafe {
                *buf.add(0) = (*s).handles[idx].dir_pending_kind;
                let mut j = 0usize;
                while j < plen {
                    *buf.add(1 + j) = (*s).dir_pending_name[j];
                    j += 1;
                }
                *buf.add(1 + plen) = 0;
                (*s).handles[idx].dir_has_pending = 0;
                (*s).dir_pending_tok = 0;
            }
            out_pos = rec_len;
        } else {
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
    }
    if unsafe { (*s).handles[idx].dir_done } != 0 {
        unsafe { complete_inline(ov, 0, 0, out_pos as u64); }
        return;
    }
    let mut fd_buf = [0u8; 320]; // WIN32_FIND_DATAA is 320 bytes; cFileName is at offset 44
    let mut find_h = unsafe { (*s).handles[idx].find_h };
    let mut have_entry = false;
    if find_h.is_null() {
        let mut pbuf = [0u8; 4096];
        let fp_fn: GetFinalPathNameByHandleAFn = unsafe { core::mem::transmute(fp_raw) };
        let plen = fp_fn(unsafe { (*s).handles[idx].raw }, pbuf.as_mut_ptr(), 4090, 0) as usize;
        if plen == 0 || plen >= 4090 {
            unsafe { complete_inline(ov, last_err(s), 0, 0); }
            return;
        }
        pbuf[plen] = b'\\';
        pbuf[plen + 1] = b'*';
        pbuf[plen + 2] = 0;
        let ff_fn: FindFirstFileAFn = unsafe { core::mem::transmute(ff_raw) };
        let h = ff_fn(pbuf.as_ptr(), fd_buf.as_mut_ptr());
        if (h as usize) == INVALID_HANDLE_VALUE {
            unsafe {
                (*s).handles[idx].dir_done = 1;
                complete_inline(ov, 0, 0, out_pos as u64);
            }
            return;
        }
        find_h = h;
        unsafe { (*s).handles[idx].find_h = find_h; }
        have_entry = true;
    }

    let fn_fn: FindNextFileAFn = unsafe { core::mem::transmute(fn_raw) };
    let fc_fn: FindCloseFn = unsafe { core::mem::transmute(fc_raw) };
    loop {
        if !have_entry {
            if fn_fn(find_h, fd_buf.as_mut_ptr()) == 0 {
                let _ = fc_fn(find_h);
                unsafe {
                    (*s).handles[idx].find_h = ptr::null_mut();
                    (*s).handles[idx].dir_done = 1;
                }
                break;
            }
        }
        have_entry = false;
        let attrs = unsafe { *(fd_buf.as_ptr() as *const u32) };
        let name_ptr = unsafe { fd_buf.as_ptr().add(44) };
        let nlen = unsafe { cstr_len(name_ptr) };
        let is_dot = nlen == 1 && unsafe { *name_ptr } == b'.';
        let is_dotdot = nlen == 2 && unsafe { *name_ptr } == b'.' && unsafe { *name_ptr.add(1) } == b'.';
        if !is_dot && !is_dotdot {
            let kind: u8 = if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
                STAT_KIND_SYMLINK as u8
            } else if (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
                STAT_KIND_DIR as u8
            } else {
                STAT_KIND_FILE as u8
            };
            let rec_len = nlen.wrapping_add(2);
            if out_pos.wrapping_add(rec_len) > len {
                if nlen <= 255 {
                    unsafe {
                        (*s).handles[idx].dir_has_pending = 1;
                        (*s).handles[idx].dir_pending_kind = kind;
                        (*s).handles[idx].dir_pending_len = nlen as u8;
                        (*s).dir_pending_tok = handle;
                        let mut j = 0usize;
                        while j < nlen {
                            (*s).dir_pending_name[j] = *name_ptr.add(j);
                            j += 1;
                        }
                    }
                }
                break;
            }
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
    let cf_raw = unsafe { (*s).p_create_file_a };
    let st_raw = unsafe { (*s).p_set_file_time };
    let ch_raw = unsafe { (*s).p_close_handle };
    if cf_raw.is_null() || st_raw.is_null() || ch_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    if at_nsec >= 1_000_000_000 || mt_nsec >= 1_000_000_000 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let open_flags = if (flags & PATH_SET_TIMES_FLAG_NOFOLLOW) != 0 {
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT
    } else {
        FILE_FLAG_BACKUP_SEMANTICS
    };
    let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
    let h = cf(
        cbuf.as_ptr(),
        FILE_WRITE_ATTRIBUTES,
        FILE_SHARE_ALL,
        ptr::null_mut(),
        OPEN_EXISTING,
        open_flags,
        ptr::null_mut(),
    );
    if (h as usize) == INVALID_HANDLE_VALUE {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
        return;
    }
    let mut now_ft: u64 = 0;
    if (flags & (0x02 | 0x08)) != 0 {
        let gt_raw = unsafe { (*s).p_get_time_ft };
        if !gt_raw.is_null() {
            let gt: GetSystemTimeAsFileTimeFn = unsafe { core::mem::transmute(gt_raw) };
            gt(&raw mut now_ft);
        }
    }
    // Backwards-compatible: if lower 4 bits are all 0, set both from explicit args.
    let eff_flags = if (flags & 0x0f) == 0 { 0x01 | 0x04 } else { flags };
    let at_ft = if (eff_flags & 0x02) != 0 { now_ft } else { unix_ns_to_filetime(at_sec, at_nsec) };
    let mt_ft = if (eff_flags & 0x08) != 0 { now_ft } else { unix_ns_to_filetime(mt_sec, mt_nsec) };
    let at_ptr = if (eff_flags & (0x01 | 0x02)) != 0 { &raw const at_ft } else { ptr::null() };
    let mt_ptr = if (eff_flags & (0x04 | 0x08)) != 0 { &raw const mt_ft } else { ptr::null() };
    let st_fn: SetFileTimeFn = unsafe { core::mem::transmute(st_raw) };
    let ok = st_fn(h, ptr::null(), at_ptr, mt_ptr) != 0;
    let err = if ok { 0 } else { unsafe { last_err(s) } };
    let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
    let _ = ch(h);
    unsafe { complete_inline(ov, err, 0, 0); }
}

extern "C" fn handle_wait_iocp_cb(param: *mut u8, _timed_out: u8) {
    let op_tag = param as usize;
    let s = unsafe { state_ptr() };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    let iocp = unsafe { (*s).iocp };
    if !pq_raw.is_null() && !iocp.is_null() && op_tag >= 1 && op_tag <= MAX_OPS {
        let pq: PostQueuedCsFn = unsafe { core::mem::transmute(pq_raw) };
        let _ = pq(iocp, 0, op_tag, ptr::null_mut());
    }
}

unsafe fn pack_win_watch_events(src: *const u8, src_len: usize, dst: *mut u8, dst_cap: usize) -> usize {
    if dst.is_null() || dst_cap < 16 {
        return 0;
    }
    if src.is_null() || src_len < 12 {
        unsafe {
            *(dst as *mut u32) = 1u32 << 31; // WATCH_EVENT_RESCAN
            *(dst.add(4) as *mut u32) = 0;
            *(dst.add(8) as *mut u32) = 0;
            *(dst.add(12) as *mut u32) = 0;
        }
        return 16;
    }
    let mut written: usize = 0;
    let mut off: usize = 0;
    while off.wrapping_add(12) <= src_len {
        let next_off = unsafe { *(src.add(off) as *const u32) } as usize;
        let action = unsafe { *(src.add(off + 4) as *const u32) };
        let name_bytes = unsafe { *(src.add(off + 8) as *const u32) } as usize;
        if off.wrapping_add(12).wrapping_add(name_bytes) > src_len {
            break;
        }
        let ev_bits: u32 = if action == 1 {
            1 << 0 // WATCH_EVENT_CREATE
        } else if action == 2 {
            1 << 2 // WATCH_EVENT_REMOVE
        } else if action == 4 {
            1 << 3 // WATCH_EVENT_RENAME_FROM
        } else if action == 5 {
            1 << 4 // WATCH_EVENT_RENAME_TO
        } else {
            1 << 1 // WATCH_EVENT_MODIFY
        };
        let mut utf8 = [0u8; 512];
        let mut ulen = 0usize;
        let wcount = name_bytes / 2;
        let mut wi = 0usize;
        while wi < wcount && ulen + 3 < 512 {
            let cu = unsafe { *(src.add(off + 12 + wi * 2) as *const u16) };
            if cu == b'\\' as u16 {
                utf8[ulen] = b'/';
                ulen += 1;
            } else if cu < 0x80 {
                utf8[ulen] = cu as u8;
                ulen += 1;
            } else if cu < 0x800 {
                utf8[ulen] = (0xC0 | (cu >> 6)) as u8;
                utf8[ulen + 1] = (0x80 | (cu & 0x3F)) as u8;
                ulen += 2;
            } else {
                utf8[ulen] = (0xE0 | (cu >> 12)) as u8;
                utf8[ulen + 1] = (0x80 | ((cu >> 6) & 0x3F)) as u8;
                utf8[ulen + 2] = (0x80 | (cu & 0x3F)) as u8;
                ulen += 3;
            }
            wi += 1;
        }
        let rec_size = (16usize.wrapping_add(ulen).wrapping_add(3)) & !3usize;
        if written.wrapping_add(rec_size) > dst_cap {
            if written > 0 {
                return written;
            }
            unsafe {
                *(dst as *mut u32) = 1u32 << 31;
                *(dst.add(4) as *mut u32) = 0;
                *(dst.add(8) as *mut u32) = 0;
                *(dst.add(12) as *mut u32) = 0;
            }
            return 16;
        }
        unsafe {
            *(dst.add(written) as *mut u32) = ev_bits;
            *(dst.add(written + 4) as *mut u32) = 0;
            *(dst.add(written + 8) as *mut u32) = ulen as u32;
            *(dst.add(written + 12) as *mut u32) = 0;
            let mut k = 0usize;
            while k < ulen { *dst.add(written + 16 + k) = utf8[k]; k += 1; }
            while 16 + k < rec_size { *dst.add(written + 16 + k) = 0; k += 1; }
        }
        written = written.wrapping_add(rec_size);
        if next_off == 0 {
            break;
        }
        off = off.wrapping_add(next_off);
    }
    if written == 0 {
        unsafe {
            *(dst as *mut u32) = 1u32 << 31;
            *(dst.add(4) as *mut u32) = 0;
            *(dst.add(8) as *mut u32) = 0;
            *(dst.add(12) as *mut u32) = 0;
        }
        return 16;
    }
    written
}

extern "C" fn abi_watch_read(ov: *mut Overlapped, handle: u64, buf: *mut u8, len: usize) {
    let s = unsafe { state_ptr() };
    if buf.is_null() || len < 16 {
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
    let rdc_raw = unsafe { (*s).p_read_dir_changes_w };
    let fp_raw = unsafe { (*s).p_get_final_path_a };
    let cf_raw = unsafe { (*s).p_create_file_a };
    if !rdc_raw.is_null() && !fp_raw.is_null() && !cf_raw.is_null() {
        let mut wh = unsafe { (*s).handles[idx].watch_h };
        if wh.is_null() {
            let mut pbuf = [0u8; 4096];
            let fp_fn: GetFinalPathNameByHandleAFn = unsafe { core::mem::transmute(fp_raw) };
            let plen = fp_fn(unsafe { (*s).handles[idx].raw }, pbuf.as_mut_ptr(), 4095, 0) as usize;
            if plen == 0 || plen >= 4095 {
                unsafe { complete_inline(ov, last_err(s), 0, 0); }
                return;
            }
            pbuf[plen] = 0;
            let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
            // FILE_LIST_DIRECTORY (1), FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED (0x4200_0000)
            let h = cf(pbuf.as_ptr(), 0x0000_0001, FILE_SHARE_ALL, ptr::null_mut(), OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, ptr::null_mut());
            if (h as usize) == INVALID_HANDLE_VALUE || h.is_null() {
                unsafe { complete_inline(ov, last_err(s), 0, 0); }
                return;
            }
            if !unsafe { bind_handle_iocp(s, h) } {
                let ch_raw = unsafe { (*s).p_close_handle };
                if !ch_raw.is_null() {
                    let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                    let _ = ch(h);
                }
                unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
                return;
            }
            wh = h;
            unsafe { (*s).handles[idx].watch_h = wh; }
        }
        let alloc_fn = match unsafe { (*s).host.alloc } {
            Some(f) => f,
            None => {
                unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                return;
            }
        };
        let stage_sz: usize = 8192;
        let stage = alloc_fn(stage_sz);
        if stage.is_null() {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        let op_idx = match unsafe { alloc_op(s) } {
            Some(i) => i,
            None => {
                if let Some(ff) = unsafe { (*s).host.free } { ff(stage); }
                unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
                return;
            }
        };
        unsafe {
            (*s).ops[op_idx].kind = OP_IOCP_WATCH;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].handle = wh;
            (*s).ops[op_idx].buf = buf;
            (*s).ops[op_idx].len = len;
            (*s).ops[op_idx].buf2 = stage;
            (*s).ops[op_idx].len2 = stage_sz;
        }
        let rdc: ReadDirChangesWFn = unsafe { core::mem::transmute(rdc_raw) };
        let ok = rdc(wh, stage, stage_sz as u32, 0, 0x0000_005f, ptr::null_mut(), unsafe { &raw mut (*s).ops[op_idx].win_ov }, ptr::null_mut());
        if ok != 0 {
            return; // IOCP will deliver completion
        }
        let gle_raw = unsafe { (*s).p_get_last_error };
        let raw_err = if !gle_raw.is_null() {
            let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
            gle()
        } else {
            1
        };
        if raw_err == 997 {
            return; // ERROR_IO_PENDING -> IOCP
        }
        if let Some(ff) = unsafe { (*s).host.free } { ff(stage); }
        unsafe {
            free_op(s, op_idx);
            complete_inline(ov, map_win32_error(raw_err), 0, 0);
        }
        return;
    }
    unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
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
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_ASYNC_WORKER;
            (*s).ops[op_idx].work_kind = WORK_PATH_STAT;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].buf2 = path;
            (*s).ops[op_idx].len2 = len;
            (*s).ops[op_idx].arg_u32 = flags;
            (*s).ops[op_idx].buf = out;
            (*s).ops[op_idx].len = cap;
        }
        if unsafe { submit_fs_work(s, op_idx) } {
            return;
        }
        unsafe { free_op(s, op_idx); }
    }
    let ga_raw = unsafe { (*s).p_get_file_attr_ex_a };
    if ga_raw.is_null() || out.is_null() || cap < core::mem::size_of::<AbiStat>() {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut fad = Win32FileAttributeData {
        file_attributes: 0,
        creation_time_lo: 0,
        creation_time_hi: 0,
        last_access_time_lo: 0,
        last_access_time_hi: 0,
        last_write_time_lo: 0,
        last_write_time_hi: 0,
        file_size_hi: 0,
        file_size_lo: 0,
    };
    let ga: GetFileAttributesExAFn = unsafe { core::mem::transmute(ga_raw) };
    if ga(cbuf.as_ptr(), 0, (&raw mut fad) as *mut u8) == 0 {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
        return;
    }
    let st_out = out as *mut AbiStat;
    let is_reparse = (fad.file_attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
    let is_dir = (fad.file_attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    let is_ro = (fad.file_attributes & FILE_ATTRIBUTE_READONLY) != 0;
    let size = ((fad.file_size_hi as u64) << 32) | (fad.file_size_lo as u64);
    let mtime_ns = filetime_to_unix_ns(fad.last_write_time_lo, fad.last_write_time_hi);
    let atime_ns = filetime_to_unix_ns(fad.last_access_time_lo, fad.last_access_time_hi);
    let btime_ns = filetime_to_unix_ns(fad.creation_time_lo, fad.creation_time_hi);
    unsafe {
        (*st_out).kind = if (flags & PATH_STAT_FLAG_NOFOLLOW) != 0 && is_reparse {
            STAT_KIND_SYMLINK
        } else if is_dir {
            STAT_KIND_DIR
        } else {
            STAT_KIND_FILE
        };
        (*st_out).mode = if is_dir {
            if is_ro { 0o555 } else { 0o755 }
        } else if is_ro {
            0o444
        } else {
            0o644
        };
        (*st_out).uid = 0;
        (*st_out).gid = 0;
        (*st_out).size = size;
        (*st_out).mtime_ns = mtime_ns;
        (*st_out).atime_ns = atime_ns;
        (*st_out).ctime_ns = mtime_ns;
        (*st_out).btime_ns = btime_ns;
        (*st_out).nlink = 1;
        (*st_out).ino = 0;
        (*st_out).dev = 0;
        (*st_out).rdev = 0;
        (*st_out).blksize = 4096;
        (*st_out).blocks = (size.wrapping_add(511) / 512) as i64;
        (*st_out).valid_mask = 0x1f;
        complete_inline(ov, 0, 0, 0);
    }
}

extern "C" fn abi_path_mkdir(ov: *mut Overlapped, path: *const u8, len: usize, _mode: u32) {
    let s = unsafe { state_ptr() };
    let cd_raw = unsafe { (*s).p_create_dir_a };
    if cd_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let cd: CreateDirectoryAFn = unsafe { core::mem::transmute(cd_raw) };
    if cd(cbuf.as_ptr(), ptr::null_mut()) != 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_path_remove(ov: *mut Overlapped, path: *const u8, len: usize, flags: u32) {
    let s = unsafe { state_ptr() };
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let ok = if (flags & (PATH_REMOVE_FLAG_DIR | 0x200)) != 0 {
        let rd_raw = unsafe { (*s).p_remove_dir_a };
        if rd_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let rd: RemoveDirectoryAFn = unsafe { core::mem::transmute(rd_raw) };
        rd(cbuf.as_ptr()) != 0
    } else {
        let df_raw = unsafe { (*s).p_delete_file_a };
        if df_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let df: DeleteFileAFn = unsafe { core::mem::transmute(df_raw) };
        if df(cbuf.as_ptr()) != 0 {
            true
        } else {
            // Retry after clearing FILE_ATTRIBUTE_READONLY on ERROR_ACCESS_DENIED (5).
            let gfa_raw = unsafe { (*s).p_get_file_attr_a };
            let sfa_raw = unsafe { (*s).p_set_file_attr_a };
            if !gfa_raw.is_null() && !sfa_raw.is_null() {
                let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
                let attrs = gfa(cbuf.as_ptr());
                if attrs != u32::MAX && (attrs & FILE_ATTRIBUTE_READONLY) != 0 {
                    let sfa: SetFileAttributesAFn = unsafe { core::mem::transmute(sfa_raw) };
                    let _ = sfa(cbuf.as_ptr(), attrs & !FILE_ATTRIBUTE_READONLY);
                    df(cbuf.as_ptr()) != 0
                } else {
                    false
                }
            } else {
                false
            }
        }
    };
    if ok {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_path_rename(
    ov: *mut Overlapped,
    old_p: *const u8,
    old_len: usize,
    new_p: *const u8,
    new_len: usize,
) {
    let s = unsafe { state_ptr() };
    let mf_raw = unsafe { (*s).p_move_file_ex_a };
    if mf_raw.is_null() {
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
    let mf: MoveFileExAFn = unsafe { core::mem::transmute(mf_raw) };
    if mf(b1.as_ptr(), b2.as_ptr(), MOVEFILE_REPLACE_EXISTING) != 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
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
    let s = unsafe { state_ptr() };
    let hl_raw = unsafe { (*s).p_create_hard_link_a };
    if hl_raw.is_null() {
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
    let hl: CreateHardLinkAFn = unsafe { core::mem::transmute(hl_raw) };
    if hl(b2.as_ptr(), b1.as_ptr(), ptr::null_mut()) != 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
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

unsafe fn wsa_last_err(s: *mut PalState) -> i32 {
    let raw = unsafe { (*s).p_wsa_last_err };
    if raw.is_null() {
        return 0;
    }
    let f: WsaGetLastErrorFn = unsafe { core::mem::transmute(raw) };
    f()
}

unsafe fn set_sock_nonblock(s: *mut PalState, sock: usize) {
    let raw = unsafe { (*s).p_ioctlsocket };
    if !raw.is_null() {
        let f: IoctlSocketFn = unsafe { core::mem::transmute(raw) };
        let mut nb: u32 = 1;
        let _ = f(sock, FIONBIO, &raw mut nb);
    }
}

extern "C" fn abi_net_open(ov: *mut Overlapped, addr_ptr: *const u8, addr_len: usize, port: u32, flags: u32) {
    let s = unsafe { state_ptr() };
    let sk_raw = unsafe { (*s).p_socket };
    let bd_raw = unsafe { (*s).p_bind };
    let ls_raw = unsafe { (*s).p_listen };
    let cn_raw = unsafe { (*s).p_connect };
    let cs_raw = unsafe { (*s).p_closesocket };
    if sk_raw.is_null() || bd_raw.is_null() || ls_raw.is_null() || cn_raw.is_null() || cs_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut ip4 = [0u8; 4];
    if addr_len > 0 && !unsafe { parse_ipv4(addr_ptr, addr_len, &mut ip4) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let is_udp = (flags & (1 << 2)) != 0;
    let cs_fn: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
    let wsa_sk_raw = unsafe { (*s).p_wsa_socket_a };
    let sock = if !wsa_sk_raw.is_null() {
        let wsa_sk: WsaSocketAFn = unsafe { core::mem::transmute(wsa_sk_raw) };
        wsa_sk(
            AF_INET,
            if is_udp { SOCK_DGRAM } else { SOCK_STREAM },
            if is_udp { IPPROTO_UDP } else { IPPROTO_TCP },
            ptr::null_mut(),
            0,
            WSA_FLAG_OVERLAPPED,
        )
    } else {
        let sk_fn: SocketFn = unsafe { core::mem::transmute(sk_raw) };
        sk_fn(
            AF_INET,
            if is_udp { SOCK_DGRAM } else { SOCK_STREAM },
            if is_udp { IPPROTO_UDP } else { IPPROTO_TCP },
        )
    };
    if sock == INVALID_HANDLE_VALUE {
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    unsafe { set_sock_nonblock(s, sock); }
    let mut sa = SockAddrIn {
        family: AF_INET as u16,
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
            let _ = so_fn(sock, SOL_SOCKET, SO_REUSEADDR, (&raw const one) as *const u8, 4);
        }
        let bd_fn: BindFn = unsafe { core::mem::transmute(bd_raw) };
        if bd_fn(sock, (&raw const sa) as *const u8, 16) != 0 {
            let _ = cs_fn(sock);
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            return;
        }
        if !is_udp {
            let ls_fn: ListenFn = unsafe { core::mem::transmute(ls_raw) };
            if ls_fn(sock, 128) != 0 {
                let _ = cs_fn(sock);
                unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
                return;
            }
        }
        let mut eff_port = port as u64;
        let gsn_raw = unsafe { (*s).p_getsockname };
        if !gsn_raw.is_null() {
            let gsn_fn: GetSockNameFn = unsafe { core::mem::transmute(gsn_raw) };
            let mut slen: i32 = 16;
            if gsn_fn(sock, (&raw mut sa) as *mut u8, &raw mut slen) == 0 {
                eff_port = ((((sa.port_be & 0xff) << 8) | ((sa.port_be >> 8) & 0xff)) as u16) as u64;
            }
        }
        match unsafe { alloc_handle(s, sock as Handle, HANDLE_SOCKET) } {
            Some(tok) => unsafe { complete_inline(ov, 0, eff_port, tok); },
            None => {
                let _ = cs_fn(sock);
                unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            }
        }
        return;
    }

    let cn_fn: ConnectFn = unsafe { core::mem::transmute(cn_raw) };
    if cn_fn(sock, (&raw const sa) as *const u8, 16) != 0 {
        let we = unsafe { wsa_last_err(s) };
        if we == WSAEWOULDBLOCK || we == WSAEINPROGRESS {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_NET_CONNECT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].handle = sock as Handle;
                    (*s).ops[op_idx].deadline_ms = port as u64;
                }
                return;
            }
            let _ = cs_fn(sock);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        let _ = cs_fn(sock);
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    match unsafe { alloc_handle(s, sock as Handle, HANDLE_SOCKET) } {
        Some(tok) => {
            if let Some(hidx) = unsafe { find_handle_idx(s, tok) } {
                if unsafe { bind_handle_iocp(s, sock as Handle) } {
                    unsafe { (*s).handles[hidx].is_overlapped = 1; }
                }
            }
            unsafe { complete_inline(ov, 0, port as u64, tok); }
        }
        None => {
            let _ = cs_fn(sock);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
}

extern "C" fn abi_net_accept(ov: *mut Overlapped, listener: u64) {
    let s = unsafe { state_ptr() };
    let ac_raw = unsafe { (*s).p_accept };
    let cs_raw = unsafe { (*s).p_closesocket };
    if ac_raw.is_null() || cs_raw.is_null() {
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
    let lsock = unsafe { (*s).handles[idx].raw } as usize;
    let ac_fn: AcceptFn = unsafe { core::mem::transmute(ac_raw) };
    let csock = ac_fn(lsock, ptr::null_mut(), ptr::null_mut());
    if csock == INVALID_HANDLE_VALUE {
        let we = unsafe { wsa_last_err(s) };
        if we == WSAEWOULDBLOCK {
            if let Some(op_idx) = unsafe { alloc_op(s) } {
                unsafe {
                    (*s).ops[op_idx].kind = OP_ACCEPT;
                    (*s).ops[op_idx].guest_ov = ov;
                    (*s).ops[op_idx].handle = lsock as Handle;
                }
                return;
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    unsafe { set_sock_nonblock(s, csock); }
    match unsafe { alloc_handle(s, csock as Handle, HANDLE_SOCKET) } {
        Some(tok) => {
            if let Some(hidx) = unsafe { find_handle_idx(s, tok) } {
                if unsafe { bind_handle_iocp(s, csock as Handle) } {
                    unsafe { (*s).handles[hidx].is_overlapped = 1; }
                }
            }
            unsafe { complete_inline(ov, 0, 0, tok); }
        }
        None => {
            let cs_fn: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
            let _ = cs_fn(csock);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
        }
    }
}

extern "C" fn abi_path_symlink(
    ov: *mut Overlapped,
    target: *const u8,
    t_len: usize,
    link: *const u8,
    l_len: usize,
    _flags: u32,
) {
    let s = unsafe { state_ptr() };
    let cs_raw = unsafe { (*s).p_create_symlink_a };
    if cs_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut b_target = [0u8; 4096];
    let mut b_link = [0u8; 4096];
    if !unsafe { copy_c_path(target, t_len, b_target.as_mut_ptr(), 4096) }
        || !unsafe { copy_c_path(link, l_len, b_link.as_mut_ptr(), 4096) }
    {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut sym_flags = SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE;
    let gfa_raw = unsafe { (*s).p_get_file_attr_a };
    if !gfa_raw.is_null() {
        let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
        let attrs = gfa(b_target.as_ptr());
        if attrs != u32::MAX && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
            sym_flags |= SYMBOLIC_LINK_FLAG_DIRECTORY;
        }
    }
    let cs: CreateSymbolicLinkAFn = unsafe { core::mem::transmute(cs_raw) };
    if cs(b_link.as_ptr(), b_target.as_ptr(), sym_flags) != 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn abi_path_readlink(
    ov: *mut Overlapped,
    path: *const u8,
    len: usize,
    out: *mut u8,
    cap: usize,
) {
    let s = unsafe { state_ptr() };
    let cf_raw = unsafe { (*s).p_create_file_a };
    let dio_raw = unsafe { (*s).p_device_io_ctrl };
    let ch_raw = unsafe { (*s).p_close_handle };
    if cf_raw.is_null() || dio_raw.is_null() || ch_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    if out.is_null() || cap == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let cf: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
    let h = cf(
        cbuf.as_ptr(),
        0,
        FILE_SHARE_ALL,
        ptr::null_mut(),
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        ptr::null_mut(),
    );
    if (h as usize) == INVALID_HANDLE_VALUE {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
        return;
    }
    let dio: DeviceIoControlFn = unsafe { core::mem::transmute(dio_raw) };
    let mut rbuf = [0u8; 4096];
    let mut bytes_ret: u32 = 0;
    let ok = dio(
        h,
        FSCTL_GET_REPARSE_POINT,
        ptr::null_mut(),
        0,
        rbuf.as_mut_ptr(),
        4096,
        &raw mut bytes_ret,
        ptr::null_mut(),
    ) != 0;
    let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
    let _ = ch(h);
    if !ok || bytes_ret < 20 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let tag = unsafe { *(rbuf.as_ptr() as *const u32) };
    // IO_REPARSE_TAG_SYMLINK = 0xA000000C (path_buf at +20), IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003 (path_buf at +16)
    let (sub_off, sub_len, base_off) = if tag == 0xA000_000C {
        let so = unsafe { *(rbuf.as_ptr().add(8) as *const u16) } as usize;
        let sl = unsafe { *(rbuf.as_ptr().add(10) as *const u16) } as usize;
        (so, sl, 20usize)
    } else if tag == 0xA000_0003 {
        let so = unsafe { *(rbuf.as_ptr().add(8) as *const u16) } as usize;
        let sl = unsafe { *(rbuf.as_ptr().add(10) as *const u16) } as usize;
        (so, sl, 16usize)
    } else {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    };
    let start_b = base_off.wrapping_add(sub_off);
    if start_b.wrapping_add(sub_len) > bytes_ret as usize {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    // Decode UTF-16LE substitute name to UTF-8, stripping `\??\` prefix if present.
    let mut w_idx = 0usize;
    let w_count = sub_len / 2;
    if w_count >= 4 {
        let c0 = unsafe { *(rbuf.as_ptr().add(start_b) as *const u16) };
        let c1 = unsafe { *(rbuf.as_ptr().add(start_b + 2) as *const u16) };
        let c2 = unsafe { *(rbuf.as_ptr().add(start_b + 4) as *const u16) };
        let c3 = unsafe { *(rbuf.as_ptr().add(start_b + 6) as *const u16) };
        if c0 == b'\\' as u16 && c1 == b'?' as u16 && c2 == b'?' as u16 && c3 == b'\\' as u16 {
            w_idx = 4;
        }
    }
    let mut out_pos = 0usize;
    while w_idx < w_count && out_pos < cap {
        let cu = unsafe { *(rbuf.as_ptr().add(start_b + w_idx * 2) as *const u16) };
        if cu < 0x80 {
            unsafe { *out.add(out_pos) = cu as u8; }
            out_pos += 1;
        } else if cu < 0x800 && out_pos + 2 <= cap {
            unsafe {
                *out.add(out_pos) = (0xC0 | (cu >> 6)) as u8;
                *out.add(out_pos + 1) = (0x80 | (cu & 0x3F)) as u8;
            }
            out_pos += 2;
        } else if out_pos + 3 <= cap {
            unsafe {
                *out.add(out_pos) = (0xE0 | (cu >> 12)) as u8;
                *out.add(out_pos + 1) = (0x80 | ((cu >> 6) & 0x3F)) as u8;
                *out.add(out_pos + 2) = (0x80 | (cu & 0x3F)) as u8;
            }
            out_pos += 3;
        }
        w_idx += 1;
    }
    unsafe { complete_inline(ov, 0, 0, out_pos as u64); }
}

extern "C" fn abi_path_chmod(ov: *mut Overlapped, path: *const u8, len: usize, mode: u32) {
    let s = unsafe { state_ptr() };
    let gfa_raw = unsafe { (*s).p_get_file_attr_a };
    let sfa_raw = unsafe { (*s).p_set_file_attr_a };
    if gfa_raw.is_null() || sfa_raw.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let mut cbuf = [0u8; 4096];
    if !unsafe { copy_c_path(path, len, cbuf.as_mut_ptr(), 4096) } {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let gfa: GetFileAttributesAFn = unsafe { core::mem::transmute(gfa_raw) };
    let cur = gfa(cbuf.as_ptr());
    if cur == u32::MAX {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
        return;
    }
    let next = if (mode & 0o222) == 0 {
        cur | FILE_ATTRIBUTE_READONLY
    } else {
        cur & !FILE_ATTRIBUTE_READONLY
    };
    let sfa: SetFileAttributesAFn = unsafe { core::mem::transmute(sfa_raw) };
    if sfa(cbuf.as_ptr(), next) != 0 {
        unsafe { complete_inline(ov, 0, 0, 0); }
    } else {
        unsafe { complete_inline(ov, last_err(s), 0, 0); }
    }
}

extern "C" fn net_lookup_worker(param: *mut u8) -> u32 {
    let op_tag = param as usize;
    if op_tag == 0 || op_tag > MAX_OPS {
        return 0;
    }
    let op_idx = op_tag - 1;
    let s = unsafe { state_ptr() };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    let iocp = unsafe { (*s).iocp };
    let gai_raw = unsafe { (*s).p_getaddrinfo };
    let fai_raw = unsafe { (*s).p_freeaddrinfo };

    let mut err: u32 = ERROR_NOENT;
    let mut written: u64 = 0;

    if !gai_raw.is_null() && !fai_raw.is_null() && unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) } == 0 {
        let name_ptr = unsafe { (*s).ops[op_idx].handle } as *const u8;
        let name_len = unsafe { (*s).ops[op_idx].deadline_ms } as usize;
        let out = unsafe { (*s).ops[op_idx].buf };
        let cap = unsafe { (*s).ops[op_idx].len };
        let mut host_c = [0u8; 256];
        let mut valid = !name_ptr.is_null() && name_len > 0 && name_len <= 255;
        let mut i = 0usize;
        while valid && i < name_len {
            let b = unsafe { *name_ptr.add(i) };
            if b == 0 {
                valid = false;
                break;
            }
            host_c[i] = b;
            i = i.wrapping_add(1);
        }
        if valid {
            host_c[name_len] = 0;
            let mut hints = [0u8; 48];
            unsafe {
                *(hints.as_mut_ptr().add(4) as *mut i32) = 0; // AF_UNSPEC
                *(hints.as_mut_ptr().add(8) as *mut i32) = SOCK_STREAM;
            }
            let mut res: *mut u8 = ptr::null_mut();
            let gai: GetAddrInfoFn = unsafe { core::mem::transmute(gai_raw) };
            if gai(host_c.as_ptr(), ptr::null(), hints.as_ptr(), &raw mut res) == 0 && !res.is_null() {
                // Collect up to 32 addresses (IPv4 and IPv6), then pack:
                // [total_len:u32][count:u32][families[0..count]][addr_0..addr_{count-1}]
                let mut fams = [0u8; 32];
                let mut addrs = [[0u8; 16]; 32];
                let mut count: usize = 0;
                let mut payload_bytes: usize = 0;
                let mut cur = res;
                while !cur.is_null() && count < 32 {
                    let fam = unsafe { *(cur.add(4) as *const i32) };
                    let sa = unsafe { *(cur.add(32) as *const *const u8) };
                    if fam == AF_INET && !sa.is_null() {
                        let next_total = 8usize.wrapping_add(count + 1).wrapping_add(payload_bytes + 4);
                        if next_total <= cap {
                            fams[count] = 4;
                            let mut k = 0usize;
                            while k < 4 {
                                addrs[count][k] = unsafe { *sa.add(4 + k) };
                                k += 1;
                            }
                            count += 1;
                            payload_bytes += 4;
                        }
                    } else if fam == AF_INET6 && !sa.is_null() {
                        let next_total = 8usize.wrapping_add(count + 1).wrapping_add(payload_bytes + 16);
                        if next_total <= cap {
                            fams[count] = 6;
                            let mut k = 0usize;
                            while k < 16 {
                                addrs[count][k] = unsafe { *sa.add(8 + k) };
                                k += 1;
                            }
                            count += 1;
                            payload_bytes += 16;
                        }
                    }
                    cur = unsafe { *(cur.add(40) as *const *mut u8) };
                }
                let fai: FreeAddrInfoFn = unsafe { core::mem::transmute(fai_raw) };
                fai(res);
                if count > 0 && unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) } == 0 {
                    let total = 8usize.wrapping_add(count).wrapping_add(payload_bytes);
                    unsafe {
                        *(out as *mut u32) = total as u32;
                        *(out.add(4) as *mut u32) = count as u32;
                        let mut idx = 0usize;
                        while idx < count {
                            *out.add(8 + idx) = fams[idx];
                            idx += 1;
                        }
                        let mut pos = 8usize.wrapping_add(count);
                        idx = 0;
                        while idx < count {
                            let alen = if fams[idx] == 6 { 16usize } else { 4usize };
                            let mut k = 0usize;
                            while k < alen {
                                *out.add(pos + k) = addrs[idx][k];
                                k += 1;
                            }
                            pos = pos.wrapping_add(alen);
                            idx += 1;
                        }
                    }
                    err = 0;
                    written = total as u64;
                }
            }
        }
    }

    unsafe {
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_err, err);
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_result, written);
        __srk_dmb();
    }
    if !pq_raw.is_null() && !iocp.is_null() {
        let pq: PostQueuedCsFn = unsafe { core::mem::transmute(pq_raw) };
        let _ = pq(iocp, written as u32, op_tag, ptr::null_mut());
    }
    0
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
    let ct_raw = unsafe { (*s).p_create_thread };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    if unsafe { (*s).p_getaddrinfo }.is_null() || unsafe { (*s).p_freeaddrinfo }.is_null() || ct_raw.is_null() || pq_raw.is_null() || unsafe { (*s).iocp }.is_null() {
        unsafe { complete_inline(ov, ERROR_NOENT, 0, 0); }
        return;
    }
    let op_idx = match unsafe { alloc_op(s) } {
        Some(idx) => idx,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    unsafe {
        (*s).ops[op_idx].kind = OP_ASYNC_WORKER;
        (*s).ops[op_idx].guest_ov = ov;
        (*s).ops[op_idx].buf = out;
        (*s).ops[op_idx].len = cap;
        (*s).ops[op_idx].handle = name_ptr as Handle;
        (*s).ops[op_idx].deadline_ms = name_len as u64;
        (*s).ops[op_idx].worker_canceled = 0;
        (*s).ops[op_idx].worker_err = 0;
        (*s).ops[op_idx].worker_result = 0;
        __srk_dmb();
    }
    let ct: CreateThreadFn = unsafe { core::mem::transmute(ct_raw) };
    let th = ct(ptr::null_mut(), 0, net_lookup_worker, (op_idx + 1) as *mut u8, 0, ptr::null_mut());
    if th.is_null() {
        unsafe {
            free_op(s, op_idx);
            complete_inline(ov, ERROR_NOMEM, 0, 0);
        }
        return;
    }
    let ch_raw = unsafe { (*s).p_close_handle };
    if !ch_raw.is_null() {
        let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
        let _ = ch(th);
    }
}

extern "C" fn net_cert_verify_worker(param: *mut u8) -> u32 {
    let op_tag = param as usize;
    if op_tag == 0 || op_tag > MAX_OPS {
        return 0;
    }
    let op_idx = op_tag - 1;
    let s = unsafe { state_ptr() };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    let iocp = unsafe { (*s).iocp };

    let mut err: u32 = 0;
    let mut valid_flag: u64 = 0;

    let cc_raw = unsafe { (*s).p_cert_create_ctx };
    let fc_raw = unsafe { (*s).p_cert_free_ctx };
    let gc_raw = unsafe { (*s).p_cert_get_chain };
    let vp_raw = unsafe { (*s).p_cert_verify_policy };
    let fch_raw = unsafe { (*s).p_cert_free_chain };
    if cc_raw.is_null() || fc_raw.is_null() || gc_raw.is_null() || vp_raw.is_null() || fch_raw.is_null() {
        err = ERROR_UNSUPPORTED;
    } else if unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) } == 0 {
        let host = unsafe { (*s).ops[op_idx].buf } as *const u8;
        let host_len = unsafe { (*s).ops[op_idx].len };
        let der = unsafe { (*s).ops[op_idx].handle } as *const u8;
        let der_len = unsafe { (*s).ops[op_idx].deadline_ms } as usize;

        let cc: CertCreateCertCtxFn = unsafe { core::mem::transmute(cc_raw) };
        let fc: CertFreeCertCtxFn = unsafe { core::mem::transmute(fc_raw) };
        let gc: CertGetCertChainFn = unsafe { core::mem::transmute(gc_raw) };
        let vp: CertVerifyCertChainPolicyFn = unsafe { core::mem::transmute(vp_raw) };
        let fch: CertFreeCertChainFn = unsafe { core::mem::transmute(fch_raw) };

        // Parse framed chain: [count:u32][len_0..len_{n-1}:u32][der_0..der_{n-1}]
        // Fall back to raw single DER if der[0] == 0x30 (ASN.1 SEQUENCE).
        let mut leaf_ptr: *const u8 = ptr::null();
        let mut leaf_len: usize = 0;
        let mut extra_store: Handle = ptr::null_mut();

        let is_raw_asn1 = der_len > 2 && unsafe { *der } == 0x30;
        if is_raw_asn1 {
            leaf_ptr = der;
            leaf_len = der_len;
        } else if der_len >= 8 {
            let count = unsafe { *(der as *const u32) } as usize;
            let hdr_bytes = 4usize.wrapping_add(count.wrapping_mul(4));
            if count > 0 && count <= 32 && hdr_bytes <= der_len {
                let mut off = hdr_bytes;
                let mut idx = 0usize;
                let os_raw = unsafe { (*s).p_cert_open_store };
                let ae_raw = unsafe { (*s).p_cert_add_encoded };
                while idx < count {
                    let clen = unsafe { *(der.add(4 + idx * 4) as *const u32) } as usize;
                    if off.wrapping_add(clen) > der_len {
                        leaf_ptr = ptr::null();
                        break;
                    }
                    if idx == 0 {
                        leaf_ptr = unsafe { der.add(off) };
                        leaf_len = clen;
                    } else if !os_raw.is_null() && !ae_raw.is_null() {
                        if extra_store.is_null() {
                            let os: CertOpenStoreFn = unsafe { core::mem::transmute(os_raw) };
                            // CERT_STORE_PROV_MEMORY = 2
                            extra_store = os(2, 0, 0, 0, ptr::null());
                        }
                        if !extra_store.is_null() {
                            let ae: CertAddEncodedCertFn = unsafe { core::mem::transmute(ae_raw) };
                            // CERT_STORE_ADD_ALWAYS = 4
                            let _ = ae(extra_store, 0x0001_0001, unsafe { der.add(off) }, clen as u32, 4, ptr::null_mut());
                        }
                    }
                    off = off.wrapping_add(clen);
                    idx += 1;
                }
            }
        }

        if !leaf_ptr.is_null() && leaf_len > 0 {
            let ctx = cc(0x0001_0001, leaf_ptr, leaf_len as u32);
            if !ctx.is_null() {
                let mut chain_para = [0u8; 40];
                unsafe { *(chain_para.as_mut_ptr() as *mut u32) = 40; }
                let mut chain_ctx: Handle = ptr::null_mut();
                let ok_chain = gc(
                    ptr::null_mut(),
                    ctx,
                    ptr::null_mut(),
                    extra_store,
                    chain_para.as_mut_ptr(),
                    0,
                    ptr::null_mut(),
                    &raw mut chain_ctx,
                ) != 0 && !chain_ctx.is_null();
                if ok_chain {
                    // Convert ASCII/UTF-8 hostname to UTF-16LE for SSL_EXTRA_CERT_CHAIN_POLICY_PARA
                    let mut host_w = [0u16; 256];
                    let mut has_host = false;
                    if !host.is_null() && host_len > 0 && host_len < 255 {
                        let mut hi = 0usize;
                        while hi < host_len {
                            host_w[hi] = unsafe { *host.add(hi) } as u16;
                            hi += 1;
                        }
                        host_w[host_len] = 0;
                        has_host = true;
                    }
                    // SSL_EXTRA_CERT_CHAIN_POLICY_PARA (64-bit: 24 bytes):
                    // +0 cbSize(u32=24), +4 dwAuthType(u32=2 AUTHTYPE_SERVER), +8 fdwChecks(u32=0),
                    // +12 pad(u32), +16 pwszServerName(*const u16)
                    let mut ssl_para = [0u8; 24];
                    unsafe {
                        *(ssl_para.as_mut_ptr() as *mut u32) = 24;
                        *(ssl_para.as_mut_ptr().add(4) as *mut u32) = 2; // AUTHTYPE_SERVER
                        if has_host {
                            *(ssl_para.as_mut_ptr().add(16) as *mut *const u16) = host_w.as_ptr();
                        }
                    }
                    let mut pol_para = [0u8; 24];
                    unsafe {
                        *(pol_para.as_mut_ptr() as *mut u32) = 24;
                        *(pol_para.as_mut_ptr().add(16) as *mut *mut u8) = ssl_para.as_mut_ptr();
                    }
                    let mut pol_status = [0u8; 24];
                    unsafe { *(pol_status.as_mut_ptr() as *mut u32) = 24; }
                    // CERT_CHAIN_POLICY_SSL = 4
                    let ok_pol = vp(4, chain_ctx, pol_para.as_mut_ptr(), pol_status.as_mut_ptr()) != 0
                        && unsafe { *(pol_status.as_ptr().add(4) as *const u32) } == 0;
                    if ok_pol {
                        valid_flag = 1;
                    }
                    fch(chain_ctx);
                }
                let _ = fc(ctx);
            }
        }
        if !extra_store.is_null() {
            let cs_raw = unsafe { (*s).p_cert_close_store };
            if !cs_raw.is_null() {
                let cs: CertCloseStoreFn = unsafe { core::mem::transmute(cs_raw) };
                let _ = cs(extra_store, 0);
            }
        }
    }

    unsafe {
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_err, err);
        ptr::write_volatile(&raw mut (*s).ops[op_idx].worker_result, valid_flag);
        __srk_dmb();
    }
    if !pq_raw.is_null() && !iocp.is_null() {
        let pq: PostQueuedCsFn = unsafe { core::mem::transmute(pq_raw) };
        let _ = pq(iocp, valid_flag as u32, op_tag, ptr::null_mut());
    }
    0
}

extern "C" fn abi_net_cert_verify(
    ov: *mut Overlapped,
    host: *const u8,
    host_len: usize,
    der: *const u8,
    der_len: usize,
) {
    if der.is_null() || der_len == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let ct_raw = unsafe { (*s).p_create_thread };
    let pq_raw = unsafe { (*s).p_post_queued_cs };
    if ct_raw.is_null() || pq_raw.is_null() || unsafe { (*s).iocp }.is_null() {
        unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
        return;
    }
    let op_idx = match unsafe { alloc_op(s) } {
        Some(idx) => idx,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    unsafe {
        (*s).ops[op_idx].kind = OP_ASYNC_WORKER;
        (*s).ops[op_idx].guest_ov = ov;
        (*s).ops[op_idx].buf = host as *mut u8;
        (*s).ops[op_idx].len = host_len;
        (*s).ops[op_idx].handle = der as Handle;
        (*s).ops[op_idx].deadline_ms = der_len as u64;
        (*s).ops[op_idx].worker_canceled = 0;
        (*s).ops[op_idx].worker_err = 0;
        (*s).ops[op_idx].worker_result = 0;
        __srk_dmb();
    }
    let ct: CreateThreadFn = unsafe { core::mem::transmute(ct_raw) };
    let th = ct(ptr::null_mut(), 0, net_cert_verify_worker, (op_idx + 1) as *mut u8, 0, ptr::null_mut());
    if th.is_null() {
        unsafe {
            free_op(s, op_idx);
            complete_inline(ov, ERROR_NOMEM, 0, 0);
        }
        return;
    }
    let ch_raw = unsafe { (*s).p_close_handle };
    if !ch_raw.is_null() {
        let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
        let _ = ch(th);
    }
}

unsafe fn bytes_eq(p: *const u8, len: usize, lit: &[u8]) -> bool {
    if len != lit.len() {
        return false;
    }
    let mut i = 0usize;
    while i < len {
        if unsafe { *p.add(i) } != lit[i] {
            return false;
        }
        i = i.wrapping_add(1);
    }
    true
}

unsafe fn bytes_starts_with(p: *const u8, len: usize, lit: &[u8]) -> bool {
    if len < lit.len() {
        return false;
    }
    let mut i = 0usize;
    while i < lit.len() {
        if unsafe { *p.add(i) } != lit[i] {
            return false;
        }
        i = i.wrapping_add(1);
    }
    true
}

unsafe fn parse_u64_dec(p: *const u8, len: usize) -> u64 {
    let mut v: u64 = 0;
    let mut i = 0usize;
    while i < len {
        let b = unsafe { *p.add(i) };
        if b >= b'0' && b <= b'9' {
            v = v.wrapping_mul(10).wrapping_add((b - b'0') as u64);
        } else {
            break;
        }
        i = i.wrapping_add(1);
    }
    v
}

const STDIO_INHERIT: u8 = 0;
const STDIO_PIPE: u8 = 1;
const STDIO_NULL: u8 = 2;
const STDIO_FD: u8 = 3;
const STDIO_PTY: u8 = 4;

extern "C" fn abi_process_spawn(ov: *mut Overlapped, cfg_ptr: *const u8, cfg_len: usize) {
    let s = unsafe { state_ptr() };
    let cp_raw = unsafe { (*s).p_create_process_a };
    let ch_raw = unsafe { (*s).p_close_handle };
    if cp_raw.is_null() || cfg_ptr.is_null() || cfg_len == 0 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    // 1. Parse program + args (NUL-separated until empty segment)
    let mut cmdline = [0u8; 4096];
    let mut out_pos = 0usize;
    let mut pos = 0usize;
    let mut first = true;
    while pos < cfg_len {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg_len = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg_len == 0 {
            if !first {
                break;
            }
            unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
            return;
        }
        if !first && out_pos < 4094 {
            cmdline[out_pos] = b' ';
            out_pos = out_pos.wrapping_add(1);
        }
        let mut need_quote = false;
        let mut j = 0usize;
        while j < seg_len {
            let b = unsafe { *cfg_ptr.add(start + j) };
            if b == b' ' || b == b'\t' {
                need_quote = true;
                break;
            }
            j = j.wrapping_add(1);
        }
        if need_quote && out_pos < 4093 {
            cmdline[out_pos] = b'"';
            out_pos = out_pos.wrapping_add(1);
        }
        j = 0;
        while j < seg_len && out_pos < 4093 {
            cmdline[out_pos] = unsafe { *cfg_ptr.add(start + j) };
            out_pos = out_pos.wrapping_add(1);
            j = j.wrapping_add(1);
        }
        if need_quote && out_pos < 4094 {
            cmdline[out_pos] = b'"';
            out_pos = out_pos.wrapping_add(1);
        }
        first = false;
    }
    cmdline[out_pos] = 0;

    // 2. Parse optional env vars (NUL-separated until empty segment)
    let mut env_block = [0u8; 4096];
    let mut env_pos = 0usize;
    let mut has_env = false;
    while pos < cfg_len {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg_len = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg_len == 0 {
            break;
        }
        has_env = true;
        let mut j = 0usize;
        while j < seg_len && env_pos < 4093 {
            env_block[env_pos] = unsafe { *cfg_ptr.add(start + j) };
            env_pos = env_pos.wrapping_add(1);
            j = j.wrapping_add(1);
        }
        if env_pos < 4094 {
            env_block[env_pos] = 0;
            env_pos = env_pos.wrapping_add(1);
        }
    }
    env_block[env_pos] = 0;

    // 3. Parse optional cwd (1 NUL-terminated string, optional extra trailing NUL)
    let mut cwd_buf = [0u8; 1024];
    let mut has_cwd = false;
    if pos < cfg_len {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg_len = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg_len > 0 && seg_len < 1024 {
            has_cwd = true;
            let mut j = 0usize;
            while j < seg_len {
                cwd_buf[j] = unsafe { *cfg_ptr.add(start + j) };
                j = j.wrapping_add(1);
            }
            cwd_buf[seg_len] = 0;
            if pos < cfg_len && unsafe { *cfg_ptr.add(pos) } == 0 {
                pos = pos.wrapping_add(1);
            }
        }
    }

    // 4. Parse optional stdio specs (up to 3: stdin, stdout, stderr)
    let mut stdio_kind = [STDIO_INHERIT; 3];
    let mut stdio_fd = [0u64; 3];
    let mut pty_cols: u16 = 80;
    let mut pty_rows: u16 = 24;
    let mut stdio_idx = 0usize;
    while pos < cfg_len && stdio_idx < 3 {
        let start = pos;
        while pos < cfg_len && unsafe { *cfg_ptr.add(pos) } != 0 {
            pos = pos.wrapping_add(1);
        }
        let seg_len = pos - start;
        if pos < cfg_len {
            pos = pos.wrapping_add(1);
        }
        if seg_len == 0 {
            break;
        }
        let sp = unsafe { cfg_ptr.add(start) };
        if unsafe { bytes_eq(sp, seg_len, b"pipe") } {
            stdio_kind[stdio_idx] = STDIO_PIPE;
        } else if unsafe { bytes_eq(sp, seg_len, b"null") } {
            stdio_kind[stdio_idx] = STDIO_NULL;
        } else if unsafe { bytes_starts_with(sp, seg_len, b"fd:") } {
            stdio_kind[stdio_idx] = STDIO_FD;
            stdio_fd[stdio_idx] = unsafe { parse_u64_dec(sp.add(3), seg_len - 3) };
        } else if unsafe { bytes_eq(sp, seg_len, b"pty") || bytes_starts_with(sp, seg_len, b"pty:") } {
            stdio_kind[stdio_idx] = STDIO_PTY;
            if seg_len > 4 {
                let mut k = 4usize;
                let c_start = k;
                while k < seg_len && unsafe { *sp.add(k) } != b',' {
                    k = k.wrapping_add(1);
                }
                let c = unsafe { parse_u64_dec(sp.add(c_start), k - c_start) };
                if c > 0 && c <= 32767 { pty_cols = c as u16; }
                if k < seg_len {
                    k = k.wrapping_add(1);
                    let r_start = k;
                    while k < seg_len && unsafe { *sp.add(k) } != b',' {
                        k = k.wrapping_add(1);
                    }
                    let r = unsafe { parse_u64_dec(sp.add(r_start), k - r_start) };
                    if r > 0 && r <= 32767 { pty_rows = r as u16; }
                }
            }
        }
        stdio_idx = stdio_idx.wrapping_add(1);
    }

    let use_pty = stdio_kind[0] == STDIO_PTY || stdio_kind[1] == STDIO_PTY;
    let use_handles = !use_pty && (stdio_kind[0] != STDIO_INHERIT || stdio_kind[1] != STDIO_INHERIT || stdio_kind[2] != STDIO_INHERIT);

    let mut parent_in_h: Handle = ptr::null_mut();
    let mut parent_out_h: Handle = ptr::null_mut();
    let mut parent_err_h: Handle = ptr::null_mut();
    let mut child_close: [Handle; 4] = [ptr::null_mut(); 4];
    let mut child_close_n = 0usize;

    let mut si_ex = [0u8; 112]; // STARTUPINFOEXA = STARTUPINFOA(104) + lpAttributeList(8)
    let mut attr_buf = [0u8; 128];
    let mut attr_list_inited = false;
    let mut hpcon: Handle = ptr::null_mut();
    let mut pty_parent_r: Handle = ptr::null_mut();
    let mut pty_parent_w: Handle = ptr::null_mut();
    let mut creation_flags: u32 = 0;
    let mut inherit_handles: i32 = 0;

    if use_pty {
        let pcp_raw = unsafe { (*s).p_create_pcon };
        let ial_raw = unsafe { (*s).p_init_attr_list };
        let ual_raw = unsafe { (*s).p_update_attr };
        let pipe_raw = unsafe { (*s).p_create_pipe };
        if pcp_raw.is_null() || ial_raw.is_null() || ual_raw.is_null() || pipe_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let mut in_r: Handle = ptr::null_mut();
        let mut in_w: Handle = ptr::null_mut();
        let mut out_r: Handle = ptr::null_mut();
        let mut out_w: Handle = ptr::null_mut();
        let pty_ov = if let (Some((ir, iw)), Some((or, ow))) = (
            unsafe { create_overlapped_pipe(s, ptr::null_mut(), ptr::null_mut(), false, true) },
            unsafe { create_overlapped_pipe(s, ptr::null_mut(), ptr::null_mut(), true, false) },
        ) {
            in_r = ir; in_w = iw; out_r = or; out_w = ow;
            true
        } else {
            let pipe_fn: CreatePipeFn = unsafe { core::mem::transmute(pipe_raw) };
            if pipe_fn(&raw mut in_r, &raw mut in_w, ptr::null_mut(), 0) == 0
                || pipe_fn(&raw mut out_r, &raw mut out_w, ptr::null_mut(), 0) == 0
            {
                if !ch_raw.is_null() {
                    let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                    if !in_r.is_null() { let _ = ch(in_r); }
                    if !in_w.is_null() { let _ = ch(in_w); }
                    if !out_r.is_null() { let _ = ch(out_r); }
                    if !out_w.is_null() { let _ = ch(out_w); }
                }
                unsafe { complete_inline(ov, last_err(s), 0, 0); }
                return;
            }
            false
        };
        if pty_ov {
            let _ = unsafe { bind_handle_iocp(s, out_r) };
            let _ = unsafe { bind_handle_iocp(s, in_w) };
        }
        let coord: u32 = ((pty_rows as u32) << 16) | (pty_cols as u32);
        let pcp_fn: CreatePseudoConsoleFn = unsafe { core::mem::transmute(pcp_raw) };
        if pcp_fn(coord, in_r, out_w, 0, &raw mut hpcon) != 0 || hpcon.is_null() {
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(in_r); let _ = ch(in_w); let _ = ch(out_r); let _ = ch(out_w);
            }
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            return;
        }
        // ConPTY duplicates in_r and out_w; close our copies after CreateProcessA.
        child_close[child_close_n] = in_r; child_close_n += 1;
        child_close[child_close_n] = out_w; child_close_n += 1;
        pty_parent_r = out_r;
        pty_parent_w = in_w;

        let ial_fn: InitProcThreadAttrListFn = unsafe { core::mem::transmute(ial_raw) };
        let ual_fn: UpdateProcThreadAttrFn = unsafe { core::mem::transmute(ual_raw) };
        let mut attr_sz: usize = 0;
        let _ = ial_fn(ptr::null_mut(), 1, 0, &raw mut attr_sz);
        if attr_sz == 0 || attr_sz > 128
            || ial_fn(attr_buf.as_mut_ptr(), 1, 0, &raw mut attr_sz) == 0
            || ual_fn(attr_buf.as_mut_ptr(), 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hpcon, core::mem::size_of::<Handle>(), ptr::null_mut(), ptr::null_mut()) == 0
        {
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(in_r); let _ = ch(in_w); let _ = ch(out_r); let _ = ch(out_w);
            }
            let cpc_raw = unsafe { (*s).p_close_pcon };
            if !cpc_raw.is_null() {
                let cpc: ClosePseudoConsoleFn = unsafe { core::mem::transmute(cpc_raw) };
                cpc(hpcon);
            }
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
            return;
        }
        attr_list_inited = true;
        unsafe {
            *(si_ex.as_mut_ptr() as *mut u32) = 112; // sizeof(STARTUPINFOEXA)
            *(si_ex.as_mut_ptr().add(60) as *mut u32) = STARTF_USESTDHANDLES;
            *(si_ex.as_mut_ptr().add(104) as *mut *mut u8) = attr_buf.as_mut_ptr();
        }
        creation_flags |= EXTENDED_STARTUPINFO_PRESENT;
    } else {
        unsafe { *(si_ex.as_mut_ptr() as *mut u32) = 104; } // sizeof(STARTUPINFOA)
        if use_handles {
            let mut sa = SecurityAttributes {
                n_length: core::mem::size_of::<SecurityAttributes>() as u32,
                _pad: 0,
                lp_security_descriptor: ptr::null_mut(),
                b_inherit_handle: 1,
                _pad2: 0,
            };
            let mut std_h: [Handle; 3] = [
                unsafe { (*s).stdin_h },
                unsafe { (*s).stdout_h },
                unsafe { (*s).stderr_h },
            ];
            let pipe_raw = unsafe { (*s).p_create_pipe };
            let shi_raw = unsafe { (*s).p_set_handle_info };
            let cf_raw = unsafe { (*s).p_create_file_a };
            let mut si_i = 0usize;
            while si_i < 3 {
                let k = stdio_kind[si_i];
                if k == STDIO_PIPE && !pipe_raw.is_null() {
                    let pipe_fn: CreatePipeFn = unsafe { core::mem::transmute(pipe_raw) };
                    let mut r_h: Handle = ptr::null_mut();
                    let mut w_h: Handle = ptr::null_mut();
                    if pipe_fn(&raw mut r_h, &raw mut w_h, (&raw mut sa) as *mut u8, 0) != 0 {
                        let (parent_end, child_end) = if si_i == 0 { (w_h, r_h) } else { (r_h, w_h) };
                        if !shi_raw.is_null() {
                            let shi: SetHandleInformationFn = unsafe { core::mem::transmute(shi_raw) };
                            let _ = shi(parent_end, HANDLE_FLAG_INHERIT, 0);
                        }
                        std_h[si_i] = child_end;
                        if child_close_n < 4 {
                            child_close[child_close_n] = child_end;
                            child_close_n += 1;
                        }
                        if si_i == 0 { parent_in_h = parent_end; }
                        else if si_i == 1 { parent_out_h = parent_end; }
                        else { parent_err_h = parent_end; }
                    }
                } else if k == STDIO_NULL && !cf_raw.is_null() {
                    let cf_fn: CreateFileAFn = unsafe { core::mem::transmute(cf_raw) };
                    let acc = if si_i == 0 { GENERIC_READ } else { GENERIC_WRITE };
                    let nh = cf_fn(b"NUL\0".as_ptr(), acc, FILE_SHARE_ALL, (&raw mut sa) as *mut u8, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, ptr::null_mut());
                    if (nh as usize) != INVALID_HANDLE_VALUE {
                        std_h[si_i] = nh;
                        if child_close_n < 4 {
                            child_close[child_close_n] = nh;
                            child_close_n += 1;
                        }
                    }
                } else if k == STDIO_FD {
                    if let Some(fh) = unsafe { resolve_win_handle(s, stdio_fd[si_i]) } {
                        if !shi_raw.is_null() {
                            let shi: SetHandleInformationFn = unsafe { core::mem::transmute(shi_raw) };
                            let _ = shi(fh, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
                        }
                        std_h[si_i] = fh;
                    }
                }
                si_i = si_i.wrapping_add(1);
            }
            unsafe {
                *(si_ex.as_mut_ptr().add(60) as *mut u32) = STARTF_USESTDHANDLES;
                *(si_ex.as_mut_ptr().add(80) as *mut Handle) = std_h[0];
                *(si_ex.as_mut_ptr().add(88) as *mut Handle) = std_h[1];
                *(si_ex.as_mut_ptr().add(96) as *mut Handle) = std_h[2];
            }
            inherit_handles = 1;
        }
    }

    let mut pi = [0u8; 24]; // PROCESS_INFORMATION on 64-bit Windows is 24 bytes
    let cp_fn: CreateProcessAFn = unsafe { core::mem::transmute(cp_raw) };
    let ok = cp_fn(
        ptr::null(),
        cmdline.as_mut_ptr(),
        ptr::null_mut(),
        ptr::null_mut(),
        inherit_handles,
        creation_flags,
        if has_env { env_block.as_mut_ptr() } else { ptr::null_mut() },
        if has_cwd { cwd_buf.as_ptr() } else { ptr::null() },
        si_ex.as_mut_ptr(),
        pi.as_mut_ptr(),
    ) != 0;

    if attr_list_inited {
        let dal_raw = unsafe { (*s).p_delete_attr_list };
        if !dal_raw.is_null() {
            let dal: DeleteProcThreadAttrListFn = unsafe { core::mem::transmute(dal_raw) };
            dal(attr_buf.as_mut_ptr());
        }
    }
    if !ch_raw.is_null() {
        let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
        let mut ci = 0usize;
        while ci < child_close_n {
            if !child_close[ci].is_null() {
                let _ = ch(child_close[ci]);
            }
            ci += 1;
        }
    }

    if !ok {
        let err = unsafe { last_err(s) };
        if !ch_raw.is_null() {
            let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
            if !parent_in_h.is_null() { let _ = ch(parent_in_h); }
            if !parent_out_h.is_null() { let _ = ch(parent_out_h); }
            if !parent_err_h.is_null() { let _ = ch(parent_err_h); }
            if !pty_parent_r.is_null() { let _ = ch(pty_parent_r); }
            if !pty_parent_w.is_null() { let _ = ch(pty_parent_w); }
        }
        if !hpcon.is_null() {
            let cpc_raw = unsafe { (*s).p_close_pcon };
            if !cpc_raw.is_null() {
                let cpc: ClosePseudoConsoleFn = unsafe { core::mem::transmute(cpc_raw) };
                cpc(hpcon);
            }
        }
        unsafe { complete_inline(ov, err, 0, 0); }
        return;
    }

    let h_proc = unsafe { *(pi.as_ptr() as *const Handle) };
    let h_thread = unsafe { *(pi.as_ptr().add(8) as *const Handle) };
    if !h_thread.is_null() && !ch_raw.is_null() {
        let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
        let _ = ch(h_thread);
    }
    let proc_tok = match unsafe { alloc_handle(s, h_proc, HANDLE_PROC) } {
        Some(t) => t,
        None => {
            if !ch_raw.is_null() {
                let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                let _ = ch(h_proc);
            }
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };

    let mut in_tok: u64 = 0;
    let mut out_tok: u64 = 0;
    let mut err_tok: u64 = 0;
    let mut pty_tok: u64 = 0;
    if use_pty {
        if let Some(t) = unsafe { alloc_handle(s, pty_parent_r, HANDLE_PTY) } {
            if let Some(hidx) = unsafe { find_handle_idx(s, t) } {
                unsafe {
                    (*s).handles[hidx].find_h = pty_parent_w;
                    (*s).handles[hidx].aux = hpcon;
                    if !(*s).p_create_named_pipe_a.is_null() {
                        (*s).handles[hidx].is_overlapped = 1;
                    }
                }
            }
            if let Some(pidx) = unsafe { find_handle_idx(s, proc_tok) } {
                unsafe { (*s).handles[pidx].pty_tok = t; }
            }
            pty_tok = t;
            in_tok = 0;
            out_tok = t;
        }
    } else {
        if !parent_in_h.is_null() {
            in_tok = unsafe { alloc_handle(s, parent_in_h, HANDLE_PIPE) }.unwrap_or(0);
        }
        if !parent_out_h.is_null() {
            out_tok = unsafe { alloc_handle(s, parent_out_h, HANDLE_PIPE) }.unwrap_or(0);
        }
        if !parent_err_h.is_null() {
            err_tok = unsafe { alloc_handle(s, parent_err_h, HANDLE_PIPE) }.unwrap_or(0);
        }
    }

    let pso = ov as *mut ProcessSpawnOverlapped;
    unsafe {
        (*pso).child_handle = proc_tok;
        (*pso).pty_handle = pty_tok;
        (*pso).in_handle = in_tok;
        (*pso).out_handle = out_tok;
        (*pso).err_handle = err_tok;
        complete_inline(ov, 0, 0, proc_tok);
    }
}

unsafe fn close_proc_pty_hpcon(s: *mut PalState, proc_tok: u64) {
    if let Some(pidx) = unsafe { find_handle_idx(s, proc_tok) } {
        let pty_tok = unsafe { (*s).handles[pidx].pty_tok };
        if pty_tok != 0 {
            unsafe { (*s).handles[pidx].pty_tok = 0; }
            if let Some(tidx) = unsafe { find_handle_idx(s, pty_tok) } {
                let hpcon = unsafe { (*s).handles[tidx].aux };
                if !hpcon.is_null() {
                    unsafe { (*s).handles[tidx].aux = ptr::null_mut(); }
                    let cp_raw = unsafe { (*s).p_close_pcon };
                    if !cp_raw.is_null() {
                        let cp: ClosePseudoConsoleFn = unsafe { core::mem::transmute(cp_raw) };
                        cp(hpcon);
                    }
                }
            }
        }
    }
}

extern "C" fn abi_process_wait(ov: *mut Overlapped, proc_handle: u64) {
    let s = unsafe { state_ptr() };
    let wf_raw = unsafe { (*s).p_wait_single };
    let ge_raw = unsafe { (*s).p_get_exit_code };
    if wf_raw.is_null() || ge_raw.is_null() {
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
    if unsafe { (*s).handles[idx].kind } != HANDLE_PROC {
        unsafe { complete_inline(ov, ERROR_BADF, 0, 0); }
        return;
    }
    let h_proc = unsafe { (*s).handles[idx].raw };
    let wf_fn: WaitForSingleObjectFn = unsafe { core::mem::transmute(wf_raw) };
    let ge_fn: GetExitCodeProcessFn = unsafe { core::mem::transmute(ge_raw) };
    let wr = wf_fn(h_proc, 0);
    if wr == WAIT_OBJECT_0 {
        unsafe { close_proc_pty_hpcon(s, proc_handle); }
        let mut code: u32 = 0;
        if ge_fn(h_proc, &raw mut code) == 0 || code == STILL_ACTIVE {
            unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        } else {
            unsafe { complete_inline(ov, 0, 0, code as u64); }
        }
        return;
    }
    if wr != 0x0000_0102 {
        // Not WAIT_TIMEOUT
        unsafe { complete_inline(ov, ERROR_IO, 0, 0); }
        return;
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_WAIT_PROC;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].handle = h_proc;
            (*s).ops[op_idx].deadline_ms = proc_handle;
        }
        let rw_raw = unsafe { (*s).p_register_wait };
        if !rw_raw.is_null() && !unsafe { (*s).iocp }.is_null() && !unsafe { (*s).p_post_queued_cs }.is_null() {
            let rw: RegisterWaitFn = unsafe { core::mem::transmute(rw_raw) };
            let mut reg_h: Handle = ptr::null_mut();
            if rw(&raw mut reg_h, h_proc, handle_wait_iocp_cb, (op_idx + 1) as *mut u8, 0xffff_ffff, 0x0000_0008) != 0 {
                unsafe { (*s).ops[op_idx].wait_reg = reg_h; }
            }
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_process_signal(proc_handle: u64, signum: u32) {
    if signum == 0 {
        return;
    }
    let s = unsafe { state_ptr() };
    let tp_raw = unsafe { (*s).p_terminate_proc };
    if tp_raw.is_null() {
        return;
    }
    if let Some(idx) = unsafe { find_handle_idx(s, proc_handle) } {
        if unsafe { (*s).handles[idx].kind } == HANDLE_PROC {
            let tp_fn: TerminateProcessFn = unsafe { core::mem::transmute(tp_raw) };
            let _ = tp_fn(unsafe { (*s).handles[idx].raw }, 1);
        }
    }
}

extern "C" fn abi_process_pipe(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut r_h: Handle = ptr::null_mut();
    let mut w_h: Handle = ptr::null_mut();
    let mut is_ov: u8 = 0;
    if let Some((rh, wh)) = unsafe { create_overlapped_pipe(s, ptr::null_mut(), ptr::null_mut(), true, true) } {
        r_h = rh;
        w_h = wh;
        if unsafe { bind_handle_iocp(s, r_h) && bind_handle_iocp(s, w_h) } {
            is_ov = 1;
        }
    } else {
        let cp_raw = unsafe { (*s).p_create_pipe };
        if cp_raw.is_null() {
            unsafe { complete_inline(ov, ERROR_UNSUPPORTED, 0, 0); }
            return;
        }
        let cp: CreatePipeFn = unsafe { core::mem::transmute(cp_raw) };
        if cp(&raw mut r_h, &raw mut w_h, ptr::null_mut(), 0) == 0 {
            unsafe { complete_inline(ov, last_err(s), 0, 0); }
            return;
        }
    }
    let r_tok = match unsafe { alloc_handle(s, r_h, HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    let w_tok = match unsafe { alloc_handle(s, w_h, HANDLE_PIPE) } {
        Some(t) => t,
        None => {
            abi_handle_close(r_tok);
            unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
            return;
        }
    };
    if is_ov != 0 {
        if let Some(ri) = unsafe { find_handle_idx(s, r_tok) } { unsafe { (*s).handles[ri].is_overlapped = 1; } }
        if let Some(wi) = unsafe { find_handle_idx(s, w_tok) } { unsafe { (*s).handles[wi].is_overlapped = 1; } }
    }
    unsafe { complete_inline(ov, 0, 0, (w_tok << 32) | (r_tok & 0xffff_ffff)); }
}

extern "C" fn console_ctrl_handler(ctrl_type: u32) -> i32 {
    let bit: u32 = if ctrl_type == 0 || ctrl_type == 1 {
        1u32 << 2 // SIGINT (CTRL_C / CTRL_BREAK)
    } else if ctrl_type == 2 || ctrl_type == 6 {
        1u32 << 15 // SIGTERM (CTRL_CLOSE / CTRL_SHUTDOWN)
    } else {
        0
    };
    if bit != 0 {
        let s = unsafe { state_ptr() };
        unsafe {
            let cur = ptr::read_volatile(&raw const (*s).pending_signals);
            ptr::write_volatile(&raw mut (*s).pending_signals, cur | bit);
            __srk_dmb();
            let pq_raw = (*s).p_post_queued_cs;
            let iocp = (*s).iocp;
            if !pq_raw.is_null() && !iocp.is_null() {
                let pq: PostQueuedCsFn = core::mem::transmute(pq_raw);
                let _ = pq(iocp, 0, 0, ptr::null_mut());
            }
        }
        return 1;
    }
    0
}

extern "C" fn abi_signal_wait(ov: *mut Overlapped, signum: u32) {
    if signum == 0 || signum >= 32 {
        unsafe { complete_inline(ov, ERROR_INVALID, 0, 0); }
        return;
    }
    let s = unsafe { state_ptr() };
    let bit = 1u32 << signum;
    // Cancel/replace any existing waiter for the same signal number.
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].kind == OP_SIGNAL_WAIT && (*s).ops[i].deadline_ms == signum as u64 } {
            let prev_ov = unsafe { (*s).ops[i].guest_ov };
            unsafe {
                free_op(s, i);
                complete_inline(prev_ov, ERROR_CANCELED, 0, 0);
            }
        }
        i = i.wrapping_add(1);
    }
    let cur = unsafe { ptr::read_volatile(&raw const (*s).pending_signals) };
    if (cur & bit) != 0 {
        unsafe {
            ptr::write_volatile(&raw mut (*s).pending_signals, cur & !bit);
            complete_inline(ov, 0, 0, 0);
        }
        return;
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        unsafe {
            (*s).ops[op_idx].kind = OP_SIGNAL_WAIT;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].deadline_ms = signum as u64;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_tty_set_mode(handle: u64, raw_mode: u32) {
    if handle != 0 {
        return;
    }
    let s = unsafe { state_ptr() };
    let gcm_raw = unsafe { (*s).p_get_console_mode };
    let scm_raw = unsafe { (*s).p_set_console_mode };
    if gcm_raw.is_null() || scm_raw.is_null() {
        return;
    }
    let h = match unsafe { resolve_win_handle(s, handle) } {
        Some(h) => h,
        None => return,
    };
    let gcm: GetConsoleModeFn = unsafe { core::mem::transmute(gcm_raw) };
    let scm: SetConsoleModeFn = unsafe { core::mem::transmute(scm_raw) };
    let mut mode: u32 = 0;
    if gcm(h, &raw mut mode) == 0 {
        return;
    }
    unsafe {
        if (*s).has_saved_console_mode == 0 {
            (*s).saved_console_mode = mode;
            (*s).has_saved_console_mode = 1;
        }
        if raw_mode != 0 {
            let new_mode = (mode & !0x0007u32) | 0x0200u32;
            let _ = scm(h, new_mode);
        } else {
            let _ = scm(h, (*s).saved_console_mode);
        }
    }
}

extern "C" fn abi_tty_get_size(handle: u64) -> u32 {
    let s = unsafe { state_ptr() };
    let sbi_raw = unsafe { (*s).p_get_console_sbi };
    if sbi_raw.is_null() {
        return (80 << 16) | 24;
    }
    let h = match unsafe { resolve_win_handle(s, if handle == 0 { 1 } else { handle }) } {
        Some(h) => h,
        None => return (80 << 16) | 24,
    };
    let sbi_fn: GetConsoleScreenBufInfoFn = unsafe { core::mem::transmute(sbi_raw) };
    let mut info = [0u8; 24];
    if sbi_fn(h, info.as_mut_ptr()) == 0 {
        return (80 << 16) | 24;
    }
    let left = i16::from_le_bytes([info[10], info[11]]) as i32;
    let top = i16::from_le_bytes([info[12], info[13]]) as i32;
    let right = i16::from_le_bytes([info[14], info[15]]) as i32;
    let bottom = i16::from_le_bytes([info[16], info[17]]) as i32;
    let cols = if right >= left { (right - left + 1) as u32 } else { 80 };
    let rows = if bottom >= top { (bottom - top + 1) as u32 } else { 24 };
    (cols << 16) | (rows & 0xffff)
}

extern "C" fn abi_tty_set_size(handle: u64, cols: u32, rows: u32) -> u32 {
    if cols == 0 || rows == 0 || cols > 32767 || rows > 32767 {
        return ERROR_INVALID;
    }
    let s = unsafe { state_ptr() };
    if let Some(idx) = unsafe { find_handle_idx(s, handle) } {
        if unsafe { (*s).handles[idx].kind } == HANDLE_PTY {
            let rp_raw = unsafe { (*s).p_resize_pcon };
            let hpcon = unsafe { (*s).handles[idx].aux };
            if !rp_raw.is_null() && !hpcon.is_null() {
                let rp: ResizePseudoConsoleFn = unsafe { core::mem::transmute(rp_raw) };
                let coord = ((rows & 0xffff) << 16) | (cols & 0xffff);
                return if rp(hpcon, coord) == 0 { 0 } else { ERROR_IO };
            }
        }
    }
    ERROR_NOTTY
}

unsafe fn capture_system_context_hash(s: *mut PalState) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let tz_raw = unsafe { (*s).p_get_tz_info };
    if !tz_raw.is_null() {
        let tz_fn: GetTimeZoneInfoFn = unsafe { core::mem::transmute(tz_raw) };
        let mut tzi = [0u8; 172];
        let res = tz_fn(tzi.as_mut_ptr());
        let rb = res.to_le_bytes();
        let mut i = 0usize;
        while i < 4 {
            h ^= rb[i] as u64;
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
            i = i.wrapping_add(1);
        }
        i = 0;
        while i < 172 {
            h ^= tzi[i] as u64;
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
            i = i.wrapping_add(1);
        }
    }
    h
}

extern "C" fn abi_system_info_wait(ov: *mut Overlapped) {
    let s = unsafe { state_ptr() };
    let mut has_waiter = false;
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].kind == OP_SYSTEM_INFO_WAIT } {
            has_waiter = true;
            break;
        }
        i = i.wrapping_add(1);
    }
    if !has_waiter || unsafe { (*s).has_system_info_hash } == 0 {
        unsafe {
            (*s).system_info_hash = capture_system_context_hash(s);
            (*s).has_system_info_hash = 1;
        }
    }
    if let Some(op_idx) = unsafe { alloc_op(s) } {
        let dl = unsafe { tick_ms(s) }.wrapping_add(250);
        unsafe {
            (*s).ops[op_idx].kind = OP_SYSTEM_INFO_WAIT;
            (*s).ops[op_idx].guest_ov = ov;
            (*s).ops[op_idx].deadline_ms = dl;
        }
    } else {
        unsafe { complete_inline(ov, ERROR_NOMEM, 0, 0); }
    }
}

extern "C" fn abi_fd_isatty(fd: u32) -> u32 {
    let s = unsafe { state_ptr() };
    let gcm_raw = unsafe { (*s).p_get_console_mode };
    if gcm_raw.is_null() {
        return 0;
    }
    let h = match unsafe { resolve_win_handle(s, fd as u64) } {
        Some(h) => h,
        None => return 0,
    };
    let gcm: GetConsoleModeFn = unsafe { core::mem::transmute(gcm_raw) };
    let mut mode: u32 = 0;
    if gcm(h, &raw mut mode) != 0 { 1 } else { 0 }
}

unsafe fn poll_pending_ops(s: *mut PalState) {
    let now = unsafe { tick_ms(s) };
    let mut has_min = false;
    let mut min_wait: u64 = 0;
    let mut fired = false;
    let mut i = 0usize;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used } != 0 {
            let kind = unsafe { (*s).ops[i].kind };
            if kind == OP_TIMER {
                let dl = unsafe { (*s).ops[i].deadline_ms };
                if now >= dl {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    unsafe {
                        free_op(s, i);
                        complete_inline(gov, 0, 0, 0);
                    }
                    fired = true;
                } else {
                    let rem = dl - now;
                    if !has_min || rem < min_wait {
                        has_min = true;
                        min_wait = rem;
                    }
                }
            } else if kind == OP_WATCH {
                if !unsafe { (*s).ops[i].wait_reg }.is_null() {
                    if !has_min {
                        has_min = true;
                        min_wait = 0xffff_ffff;
                    }
                } else {
                    let wf_raw = unsafe { (*s).p_wait_single };
                    let cc_raw = unsafe { (*s).p_find_close_change };
                    if !wf_raw.is_null() {
                        let wf_fn: WaitForSingleObjectFn = unsafe { core::mem::transmute(wf_raw) };
                        let wh = unsafe { (*s).ops[i].handle };
                        if wf_fn(wh, 0) == WAIT_OBJECT_0 {
                            let gov = unsafe { (*s).ops[i].guest_ov };
                            let buf = unsafe { (*s).ops[i].buf };
                            let len = unsafe { (*s).ops[i].len };
                            if !cc_raw.is_null() {
                                let cc_fn: FindCloseChangeNotifFn = unsafe { core::mem::transmute(cc_raw) };
                                let _ = cc_fn(wh);
                            }
                            unsafe { free_op(s, i); }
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
                            fired = true;
                        } else if !has_min || min_wait > 10 {
                            has_min = true;
                            min_wait = 10;
                        }
                    }
                }
            } else if kind == OP_WAIT_PROC {
                if !unsafe { (*s).ops[i].wait_reg }.is_null() {
                    if !has_min {
                        has_min = true;
                        min_wait = 0xffff_ffff;
                    }
                } else {
                    let wf_raw = unsafe { (*s).p_wait_single };
                    let ge_raw = unsafe { (*s).p_get_exit_code };
                    if !wf_raw.is_null() && !ge_raw.is_null() {
                        let wf_fn: WaitForSingleObjectFn = unsafe { core::mem::transmute(wf_raw) };
                        let ge_fn: GetExitCodeProcessFn = unsafe { core::mem::transmute(ge_raw) };
                        let hp = unsafe { (*s).ops[i].handle };
                        let wr = wf_fn(hp, 0);
                        if wr == WAIT_OBJECT_0 {
                            let gov = unsafe { (*s).ops[i].guest_ov };
                            let proc_tok = unsafe { (*s).ops[i].deadline_ms };
                            unsafe { close_proc_pty_hpcon(s, proc_tok); }
                            let mut code: u32 = 0;
                            let ok = ge_fn(hp, &raw mut code) != 0 && code != STILL_ACTIVE;
                            unsafe {
                                free_op(s, i);
                                if ok {
                                    complete_inline(gov, 0, 0, code as u64);
                                } else {
                                    complete_inline(gov, ERROR_IO, 0, 0);
                                }
                            }
                            fired = true;
                        } else if wr != 0x0000_0102 {
                            let gov = unsafe { (*s).ops[i].guest_ov };
                            unsafe {
                                free_op(s, i);
                                complete_inline(gov, ERROR_IO, 0, 0);
                            }
                            fired = true;
                        } else if !has_min || min_wait > 5 {
                            has_min = true;
                            min_wait = 5;
                        }
                    }
                }
            } else if kind == OP_ACCEPT {
                let ac_raw = unsafe { (*s).p_accept };
                let cs_raw = unsafe { (*s).p_closesocket };
                if !ac_raw.is_null() && !cs_raw.is_null() {
                    let ac_fn: AcceptFn = unsafe { core::mem::transmute(ac_raw) };
                    let lsock = unsafe { (*s).ops[i].handle } as usize;
                    let csock = ac_fn(lsock, ptr::null_mut(), ptr::null_mut());
                    if csock != INVALID_HANDLE_VALUE {
                        unsafe { set_sock_nonblock(s, csock); }
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe { free_op(s, i); }
                        match unsafe { alloc_handle(s, csock as Handle, HANDLE_SOCKET) } {
                            Some(tok) => {
                                if let Some(hidx) = unsafe { find_handle_idx(s, tok) } {
                                    if unsafe { bind_handle_iocp(s, csock as Handle) } {
                                        unsafe { (*s).handles[hidx].is_overlapped = 1; }
                                    }
                                }
                                unsafe { complete_inline(gov, 0, 0, tok); }
                            }
                            None => {
                                let cs_fn: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
                                let _ = cs_fn(csock);
                                unsafe { complete_inline(gov, ERROR_NOMEM, 0, 0); }
                            }
                        }
                        fired = true;
                    } else if unsafe { wsa_last_err(s) } != WSAEWOULDBLOCK {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, ERROR_IO, 0, 0);
                        }
                        fired = true;
                    } else if !has_min || min_wait > 5 {
                        has_min = true;
                        min_wait = 5;
                    }
                }
            } else if kind == OP_NET_CONNECT {
                let sn_raw = unsafe { (*s).p_send };
                let cs_raw = unsafe { (*s).p_closesocket };
                if !sn_raw.is_null() && !cs_raw.is_null() {
                    let sn_fn: SendFn = unsafe { core::mem::transmute(sn_raw) };
                    let sock = unsafe { (*s).ops[i].handle } as usize;
                    let port = unsafe { (*s).ops[i].deadline_ms };
                    let dummy: u8 = 0;
                    let rc = sn_fn(sock, &raw const dummy, 0, 0);
                    let we = if rc < 0 { unsafe { wsa_last_err(s) } } else { 0 };
                    if rc >= 0 || we == WSAEISCONN {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe { free_op(s, i); }
                        match unsafe { alloc_handle(s, sock as Handle, HANDLE_SOCKET) } {
                            Some(tok) => {
                                if let Some(hidx) = unsafe { find_handle_idx(s, tok) } {
                                    if unsafe { bind_handle_iocp(s, sock as Handle) } {
                                        unsafe { (*s).handles[hidx].is_overlapped = 1; }
                                    }
                                }
                                unsafe { complete_inline(gov, 0, port, tok); }
                            }
                            None => {
                                let cs_fn: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
                                let _ = cs_fn(sock);
                                unsafe { complete_inline(gov, ERROR_NOMEM, 0, 0); }
                            }
                        }
                        fired = true;
                    } else if we != WSAEWOULDBLOCK && we != WSAEINPROGRESS {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        let cs_fn: CloseSocketFn = unsafe { core::mem::transmute(cs_raw) };
                        let _ = cs_fn(sock);
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, ERROR_IO, 0, 0);
                        }
                        fired = true;
                    } else if !has_min || min_wait > 5 {
                        has_min = true;
                        min_wait = 5;
                    }
                }
            } else if kind == OP_SOCK_READ {
                let rv_raw = unsafe { (*s).p_recv };
                if !rv_raw.is_null() {
                    let rv_fn: RecvFn = unsafe { core::mem::transmute(rv_raw) };
                    let sock = unsafe { (*s).ops[i].handle } as usize;
                    let buf = unsafe { (*s).ops[i].buf };
                    let len = unsafe { (*s).ops[i].len };
                    let n = rv_fn(sock, buf, len as i32, 0);
                    if n >= 0 {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, 0, 0, n as u64);
                        }
                        fired = true;
                    } else if unsafe { wsa_last_err(s) } != WSAEWOULDBLOCK {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, ERROR_IO, 0, 0);
                        }
                        fired = true;
                    } else if !has_min || min_wait > 5 {
                        has_min = true;
                        min_wait = 5;
                    }
                }
            } else if kind == OP_SOCK_WRITE {
                let sn_raw = unsafe { (*s).p_send };
                if !sn_raw.is_null() {
                    let sn_fn: SendFn = unsafe { core::mem::transmute(sn_raw) };
                    let sock = unsafe { (*s).ops[i].handle } as usize;
                    let buf = unsafe { (*s).ops[i].buf };
                    let len = unsafe { (*s).ops[i].len };
                    let n = sn_fn(sock, buf, len as i32, 0);
                    if n >= 0 {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, 0, 0, n as u64);
                        }
                        fired = true;
                    } else if unsafe { wsa_last_err(s) } != WSAEWOULDBLOCK {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe {
                            free_op(s, i);
                            complete_inline(gov, ERROR_IO, 0, 0);
                        }
                        fired = true;
                    } else if !has_min || min_wait > 5 {
                        has_min = true;
                        min_wait = 5;
                    }
                }
            } else if kind == OP_PIPE_READ {
                let pnp_raw = unsafe { (*s).p_peek_named_pipe };
                let rf_raw = unsafe { (*s).p_read_file };
                if !pnp_raw.is_null() && !rf_raw.is_null() {
                    let pnp: PeekNamedPipeFn = unsafe { core::mem::transmute(pnp_raw) };
                    let h = unsafe { (*s).ops[i].handle };
                    let mut avail: u32 = 0;
                    if pnp(h, ptr::null_mut(), 0, ptr::null_mut(), &raw mut avail, ptr::null_mut()) == 0 {
                        let gle_raw = unsafe { (*s).p_get_last_error };
                        let raw_err = if !gle_raw.is_null() {
                            let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                            gle()
                        } else {
                            0
                        };
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        unsafe { free_op(s, i); }
                        if raw_err == 109 || raw_err == 233 {
                            unsafe { complete_inline(gov, 0, 0, 0); }
                        } else {
                            unsafe { complete_inline(gov, map_win32_error(raw_err), 0, 0); }
                        }
                        fired = true;
                    } else if avail > 0 {
                        let gov = unsafe { (*s).ops[i].guest_ov };
                        let buf = unsafe { (*s).ops[i].buf };
                        let len = unsafe { (*s).ops[i].len };
                        let to_read = if (avail as usize) < len { avail } else { len as u32 };
                        let rf: ReadFileFn = unsafe { core::mem::transmute(rf_raw) };
                        let mut read_n: u32 = 0;
                        unsafe { free_op(s, i); }
                        if rf(h, buf, to_read, &raw mut read_n, ptr::null_mut()) != 0 {
                            unsafe { complete_inline(gov, 0, 0, read_n as u64); }
                        } else {
                            unsafe { complete_inline(gov, last_err(s), 0, 0); }
                        }
                        fired = true;
                    } else if !has_min || min_wait > 5 {
                        has_min = true;
                        min_wait = 5;
                    }
                }
            } else if kind == OP_SIGNAL_WAIT {
                let signum = unsafe { (*s).ops[i].deadline_ms } as u32;
                let bit = if signum > 0 && signum < 32 { 1u32 << signum } else { 0 };
                let cur = unsafe { ptr::read_volatile(&raw const (*s).pending_signals) };
                if bit != 0 && (cur & bit) != 0 {
                    let gov = unsafe { (*s).ops[i].guest_ov };
                    unsafe {
                        ptr::write_volatile(&raw mut (*s).pending_signals, cur & !bit);
                        free_op(s, i);
                        complete_inline(gov, 0, 0, 0);
                    }
                    fired = true;
                } else if !has_min {
                    // console_ctrl_handler wakes IOCP immediately via PostQueuedCompletionStatus.
                    has_min = true;
                    min_wait = 0xffff_ffff;
                }
            } else if kind == OP_SYSTEM_INFO_WAIT {
                let dl = unsafe { (*s).ops[i].deadline_ms };
                if now >= dl {
                    let cur_h = unsafe { capture_system_context_hash(s) };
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
                    } else {
                        let next_dl = now.wrapping_add(250);
                        unsafe { (*s).ops[i].deadline_ms = next_dl; }
                        if !has_min || min_wait > 250 {
                            has_min = true;
                            min_wait = 250;
                        }
                    }
                } else {
                    let rem = dl - now;
                    if !has_min || rem < min_wait {
                        has_min = true;
                        min_wait = rem;
                    }
                }
            } else if kind == OP_STDIN_READ || kind == OP_ASYNC_WORKER || kind == OP_IOCP_READ || kind == OP_IOCP_WRITE || kind == OP_IOCP_WATCH {
                // Woken immediately via kernel IOCP.
                if !has_min {
                    has_min = true;
                    min_wait = 0xffff_ffff;
                }
            }
        }
        i = i.wrapping_add(1);
    }
    let gqe_raw = unsafe { (*s).p_get_queued_ex };
    let gq_raw = unsafe { (*s).p_get_queued_cs };
    let iocp = unsafe { (*s).iocp };
    if (!gqe_raw.is_null() || !gq_raw.is_null()) && !iocp.is_null() {
        let mut timeout: u32 = if fired || !has_min {
            0
        } else if min_wait > 0xffff_ffff {
            0xffff_ffff
        } else {
            min_wait as u32
        };
        let ops_base = unsafe { (*s).ops.as_ptr() as usize };
        let op_stride = core::mem::size_of::<PendingOp>();
        let ops_end = ops_base.wrapping_add(MAX_OPS.wrapping_mul(op_stride));
        loop {
            let mut entries = [OverlappedEntry {
                completion_key: 0, overlapped: ptr::null_mut(), internal: 0, bytes_transferred: 0, _pad: 0,
            }; 32];
            let mut removed: u32 = 0;
            let got = if !gqe_raw.is_null() {
                let gqe: GetQueuedCompletionStatusExFn = unsafe { core::mem::transmute(gqe_raw) };
                gqe(iocp, entries.as_mut_ptr(), 32, &raw mut removed, timeout, 0) != 0 && removed > 0
            } else {
                let gq: GetQueuedCompletionStatusFn = unsafe { core::mem::transmute(gq_raw) };
                let mut bytes: u32 = 0;
                let mut key: usize = 0;
                let mut ov_out: *mut u8 = ptr::null_mut();
                if gq(iocp, &raw mut bytes, &raw mut key, &raw mut ov_out, timeout) != 0 {
                    entries[0].completion_key = key;
                    entries[0].overlapped = ov_out as *mut WinOverlapped;
                    entries[0].bytes_transferred = bytes;
                    removed = 1;
                    true
                } else {
                    false
                }
            };
            if !got {
                break;
            }
            let mut ei = 0usize;
            while ei < removed as usize {
                let key = entries[ei].completion_key;
                let ov_addr = entries[ei].overlapped as usize;
                let mut op_idx_opt: Option<usize> = None;
                if key >= 1 && key <= MAX_OPS {
                    op_idx_opt = Some(key - 1);
                } else if ov_addr >= ops_base && ov_addr < ops_end {
                    let off = ov_addr - ops_base;
                    if off % op_stride == 0 {
                        op_idx_opt = Some(off / op_stride);
                    }
                }
                if let Some(op_idx) = op_idx_opt {
                    if unsafe { (*s).ops[op_idx].used } != 0 {
                        let kind = unsafe { (*s).ops[op_idx].kind };
                        if kind == OP_IOCP_READ || kind == OP_IOCP_WRITE || kind == OP_IOCP_WATCH {
                            let canceled = unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) };
                            let gov = unsafe { (*s).ops[op_idx].guest_ov };
                            let io_h = unsafe { (*s).ops[op_idx].handle };
                            let htok = unsafe { (*s).ops[op_idx].handle_tok };
                            let foff = unsafe { (*s).ops[op_idx].file_offset };
                            let adv = unsafe { (*s).ops[op_idx].advance_seq };
                            let app = unsafe { (*s).ops[op_idx].append_write };
                            let dst_buf = unsafe { (*s).ops[op_idx].buf };
                            let dst_len = unsafe { (*s).ops[op_idx].len };
                            let stage_buf = unsafe { (*s).ops[op_idx].buf2 } as *mut u8;
                            let mut actual: u32 = entries[ei].bytes_transferred;
                            let mut io_err: u32 = 0;
                            let gor_raw = unsafe { (*s).p_get_ov_res };
                            if !gor_raw.is_null() {
                                let gor: GetOverlappedResultFn = unsafe { core::mem::transmute(gor_raw) };
                                if gor(io_h, unsafe { &raw mut (*s).ops[op_idx].win_ov }, &raw mut actual, 0) == 0 {
                                    let gle_raw = unsafe { (*s).p_get_last_error };
                                    let raw_err = if !gle_raw.is_null() {
                                        let gle: GetLastErrorFn = unsafe { core::mem::transmute(gle_raw) };
                                        gle()
                                    } else {
                                        5
                                    };
                                    if kind == OP_IOCP_READ && (raw_err == 38 || raw_err == 109 || raw_err == 232 || raw_err == 233) {
                                        io_err = 0;
                                        actual = 0;
                                    } else if kind == OP_IOCP_WATCH && raw_err == 1022 {
                                        io_err = 0;
                                        actual = 0;
                                    } else {
                                        io_err = map_win32_error(raw_err);
                                    }
                                }
                            }
                            if canceled != 0 || gov.is_null() {
                                if kind == OP_IOCP_WATCH && !stage_buf.is_null() {
                                    if let Some(ff) = unsafe { (*s).host.free } { ff(stage_buf); }
                                }
                                unsafe {
                                    (*s).ops[op_idx].used = 0;
                                    (*s).ops[op_idx].kind = OP_NONE;
                                    (*s).ops[op_idx].worker_canceled = 0;
                                }
                            } else if kind == OP_IOCP_WATCH {
                                let w_n = if io_err == 0 {
                                    unsafe { pack_win_watch_events(stage_buf, actual as usize, dst_buf, dst_len) }
                                } else {
                                    0
                                };
                                if !stage_buf.is_null() {
                                    if let Some(ff) = unsafe { (*s).host.free } { ff(stage_buf); }
                                }
                                unsafe {
                                    free_op(s, op_idx);
                                    complete_inline(gov, io_err, 0, w_n as u64);
                                }
                            } else {
                                if adv != 0 && io_err == 0 {
                                    if let Some(hidx) = unsafe { find_handle_idx(s, htok) } {
                                        if app != 0 {
                                            let gfs_raw = unsafe { (*s).p_get_file_size_ex };
                                            if !gfs_raw.is_null() {
                                                let gfs: GetFileSizeExFn = unsafe { core::mem::transmute(gfs_raw) };
                                                let mut end_sz: i64 = 0;
                                                if gfs(io_h, &raw mut end_sz) != 0 && end_sz >= 0 {
                                                    unsafe { (*s).handles[hidx].seq_pos = end_sz as u64; }
                                                }
                                            }
                                        } else {
                                            unsafe { (*s).handles[hidx].seq_pos = foff.wrapping_add(actual as u64); }
                                        }
                                    }
                                }
                                unsafe {
                                    free_op(s, op_idx);
                                    complete_inline(gov, io_err, 0, actual as u64);
                                }
                            }
                        } else if kind == OP_STDIN_READ || kind == OP_ASYNC_WORKER {
                            let canceled = unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_canceled) };
                            let gov = unsafe { (*s).ops[op_idx].guest_ov };
                            let wk = unsafe { (*s).ops[op_idx].work_kind };
                            let raw_h = unsafe { (*s).ops[op_idx].handle };
                            let werr = unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_err) };
                            let wres = unsafe { ptr::read_volatile(&raw const (*s).ops[op_idx].worker_result) };
                            if canceled != 0 || gov.is_null() {
                                if wk == WORK_PATH_OPEN && werr == 0 && !raw_h.is_null() {
                                    let ch_raw = unsafe { (*s).p_close_handle };
                                    if !ch_raw.is_null() {
                                        let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                                        let _ = ch(raw_h);
                                    }
                                }
                                unsafe {
                                    (*s).ops[op_idx].used = 0;
                                    (*s).ops[op_idx].kind = OP_NONE;
                                    (*s).ops[op_idx].work_kind = WORK_NONE;
                                    (*s).ops[op_idx].worker_canceled = 0;
                                }
                            } else if wk == WORK_PATH_OPEN && werr == 0 {
                                let h_kind = (wres & 0xff) as u8;
                                let h_ov = if (wres & (1 << 8)) != 0 { 1u8 } else { 0u8 };
                                let h_app = if (wres & (1 << 9)) != 0 { 1u8 } else { 0u8 };
                                unsafe { free_op(s, op_idx); }
                                match unsafe { alloc_handle(s, raw_h, h_kind) } {
                                    Some(tok) => {
                                        if let Some(hidx) = unsafe { find_handle_idx(s, tok) } {
                                            unsafe {
                                                (*s).handles[hidx].is_overlapped = h_ov;
                                                (*s).handles[hidx].append_mode = h_app;
                                            }
                                        }
                                        unsafe { complete_inline(gov, 0, 0, tok); }
                                    }
                                    None => {
                                        let ch_raw = unsafe { (*s).p_close_handle };
                                        if !ch_raw.is_null() {
                                            let ch: CloseHandleFn = unsafe { core::mem::transmute(ch_raw) };
                                            let _ = ch(raw_h);
                                        }
                                        unsafe { complete_inline(gov, ERROR_NOMEM, 0, 0); }
                                    }
                                }
                            } else {
                                unsafe {
                                    free_op(s, op_idx);
                                    complete_inline(gov, werr, 0, wres);
                                }
                            }
                        } else if kind == OP_WATCH {
                            let wreg = unsafe { (*s).ops[op_idx].wait_reg };
                            if !wreg.is_null() {
                                unsafe { (*s).ops[op_idx].wait_reg = ptr::null_mut(); }
                                let ur_raw = unsafe { (*s).p_unregister_wait_ex };
                                if !ur_raw.is_null() {
                                    let ur: UnregisterWaitExFn = unsafe { core::mem::transmute(ur_raw) };
                                    let _ = ur(wreg, ptr::null_mut());
                                }
                            }
                            let wh = unsafe { (*s).ops[op_idx].handle };
                            let gov = unsafe { (*s).ops[op_idx].guest_ov };
                            let buf = unsafe { (*s).ops[op_idx].buf };
                            let len = unsafe { (*s).ops[op_idx].len };
                            let cc_raw = unsafe { (*s).p_find_close_change };
                            if !cc_raw.is_null() && !wh.is_null() {
                                let cc_fn: FindCloseChangeNotifFn = unsafe { core::mem::transmute(cc_raw) };
                                let _ = cc_fn(wh);
                            }
                            unsafe { free_op(s, op_idx); }
                            if !buf.is_null() && len >= 16 {
                                unsafe {
                                    *(buf as *mut u32) = 1u32 << 31;
                                    *(buf.add(4) as *mut u32) = 0;
                                    *(buf.add(8) as *mut u32) = 0;
                                    *(buf.add(12) as *mut u32) = 0;
                                    complete_inline(gov, 0, 0, 16);
                                }
                            } else {
                                unsafe { complete_inline(gov, ERROR_IO, 0, 0); }
                            }
                        } else if kind == OP_WAIT_PROC {
                            let wreg = unsafe { (*s).ops[op_idx].wait_reg };
                            if !wreg.is_null() {
                                unsafe { (*s).ops[op_idx].wait_reg = ptr::null_mut(); }
                                let ur_raw = unsafe { (*s).p_unregister_wait_ex };
                                if !ur_raw.is_null() {
                                    let ur: UnregisterWaitExFn = unsafe { core::mem::transmute(ur_raw) };
                                    let _ = ur(wreg, ptr::null_mut());
                                }
                            }
                            let hp = unsafe { (*s).ops[op_idx].handle };
                            let gov = unsafe { (*s).ops[op_idx].guest_ov };
                            let proc_tok = unsafe { (*s).ops[op_idx].deadline_ms };
                            unsafe { close_proc_pty_hpcon(s, proc_tok); }
                            let ge_raw = unsafe { (*s).p_get_exit_code };
                            let mut code: u32 = 0;
                            let ok = if !ge_raw.is_null() {
                                let ge_fn: GetExitCodeProcessFn = unsafe { core::mem::transmute(ge_raw) };
                                ge_fn(hp, &raw mut code) != 0 && code != STILL_ACTIVE
                            } else {
                                false
                            };
                            unsafe {
                                free_op(s, op_idx);
                                if ok {
                                    complete_inline(gov, 0, 0, code as u64);
                                } else {
                                    complete_inline(gov, ERROR_IO, 0, 0);
                                }
                            }
                        }
                    }
                }
                ei += 1;
            }
            if removed < 32 {
                break;
            }
            timeout = 0;
        }
    } else if !fired && has_min && min_wait != 0xffff_ffff {
        let sleep_raw = unsafe { (*s).p_sleep };
        if !sleep_raw.is_null() {
            let sleep_fn: SleepFn = unsafe { core::mem::transmute(sleep_raw) };
            sleep_fn(min_wait as u32);
        }
    }
    if fired {
        return;
    }
    let after = unsafe { tick_ms(s) };
    i = 0;
    while i < MAX_OPS {
        if unsafe { (*s).ops[i].used != 0 && (*s).ops[i].kind == OP_TIMER } {
            let dl = unsafe { (*s).ops[i].deadline_ms };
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
pub extern "C" fn windows_platform_entry() -> i32 {
    let s = unsafe { state_ptr() };
    let host = unsafe { *host_ptr() };
    unsafe {
        (*s).host = host;
        (*s).iocp = ptr::null_mut();
        (*s).next_token = 3;
        (*s).pending_count = 0;
        (*s).exited = 0;
        (*s).reserve_count = 0;
        (*s).pending_signals = 0;
        (*s).has_saved_console_mode = 0;
        (*s).saved_console_mode = 0;
        (*s).has_system_info_hash = 0;
        (*s).system_info_hash = 0;
        (*s).rt_header_addr = 0;
        (*s).work_sem = ptr::null_mut();
        (*s).work_lock = 0;
        (*s).work_q_head = 0;
        (*s).work_q_tail = 0;
        (*s).work_inited = 0;
        (*s).stdin_thread = ptr::null_mut();
        (*s).stdin_req_event = ptr::null_mut();
        (*s).stdin_active_op = 0;
        (*s).shutting_down = 0;
        (*s).has_saved_stdout_mode = 0;
        (*s).saved_stdout_mode = 0;
        (*s).system_info_version = 1;
        (*s).dir_pending_tok = 0;
        (*s).veh_handle = ptr::null_mut();
        let mut idx = 0usize;
        while idx < MAX_HANDLES {
            (*s).handles[idx].used = 0;
            (*s).handles[idx].raw = ptr::null_mut();
            (*s).handles[idx].find_h = ptr::null_mut();
            (*s).handles[idx].aux = ptr::null_mut();
            (*s).handles[idx].pty_tok = 0;
            (*s).handles[idx].dir_done = 0;
            (*s).handles[idx].dir_has_pending = 0;
            idx = idx.wrapping_add(1);
        }
        idx = 0;
        while idx < MAX_OPS {
            (*s).ops[idx].used = 0;
            (*s).ops[idx].kind = OP_NONE;
            (*s).ops[idx].worker_canceled = 0;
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

    let k32 = load_lib(b"kernel32.dll\0".as_ptr());
    if k32.is_null() {
        return 12;
    }
    unsafe {
        (*s).kernel32 = k32;
        (*s).p_virtual_alloc = get_proc(k32, b"VirtualAlloc\0".as_ptr());
        (*s).p_virtual_protect = get_proc(k32, b"VirtualProtect\0".as_ptr());
        (*s).p_virtual_free = get_proc(k32, b"VirtualFree\0".as_ptr());
        (*s).p_get_current_process = get_proc(k32, b"GetCurrentProcess\0".as_ptr());
        (*s).p_flush_icache = get_proc(k32, b"FlushInstructionCache\0".as_ptr());
        (*s).p_read_file = get_proc(k32, b"ReadFile\0".as_ptr());
        (*s).p_write_file = get_proc(k32, b"WriteFile\0".as_ptr());
        (*s).p_close_handle = get_proc(k32, b"CloseHandle\0".as_ptr());
        let gtp_ft = get_proc(k32, b"GetSystemTimePreciseAsFileTime\0".as_ptr());
        (*s).p_get_time_ft = if !gtp_ft.is_null() { gtp_ft } else { get_proc(k32, b"GetSystemTimeAsFileTime\0".as_ptr()) };
        (*s).p_sleep = get_proc(k32, b"Sleep\0".as_ptr());
        (*s).p_exit_process = get_proc(k32, b"ExitProcess\0".as_ptr());
        (*s).p_remove_veh = get_proc(k32, b"RemoveVectoredExceptionHandler\0".as_ptr());
        (*s).p_get_last_error = get_proc(k32, b"GetLastError\0".as_ptr());
        (*s).p_get_tick_count64 = get_proc(k32, b"GetTickCount64\0".as_ptr());
        (*s).p_create_file_a = get_proc(k32, b"CreateFileA\0".as_ptr());
        (*s).p_set_file_ptr_ex = get_proc(k32, b"SetFilePointerEx\0".as_ptr());
        (*s).p_set_end_of_file = get_proc(k32, b"SetEndOfFile\0".as_ptr());
        (*s).p_get_file_attr_ex_a = get_proc(k32, b"GetFileAttributesExA\0".as_ptr());
        (*s).p_create_dir_a = get_proc(k32, b"CreateDirectoryA\0".as_ptr());
        (*s).p_remove_dir_a = get_proc(k32, b"RemoveDirectoryA\0".as_ptr());
        (*s).p_delete_file_a = get_proc(k32, b"DeleteFileA\0".as_ptr());
        (*s).p_move_file_ex_a = get_proc(k32, b"MoveFileExA\0".as_ptr());
        (*s).p_create_hard_link_a = get_proc(k32, b"CreateHardLinkA\0".as_ptr());
        (*s).p_get_cur_dir_a = get_proc(k32, b"GetCurrentDirectoryA\0".as_ptr());
        (*s).p_set_cur_dir_a = get_proc(k32, b"SetCurrentDirectoryA\0".as_ptr());
        (*s).p_create_pipe = get_proc(k32, b"CreatePipe\0".as_ptr());
        (*s).p_get_console_mode = get_proc(k32, b"GetConsoleMode\0".as_ptr());
        (*s).p_get_queued_cs = get_proc(k32, b"GetQueuedCompletionStatus\0".as_ptr());
        (*s).p_get_env_strings_a = get_proc(k32, b"GetEnvironmentStringsA\0".as_ptr());
        (*s).p_free_env_strings_a = get_proc(k32, b"FreeEnvironmentStringsA\0".as_ptr());
        (*s).p_create_process_a = get_proc(k32, b"CreateProcessA\0".as_ptr());
        (*s).p_wait_single = get_proc(k32, b"WaitForSingleObject\0".as_ptr());
        (*s).p_get_exit_code = get_proc(k32, b"GetExitCodeProcess\0".as_ptr());
        (*s).p_terminate_proc = get_proc(k32, b"TerminateProcess\0".as_ptr());
        (*s).p_find_first_a = get_proc(k32, b"FindFirstFileA\0".as_ptr());
        (*s).p_find_next_a = get_proc(k32, b"FindNextFileA\0".as_ptr());
        (*s).p_find_close = get_proc(k32, b"FindClose\0".as_ptr());
        (*s).p_get_final_path_a = get_proc(k32, b"GetFinalPathNameByHandleA\0".as_ptr());
        (*s).p_set_file_time = get_proc(k32, b"SetFileTime\0".as_ptr());
        (*s).p_find_first_change_a = get_proc(k32, b"FindFirstChangeNotificationA\0".as_ptr());
        (*s).p_find_close_change = get_proc(k32, b"FindCloseChangeNotification\0".as_ptr());
        (*s).p_set_handle_info = get_proc(k32, b"SetHandleInformation\0".as_ptr());
        (*s).p_peek_named_pipe = get_proc(k32, b"PeekNamedPipe\0".as_ptr());
        (*s).p_get_file_attr_a = get_proc(k32, b"GetFileAttributesA\0".as_ptr());
        (*s).p_set_file_attr_a = get_proc(k32, b"SetFileAttributesA\0".as_ptr());
        (*s).p_create_symlink_a = get_proc(k32, b"CreateSymbolicLinkA\0".as_ptr());
        (*s).p_set_console_mode = get_proc(k32, b"SetConsoleMode\0".as_ptr());
        (*s).p_get_console_sbi = get_proc(k32, b"GetConsoleScreenBufferInfo\0".as_ptr());
        (*s).p_set_ctrl_handler = get_proc(k32, b"SetConsoleCtrlHandler\0".as_ptr());
        (*s).p_get_tz_info = get_proc(k32, b"GetTimeZoneInformation\0".as_ptr());
        (*s).p_create_pcon = get_proc(k32, b"CreatePseudoConsole\0".as_ptr());
        (*s).p_resize_pcon = get_proc(k32, b"ResizePseudoConsole\0".as_ptr());
        (*s).p_close_pcon = get_proc(k32, b"ClosePseudoConsole\0".as_ptr());
        (*s).p_init_attr_list = get_proc(k32, b"InitializeProcThreadAttributeList\0".as_ptr());
        (*s).p_update_attr = get_proc(k32, b"UpdateProcThreadAttribute\0".as_ptr());
        (*s).p_delete_attr_list = get_proc(k32, b"DeleteProcThreadAttributeList\0".as_ptr());
        (*s).p_create_event_a = get_proc(k32, b"CreateEventA\0".as_ptr());
        (*s).p_set_event = get_proc(k32, b"SetEvent\0".as_ptr());
        (*s).p_create_thread = get_proc(k32, b"CreateThread\0".as_ptr());
        (*s).p_post_queued_cs = get_proc(k32, b"PostQueuedCompletionStatus\0".as_ptr());
        (*s).p_cancel_sync_io = get_proc(k32, b"CancelSynchronousIo\0".as_ptr());
        (*s).p_get_file_type = get_proc(k32, b"GetFileType\0".as_ptr());
        (*s).p_device_io_ctrl = get_proc(k32, b"DeviceIoControl\0".as_ptr());
        (*s).p_get_env_var_a = get_proc(k32, b"GetEnvironmentVariableA\0".as_ptr());
        (*s).p_get_temp_path_a = get_proc(k32, b"GetTempPathA\0".as_ptr());
        (*s).p_get_computer_name_a = get_proc(k32, b"GetComputerNameA\0".as_ptr());
        (*s).p_register_wait = get_proc(k32, b"RegisterWaitForSingleObject\0".as_ptr());
        (*s).p_unregister_wait_ex = get_proc(k32, b"UnregisterWaitEx\0".as_ptr());
        (*s).p_create_sem_a = get_proc(k32, b"CreateSemaphoreA\0".as_ptr());
        (*s).p_release_sem = get_proc(k32, b"ReleaseSemaphore\0".as_ptr());
        (*s).p_acquire_srw = get_proc(k32, b"AcquireSRWLockExclusive\0".as_ptr());
        (*s).p_release_srw = get_proc(k32, b"ReleaseSRWLockExclusive\0".as_ptr());
        (*s).p_create_iocp = get_proc(k32, b"CreateIoCompletionPort\0".as_ptr());
        (*s).p_get_queued_ex = get_proc(k32, b"GetQueuedCompletionStatusEx\0".as_ptr());
        (*s).p_get_ov_res = get_proc(k32, b"GetOverlappedResult\0".as_ptr());
        (*s).p_cancel_io_ex = get_proc(k32, b"CancelIoEx\0".as_ptr());
        (*s).p_get_file_size_ex = get_proc(k32, b"GetFileSizeEx\0".as_ptr());
        (*s).p_create_named_pipe_a = get_proc(k32, b"CreateNamedPipeA\0".as_ptr());
        (*s).p_read_dir_changes_w = get_proc(k32, b"ReadDirectoryChangesW\0".as_ptr());
        (*s).p_get_cur_pid = get_proc(k32, b"GetCurrentProcessId\0".as_ptr());
        (*s).p_wsa_socket_a = ptr::null();
        (*s).p_wsa_recv = ptr::null();
        (*s).p_wsa_send = ptr::null();
        (*s).pipe_seq = 0;
        (*s).p_bcrypt_gen_random = ptr::null();
        (*s).p_socket = ptr::null();
        (*s).p_setsockopt = ptr::null();
        (*s).p_bind = ptr::null();
        (*s).p_listen = ptr::null();
        (*s).p_getsockname = ptr::null();
        (*s).p_connect = ptr::null();
        (*s).p_accept = ptr::null();
        (*s).p_send = ptr::null();
        (*s).p_recv = ptr::null();
        (*s).p_closesocket = ptr::null();
        (*s).p_ioctlsocket = ptr::null();
        (*s).p_wsa_last_err = ptr::null();
        (*s).p_getaddrinfo = ptr::null();
        (*s).p_freeaddrinfo = ptr::null();
        (*s).p_cert_create_ctx = ptr::null();
        (*s).p_cert_free_ctx = ptr::null();
        (*s).p_cert_get_chain = ptr::null();
        (*s).p_cert_verify_policy = ptr::null();
        (*s).p_cert_free_chain = ptr::null();
        (*s).p_cert_open_store = ptr::null();
        (*s).p_cert_add_encoded = ptr::null();
        (*s).p_cert_close_store = ptr::null();

        if !(*s).p_set_ctrl_handler.is_null() {
            let sch: SetConsoleCtrlHandlerFn = core::mem::transmute((*s).p_set_ctrl_handler);
            let _ = sch(console_ctrl_handler, 1);
        }

        let bcrypt = load_lib(b"bcrypt.dll\0".as_ptr());
        if !bcrypt.is_null() {
            (*s).p_bcrypt_gen_random = get_proc(bcrypt, b"BCryptGenRandom\0".as_ptr());
        }

        let crypt32 = load_lib(b"crypt32.dll\0".as_ptr());
        if !crypt32.is_null() {
            (*s).p_cert_create_ctx = get_proc(crypt32, b"CertCreateCertificateContext\0".as_ptr());
            (*s).p_cert_free_ctx = get_proc(crypt32, b"CertFreeCertificateContext\0".as_ptr());
            (*s).p_cert_get_chain = get_proc(crypt32, b"CertGetCertificateChain\0".as_ptr());
            (*s).p_cert_verify_policy = get_proc(crypt32, b"CertVerifyCertificateChainPolicy\0".as_ptr());
            (*s).p_cert_free_chain = get_proc(crypt32, b"CertFreeCertificateChain\0".as_ptr());
            (*s).p_cert_open_store = get_proc(crypt32, b"CertOpenStore\0".as_ptr());
            (*s).p_cert_add_encoded = get_proc(crypt32, b"CertAddEncodedCertificateToStore\0".as_ptr());
            (*s).p_cert_close_store = get_proc(crypt32, b"CertCloseStore\0".as_ptr());
        }

        let ws2 = load_lib(b"ws2_32.dll\0".as_ptr());
        if !ws2.is_null() {
            let wsa_raw = get_proc(ws2, b"WSAStartup\0".as_ptr());
            if !wsa_raw.is_null() {
                let wsa: WsaStartupFn = core::mem::transmute(wsa_raw);
                let mut wsa_data = [0u8; 408];
                let _ = wsa(0x0202, wsa_data.as_mut_ptr());
            }
            (*s).p_socket = get_proc(ws2, b"socket\0".as_ptr());
            (*s).p_setsockopt = get_proc(ws2, b"setsockopt\0".as_ptr());
            (*s).p_bind = get_proc(ws2, b"bind\0".as_ptr());
            (*s).p_listen = get_proc(ws2, b"listen\0".as_ptr());
            (*s).p_getsockname = get_proc(ws2, b"getsockname\0".as_ptr());
            (*s).p_connect = get_proc(ws2, b"connect\0".as_ptr());
            (*s).p_accept = get_proc(ws2, b"accept\0".as_ptr());
            (*s).p_send = get_proc(ws2, b"send\0".as_ptr());
            (*s).p_recv = get_proc(ws2, b"recv\0".as_ptr());
            (*s).p_closesocket = get_proc(ws2, b"closesocket\0".as_ptr());
            (*s).p_ioctlsocket = get_proc(ws2, b"ioctlsocket\0".as_ptr());
            (*s).p_wsa_last_err = get_proc(ws2, b"WSAGetLastError\0".as_ptr());
            (*s).p_getaddrinfo = get_proc(ws2, b"getaddrinfo\0".as_ptr());
            (*s).p_freeaddrinfo = get_proc(ws2, b"freeaddrinfo\0".as_ptr());
            (*s).p_wsa_socket_a = get_proc(ws2, b"WSASocketA\0".as_ptr());
            (*s).p_wsa_recv = get_proc(ws2, b"WSARecv\0".as_ptr());
            (*s).p_wsa_send = get_proc(ws2, b"WSASend\0".as_ptr());
        }

        let ci_raw = get_proc(k32, b"CreateIoCompletionPort\0".as_ptr());
        if !ci_raw.is_null() {
            let ci: CreateIoCompletionPortFn = core::mem::transmute(ci_raw);
            (*s).iocp = ci(INVALID_HANDLE_VALUE as Handle, ptr::null_mut(), 0, 1);
        }

        let gsh_raw = get_proc(k32, b"GetStdHandle\0".as_ptr());
        if !gsh_raw.is_null() {
            let gsh: GetStdHandleFn = core::mem::transmute(gsh_raw);
            (*s).stdin_h = gsh(STD_INPUT_HANDLE);
            (*s).stdout_h = gsh(STD_OUTPUT_HANDLE);
            (*s).stderr_h = gsh(STD_ERROR_HANDLE);
        }

        // Enable VT output processing on stdout (saving original mode for restore on exit/panic).
        if !(*s).p_get_console_mode.is_null() && !(*s).p_set_console_mode.is_null() {
            let gcm: GetConsoleModeFn = core::mem::transmute((*s).p_get_console_mode);
            let scm: SetConsoleModeFn = core::mem::transmute((*s).p_set_console_mode);
            let mut out_mode: u32 = 0;
            if gcm((*s).stdout_h, &raw mut out_mode) != 0 {
                (*s).saved_stdout_mode = out_mode;
                (*s).has_saved_stdout_mode = 1;
                let _ = scm((*s).stdout_h, out_mode | 0x0005);
            }
        }

        let add_veh_raw = get_proc(k32, b"AddVectoredExceptionHandler\0".as_ptr());
        if !add_veh_raw.is_null() {
            let add_veh: AddVehFn = core::mem::transmute(add_veh_raw);
            (*s).veh_handle = add_veh(1, guard_veh_handler);
        }
    }

    if host.runtime_slice.is_null()
        || host.runtime_slice_size == 0
        || host.wasm_payload.is_null()
        || host.wasm_payload_size == 0
    {
        return 13;
    }

    let code_aligned = page_align(host.runtime_slice_size);
    let total_size = PREFIX_ABI_OFFSET.wrapping_add(code_aligned);
    let mem_base = abi_alloc_mem(total_size, 4096, MEM_READWRITE);
    if mem_base.is_null() {
        return 14;
    }

    let table = mem_base as *mut PalAbiTable;
    unsafe {
        *table = PalAbiTable {
            wasm_bytes: host.wasm_payload,
            wasm_len: host.wasm_payload_size,
            kwemu_bytes: host.kwemu_payload,
            kwemu_len: host.kwemu_payload_size,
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
            node_bytes: host.node_payload,
            node_len: host.node_payload_size,
        };
    }

    let code_ptr = unsafe { mem_base.add(PREFIX_ABI_OFFSET) };
    let rt_hdr_addr = (code_ptr as usize).wrapping_sub(0x0400);
    unsafe {
        (*s).rt_header_addr = rt_hdr_addr;
        // RuntimeSharedHeader.guard_fault_ready is u8 at +1
        if !(*s).veh_handle.is_null() {
            ptr::write_volatile((rt_hdr_addr + 1) as *mut u8, 1);
        }
    }
    let mut i: usize = 0;
    while i < host.runtime_slice_size {
        unsafe { *code_ptr.add(i) = *host.runtime_slice.add(i); }
        i = i.wrapping_add(1);
    }
    if abi_protect_mem(code_ptr, code_aligned, MEM_CODE_EXEC_RX) != 0 {
        return 15;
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
