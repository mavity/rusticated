//! Little-endian binary wire format (`SRKW` v1) for SRK modules.
//! Shared between the Zig Hourglass runtime/DDLJ engine and Rust
//! `rustc_codegen_srk`. Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("func.zig");
const op_mod = @import("opcode.zig");
const types = @import("types.zig");

pub const MAGIC = [4]u8{ 'S', 'R', 'K', 'W' };
pub const VERSION: u16 = 1;

pub const FLAG_DATA_SLAB_IN_LINEAR_MEM: u16 = 1 << 0;

pub const SymbolKind = enum(u8) {
    fn_def = 0,
    data_def = 1,
    fn_export = 2,
    data_export = 3,
    fn_import = 4,
    data_import = 5,
};

pub const WireHeader = extern struct {
    magic: [4]u8 = MAGIC,
    version: u16 = VERSION,
    flags: u16 = FLAG_DATA_SLAB_IN_LINEAR_MEM,
    func_count: u32 = 0,
    func_table_len: u32 = 0,
    data_slab_len: u32 = 0,
    data_slab_align: u32 = 8,
    symbol_count: u32 = 0,
    host_import_count: u32 = 0,
};

pub const WireFuncHeader = extern struct {
    id: u32 = 0,
    param_count: u16 = 0,
    local_count: u16 = 0,
    result_type: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
    inst_count: u32 = 0,
    block_count: u32 = 0,
    const_u64_count: u32 = 0,
    const_v128_count: u32 = 0,
    arg_pool_count: u32 = 0,
    call_span_count: u32 = 0,
    edge_span_count: u32 = 0,
    br_table_count: u32 = 0,
    br_target_count: u32 = 0,
    value_fact_count: u32 = 0,
};

comptime {
    if (@sizeOf(WireHeader) != 32) @compileError("WireHeader must be 32 bytes");
    if (@sizeOf(WireFuncHeader) != 52) @compileError("WireFuncHeader must be 52 bytes");
    if (@sizeOf(op_mod.SrkInst) != 16) @compileError("SrkInst must be 16 bytes");
    if (@sizeOf(func_mod.SrkBlock) != 24) @compileError("SrkBlock must be 24 bytes");
    if (@sizeOf(func_mod.CallArgsSpan) != 8) @compileError("CallArgsSpan must be 8 bytes");
    if (@sizeOf(func_mod.EdgeArgsSpan) != 8) @compileError("EdgeArgsSpan must be 8 bytes");
    if (@sizeOf(func_mod.BrTableSpan) != 12) @compileError("BrTableSpan must be 12 bytes");
    if (@sizeOf(func_mod.ValueFact) != 24) @compileError("ValueFact must be 24 bytes");
}

pub const HostImport = struct {
    host_id: u16 = 0,
    name: arena_mod.PalVec(u8) = .{},

    pub fn deinit(self: *HostImport, arena: *arena_mod.PalArena) void {
        self.name.deinit(arena);
    }
};

pub const Symbol = struct {
    kind: SymbolKind = .fn_def,
    flags: u8 = 0,
    target_idx: u32 = 0,
    name: arena_mod.PalVec(u8) = .{},

    pub fn deinit(self: *Symbol, arena: *arena_mod.PalArena) void {
        self.name.deinit(arena);
    }
};

pub const SrkModule = struct {
    flags: u16 = FLAG_DATA_SLAB_IN_LINEAR_MEM,
    data_slab_align: u32 = 8,
    data_slab: arena_mod.PalVec(u8) = .{},
    func_table: arena_mod.PalVec(u32) = .{},
    host_imports: arena_mod.PalVec(HostImport) = .{},
    symbols: arena_mod.PalVec(Symbol) = .{},
    funcs: arena_mod.PalVec(func_mod.SrkFunc) = .{},

    pub fn deinit(self: *SrkModule, arena: *arena_mod.PalArena) void {
        self.data_slab.deinit(arena);
        self.func_table.deinit(arena);
        for (self.host_imports.items) |*imp| imp.deinit(arena);
        self.host_imports.deinit(arena);
        for (self.symbols.items) |*sym| sym.deinit(arena);
        self.symbols.deinit(arena);
        for (self.funcs.items) |*f| f.deinit(arena);
        self.funcs.deinit(arena);
    }
};

