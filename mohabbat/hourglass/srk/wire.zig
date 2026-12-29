//! Little-endian binary wire format (`SRKW` v3) for SRK modules.
//! Shared between the Zig Hourglass runtime/DDLJ engine and Rust
//! `rustc_codegen_srk`. Zero relocations; backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../core/arena.zig");
const errors = @import("../core/errors.zig");
const func_mod = @import("func.zig");
const op_mod = @import("opcode.zig");
const types = @import("types.zig");

pub const MAGIC = [4]u8{ 'S', 'R', 'K', 'W' };
pub const VERSION: u16 = 4;
const V3_VERSION: u16 = 3;
const PREVIOUS_VERSION: u16 = 2;
const LEGACY_VERSION: u16 = 1;
pub const NO_ENTRY: u32 = 0xFFFF_FFFF;

pub const FLAG_DATA_SLAB_IN_LINEAR_MEM: u16 = 1 << 0;
pub const FLAG_HOST_NATIVE_PIC: u16 = 1 << 1;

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
    link_fixup_count: u32 = 0,
    entry_func_id: u32 = NO_ENTRY,
    data_slab_base_offset: u32 = 0,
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
    if (@sizeOf(WireHeader) != 44) @compileError("WireHeader must be 44 bytes");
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

pub const LinkFixupSource = enum(u8) {
    data_slab = 0,
    function_const_u64 = 1,
};

pub const LinkFixupTarget = enum(u8) {
    slab_offset = 0,
    data_symbol = 1,
    func_table_slot = 2,
};

pub const LinkFixup = struct {
    source: LinkFixupSource = .data_slab,
    width: u8 = 8,
    target: LinkFixupTarget = .slab_offset,
    source_func_id: u32 = 0,
    source_idx: u32 = 0,
    target_idx: u32 = 0,
    addend: i64 = 0,
};

