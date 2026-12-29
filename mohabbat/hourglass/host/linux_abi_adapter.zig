//! Linux AArch64 userland syscall adapter (`LinuxGuest`) for the Hourglass
//! ARM64 Frontend. Executes unmodified ELF64 AArch64 binaries over `Sv48Mmu` +
//! `SoftTlb` + SSA Runtime Kernel (`IrFunc`), bridging Linux `arm64` syscalls
//! onto async `PalAbiTable` (or test callbacks). Zero relocations.

const std = @import("std");
const pal_abi = @import("pal_abi");
const arena_mod = @import("../core/arena.zig");
const context_mod = @import("../core/context.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../srk/func.zig");
const soft_tlb = @import("../mem/soft_tlb.zig");
const sv48 = @import("../mem/sv48_mmu.zig");
const frame_mod = @import("../interp/frame.zig");
const despatch = @import("../interp/despatch.zig");
const jit_code_cache = @import("../jit/code_cache.zig");
const arm64_tr = @import("../frontend/arm64/translate.zig");
const elf_loader = @import("../frontend/arm64/elf_loader.zig");

const CpuSlots = arm64_tr.CpuSlots;

// Linux arm64 (asm-generic) syscall numbers
pub const SYS_getcwd: u64 = 17;
pub const SYS_eventfd2: u64 = 19;
pub const SYS_epoll_create1: u64 = 20;
pub const SYS_epoll_ctl: u64 = 21;
pub const SYS_epoll_pwait: u64 = 22;
pub const SYS_dup: u64 = 23;
pub const SYS_dup3: u64 = 24;
pub const SYS_fcntl: u64 = 25;
pub const SYS_inotify_init1: u64 = 26;
pub const SYS_inotify_add_watch: u64 = 27;
pub const SYS_inotify_rm_watch: u64 = 28;
pub const SYS_ioctl: u64 = 29;
pub const SYS_flock: u64 = 32;
pub const SYS_mkdirat: u64 = 34;
pub const SYS_unlinkat: u64 = 35;
pub const SYS_renameat: u64 = 38;
pub const SYS_statfs: u64 = 43;
pub const SYS_fstatfs: u64 = 44;
pub const SYS_ftruncate: u64 = 46;
pub const SYS_fallocate: u64 = 47;
pub const SYS_chdir: u64 = 49;
pub const SYS_fchdir: u64 = 50;
pub const SYS_fchmod: u64 = 52;
pub const SYS_fchmodat: u64 = 53;
pub const SYS_fchownat: u64 = 54;
pub const SYS_openat: u64 = 56;
pub const SYS_close: u64 = 57;
pub const SYS_pipe2: u64 = 59;
pub const SYS_getdents64: u64 = 61;
pub const SYS_read: u64 = 63;
pub const SYS_write: u64 = 64;
pub const SYS_readv: u64 = 65;
pub const SYS_writev: u64 = 66;
pub const SYS_pselect6: u64 = 72;
pub const SYS_ppoll: u64 = 73;
pub const SYS_lseek: u64 = 62;
pub const SYS_readlinkat: u64 = 78;
pub const SYS_newfstatat: u64 = 79;
pub const SYS_fstat: u64 = 80;
pub const SYS_fsync: u64 = 82;
pub const SYS_fdatasync: u64 = 83;
pub const SYS_utimensat: u64 = 88;
pub const SYS_faccessat: u64 = 48;
pub const SYS_faccessat2: u64 = 439;
pub const SYS_personality: u64 = 92;
pub const SYS_exit: u64 = 93;
pub const SYS_exit_group: u64 = 94;
pub const SYS_set_tid_address: u64 = 96;
pub const SYS_futex: u64 = 98;
pub const SYS_set_robust_list: u64 = 99;
pub const SYS_nanosleep: u64 = 101;
pub const SYS_clock_gettime: u64 = 113;
pub const SYS_clock_getres: u64 = 114;
pub const SYS_sched_setaffinity: u64 = 122;
pub const SYS_sched_getaffinity: u64 = 123;
pub const SYS_sched_yield: u64 = 124;
pub const SYS_kill: u64 = 129;
pub const SYS_tkill: u64 = 130;
pub const SYS_tgkill: u64 = 131;
pub const SYS_sigaltstack: u64 = 132;
pub const SYS_rt_sigaction: u64 = 134;
pub const SYS_rt_sigprocmask: u64 = 135;
pub const SYS_rt_sigpending: u64 = 136;
pub const SYS_rt_sigreturn: u64 = 139;
pub const SYS_times: u64 = 153;
pub const SYS_setpgid: u64 = 154;
pub const SYS_getpgid: u64 = 155;
pub const SYS_getsid: u64 = 156;
pub const SYS_setsid: u64 = 157;
pub const SYS_uname: u64 = 160;
pub const SYS_getrlimit: u64 = 163;
pub const SYS_setrlimit: u64 = 164;
pub const SYS_getrusage: u64 = 165;
pub const SYS_umask: u64 = 166;
pub const SYS_prctl: u64 = 167;
pub const SYS_gettimeofday: u64 = 169;
pub const SYS_getpid: u64 = 172;
pub const SYS_getppid: u64 = 173;
pub const SYS_getuid: u64 = 174;
pub const SYS_geteuid: u64 = 175;
pub const SYS_getgid: u64 = 176;
pub const SYS_getegid: u64 = 177;
pub const SYS_gettid: u64 = 178;
pub const SYS_sysinfo: u64 = 179;
pub const SYS_socket: u64 = 198;
pub const SYS_socketpair: u64 = 199;
pub const SYS_bind: u64 = 200;
pub const SYS_listen: u64 = 201;
pub const SYS_accept: u64 = 202;
pub const SYS_connect: u64 = 203;
pub const SYS_getsockname: u64 = 204;
pub const SYS_getpeername: u64 = 205;
pub const SYS_sendto: u64 = 206;
pub const SYS_recvfrom: u64 = 207;
pub const SYS_setsockopt: u64 = 208;
pub const SYS_getsockopt: u64 = 209;
pub const SYS_shutdown: u64 = 210;
pub const SYS_brk: u64 = 214;
pub const SYS_munmap: u64 = 215;
pub const SYS_mremap: u64 = 216;
pub const SYS_clone: u64 = 220;
pub const SYS_execve: u64 = 221;
pub const SYS_mmap: u64 = 222;
pub const SYS_mprotect: u64 = 226;
pub const SYS_msync: u64 = 227;
pub const SYS_mincore: u64 = 232;
pub const SYS_madvise: u64 = 233;
pub const SYS_accept4: u64 = 242;
pub const SYS_wait4: u64 = 260;
pub const SYS_prlimit64: u64 = 261;
pub const SYS_renameat2: u64 = 276;
pub const SYS_getrandom: u64 = 278;
pub const SYS_memfd_create: u64 = 279;
pub const SYS_statx: u64 = 291;
pub const SYS_clone3: u64 = 435;

pub const SIGPAGE_VA: u64 = 0x0000_7FFF_F000_0000;
const CLONE_VM: u64 = 0x0000_0100;
const CLONE_SETTLS: u64 = 0x0008_0000;
const CLONE_PARENT_SETTID: u64 = 0x0010_0000;
const CLONE_CHILD_CLEARTID: u64 = 0x0020_0000;
const CLONE_CHILD_SETTID: u64 = 0x0100_0000;

const ENOENT: u64 = @bitCast(@as(i64, -2));
const EBADF: u64 = @bitCast(@as(i64, -9));
const ECHILD: u64 = @bitCast(@as(i64, -10));
const EAGAIN: u64 = @bitCast(@as(i64, -11));
const ENOMEM: u64 = @bitCast(@as(i64, -12));
const EFAULT: u64 = @bitCast(@as(i64, -14));
const EINVAL: u64 = @bitCast(@as(i64, -22));
const EMFILE: u64 = @bitCast(@as(i64, -24));
const ENOTTY: u64 = @bitCast(@as(i64, -25));
const ESPIPE: u64 = @bitCast(@as(i64, -29));
const ENOSYS: u64 = @bitCast(@as(i64, -38));
const ENOTSOCK: u64 = @bitCast(@as(i64, -88));
const EAFNOSUPPORT: u64 = @bitCast(@as(i64, -97));

pub const WriteCallback = *const fn (?*anyopaque, u32, []const u8) isize;
pub const ReadCallback = *const fn (?*anyopaque, u32, []u8) isize;
pub const ReadAsyncCallback = *const fn (?*anyopaque, *pal_abi.Overlapped, []u8) bool;

pub const ThreadState = enum(u8) {
    runnable = 0,
    waiting_io = 1,
    exited = 2,
    waiting_futex = 3,
    waiting_child = 4,
};

pub const GuestThread = struct {
    active: bool = false,
    tid: u32 = 1,
    state: ThreadState = .runnable,
    futex_addr: u64 = 0,
    clear_child_tid: u64 = 0,
    cpu: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0),
};

pub const StepStatus = enum(u8) {
    yielded = 0,
    suspended = 1,
    exited = 2,
    trapped = 3,
};

const PendingIoKind = enum(u8) {
    none = 0,
    openat = 1,
    read = 2,
    write = 3,
    stat = 4,
    timer = 5,
    status_only = 6, // mkdirat, unlinkat, renameat2, ftruncate
    readlink = 7,
    getdents = 8,
    net_open = 9,
    net_accept = 10,
    exec_open = 11,
    exec_read = 12,
    exec_interp_open = 13,
    exec_interp_read = 14,
    mmap_seek = 15,
    mmap_read = 16,
    tty_read = 17,
    openat_stat = 18,
    tty_poll = 19,
};

pub const PendingIo = struct {
    ov: pal_abi.Overlapped = .{},
    kind: PendingIoKind = .none,
    fd_slot: u16 = 0,
    flags: u32 = 0,
    guest_buf_va: u64 = 0,
    guest_len: usize = 0,
    mmap_va: u64 = 0,
    mmap_done: usize = 0,
    mmap_prot: u64 = 0,
    io_buf: [65536]u8 = undefined,
    io_buf2: [512]u8 = undefined,
    stat_buf: pal_abi.AbiStat = .{},
    exec_file_h: u64 = 0,
    exec_elf: arena_mod.PalVec(u8) = .{},
    exec_interp: arena_mod.PalVec(u8) = .{},
    exec_prog: [256]u8 = @splat(0),
    exec_prog_len: usize = 0,
    exec_args: [2048]u8 = undefined,
    exec_args_len: usize = 0,
    exec_env: [2048]u8 = undefined,
    exec_env_len: usize = 0,
};

pub const FdKind = enum(u8) {
    closed = 0,
    stdio = 1,
    dev_null = 2,
    dev_zero = 3,
    pipe_read = 4,
    pipe_write = 5,
    pal_file = 6,
    proc_version = 7,
    proc_maps = 8,
    epoll = 9,
    pal_socket = 10,
    eventfd = 11,
    inotify = 12,
    memfd = 13,
};

/// Per-`LinuxGuest` TTY termios & line-discipline state (zero globals / zero relocations).
/// Fixes legacy `kwemu` bugs: handles `VINTR`/`VQUIT`/`VKILL`, respects `ECHO`/`ECHOE`/`ISIG`/`ICRNL`,
/// and avoids dangling stack pointers during async echo writes.
pub const TtyState = struct {
    is_tty: bool = false,
    rows: u16 = 24,
    cols: u16 = 80,
    fg_pgid: i32 = 1,
    termios: [60]u8 = initTermios(),
    edit_buf: [4096]u8 = undefined,
    edit_len: usize = 0,
    ready_buf: [4096]u8 = undefined,
    ready_len: usize = 0,
    pending_eof: bool = false,
    pending_sig: u32 = 0,
    echo_buf: [4096]u8 = undefined,
    echo_len: usize = 0,

    pub fn initTermios() [60]u8 {
        var t: [60]u8 = @splat(0);
        std.mem.writeInt(u32, t[0..4], 0x0500, .little); // c_iflag: ICRNL | IXON
        std.mem.writeInt(u32, t[4..8], 0x0005, .little); // c_oflag: OPOST | ONLCR
        std.mem.writeInt(u32, t[8..12], 0x00BF, .little); // c_cflag: B38400 | CS8 | CREAD
        std.mem.writeInt(u32, t[12..16], 0x8A3B, .little); // c_lflag: ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN
        t[17 + 0] = 3; // VINTR (^C)
        t[17 + 1] = 28; // VQUIT (^\)
        t[17 + 2] = 127; // VERASE (DEL)
        t[17 + 3] = 21; // VKILL (^U)
        t[17 + 4] = 4; // VEOF (^D)
        t[17 + 6] = 1; // VMIN
        return t;
    }

    pub inline fn isCanonical(self: *const TtyState) bool {
        return (std.mem.readInt(u32, self.termios[12..16], .little) & 2) != 0;
    }

    fn queueEcho(self: *TtyState, bytes: []const u8) void {
        const n = @min(bytes.len, self.echo_buf.len - self.echo_len);
        if (n > 0) {
            @memcpy(self.echo_buf[self.echo_len .. self.echo_len + n], bytes[0..n]);
            self.echo_len += n;
        }
    }

    fn pushReady(self: *TtyState, b: u8) void {
        if (self.ready_len < self.ready_buf.len) {
            self.ready_buf[self.ready_len] = b;
            self.ready_len += 1;
        }
    }

    fn flushEditToReady(self: *TtyState) void {
        for (self.edit_buf[0..self.edit_len]) |b| self.pushReady(b);
        self.edit_len = 0;
    }

    pub fn processInput(self: *TtyState, raw: []const u8) void {
        const c_iflag = std.mem.readInt(u32, self.termios[0..4], .little);
        const c_lflag = std.mem.readInt(u32, self.termios[12..16], .little);
        const is_sig = (c_lflag & 1) != 0;
        const is_canon = (c_lflag & 2) != 0;
        const do_echo = (c_lflag & 8) != 0;
        const do_echoe = (c_lflag & 0x10) != 0;
        const do_icrnl = (c_iflag & 0x0100) != 0;
        const vintr = self.termios[17 + 0];
        const vquit = self.termios[17 + 1];
        const verase = self.termios[17 + 2];
        const vkill = self.termios[17 + 3];
        const veof = self.termios[17 + 4];

        if (!is_canon) {
            self.flushEditToReady();
            for (raw) |b| {
                if (is_sig and vintr != 0 and b == vintr) {
                    self.pending_sig = 2; // SIGINT
                    continue;
                }
                if (is_sig and vquit != 0 and b == vquit) {
                    self.pending_sig = 3; // SIGQUIT
                    continue;
                }
                const ch = if (do_icrnl and b == '\r') @as(u8, '\n') else b;
                self.pushReady(ch);
                if (do_echo) {
                    if (ch == '\n') self.queueEcho("\r\n") else if (ch >= 0x20) self.queueEcho(&.{ch});
                }
            }
            return;
        }

        for (raw) |b| {
            if (is_sig and vintr != 0 and b == vintr) {
                self.edit_len = 0;
                self.pending_sig = 2; // SIGINT
                if (do_echo) self.queueEcho("^C\r\n");
                continue;
            }
            if (is_sig and vquit != 0 and b == vquit) {
                self.edit_len = 0;
                self.pending_sig = 3; // SIGQUIT
                if (do_echo) self.queueEcho("^\\\r\n");
                continue;
            }
            if (b == verase or b == 0x7F or b == 0x08) {
                if (self.edit_len > 0) {
                    self.edit_len -= 1;
                    if (do_echo and do_echoe) self.queueEcho("\x08 \x08");
                }
                continue;
            }
            if (vkill != 0 and b == vkill) {
                while (self.edit_len > 0) {
                    self.edit_len -= 1;
                    if (do_echo and do_echoe) self.queueEcho("\x08 \x08");
                }
                continue;
            }
            if (veof != 0 and b == veof) {
                if (self.edit_len > 0) {
                    self.flushEditToReady();
                } else {
                    self.pending_eof = true;
                }
                continue;
            }
            const ch = if (do_icrnl and b == '\r') @as(u8, '\n') else b;
            if (self.edit_len < self.edit_buf.len) {
                self.edit_buf[self.edit_len] = ch;
                self.edit_len += 1;
            }
            if (do_echo) {
                if (ch == '\n') {
                    self.queueEcho("\r\n");
                } else if (ch >= 0x20) {
                    self.queueEcho(&.{ch});
                }
            }
            if (ch == '\n') {
                self.flushEditToReady();
            }
        }
    }

    pub fn drainReady(self: *TtyState, dst: []u8) ?usize {
        if (self.ready_len > 0) {
            const n = @min(dst.len, self.ready_len);
            @memcpy(dst[0..n], self.ready_buf[0..n]);
            const rem = self.ready_len - n;
            if (rem > 0) std.mem.copyForwards(u8, self.ready_buf[0..rem], self.ready_buf[n..self.ready_len]);
            self.ready_len = rem;
            return n;
        }
        if (self.pending_eof) {
            self.pending_eof = false;
            return 0;
        }
        return null;
    }

    pub fn takeEcho(self: *TtyState) []const u8 {
        const s = self.echo_buf[0..self.echo_len];
        self.echo_len = 0;
        return s;
    }
};

pub const FdEntry = struct {
    kind: FdKind = .closed,
    host_fd: u64 = 0,
    pipe_idx: u16 = 0,
    flags: u32 = 0,
    offset: u64 = 0,
    stat_dev: u64 = 0,
    stat_ino: u64 = 0,
    stat_size: u64 = 0,
    stat_mode: u32 = 0,
    stat_kind: u32 = 0,
    sock_addr: [64]u8 = @splat(0),
    sock_addr_len: u8 = 0,
    sock_port: u16 = 0,
};

fn palErrToLinux(err: u32) u64 {
    const code: i64 = switch (err) {
        0 => 0,
        pal_abi.ERROR_NOENT => -2,
        pal_abi.ERROR_BADF => -9,
        pal_abi.ERROR_AGAIN => -11,
        pal_abi.ERROR_NOMEM => -12,
        pal_abi.ERROR_ACCES => -13,
        pal_abi.ERROR_EXIST => -17,
        pal_abi.ERROR_NOTDIR => -20,
        pal_abi.ERROR_ISDIR => -21,
        pal_abi.ERROR_INVALID => -22,
        pal_abi.ERROR_NOTTY => -25,
        pal_abi.ERROR_SPIPE => -29,
        pal_abi.ERROR_ROFS => -30,
        pal_abi.ERROR_PIPE => -32,
        pal_abi.ERROR_UNSUPPORTED => -38,
        pal_abi.ERROR_TIMEDOUT => -110,
        else => -5, // EIO
    };
    return @bitCast(code);
}

fn fillLinuxStatFromAbi(st: *[128]u8, abi_st: *const pal_abi.AbiStat) void {
    @memset(st, 0);
    const kind_bits: u32 = switch (abi_st.kind) {
        pal_abi.STAT_KIND_DIR => 0o040000,
        pal_abi.STAT_KIND_SYMLINK => 0o120000,
        pal_abi.STAT_KIND_CHAR => 0o020000,
        pal_abi.STAT_KIND_FIFO => 0o010000,
        pal_abi.STAT_KIND_SOCKET => 0o140000,
        else => 0o100000, // S_IFREG
    };
    const perms: u32 = if ((abi_st.mode & 0o7777) != 0) (abi_st.mode & 0o7777) else 0o644;
    std.mem.writeInt(u64, st[0..8], abi_st.dev, .little);
    std.mem.writeInt(u64, st[8..16], abi_st.ino, .little);
    std.mem.writeInt(u32, st[16..20], kind_bits | perms, .little);
    std.mem.writeInt(u32, st[20..24], @truncate(@max(abi_st.nlink, 1)), .little);
    std.mem.writeInt(u32, st[24..28], abi_st.uid, .little);
    std.mem.writeInt(u32, st[28..32], abi_st.gid, .little);
    std.mem.writeInt(i64, st[48..56], @intCast(abi_st.size), .little);
    std.mem.writeInt(i64, st[56..64], if (abi_st.blksize > 0) abi_st.blksize else 4096, .little);
    std.mem.writeInt(i64, st[64..72], abi_st.blocks, .little);
}

pub const PipeBuf = struct {
    used: bool = false,
    data: [4096]u8 = undefined,
    rpos: usize = 0,
    wpos: usize = 0,
    len: usize = 0,
    writers: u16 = 0,
    readers: u16 = 0,
};