fn appendU8(out: *arena_mod.PalVec(u8), arena: *arena_mod.PalArena, v: u8) bool {
    return out.append(arena, v);
}

fn appendU16(out: *arena_mod.PalVec(u8), arena: *arena_mod.PalArena, v: u16) bool {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    return out.appendSlice(arena, &b);
}

fn appendU32(out: *arena_mod.PalVec(u8), arena: *arena_mod.PalArena, v: u32) bool {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    return out.appendSlice(arena, &b);
}

fn appendI64(out: *arena_mod.PalVec(u8), arena: *arena_mod.PalArena, v: i64) bool {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, v, .little);
    return out.appendSlice(arena, &b);
}

fn appendU64(out: *arena_mod.PalVec(u8), arena: *arena_mod.PalArena, v: u64) bool {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    return out.appendSlice(arena, &b);
}

pub fn encode(mod: *const SrkModule, arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8)) errors.VmError {
    if (mod.funcs.items.len > std.math.maxInt(u32) or
        mod.func_table.items.len > std.math.maxInt(u32) or
        mod.data_slab.items.len > std.math.maxInt(u32) or
        mod.symbols.items.len > std.math.maxInt(u32) or
        mod.host_imports.items.len > std.math.maxInt(u32))
    {
        return .invalid_srk;
    }

    if (!out.appendSlice(arena, &MAGIC)) return .out_of_memory;
    if (!appendU16(out, arena, VERSION)) return .out_of_memory;
    if (!appendU16(out, arena, mod.flags)) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.funcs.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.func_table.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.data_slab.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, mod.data_slab_align)) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.symbols.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.host_imports.items.len))) return .out_of_memory;

    // 1. data_slab
    if (mod.data_slab.items.len > 0) {
        if (!out.appendSlice(arena, mod.data_slab.items)) return .out_of_memory;
    }

    // 2. func_table
    for (mod.func_table.items) |fn_idx| {
        if (!appendU32(out, arena, fn_idx)) return .out_of_memory;
    }

    // 3. host_imports
    for (mod.host_imports.items) |*imp| {
        if (imp.name.items.len > std.math.maxInt(u16)) return .invalid_srk;
        if (!appendU16(out, arena, imp.host_id)) return .out_of_memory;
        if (!appendU16(out, arena, @intCast(imp.name.items.len))) return .out_of_memory;
        if (!out.appendSlice(arena, imp.name.items)) return .out_of_memory;
    }

    // 4. symbols
    for (mod.symbols.items) |*sym| {
        if (sym.name.items.len > std.math.maxInt(u16)) return .invalid_srk;
        if (!appendU8(out, arena, @intFromEnum(sym.kind))) return .out_of_memory;
        if (!appendU8(out, arena, sym.flags)) return .out_of_memory;
        if (!appendU16(out, arena, @intCast(sym.name.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, sym.target_idx)) return .out_of_memory;
        if (!out.appendSlice(arena, sym.name.items)) return .out_of_memory;
    }

    // 5. funcs
    for (mod.funcs.items) |*f| {
        if (!appendU32(out, arena, f.id)) return .out_of_memory;
        if (!appendU16(out, arena, f.param_count)) return .out_of_memory;
        if (!appendU16(out, arena, f.local_count)) return .out_of_memory;
        if (!appendU8(out, arena, @intFromEnum(f.result_type))) return .out_of_memory;
        if (!out.appendSlice(arena, &.{ 0, 0, 0 })) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.insts.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.blocks.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.const_u64.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.const_v128.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.arg_pool.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.call_spans.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.edge_spans.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.br_tables.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.br_targets.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, @intCast(f.value_facts.items.len))) return .out_of_memory;

        for (f.insts.items) |inst| {
            if (!appendU16(out, arena, @intFromEnum(inst.op))) return .out_of_memory;
            if (!appendU8(out, arena, @intFromEnum(inst.ty))) return .out_of_memory;
            if (!appendU8(out, arena, @bitCast(inst.flags))) return .out_of_memory;
            if (!appendU32(out, arena, @intFromEnum(inst.arg0))) return .out_of_memory;
            if (!appendU32(out, arena, @intFromEnum(inst.arg1))) return .out_of_memory;
            if (!appendU32(out, arena, inst.aux)) return .out_of_memory;
        }
        for (f.blocks.items) |blk| {
            if (!appendU32(out, arena, blk.first_inst)) return .out_of_memory;
            if (!appendU32(out, arena, blk.inst_count)) return .out_of_memory;
            if (!appendU32(out, arena, blk.param_start)) return .out_of_memory;
            if (!appendU16(out, arena, blk.param_count)) return .out_of_memory;
            if (!appendU16(out, arena, blk.succ_count)) return .out_of_memory;
            if (!appendU32(out, arena, @intFromEnum(blk.succ0))) return .out_of_memory;
            if (!appendU32(out, arena, @intFromEnum(blk.succ1))) return .out_of_memory;
        }
        for (f.const_u64.items) |v| {
            if (!appendU64(out, arena, v)) return .out_of_memory;
        }
        for (f.const_v128.items) |v| {
            if (!appendU64(out, arena, v[0])) return .out_of_memory;
            if (!appendU64(out, arena, v[1])) return .out_of_memory;
        }
        for (f.arg_pool.items) |v| {
            if (!appendU32(out, arena, @intFromEnum(v))) return .out_of_memory;
        }
        for (f.call_spans.items) |sp| {
            if (!appendU32(out, arena, sp.start)) return .out_of_memory;
            if (!appendU16(out, arena, sp.count)) return .out_of_memory;
            if (!appendU16(out, arena, sp.target_id)) return .out_of_memory;
        }
        for (f.edge_spans.items) |sp| {
            if (!appendU32(out, arena, sp.start)) return .out_of_memory;
            if (!appendU16(out, arena, sp.count)) return .out_of_memory;
            if (!appendU16(out, arena, sp.target_block)) return .out_of_memory;
        }
        for (f.br_tables.items) |tb| {
            if (!appendU32(out, arena, tb.start)) return .out_of_memory;
            if (!appendU32(out, arena, tb.count)) return .out_of_memory;
            if (!appendU32(out, arena, tb.default_target)) return .out_of_memory;
        }
        for (f.br_targets.items) |t| {
            if (!appendU32(out, arena, t)) return .out_of_memory;
        }
        for (f.value_facts.items) |vf| {
            if (!appendU32(out, arena, @intFromEnum(vf.val_id))) return .out_of_memory;
            if (!appendU8(out, arena, @bitCast(vf.flags))) return .out_of_memory;
            if (!out.appendSlice(arena, &.{ 0, 0, 0 })) return .out_of_memory;
            if (!appendI64(out, arena, vf.min_i64)) return .out_of_memory;
            if (!appendI64(out, arena, vf.max_i64)) return .out_of_memory;
        }
    }

    return .none;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, n: usize) ?[]const u8 {
        const end = std.math.add(usize, self.pos, n) catch return null;
        if (end > self.bytes.len) return null;
        const s = self.bytes[self.pos..end];
        self.pos = end;
        return s;
    }

    fn readU8(self: *Reader) ?u8 {
        const s = self.take(1) orelse return null;
        return s[0];
    }

    fn readU16(self: *Reader) ?u16 {
        const s = self.take(2) orelse return null;
        return std.mem.readInt(u16, s[0..2], .little);
    }

    fn readU32(self: *Reader) ?u32 {
        const s = self.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }

    fn readU64(self: *Reader) ?u64 {
        const s = self.take(8) orelse return null;
        return std.mem.readInt(u64, s[0..8], .little);
    }

    fn readI64(self: *Reader) ?i64 {
        const s = self.take(8) orelse return null;
        return std.mem.readInt(i64, s[0..8], .little);
    }
};