pub const SrkModule = struct {
    flags: u16 = FLAG_DATA_SLAB_IN_LINEAR_MEM,
    data_slab_align: u32 = 8,
    entry_func_id: u32 = NO_ENTRY,
    data_slab_base_offset: u32 = 0,
    data_slab: arena_mod.PalVec(u8) = .{},
    func_table: arena_mod.PalVec(u32) = .{},
    host_imports: arena_mod.PalVec(HostImport) = .{},
    symbols: arena_mod.PalVec(Symbol) = .{},
    link_fixups: arena_mod.PalVec(LinkFixup) = .{},
    funcs: arena_mod.PalVec(func_mod.SrkFunc) = .{},

    pub fn deinit(self: *SrkModule, arena: *arena_mod.PalArena) void {
        self.data_slab.deinit(arena);
        self.func_table.deinit(arena);
        for (self.host_imports.items) |*imp| imp.deinit(arena);
        self.host_imports.deinit(arena);
        for (self.symbols.items) |*sym| sym.deinit(arena);
        self.symbols.deinit(arena);
        self.link_fixups.deinit(arena);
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

fn hasFunctionRef(mod: *const SrkModule, id: u32) bool {
    for (mod.funcs.items) |func| {
        if (func.id == id) return true;
    }
    for (mod.symbols.items) |symbol| {
        if (symbol.kind == .fn_import and symbol.target_idx == id) return true;
    }
    return false;
}

fn validateLinkFixups(mod: *const SrkModule) bool {
    for (mod.link_fixups.items, 0..) |fixup, i| {
        switch (fixup.source) {
            .data_slab => {
                if (fixup.source_func_id != 0 or (fixup.width != 4 and fixup.width != 8)) return false;
                const source_end = std.math.add(u32, fixup.source_idx, @as(u32, fixup.width)) catch return false;
                if (@as(usize, source_end) > mod.data_slab.items.len) return false;
            },
            .function_const_u64 => {
                if (fixup.width != 8) return false;
                var found = false;
                for (mod.funcs.items) |func| {
                    if (func.id == fixup.source_func_id and
                        @as(usize, fixup.source_idx) < func.const_u64.items.len)
                    {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            },
        }

        for (mod.link_fixups.items[0..i]) |prior| {
            if (prior.source != fixup.source or prior.source_func_id != fixup.source_func_id) continue;
            if (fixup.source == .function_const_u64) {
                if (prior.source_idx == fixup.source_idx) return false;
            } else {
                const prior_end = std.math.add(u32, prior.source_idx, @as(u32, prior.width)) catch return false;
                const source_end = std.math.add(u32, fixup.source_idx, @as(u32, fixup.width)) catch return false;
                if (prior.source_idx < source_end and fixup.source_idx < prior_end) return false;
            }
        }

        switch (fixup.target) {
            .slab_offset => {
                if (@as(usize, fixup.target_idx) > mod.data_slab.items.len) return false;
                const resolved = std.math.add(i64, @intCast(fixup.target_idx), fixup.addend) catch return false;
                if (resolved < 0 or resolved > @as(i64, @intCast(mod.data_slab.items.len))) return false;
            },
            .data_symbol => {
                if (@as(usize, fixup.target_idx) >= mod.symbols.items.len) return false;
                const symbol = mod.symbols.items[fixup.target_idx];
                if (symbol.kind != .data_def and
                    symbol.kind != .data_export and
                    symbol.kind != .data_import)
                {
                    return false;
                }
                if (symbol.kind != .data_import) {
                    if (@as(usize, symbol.target_idx) > mod.data_slab.items.len) return false;
                    const resolved = std.math.add(i64, @intCast(symbol.target_idx), fixup.addend) catch return false;
                    if (resolved < 0 or resolved > @as(i64, @intCast(mod.data_slab.items.len))) return false;
                }
            },
            .func_table_slot => {
                if (@as(usize, fixup.target_idx) >= mod.func_table.items.len) return false;
                const resolved = std.math.add(i64, @intCast(fixup.target_idx), fixup.addend) catch return false;
                if (resolved < 0 or resolved >= @as(i64, @intCast(mod.func_table.items.len))) return false;
            },
        }
    }
    return true;
}

pub fn encode(mod: *const SrkModule, arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8)) errors.VmError {
    if (mod.funcs.items.len > std.math.maxInt(u32) or
        mod.func_table.items.len > std.math.maxInt(u32) or
        mod.data_slab.items.len > std.math.maxInt(u32) or
        mod.symbols.items.len > std.math.maxInt(u32) or
        mod.host_imports.items.len > std.math.maxInt(u32) or
        mod.link_fixups.items.len > std.math.maxInt(u32))
    {
        return .invalid_srk;
    }
    if (!validateLinkFixups(mod)) return .invalid_srk;

    if (!out.appendSlice(arena, &MAGIC)) return .out_of_memory;
    if (!appendU16(out, arena, VERSION)) return .out_of_memory;
    if (!appendU16(out, arena, mod.flags)) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.funcs.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.func_table.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.data_slab.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, mod.data_slab_align)) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.symbols.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.host_imports.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, @intCast(mod.link_fixups.items.len))) return .out_of_memory;
    if (!appendU32(out, arena, mod.entry_func_id)) return .out_of_memory;
    if (!appendU32(out, arena, mod.data_slab_base_offset)) return .out_of_memory;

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
        if (!appendU8(out, arena, @backingInt(sym.kind))) return .out_of_memory;
        if (!appendU8(out, arena, sym.flags)) return .out_of_memory;
        if (!appendU16(out, arena, @intCast(sym.name.items.len))) return .out_of_memory;
        if (!appendU32(out, arena, sym.target_idx)) return .out_of_memory;
        if (!out.appendSlice(arena, sym.name.items)) return .out_of_memory;
    }

    // 5. link-time-only fixups
    for (mod.link_fixups.items) |fixup| {
        if (!appendU8(out, arena, @backingInt(fixup.source))) return .out_of_memory;
        if (!appendU8(out, arena, fixup.width)) return .out_of_memory;
        if (!appendU8(out, arena, @backingInt(fixup.target))) return .out_of_memory;
        if (!appendU8(out, arena, 0)) return .out_of_memory;
        if (!appendU32(out, arena, fixup.source_func_id)) return .out_of_memory;
        if (!appendU32(out, arena, fixup.source_idx)) return .out_of_memory;
        if (!appendU32(out, arena, fixup.target_idx)) return .out_of_memory;
        if (!appendI64(out, arena, fixup.addend)) return .out_of_memory;
    }

    // 6. funcs
    for (mod.funcs.items) |*f| {
        if (!appendU32(out, arena, f.id)) return .out_of_memory;
        if (!appendU16(out, arena, f.param_count)) return .out_of_memory;
        if (!appendU16(out, arena, f.local_count)) return .out_of_memory;
        if (!appendU8(out, arena, @backingInt(f.result_type))) return .out_of_memory;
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
            if (!appendU16(out, arena, @backingInt(inst.op))) return .out_of_memory;
            if (!appendU8(out, arena, @backingInt(inst.ty))) return .out_of_memory;
            if (!appendU8(out, arena, @bitCast(inst.flags))) return .out_of_memory;
            if (!appendU32(out, arena, @backingInt(inst.arg0))) return .out_of_memory;
            if (!appendU32(out, arena, @backingInt(inst.arg1))) return .out_of_memory;
            if (!appendU32(out, arena, inst.aux)) return .out_of_memory;
        }
        for (f.blocks.items) |blk| {
            if (!appendU32(out, arena, blk.first_inst)) return .out_of_memory;
            if (!appendU32(out, arena, blk.inst_count)) return .out_of_memory;
            if (!appendU32(out, arena, blk.param_start)) return .out_of_memory;
            if (!appendU16(out, arena, blk.param_count)) return .out_of_memory;
            if (!appendU16(out, arena, blk.succ_count)) return .out_of_memory;
            if (!appendU32(out, arena, @backingInt(blk.succ0))) return .out_of_memory;
            if (!appendU32(out, arena, @backingInt(blk.succ1))) return .out_of_memory;
        }
        for (f.const_u64.items) |v| {
            if (!appendU64(out, arena, v)) return .out_of_memory;
        }
        for (f.const_v128.items) |v| {
            if (!appendU64(out, arena, v[0])) return .out_of_memory;
            if (!appendU64(out, arena, v[1])) return .out_of_memory;
        }
        for (f.arg_pool.items) |v| {
            if (!appendU32(out, arena, @backingInt(v))) return .out_of_memory;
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
            if (!appendU32(out, arena, @backingInt(vf.val_id))) return .out_of_memory;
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
    if (version != VERSION and version != V3_VERSION and version != PREVIOUS_VERSION and version != LEGACY_VERSION) return .invalid_srk;
    const flags = r.readU16() orelse return .invalid_srk;
    const func_count = r.readU32() orelse return .invalid_srk;
    const func_table_len = r.readU32() orelse return .invalid_srk;
    const data_slab_len = r.readU32() orelse return .invalid_srk;
    const data_slab_align = r.readU32() orelse return .invalid_srk;
    const symbol_count = r.readU32() orelse return .invalid_srk;
    const host_import_count = r.readU32() orelse return .invalid_srk;
    const fixup_count = if (version >= PREVIOUS_VERSION)
        r.readU32() orelse return .invalid_srk
    else
        0;
    const entry_func_id: u32 = if (version >= VERSION)
        r.readU32() orelse return .invalid_srk
    else
        NO_ENTRY;
    const data_slab_base_offset: u32 = if (version >= VERSION)
        r.readU32() orelse return .invalid_srk
    else
        0;

    if (data_slab_align == 0 or (data_slab_align & (data_slab_align - 1)) != 0) {
        return .invalid_srk;
    }

    var mod: SrkModule = .{
        .flags = flags,
        .data_slab_align = data_slab_align,
        .entry_func_id = entry_func_id,
        .data_slab_base_offset = data_slab_base_offset,
    };
    errdefer mod.deinit(arena);

    const slab = r.take(data_slab_len) orelse return .invalid_srk;
    if (slab.len > 0) {
        if (!mod.data_slab.appendSlice(arena, slab)) return .out_of_memory;
    }

    var i: u32 = 0;
    while (i < func_table_len) : (i += 1) {
        const fn_idx = r.readU32() orelse return .invalid_srk;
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
        if (kind_raw > @backingInt(SymbolKind.data_import)) return .invalid_srk;
        const sym_flags = r.readU8() orelse return .invalid_srk;
        const name_len = r.readU16() orelse return .invalid_srk;
        const target_idx = r.readU32() orelse return .invalid_srk;
        const name_bytes = r.take(name_len) orelse return .invalid_srk;
        var sym: Symbol = .{
            .kind = @fromBackingInt(@intCast(kind_raw)),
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
    while (i < fixup_count) : (i += 1) {
        var fixup: LinkFixup = undefined;
        if (version >= V3_VERSION) {
            const source_raw = r.readU8() orelse return .invalid_srk;
            if (source_raw > @backingInt(LinkFixupSource.function_const_u64)) return .invalid_srk;
            const width = r.readU8() orelse return .invalid_srk;
            const target_raw = r.readU8() orelse return .invalid_srk;
            if (target_raw > @backingInt(LinkFixupTarget.func_table_slot)) return .invalid_srk;
            _ = r.readU8() orelse return .invalid_srk;
            fixup = .{
                .source = @fromBackingInt(@intCast(source_raw)),
                .width = width,
                .target = @fromBackingInt(@intCast(target_raw)),
                .source_func_id = r.readU32() orelse return .invalid_srk,
                .source_idx = r.readU32() orelse return .invalid_srk,
                .target_idx = r.readU32() orelse return .invalid_srk,
                .addend = r.readI64() orelse return .invalid_srk,
            };
        } else {
            const source_idx = r.readU32() orelse return .invalid_srk;
            const width = r.readU8() orelse return .invalid_srk;
            const target_raw = r.readU8() orelse return .invalid_srk;
            if (target_raw > @backingInt(LinkFixupTarget.data_symbol)) return .invalid_srk;
            _ = r.take(2) orelse return .invalid_srk;
            const target_idx = r.readU32() orelse return .invalid_srk;
            const addend_raw = r.readU32() orelse return .invalid_srk;
            fixup = .{
                .source = .data_slab,
                .width = width,
                .target = @fromBackingInt(@intCast(target_raw)),
                .source_idx = source_idx,
                .target_idx = target_idx,
                .addend = @as(i32, @bitCast(addend_raw)),
            };
        }
        if (!mod.link_fixups.append(arena, fixup)) return .out_of_memory;
    }

    i = 0;
    while (i < func_count) : (i += 1) {
        const fid = r.readU32() orelse return .invalid_srk;
        const param_count = r.readU16() orelse return .invalid_srk;
        const local_count = r.readU16() orelse return .invalid_srk;
        const result_ty_raw = r.readU8() orelse return .invalid_srk;
        if (result_ty_raw > @backingInt(types.SrkType.dyn_val)) return .invalid_srk;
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
            .result_type = @fromBackingInt(@intCast(result_ty_raw)),
        };
        errdefer f.deinit(arena);

        var j: u32 = 0;
        while (j < inst_count) : (j += 1) {
            const op_raw = r.readU16() orelse return .invalid_srk;
            const ty_raw = r.readU8() orelse return .invalid_srk;
            if (ty_raw > @backingInt(types.SrkType.dyn_val)) return .invalid_srk;
            const iflags = r.readU8() orelse return .invalid_srk;
            const arg0 = r.readU32() orelse return .invalid_srk;
            const arg1 = r.readU32() orelse return .invalid_srk;
            const aux = r.readU32() orelse return .invalid_srk;
            if (!f.insts.append(arena, .{
                .op = @fromBackingInt(@intCast(op_raw)),
                .ty = @fromBackingInt(@intCast(ty_raw)),
                .flags = @bitCast(iflags),
                .arg0 = @fromBackingInt(@intCast(arg0)),
                .arg1 = @fromBackingInt(@intCast(arg1)),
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
                .succ0 = @fromBackingInt(@intCast(succ0)),
                .succ1 = @fromBackingInt(@intCast(succ1)),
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
            if (!f.arg_pool.append(arena, @fromBackingInt(@intCast(v)))) return .out_of_memory;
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
                .val_id = @fromBackingInt(@intCast(val_id)),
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

    for (mod.func_table.items) |fn_id| {
        if (!hasFunctionRef(&mod, fn_id)) return .invalid_function_id;
    }
    for (mod.funcs.items) |func| {
        for (func.insts.items) |inst| {
            if (inst.op == .func_addr and @as(usize, inst.aux) >= mod.func_table.items.len) return .invalid_srk;
            if (inst.op == .call) {
                if (@as(usize, inst.aux) >= func.call_spans.items.len) return .invalid_srk;
                if (!hasFunctionRef(&mod, func.call_spans.items[inst.aux].target_id)) return .invalid_function_id;
            }
        }
    }
    if (!validateLinkFixups(&mod)) return .invalid_srk;
    if (r.pos != bytes.len) return .invalid_srk;
    out.* = mod;
    return .none;
}

fn appendSharedV3Fixture(arena: *arena_mod.PalArena, out: *arena_mod.PalVec(u8)) errors.VmError {
    var tokens = std.mem.tokenizeAny(u8, @embedFile("wire_v3_fixture.hex"), " \r\n\t");
    while (tokens.next()) |token| {
        const byte = std.fmt.parseInt(u8, token, 16) catch return .invalid_srk;
        if (!out.append(arena, byte)) return .out_of_memory;
    }
    return .none;
}

test "SRKW wire format round-trips module with data slab, func table, symbols, and value facts" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);

    try std.testing.expect(mod.data_slab.appendSlice(&arena, "hello\x00\x00\x00"));
    try std.testing.expect(mod.func_table.append(&arena, 0));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .data_slab,
        .width = 8,
        .target = .slab_offset,
        .source_idx = 0,
        .target_idx = 0,
        .addend = 2,
    }));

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
    try std.testing.expectEqual(@as(usize, 1), decoded.link_fixups.items.len);
    try std.testing.expectEqual(@as(u32, 0), decoded.link_fixups.items[0].source_idx);
    try std.testing.expectEqual(@as(i64, 2), decoded.link_fixups.items[0].addend);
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

test "SRKW v1 empty modules remain readable" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const legacy = [_]u8{
        'S', 'R', 'K', 'W', 1, 0, 1, 0,
        0,   0,   0,   0,   0, 0, 0, 0,
        0,   0,   0,   0,   8, 0, 0, 0,
        0,   0,   0,   0,   0, 0, 0, 0,
    };
    var out: SrkModule = .{};
    defer out.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(&legacy, &arena, &out));
    try std.testing.expectEqual(@as(usize, 0), out.link_fixups.items.len);
}