const CachedBlock = struct {
    pc: u64 = 0,
    func: func_mod.SrkFunc = .{},
};

pub const ForkedChild = struct {
    pid: u32 = 0,
    exited: bool = false,
    exit_code: i32 = 0,
    mmu: sv48.AddressSpace,
    tlb_storage: []soft_tlb.SoftTlbEntry,
    tlb: soft_tlb.SoftTlb,
    cpu: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0),
    fds: [64]FdEntry = @splat(.{}),
    sig_handlers: [64]u64 = @splat(0),
    sig_mask: u64 = 0,
    cwd_buf: [256]u8 = @splat(0),
    cwd_len: usize = 1,
};

pub const LinuxGuest = struct {
    arena: *arena_mod.PalArena,
    phys: sv48.PhysAlloc,
    mmu: sv48.AddressSpace,
    tlb_storage: []soft_tlb.SoftTlbEntry,
    tlb: soft_tlb.SoftTlb,
    cpu: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0),
    blocks: arena_mod.PalVec(CachedBlock) = .{},
    block_l1: [65536]u32 = @splat(0), // O(1) direct-mapped cache: (pc >> 2) & 65535 -> index + 1
    jit_chain: []context_mod.JitChainEntry = &.{}, // Direct JIT-to-JIT tail-chaining table (16384 entries)
    pid: u32 = 1,
    ppid: u32 = 0,
    exited: bool = false,
    exit_code: i32 = 0,
    thread_state: ThreadState = .runnable,
    last_error: errors.VmError = .none,
    last_trap_pc: u64 = 0,
    last_trap_word: u32 = 0,
    pending_io: PendingIo = .{},
    abi: ?*const pal_abi.PalAbiTable = null,
    write_ctx: ?*anyopaque = null,
    write_fn: ?WriteCallback = null,
    read_ctx: ?*anyopaque = null,
    read_fn: ?ReadCallback = null,
    read_async_fn: ?ReadAsyncCallback = null,
    fds: [64]FdEntry = initFds(),
    pipes: [8]PipeBuf = @splat(.{}),
    eventfds: [8]struct { used: bool = false, counter: u64 = 0 } = @splat(.{}),
    memfds: [4]struct { used: bool = false, len: usize = 0, data: [16384]u8 = @splat(0) } = @splat(.{}),
    tty: TtyState = .{},
    cwd_buf: [256]u8 = initCwd(),
    cwd_len: usize = 1,
    exe_buf: [256]u8 = @splat(0),
    exe_len: usize = 0,
    sig_handlers: [64]u64 = @splat(0),
    sig_mask: u64 = 0,
    epoll_fds: [16]struct { used: bool = false, fd: u32 = 0, events: u32 = 0, data: u64 = 0 } = @splat(.{}),
    threads: [8]GuestThread = initThreads(),
    cur_tid_idx: usize = 0,
    next_tid: u32 = 2,
    forked_children: arena_mod.PalVec(*ForkedChild) = .{},
    next_child_pid: u32 = 2,
    wait_wstatus_va: u64 = 0,
    wait_target_pid: i32 = -1,
    jit_cache: ?*jit_code_cache.JitCodeCache = null,
    wasm_jit_compile_fn: ?despatch.WasmJitCompileFn = null,

    fn initThreads() [8]GuestThread {
        var t: [8]GuestThread = @splat(.{});
        t[0] = .{ .active = true, .tid = 1, .state = .runnable };
        return t;
    }

    fn initCwd() [256]u8 {
        var b: [256]u8 = @splat(0);
        b[0] = '/';
        return b;
    }

    fn initFds() [64]FdEntry {
        var fds: [64]FdEntry = @splat(.{});
        fds[0] = .{ .kind = .stdio, .host_fd = 0 };
        fds[1] = .{ .kind = .stdio, .host_fd = 1 };
        fds[2] = .{ .kind = .stdio, .host_fd = 2 };
        return fds;
    }

    fn allocFd(self: *LinuxGuest, min_fd: usize) ?usize {
        var i = min_fd;
        while (i < self.fds.len) : (i += 1) {
            if (self.fds[i].kind == .closed) return i;
        }
        return null;
    }

    fn readGuestCString(self: *LinuxGuest, va: u64, out: []u8) ?usize {
        if (va == 0) return null;
        var i: usize = 0;
        while (i < out.len) : (i += 1) {
            var ch: [1]u8 = undefined;
            if (self.mmu.copyOut(&self.phys, &self.tlb, va + i, &ch) != .none) return null;
            if (ch[0] == 0) return i;
            out[i] = ch[0];
        }
        return out.len;
    }

    pub fn writeToFd(self: *LinuxGuest, fd_num: u64, data: []const u8) isize {
        if (fd_num >= self.fds.len) return -9;
        const entry = &self.fds[@intCast(fd_num)];
        switch (entry.kind) {
            .closed, .pipe_read, .proc_version, .proc_maps, .pal_file, .epoll, .pal_socket, .inotify => return -9,
            .eventfd => {
                if (data.len < 8) return -22;
                const add_v = std.mem.readInt(u64, data[0..8], .little);
                self.eventfds[entry.pipe_idx].counter +|= add_v;
                return 8;
            },
            .memfd => {
                const mf = &self.memfds[entry.pipe_idx];
                const off: usize = @intCast(@min(entry.offset, mf.data.len));
                const n = @min(data.len, mf.data.len - off);
                if (n > 0) @memcpy(mf.data[off .. off + n], data[0..n]);
                entry.offset = off + n;
                if (off + n > mf.len) mf.len = off + n;
                return @intCast(n);
            },
            .dev_null, .dev_zero => return @intCast(data.len),
            .stdio => {
                if (self.write_fn) |wf| return wf(self.write_ctx, @truncate(entry.host_fd), data);
                return @intCast(data.len);
            },
            .pipe_write => {
                const p = &self.pipes[entry.pipe_idx];
                const avail = p.data.len - p.len;
                const n = @min(data.len, avail);
                for (0..n) |i| {
                    p.data[p.wpos] = data[i];
                    p.wpos = (p.wpos + 1) % p.data.len;
                }
                p.len += n;
                return @intCast(n);
            },
        }
    }

    fn readFromFd(self: *LinuxGuest, fd_num: u64, out: []u8) isize {
        if (fd_num >= self.fds.len) return -9;
        const entry = &self.fds[@intCast(fd_num)];
        switch (entry.kind) {
            .closed, .pipe_write, .epoll, .pal_socket, .inotify => return -9,
            .eventfd => {
                if (out.len < 8) return -22;
                const ef = &self.eventfds[entry.pipe_idx];
                if (ef.counter == 0) return -11; // EAGAIN
                std.mem.writeInt(u64, out[0..8], ef.counter, .little);
                ef.counter = 0;
                return 8;
            },
            .memfd => {
                const mf = &self.memfds[entry.pipe_idx];
                if (entry.offset >= mf.len) return 0;
                const off: usize = @intCast(entry.offset);
                const n = @min(out.len, mf.len - off);
                @memcpy(out[0..n], mf.data[off .. off + n]);
                entry.offset = off + n;
                return @intCast(n);
            },
            .dev_null => return 0,
            .dev_zero => {
                @memset(out, 0);
                return @intCast(out.len);
            },
            .proc_version => {
                const text = "Linux version 6.12.0-hourglass (mohabbat@srk) (zig 0.17.1)\n";
                if (entry.offset >= text.len) return 0;
                const rem = text[@intCast(entry.offset)..];
                const n = @min(rem.len, out.len);
                @memcpy(out[0..n], rem[0..n]);
                entry.offset += n;
                return @intCast(n);
            },
            .proc_maps => {
                const text = "00400000-00800000 r-xp 00000000 00:00 0 [image]\n";
                if (entry.offset >= text.len) return 0;
                const rem = text[@intCast(entry.offset)..];
                const n = @min(rem.len, out.len);
                @memcpy(out[0..n], rem[0..n]);
                entry.offset += n;
                return @intCast(n);
            },
            .stdio => {
                if (self.tty.is_tty and entry.host_fd == 0) {
                    if (self.tty.drainReady(out)) |n| return @intCast(n);
                    if (self.read_fn) |rf| {
                        while (true) {
                            var raw: [256]u8 = undefined;
                            const got = rf(self.read_ctx, 0, &raw);
                            if (got > 0) {
                                self.tty.processInput(raw[0..@intCast(got)]);
                                const echo = self.tty.takeEcho();
                                if (echo.len > 0) {
                                    if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                                }
                                if (self.tty.pending_sig != 0) {
                                    const sig = self.tty.pending_sig;
                                    self.tty.pending_sig = 0;
                                    _ = self.deliverSignal(sig);
                                    return -4; // EINTR
                                }
                                if (self.tty.drainReady(out)) |n| return @intCast(n);
                                continue;
                            }
                            return got;
                        }
                    }
                    return -11;
                }
                if (self.read_fn) |rf| return rf(self.read_ctx, @truncate(entry.host_fd), out);
                return 0;
            },
            .pal_file => return -9,
            .pipe_read => {
                const p = &self.pipes[entry.pipe_idx];
                const n = @min(out.len, p.len);
                for (0..n) |i| {
                    out[i] = p.data[p.rpos];
                    p.rpos = (p.rpos + 1) % p.data.len;
                }
                p.len -= n;
                return @intCast(n);
            },
        }
    }

    pub fn init(arena: *arena_mod.PalArena, phys_backing: arena_mod.BackingVtable, phys_bytes: usize) ?LinuxGuest {
        var phys = sv48.PhysAlloc.init(phys_backing, phys_bytes) orelse return null;
        const mmu = sv48.AddressSpace.init(&phys) orelse {
            phys.deinit();
            return null;
        };
        const tlb_storage = arena.allocSlice(soft_tlb.SoftTlbEntry, 1024) orelse {
            var m = mmu;
            m.deinit(arena, &phys, null);
            phys.deinit();
            return null;
        };
        const tlb = soft_tlb.SoftTlb.init(tlb_storage).?;
        const jit_chain: []context_mod.JitChainEntry = if (arena.allocSlice(context_mod.JitChainEntry, 16384)) |jc| blk: {
            @memset(jc, .{});
            break :blk jc;
        } else &.{};
        return .{
            .arena = arena,
            .phys = phys,
            .mmu = mmu,
            .tlb_storage = tlb_storage,
            .tlb = tlb,
            .jit_chain = jit_chain,
        };
    }

    pub fn deinit(self: *LinuxGuest) void {
        if (self.jit_chain.len > 0) self.arena.freeSlice(self.jit_chain);
        self.pending_io.exec_elf.deinit(self.arena);
        self.pending_io.exec_interp.deinit(self.arena);
        for (self.forked_children.items) |ch| {
            ch.mmu.deinit(self.arena, &self.phys, &ch.tlb);
            self.arena.freeSlice(ch.tlb_storage);
            self.arena.destroy(ch);
        }
        self.forked_children.deinit(self.arena);
        for (self.blocks.items) |*b| b.func.deinit(self.arena);
        self.blocks.deinit(self.arena);
        self.mmu.deinit(self.arena, &self.phys, &self.tlb);
        self.arena.freeSlice(self.tlb_storage);
        self.phys.deinit();
    }

    /// Maps the 4 KiB `[sigpage]` sigreturn trampoline at `SIGPAGE_VA`:
    ///   mov x8, #139 (SYS_rt_sigreturn)
    ///   svc #0
    fn mapSigPage(self: *LinuxGuest) void {
        if (!self.mmu.mapAnonRange(&self.phys, &self.tlb, SIGPAGE_VA, sv48.PAGE, sv48.PTE_R | sv48.PTE_W | sv48.PTE_X)) return;
        var tramp: [8]u8 = undefined;
        std.mem.writeInt(u32, tramp[0..4], 0xD280_1168, .little); // mov x8, #139
        std.mem.writeInt(u32, tramp[4..8], 0xD400_0001, .little); // svc #0
        _ = self.mmu.copyIn(&self.phys, &self.tlb, SIGPAGE_VA, &tramp);
    }

    /// Delivers `sig` to a registered guest user signal handler via `[sigpage]`,
    /// saving the full `cpu` register file onto the guest stack.
    pub fn deliverSignal(self: *LinuxGuest, sig: u32) bool {
        if (sig == 0 or sig >= 64) return false;
        const handler = self.sig_handlers[sig];
        if (handler == 1) return true; // SIG_IGN
        if (handler == 0) return false; // SIG_DFL
        const frame_size: u64 = @sizeOf(@TypeOf(self.cpu)); // 102 * 8 = 816 (16-byte aligned)
        const new_sp = (self.cpu[CpuSlots.SP] -% frame_size) & ~@as(u64, 15);
        const raw: [*]const u8 = @ptrCast(&self.cpu);
        if (self.mmu.copyIn(&self.phys, &self.tlb, new_sp, raw[0..frame_size]) != .none) return false;
        self.cpu[CpuSlots.SP] = new_sp;
        self.cpu[0] = sig;
        self.cpu[30] = SIGPAGE_VA; // LR -> rt_sigreturn trampoline
        self.cpu[CpuSlots.PC] = handler;
        return true;
    }

    /// Switches to the next runnable `CLONE_VM` guest thread, if any.
    fn switchToNextRunnableThread(self: *LinuxGuest) bool {
        self.threads[self.cur_tid_idx].cpu = self.cpu;
        self.threads[self.cur_tid_idx].state = self.thread_state;
        const n = self.threads.len;
        for (1..n + 1) |step_i| {
            const idx = (self.cur_tid_idx + step_i) % n;
            if (self.threads[idx].active and self.threads[idx].state == .runnable) {
                self.cur_tid_idx = idx;
                self.cpu = self.threads[idx].cpu;
                self.thread_state = .runnable;
                return true;
            }
        }
        return false;
    }

    fn wakeFutex(self: *LinuxGuest, uaddr: u64, max_wake: u32) u32 {
        var woken: u32 = 0;
        for (&self.threads) |*t| {
            if (t.active and t.state == .waiting_futex and t.futex_addr == uaddr) {
                t.state = .runnable;
                t.futex_addr = 0;
                t.cpu[0] = 0;
                woken += 1;
                if (woken >= max_wake) break;
            }
        }
        return woken;
    }

    fn formatIpv4Port(ip: [4]u8, port: u16, out: []u8) usize {
        var pos: usize = 0;
        for (ip, 0..) |oct, oi| {
            if (oi > 0 and pos < out.len) {
                out[pos] = '.';
                pos += 1;
            }
            pos += writeDecU16(oct, out[pos..]);
        }
        if (pos < out.len) {
            out[pos] = ':';
            pos += 1;
        }
        pos += writeDecU16(port, out[pos..]);
        return pos;
    }

    fn writeDecU16(val: u16, out: []u8) usize {
        var tmp: [5]u8 = undefined;
        var n: usize = 0;
        var v = val;
        if (v == 0) {
            if (out.len > 0) {
                out[0] = '0';
                return 1;
            }
            return 0;
        }
        while (v > 0) : (v /= 10) {
            tmp[n] = @as(u8, @intCast(v % 10)) + '0';
            n += 1;
        }
        const cp = @min(n, out.len);
        for (0..cp) |i| out[i] = tmp[n - 1 - i];
        return cp;
    }

    pub fn loadElf(
        self: *LinuxGuest,
        elf_bytes: []const u8,
        argv: []const []const u8,
        envp: []const []const u8,
    ) errors.VmError {
        return self.loadElfWithInterp(elf_bytes, null, argv, envp);
    }

    pub fn loadElfWithInterp(
        self: *LinuxGuest,
        elf_bytes: []const u8,
        interp_bytes: ?[]const u8,
        argv: []const []const u8,
        envp: []const []const u8,
    ) errors.VmError {
        const lres = elf_loader.loadElf64(&self.mmu, &self.phys, &self.tlb, elf_bytes, 0);
        if (lres.isErr()) return lres.err;
        var entry_pc = lres.ok.entry;
        var interp_base: u64 = 0;
        if (interp_bytes) |ib| {
            const ires = elf_loader.loadElf64(&self.mmu, &self.phys, &self.tlb, ib, elf_loader.INTERP_BASE);
            if (ires.isErr()) return ires.err;
            interp_base = ires.ok.load_bias;
            entry_pc = ires.ok.entry;
        }
        if (argv.len > 0) {
            const cp = @min(argv[0].len, self.exe_buf.len);
            @memcpy(self.exe_buf[0..cp], argv[0][0..cp]);
            self.exe_len = cp;
        }
        const sp_res = elf_loader.setupInitialStack(&self.mmu, &self.phys, &self.tlb, &lres.ok, interp_base, argv, envp, @splat(0x42));
        if (sp_res.isErr()) return sp_res.err;
        self.mapSigPage();
        @memset(&self.cpu, 0);
        self.cpu[CpuSlots.SP] = sp_res.ok;
        self.cpu[CpuSlots.PC] = entry_pc;
        self.exited = false;
        self.exit_code = 0;
        self.thread_state = .runnable;
        self.threads = initThreads();
        self.cur_tid_idx = 0;
        self.threads[0].cpu = self.cpu;
        return .none;
    }

    fn tlbFillCallback(ctx: ?*anyopaque, va: u64, access: soft_tlb.AccessKind) ?u64 {
        const self: *LinuxGuest = @ptrCast(@alignCast(ctx.?));
        return self.mmu.resolveFault(&self.phys, &self.tlb, va, access);
    }

    fn svcCallback(ctx: ?*anyopaque, _: u16, _: []const u64, _: *u64) despatch.HostCallOutcome {
        const self: *LinuxGuest = @ptrCast(@alignCast(ctx.?));
        self.handleSyscall();
        if (self.thread_state == .waiting_io or self.thread_state == .waiting_child) return .suspend_fiber;
        return .completed;
    }

    /// Harvests a completed async `Overlapped` operation and transitions the
    /// guest thread back to `.runnable`. Never blocks.
    pub fn pollPendingIo(self: *LinuxGuest) bool {
        if (self.thread_state != .waiting_io) return true;
        const flags = @atomicLoad(u32, &self.pending_io.ov.flags, .acquire);
        if ((flags & pal_abi.FLAG_COMPLETED) == 0) return false;

        const err = self.pending_io.ov.@"error";
        const ext = self.pending_io.ov.result_ext;
        const cont = ext;
        switch (self.pending_io.kind) {
            .openat => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    const slot = self.pending_io.fd_slot;
                    self.fds[slot] = .{
                        .kind = .pal_file,
                        .host_fd = ext,
                        .flags = self.pending_io.flags,
                        .offset = 0,
                    };
                    if (self.abi) |a| {
                        if (self.pending_io.guest_len > 0) {
                            self.pending_io.ov = .{};
                            self.pending_io.kind = .openat_stat;
                            self.pending_io.stat_buf = .{};
                            a.path_stat(&self.pending_io.ov, &self.pending_io.io_buf, self.pending_io.guest_len, 0, @ptrCast(&self.pending_io.stat_buf), @sizeOf(pal_abi.AbiStat));
                            return self.pollPendingIo();
                        }
                    }
                    self.cpu[0] = slot;
                }
            },
            .openat_stat => {
                const slot = self.pending_io.fd_slot;
                if (err == 0) {
                    self.fds[slot].stat_dev = self.pending_io.stat_buf.dev;
                    self.fds[slot].stat_ino = self.pending_io.stat_buf.ino;
                    self.fds[slot].stat_size = self.pending_io.stat_buf.size;
                    self.fds[slot].stat_mode = self.pending_io.stat_buf.mode;
                    self.fds[slot].stat_kind = self.pending_io.stat_buf.kind;
                }
                self.cpu[0] = slot;
            },
            .read => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    const n: usize = @intCast(@min(cont, self.pending_io.guest_len));
                    if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, self.pending_io.io_buf[0..n]) != .none) {
                        self.cpu[0] = EFAULT;
                    } else {
                        self.fds[self.pending_io.fd_slot].offset += n;
                        self.cpu[0] = n;
                    }
                }
            },
            .tty_read => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else if (cont == 0) {
                    self.cpu[0] = 0; // EOF
                } else if (!self.tty.is_tty) {
                    const n: usize = @intCast(@min(cont, self.pending_io.guest_len));
                    if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, self.pending_io.io_buf[0..n]) != .none) {
                        self.cpu[0] = EFAULT;
                    } else {
                        self.cpu[0] = n;
                    }
                } else {
                    const got: usize = @intCast(@min(cont, 256));
                    self.tty.processInput(self.pending_io.io_buf[0..got]);
                    const echo = self.tty.takeEcho();
                    if (echo.len > 0) {
                        if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                    }
                    if (self.tty.pending_sig != 0) {
                        const sig = self.tty.pending_sig;
                        self.tty.pending_sig = 0;
                        _ = self.deliverSignal(sig);
                        self.cpu[0] = @bitCast(@as(i64, -4)); // EINTR
                    } else {
                        var out_tmp: [4096]u8 = undefined;
                        const cap = @min(self.pending_io.guest_len, out_tmp.len);
                        if (self.tty.drainReady(out_tmp[0..cap])) |n| {
                            if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, out_tmp[0..n]) != .none) {
                                self.cpu[0] = EFAULT;
                            } else {
                                self.cpu[0] = n;
                            }
                        } else if (self.read_async_fn) |raf| {
                            // Canonical line still incomplete: park another async Overlapped read (zero busy-wait).
                            self.pending_io.ov = .{};
                            if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..256])) {
                                return self.pollPendingIo();
                            }
                            self.cpu[0] = 0;
                        } else {
                            self.cpu[0] = 0;
                        }
                    }
                }
            },
            .tty_poll => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else if (cont == 0) {
                    // EOF on stdin: mark POLLIN/HUP or readfds bit 0 or epoll event ready
                    if (self.pending_io.guest_len == 0) {
                        var rev_b: [2]u8 = undefined;
                        std.mem.writeInt(i16, &rev_b, 0x11, .little); // POLLIN | POLLHUP
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va + 6, &rev_b);
                    } else if (self.pending_io.guest_len == 2) {
                        var ev_b: [16]u8 = @splat(0);
                        std.mem.writeInt(u32, ev_b[0..4], 0x11, .little);
                        std.mem.writeInt(u64, ev_b[8..16], self.pending_io.mmap_va, .little);
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &ev_b);
                    } else if (self.pending_io.guest_buf_va != 0) {
                        var mask_b: [8]u8 = @splat(0);
                        mask_b[0] = 1;
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &mask_b);
                    }
                    self.tty.pending_eof = true;
                    self.cpu[0] = 1;
                } else {
                    const got: usize = @intCast(@min(cont, 256));
                    if (self.tty.is_tty) {
                        self.tty.processInput(self.pending_io.io_buf[0..got]);
                        const echo = self.tty.takeEcho();
                        if (echo.len > 0) {
                            if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                        }
                        if (self.tty.pending_sig != 0) {
                            const sig = self.tty.pending_sig;
                            self.tty.pending_sig = 0;
                            _ = self.deliverSignal(sig);
                            self.cpu[0] = @bitCast(@as(i64, -4)); // EINTR
                        } else if (self.tty.ready_len > 0 or self.tty.pending_eof) {
                            if (self.pending_io.guest_len == 0) {
                                var rev_b: [2]u8 = undefined;
                                std.mem.writeInt(i16, &rev_b, 1, .little); // POLLIN
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va + 6, &rev_b);
                            } else if (self.pending_io.guest_len == 2) {
                                var ev_b: [16]u8 = @splat(0);
                                std.mem.writeInt(u32, ev_b[0..4], 1, .little);
                                std.mem.writeInt(u64, ev_b[8..16], self.pending_io.mmap_va, .little);
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &ev_b);
                            } else if (self.pending_io.guest_buf_va != 0) {
                                var mask_b: [8]u8 = @splat(0);
                                mask_b[0] = 1;
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &mask_b);
                            }
                            self.cpu[0] = 1;
                        } else if (self.read_async_fn) |raf| {
                            self.pending_io.ov = .{};
                            if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..256])) {
                                return self.pollPendingIo();
                            }
                            self.cpu[0] = 0;
                        } else {
                            self.cpu[0] = 0;
                        }
                    } else {
                        for (self.pending_io.io_buf[0..got]) |b| self.tty.pushReady(b);
                        if (self.pending_io.guest_len == 0) {
                            var rev_b: [2]u8 = undefined;
                            std.mem.writeInt(i16, &rev_b, 1, .little);
                            _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va + 6, &rev_b);
                        } else if (self.pending_io.guest_len == 2) {
                            var ev_b: [16]u8 = @splat(0);
                            std.mem.writeInt(u32, ev_b[0..4], 1, .little);
                            std.mem.writeInt(u64, ev_b[8..16], self.pending_io.mmap_va, .little);
                            _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &ev_b);
                        } else if (self.pending_io.guest_buf_va != 0) {
                            var mask_b: [8]u8 = @splat(0);
                            mask_b[0] = 1;
                            _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &mask_b);
                        }
                        self.cpu[0] = 1;
                    }
                }
            },
            .write => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    self.fds[self.pending_io.fd_slot].offset += cont;
                    self.cpu[0] = cont;
                }
            },
            .stat => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    var st: [128]u8 = undefined;
                    fillLinuxStatFromAbi(&st, &self.pending_io.stat_buf);
                    self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, &st) == .none) 0 else EFAULT;
                }
            },
            .timer, .status_only => {
                self.cpu[0] = if (err != 0) palErrToLinux(err) else 0;
            },
            .readlink => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    const n: usize = @intCast(@min(cont, self.pending_io.guest_len));
                    if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va, self.pending_io.io_buf[0..n]) != .none) {
                        self.cpu[0] = EFAULT;
                    } else {
                        self.cpu[0] = n;
                    }
                }
            },
            .getdents => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    // Convert PAL `[kind:u8][name...][0]` dir_read entries into Linux `struct linux_dirent64`:
                    //   u64 d_ino (0), i64 d_off (8), u16 d_reclen (16), u8 d_type (18), char d_name[] (19)
                    const raw_n: usize = @intCast(@min(cont, self.pending_io.io_buf.len));
                    const raw = self.pending_io.io_buf[0..raw_n];
                    var out_off: usize = 0;
                    var pos: usize = 0;
                    var idx: u64 = 1;
                    while (pos < raw.len) {
                        const nul = std.mem.indexOfScalarPos(u8, raw, pos, 0) orelse raw.len;
                        var entry_slice = raw[pos..nul];
                        pos = if (nul < raw.len) nul + 1 else raw.len;
                        if (entry_slice.len == 0) continue;
                        var d_type: u8 = 0; // DT_UNKNOWN
                        if (entry_slice[0] <= 7) {
                            d_type = switch (entry_slice[0]) {
                                pal_abi.STAT_KIND_FILE => 8, // DT_REG
                                pal_abi.STAT_KIND_DIR => 4, // DT_DIR
                                pal_abi.STAT_KIND_SYMLINK => 10, // DT_LNK
                                else => 0,
                            };
                            entry_slice = entry_slice[1..];
                        }
                        if (entry_slice.len == 0) continue;
                        const name = entry_slice;
                        const reclen = std.mem.alignForward(usize, 19 + name.len + 1, 8);
                        if (out_off + reclen > self.pending_io.guest_len or reclen > 512) break;
                        var ent: [512]u8 = @splat(0);
                        std.mem.writeInt(u64, ent[0..8], idx, .little);
                        std.mem.writeInt(i64, ent[8..16], @intCast(out_off + reclen), .little);
                        std.mem.writeInt(u16, ent[16..18], @intCast(reclen), .little);
                        ent[18] = d_type;
                        @memcpy(ent[19 .. 19 + name.len], name);
                        ent[19 + name.len] = 0;
                        if (self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.guest_buf_va + out_off, ent[0..reclen]) != .none) {
                            self.cpu[0] = EFAULT;
                            break;
                        }
                        out_off += reclen;
                        idx += 1;
                    }
                    if (self.cpu[0] != EFAULT) self.cpu[0] = out_off;
                }
            },
            .net_open => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    self.fds[self.pending_io.fd_slot].host_fd = ext;
                    self.cpu[0] = 0;
                }
            },
            .net_accept => {
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    const nfd = self.allocFd(3) orelse {
                        if (self.abi) |a| a.handle_close(ext);
                        self.cpu[0] = EMFILE;
                        self.pending_io.kind = .none;
                        self.thread_state = .runnable;
                        return true;
                    };
                    self.fds[nfd] = .{ .kind = .pal_socket, .host_fd = ext };
                    self.cpu[0] = nfd;
                }
            },
            .exec_open => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOENT;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    self.pending_io.exec_file_h = ext;
                    self.pending_io.exec_elf.items.len = 0;
                    self.pending_io.exec_interp.items.len = 0;
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .exec_read;
                    a.read(&self.pending_io.ov, ext, &self.pending_io.io_buf, self.pending_io.io_buf.len);
                    return self.pollPendingIo();
                }
            },
            .exec_read => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOENT;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                const n: usize = @intCast(@min(cont, self.pending_io.io_buf.len));
                if (err != 0) {
                    a.handle_close(self.pending_io.exec_file_h);
                    self.cpu[0] = palErrToLinux(err);
                } else if (n > 0) {
                    _ = self.pending_io.exec_elf.appendSlice(self.arena, self.pending_io.io_buf[0..n]);
                    self.pending_io.ov = .{};
                    a.read(&self.pending_io.ov, self.pending_io.exec_file_h, &self.pending_io.io_buf, self.pending_io.io_buf.len);
                    return self.pollPendingIo();
                } else {
                    a.handle_close(self.pending_io.exec_file_h);
                    if (elf_loader.extractInterpPath(self.pending_io.exec_elf.items)) |ipath| {
                        const cp = @min(ipath.len, self.pending_io.io_buf2.len);
                        @memcpy(self.pending_io.io_buf2[0..cp], ipath[0..cp]);
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .exec_interp_open;
                        a.path_open(&self.pending_io.ov, &self.pending_io.io_buf2, cp, 0);
                        return self.pollPendingIo();
                    } else {
                        self.finishExecve();
                    }
                }
            },
            .exec_interp_open => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOENT;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    self.pending_io.exec_file_h = ext;
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .exec_interp_read;
                    a.read(&self.pending_io.ov, ext, &self.pending_io.io_buf, self.pending_io.io_buf.len);
                    return self.pollPendingIo();
                }
            },
            .exec_interp_read => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOENT;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                const n: usize = @intCast(@min(cont, self.pending_io.io_buf.len));
                if (err != 0) {
                    a.handle_close(self.pending_io.exec_file_h);
                    self.cpu[0] = palErrToLinux(err);
                } else if (n > 0) {
                    _ = self.pending_io.exec_interp.appendSlice(self.arena, self.pending_io.io_buf[0..n]);
                    self.pending_io.ov = .{};
                    a.read(&self.pending_io.ov, self.pending_io.exec_file_h, &self.pending_io.io_buf, self.pending_io.io_buf.len);
                    return self.pollPendingIo();
                } else {
                    a.handle_close(self.pending_io.exec_file_h);
                    self.finishExecve();
                }
            },
            .mmap_seek => {
                const a = self.abi orelse {
                    self.cpu[0] = EBADF;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                if (err != 0) {
                    self.cpu[0] = palErrToLinux(err);
                } else {
                    const chunk = @min(self.pending_io.guest_len - self.pending_io.mmap_done, self.pending_io.io_buf.len);
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .mmap_read;
                    a.read(&self.pending_io.ov, self.fds[self.pending_io.fd_slot].host_fd, &self.pending_io.io_buf, chunk);
                    return self.pollPendingIo();
                }
            },
            .mmap_read => {
                const a = self.abi orelse {
                    self.cpu[0] = self.pending_io.mmap_va;
                    self.pending_io.kind = .none;
                    self.thread_state = .runnable;
                    return true;
                };
                const n: usize = if (err == 0) @intCast(@min(cont, self.pending_io.io_buf.len)) else 0;
                if (n > 0) {
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, self.pending_io.mmap_va + self.pending_io.mmap_done, self.pending_io.io_buf[0..n]);
                    self.pending_io.mmap_done += n;
                    if (self.pending_io.mmap_done < self.pending_io.guest_len) {
                        const chunk = @min(self.pending_io.guest_len - self.pending_io.mmap_done, self.pending_io.io_buf.len);
                        self.pending_io.ov = .{};
                        a.read(&self.pending_io.ov, self.fds[self.pending_io.fd_slot].host_fd, &self.pending_io.io_buf, chunk);
                        return self.pollPendingIo();
                    }
                }
                self.mmu.protectRange(&self.phys, &self.tlb, self.pending_io.mmap_va, self.pending_io.guest_len, self.pending_io.mmap_prot);
                if ((self.pending_io.mmap_prot & sv48.PTE_X) != 0) {
                    self.invalidateBlockRange(self.pending_io.mmap_va, self.pending_io.guest_len);
                }
                self.cpu[0] = self.pending_io.mmap_va;
            },
            .none => {},
        }
        self.pending_io.kind = .none;
        self.thread_state = .runnable;
        return true;
    }

    fn captureGuestStrArray(self: *LinuxGuest, arr_va: u64, out: []u8) usize {
        if (arr_va == 0) return 0;
        var pos: usize = 0;
        var idx: usize = 0;
        while (idx < 64) : (idx += 1) {
            var ptr_b: [8]u8 = undefined;
            if (self.mmu.copyOut(&self.phys, &self.tlb, arr_va + idx * 8, &ptr_b) != .none) break;
            const s_va = std.mem.readInt(u64, &ptr_b, .little);
            if (s_va == 0) break;
            var tmp: [256]u8 = undefined;
            const slen = self.readGuestCString(s_va, &tmp) orelse break;
            if (pos + slen + 1 > out.len) break;
            @memcpy(out[pos .. pos + slen], tmp[0..slen]);
            out[pos + slen] = 0;
            pos += slen + 1;
        }
        return pos;
    }

    fn splitNulStrings(raw: []const u8, out: [][]const u8) usize {
        var n: usize = 0;
        var pos: usize = 0;
        while (pos < raw.len and n < out.len) {
            const nul = std.mem.indexOfScalarPos(u8, raw, pos, 0) orelse raw.len;
            out[n] = raw[pos..nul];
            n += 1;
            pos = if (nul < raw.len) nul + 1 else raw.len;
        }
        return n;
    }

    fn finishExecve(self: *LinuxGuest) void {
        const new_mmu = sv48.AddressSpace.init(&self.phys) orelse {
            self.cpu[0] = ENOMEM;
            return;
        };
        for (self.blocks.items) |*b| b.func.deinit(self.arena);
        self.blocks.items.len = 0;
        @memset(&self.block_l1, 0);
        self.mmu.deinit(self.arena, &self.phys, &self.tlb);
        self.mmu = new_mmu;
        var argv_buf: [64][]const u8 = undefined;
        var envp_buf: [256][]const u8 = undefined;
        var argc = splitNulStrings(self.pending_io.exec_args[0..self.pending_io.exec_args_len], &argv_buf);
        if (argc == 0) {
            argv_buf[0] = self.pending_io.exec_prog[0..self.pending_io.exec_prog_len];
            argc = 1;
        }
        const envc = splitNulStrings(self.pending_io.exec_env[0..self.pending_io.exec_env_len], &envp_buf);
        const interp: ?[]const u8 = if (self.pending_io.exec_interp.items.len > 0) self.pending_io.exec_interp.items else null;
        if (self.loadElfWithInterp(self.pending_io.exec_elf.items, interp, argv_buf[0..argc], envp_buf[0..envc]) != .none) {
            self.exited = true;
            self.exit_code = 127;
        }
    }

    fn handleSyscall(self: *LinuxGuest) void {
        const nr = self.cpu[8];
        const a0 = self.cpu[0];
        const a1 = self.cpu[1];
        const a2 = self.cpu[2];
        const a3 = self.cpu[3];
        const a4 = self.cpu[4];
        const a5 = self.cpu[5];

        switch (nr) {
            SYS_exit => {
                const cur = &self.threads[self.cur_tid_idx];
                if (cur.clear_child_tid != 0) {
                    const zero4 = [_]u8{ 0, 0, 0, 0 };
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, cur.clear_child_tid, &zero4);
                    _ = self.wakeFutex(cur.clear_child_tid, 1);
                }
                cur.active = false;
                cur.state = .exited;
                self.thread_state = .exited;
                if (!self.switchToNextRunnableThread()) {
                    self.exit_code = @bitCast(@as(u32, @truncate(a0)));
                    self.exited = true;
                }
            },
            SYS_exit_group => {
                self.exit_code = @bitCast(@as(u32, @truncate(a0)));
                self.exited = true;
                self.thread_state = .exited;
            },
            SYS_write => {
                if (a0 < self.fds.len and (self.fds[@intCast(a0)].kind == .pal_file or self.fds[@intCast(a0)].kind == .pal_socket)) {
                    const a = self.abi orelse {
                        self.cpu[0] = EBADF;
                        return;
                    };
                    const chunk: usize = @intCast(@min(a2, self.pending_io.io_buf.len));
                    if (chunk > 0 and self.mmu.copyOut(&self.phys, &self.tlb, a1, self.pending_io.io_buf[0..chunk]) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .write;
                    self.pending_io.fd_slot = @intCast(a0);
                    self.thread_state = .waiting_io;
                    a.write(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, chunk);
                    _ = self.pollPendingIo();
                    return;
                }
                const len: usize = @intCast(@min(a2, 65536));
                var tmp: [4096]u8 = undefined;
                var written: usize = 0;
                while (written < len) {
                    const chunk = @min(len - written, tmp.len);
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + written, tmp[0..chunk]) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    const r = self.writeToFd(a0, tmp[0..chunk]);
                    if (r < 0) {
                        self.cpu[0] = @bitCast(@as(i64, r));
                        return;
                    }
                    written += @intCast(r);
                    if (@as(usize, @intCast(r)) < chunk) break;
                }
                self.cpu[0] = written;
            },
            SYS_writev => {
                const iov_cnt: usize = @intCast(@min(a2, 16));
                if (a0 < self.fds.len and (self.fds[@intCast(a0)].kind == .pal_file or self.fds[@intCast(a0)].kind == .pal_socket)) {
                    const a = self.abi orelse {
                        self.cpu[0] = EBADF;
                        return;
                    };
                    var total: usize = 0;
                    for (0..iov_cnt) |vi| {
                        var iov: [16]u8 = undefined;
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + vi * 16, &iov) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        const base = std.mem.readInt(u64, iov[0..8], .little);
                        const vlen: usize = @intCast(@min(std.mem.readInt(u64, iov[8..16], .little), self.pending_io.io_buf.len - total));
                        if (vlen > 0) {
                            if (self.mmu.copyOut(&self.phys, &self.tlb, base, self.pending_io.io_buf[total .. total + vlen]) != .none) {
                                self.cpu[0] = EFAULT;
                                return;
                            }
                            total += vlen;
                        }
                        if (total >= self.pending_io.io_buf.len) break;
                    }
                    if (total == 0) {
                        self.cpu[0] = 0;
                        return;
                    }
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .write;
                    self.pending_io.fd_slot = @intCast(a0);
                    self.thread_state = .waiting_io;
                    a.write(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, total);
                    _ = self.pollPendingIo();
                    return;
                }
                var total: usize = 0;
                var tmp: [1024]u8 = undefined;
                for (0..iov_cnt) |vi| {
                    var iov: [16]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + vi * 16, &iov) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    const base = std.mem.readInt(u64, iov[0..8], .little);
                    const vlen: usize = @intCast(@min(std.mem.readInt(u64, iov[8..16], .little), 65536));
                    var off: usize = 0;
                    while (off < vlen) {
                        const chunk = @min(vlen - off, tmp.len);
                        if (self.mmu.copyOut(&self.phys, &self.tlb, base + off, tmp[0..chunk]) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        const r = self.writeToFd(a0, tmp[0..chunk]);
                        if (r < 0) {
                            self.cpu[0] = @bitCast(@as(i64, r));
                            return;
                        }
                        off += @intCast(r);
                        total += @intCast(r);
                        if (@as(usize, @intCast(r)) < chunk) break;
                    }
                }
                self.cpu[0] = total;
            },
            SYS_read => {
                if (a0 < self.fds.len and (self.fds[@intCast(a0)].kind == .pal_file or self.fds[@intCast(a0)].kind == .pal_socket)) {
                    const a = self.abi orelse {
                        self.cpu[0] = EBADF;
                        return;
                    };
                    const chunk: usize = @intCast(@min(a2, self.pending_io.io_buf.len));
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .read;
                    self.pending_io.fd_slot = @intCast(a0);
                    self.pending_io.guest_buf_va = a1;
                    self.pending_io.guest_len = chunk;
                    self.thread_state = .waiting_io;
                    a.read(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, chunk);
                    _ = self.pollPendingIo();
                    return;
                }
                if (a0 < self.fds.len and self.fds[@intCast(a0)].kind == .stdio and self.fds[@intCast(a0)].host_fd == 0 and (self.tty.is_tty or (self.fds[@intCast(a0)].flags & 0o4000) == 0)) {
                    if (self.read_async_fn) |raf| {
                        if (self.tty.is_tty) {
                            var tmp: [4096]u8 = undefined;
                            const cap: usize = @intCast(@min(a2, tmp.len));
                            if (self.tty.drainReady(tmp[0..cap])) |n| {
                                if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, a1, tmp[0..n]) != .none) {
                                    self.cpu[0] = EFAULT;
                                    return;
                                }
                                self.cpu[0] = n;
                                return;
                            }
                        }
                        const read_cap: usize = if (self.tty.is_tty) 256 else @intCast(@min(a2, self.pending_io.io_buf.len));
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .tty_read;
                        self.pending_io.fd_slot = @intCast(a0);
                        self.pending_io.guest_buf_va = a1;
                        self.pending_io.guest_len = @intCast(@min(a2, self.pending_io.io_buf.len));
                        self.thread_state = .waiting_io;
                        if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..read_cap])) {
                            _ = self.pollPendingIo();
                            return;
                        }
                        self.pending_io.kind = .none;
                        self.thread_state = .runnable;
                    }
                }
                const len: usize = @intCast(@min(a2, 65536));
                var tmp: [4096]u8 = undefined;
                const chunk = @min(len, tmp.len);
                const r = self.readFromFd(a0, tmp[0..chunk]);
                if (r < 0) {
                    self.cpu[0] = @bitCast(@as(i64, r));
                    return;
                }
                const n: usize = @intCast(r);
                if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, a1, tmp[0..n]) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                self.cpu[0] = n;
            },
            SYS_readv => {
                const iov_cnt: usize = @intCast(@min(a2, 16));
                if (a0 < self.fds.len and (self.fds[@intCast(a0)].kind == .pal_file or self.fds[@intCast(a0)].kind == .pal_socket)) {
                    const a = self.abi orelse {
                        self.cpu[0] = EBADF;
                        return;
                    };
                    var first_base: u64 = 0;
                    var first_len: usize = 0;
                    for (0..iov_cnt) |vi| {
                        var iov: [16]u8 = undefined;
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + vi * 16, &iov) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        const base = std.mem.readInt(u64, iov[0..8], .little);
                        const vlen: usize = @intCast(@min(std.mem.readInt(u64, iov[8..16], .little), self.pending_io.io_buf.len));
                        if (vlen > 0) {
                            first_base = base;
                            first_len = vlen;
                            break;
                        }
                    }
                    if (first_len == 0) {
                        self.cpu[0] = 0;
                        return;
                    }
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .read;
                    self.pending_io.fd_slot = @intCast(a0);
                    self.pending_io.guest_buf_va = first_base;
                    self.pending_io.guest_len = first_len;
                    self.thread_state = .waiting_io;
                    a.read(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, first_len);
                    _ = self.pollPendingIo();
                    return;
                }
                if (a0 < self.fds.len and self.fds[@intCast(a0)].kind == .stdio and self.fds[@intCast(a0)].host_fd == 0 and (self.tty.is_tty or (self.fds[@intCast(a0)].flags & 0o4000) == 0)) {
                    if (self.read_async_fn) |raf| {
                        // Locate the first non-empty iovec to receive blocking TTY/pipe input.
                        var first_base: u64 = 0;
                        var first_len: usize = 0;
                        for (0..iov_cnt) |vi| {
                            var iov: [16]u8 = undefined;
                            if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + vi * 16, &iov) != .none) {
                                self.cpu[0] = EFAULT;
                                return;
                            }
                            const base = std.mem.readInt(u64, iov[0..8], .little);
                            const vlen: usize = @intCast(@min(std.mem.readInt(u64, iov[8..16], .little), self.pending_io.io_buf.len));
                            if (vlen > 0) {
                                first_base = base;
                                first_len = vlen;
                                break;
                            }
                        }
                        if (first_len == 0) {
                            self.cpu[0] = 0;
                            return;
                        }
                        if (self.tty.is_tty) {
                            var tmp: [4096]u8 = undefined;
                            const cap: usize = @min(first_len, tmp.len);
                            if (self.tty.drainReady(tmp[0..cap])) |n| {
                                if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, first_base, tmp[0..n]) != .none) {
                                    self.cpu[0] = EFAULT;
                                    return;
                                }
                                self.cpu[0] = n;
                                return;
                            }
                        }
                        const read_cap: usize = if (self.tty.is_tty) 256 else first_len;
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .tty_read;
                        self.pending_io.fd_slot = @intCast(a0);
                        self.pending_io.guest_buf_va = first_base;
                        self.pending_io.guest_len = first_len;
                        self.thread_state = .waiting_io;
                        if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..read_cap])) {
                            _ = self.pollPendingIo();
                            return;
                        }
                        self.pending_io.kind = .none;
                        self.thread_state = .runnable;
                    }
                }
                var total: usize = 0;
                var tmp: [1024]u8 = undefined;
                for (0..iov_cnt) |vi| {
                    var iov: [16]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + vi * 16, &iov) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    const base = std.mem.readInt(u64, iov[0..8], .little);
                    const vlen: usize = @intCast(@min(std.mem.readInt(u64, iov[8..16], .little), 65536));
                    var off: usize = 0;
                    while (off < vlen) {
                        const chunk = @min(vlen - off, tmp.len);
                        const r = self.readFromFd(a0, tmp[0..chunk]);
                        if (r < 0) {
                            self.cpu[0] = if (total > 0) total else @bitCast(@as(i64, r));
                            return;
                        }
                        const n: usize = @intCast(r);
                        if (n > 0 and self.mmu.copyIn(&self.phys, &self.tlb, base + off, tmp[0..n]) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        off += n;
                        total += n;
                        if (n < chunk) {
                            self.cpu[0] = total;
                            return;
                        }
                    }
                }
                self.cpu[0] = total;
            },
            SYS_lseek => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const entry = &self.fds[@intCast(a0)];
                switch (entry.kind) {
                    .dev_null, .dev_zero => self.cpu[0] = 0,
                    .pal_file, .proc_version, .proc_maps => {
                        const off: i64 = @bitCast(a1);
                        const base: i64 = switch (a2) {
                            0 => 0,
                            1 => @intCast(entry.offset),
                            2 => @intCast(entry.stat_size),
                            else => {
                                self.cpu[0] = EINVAL;
                                return;
                            },
                        };
                        const next = base + off;
                        if (next < 0) {
                            self.cpu[0] = EINVAL;
                            return;
                        }
                        entry.offset = @intCast(next);
                        self.cpu[0] = entry.offset;
                    },
                    else => self.cpu[0] = ESPIPE,
                }
            },
            SYS_fstat => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const entry = self.fds[@intCast(a0)];
                var st: [128]u8 = @splat(0);
                if (entry.kind == .pal_file and (entry.stat_ino != 0 or entry.stat_dev != 0)) {
                    const kind_bits: u32 = switch (entry.stat_kind) {
                        pal_abi.STAT_KIND_DIR => 0o040000,
                        pal_abi.STAT_KIND_SYMLINK => 0o120000,
                        pal_abi.STAT_KIND_CHAR => 0o020000,
                        pal_abi.STAT_KIND_FIFO => 0o010000,
                        pal_abi.STAT_KIND_SOCKET => 0o140000,
                        else => 0o100000,
                    };
                    const perms: u32 = if ((entry.stat_mode & 0o7777) != 0) (entry.stat_mode & 0o7777) else 0o644;
                    std.mem.writeInt(u64, st[0..8], entry.stat_dev, .little);
                    std.mem.writeInt(u64, st[8..16], entry.stat_ino, .little);
                    std.mem.writeInt(u32, st[16..20], kind_bits | perms, .little);
                    std.mem.writeInt(u32, st[20..24], 1, .little);
                    std.mem.writeInt(u32, st[24..28], 1000, .little);
                    std.mem.writeInt(u32, st[28..32], 1000, .little);
                    std.mem.writeInt(i64, st[48..56], @intCast(entry.stat_size), .little);
                    std.mem.writeInt(i64, st[56..64], 4096, .little);
                } else {
                    const mode: u32 = switch (entry.kind) {
                        .pipe_read, .pipe_write => 0o010666, // S_IFIFO
                        .pal_file, .proc_version, .proc_maps => 0o100644, // S_IFREG
                        else => 0o020666, // S_IFCHR
                    };
                    std.mem.writeInt(u64, st[0..8], 1, .little); // st_dev
                    std.mem.writeInt(u64, st[8..16], if (entry.host_fd != 0) entry.host_fd else a0 + 1, .little); // st_ino
                    std.mem.writeInt(u32, st[16..20], mode, .little);
                    std.mem.writeInt(u32, st[20..24], 1, .little);
                    std.mem.writeInt(u32, st[24..28], 1000, .little);
                    std.mem.writeInt(u32, st[28..32], 1000, .little);
                    std.mem.writeInt(i64, st[56..64], 4096, .little);
                }
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a1, &st) == .none) 0 else EFAULT;
            },
            SYS_newfstatat => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOENT;
                    return;
                };
                var plen: usize = 0;
                while (plen < 256) : (plen += 1) {
                    var ch: [1]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + plen, &ch) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    if (ch[0] == 0) break;
                    self.pending_io.io_buf[plen] = ch[0];
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .stat;
                self.pending_io.guest_buf_va = a2;
                self.pending_io.stat_buf = .{};
                self.thread_state = .waiting_io;
                const nofollow: u32 = if ((a3 & 0x100) != 0) pal_abi.PATH_STAT_FLAG_NOFOLLOW else 0;
                a.path_stat(&self.pending_io.ov, &self.pending_io.io_buf, plen, nofollow, @ptrCast(&self.pending_io.stat_buf), @sizeOf(pal_abi.AbiStat));
                _ = self.pollPendingIo();
            },
            SYS_faccessat, SYS_faccessat2 => {
                self.cpu[0] = ENOENT;
            },
            SYS_openat => {
                var pbuf: [256]u8 = @splat(0);
                var plen: usize = 0;
                while (plen < pbuf.len) : (plen += 1) {
                    var ch: [1]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + plen, &ch) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    if (ch[0] == 0) break;
                    pbuf[plen] = ch[0];
                }
                const path = pbuf[0..plen];
                if (std.mem.eql(u8, path, "/dev/null") or std.mem.eql(u8, path, "/dev/zero")) {
                    const fd = self.allocFd(3) orelse {
                        self.cpu[0] = EMFILE;
                        return;
                    };
                    self.fds[fd] = .{ .kind = if (std.mem.eql(u8, path, "/dev/null")) .dev_null else .dev_zero };
                    self.cpu[0] = fd;
                } else if (std.mem.eql(u8, path, "/proc/version")) {
                    const fd = self.allocFd(3) orelse {
                        self.cpu[0] = EMFILE;
                        return;
                    };
                    self.fds[fd] = .{ .kind = .proc_version };
                    self.cpu[0] = fd;
                } else if (std.mem.eql(u8, path, "/proc/self/maps")) {
                    const fd = self.allocFd(3) orelse {
                        self.cpu[0] = EMFILE;
                        return;
                    };
                    self.fds[fd] = .{ .kind = .proc_maps };
                    self.cpu[0] = fd;
                } else if (self.abi) |a| {
                    const fd = self.allocFd(3) orelse {
                        self.cpu[0] = EMFILE;
                        return;
                    };
                    // Translate Linux aarch64 open(2) flags to Rusticated PAL open flags.
                    var pal_flags: u32 = @truncate(a2 & 3); // O_RDONLY/O_WRONLY/O_RDWR
                    if ((a2 & 0x40) != 0) pal_flags |= pal_abi.OPEN_FLAG_CREATE;
                    if ((a2 & 0x80) != 0) pal_flags |= pal_abi.OPEN_FLAG_EXCL;
                    if ((a2 & 0x200) != 0) pal_flags |= pal_abi.OPEN_FLAG_TRUNC;
                    if ((a2 & 0x400) != 0) pal_flags |= pal_abi.OPEN_FLAG_APPEND;
                    if ((a2 & 0x4000) != 0) pal_flags |= pal_abi.OPEN_FLAG_DIRECTORY; // Linux aarch64 O_DIRECTORY
                    @memcpy(self.pending_io.io_buf[0..plen], path);
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .openat;
                    self.pending_io.fd_slot = @intCast(fd);
                    self.pending_io.flags = @truncate(a2);
                    self.pending_io.guest_len = plen;
                    self.thread_state = .waiting_io;
                    a.path_open(&self.pending_io.ov, &self.pending_io.io_buf, plen, pal_flags);
                    _ = self.pollPendingIo();
                } else {
                    self.cpu[0] = ENOENT;
                }
            },
            SYS_pipe2 => {
                var pidx: ?u16 = null;
                for (self.pipes, 0..) |p, pi| {
                    if (!p.used) {
                        pidx = @intCast(pi);
                        break;
                    }
                }
                const p_i = pidx orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                const rfd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[rfd] = .{ .kind = .pipe_read, .pipe_idx = p_i };
                const wfd = self.allocFd(rfd + 1) orelse {
                    self.fds[rfd] = .{};
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[wfd] = .{ .kind = .pipe_write, .pipe_idx = p_i };
                self.pipes[p_i] = .{ .used = true, .readers = 1, .writers = 1 };
                var out: [8]u8 = undefined;
                std.mem.writeInt(u32, out[0..4], @intCast(rfd), .little);
                std.mem.writeInt(u32, out[4..8], @intCast(wfd), .little);
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, &out) == .none) 0 else EFAULT;
            },
            SYS_dup => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const nfd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[nfd] = self.fds[@intCast(a0)];
                self.cpu[0] = nfd;
            },
            SYS_dup3 => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed or a1 >= self.fds.len or a0 == a1) {
                    self.cpu[0] = EINVAL;
                    return;
                }
                self.fds[@intCast(a1)] = self.fds[@intCast(a0)];
                self.cpu[0] = a1;
            },
            SYS_fcntl => {
                // a0=fd, a1=cmd, a2=arg
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const cmd: u32 = @truncate(a1);
                switch (cmd) {
                    0, 1030 => { // F_DUPFD, F_DUPFD_CLOEXEC
                        const min_fd: usize = @intCast(@min(a2, self.fds.len - 1));
                        const nfd = self.allocFd(min_fd) orelse {
                            self.cpu[0] = EMFILE;
                            return;
                        };
                        self.fds[nfd] = self.fds[@intCast(a0)];
                        self.cpu[0] = nfd;
                    },
                    1, 2 => self.cpu[0] = 0, // F_GETFD, F_SETFD
                    3 => self.cpu[0] = self.fds[@intCast(a0)].flags, // F_GETFL
                    4 => { // F_SETFL
                        self.fds[@intCast(a0)].flags = @truncate(a2);
                        self.cpu[0] = 0;
                    },
                    else => self.cpu[0] = 0,
                }
            },
            SYS_sched_yield, SYS_set_robust_list, SYS_madvise, SYS_sigaltstack, SYS_prctl, SYS_setpgid, SYS_setsid => {
                self.cpu[0] = 0;
            },
            SYS_sched_getaffinity => {
                // Report 1 online CPU (bit 0 set).
                if (a1 < 8 or a2 == 0) {
                    self.cpu[0] = EINVAL;
                    return;
                }
                var mask: [8]u8 = @splat(0);
                mask[0] = 1;
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, &mask) == .none) 8 else EFAULT;
            },
            SYS_getrusage => {
                var ru: [144]u8 = @splat(0);
                self.cpu[0] = if (a1 == 0 or self.mmu.copyIn(&self.phys, &self.tlb, a1, &ru) == .none) 0 else EFAULT;
            },
            SYS_times => {
                var tm: [32]u8 = @splat(0);
                if (a0 != 0 and self.mmu.copyIn(&self.phys, &self.tlb, a0, &tm) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                self.cpu[0] = 0;
            },
            SYS_statfs, SYS_fstatfs => {
                var sf: [120]u8 = @splat(0);
                std.mem.writeInt(i64, sf[0..8], 0x01021994, .little); // TMPFS_MAGIC
                std.mem.writeInt(i64, sf[8..16], 4096, .little); // f_bsize
                std.mem.writeInt(u64, sf[16..24], self.phys.totalBytes() / 4096, .little); // f_blocks
                std.mem.writeInt(u64, sf[24..32], self.phys.freeBytes() / 4096, .little); // f_bfree
                std.mem.writeInt(u64, sf[32..40], self.phys.freeBytes() / 4096, .little); // f_bavail
                std.mem.writeInt(i64, sf[64..72], 255, .little); // f_namelen
                std.mem.writeInt(i64, sf[72..80], 4096, .little); // f_frsize
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a1, &sf) == .none) 0 else EFAULT;
            },
            SYS_statx => {
                // a0=dirfd, a1=pathname, a2=flags, a3=mask, a4=statxbuf
                var sx: [256]u8 = @splat(0);
                std.mem.writeInt(u32, sx[0..4], 0x7FF, .little); // STATX_BASIC_STATS
                std.mem.writeInt(u32, sx[4..8], 4096, .little); // stx_blksize
                std.mem.writeInt(u32, sx[16..20], 1, .little); // stx_nlink
                std.mem.writeInt(u16, sx[28..30], 0o100644, .little); // stx_mode
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a4, &sx) == .none) 0 else EFAULT;
            },
            SYS_getpgid, SYS_getsid => self.cpu[0] = 1,
            SYS_umask => self.cpu[0] = 0o022,
            SYS_personality => self.cpu[0] = 0,
            SYS_ioctl => {
                // a0=fd, a1=req, a2=arg
                const req: u32 = @truncate(a1);
                const is_tty = self.tty.is_tty and a0 < self.fds.len and
                    (self.fds[@intCast(a0)].kind == .stdio or (self.fds[@intCast(a0)].kind == .pal_file and self.fds[@intCast(a0)].host_fd < 3));
                switch (req) {
                    0x5401 => { // TCGETS
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, &self.tty.termios) == .none) 0 else EFAULT;
                    },
                    0x5402, 0x5403, 0x5404 => { // TCSETS, TCSETSW, TCSETSF
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a2, &self.tty.termios) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        if (self.fds[@intCast(a0)].kind == .pal_file) {
                            if (self.abi) |a| {
                                a.tty_set_mode(self.fds[@intCast(a0)].host_fd, if (self.tty.isCanonical()) 0 else 1);
                            }
                        }
                        self.cpu[0] = 0;
                    },
                    0x540B => { // TCFLSH (TCIFLUSH=0, TCOFLUSH=1, TCIOFLUSH=2)
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        if (a2 == 0 or a2 == 2) {
                            self.tty.edit_len = 0;
                            self.tty.ready_len = 0;
                        }
                        self.cpu[0] = 0;
                    },
                    0x540F => { // TIOCGPGRP
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        var pg: [4]u8 = undefined;
                        std.mem.writeInt(i32, &pg, self.tty.fg_pgid, .little);
                        self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, &pg) == .none) 0 else EFAULT;
                    },
                    0x5410 => { // TIOCSPGRP
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        var pg: [4]u8 = undefined;
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a2, &pg) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        self.tty.fg_pgid = std.mem.readInt(i32, &pg, .little);
                        self.cpu[0] = 0;
                    },
                    0x5413 => { // TIOCGWINSZ
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        if (self.fds[@intCast(a0)].kind == .pal_file) {
                            if (self.abi) |a| {
                                const sz = a.tty_get_size(self.fds[@intCast(a0)].host_fd);
                                const rows: u16 = @truncate(sz & 0xFFFF);
                                const cols: u16 = @truncate((sz >> 16) & 0xFFFF);
                                if (rows > 0) self.tty.rows = rows;
                                if (cols > 0) self.tty.cols = cols;
                            }
                        }
                        var ws: [8]u8 = @splat(0);
                        std.mem.writeInt(u16, ws[0..2], self.tty.rows, .little);
                        std.mem.writeInt(u16, ws[2..4], self.tty.cols, .little);
                        self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, &ws) == .none) 0 else EFAULT;
                    },
                    0x5414 => { // TIOCSWINSZ
                        if (!is_tty) {
                            self.cpu[0] = ENOTTY;
                            return;
                        }
                        var ws: [8]u8 = undefined;
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a2, &ws) != .none) {
                            self.cpu[0] = EFAULT;
                            return;
                        }
                        self.tty.rows = std.mem.readInt(u16, ws[0..2], .little);
                        self.tty.cols = std.mem.readInt(u16, ws[2..4], .little);
                        self.cpu[0] = 0;
                    },
                    0x5451, 0x5421 => self.cpu[0] = 0, // FIOCLEX, FIONBIO
                    0x541B => { // FIONREAD
                        var n_avail: u32 = 0;
                        if (a0 < self.fds.len) {
                            const fe = self.fds[@intCast(a0)];
                            if (fe.kind == .pipe_read) {
                                n_avail = @intCast(self.pipes[fe.pipe_idx].len);
                            } else if (fe.kind == .stdio and self.tty.is_tty) {
                                n_avail = @intCast(self.tty.ready_len);
                            }
                        }
                        var nb: [4]u8 = undefined;
                        std.mem.writeInt(u32, &nb, n_avail, .little);
                        self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, &nb) == .none) 0 else EFAULT;
                    },
                    else => self.cpu[0] = ENOTTY,
                }
            },
            SYS_eventfd2 => {
                var eidx: ?u16 = null;
                for (self.eventfds, 0..) |ef, ei| {
                    if (!ef.used) {
                        eidx = @intCast(ei);
                        break;
                    }
                }
                const slot = eidx orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                const fd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.eventfds[slot] = .{ .used = true, .counter = a0 };
                self.fds[fd] = .{ .kind = .eventfd, .pipe_idx = slot, .flags = @truncate(a1) };
                self.cpu[0] = fd;
            },
            SYS_inotify_init1 => {
                const fd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[fd] = .{ .kind = .inotify, .flags = @truncate(a0) };
                self.cpu[0] = fd;
            },
            SYS_inotify_add_watch => self.cpu[0] = 1,
            SYS_inotify_rm_watch => self.cpu[0] = 0,
            SYS_memfd_create => {
                var midx: ?u16 = null;
                for (self.memfds, 0..) |mf, mi| {
                    if (!mf.used) {
                        midx = @intCast(mi);
                        break;
                    }
                }
                const slot = midx orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                const fd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.memfds[slot] = .{ .used = true, .len = 0 };
                self.fds[fd] = .{ .kind = .memfd, .pipe_idx = slot, .flags = @truncate(a1) };
                self.cpu[0] = fd;
            },
            SYS_socketpair => {
                // a3 = int sv[2]: allocate a pipe pair as a simple bidirectional fd pair.
                var pidx: ?u16 = null;
                for (self.pipes, 0..) |p, pi| {
                    if (!p.used) {
                        pidx = @intCast(pi);
                        break;
                    }
                }
                const p_i = pidx orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                const fd0 = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[fd0] = .{ .kind = .pipe_read, .pipe_idx = p_i };
                const fd1 = self.allocFd(fd0 + 1) orelse {
                    self.fds[fd0] = .{};
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[fd1] = .{ .kind = .pipe_write, .pipe_idx = p_i };
                self.pipes[p_i] = .{ .used = true, .readers = 1, .writers = 1 };
                var out: [8]u8 = undefined;
                std.mem.writeInt(u32, out[0..4], @intCast(fd0), .little);
                std.mem.writeInt(u32, out[4..8], @intCast(fd1), .little);
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a3, &out) == .none) 0 else EFAULT;
            },
            SYS_flock, SYS_fallocate, SYS_fchdir, SYS_fchmod, SYS_fchmodat, SYS_fchownat, SYS_fsync, SYS_fdatasync, SYS_utimensat, SYS_msync, SYS_mincore, SYS_setrlimit, SYS_sched_setaffinity, SYS_tkill => {
                self.cpu[0] = 0;
            },
            SYS_rt_sigpending => {
                var zero8: [8]u8 = @splat(0);
                self.cpu[0] = if (a0 == 0 or self.mmu.copyIn(&self.phys, &self.tlb, a0, &zero8) == .none) 0 else EFAULT;
            },
            SYS_clock_gettime, SYS_gettimeofday => {
                var ts: [16]u8 = @splat(0);
                if (self.abi) |a| {
                    const ns = a.get_time();
                    std.mem.writeInt(i64, ts[0..8], @intCast(ns / 1_000_000_000), .little);
                    std.mem.writeInt(i64, ts[8..16], @intCast(if (nr == SYS_gettimeofday) (ns % 1_000_000_000) / 1000 else (ns % 1_000_000_000)), .little);
                }
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a1, &ts) == .none) 0 else EFAULT;
            },
            SYS_nanosleep => {
                const a = self.abi orelse {
                    self.cpu[0] = 0;
                    return;
                };
                var req: [16]u8 = undefined;
                if (self.mmu.copyOut(&self.phys, &self.tlb, a0, &req) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                const sec = std.mem.readInt(i64, req[0..8], .little);
                const nsec = std.mem.readInt(i64, req[8..16], .little);
                const ms: u32 = if (sec < 0 or nsec < 0) 0 else @intCast(@min(@as(u64, @intCast(sec)) * 1000 + @as(u64, @intCast(nsec)) / 1_000_000, 60_000));
                self.pending_io.ov = .{};
                self.pending_io.kind = .timer;
                self.thread_state = .waiting_io;
                a.timer_set(&self.pending_io.ov, ms);
                _ = self.pollPendingIo();
            },
            SYS_futex => {
                // a0=uaddr, a1=op, a2=val
                const op = a1 & 0x7F; // mask FUTEX_PRIVATE_FLAG (128)
                if (op == 0) { // FUTEX_WAIT
                    var cur_b: [4]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a0, &cur_b) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    const cur = std.mem.readInt(u32, &cur_b, .little);
                    if (cur != @as(u32, @truncate(a2))) {
                        self.cpu[0] = EAGAIN;
                    } else {
                        self.threads[self.cur_tid_idx].futex_addr = a0;
                        self.thread_state = .waiting_futex;
                        if (!self.switchToNextRunnableThread()) {
                            // Single runnable thread left: avoid deadlock by returning 0.
                            self.threads[self.cur_tid_idx].futex_addr = 0;
                            self.thread_state = .runnable;
                            self.cpu[0] = 0;
                        }
                    }
                } else if (op == 1) { // FUTEX_WAKE
                    self.cpu[0] = self.wakeFutex(a0, @truncate(a2));
                } else {
                    self.cpu[0] = 0;
                }
            },
            SYS_clone, SYS_clone3 => {
                var flags: u64 = a0;
                var stack: u64 = a1;
                var parent_tid_va: u64 = a2;
                var tls: u64 = a3;
                var child_tid_va: u64 = a4;
                if (nr == SYS_clone3) {
                    var cl: [64]u8 = @splat(0);
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a0, &cl) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    flags = std.mem.readInt(u64, cl[0..8], .little);
                    child_tid_va = std.mem.readInt(u64, cl[16..24], .little);
                    parent_tid_va = std.mem.readInt(u64, cl[24..32], .little);
                    const stack_base = std.mem.readInt(u64, cl[40..48], .little);
                    const stack_size = std.mem.readInt(u64, cl[48..56], .little);
                    stack = stack_base +% stack_size;
                    tls = std.mem.readInt(u64, cl[56..64], .little);
                }
                if ((flags & CLONE_VM) != 0) {
                    // Spawn a cooperative CLONE_VM thread sharing `mmu` and `fds`.
                    var slot_opt: ?usize = null;
                    for (self.threads, 0..) |t, ti| {
                        if (!t.active) {
                            slot_opt = ti;
                            break;
                        }
                    }
                    const slot = slot_opt orelse {
                        self.cpu[0] = ENOMEM;
                        return;
                    };
                    const tid = self.next_tid;
                    self.next_tid += 1;
                    var child_cpu = self.cpu;
                    child_cpu[0] = 0;
                    if (stack != 0) child_cpu[CpuSlots.SP] = stack;
                    if ((flags & CLONE_SETTLS) != 0) child_cpu[CpuSlots.TPIDR_EL0] = tls;
                    self.threads[slot] = .{
                        .active = true,
                        .tid = tid,
                        .state = .runnable,
                        .clear_child_tid = if ((flags & CLONE_CHILD_CLEARTID) != 0) child_tid_va else 0,
                        .cpu = child_cpu,
                    };
                    var tid_b: [4]u8 = undefined;
                    std.mem.writeInt(u32, &tid_b, tid, .little);
                    if ((flags & CLONE_PARENT_SETTID) != 0 and parent_tid_va != 0) {
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, parent_tid_va, &tid_b);
                    }
                    if ((flags & CLONE_CHILD_SETTID) != 0 and child_tid_va != 0) {
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, child_tid_va, &tid_b);
                    }
                    self.cpu[0] = tid;
                } else {
                    // POSIX fork via Sv48Mmu COW clone!
                    const child_mmu = self.mmu.cloneCow(&self.phys, &self.tlb) orelse {
                        self.cpu[0] = ENOMEM;
                        return;
                    };
                    const ch_tlb_storage = self.arena.allocSlice(soft_tlb.SoftTlbEntry, 256) orelse {
                        var m = child_mmu;
                        m.deinit(self.arena, &self.phys, null);
                        self.cpu[0] = ENOMEM;
                        return;
                    };
                    const ch = self.arena.create(ForkedChild) orelse {
                        var m = child_mmu;
                        m.deinit(self.arena, &self.phys, null);
                        self.arena.freeSlice(ch_tlb_storage);
                        self.cpu[0] = ENOMEM;
                        return;
                    };
                    const cpid = self.next_child_pid;
                    self.next_child_pid += 1;
                    var child_cpu = self.cpu;
                    child_cpu[0] = 0;
                    if (stack != 0) child_cpu[CpuSlots.SP] = stack;
                    ch.* = .{
                        .pid = cpid,
                        .mmu = child_mmu,
                        .tlb_storage = ch_tlb_storage,
                        .tlb = soft_tlb.SoftTlb.init(ch_tlb_storage).?,
                        .cpu = child_cpu,
                        .fds = self.fds,
                        .sig_handlers = self.sig_handlers,
                        .sig_mask = self.sig_mask,
                        .cwd_buf = self.cwd_buf,
                        .cwd_len = self.cwd_len,
                    };
                    if (!self.forked_children.append(self.arena, ch)) {
                        ch.mmu.deinit(self.arena, &self.phys, &ch.tlb);
                        self.arena.freeSlice(ch.tlb_storage);
                        self.arena.destroy(ch);
                        self.cpu[0] = ENOMEM;
                        return;
                    }
                    self.cpu[0] = cpid;
                }
            },
            SYS_wait4 => {
                // a0=pid, a1=wstatus_va, a2=options (WNOHANG=1)
                const target_pid: i32 = @bitCast(@as(u32, @truncate(a0)));
                const wnohang = (a2 & 1) != 0;
                if (self.forked_children.items.len == 0) {
                    self.cpu[0] = ECHILD;
                    return;
                }
                if (self.tryReapChild(target_pid, a1)) return;
                if (wnohang) {
                    self.cpu[0] = 0;
                } else {
                    self.wait_target_pid = target_pid;
                    self.wait_wstatus_va = a1;
                    self.thread_state = .waiting_child;
                }
            },
            SYS_execve => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                var pbuf: [256]u8 = undefined;
                const plen = self.readGuestCString(a0, &pbuf) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                @memcpy(self.pending_io.exec_prog[0..plen], pbuf[0..plen]);
                self.pending_io.exec_prog_len = plen;
                self.pending_io.exec_args_len = self.captureGuestStrArray(a1, &self.pending_io.exec_args);
                self.pending_io.exec_env_len = self.captureGuestStrArray(a2, &self.pending_io.exec_env);
                self.pending_io.ov = .{};
                self.pending_io.kind = .exec_open;
                self.thread_state = .waiting_io;
                a.path_open(&self.pending_io.ov, &self.pending_io.exec_prog, plen, 0);
                _ = self.pollPendingIo();
            },
            SYS_socket => {
                // a0=domain (AF_INET=2, AF_INET6=10, AF_UNIX=1), a1=type
                const domain: u32 = @truncate(a0);
                if (domain != 2 and domain != 10 and domain != 1) {
                    self.cpu[0] = EAFNOSUPPORT;
                    return;
                }
                const fd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[fd] = .{ .kind = .pal_socket, .flags = @truncate(a1) };
                self.cpu[0] = fd;
            },
            SYS_bind => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                var sa: [16]u8 = @splat(0);
                const cp = @min(@as(usize, @intCast(a2)), sa.len);
                if (cp < 8 or self.mmu.copyOut(&self.phys, &self.tlb, a1, sa[0..cp]) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                const port = std.mem.readInt(u16, sa[2..4], .big);
                const ip = [4]u8{ sa[4], sa[5], sa[6], sa[7] };
                const e = &self.fds[@intCast(a0)];
                e.sock_port = port;
                e.sock_addr_len = @intCast(formatIpv4Port(ip, port, &e.sock_addr));
                self.cpu[0] = 0;
            },
            SYS_listen => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = 0;
                    return;
                };
                const e = &self.fds[@intCast(a0)];
                const len = e.sock_addr_len;
                @memcpy(self.pending_io.io_buf[0..len], e.sock_addr[0..len]);
                self.pending_io.ov = .{};
                self.pending_io.kind = .net_open;
                self.pending_io.fd_slot = @intCast(a0);
                self.thread_state = .waiting_io;
                // mode=1 => TCP listen
                a.net_open(&self.pending_io.ov, &self.pending_io.io_buf, len, 1, 0);
                _ = self.pollPendingIo();
            },
            SYS_connect => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                var sa: [16]u8 = @splat(0);
                const cp = @min(@as(usize, @intCast(a2)), sa.len);
                if (cp < 8 or self.mmu.copyOut(&self.phys, &self.tlb, a1, sa[0..cp]) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                const port = std.mem.readInt(u16, sa[2..4], .big);
                const ip = [4]u8{ sa[4], sa[5], sa[6], sa[7] };
                const len = formatIpv4Port(ip, port, &self.pending_io.io_buf);
                self.pending_io.ov = .{};
                self.pending_io.kind = .net_open;
                self.pending_io.fd_slot = @intCast(a0);
                self.thread_state = .waiting_io;
                // mode=0 => TCP connect
                a.net_open(&self.pending_io.ov, &self.pending_io.io_buf, len, 0, 0);
                _ = self.pollPendingIo();
            },
            SYS_accept, SYS_accept4 => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                self.pending_io.ov = .{};
                self.pending_io.kind = .net_accept;
                self.pending_io.fd_slot = @intCast(a0);
                self.thread_state = .waiting_io;
                a.net_accept(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd);
                _ = self.pollPendingIo();
            },
            SYS_sendto => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                const chunk: usize = @intCast(@min(a2, self.pending_io.io_buf.len));
                if (chunk > 0 and self.mmu.copyOut(&self.phys, &self.tlb, a1, self.pending_io.io_buf[0..chunk]) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                self.pending_io.ov = .{};
                self.pending_io.kind = .write;
                self.pending_io.fd_slot = @intCast(a0);
                self.thread_state = .waiting_io;
                a.write(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, chunk);
                _ = self.pollPendingIo();
            },
            SYS_recvfrom => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                const cap: usize = @intCast(@min(a2, self.pending_io.io_buf.len));
                self.pending_io.ov = .{};
                self.pending_io.kind = .read;
                self.pending_io.fd_slot = @intCast(a0);
                self.pending_io.guest_buf_va = a1;
                self.pending_io.guest_len = cap;
                self.thread_state = .waiting_io;
                a.read(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, cap);
                _ = self.pollPendingIo();
            },
            SYS_setsockopt, SYS_getsockopt, SYS_shutdown => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                } else {
                    self.cpu[0] = 0;
                }
            },
            SYS_getsockname, SYS_getpeername => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_socket) {
                    self.cpu[0] = ENOTSOCK;
                    return;
                }
                var sa: [16]u8 = @splat(0);
                std.mem.writeInt(u16, sa[0..2], 2, .little); // AF_INET
                std.mem.writeInt(u16, sa[2..4], self.fds[@intCast(a0)].sock_port, .big);
                sa[4] = 127;
                sa[7] = 1;
                _ = self.mmu.copyIn(&self.phys, &self.tlb, a1, &sa);
                if (a2 != 0) {
                    var sz: [4]u8 = undefined;
                    std.mem.writeInt(u32, &sz, 16, .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a2, &sz);
                }
                self.cpu[0] = 0;
            },
            SYS_mkdirat => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                var pbuf: [256]u8 = undefined;
                const plen = self.readGuestCString(a1, &pbuf) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                @memcpy(self.pending_io.io_buf[0..plen], pbuf[0..plen]);
                self.pending_io.ov = .{};
                self.pending_io.kind = .status_only;
                self.thread_state = .waiting_io;
                a.path_mkdir(&self.pending_io.ov, &self.pending_io.io_buf, plen, @truncate(a2));
                _ = self.pollPendingIo();
            },
            SYS_unlinkat => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                var pbuf: [256]u8 = undefined;
                const plen = self.readGuestCString(a1, &pbuf) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                @memcpy(self.pending_io.io_buf[0..plen], pbuf[0..plen]);
                self.pending_io.ov = .{};
                self.pending_io.kind = .status_only;
                self.thread_state = .waiting_io;
                // AT_REMOVEDIR = 0x200
                const flags: u32 = if ((a2 & 0x200) != 0) 1 else 0;
                a.path_remove(&self.pending_io.ov, &self.pending_io.io_buf, plen, flags);
                _ = self.pollPendingIo();
            },
            SYS_renameat, SYS_renameat2 => {
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                var old_b: [256]u8 = undefined;
                var new_b: [256]u8 = undefined;
                const old_len = self.readGuestCString(a1, &old_b) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                const new_len = self.readGuestCString(a3, &new_b) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                @memcpy(self.pending_io.io_buf[0..old_len], old_b[0..old_len]);
                @memcpy(self.pending_io.io_buf2[0..new_len], new_b[0..new_len]);
                self.pending_io.ov = .{};
                self.pending_io.kind = .status_only;
                self.thread_state = .waiting_io;
                a.path_rename(&self.pending_io.ov, &self.pending_io.io_buf, old_len, &self.pending_io.io_buf2, new_len);
                _ = self.pollPendingIo();
            },
            SYS_ftruncate => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_file) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = ENOSYS;
                    return;
                };
                self.pending_io.ov = .{};
                self.pending_io.kind = .status_only;
                self.thread_state = .waiting_io;
                a.handle_truncate(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, @bitCast(a1));
                _ = self.pollPendingIo();
            },
            SYS_chdir => {
                var pbuf: [256]u8 = undefined;
                const plen = self.readGuestCString(a0, &pbuf) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                if (plen == 0) {
                    self.cpu[0] = ENOENT;
                    return;
                }
                const cp = @min(plen, self.cwd_buf.len - 1);
                @memcpy(self.cwd_buf[0..cp], pbuf[0..cp]);
                self.cwd_buf[cp] = 0;
                self.cwd_len = cp;
                self.cpu[0] = 0;
            },
            SYS_getdents64 => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind != .pal_file) {
                    self.cpu[0] = EBADF;
                    return;
                }
                const a = self.abi orelse {
                    self.cpu[0] = 0;
                    return;
                };
                self.pending_io.ov = .{};
                self.pending_io.kind = .getdents;
                self.pending_io.fd_slot = @intCast(a0);
                self.pending_io.guest_buf_va = a1;
                self.pending_io.guest_len = @intCast(a2);
                self.thread_state = .waiting_io;
                // Cap raw dir_read bytes so every `[kind][name][0]` entry fits in `guest_len`
                // after expanding to 8-byte aligned `struct linux_dirent64` (~24+ bytes each).
                const raw_cap = @min(self.pending_io.io_buf.len, @max(@as(usize, 64), @as(usize, @intCast(a2)) / 6));
                a.dir_read(&self.pending_io.ov, self.fds[@intCast(a0)].host_fd, &self.pending_io.io_buf, raw_cap);
                _ = self.pollPendingIo();
            },
            SYS_readlinkat => {
                var pbuf: [256]u8 = undefined;
                const plen = self.readGuestCString(a1, &pbuf) orelse {
                    self.cpu[0] = EFAULT;
                    return;
                };
                const path = pbuf[0..plen];
                if (std.mem.eql(u8, path, "/proc/self/exe")) {
                    const exe = if (self.exe_len > 0) self.exe_buf[0..self.exe_len] else "/app";
                    const n = @min(exe.len, @as(usize, @intCast(a3)));
                    self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a2, exe[0..n]) == .none) n else EFAULT;
                } else if (self.abi) |a| {
                    const cap = @min(@as(usize, @intCast(a3)), self.pending_io.io_buf.len);
                    @memcpy(self.pending_io.io_buf2[0..plen], path);
                    self.pending_io.ov = .{};
                    self.pending_io.kind = .readlink;
                    self.pending_io.guest_buf_va = a2;
                    self.pending_io.guest_len = cap;
                    self.thread_state = .waiting_io;
                    a.path_readlink(&self.pending_io.ov, &self.pending_io.io_buf2, plen, &self.pending_io.io_buf, cap);
                    _ = self.pollPendingIo();
                } else {
                    self.cpu[0] = ENOENT;
                }
            },
            SYS_pselect6 => {
                // a0=nfds, a1=readfds, a2=writefds, a3=exceptfds, a4=timeout_ts
                const nfds: usize = @intCast(@min(a0, 64));
                var rmask: u64 = 0;
                var wmask: u64 = 0;
                if (a1 != 0) {
                    var b: [8]u8 = @splat(0);
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1, &b) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    rmask = std.mem.readInt(u64, &b, .little);
                }
                if (a2 != 0) {
                    var b: [8]u8 = @splat(0);
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a2, &b) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    wmask = std.mem.readInt(u64, &b, .little);
                }
                var out_r: u64 = 0;
                var out_w: u64 = 0;
                var ready: u64 = 0;
                var wait_stdin = false;
                for (0..nfds) |fd_i| {
                    const bit: u64 = @as(u64, 1) << @as(u6, @intCast(fd_i));
                    if (fd_i >= self.fds.len) continue;
                    const e = self.fds[fd_i];
                    if ((rmask & bit) != 0) {
                        if (e.kind == .stdio and e.host_fd == 0) {
                            if (self.tty.ready_len == 0 and !self.tty.pending_eof) {
                                if (self.read_fn) |rf| {
                                    var raw: [256]u8 = undefined;
                                    const got = rf(self.read_ctx, 0, &raw);
                                    if (got > 0) {
                                        if (self.tty.is_tty) {
                                            self.tty.processInput(raw[0..@intCast(got)]);
                                            const echo = self.tty.takeEcho();
                                            if (echo.len > 0) {
                                                if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                                            }
                                        } else {
                                            for (raw[0..@intCast(got)]) |ch| self.tty.pushReady(ch);
                                        }
                                    } else if (got == 0) {
                                        self.tty.pending_eof = true;
                                    }
                                }
                            }
                            if (self.tty.ready_len > 0 or self.tty.pending_eof) {
                                out_r |= bit;
                                ready += 1;
                            } else {
                                wait_stdin = true;
                            }
                        } else if (e.kind == .pipe_read) {
                            const p = &self.pipes[e.pipe_idx];
                            if (p.len > 0 or p.writers == 0) {
                                out_r |= bit;
                                ready += 1;
                            }
                        } else if (e.kind != .closed) {
                            out_r |= bit;
                            ready += 1;
                        }
                    }
                    if ((wmask & bit) != 0 and e.kind != .closed) {
                        out_w |= bit;
                        ready += 1;
                    }
                }
                if (ready == 0 and wait_stdin) {
                    var has_timeout = false;
                    var is_zero_timeout = false;
                    if (a4 != 0) {
                        var ts: [16]u8 = @splat(0);
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a4, &ts) == .none) {
                            has_timeout = true;
                            const sec = std.mem.readInt(i64, ts[0..8], .little);
                            const nsec = std.mem.readInt(i64, ts[8..16], .little);
                            is_zero_timeout = (sec == 0 and nsec == 0);
                        }
                    }
                    if (!has_timeout or !is_zero_timeout) {
                        if (self.read_async_fn) |raf| {
                            if (a1 != 0) {
                                var zb: [8]u8 = @splat(0);
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, a1, &zb);
                            }
                            if (a2 != 0) {
                                var zb: [8]u8 = @splat(0);
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, a2, &zb);
                            }
                            if (a3 != 0) {
                                var zb: [8]u8 = @splat(0);
                                _ = self.mmu.copyIn(&self.phys, &self.tlb, a3, &zb);
                            }
                            self.pending_io.ov = .{};
                            self.pending_io.kind = .tty_poll;
                            self.pending_io.guest_buf_va = a1;
                            self.pending_io.guest_len = 1; // 1 => pselect6 readfds
                            self.thread_state = .waiting_io;
                            if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..256])) {
                                _ = self.pollPendingIo();
                                return;
                            }
                            self.pending_io.kind = .none;
                            self.thread_state = .runnable;
                        }
                    }
                }
                if (a1 != 0) {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, out_r, .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a1, &b);
                }
                if (a2 != 0) {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, out_w, .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a2, &b);
                }
                if (a3 != 0) {
                    var zb: [8]u8 = @splat(0);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a3, &zb);
                }
                self.cpu[0] = ready;
            },
            SYS_ppoll => {
                // a0=fds, a1=nfds, a2=timeout_ts
                const nfds: usize = @intCast(@min(a1, 64));
                var ready: usize = 0;
                var wait_stdin_pfd_va: u64 = 0;
                for (0..nfds) |i| {
                    var pfd: [8]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a0 + i * 8, &pfd) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    const fd_i = std.mem.readInt(i32, pfd[0..4], .little);
                    const ev = std.mem.readInt(i16, pfd[4..6], .little);
                    var rev: i16 = 0;
                    if (fd_i >= 0 and @as(usize, @intCast(fd_i)) < self.fds.len) {
                        const e = self.fds[@intCast(fd_i)];
                        if (e.kind == .stdio and e.host_fd == 0) {
                            if ((ev & 1) != 0) {
                                if (self.tty.ready_len == 0 and !self.tty.pending_eof) {
                                    if (self.read_fn) |rf| {
                                        var raw: [256]u8 = undefined;
                                        const got = rf(self.read_ctx, 0, &raw);
                                        if (got > 0) {
                                            if (self.tty.is_tty) {
                                                self.tty.processInput(raw[0..@intCast(got)]);
                                                const echo = self.tty.takeEcho();
                                                if (echo.len > 0) {
                                                    if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                                                }
                                            } else {
                                                for (raw[0..@intCast(got)]) |ch| self.tty.pushReady(ch);
                                            }
                                        } else if (got == 0) {
                                            self.tty.pending_eof = true;
                                        }
                                    }
                                }
                                if (self.tty.ready_len > 0 or self.tty.pending_eof) {
                                    rev |= 1;
                                } else if (wait_stdin_pfd_va == 0) {
                                    wait_stdin_pfd_va = a0 + i * 8;
                                }
                            }
                            if ((ev & 4) != 0) rev |= 4;
                        } else if (e.kind == .pipe_read) {
                            const p = &self.pipes[e.pipe_idx];
                            if (p.len > 0) rev |= (ev & 1); // POLLIN
                            if (p.writers == 0) rev |= 0x10; // POLLHUP
                        } else if (e.kind == .pipe_write) {
                            const p = &self.pipes[e.pipe_idx];
                            if (p.len < p.data.len) rev |= (ev & 4); // POLLOUT
                        } else if (e.kind != .closed) {
                            rev = ev & 5; // POLLIN | POLLOUT
                        }
                    }
                    if (rev != 0) ready += 1;
                    std.mem.writeInt(i16, pfd[6..8], rev, .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a0 + i * 8, &pfd);
                }
                if (ready == 0 and wait_stdin_pfd_va != 0) {
                    var is_zero_timeout = false;
                    if (a2 != 0) {
                        var ts: [16]u8 = @splat(0);
                        if (self.mmu.copyOut(&self.phys, &self.tlb, a2, &ts) == .none) {
                            const sec = std.mem.readInt(i64, ts[0..8], .little);
                            const nsec = std.mem.readInt(i64, ts[8..16], .little);
                            is_zero_timeout = (sec == 0 and nsec == 0);
                        }
                    }
                    if (!is_zero_timeout) {
                        if (self.read_async_fn) |raf| {
                            self.pending_io.ov = .{};
                            self.pending_io.kind = .tty_poll;
                            self.pending_io.guest_buf_va = wait_stdin_pfd_va;
                            self.pending_io.guest_len = 0; // 0 => ppoll pfd
                            self.thread_state = .waiting_io;
                            if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..256])) {
                                _ = self.pollPendingIo();
                                return;
                            }
                            self.pending_io.kind = .none;
                            self.thread_state = .runnable;
                        }
                    }
                }
                self.cpu[0] = ready;
            },
            SYS_epoll_create1 => {
                const fd = self.allocFd(3) orelse {
                    self.cpu[0] = EMFILE;
                    return;
                };
                self.fds[fd] = .{ .kind = .epoll };
                self.cpu[0] = fd;
            },
            SYS_epoll_ctl => {
                // a0=epfd, a1=op (1=ADD,2=DEL,3=MOD), a2=fd, a3=event_ptr
                const op: u32 = @truncate(a1);
                const tfd: u32 = @truncate(a2);
                if (op == 2) {
                    for (&self.epoll_fds) |*ef| {
                        if (ef.used and ef.fd == tfd) ef.used = false;
                    }
                    self.cpu[0] = 0;
                    return;
                }
                var ev_b: [16]u8 = @splat(0);
                if (a3 != 0 and self.mmu.copyOut(&self.phys, &self.tlb, a3, &ev_b) != .none) {
                    self.cpu[0] = EFAULT;
                    return;
                }
                const events = std.mem.readInt(u32, ev_b[0..4], .little);
                const data = std.mem.readInt(u64, ev_b[8..16], .little);
                for (&self.epoll_fds) |*ef| {
                    if (ef.used and ef.fd == tfd) {
                        ef.events = events;
                        ef.data = data;
                        self.cpu[0] = 0;
                        return;
                    }
                }
                for (&self.epoll_fds) |*ef| {
                    if (!ef.used) {
                        ef.* = .{ .used = true, .fd = tfd, .events = events, .data = data };
                        self.cpu[0] = 0;
                        return;
                    }
                }
                self.cpu[0] = ENOMEM;
            },
            SYS_epoll_pwait => {
                // a0=epfd, a1=events_out, a2=maxevents, a3=timeout_ms
                const max_ev: usize = @intCast(@min(a2, 16));
                const timeout_ms: i32 = @bitCast(@as(u32, @truncate(a3)));
                var n_ready: usize = 0;
                var wait_stdin = false;
                var wait_stdin_data: u64 = 0;
                for (self.epoll_fds) |ef| {
                    if (!ef.used or n_ready >= max_ev) continue;
                    if (ef.fd >= self.fds.len or self.fds[ef.fd].kind == .closed) continue;
                    const e = self.fds[ef.fd];
                    var rev: u32 = 0;
                    if (e.kind == .stdio and e.host_fd == 0) {
                        if ((ef.events & 1) != 0) {
                            if (self.tty.ready_len == 0 and !self.tty.pending_eof) {
                                if (self.read_fn) |rf| {
                                    var raw: [256]u8 = undefined;
                                    const got = rf(self.read_ctx, 0, &raw);
                                    if (got > 0) {
                                        if (self.tty.is_tty) {
                                            self.tty.processInput(raw[0..@intCast(got)]);
                                            const echo = self.tty.takeEcho();
                                            if (echo.len > 0) {
                                                if (self.write_fn) |wf| _ = wf(self.write_ctx, 1, echo);
                                            }
                                        } else {
                                            for (raw[0..@intCast(got)]) |ch| self.tty.pushReady(ch);
                                        }
                                    } else if (got == 0) {
                                        self.tty.pending_eof = true;
                                    }
                                }
                            }
                            if (self.tty.ready_len > 0 or self.tty.pending_eof) {
                                rev |= 1;
                            } else {
                                wait_stdin = true;
                                wait_stdin_data = ef.data;
                            }
                        }
                        if ((ef.events & 4) != 0) rev |= 4;
                    } else if (e.kind == .pipe_read) {
                        const p = &self.pipes[e.pipe_idx];
                        if (p.len > 0) rev |= (ef.events & 1);
                        if (p.writers == 0) rev |= 0x10;
                    } else {
                        rev = ef.events & 5;
                    }
                    if (rev != 0) {
                        var ev_b: [16]u8 = @splat(0);
                        std.mem.writeInt(u32, ev_b[0..4], rev, .little);
                        std.mem.writeInt(u64, ev_b[8..16], ef.data, .little);
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, a1 + n_ready * 16, &ev_b);
                        n_ready += 1;
                    }
                }
                if (n_ready == 0 and wait_stdin and timeout_ms != 0 and max_ev > 0) {
                    if (self.read_async_fn) |raf| {
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .tty_poll;
                        self.pending_io.guest_buf_va = a1;
                        self.pending_io.guest_len = 2; // 2 => epoll_pwait event
                        self.pending_io.mmap_va = wait_stdin_data;
                        self.thread_state = .waiting_io;
                        if (raf(self.read_ctx, &self.pending_io.ov, self.pending_io.io_buf[0..256])) {
                            _ = self.pollPendingIo();
                            return;
                        }
                        self.pending_io.kind = .none;
                        self.thread_state = .runnable;
                    }
                }
                self.cpu[0] = n_ready;
            },
            SYS_clock_getres => {
                var ts: [16]u8 = @splat(0);
                std.mem.writeInt(i64, ts[8..16], 1, .little); // 1 ns resolution
                self.cpu[0] = if (a1 == 0 or self.mmu.copyIn(&self.phys, &self.tlb, a1, &ts) == .none) 0 else EFAULT;
            },
            SYS_prlimit64 => {
                if (a3 != 0) {
                    var rl: [16]u8 = undefined;
                    std.mem.writeInt(u64, rl[0..8], 8 << 20, .little);
                    std.mem.writeInt(u64, rl[8..16], 8 << 20, .little);
                    self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a3, &rl) == .none) 0 else EFAULT;
                } else {
                    self.cpu[0] = 0;
                }
            },
            SYS_getrlimit => {
                var rl: [16]u8 = undefined;
                std.mem.writeInt(u64, rl[0..8], 8 << 20, .little);
                std.mem.writeInt(u64, rl[8..16], 8 << 20, .little);
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a1, &rl) == .none) 0 else EFAULT;
            },
            SYS_sysinfo => {
                var si: [112]u8 = @splat(0);
                std.mem.writeInt(u64, si[32..40], self.phys.totalBytes(), .little); // totalram
                std.mem.writeInt(u64, si[40..48], self.phys.freeBytes(), .little); // freeram
                std.mem.writeInt(u32, si[104..108], 1, .little); // mem_unit
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, &si) == .none) 0 else EFAULT;
            },
            SYS_brk => {
                if (a0 == 0 or a0 < self.mmu.brk_start) {
                    self.cpu[0] = self.mmu.brk;
                    return;
                }
                const old_end = std.mem.alignForward(u64, self.mmu.brk, sv48.PAGE);
                const new_end = std.mem.alignForward(u64, a0, sv48.PAGE);
                if (new_end > old_end) {
                    if (!self.mmu.mapAnonRange(&self.phys, &self.tlb, old_end, new_end - old_end, sv48.PTE_R | sv48.PTE_W)) {
                        self.cpu[0] = self.mmu.brk;
                        return;
                    }
                }
                self.mmu.brk = a0;
                self.cpu[0] = a0;
            },
            SYS_mmap => {
                const len = std.mem.alignForward(u64, @max(a1, 1), sv48.PAGE);
                const prot_in = a2;
                const flags = a3;
                const fd_signed: i64 = @bitCast(a4);
                var prot: u64 = 0;
                if ((prot_in & 1) != 0) prot |= sv48.PTE_R;
                if ((prot_in & 2) != 0) prot |= sv48.PTE_W;
                if ((prot_in & 4) != 0) prot |= sv48.PTE_X;
                const is_fixed = (flags & 0x10) != 0; // MAP_FIXED
                const is_anon = (flags & 0x20) != 0 or fd_signed < 0; // MAP_ANONYMOUS
                const va = if (is_fixed and a0 != 0) (a0 & sv48.PAGE_MASK) else blk: {
                    self.mmu.mmap_top -= len;
                    break :blk self.mmu.mmap_top;
                };
                if (!self.mmu.mapAnonRange(&self.phys, &self.tlb, va, len, if (is_anon) prot else (prot | sv48.PTE_W))) {
                    self.cpu[0] = ENOMEM;
                    return;
                }
                if (!is_anon) {
                    const fd_u: u64 = @intCast(fd_signed);
                    if (fd_u >= self.fds.len or self.fds[@intCast(fd_u)].kind != .pal_file) {
                        self.cpu[0] = EBADF;
                        return;
                    }
                    if (self.abi) |a| {
                        self.pending_io.ov = .{};
                        self.pending_io.kind = .mmap_seek;
                        self.pending_io.fd_slot = @intCast(fd_u);
                        self.pending_io.mmap_va = va;
                        self.pending_io.guest_len = @intCast(len);
                        self.pending_io.mmap_done = 0;
                        self.pending_io.mmap_prot = prot;
                        self.thread_state = .waiting_io;
                        a.seek(&self.pending_io.ov, self.fds[@intCast(fd_u)].host_fd, @bitCast(a5), 0); // SEEK_SET
                        _ = self.pollPendingIo();
                        return;
                    }
                }
                self.cpu[0] = va;
            },
            SYS_munmap => {
                self.mmu.unmapRange(&self.phys, &self.tlb, a0, a1);
                self.invalidateBlockRange(a0, a1);
                self.cpu[0] = 0;
            },
            SYS_mremap => {
                // a0=old_addr, a1=old_size, a2=new_size, a3=flags
                const old_sz = std.mem.alignForward(u64, @max(a1, 1), sv48.PAGE);
                const new_sz = std.mem.alignForward(u64, @max(a2, 1), sv48.PAGE);
                if (new_sz <= old_sz) {
                    if (new_sz < old_sz) {
                        self.mmu.unmapRange(&self.phys, &self.tlb, a0 + new_sz, old_sz - new_sz);
                        self.invalidateBlockRange(a0 + new_sz, old_sz - new_sz);
                    }
                    self.cpu[0] = a0;
                    return;
                }
                // Allocate new region, copy existing pages, unmap old.
                self.mmu.mmap_top -= new_sz;
                const new_va = self.mmu.mmap_top;
                if (!self.mmu.mapAnonRange(&self.phys, &self.tlb, new_va, new_sz, sv48.PTE_R | sv48.PTE_W)) {
                    self.cpu[0] = ENOMEM;
                    return;
                }
                var page_buf: [4096]u8 = undefined;
                var off: u64 = 0;
                while (off < old_sz) : (off += 4096) {
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a0 + off, &page_buf) == .none) {
                        _ = self.mmu.copyIn(&self.phys, &self.tlb, new_va + off, &page_buf);
                    }
                }
                self.mmu.unmapRange(&self.phys, &self.tlb, a0, old_sz);
                self.invalidateBlockRange(a0, old_sz);
                self.cpu[0] = new_va;
            },
            SYS_mprotect => {
                var prot: u64 = 0;
                if ((a2 & 1) != 0) prot |= sv48.PTE_R;
                if ((a2 & 2) != 0) prot |= sv48.PTE_W;
                if ((a2 & 4) != 0) prot |= sv48.PTE_X;
                self.mmu.protectRange(&self.phys, &self.tlb, a0, a1, prot);
                if ((prot & sv48.PTE_X) != 0) {
                    self.invalidateBlockRange(a0, a1);
                }
                self.cpu[0] = 0;
            },
            SYS_rt_sigaction => {
                // a0=signum, a1=act, a2=oldact
                if (a0 == 0 or a0 >= 64) {
                    self.cpu[0] = EINVAL;
                    return;
                }
                if (a2 != 0) {
                    var old_b: [32]u8 = @splat(0);
                    std.mem.writeInt(u64, old_b[0..8], self.sig_handlers[@intCast(a0)], .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a2, &old_b);
                }
                if (a1 != 0) {
                    var act_b: [8]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1, &act_b) == .none) {
                        self.sig_handlers[@intCast(a0)] = std.mem.readInt(u64, &act_b, .little);
                    }
                }
                self.cpu[0] = 0;
            },
            SYS_rt_sigprocmask => {
                // a0=how (0=BLOCK,1=UNBLOCK,2=SETMASK), a1=set, a2=oldset
                if (a2 != 0) {
                    var old_b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &old_b, self.sig_mask, .little);
                    _ = self.mmu.copyIn(&self.phys, &self.tlb, a2, &old_b);
                }
                if (a1 != 0) {
                    var set_b: [8]u8 = undefined;
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1, &set_b) == .none) {
                        const s = std.mem.readInt(u64, &set_b, .little);
                        if (a0 == 0) self.sig_mask |= s else if (a0 == 1) self.sig_mask &= ~s else if (a0 == 2) self.sig_mask = s;
                    }
                }
                self.cpu[0] = 0;
            },
            SYS_kill, SYS_tgkill => {
                const sig: u32 = @truncate((if (nr == SYS_kill) a1 else a2) & 0x3F);
                if (sig != 0) {
                    if (self.deliverSignal(sig)) {
                        return; // PC redirected to guest signal handler; x0 = sig
                    }
                    self.exited = true;
                    self.exit_code = 128 + @as(i32, @intCast(sig));
                    self.thread_state = .exited;
                }
                self.cpu[0] = 0;
            },
            SYS_rt_sigreturn => {
                const frame_size: usize = @sizeOf(@TypeOf(self.cpu));
                var saved: [CpuSlots.TOTAL_SLOTS]u64 = undefined;
                const dst: [*]u8 = @ptrCast(&saved);
                if (self.mmu.copyOut(&self.phys, &self.tlb, self.cpu[CpuSlots.SP], dst[0..frame_size]) != .none) {
                    self.exited = true;
                    self.exit_code = 139;
                    return;
                }
                self.cpu = saved;
            },
            SYS_set_tid_address => {
                self.threads[self.cur_tid_idx].clear_child_tid = a0;
                self.cpu[0] = self.threads[self.cur_tid_idx].tid;
            },
            SYS_getpid => self.cpu[0] = self.pid,
            SYS_gettid => self.cpu[0] = self.threads[self.cur_tid_idx].tid,
            SYS_getppid => self.cpu[0] = self.ppid,
            SYS_getuid, SYS_geteuid, SYS_getgid, SYS_getegid => self.cpu[0] = 1000,
            SYS_getrandom => {
                const len: usize = @intCast(@min(a1, 256));
                var buf: [256]u8 = undefined;
                if (self.abi) |a| {
                    a.get_random(&buf, len);
                } else {
                    for (0..len) |i| buf[i] = @truncate(i *% 37 +% 13);
                }
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, buf[0..len]) == .none) len else EFAULT;
            },
            SYS_uname => {
                var uts: [390]u8 = @splat(0);
                @memcpy(uts[0..5], "Linux");
                @memcpy(uts[65..74], "hourglass");
                @memcpy(uts[130..136], "6.12.0");
                @memcpy(uts[260..267], "aarch64");
                self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, &uts) == .none) 0 else EFAULT;
            },
            SYS_getcwd => {
                const need = self.cwd_len + 1;
                if (a1 < need) {
                    self.cpu[0] = EINVAL;
                } else {
                    self.cwd_buf[self.cwd_len] = 0;
                    self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, self.cwd_buf[0..need]) == .none) need else EFAULT;
                }
            },
            SYS_close => {
                if (a0 >= self.fds.len or self.fds[@intCast(a0)].kind == .closed) {
                    self.cpu[0] = EBADF;
                } else {
                    const e = self.fds[@intCast(a0)];
                    if (e.kind == .pipe_read) {
                        const p = &self.pipes[e.pipe_idx];
                        if (p.readers > 0) p.readers -= 1;
                        if (p.readers == 0 and p.writers == 0) p.used = false;
                    } else if (e.kind == .pipe_write) {
                        const p = &self.pipes[e.pipe_idx];
                        if (p.writers > 0) p.writers -= 1;
                        if (p.readers == 0 and p.writers == 0) p.used = false;
                    } else if (e.kind == .eventfd) {
                        self.eventfds[e.pipe_idx] = .{};
                    } else if (e.kind == .memfd) {
                        self.memfds[e.pipe_idx] = .{};
                    } else if (e.kind == .pal_file or e.kind == .pal_socket) {
                        if (self.abi) |a| {
                            if (e.host_fd != 0) a.handle_close(e.host_fd);
                        }
                    }
                    self.fds[@intCast(a0)] = .{};
                    self.cpu[0] = 0;
                }
            },
            else => self.cpu[0] = ENOSYS,
        }
    }

    fn invalidateBlockRange(self: *LinuxGuest, start: u64, len: u64) void {
        if (len == 0 or self.blocks.items.len == 0) return;
        const end = start +% len;
        var hit = false;
        for (self.blocks.items) |*b| {
            if (b.pc >= start and b.pc < end) {
                hit = true;
                break;
            }
        }
        if (hit) {
            @memset(&self.block_l1, 0);
            if (self.jit_chain.len > 0) @memset(self.jit_chain, .{});
        }
    }

    fn getOrLiftBlock(self: *LinuxGuest, pc: u64) ?*const func_mod.SrkFunc {
        const mask: usize = self.block_l1.len - 1;
        const hash: u64 = (pc >> 2) *% 0x9E37_79B9_7F4A_7C15;
        const base_slot: usize = @intCast((hash >> 48) & mask);
        // 16-way linear probe in O(1) open-addressed block table.
        var p: usize = 0;
        while (p < 16) : (p += 1) {
            const slot = (base_slot + p) & mask;
            const cached = self.block_l1[slot];
            if (cached == 0) break;
            const idx: usize = cached - 1;
            if (idx < self.blocks.items.len and self.blocks.items[idx].pc == pc) {
                return &self.blocks.items[idx].func;
            }
        }
        // Fallback scan only if all 16 probe slots were occupied.
        if (p == 16) {
            for (self.blocks.items, 0..) |*b, idx| {
                if (b.pc == pc) {
                    self.block_l1[base_slot] = @intCast(idx + 1);
                    return &b.func;
                }
            }
        }
        var f: func_mod.SrkFunc = .{};
        var diag: arm64_tr.LiftDiag = .{};
        const err = arm64_tr.liftBasicBlockDiag(self.arena, &self.mmu, &self.phys, &self.tlb, pc, &f, &diag);
        if (err != .none) {
            self.last_error = err;
            self.last_trap_pc = diag.bad_pc;
            self.last_trap_word = diag.bad_word;
            f.deinit(self.arena);
            return null;
        }
        const new_idx = self.blocks.items.len;
        if (!self.blocks.append(self.arena, .{ .pc = pc, .func = f })) {
            f.deinit(self.arena);
            return null;
        }
        var stored = false;
        p = 0;
        while (p < 16) : (p += 1) {
            const slot = (base_slot + p) & mask;
            if (self.block_l1[slot] == 0) {
                self.block_l1[slot] = @intCast(new_idx + 1);
                stored = true;
                break;
            }
        }
        if (!stored) self.block_l1[base_slot] = @intCast(new_idx + 1);
        return &self.blocks.items[new_idx].func;
    }

    fn tryReapChild(self: *LinuxGuest, target_pid: i32, wstatus_va: u64) bool {
        for (self.forked_children.items, 0..) |ch, idx| {
            if (!ch.exited) continue;
            if (target_pid > 0 and ch.pid != @as(u32, @intCast(target_pid))) continue;
            const cpid = ch.pid;
            const wstatus: u32 = (@as(u32, @bitCast(ch.exit_code)) & 0xFF) << 8;
            if (wstatus_va != 0) {
                var ws: [4]u8 = undefined;
                std.mem.writeInt(u32, &ws, wstatus, .little);
                _ = self.mmu.copyIn(&self.phys, &self.tlb, wstatus_va, &ws);
            }
            ch.mmu.deinit(self.arena, &self.phys, &ch.tlb);
            self.arena.freeSlice(ch.tlb_storage);
            self.arena.destroy(ch);
            const last = self.forked_children.items.len - 1;
            self.forked_children.items[idx] = self.forked_children.items[last];
            self.forked_children.items.len = last;
            self.cpu[0] = cpid;
            return true;
        }
        return false;
    }

    fn stepForkedChildren(self: *LinuxGuest, child_blocks: usize) void {
        for (self.forked_children.items) |ch| {
            if (ch.exited) continue;
            // Swap parent/child address space & CPU state, step child, then swap back.
            const p_mmu = self.mmu;
            const p_tlb = self.tlb;
            const p_cpu = self.cpu;
            const p_fds = self.fds;
            const p_pid = self.pid;
            const p_ppid = self.ppid;
            const p_exited = self.exited;
            const p_exit_code = self.exit_code;
            const p_tstate = self.thread_state;
            const p_sig_h = self.sig_handlers;
            const p_sig_m = self.sig_mask;
            const p_cwd = self.cwd_buf;
            const p_cwd_l = self.cwd_len;

            self.mmu = ch.mmu;
            self.tlb = ch.tlb;
            self.cpu = ch.cpu;
            self.fds = ch.fds;
            self.pid = ch.pid;
            self.ppid = p_pid;
            self.exited = false;
            self.exit_code = 0;
            self.thread_state = .runnable;
            self.sig_handlers = ch.sig_handlers;
            self.sig_mask = ch.sig_mask;
            self.cwd_buf = ch.cwd_buf;
            self.cwd_len = ch.cwd_len;

            // Invalidate parent cached blocks if child ran at different mapping; lift fresh blocks.
            var env: despatch.InterpEnv = .{
                .arena = self.arena,
                .globals = &self.cpu,
                .soft_tlb = &self.tlb,
                .tlb_fill_ctx = self,
                .tlb_fill_fn = tlbFillCallback,
                .host = .{ .ctx = self, .call_fn = svcCallback },
                .jit_cache = self.jit_cache,
            };
            var fiber: frame_mod.Fiber = .{};
            defer fiber.deinit(self.arena);
            var cnt: usize = 0;
            while (!self.exited and self.thread_state == .runnable and cnt < child_blocks) : (cnt += 1) {
                const pc = self.cpu[CpuSlots.PC];
                const blk_fn = self.getOrLiftBlock(pc) orelse {
                    self.exited = true;
                    self.exit_code = 139;
                    break;
                };
                fiber.top_frame = null;
                fiber.call_depth = 0;
                if (fiber.pushFrame(self.arena, blk_fn, &.{}, 0, false) != .none) break;
                const st = despatch.runFiber(&env, &fiber);
                if (st == .trapped) {
                    self.exited = true;
                    self.exit_code = 139;
                    break;
                }
                if (st == .suspended) break;
            }

            ch.mmu = self.mmu;
            ch.tlb = self.tlb;
            ch.cpu = self.cpu;
            ch.fds = self.fds;
            ch.exited = self.exited;
            ch.exit_code = self.exit_code;
            ch.sig_handlers = self.sig_handlers;
            ch.sig_mask = self.sig_mask;
            ch.cwd_buf = self.cwd_buf;
            ch.cwd_len = self.cwd_len;

            self.mmu = p_mmu;
            self.tlb = p_tlb;
            self.cpu = p_cpu;
            self.fds = p_fds;
            self.pid = p_pid;
            self.ppid = p_ppid;
            self.exited = p_exited;
            self.exit_code = p_exit_code;
            self.thread_state = p_tstate;
            self.sig_handlers = p_sig_h;
            self.sig_mask = p_sig_m;
            self.cwd_buf = p_cwd;
            self.cwd_len = p_cwd_l;
        }
    }

    /// Non-blocking step: harvests any completed async `Overlapped` I/O, steps
    /// any COW-forked children, then executes up to `max_blocks` lifted AArch64
    /// basic blocks across cooperative `CLONE_VM` threads.
    pub fn step(self: *LinuxGuest, max_blocks: usize) StepStatus {
        if (self.exited) return .exited;
        if (self.forked_children.items.len > 0) {
            self.stepForkedChildren(@max(max_blocks / 2, 16));
        }
        if (self.thread_state == .waiting_child) {
            if (self.tryReapChild(self.wait_target_pid, self.wait_wstatus_va)) {
                self.thread_state = .runnable;
            } else if (self.forked_children.items.len == 0) {
                self.cpu[0] = ECHILD;
                self.thread_state = .runnable;
            } else {
                return .yielded;
            }
        }
        if (!self.pollPendingIo()) return .suspended;

        var env: despatch.InterpEnv = .{
            .arena = self.arena,
            .globals = &self.cpu,
            .soft_tlb = &self.tlb,
            .tlb_fill_ctx = self,
            .tlb_fill_fn = tlbFillCallback,
            .host = .{ .ctx = self, .call_fn = svcCallback },
            .jit_cache = self.jit_cache,
            .wasm_jit_compile_fn = self.wasm_jit_compile_fn,
            .jit_threshold = 32,
        };

        var vm_ctx: context_mod.VmCtx = undefined;
        var vm_ctx_ready = false;
        if (self.jit_cache != null or self.wasm_jit_compile_fn != null) {
            despatch.buildVmCtx(&env, &vm_ctx);
            if (self.jit_chain.len > 0) {
                vm_ctx.jit_chain_ptr = @intFromPtr(self.jit_chain.ptr);
                vm_ctx.jit_chain_mask = self.jit_chain.len - 1;
            }
            vm_ctx_ready = true;
        }

        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(self.arena);

        var count: usize = 0;
        while (!self.exited and count < max_blocks) : (count += 1) {
            const pc = self.cpu[CpuSlots.PC];
            const blk_fn = self.getOrLiftBlock(pc) orelse {
                if (self.last_error == .unimplemented and self.deliverSignal(4)) {
                    continue; // SIGILL delivered to guest CPU-feature probe handler
                }
                return .trapped;
            };
            if (vm_ctx_ready) {
                vm_ctx.trap_code = 0;
                const rem_slice: i64 = @intCast(@min(max_blocks - count, 256));
                vm_ctx.chain_budget = rem_slice;
                switch (despatch.tryCallJitWithCtx(&env, 0, blk_fn, &.{}, &vm_ctx)) {
                    .ok => {
                        if (blk_fn.jit_state == .compiled and blk_fn.jit_entry != 0 and self.jit_chain.len > 0) {
                            const cslot: usize = @intCast((pc >> 2) & (self.jit_chain.len - 1));
                            self.jit_chain[cslot] = .{ .pc = pc, .entry = blk_fn.jit_entry };
                        }
                        if (vm_ctx.chain_budget < rem_slice) {
                            count += @intCast(rem_slice - vm_ctx.chain_budget);
                        }
                        if (self.thread_state == .waiting_io) return .suspended;
                        if (self.thread_state == .waiting_child) return .yielded;
                        if ((count & 255) == 255) {
                            _ = self.switchToNextRunnableThread();
                        }
                        continue;
                    },
                    .trap => |err| {
                        if (err == .suspended) {
                            if (self.thread_state == .waiting_child) return .yielded;
                            return .suspended;
                        }
                        self.last_error = err;
                        return .trapped;
                    },
                    .fallback => {},
                }
            }
            fiber.top_frame = null;
            fiber.call_depth = 0;
            const perr = fiber.pushFrame(self.arena, blk_fn, &.{}, 0, false);
            if (perr != .none) {
                self.last_error = perr;
                return .trapped;
            }
            const st = despatch.runFiber(&env, &fiber);
            if (st == .trapped) {
                self.last_error = fiber.last_error;
                return .trapped;
            }
            if (st == .suspended) {
                if (self.thread_state == .waiting_child) return .yielded;
                return .suspended;
            }
            // Cooperative time-slice rotation across CLONE_VM threads every 256 blocks.
            if ((count & 255) == 255) {
                _ = self.switchToNextRunnableThread();
            }
        }
        return if (self.exited) .exited else .yielded;
    }

    /// Runs up to `max_blocks` lifted AArch64 basic blocks until guest exits, suspends, or traps.
    pub fn run(self: *LinuxGuest, max_blocks: usize) errors.VmError {
        const st = self.step(max_blocks);
        return if (st == .trapped) self.last_error else .none;
    }
};