pub fn decode(bytes: []const u8, arena: *arena_mod.PalArena, out: *SrkModule) errors.VmError {
    var r = Reader{ .bytes = bytes };
    const magic = r.take(4) orelse return .invalid_srk;
    if (!std.mem.eql(u8, magic, &MAGIC)) return .invalid_srk;
    const version = r.readU16() orelse return .invalid_srk;
    if (version != VERSION) return .invalid_srk;
    const flags = r.readU16() orelse return .invalid_srk;
    const func_count = r.readU32() orelse return .invalid_srk;
    const func_table_len = r.readU32() orelse return .invalid_srk;
    const data_slab_len = r.readU32() orelse return .invalid_srk;
    const data_slab_align = r.readU32() orelse return .invalid_srk;
    const symbol_count = r.readU32() orelse return .invalid_srk;
    const host_import_count = r.readU32() orelse return .invalid_srk;

    if (data_slab_align == 0 or (data_slab_align & (data_slab_align - 1)) != 0) {
        return .invalid_srk;
    }

    var mod: SrkModule = .{
        .flags = flags,
        .data_slab_align = data_slab_align,
    };
    errdefer mod.deinit(arena);

    const slab = r.take(data_slab_len) orelse return .invalid_srk;
    if (slab.len > 0) {
        if (!mod.data_slab.appendSlice(arena, slab)) return .out_of_memory;
    }

    var i: u32 = 0;
    while (i < func_table_len) : (i += 1) {
        const fn_idx = r.readU32() orelse return .invalid_srk;
        if (fn_idx >= func_count) return .invalid_function_id;
        if (!mod.func_table.append(arena, fn_idx)) return .out_of_memory;
    }

    i = 0;
    while (i < host_import_count) : (i += 1) {
        const host_id = r.readU16() orelse return .invalid_srk;
        const name_len = r.readU16() orelse return .invalid_srk;
        const name_bytes = r.take(name_len) orelse return .invalid_srk;
        var imp: HostImport = .{ .host_id = host_id };
        if (!imp.name.appendSlice(arena, name_bytes)) return .out_of_memory;
        if (!mod.host_imports.append(arena, imp)) {
            imp.deinit(arena);
            return .out_of_memory;
        }
    }

    i = 0;
    while (i < symbol_count) : (i += 1) {
        const kind_raw = r.readU8() orelse return .invalid_srk;
        if (kind_raw > @intFromEnum(SymbolKind.data_import)) return .invalid_srk;
        const sym_flags = r.readU8() orelse return .invalid_srk;
        const name_len = r.readU16() orelse return .invalid_srk;
        const target_idx = r.readU32() orelse return .invalid_srk;
        const name_bytes = r.take(name_len) orelse return .invalid_srk;
        var sym: Symbol = .{
            .kind = @enumFromInt(kind_raw),
            .flags = sym_flags,
            .target_idx = target_idx,
        };
        if (!sym.name.appendSlice(arena, name_bytes)) return .out_of_memory;
        if (!mod.symbols.append(arena, sym)) {
            sym.deinit(arena);
            return .out_of_memory;
        }
    }

    i = 0;
    while (i < func_count) : (i += 1) {
        const fid = r.readU32() orelse return .invalid_srk;
        const param_count = r.readU16() orelse return .invalid_srk;
        const local_count = r.readU16() orelse return .invalid_srk;
        const result_ty_raw = r.readU8() orelse return .invalid_srk;
        if (result_ty_raw > @intFromEnum(types.SrkType.dyn_val)) return .invalid_srk;
        _ = r.take(3) orelse return .invalid_srk;

        const inst_count = r.readU32() orelse return .invalid_srk;
        const block_count = r.readU32() orelse return .invalid_srk;
        const const_u64_count = r.readU32() orelse return .invalid_srk;
        const const_v128_count = r.readU32() orelse return .invalid_srk;
        const arg_pool_count = r.readU32() orelse return .invalid_srk;
        const call_span_count = r.readU32() orelse return .invalid_srk;
        const edge_span_count = r.readU32() orelse return .invalid_srk;
        const br_table_count = r.readU32() orelse return .invalid_srk;
        const br_target_count = r.readU32() orelse return .invalid_srk;
        const value_fact_count = r.readU32() orelse return .invalid_srk;

        var f: func_mod.SrkFunc = .{
            .id = fid,
            .param_count = param_count,
            .local_count = local_count,
            .result_type = @enumFromInt(result_ty_raw),
        };
        errdefer f.deinit(arena);

        var j: u32 = 0;
        while (j < inst_count) : (j += 1) {
            const op_raw = r.readU16() orelse return .invalid_srk;
            const ty_raw = r.readU8() orelse return .invalid_srk;
            if (ty_raw > @intFromEnum(types.SrkType.dyn_val)) return .invalid_srk;
            const iflags = r.readU8() orelse return .invalid_srk;
            const arg0 = r.readU32() orelse return .invalid_srk;
            const arg1 = r.readU32() orelse return .invalid_srk;
            const aux = r.readU32() orelse return .invalid_srk;
            if (!f.insts.append(arena, .{
                .op = @enumFromInt(op_raw),
                .ty = @enumFromInt(ty_raw),
                .flags = @bitCast(iflags),
                .arg0 = @enumFromInt(arg0),
                .arg1 = @enumFromInt(arg1),
                .aux = aux,
            })) return .out_of_memory;
        }
        j = 0;
        while (j < block_count) : (j += 1) {
            const first_inst = r.readU32() orelse return .invalid_srk;
            const b_inst_count = r.readU32() orelse return .invalid_srk;
            const param_start = r.readU32() orelse return .invalid_srk;
            const b_param_count = r.readU16() orelse return .invalid_srk;
            const succ_count = r.readU16() orelse return .invalid_srk;
            const succ0 = r.readU32() orelse return .invalid_srk;
            const succ1 = r.readU32() orelse return .invalid_srk;
            if (!f.blocks.append(arena, .{
                .first_inst = first_inst,
                .inst_count = b_inst_count,
                .param_start = param_start,
                .param_count = b_param_count,
                .succ_count = succ_count,
                .succ0 = @enumFromInt(succ0),
                .succ1 = @enumFromInt(succ1),
            })) return .out_of_memory;
        }
        j = 0;
        while (j < const_u64_count) : (j += 1) {
            const v = r.readU64() orelse return .invalid_srk;
            if (!f.const_u64.append(arena, v)) return .out_of_memory;
        }
        j = 0;
        while (j < const_v128_count) : (j += 1) {
            const lo = r.readU64() orelse return .invalid_srk;
            const hi = r.readU64() orelse return .invalid_srk;
            if (!f.const_v128.append(arena, .{ lo, hi })) return .out_of_memory;
        }
        j = 0;
        while (j < arg_pool_count) : (j += 1) {
            const v = r.readU32() orelse return .invalid_srk;
            if (!f.arg_pool.append(arena, @enumFromInt(v))) return .out_of_memory;
        }
        j = 0;
        while (j < call_span_count) : (j += 1) {
            const start = r.readU32() orelse return .invalid_srk;
            const count = r.readU16() orelse return .invalid_srk;
            const target_id = r.readU16() orelse return .invalid_srk;
            if (!f.call_spans.append(arena, .{
                .start = start,
                .count = count,
                .target_id = target_id,
            })) return .out_of_memory;
        }
        j = 0;
        while (j < edge_span_count) : (j += 1) {
            const start = r.readU32() orelse return .invalid_srk;
            const count = r.readU16() orelse return .invalid_srk;
            const target_block = r.readU16() orelse return .invalid_srk;
            if (!f.edge_spans.append(arena, .{
                .start = start,
                .count = count,
                .target_block = target_block,
            })) return .out_of_memory;
        }
        j = 0;
        while (j < br_table_count) : (j += 1) {
            const start = r.readU32() orelse return .invalid_srk;
            const count = r.readU32() orelse return .invalid_srk;
            const default_target = r.readU32() orelse return .invalid_srk;
            if (!f.br_tables.append(arena, .{
                .start = start,
                .count = count,
                .default_target = default_target,
            })) return .out_of_memory;
        }
        j = 0;
        while (j < br_target_count) : (j += 1) {
            const t = r.readU32() orelse return .invalid_srk;
            if (!f.br_targets.append(arena, t)) return .out_of_memory;
        }
        j = 0;
        while (j < value_fact_count) : (j += 1) {
            const val_id = r.readU32() orelse return .invalid_srk;
            const fflags = r.readU8() orelse return .invalid_srk;
            _ = r.take(3) orelse return .invalid_srk;
            const min_i64 = r.readI64() orelse return .invalid_srk;
            const max_i64 = r.readI64() orelse return .invalid_srk;
            if (!f.value_facts.append(arena, .{
                .val_id = @enumFromInt(val_id),
                .flags = @bitCast(fflags),
                .min_i64 = min_i64,
                .max_i64 = max_i64,
            })) return .out_of_memory;
        }
        f.sortFacts();

        if (!mod.funcs.append(arena, f)) {
            f.deinit(arena);
            return .out_of_memory;
        }
    }

    if (r.pos != bytes.len) return .invalid_srk;
    out.* = mod;
    return .none;
}