test "SRKW function tables can reference declared function imports" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expect(mod.func_table.append(&arena, 7));
    var imported: Symbol = .{ .kind = .fn_import, .target_idx = 7 };
    try std.testing.expect(imported.name.appendSlice(&arena, "external"));
    try std.testing.expect(mod.symbols.append(&arena, imported));

    var encoded: arena_mod.PalVec(u8) = .{};
    defer encoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, encode(&mod, &arena, &encoded));
    var decoded: SrkModule = .{};
    defer decoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(encoded.items, &arena, &decoded));
    try std.testing.expectEqual(@as(u32, 7), decoded.func_table.items[0]);
}

test "SRKW v2 fixups remain readable" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    const legacy = [_]u8{
        'S', 'R', 'K', 'W', 2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        8,   0,   0,   0,   8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1,   0,   0,   0,   0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        8,   0,   0,   0,   3, 0, 0, 0, 0, 0, 0, 0,
    };
    var decoded: SrkModule = .{};
    defer decoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(&legacy, &arena, &decoded));
    try std.testing.expectEqual(@as(usize, 1), decoded.link_fixups.items.len);
    try std.testing.expectEqual(LinkFixupSource.data_slab, decoded.link_fixups.items[0].source);
    try std.testing.expectEqual(@as(u32, 0), decoded.link_fixups.items[0].source_idx);
    try std.testing.expectEqual(@as(u32, 3), decoded.link_fixups.items[0].target_idx);
}