test "LinuxGuest loads ELF64 AArch64 binary, executes SYS_write and SYS_exit cleanly" {
    const a64 = @import("../backend/aarch64.zig");

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var guest = LinuxGuest.init(&arena, arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer guest.deinit();

    const Capture = struct {
        buf: [32]u8 = @splat(0),
        len: usize = 0,
        fn onWrite(ctx: ?*anyopaque, _: u32, data: []const u8) isize {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = @min(data.len, c.buf.len - c.len);
            @memcpy(c.buf[c.len .. c.len + n], data[0..n]);
            c.len += n;
            return @intCast(n);
        }
    };
    var cap: Capture = .{};
    guest.write_ctx = &cap;
    guest.write_fn = Capture.onWrite;

    // Build an ELF64 AArch64 binary that writes "HI\n" via SYS_write (64) and exits 42 via SYS_exit (93):
    //   0x80: adr  x1, +28          (points to "HI\n" at 0x9C)
    //   0x84: movz x0, #1           (fd = stdout)
    //   0x88: movz x2, #3           (len = 3)
    //   0x8C: movz x8, #64          (SYS_write)
    //   0x90: svc  #0
    //   0x94: movz x0, #42          (exit status = 42)
    //   0x98: movz x8, #93          (SYS_exit)
    //   0x9C: svc  #0
    //   0xA0: "HI\n"
    var img: [176]u8 = @splat(0);
    img[0] = 0x7F;
    img[1] = 'E';
    img[2] = 'L';
    img[3] = 'F';
    img[elf_loader.EI_CLASS] = elf_loader.ELFCLASS64;
    img[elf_loader.EI_DATA] = elf_loader.ELFDATA2LSB;
    img[6] = 1;
    std.mem.writeInt(u16, img[16..18], elf_loader.ET_DYN, .little);
    std.mem.writeInt(u16, img[18..20], elf_loader.EM_AARCH64, .little);
    std.mem.writeInt(u32, img[20..24], 1, .little);
    std.mem.writeInt(u64, img[24..32], 0x80, .little); // e_entry
    std.mem.writeInt(u64, img[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, img[54..56], 56, .little);
    std.mem.writeInt(u16, img[56..58], 1, .little);

    std.mem.writeInt(u32, img[64..68], elf_loader.PT_LOAD, .little);
    std.mem.writeInt(u32, img[68..72], elf_loader.PF_R | elf_loader.PF_X, .little);
    std.mem.writeInt(u64, img[72..80], 0, .little);
    std.mem.writeInt(u64, img[80..88], 0, .little);
    std.mem.writeInt(u64, img[96..104], img.len, .little);
    std.mem.writeInt(u64, img[104..112], img.len, .little);

    // `adr x1, +32` (0x80 + 32 = 0xA0): imm21=32 -> immhi=8 (bits 23:5), immlo=0 (bits 30:29), rd=1
    const adr_x1_32: u32 = 0x1000_0001 | (8 << 5);
    const code = [_]u32{
        adr_x1_32,
        a64.encodeMovz(1, .x0, 1, 0),
        a64.encodeMovz(1, .x2, 3, 0),
        a64.encodeMovz(1, .x8, 64, 0),
        0xD400_0001,
        a64.encodeMovz(1, .x0, 42, 0),
        a64.encodeMovz(1, .x8, 93, 0),
        0xD400_0001,
    };
    for (code, 0..) |w, idx| {
        std.mem.writeInt(u32, img[0x80 + idx * 4 ..][0..4], w, .little);
    }
    @memcpy(img[0xA0..0xA3], "HI\n");

    try std.testing.expectEqual(errors.VmError.none, guest.loadElf(&img, &.{"/bin/hi"}, &.{}));
    try std.testing.expectEqual(errors.VmError.none, guest.run(16));
    try std.testing.expect(guest.exited);
    try std.testing.expectEqual(@as(i32, 42), guest.exit_code);
    try std.testing.expectEqualStrings("HI\n", cap.buf[0..cap.len]);
}

test "LinuxGuest supports pipe2, writev, readv, fstat, and mprotect/munmap" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var guest = LinuxGuest.init(&arena, arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer guest.deinit();

    const buf_va: u64 = 0x0040_0000;
    try std.testing.expect(guest.mmu.mapAnonRange(&guest.phys, &guest.tlb, buf_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W));

    // SYS_pipe2(fds_ptr, 0)
    guest.cpu[8] = SYS_pipe2;
    guest.cpu[0] = buf_va;
    guest.cpu[1] = 0;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);

    var fds_raw: [8]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, buf_va, &fds_raw));
    const rfd = std.mem.readInt(u32, fds_raw[0..4], .little);
    const wfd = std.mem.readInt(u32, fds_raw[4..8], .little);

    // Write "PING" via writev to wfd
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, buf_va + 64, "PING"));
    var iov: [16]u8 = undefined;
    std.mem.writeInt(u64, iov[0..8], buf_va + 64, .little);
    std.mem.writeInt(u64, iov[8..16], 4, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, buf_va + 16, &iov));

    guest.cpu[8] = SYS_writev;
    guest.cpu[0] = wfd;
    guest.cpu[1] = buf_va + 16;
    guest.cpu[2] = 1;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 4), guest.cpu[0]);

    // Read "PING" back via readv from rfd
    std.mem.writeInt(u64, iov[0..8], buf_va + 128, .little);
    std.mem.writeInt(u64, iov[8..16], 4, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, buf_va + 16, &iov));

    guest.cpu[8] = SYS_readv;
    guest.cpu[0] = rfd;
    guest.cpu[1] = buf_va + 16;
    guest.cpu[2] = 1;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 4), guest.cpu[0]);

    var got: [4]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, buf_va + 128, &got));
    try std.testing.expectEqualStrings("PING", &got);

    // fstat(rfd) reports S_IFIFO (0o010666)
    guest.cpu[8] = SYS_fstat;
    guest.cpu[0] = rfd;
    guest.cpu[1] = buf_va + 256;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    var st_dev_ino: [16]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, buf_va + 256, &st_dev_ino));
    try std.testing.expect(std.mem.readInt(u64, st_dev_ino[0..8], .little) != 0);
    try std.testing.expect(std.mem.readInt(u64, st_dev_ino[8..16], .little) != 0);
    var st_mode: [4]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, buf_va + 256 + 16, &st_mode));
    try std.testing.expectEqual(@as(u32, 0o010666), std.mem.readInt(u32, &st_mode, .little));

    // mprotect read-only blocks subsequent write fault; munmap unmaps cleanly.
    guest.cpu[8] = SYS_mprotect;
    guest.cpu[0] = buf_va;
    guest.cpu[1] = sv48.PAGE;
    guest.cpu[2] = 1; // PROT_READ
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    try std.testing.expect(guest.mmu.resolveFault(&guest.phys, &guest.tlb, buf_va, .write) == null);

    guest.cpu[8] = SYS_munmap;
    guest.cpu[0] = buf_va;
    guest.cpu[1] = sv48.PAGE;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    try std.testing.expect(guest.mmu.resolveFault(&guest.phys, &guest.tlb, buf_va, .read) == null);
}

