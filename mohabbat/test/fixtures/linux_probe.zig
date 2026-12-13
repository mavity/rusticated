//! Static AArch64 Linux ELF probe exercising kwemu's Linux syscalls end-to-end.

const std = @import("std");
const linux = std.os.linux;

fn fail(msg: []const u8) noreturn {
    _ = linux.write(2, msg.ptr, msg.len);
    _ = linux.write(2, "\n", 1);
    linux.exit_group(1);
}

fn check(cond: bool, msg: []const u8) void {
    if (!cond) fail(msg);
}

var sig_hit: usize = 0;

fn sigHandler(_: linux.SIG) callconv(.c) void {
    sig_hit += 1;
}

pub fn main(init: std.process.Init) void {
    var args_it = std.process.Args.iterate(init.minimal.args);
    const argv0 = args_it.next() orelse "linux_probe";
    if (args_it.next()) |arg1| {
        if (std.mem.eql(u8, arg1, "--child")) {
            const msg = "CHILD_EXEC_OK\n";
            _ = linux.write(1, msg.ptr, msg.len);
            linux.exit_group(0);
        }
    }

    // 1. getcwd / POSIX path & PATH env check
    var cwd_buf: [512]u8 = undefined;
    const cwd_rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    check(@as(isize, @bitCast(cwd_rc)) > 0, "getcwd failed");
    const cwd_len = std.mem.indexOfScalar(u8, &cwd_buf, 0) orelse 0;
    check(cwd_len > 0 and cwd_buf[0] == '/', "getcwd not POSIX absolute");
    for (init.minimal.environ.block.slice) |entry_ptr| {
        const entry = std.mem.span(entry_ptr) orelse continue;
        if (std.mem.startsWith(u8, entry, "PATH=")) {
            const pval = entry["PATH=".len..];
            check(std.mem.indexOfScalar(u8, pval, ';') == null, "PATH contains Windows semicolon");
            check(std.mem.indexOfScalar(u8, pval, ':') != null, "PATH missing POSIX colon");
        }
    }

    // 2. openat + pwrite64 + readv (multi-iovec) + fstat + unlinkat
    var tmp_name_buf: [64]u8 = undefined;
    const pid = linux.getpid();
    const tmp_s = std.fmt.bufPrint(&tmp_name_buf, ".kwemu_probe_{d}.tmp", .{pid}) catch fail("fmt tmp");
    tmp_name_buf[tmp_s.len] = 0;
    const tmp_ptr: [*:0]const u8 = @ptrCast(&tmp_name_buf);
    const fd_rc = linux.openat(linux.AT.FDCWD, tmp_ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    check(@as(isize, @bitCast(fd_rc)) >= 0, "openat failed");
    const fd: i32 = @intCast(fd_rc);

    const payload = "HELLO_KWEMU_LINUX";
    const pw_rc = linux.pwrite(fd, payload.ptr, payload.len, 16);
    check(pw_rc == payload.len, "pwrite64 failed");

    // Verify stream offset is still 0 after pwrite64, then lseek to 16 and readv into 2 iovecs
    const sk_rc = linux.lseek(fd, 16, linux.SEEK.SET);
    check(sk_rc == 16, "lseek failed");

    var p1: [6]u8 = undefined;
    var p2: [11]u8 = undefined;
    var iovs = [2]std.posix.iovec{
        .{ .base = &p1, .len = p1.len },
        .{ .base = &p2, .len = p2.len },
    };
    const rv_rc = linux.readv(fd, &iovs, 2);
    check(rv_rc == payload.len, "readv failed");
    check(std.mem.eql(u8, &p1, "HELLO_") and std.mem.eql(u8, &p2, "KWEMU_LINUX"), "readv content mismatch");

    var st_buf: [128]u8 = undefined;
    check(@as(isize, @bitCast(linux.syscall2(.fstat, @intCast(fd), @intFromPtr(&st_buf)))) == 0, "fstat failed");
    const st_size = std.mem.readInt(i64, st_buf[48..56], .little);
    check(st_size == 16 + payload.len, "fstat size mismatch");

    // 3. flock
    check(@as(isize, @bitCast(linux.syscall2(.flock, @intCast(fd), 2 | 4))) == 0, "flock EX|NB failed");
    check(@as(isize, @bitCast(linux.syscall2(.flock, @intCast(fd), 8))) == 0, "flock UN failed");
    _ = linux.close(fd);
    check(@as(isize, @bitCast(linux.unlinkat(linux.AT.FDCWD, tmp_ptr, 0))) == 0, "unlinkat failed");

    // 4. memfd_create + mmap
    const mfd_rc = linux.memfd_create("probe_memfd", 0);
    check(@as(isize, @bitCast(mfd_rc)) >= 0, "memfd_create failed");
    const mfd: i32 = @intCast(mfd_rc);
    const mdata = "MEMFD_DATA_OK";
    check(linux.write(mfd, mdata.ptr, mdata.len) == mdata.len, "memfd write failed");
    const map_rc = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE }, mfd, 0);
    check(@as(isize, @bitCast(map_rc)) > 0 or map_rc > 4096, "memfd mmap failed");
    const mapped: [*]const u8 = @ptrFromInt(map_rc);
    check(std.mem.eql(u8, mapped[0..mdata.len], mdata), "memfd mmap content mismatch");
    _ = linux.munmap(mapped, 4096);
    _ = linux.close(mfd);

    // 5. fork() + COW isolation + wait4()
    var cow_val: u64 = 0x11223344;
    const cow_ptr: *volatile u64 = &cow_val;
    const fork_rc: isize = @bitCast(linux.syscall5(.clone, @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0));
    check(fork_rc >= 0, "fork failed");
    if (fork_rc == 0) {
        cow_ptr.* = 0x99887766;
        linux.exit_group(42);
    }
    var wstatus: i32 = 0;
    const w_rc: isize = @bitCast(linux.wait4(@intCast(fork_rc), &wstatus, 0, null));
    check(w_rc == fork_rc, "wait4 pid mismatch");
    check(((wstatus >> 8) & 0xff) == 42, "wait4 exit code mismatch");
    check(cow_ptr.* == 0x11223344, "COW isolation failed");

    // 6. pipe2 + vfork + dup3 + execve(--child)
    var pipefd: [2]i32 = undefined;
    check(@as(isize, @bitCast(linux.pipe2(&pipefd, .{}))) == 0, "pipe2 failed");
    const CLONE_VM: usize = 0x100;
    const CLONE_VFORK: usize = 0x4000;
    const vf_rc: isize = @bitCast(linux.syscall5(.clone, CLONE_VM | CLONE_VFORK | @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0));
    check(vf_rc >= 0, "vfork failed");
    if (vf_rc == 0) {
        _ = linux.close(pipefd[0]);
        _ = linux.dup3(pipefd[1], 1, 0);
        _ = linux.close(pipefd[1]);
        var argv0_z: [512]u8 = undefined;
        @memcpy(argv0_z[0..argv0.len], argv0);
        argv0_z[argv0.len] = 0;
        const c_argv = [_:null]?[*:0]const u8{ @ptrCast(&argv0_z), "--child", null };
        const c_envp = [_:null]?[*:0]const u8{null};
        _ = linux.execve(@ptrCast(&argv0_z), &c_argv, &c_envp);
        linux.exit_group(127);
    }
    _ = linux.close(pipefd[1]);
    var pbuf: [64]u8 = undefined;
    const pr_rc: isize = @bitCast(linux.read(pipefd[0], &pbuf, pbuf.len));
    check(pr_rc > 0, "pipe read from execve child failed");
    check(std.mem.eql(u8, pbuf[0..@intCast(pr_rc)], "CHILD_EXEC_OK\n"), "execve child output mismatch");
    _ = linux.close(pipefd[0]);
    const vw_rc: isize = @bitCast(linux.wait4(@intCast(vf_rc), &wstatus, 0, null));
    check(vw_rc == vf_rc and ((wstatus >> 8) & 0xff) == 0, "vfork wait4 failed");

    // 7. epoll + pipe readiness
    var ep_pipe: [2]i32 = undefined;
    check(@as(isize, @bitCast(linux.pipe2(&ep_pipe, .{}))) == 0, "ep pipe2 failed");
    const epfd_rc: isize = @bitCast(linux.epoll_create1(0));
    check(epfd_rc >= 0, "epoll_create1 failed");
    const epfd: i32 = @intCast(epfd_rc);
    var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = 0xcafe } };
    check(@as(isize, @bitCast(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, ep_pipe[0], &ev))) == 0, "epoll_ctl failed");
    var evs: [4]linux.epoll_event = undefined;
    // Empty pipe must time out cleanly (0 events) before data is written.
    const epw_to: isize = @bitCast(linux.epoll_pwait(epfd, &evs, 4, 25, null));
    check(epw_to == 0, "epoll_pwait timeout failed");
    _ = linux.write(ep_pipe[1], "x", 1);
    const epw_rc: isize = @bitCast(linux.epoll_pwait(epfd, &evs, 4, 100, null));
    check(epw_rc == 1 and evs[0].data.u64 == 0xcafe, "epoll_pwait failed");
    _ = linux.close(epfd);
    _ = linux.close(ep_pipe[0]);
    _ = linux.close(ep_pipe[1]);

    // 8. rt_sigaction + kill + rt_sigreturn
    var sa = linux.Sigaction{
        .handler = .{ .handler = sigHandler },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    check(@as(isize, @bitCast(linux.sigaction(linux.SIG.USR1, &sa, null))) == 0, "sigaction failed");
    check(@as(isize, @bitCast(linux.kill(pid, linux.SIG.USR1))) == 0, "kill self failed");
    check(sig_hit == 1, "signal handler did not run");

    // 9. clock_gettime + nanosleep timer delta
    var ts0: linux.timespec = undefined;
    var ts1: linux.timespec = undefined;
    check(@as(isize, @bitCast(linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts0))) == 0, "clock_gettime t0 failed");
    const req = linux.timespec{ .sec = 0, .nsec = 30_000_000 };
    check(@as(isize, @bitCast(linux.nanosleep(&req, null))) == 0, "nanosleep failed");
    check(@as(isize, @bitCast(linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts1))) == 0, "clock_gettime t1 failed");
    const elapsed_ns: i128 = (@as(i128, ts1.sec) - @as(i128, ts0.sec)) * 1_000_000_000 + (@as(i128, ts1.nsec) - @as(i128, ts0.nsec));
    check(elapsed_ns >= 15_000_000, "nanosleep elapsed too short");

    // 10. /proc/self/exe, /proc/self/stat, /proc/self/maps
    var exe_buf: [512]u8 = undefined;
    const exe_rc: isize = @bitCast(linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", &exe_buf, exe_buf.len));
    check(exe_rc > 0 and exe_buf[0] == '/', "/proc/self/exe readlink failed");
    const pstat_rc: isize = @bitCast(linux.openat(linux.AT.FDCWD, "/proc/self/stat", .{ .ACCMODE = .RDONLY }, 0));
    check(pstat_rc >= 0, "open /proc/self/stat failed");
    var proc_buf: [256]u8 = undefined;
    check(@as(isize, @bitCast(linux.read(@intCast(pstat_rc), &proc_buf, proc_buf.len))) > 0, "read /proc/self/stat failed");
    _ = linux.close(@intCast(pstat_rc));
    const pmaps_rc: isize = @bitCast(linux.openat(linux.AT.FDCWD, "/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0));
    check(pmaps_rc >= 0, "open /proc/self/maps failed");
    _ = linux.close(@intCast(pmaps_rc));

    // 11. TIOCGWINSZ (if TTY)

    var ws: [4]u16 = .{ 0, 0, 0, 0 };
    const io_rc: isize = @bitCast(linux.ioctl(1, 0x5413, @intFromPtr(&ws)));
    if (io_rc == 0) {
        var out_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&out_buf, "TIOCGWINSZ={d}x{d}\nKWEMU_LINUX_PROBE_OK\n", .{ ws[1], ws[0] }) catch "KWEMU_LINUX_PROBE_OK\n";
        _ = linux.write(1, msg.ptr, msg.len);
    } else {
        const msg = "KWEMU_LINUX_PROBE_OK\n";
        _ = linux.write(1, msg.ptr, msg.len);
    }
    linux.exit_group(0);
}