test "SRKW v3 function constant fixups round-trip" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expect(mod.func_table.append(&arena, 0));
    var func: func_mod.SrkFunc = .{ .id = 0 };
    try std.testing.expect(func.const_u64.append(&arena, 0));
    try std.testing.expect(func.const_u64.append(&arena, 0));
    try std.testing.expect(mod.funcs.append(&arena, func));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .function_const_u64,
        .width = 8,
        .target = .func_table_slot,
        .source_func_id = 0,
        .source_idx = 0,
        .target_idx = 0,
    }));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .function_const_u64,
        .width = 8,
        .target = .func_table_slot,
        .source_func_id = 0,
        .source_idx = 1,
        .target_idx = 0,
    }));

    var encoded: arena_mod.PalVec(u8) = .{};
    defer encoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, encode(&mod, &arena, &encoded));
    var decoded: SrkModule = .{};
    defer decoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(encoded.items, &arena, &decoded));
    try std.testing.expectEqual(@as(usize, 2), decoded.link_fixups.items.len);
    try std.testing.expectEqual(LinkFixupSource.function_const_u64, decoded.link_fixups.items[0].source);
    try std.testing.expectEqual(LinkFixupTarget.func_table_slot, decoded.link_fixups.items[0].target);
}

test "SRKW rejects overlapping fixup source ranges" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);
    const slab: [8]u8 = @splat(0);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, &slab));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .data_slab,
        .width = 8,
        .target = .slab_offset,
        .source_idx = 0,
    }));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .data_slab,
        .width = 4,
        .target = .slab_offset,
        .source_idx = 4,
    }));
    var encoded: arena_mod.PalVec(u8) = .{};
    defer encoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.invalid_srk, encode(&mod, &arena, &encoded));
}