test "LinuxGuest parks on incomplete async PalAbiTable Overlapped and resumes on completion" {
    const MockPal = struct {
        var last_ov: ?*pal_abi.Overlapped = null;
        fn pathOpen(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32) callconv(pal_abi.pal_cc) void {
            // Deliberately do NOT set FLAG_COMPLETED -> forces stackless async suspension!
            last_ov = ov;
        }
        fn pathStat(ov: *pal_abi.Overlapped, _: [*]const u8, _: usize, _: u32, out_ptr: [*]u8, out_len: usize) callconv(pal_abi.pal_cc) void {
            if (out_len >= @sizeOf(pal_abi.AbiStat)) {
                const st: *pal_abi.AbiStat = @ptrCast(@alignCast(out_ptr));
                st.* = .{ .kind = pal_abi.STAT_KIND_FILE, .mode = 0o755, .size = 4096, .dev = 0x55AA, .ino = 0x1234 };
            }
            ov.@"error" = 0;
            @atomicStore(u32, &ov.flags, pal_abi.FLAG_COMPLETED, .release);
        }
    };

    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var guest = LinuxGuest.init(&arena, arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer guest.deinit();

    var mock_abi: pal_abi.PalAbiTable = undefined;
    mock_abi.path_open = MockPal.pathOpen;
    mock_abi.path_stat = MockPal.pathStat;
    guest.abi = &mock_abi;
    MockPal.last_ov = null;

    const va: u64 = 0x0040_0000;
    try std.testing.expect(guest.mmu.mapAnonRange(&guest.phys, &guest.tlb, va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W));
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, va, "/etc/hello.txt\x00"));

    // Issue SYS_openat -> must park on incomplete Overlapped without blocking!
    guest.cpu[8] = SYS_openat;
    guest.cpu[0] = @bitCast(@as(i64, -100)); // AT_FDCWD
    guest.cpu[1] = va;
    guest.cpu[2] = 0;
    guest.handleSyscall();
    try std.testing.expectEqual(ThreadState.waiting_io, guest.thread_state);
    try std.testing.expect(MockPal.last_ov != null);
    try std.testing.expectEqual(StepStatus.suspended, guest.step(4));

    // Simulate PAL async completion with host handle 99.
    MockPal.last_ov.?.@"error" = 0;
    MockPal.last_ov.?.result_ext = 99;
    @atomicStore(u32, &MockPal.last_ov.?.flags, pal_abi.FLAG_COMPLETED, .release);

    try std.testing.expect(guest.pollPendingIo());
    try std.testing.expectEqual(ThreadState.runnable, guest.thread_state);
    const fd = guest.cpu[0];
    try std.testing.expect(fd >= 3);
    try std.testing.expectEqual(FdKind.pal_file, guest.fds[@intCast(fd)].kind);
    try std.testing.expectEqual(@as(u64, 99), guest.fds[@intCast(fd)].host_fd);
    try std.testing.expectEqual(@as(u64, 0x55AA), guest.fds[@intCast(fd)].stat_dev);
    try std.testing.expectEqual(@as(u64, 0x1234), guest.fds[@intCast(fd)].stat_ino);
    // SYS_fstat must return the real (st_dev, st_ino) from AbiStat.
    guest.cpu[8] = SYS_fstat;
    guest.cpu[0] = fd;
    guest.cpu[1] = va + 256;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    var real_di: [16]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, va + 256, &real_di));
    try std.testing.expectEqual(@as(u64, 0x55AA), std.mem.readInt(u64, real_di[0..8], .little));
    try std.testing.expectEqual(@as(u64, 0x1234), std.mem.readInt(u64, real_di[8..16], .little));
}

