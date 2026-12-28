//! Streaming WebAssembly binary decoder with strict `"env"`-only import
//! enforcement (WASI and foreign import namespaces are rejected).
//! Relocation-free and backed by concrete `*PalArena`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const srk_types = @import("../../srk/types.zig");

pub const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
    f32 = 0x7D,
    f64 = 0x7C,
    v128 = 0x7B,
    funcref = 0x70,
    externref = 0x6F,

    pub fn toSrkType(self: ValType) srk_types.SrkType {
        return switch (self) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v128 => .v128,
            .funcref, .externref => .gc_ref,
        };
    }
};

pub const FuncType = struct {
    param_start: u32 = 0,
    param_count: u16 = 0,
    result_start: u32 = 0,
    result_count: u16 = 0,
};

pub const ImportEntry = struct {
    module_name: []const u8,
    field_name: []const u8,
    kind: u8, // 0 = func, 1 = table, 2 = mem, 3 = global
    type_idx: u32,
};

pub const ExportEntry = struct {
    name: []const u8,
    kind: u8,
    index: u32,
};

pub const CodeBody = struct {
    bytes: []const u8,
};

pub const DataSegment = struct {
    mem_idx: u32,
    offset: u32,
    bytes: []const u8,
};

pub const GlobalEntry = struct {
    val_type: ValType,
    mutable: bool,
    init_bits: u64,
};

pub const ElemSegment = struct {
    table_idx: u32,
    offset: u32,
    func_start: u32,
    func_count: u32,
};

