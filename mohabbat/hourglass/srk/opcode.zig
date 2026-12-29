//! Fixed 16-byte flat SSA instruction representation and opcode metadata.
//! All metadata queries use pure switches to guarantee zero relocations.

const std = @import("std");
const types = @import("types.zig");

pub const ValueId = enum(u32) {
    none = 0,
    _,

    pub inline fn index(self: ValueId) u32 {
        return @intFromEnum(self) - 1;
    }

    pub inline fn fromIndex(idx: u32) ValueId {
        return @enumFromInt(idx + 1);
    }

    pub inline fn isNone(self: ValueId) bool {
        return self == .none;
    }
};

pub const BlockId = enum(u32) {
    none = 0,
    _,

    pub inline fn index(self: BlockId) u32 {
        return @intFromEnum(self) - 1;
    }

    pub inline fn fromIndex(idx: u32) BlockId {
        return @enumFromInt(idx + 1);
    }

    pub inline fn isNone(self: BlockId) bool {
        return self == .none;
    }
};

pub const InstFlags = packed struct(u8) {
    commutative: bool = false,
    can_fault: bool = false,
    is_safepoint: bool = false,
    has_side_effect: bool = false,
    is_terminator: bool = false,
    has_edge_args: bool = false,
    _reserved: u2 = 0,
};