test "LinuxGuest supports COW fork + wait4, [sigpage] signal delivery + rt_sigreturn, and CLONE_VM + futex" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var guest = LinuxGuest.init(&arena, arena_mod.TestBacking.vtable(), 4 * 1024 * 1024).?;
    defer guest.deinit();

    const code_va: u64 = 0x0040_0000;
    const stack_va: u64 = 0x0080_0000;
    try std.testing.expect(guest.mmu.mapAnonRange(&guest.phys, &guest.tlb, code_va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W | sv48.PTE_X));
    try std.testing.expect(guest.mmu.mapAnonRange(&guest.phys, &guest.tlb, stack_va, sv48.PAGE * 2, sv48.PTE_R | sv48.PTE_W));
    guest.mapSigPage();

    // 1) Signal delivery + [sigpage] rt_sigreturn:
    //   handler at code_va + 0x00:
    //     str x0, [x20, #0]  (0xF9000280) ; record received signum at [x20]
    //     ret                (0xD65F03C0) ; returns to SIGPAGE_VA -> rt_sigreturn
    //   main at code_va + 0x10:
    //     mov x0, #1         (0xD2800020)
    //     mov x1, #1         (0xD2800021)
    //     mov x2, #10        (0xD2800142) ; SIGUSR1
    //     mov x8, #131       (0xD2801068) ; SYS_tgkill
    //     svc #0             (0xD4000001)
    //     mov x0, #55        (0xD28006E0)
    //     mov x8, #94        (0xD2800BC8) ; SYS_exit_group
    //     svc #0             (0xD4000001)
    const sig_insns = [_]u32{
        0xF900_0280, // str x0, [x20]
        0xD65F_03C0, // ret
        0xD503_201F, // nop
        0xD503_201F, // nop
        0xD280_0020, // mov x0, #1
        0xD280_0021, // mov x1, #1
        0xD280_0142, // mov x2, #10
        0xD280_1068, // mov x8, #131 (SYS_tgkill)
        0xD400_0001, // svc #0
        0xD280_06E0, // mov x0, #55
        0xD280_0BC8, // mov x8, #94 (SYS_exit_group)
        0xD400_0001, // svc #0
    };
    var sig_bytes: [sig_insns.len * 4]u8 = undefined;
    for (sig_insns, 0..) |w, i| std.mem.writeInt(u32, sig_bytes[i * 4 ..][0..4], w, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, code_va, &sig_bytes));

    guest.sig_handlers[10] = code_va; // SIGUSR1 -> handler
    guest.cpu[20] = stack_va; // scratch addr for handler
    guest.cpu[CpuSlots.SP] = stack_va + 4096;
    guest.cpu[CpuSlots.PC] = code_va + 0x10;
    try std.testing.expectEqual(StepStatus.exited, guest.step(32));
    try std.testing.expectEqual(@as(i32, 55), guest.exit_code);
    var got_sig: [8]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, stack_va, &got_sig));
    try std.testing.expectEqual(@as(u64, 10), std.mem.readInt(u64, &got_sig, .little));

    // 2) COW fork + wait4:
    //   code_va + 0x100:
    //     mov x0, #17        (0xD2800220) ; SIGCHLD (no CLONE_VM -> COW fork)
    //     mov x1, #0         (0xD2800001)
    //     mov x8, #220       (0xD2801B88) ; SYS_clone
    //     svc #0             (0xD4000001)
    //     cbnz x0, +12       (0xB5000060) ; parent -> +12 (wait4)
    //     mov x0, #77        (0xD28009A0) ; child exit code 77
    //     mov x8, #94        (0xD2800BC8) ; SYS_exit_group
    //     svc #0             (0xD4000001)
    //     mov x1, x20        (0xAA1403E1) ; parent: wstatus_va = x20
    //     mov x2, #0         (0xD2800002)
    //     mov x8, #260       (0xD2802088) ; SYS_wait4
    //     svc #0             (0xD4000001)
    //     mov x8, #94        (0xD2800BC8) ; exit_group(reaped_pid)
    //     svc #0             (0xD4000001)
    const fork_insns = [_]u32{
        0xD280_0220, // mov x0, #17
        0xD280_0001, // mov x1, #0
        0xD280_1B88, // mov x8, #220 (SYS_clone)
        0xD400_0001, // svc #0
        0xB500_0080, // cbnz x0, +16 -> parent at +0x120
        0xD280_09A0, // mov x0, #77
        0xD280_0BC8, // mov x8, #94
        0xD400_0001, // svc #0
        0xAA14_03E1, // mov x1, x20 (wstatus_va)
        0xD280_0002, // mov x2, #0
        0xD280_2088, // mov x8, #260 (SYS_wait4)
        0xD400_0001, // svc #0
        0xD280_0BC8, // mov x8, #94 (exit_group(reaped_pid))
        0xD400_0001, // svc #0
    };
    var fork_bytes: [fork_insns.len * 4]u8 = undefined;
    for (fork_insns, 0..) |w, i| std.mem.writeInt(u32, fork_bytes[i * 4 ..][0..4], w, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, code_va + 0x100, &fork_bytes));

    guest.exited = false;
    guest.exit_code = 0;
    guest.thread_state = .runnable;
    guest.cpu[20] = stack_va + 64;
    guest.cpu[CpuSlots.SP] = stack_va + 4096;
    guest.cpu[CpuSlots.PC] = code_va + 0x100;
    var steps: usize = 0;
    while (!guest.exited and steps < 16) : (steps += 1) {
        _ = guest.step(32);
    }
    try std.testing.expect(guest.exited);
    try std.testing.expectEqual(@as(i32, 2), guest.exit_code); // reaped child pid == 2
    var ws_b: [4]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, stack_va + 64, &ws_b));
    try std.testing.expectEqual(@as(u32, 77 << 8), std.mem.readInt(u32, &ws_b, .little));

    // 3) CLONE_VM thread + FUTEX_WAIT / FUTEX_WAKE:
    guest.exited = false;
    guest.thread_state = .runnable;
    guest.threads = LinuxGuest.initThreads();
    guest.cur_tid_idx = 0;
    guest.cpu[8] = SYS_clone;
    guest.cpu[0] = CLONE_VM;
    guest.cpu[1] = stack_va + 6000;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 2), guest.cpu[0]);
    try std.testing.expect(guest.threads[1].active);
    const f_va = stack_va + 128;
    const one4 = [_]u8{ 1, 0, 0, 0 };
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, f_va, &one4));
    // Thread 0 waits on futex -> parks and switches to thread 1.
    guest.cpu[8] = SYS_futex;
    guest.cpu[0] = f_va;
    guest.cpu[1] = 0; // FUTEX_WAIT
    guest.cpu[2] = 1;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(usize, 1), guest.cur_tid_idx);
    try std.testing.expectEqual(ThreadState.waiting_futex, guest.threads[0].state);
    // Thread 1 wakes thread 0.
    guest.cpu[8] = SYS_futex;
    guest.cpu[0] = f_va;
    guest.cpu[1] = 1; // FUTEX_WAKE
    guest.cpu[2] = 1;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 1), guest.cpu[0]);
    try std.testing.expectEqual(ThreadState.runnable, guest.threads[0].state);
}