test "SRKW v3 matches the shared Rust/Zig fixture" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var mod: SrkModule = .{};
    defer mod.deinit(&arena);
    const zero_slab: [8]u8 = @splat(0);
    try std.testing.expect(mod.data_slab.appendSlice(&arena, &zero_slab));
    try std.testing.expect(mod.link_fixups.append(&arena, .{
        .source = .data_slab,
        .width = 8,
        .target = .slab_offset,
        .source_idx = 0,
        .target_idx = 3,
    }));

    var encoded: arena_mod.PalVec(u8) = .{};
    defer encoded.deinit(&arena);
    mod.entry_func_id = 0;
    mod.data_slab_base_offset = 16;
    try std.testing.expectEqual(errors.VmError.none, encode(&mod, &arena, &encoded));
    var decoded_v4: SrkModule = .{};
    defer decoded_v4.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(encoded.items, &arena, &decoded_v4));
    try std.testing.expectEqual(@as(u32, 0), decoded_v4.entry_func_id);
    try std.testing.expectEqual(@as(u32, 16), decoded_v4.data_slab_base_offset);

    var fixture: arena_mod.PalVec(u8) = .{};
    defer fixture.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, appendSharedV3Fixture(&arena, &fixture));

    var decoded: SrkModule = .{};
    defer decoded.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decode(fixture.items, &arena, &decoded));
    try std.testing.expectEqual(@as(usize, 1), decoded.link_fixups.items.len);
    try std.testing.expectEqual(@as(u32, 3), decoded.link_fixups.items[0].target_idx);
    try std.testing.expectEqual(NO_ENTRY, decoded.entry_func_id);
    try std.testing.expectEqual(@as(u32, 0), decoded.data_slab_base_offset);
}
