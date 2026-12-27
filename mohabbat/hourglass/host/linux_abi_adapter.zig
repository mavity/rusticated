//! Linux AArch64 userland syscall adapter (`LinuxGuest`) for the Hourglass
//! ARM64 Frontend. Executes unmodified ELF64 AArch64 binaries over `Sv48Mmu` +
//! `SoftTlb` + SSA Runtime Kernel (`IrFunc`), bridging Linux `arm64` syscalls
//! onto async `PalAbiTable` (or test callbacks). Zero relocations.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("../ir/func.zig");
const soft_tlb = @import("../mem/soft_tlb.zig");
const sv48 = @import("../mem/sv48_mmu.zig");
const frame_mod = @import("../interp/frame.zig");
const dispatch = @import("../interp/dispatch.zig");
const jit_code_cache = @import("../jit/code_cache.zig");
const arm64_tr = @import("../frontend/arm64/translate.zig");
const elf_loader = @import("../frontend/arm64/elf_loader.zig");

const CpuSlots = arm64_tr.CpuSlots;

// Linux arm64 (asm-generic) syscall numbers
pub const SYS_getcwd: u64 = 17;
pub const SYS_fcntl: u64 = 25;
pub const SYS_ioctl: u64 = 29;
pub const SYS_close: u64 = 57;
pub const SYS_read: u64 = 63;
pub const SYS_write: u64 = 64;
pub const SYS_writev: u64 = 66;
pub const SYS_exit: u64 = 93;
pub const SYS_exit_group: u64 = 94;
pub const SYS_set_tid_address: u64 = 96;
pub const SYS_clock_gettime: u64 = 113;
pub const SYS_rt_sigaction: u64 = 134;
pub const SYS_rt_sigprocmask: u64 = 135;
pub const SYS_uname: u64 = 160;
pub const SYS_getpid: u64 = 172;
pub const SYS_getppid: u64 = 173;
pub const SYS_getuid: u64 = 174;
pub const SYS_geteuid: u64 = 175;
pub const SYS_getgid: u64 = 176;
pub const SYS_getegid: u64 = 177;
pub const SYS_gettid: u64 = 178;
pub const SYS_brk: u64 = 214;
pub const SYS_munmap: u64 = 215;
pub const SYS_mmap: u64 = 222;
pub const SYS_mprotect: u64 = 226;
pub const SYS_prlimit64: u64 = 261;
pub const SYS_getrandom: u64 = 278;

const ENOSYS: u64 = @bitCast(@as(i64, -38));
const EFAULT: u64 = @bitCast(@as(i64, -14));
const EINVAL: u64 = @bitCast(@as(i64, -22));
const ENOMEM: u64 = @bitCast(@as(i64, -12));
const EBADF: u64 = @bitCast(@as(i64, -9));

pub const WriteCallback = *const fn (?*anyopaque, u32, []const u8) isize;

const CachedBlock = struct {
    pc: u64 = 0,
    func: func_mod.IrFunc = .{},
};