test "TtyState line discipline handles canonical editing, VKILL, VEOF, VINTR, ICRNL, raw mode, and echo" {
    var tty: TtyState = .{ .is_tty = true };

    // Canonical mode: type "ab", backspace, "c", '\r' -> ready="ac\n", echo="ab\x08 \x08c\r\n"
    tty.processInput("ab\x7fc\r");
    try std.testing.expectEqualStrings("ab\x08 \x08c\r\n", tty.takeEcho());
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 3), tty.drainReady(&buf));
    try std.testing.expectEqualStrings("ac\n", buf[0..3]);
    try std.testing.expectEqual(@as(?usize, null), tty.drainReady(&buf));

    // VKILL (^U) clears current line and echoes erase sequence.
    tty.processInput("xyz\x15ok\n");
    try std.testing.expectEqualStrings("xyz\x08 \x08\x08 \x08\x08 \x08ok\r\n", tty.takeEcho());
    try std.testing.expectEqual(@as(?usize, 3), tty.drainReady(&buf));
    try std.testing.expectEqualStrings("ok\n", buf[0..3]);

    // VEOF (^D) on empty line yields 0 (EOF).
    tty.processInput("\x04");
    try std.testing.expectEqual(@as(?usize, 0), tty.drainReady(&buf));

    // VINTR (^C) with ISIG delivers pending SIGINT (2).
    tty.processInput("wip\x03");
    try std.testing.expectEqual(@as(u32, 2), tty.pending_sig);
    try std.testing.expectEqual(@as(usize, 0), tty.edit_len);
    tty.pending_sig = 0;

    // Raw mode (~ICANON): delivers bytes immediately without waiting for '\n'.
    const cur_lflag = std.mem.readInt(u32, tty.termios[12..16], .little);
    std.mem.writeInt(u32, tty.termios[12..16], cur_lflag & ~@as(u32, 2), .little);
    tty.processInput("q");
    try std.testing.expectEqual(@as(?usize, 1), tty.drainReady(&buf));
    try std.testing.expectEqualStrings("q", buf[0..1]);
}