pub const Opcode = enum(u16) {
    nop = 0,

    // Constants & block parameters
    const_i32 = 1,
    const_i64 = 2,
    const_f32 = 3,
    const_f64 = 4,
    const_v128 = 5,
    const_dyn = 6,
    const_gc_null = 7,
    func_addr = 8,
    block_param = 9,
    local_get = 10,
    local_set = 11,
    global_get = 12,
    global_set = 13,

    // Integer arithmetic & bitwise
    add = 16,
    sub = 17,
    mul = 18,
    sdiv = 19,
    udiv = 20,
    srem = 21,
    urem = 22,
    bit_and = 23,
    bit_or = 24,
    bit_xor = 25,
    shl = 26,
    shr_s = 27,
    shr_u = 28,
    rotl = 29,
    rotr = 30,
    clz = 31,
    ctz = 32,
    popcnt = 33,
    bswap = 34,
    add_ovf = 35,
    sub_ovf = 36,
    mul_ovf = 37,

    // Floating point
    fadd = 48,
    fsub = 49,
    fmul = 50,
    fdiv = 51,
    fsqrt = 52,
    fmin = 53,
    fmax = 54,
    fneg = 55,
    fabs = 56,
    fceil = 57,
    ffloor = 58,
    fnearest = 59,
    ftrunc = 60,
    fcopysign = 61,

    // Comparisons, selects & conversions
    icmp_eq = 64,
    icmp_ne = 65,
    icmp_slt = 66,
    icmp_sle = 67,
    icmp_sgt = 68,
    icmp_sge = 69,
    icmp_ult = 70,
    icmp_ule = 71,
    icmp_ugt = 72,
    icmp_uge = 73,
    fcmp_eq = 74,
    fcmp_ne = 75,
    fcmp_lt = 76,
    fcmp_le = 77,
    fcmp_gt = 78,
    fcmp_ge = 79,
    select = 80,
    sext = 81,
    zext = 82,
    trunc = 83,
    bitcast = 84,
    fcvt_from_sint = 85,
    fcvt_from_uint = 86,
    fcvt_to_sint = 87,
    fcvt_to_uint = 88,
    fpromote = 89,
    fdemote = 90,
    extend8_s = 91,
    extend16_s = 92,
    extend32_s = 93,
    fcvt_to_sint_sat = 94,
    fcvt_to_uint_sat = 95,

    // Vector (v128)
    v128_splat = 96,
    v128_add = 97,
    v128_sub = 98,
    v128_mul = 99,
    v128_bit_and = 100,
    v128_bit_or = 101,
    v128_bit_xor = 102,
    v128_shuffle = 103,
    v128_extract_lane = 104,
    v128_replace_lane = 105,

    // Boxing, narrowing & speculative guards
    box_i32 = 112,
    box_f64 = 113,
    box_gcref = 114,
    unbox_i32 = 115,
    unbox_f64 = 116,
    unbox_gcref = 117,
    guard_tag = 118,
    guard_shape = 119,
    guard_itab = 120,
    guard_nonnull = 121,
    guard_bounds = 122,
    guard_true = 123,

    // Managed Heap & inline caches
    gc_alloc = 128,
    gc_alloc_array = 129,
    gc_load_field = 130,
    gc_store_field = 131,
    gc_load_elem = 132,
    gc_store_elem = 133,
    gc_barrier = 134,
    ic_get_prop = 135,
    ic_set_prop = 136,
    ic_get_elem = 137,
    ic_call_dyn = 138,
    go_chan_send = 139,
    go_chan_recv = 140,
    go_select = 141,
    go_defer_push = 142,

    // Linear & Virtual Memory (invisible to GC)
    lin_load = 160,
    lin_store = 161,
    lin_memory_size = 162,
    lin_memory_grow = 163,
    lin_memory_copy = 164,
    lin_memory_fill = 165,
    lin_atomic_rmw = 166,
    lin_atomic_cmpxchg = 167,
    tlb_load = 168,
    tlb_store = 169,
    tlb_ic_ivau = 170,
    lin_load8_s = 171,
    lin_load8_u = 172,
    lin_load16_s = 173,
    lin_load16_u = 174,
    lin_load32_s = 175,
    lin_load32_u = 176,
    lin_store8 = 177,
    lin_store16 = 178,
    lin_store32 = 179,

    // Control flow & implicit suspension
    br = 192,
    br_if = 193,
    br_table = 194,
    call = 195,
    call_indirect = 196,
    tail_call = 197,
    ret = 198,
    trap = 199,
    safepoint_poll = 200,
    call_host = 201,

    // Host-native flat-PIC bare-metal ops (for PALs & host-ABI modules)
    host_load = 208,
    host_load8_s = 209,
    host_load8_u = 210,
    host_load16_s = 211,
    host_load16_u = 212,
    host_load32_s = 213,
    host_load32_u = 214,
    host_store = 215,
    host_store8 = 216,
    host_store16 = 217,
    host_store32 = 218,
    host_atomic_rmw = 219,
    host_atomic_cmpxchg = 220,
    blob_origin = 221,
    blob_data_addr = 222,
    host_syscall = 223,
    host_barrier = 224,
    host_stack_addr = 225,

    pub inline fn isTerminator(self: Opcode) bool {
        return switch (self) {
            .br, .br_if, .br_table, .tail_call, .ret, .trap => true,
            else => false,
        };
    }

    pub inline fn isSafepoint(self: Opcode) bool {
        return switch (self) {
            .safepoint_poll,
            .call,
            .call_indirect,
            .call_host,
            .gc_alloc,
            .gc_alloc_array,
            .ic_get_prop,
            .ic_set_prop,
            .ic_get_elem,
            .ic_call_dyn,
            .go_chan_send,
            .go_chan_recv,
            .go_select,
            .tlb_load,
            .tlb_store,
            .guard_tag,
            .guard_shape,
            .guard_itab,
            .guard_nonnull,
            .guard_bounds,
            .guard_true,
            => true,
            else => false,
        };
    }

    pub inline fn isCommutative(self: Opcode) bool {
        return switch (self) {
            .add,
            .mul,
            .bit_and,
            .bit_or,
            .bit_xor,
            .add_ovf,
            .mul_ovf,
            .fadd,
            .fmul,
            .fmin,
            .fmax,
            .icmp_eq,
            .icmp_ne,
            .fcmp_eq,
            .fcmp_ne,
            => true,
            else => false,
        };
    }

    pub inline fn defaultFlags(self: Opcode) InstFlags {
        return .{
            .commutative = self.isCommutative(),
            .can_fault = switch (self) {
                .sdiv,
                .udiv,
                .srem,
                .urem,
                .lin_load,
                .lin_store,
                .lin_load8_s,
                .lin_load8_u,
                .lin_load16_s,
                .lin_load16_u,
                .lin_load32_s,
                .lin_load32_u,
                .lin_store8,
                .lin_store16,
                .lin_store32,
                .tlb_load,
                .tlb_store,
                .host_load,
                .host_load8_s,
                .host_load8_u,
                .host_load16_s,
                .host_load16_u,
                .host_load32_s,
                .host_load32_u,
                .host_store,
                .host_store8,
                .host_store16,
                .host_store32,
                .host_atomic_rmw,
                .host_atomic_cmpxchg,
                .trap,
                => true,
                else => false,
            },
            .is_safepoint = self.isSafepoint(),
            .has_side_effect = switch (self) {
                .local_set,
                .global_set,
                .gc_store_field,
                .gc_store_elem,
                .gc_barrier,
                .ic_set_prop,
                .ic_call_dyn,
                .lin_store,
                .lin_store8,
                .lin_store16,
                .lin_store32,
                .lin_memory_grow,
                .lin_memory_copy,
                .lin_memory_fill,
                .lin_atomic_rmw,
                .lin_atomic_cmpxchg,
                .tlb_store,
                .tlb_ic_ivau,
                .host_store,
                .host_store8,
                .host_store16,
                .host_store32,
                .host_atomic_rmw,
                .host_atomic_cmpxchg,
                .host_syscall,
                .host_barrier,
                .call,
                .call_indirect,
                .tail_call,
                .call_host,
                .safepoint_poll,
                .trap,
                .ret,
                .br,
                .br_if,
                .br_table,
                => true,
                else => false,
            },
            .is_terminator = self.isTerminator(),
        };
    }
};

pub const SrkInst = extern struct {
    op: Opcode,
    ty: types.SrkType,
    flags: InstFlags,
    arg0: ValueId = .none,
    arg1: ValueId = .none,
    aux: u32 = 0,
};

comptime {
    if (@sizeOf(SrkInst) != 16) @compileError("SrkInst must be exactly 16 bytes");
}

test "SrkInst layout is 16 bytes and opcode properties classify correctly" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(SrkInst));
    try std.testing.expect(Opcode.add.isCommutative());
    try std.testing.expect(!Opcode.sub.isCommutative());
    try std.testing.expect(Opcode.call_host.isSafepoint());
    try std.testing.expect(Opcode.safepoint_poll.isSafepoint());
    try std.testing.expect(Opcode.guard_tag.isSafepoint());
    try std.testing.expect(!Opcode.add.isSafepoint());
    try std.testing.expect(Opcode.br_if.isTerminator());
    try std.testing.expect(!Opcode.call.isTerminator());
}