pub const LinuxGuest = struct {
    arena: *arena_mod.PalArena,
    phys: sv48.PhysAlloc,
    mmu: sv48.AddressSpace,
    tlb_storage: []soft_tlb.SoftTlbEntry,
    tlb: soft_tlb.SoftTlb,
    cpu: [CpuSlots.TOTAL_SLOTS]u64 = @splat(0),
    blocks: arena_mod.PalVec(CachedBlock) = .{},
    exited: bool = false,
    exit_code: i32 = 0,
    write_ctx: ?*anyopaque = null,
    write_fn: ?WriteCallback = null,
    jit_cache: ?*jit_code_cache.JitCodeCache = null,

    pub fn init(arena: *arena_mod.PalArena, phys_backing: arena_mod.BackingVtable, phys_bytes: usize) ?LinuxGuest {
        var phys = sv48.PhysAlloc.init(phys_backing, phys_bytes) orelse return null;
        const mmu = sv48.AddressSpace.init(&phys) orelse {
            phys.deinit();
            return null;
        };
        const tlb_storage = arena.allocSlice(soft_tlb.SoftTlbEntry, 256) orelse {
            var m = mmu;
            m.deinit(arena, &phys, null);
            phys.deinit();
            return null;
        };
        const tlb = soft_tlb.SoftTlb.init(tlb_storage).?;
        return .{
            .arena = arena,
            .phys = phys,
            .mmu = mmu,
            .tlb_storage = tlb_storage,
            .tlb = tlb,
        };
    }

    pub fn deinit(self: *LinuxGuest) void {
        for (self.blocks.items) |*b| b.func.deinit(self.arena);
        self.blocks.deinit(self.arena);
        self.mmu.deinit(self.arena, &self.phys, &self.tlb);
        self.arena.freeSlice(self.tlb_storage);
        self.phys.deinit();
    }

    pub fn loadElf(
        self: *LinuxGuest,
        elf_bytes: []const u8,
        argv: []const []const u8,
        envp: []const []const u8,
    ) errors.VmError {
        const lres = elf_loader.loadElf64(&self.mmu, &self.phys, &self.tlb, elf_bytes, 0);
        if (lres.isErr()) return lres.err;
        const sp_res = elf_loader.setupInitialStack(&self.mmu, &self.phys, &self.tlb, &lres.ok, 0, argv, envp, @splat(0x42));
        if (sp_res.isErr()) return sp_res.err;
        @memset(&self.cpu, 0);
        self.cpu[CpuSlots.SP] = sp_res.ok;
        self.cpu[CpuSlots.PC] = lres.ok.entry;
        self.exited = false;
        self.exit_code = 0;
        return .none;
    }

    fn tlbFillCallback(ctx: ?*anyopaque, va: u64, access: soft_tlb.AccessKind) ?u64 {
        const self: *LinuxGuest = @ptrCast(@alignCast(ctx.?));
        return self.mmu.resolveFault(&self.phys, &self.tlb, va, access);
    }

    fn svcCallback(ctx: ?*anyopaque, _: u16, _: []const u64, _: *u64) dispatch.HostCallOutcome {
        const self: *LinuxGuest = @ptrCast(@alignCast(ctx.?));
        self.handleSyscall();
        return .completed;
    }

    fn handleSyscall(self: *LinuxGuest) void {
        const nr = self.cpu[8];
        const a0 = self.cpu[0];
        const a1 = self.cpu[1];
        const a2 = self.cpu[2];
        const a3 = self.cpu[3];

        switch (nr) {
            SYS_exit, SYS_exit_group => {
                self.exit_code = @bitCast(@as(u32, @truncate(a0)));
                self.exited = true;
            },
            SYS_write => {
                const fd: u32 = @truncate(a0);
                const len: usize = @intCast(@min(a2, 65536));
                var tmp: [4096]u8 = undefined;
                var written: usize = 0;
                while (written < len) {
                    const chunk = @min(len - written, tmp.len);
                    if (self.mmu.copyOut(&self.phys, &self.tlb, a1 + written, tmp[0..chunk]) != .none) {
                        self.cpu[0] = EFAULT;
                        return;
                    }
                    if (self.write_fn) |wf| {
                        const r = wf(self.write_ctx, fd, tmp[0..chunk]);
                        if (r < 0) {
                            self.cpu[0] = @bitCast(@as(i64, r));
                            return;
                        }
                        written += @intCast(r);
                        if (@as(usize, @intCast(r)) < chunk) break;
                    } else {
                        written += chunk;
                    }
                }
                self.cpu[0] = written;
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
                _ = flags;
                var prot: u64 = 0;
                if ((prot_in & 1) != 0) prot |= sv48.PTE_R;
                if ((prot_in & 2) != 0) prot |= sv48.PTE_W;
                if ((prot_in & 4) != 0) prot |= sv48.PTE_X;
                const va = if (a0 != 0) (a0 & sv48.PAGE_MASK) else blk: {
                    self.mmu.mmap_top -= len;
                    break :blk self.mmu.mmap_top;
                };
                if (!self.mmu.mapAnonRange(&self.phys, &self.tlb, va, len, prot)) {
                    self.cpu[0] = ENOMEM;
                    return;
                }
                self.cpu[0] = va;
            },
            SYS_munmap, SYS_mprotect, SYS_rt_sigaction, SYS_rt_sigprocmask => {
                self.cpu[0] = 0;
            },
            SYS_set_tid_address => {
                self.cpu[0] = 1; // tid = 1
            },
            SYS_getpid, SYS_gettid => self.cpu[0] = 1,
            SYS_getppid => self.cpu[0] = 0,
            SYS_getuid, SYS_geteuid, SYS_getgid, SYS_getegid => self.cpu[0] = 1000,
            SYS_getrandom => {
                const len: usize = @intCast(@min(a1, 256));
                var buf: [256]u8 = undefined;
                for (0..len) |i| buf[i] = @truncate(i *% 37 +% 13);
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
                const cwd = "/\x00";
                if (a1 < cwd.len) {
                    self.cpu[0] = EINVAL;
                } else {
                    self.cpu[0] = if (self.mmu.copyIn(&self.phys, &self.tlb, a0, cwd) == .none) cwd.len else EFAULT;
                }
            },
            SYS_close => self.cpu[0] = if (a0 <= 2) 0 else EBADF,
            else => self.cpu[0] = ENOSYS,
        }
    }

    fn getOrLiftBlock(self: *LinuxGuest, pc: u64) ?*const func_mod.IrFunc {
        for (self.blocks.items) |*b| {
            if (b.pc == pc) return &b.func;
        }
        var f: func_mod.IrFunc = .{};
        const err = arm64_tr.liftBasicBlock(self.arena, &self.mmu, &self.phys, &self.tlb, pc, &f);
        if (err != .none) {
            f.deinit(self.arena);
            return null;
        }
        if (!self.blocks.append(self.arena, .{ .pc = pc, .func = f })) {
            f.deinit(self.arena);
            return null;
        }
        return &self.blocks.items[self.blocks.items.len - 1].func;
    }

    /// Runs up to `max_blocks` lifted AArch64 basic blocks until guest exits or traps.
    pub fn run(self: *LinuxGuest, max_blocks: usize) errors.VmError {
        var env: dispatch.InterpEnv = .{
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

        var step: usize = 0;
        while (!self.exited and step < max_blocks) : (step += 1) {
            const pc = self.cpu[CpuSlots.PC];
            const blk_fn = self.getOrLiftBlock(pc) orelse return .tlb_fault;
            fiber.top_frame = null;
            fiber.call_depth = 0;
            const perr = fiber.pushFrame(self.arena, blk_fn, &.{}, 0, false);
            if (perr != .none) return perr;
            const st = dispatch.runFiber(&env, &fiber);
            if (st == .trapped) return fiber.last_error;
        }
        return .none;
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