test "LinuxGuest ported kwemu syscalls: TCGETS/TCSETS/TIOCSWINSZ/TIOCGPGRP, eventfd2, memfd_create, inotify, socketpair" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var guest = LinuxGuest.init(&arena, arena_mod.TestBacking.vtable(), 2 * 1024 * 1024).?;
    defer guest.deinit();
    guest.tty.is_tty = true;

    const va: u64 = 0x0040_0000;
    try std.testing.expect(guest.mmu.mapAnonRange(&guest.phys, &guest.tlb, va, sv48.PAGE, sv48.PTE_R | sv48.PTE_W));

    // TCGETS -> modify -> TCSETS
    guest.cpu[8] = SYS_ioctl;
    guest.cpu[0] = 0;
    guest.cpu[1] = 0x5401; // TCGETS
    guest.cpu[2] = va;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);

    var termios: [60]u8 = undefined;
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, va, &termios));
    const lflag = std.mem.readInt(u32, termios[12..16], .little);
    std.mem.writeInt(u32, termios[12..16], lflag & ~@as(u32, 2), .little); // clear ICANON
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, va, &termios));
    guest.cpu[8] = SYS_ioctl;
    guest.cpu[1] = 0x5402; // TCSETS
    guest.cpu[2] = va;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    try std.testing.expect(!guest.tty.isCanonical());

    // TIOCSWINSZ / TIOCGWINSZ
    var ws: [8]u8 = @splat(0);
    std.mem.writeInt(u16, ws[0..2], 40, .little);
    std.mem.writeInt(u16, ws[2..4], 120, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, va, &ws));
    guest.cpu[8] = SYS_ioctl;
    guest.cpu[1] = 0x5414; // TIOCSWINSZ
    guest.cpu[2] = va;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    try std.testing.expectEqual(@as(u16, 40), guest.tty.rows);
    try std.testing.expectEqual(@as(u16, 120), guest.tty.cols);

    // TIOCSPGRP / TIOCGPGRP
    var pg: [4]u8 = undefined;
    std.mem.writeInt(i32, &pg, 42, .little);
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyIn(&guest.phys, &guest.tlb, va, &pg));
    guest.cpu[8] = SYS_ioctl;
    guest.cpu[1] = 0x5410; // TIOCSPGRP
    guest.cpu[2] = va;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
    guest.cpu[8] = SYS_ioctl;
    guest.cpu[1] = 0x540F; // TIOCGPGRP
    guest.cpu[2] = va + 16;
    guest.handleSyscall();
    try std.testing.expectEqual(errors.VmError.none, guest.mmu.copyOut(&guest.phys, &guest.tlb, va + 16, &pg));
    try std.testing.expectEqual(@as(i32, 42), std.mem.readInt(i32, &pg, .little));

    // eventfd2: init 5, write 7, read 12
    guest.cpu[8] = SYS_eventfd2;
    guest.cpu[0] = 5;
    guest.cpu[1] = 0;
    guest.handleSyscall();
    const efd = guest.cpu[0];
    try std.testing.expect(efd >= 3);
    var v8: [8]u8 = undefined;
    std.mem.writeInt(u64, &v8, 7, .little);
    try std.testing.expectEqual(@as(isize, 8), guest.writeToFd(efd, &v8));
    try std.testing.expectEqual(@as(isize, 8), guest.readFromFd(efd, &v8));
    try std.testing.expectEqual(@as(u64, 12), std.mem.readInt(u64, &v8, .little));

    // memfd_create: write "HELLO", lseek 0, read "HELLO"
    guest.cpu[8] = SYS_memfd_create;
    guest.cpu[0] = va;
    guest.cpu[1] = 0;
    guest.handleSyscall();
    const mfd = guest.cpu[0];
    try std.testing.expect(mfd >= 3);
    try std.testing.expectEqual(@as(isize, 5), guest.writeToFd(mfd, "HELLO"));
    guest.fds[@intCast(mfd)].offset = 0;
    var rbuf: [8]u8 = @splat(0);
    try std.testing.expectEqual(@as(isize, 5), guest.readFromFd(mfd, rbuf[0..5]));
    try std.testing.expectEqualStrings("HELLO", rbuf[0..5]);

    // inotify_init1 & socketpair
    guest.cpu[8] = SYS_inotify_init1;
    guest.cpu[0] = 0;
    guest.handleSyscall();
    try std.testing.expect(guest.cpu[0] >= 3);

    guest.cpu[8] = SYS_socketpair;
    guest.cpu[0] = 1; // AF_UNIX
    guest.cpu[1] = 1; // SOCK_STREAM
    guest.cpu[2] = 0;
    guest.cpu[3] = va + 32;
    guest.handleSyscall();
    try std.testing.expectEqual(@as(u64, 0), guest.cpu[0]);
}