pub const WasmModule = struct {
    types: arena_mod.PalVec(FuncType) = .{},
    val_types: arena_mod.PalVec(ValType) = .{},
    imports: arena_mod.PalVec(ImportEntry) = .{},
    func_type_indices: arena_mod.PalVec(u32) = .{},
    globals: arena_mod.PalVec(GlobalEntry) = .{},
    exports: arena_mod.PalVec(ExportEntry) = .{},
    elems: arena_mod.PalVec(ElemSegment) = .{},
    elem_funcs: arena_mod.PalVec(u32) = .{},
    codes: arena_mod.PalVec(CodeBody) = .{},
    data_segments: arena_mod.PalVec(DataSegment) = .{},
    has_memory: bool = false,
    mem_initial_pages: u32 = 0,
    mem_max_pages: u32 = 65536,
    table_initial: u32 = 0,
    has_start: bool = false,
    start_func: u32 = 0,
    imported_func_count: u32 = 0,

    pub fn deinit(self: *WasmModule, arena: *arena_mod.PalArena) void {
        self.types.deinit(arena);
        self.val_types.deinit(arena);
        self.imports.deinit(arena);
        self.func_type_indices.deinit(arena);
        self.globals.deinit(arena);
        self.exports.deinit(arena);
        self.elems.deinit(arena);
        self.elem_funcs.deinit(arena);
        self.codes.deinit(arena);
        self.data_segments.deinit(arena);
    }

    pub fn typeParams(self: *const WasmModule, ft: FuncType) []const ValType {
        return self.val_types.items[ft.param_start .. ft.param_start + ft.param_count];
    }

    pub fn typeResults(self: *const WasmModule, ft: FuncType) []const ValType {
        return self.val_types.items[ft.result_start .. ft.result_start + ft.result_count];
    }

    pub fn findExportFunc(self: *const WasmModule, name: []const u8) ?u32 {
        for (self.exports.items) |exp| {
            if (exp.kind == 0 and std.mem.eql(u8, exp.name, name)) {
                return exp.index;
            }
        }
        return null;
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub inline fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    pub fn readByte(self: *Reader) ?u8 {
        if (self.pos >= self.bytes.len) return null;
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    pub fn readSlice(self: *Reader, len: usize) ?[]const u8 {
        if (self.remaining() < len) return null;
        const s = self.bytes[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }

    pub fn readU32Leb(self: *Reader) ?u32 {
        var result: u32 = 0;
        var shift: u6 = 0;
        while (shift < 35) {
            const b = self.readByte() orelse return null;
            result |= @as(u32, b & 0x7F) << @intCast(shift);
            if ((b & 0x80) == 0) return result;
            shift += 7;
        }
        return null;
    }

    pub fn readI32Leb(self: *Reader) ?i32 {
        var result: i32 = 0;
        var shift: u6 = 0;
        while (shift < 35) {
            const b = self.readByte() orelse return null;
            result |= @as(i32, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) {
                if (shift < 32 and (b & 0x40) != 0) {
                    result |= (~@as(i32, 0)) << @intCast(shift);
                }
                return result;
            }
        }
        return null;
    }

    pub fn readI64Leb(self: *Reader) ?i64 {
        var result: i64 = 0;
        var shift: u7 = 0;
        while (shift < 70) {
            const b = self.readByte() orelse return null;
            result |= @as(i64, b & 0x7F) << @intCast(shift);
            shift += 7;
            if ((b & 0x80) == 0) {
                if (shift < 64 and (b & 0x40) != 0) {
                    result |= (~@as(i64, 0)) << @intCast(shift);
                }
                return result;
            }
        }
        return null;
    }

    pub fn readName(self: *Reader) ?[]const u8 {
        const len = self.readU32Leb() orelse return null;
        return self.readSlice(len);
    }

    pub fn readF32Bits(self: *Reader) ?u32 {
        const s = self.readSlice(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }

    pub fn readF64Bits(self: *Reader) ?u64 {
        const s = self.readSlice(8) orelse return null;
        return std.mem.readInt(u64, s[0..8], .little);
    }

    pub fn readValType(self: *Reader) ?ValType {
        const b = self.readByte() orelse return null;
        if ((b >= 0x7B and b <= 0x7F) or b == 0x6F or b == 0x70) {
            return @enumFromInt(b);
        }
        return null;
    }
};

pub fn decodeModule(arena: *arena_mod.PalArena, bytes: []const u8, out: *WasmModule) errors.VmError {
    var r: Reader = .{ .bytes = bytes };
    const hdr = r.readSlice(8) orelse return .wasm_decode_failed;
    if (!std.mem.eql(u8, hdr, "\x00asm\x01\x00\x00\x00")) {
        return .wasm_decode_failed;
    }

    while (r.remaining() > 0) {
        const sec_id = r.readByte() orelse return .wasm_decode_failed;
        const sec_len = r.readU32Leb() orelse return .wasm_decode_failed;
        const sec_bytes = r.readSlice(sec_len) orelse return .wasm_decode_failed;
        var sr: Reader = .{ .bytes = sec_bytes };

        switch (sec_id) {
            1 => { // Type section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const form = sr.readByte() orelse return .wasm_decode_failed;
                    if (form != 0x60) return .wasm_decode_failed;
                    const p_start: u32 = @intCast(out.val_types.items.len);
                    const p_count = sr.readU32Leb() orelse return .wasm_decode_failed;
                    for (0..p_count) |_| {
                        const vt = sr.readValType() orelse return .wasm_decode_failed;
                        if (!out.val_types.append(arena, vt)) return .out_of_memory;
                    }
                    const r_start: u32 = @intCast(out.val_types.items.len);
                    const r_count = sr.readU32Leb() orelse return .wasm_decode_failed;
                    for (0..r_count) |_| {
                        const vt = sr.readValType() orelse return .wasm_decode_failed;
                        if (!out.val_types.append(arena, vt)) return .out_of_memory;
                    }
                    if (!out.types.append(arena, .{
                        .param_start = p_start,
                        .param_count = @intCast(p_count),
                        .result_start = r_start,
                        .result_count = @intCast(r_count),
                    })) return .out_of_memory;
                }
            },
            2 => { // Import section (strictly "env"-only!)
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const mod_name = sr.readName() orelse return .wasm_decode_failed;
                    const field_name = sr.readName() orelse return .wasm_decode_failed;
                    if (!std.mem.eql(u8, mod_name, "env")) {
                        return .host_import_rejected;
                    }
                    const kind = sr.readByte() orelse return .wasm_decode_failed;
                    var type_idx: u32 = 0;
                    switch (kind) {
                        0 => { // func
                            type_idx = sr.readU32Leb() orelse return .wasm_decode_failed;
                            out.imported_func_count += 1;
                        },
                        1 => { // table
                            _ = sr.readByte() orelse return .wasm_decode_failed;
                            const flags = sr.readByte() orelse return .wasm_decode_failed;
                            _ = sr.readU32Leb() orelse return .wasm_decode_failed;
                            if ((flags & 1) != 0) _ = sr.readU32Leb() orelse return .wasm_decode_failed;
                        },
                        2 => { // memory
                            const flags = sr.readByte() orelse return .wasm_decode_failed;
                            out.has_memory = true;
                            out.mem_initial_pages = sr.readU32Leb() orelse return .wasm_decode_failed;
                            if ((flags & 1) != 0) {
                                out.mem_max_pages = sr.readU32Leb() orelse return .wasm_decode_failed;
                            }
                        },
                        3 => { // global
                            _ = sr.readByte() orelse return .wasm_decode_failed;
                            _ = sr.readByte() orelse return .wasm_decode_failed;
                        },
                        else => return .wasm_decode_failed,
                    }
                    if (!out.imports.append(arena, .{
                        .module_name = mod_name,
                        .field_name = field_name,
                        .kind = kind,
                        .type_idx = type_idx,
                    })) return .out_of_memory;
                }
            },
            3 => { // Function section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const tidx = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if (!out.func_type_indices.append(arena, tidx)) return .out_of_memory;
                }
            },
            4 => { // Table section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                if (count > 0) {
                    _ = sr.readByte() orelse return .wasm_decode_failed; // elemtype
                    const flags = sr.readByte() orelse return .wasm_decode_failed;
                    out.table_initial = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if ((flags & 1) != 0) _ = sr.readU32Leb() orelse return .wasm_decode_failed;
                }
            },
            5 => { // Memory section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                if (count > 0) {
                    const flags = sr.readByte() orelse return .wasm_decode_failed;
                    out.has_memory = true;
                    out.mem_initial_pages = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if ((flags & 1) != 0) {
                        out.mem_max_pages = sr.readU32Leb() orelse return .wasm_decode_failed;
                    }
                }
            },
            6 => { // Global section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const vt = sr.readValType() orelse return .wasm_decode_failed;
                    const mut_flag = sr.readByte() orelse return .wasm_decode_failed;
                    const init_op = sr.readByte() orelse return .wasm_decode_failed;
                    const init_bits: u64 = switch (init_op) {
                        0x41 => @as(u64, @as(u32, @bitCast(sr.readI32Leb() orelse return .wasm_decode_failed))),
                        0x42 => @bitCast(sr.readI64Leb() orelse return .wasm_decode_failed),
                        0x43 => @as(u64, sr.readF32Bits() orelse return .wasm_decode_failed),
                        0x44 => sr.readF64Bits() orelse return .wasm_decode_failed,
                        else => return .wasm_decode_failed,
                    };
                    const end_op = sr.readByte() orelse return .wasm_decode_failed;
                    if (end_op != 0x0B) return .wasm_decode_failed;
                    if (!out.globals.append(arena, .{
                        .val_type = vt,
                        .mutable = mut_flag != 0,
                        .init_bits = init_bits,
                    })) return .out_of_memory;
                }
            },
            7 => { // Export section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const name = sr.readName() orelse return .wasm_decode_failed;
                    const kind = sr.readByte() orelse return .wasm_decode_failed;
                    const idx = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if (!out.exports.append(arena, .{
                        .name = name,
                        .kind = kind,
                        .index = idx,
                    })) return .out_of_memory;
                }
            },
            8 => { // Start section
                out.has_start = true;
                out.start_func = sr.readU32Leb() orelse return .wasm_decode_failed;
            },
            9 => { // Element section (active table 0 func index segments)
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const mode = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if (mode == 0) {
                        const op = sr.readByte() orelse return .wasm_decode_failed;
                        if (op != 0x41) return .wasm_decode_failed;
                        const off: u32 = @bitCast(sr.readI32Leb() orelse return .wasm_decode_failed);
                        const end_op = sr.readByte() orelse return .wasm_decode_failed;
                        if (end_op != 0x0B) return .wasm_decode_failed;
                        const fcount = sr.readU32Leb() orelse return .wasm_decode_failed;
                        const fstart: u32 = @intCast(out.elem_funcs.items.len);
                        for (0..fcount) |_| {
                            const fidx = sr.readU32Leb() orelse return .wasm_decode_failed;
                            if (!out.elem_funcs.append(arena, fidx)) return .out_of_memory;
                        }
                        if (!out.elems.append(arena, .{
                            .table_idx = 0,
                            .offset = off,
                            .func_start = fstart,
                            .func_count = fcount,
                        })) return .out_of_memory;
                    } else {
                        return .unimplemented;
                    }
                }
            },
            10 => { // Code section
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const body_len = sr.readU32Leb() orelse return .wasm_decode_failed;
                    const body = sr.readSlice(body_len) orelse return .wasm_decode_failed;
                    if (!out.codes.append(arena, .{ .bytes = body })) return .out_of_memory;
                }
            },
            11 => { // Data section (active segments with i32.const offset)
                const count = sr.readU32Leb() orelse return .wasm_decode_failed;
                for (0..count) |_| {
                    const mode = sr.readU32Leb() orelse return .wasm_decode_failed;
                    if (mode == 0) {
                        const op = sr.readByte() orelse return .wasm_decode_failed;
                        if (op != 0x41) return .wasm_decode_failed; // i32.const
                        const off: u32 = @bitCast(sr.readI32Leb() orelse return .wasm_decode_failed);
                        const end_op = sr.readByte() orelse return .wasm_decode_failed;
                        if (end_op != 0x0B) return .wasm_decode_failed;
                        const data_len = sr.readU32Leb() orelse return .wasm_decode_failed;
                        const data = sr.readSlice(data_len) orelse return .wasm_decode_failed;
                        if (!out.data_segments.append(arena, .{
                            .mem_idx = 0,
                            .offset = off,
                            .bytes = data,
                        })) return .out_of_memory;
                    } else {
                        return .unimplemented;
                    }
                }
            },
            else => {
                // Skip custom / table / global / elem sections for now.
            },
        }
    }

    if (out.func_type_indices.items.len != out.codes.items.len) {
        return .wasm_validation_failed;
    }
    return .none;
}

test "decodeModule parses valid wasm and rejects non-env WASI imports" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    // Minimal valid module: (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add)
    const add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, // type (i32, i32) -> i32
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
        0x07, 0x07, 0x01, 0x03, 'a', 'd', 'd', 0x00, 0x00, // export "add" -> func 0
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B, // code
    };
    var mod: WasmModule = .{};
    defer mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.none, decodeModule(&arena, &add_wasm, &mod));
    try std.testing.expectEqual(@as(u32, 0), mod.findExportFunc("add").?);

    // Module importing from "wasi_snapshot_preview1" must be rejected!
    const wasi_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
        0x02, 0x1C, 0x01,
        0x16, 'w', 'a', 's', 'i', '_', 's', 'n', 'a', 'p', 's', 'h', 'o', 't', '_', 'p', 'r', 'e', 'v', 'i', 'e', 'w', '1',
        0x01, 'x', 0x00, 0x00,
    };
    var bad_mod: WasmModule = .{};
    defer bad_mod.deinit(&arena);
    try std.testing.expectEqual(errors.VmError.host_import_rejected, decodeModule(&arena, &wasi_wasm, &bad_mod));
}