test "SRKW wire format round-trips module with data slab, func table, symbols, and value facts" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);

    try std.testing.expect(mod.data_slab.appendSlice(&arena, "hello\x00\x00\x00"));
    try std.testing.expect(mod.func_table.append(&arena, 0));

    var imp: HostImport = .{ .host_id = 7 };
    try std.testing.expect(imp.name.appendSlice(&arena, "env.write"));
    try std.testing.expect(mod.host_imports.append(&arena, imp));

    var sym: Symbol = .{ .kind = .fn_export, .target_idx = 0 };
    try std.testing.expect(sym.name.appendSlice(&arena, "add_one"));
    try std.testing.expect(mod.symbols.append(&arena, sym));

    var f: func_mod.SrkFunc = .{ .id = 0, .param_count = 1, .result_type = .i32 };
    const entry = f.createBlock(&arena).?;
    const p0 = f.emitBlockParam(&arena, entry, .i32).?;
    const one = f.emitConstI32(&arena, entry, 1).?;
    const sum = f.emitBinary(&arena, entry, .add, .i32, p0, one).?;
    _ = f.emitRet(&arena, entry, sum).?;
    try std.testing.expect(f.setFactFlags(&arena, p0, .{ .non_negative = true }));
    try std.testing.expect(f.setFactRange(&arena, p0, 0, 100));
    try std.testing.expect(mod.funcs.append(&arena, f));

    var buf: arena_mod.PalVec(u8) = .{};
    defer buf.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, encode(&mod, &arena, &buf));

    var decoded: SrkModule = .{};
    defer decoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(buf.items, &arena, &decoded));

    try std.testing.expectEqualStrings("hello\x00\x00\x00", decoded.data_slab.items);
    try std.testing.expectEqual(@as(usize, 1), decoded.func_table.items.len);
    try std.testing.expectEqual(@as(u32, 0), decoded.func_table.items[0]);
    try std.testing.expectEqual(@as(usize, 1), decoded.host_imports.items.len);
    try std.testing.expectEqualStrings("env.write", decoded.host_imports.items[0].name.items);
    try std.testing.expectEqual(@as(usize, 1), decoded.symbols.items.len);
    try std.testing.expectEqualStrings("add_one", decoded.symbols.items[0].name.items);
    try std.testing.expectEqual(@as(usize, 1), decoded.funcs.items.len);
    try std.testing.expectEqual(@as(usize, 4), decoded.funcs.items[0].insts.items.len);
    const fact = decoded.funcs.items[0].getFactRange(p0).?;
    try std.testing.expectEqual(@as(i64, 0), fact.min);
    try std.testing.expectEqual(@as(i64, 100), fact.max);
    try std.testing.expect(decoded.funcs.items[0].getFactFlags(p0).non_negative);
}

test "SRKW decode rejects bad magic, bad alignment, and truncated buffers" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var out: SrkModule = .{};
    try std.testing.expectEqual(errors.VmError.invalid_srk, decode("NOPE", &arena, &out));

    var bad: [32]u8 = @splat(0);
    @memcpy(bad[0..4], &MAGIC);
    std.mem.writeInt(u16, bad[4..6], VERSION, .little);
    std.mem.writeInt(u32, bad[20..24], 3, .little);
    try std.testing.expectEqual(errors.VmError.invalid_srk, decode(&bad, &arena, &out));

    try std.testing.expectEqual(errors.VmError.invalid_srk, decode(bad[0..20], &arena, &out));
}
