//! QuickJS-inspired hidden-class `ShapeTable` and Managed Heap JS value types
//! (`JsObject`, `JsString`, `JsArray`, `JsBuffer`, `JsClosure`, `JsNativeFn`)
//! with tri-color GC write barriers.
//! Zero relocations; backed by concrete `*PalArena` and `*GcHeap`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const value_mod = @import("../../core/value.zig");
const gc_heap = @import("../../mem/gc_heap.zig");
const gc_barrier = @import("../../mem/gc_barrier.zig");
const atom_mod = @import("atom.zig");

pub const ShapeId = u32;
pub const ROOT_SHAPE: ShapeId = 0;

/// High-bit tags in `GcHeader.shape_or_type` for non-shape JS heap objects.
pub const KIND_STRING: u32 = 0x8000_0001;
pub const KIND_BUFFER: u32 = 0x8000_0002;
pub const KIND_ARRAY: u32 = 0x8000_0003;
pub const KIND_CLOSURE: u32 = 0x8000_0004;
pub const KIND_NATIVE_FN: u32 = 0x8000_0005;
pub const KIND_PROMISE: u32 = 0x8000_0006;
pub const KIND_MAP: u32 = 0x8000_0007;
pub const KIND_SET: u32 = 0x8000_0008;
pub const KIND_REGEXP: u32 = 0x8000_0009;
pub const KIND_SYMBOL: u32 = 0x8000_000A;
pub const KIND_BIGINT: u32 = 0x8000_000B;
pub const KIND_TYPED_VIEW: u32 = 0x8000_000C;
pub const KIND_ACCESSOR: u32 = 0x8000_000D;
pub const KIND_PROXY: u32 = 0x8000_000E;

/// Sentinel stored in a deleted `JsObject` slot so `delete obj.k` is O(1).
pub const DELETED_PROP_VAL = value_mod.DynVal.fromSymbol(0x7FFF_FFFF);

pub const PropFlags = packed struct(u8) {
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
    _pad: u5 = 0,
};

pub const ShapeNode = struct {
    parent: ShapeId = ROOT_SHAPE,
    atom: atom_mod.Atom = .none,
    slot: u16 = 0,
    prop_count: u16 = 0,
    flags: PropFlags = .{},
};

const Transition = struct {
    from: ShapeId,
    atom: atom_mod.Atom,
    to: ShapeId,
};

pub const ShapeTable = struct {
    arena: *arena_mod.PalArena,
    shapes: arena_mod.PalVec(ShapeNode) = .{},
    transitions: arena_mod.PalVec(Transition) = .{},

    pub fn init(arena: *arena_mod.PalArena) ?ShapeTable {
        var st: ShapeTable = .{ .arena = arena };
        // Shape 0 is the empty root shape.
        if (!st.shapes.append(arena, .{})) return null;
        return st;
    }

    pub fn deinit(self: *ShapeTable) void {
        self.shapes.deinit(self.arena);
        self.transitions.deinit(self.arena);
    }

    pub fn findProp(self: *const ShapeTable, shape: ShapeId, atom: atom_mod.Atom) ?u16 {
        if ((shape & 0x8000_0000) != 0) return null;
        var cur = shape;
        while (cur != ROOT_SHAPE and cur < self.shapes.items.len) {
            const node = self.shapes.items[cur];
            if (node.atom == atom) return node.slot;
            cur = node.parent;
        }
        return null;
    }

    pub fn transition(self: *ShapeTable, from: ShapeId, atom: atom_mod.Atom) ?struct { shape: ShapeId, slot: u16 } {
        if (self.findProp(from, atom)) |existing_slot| {
            return .{ .shape = from, .slot = existing_slot };
        }
        for (self.transitions.items) |tr| {
            if (tr.from == from and tr.atom == atom) {
                return .{ .shape = tr.to, .slot = self.shapes.items[tr.to].slot };
            }
        }
        const parent_cnt = if (from < self.shapes.items.len) self.shapes.items[from].prop_count else 0;
        const new_id: ShapeId = @intCast(self.shapes.items.len);
        if (!self.shapes.append(self.arena, .{
            .parent = from,
            .atom = atom,
            .slot = parent_cnt,
            .prop_count = parent_cnt + 1,
        })) return null;
        if (!self.transitions.append(self.arena, .{ .from = from, .atom = atom, .to = new_id })) return null;
        return .{ .shape = new_id, .slot = parent_cnt };
    }

    /// Collects own property atoms of `shape` into `out` (in insertion order).
    pub fn collectAtoms(self: *const ShapeTable, shape: ShapeId, out: *arena_mod.PalVec(atom_mod.Atom)) bool {
        if ((shape & 0x8000_0000) != 0) return true;
        const start_len = out.items.len;
        var cur = shape;
        while (cur != ROOT_SHAPE and cur < self.shapes.items.len) {
            const node = self.shapes.items[cur];
            if (!out.append(self.arena, node.atom)) return false;
            cur = node.parent;
        }
        // Reverse into insertion order.
        const slice = out.items[start_len..];
        std.mem.reverse(atom_mod.Atom, slice);
        return true;
    }
};

/// Inline-slot JS object on `GcHeap` (`LayoutKind.shape_obj`).
/// Slot layout:
/// - `slots[0]`: prototype (`DynVal.null_val` or `DynVal.fromGcRef(proto)`)
/// - `slots[1]`: overflow `dyn_array` (`DynVal.null_val` or `DynVal.fromGcRef(overflow_arr)`)
/// - `slots[2 .. slot_count]`: inline property slots `0 .. inline_cap - 1`
pub const JsObject = struct {
    pub const META_SLOTS: usize = 2;
    pub const PROTO_SLOT: usize = 0;
    pub const OVERFLOW_SLOT: usize = 1;

    pub fn alloc(heap: *gc_heap.GcHeap, slot_cap: u16) ?value_mod.GcRef {
        return allocWithProto(heap, slot_cap, value_mod.DynVal.null_val);
    }

    pub fn allocWithProto(heap: *gc_heap.GcHeap, slot_cap: u16, proto: value_mod.DynVal) ?value_mod.GcRef {
        const inline_cap: u16 = @max(slot_cap, 8);
        const total_slots: u16 = inline_cap + @as(u16, @intCast(META_SLOTS));
        const ref = heap.allocObject(@as(usize, total_slots) * @sizeOf(value_mod.DynVal), .shape_obj, ROOT_SHAPE, total_slots) orelse return null;
        const slots = slotSlice(heap, ref) orelse return null;
        slots[PROTO_SLOT] = proto;
        slots[OVERFLOW_SLOT] = value_mod.DynVal.null_val;
        for (slots[META_SLOTS..]) |*s| s.* = value_mod.DynVal.undefined_val;
        return ref;
    }

    pub inline fn isObject(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .shape_obj and (hdr.shape_or_type & 0x8000_0000) == 0;
    }

    pub inline fn slotSlice(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]value_mod.DynVal {
        const hdr = heap.headerPtr(ref) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        const ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
        return ptr[0..hdr.slot_count];
    }

    pub fn getProto(heap: *const gc_heap.GcHeap, obj: value_mod.GcRef) value_mod.DynVal {
        const slots = slotSlice(heap, obj) orelse return value_mod.DynVal.null_val;
        if (slots.len <= PROTO_SLOT) return value_mod.DynVal.null_val;
        return slots[PROTO_SLOT];
    }

    pub fn setProto(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, obj: value_mod.GcRef, proto: value_mod.DynVal) void {
        const slots = slotSlice(heap, obj) orelse return;
        if (slots.len <= PROTO_SLOT) return;
        slots[PROTO_SLOT] = proto;
        gc_barrier.barrierDynVal(heap, arena, obj, proto);
    }

    pub fn getOwnProp(heap: *const gc_heap.GcHeap, shapes: *const ShapeTable, obj: value_mod.GcRef, atom: atom_mod.Atom) ?value_mod.DynVal {
        const hdr = heap.headerPtr(obj) orelse return null;
        if (hdr.layout != .shape_obj or (hdr.shape_or_type & 0x8000_0000) != 0) return null;
        const slot = shapes.findProp(hdr.shape_or_type, atom) orelse return null;
        const slots = slotSlice(heap, obj) orelse return null;
        const inline_cap = slots.len - META_SLOTS;
        const v = if (slot < inline_cap)
            slots[META_SLOTS + slot]
        else blk_ov: {
            const ov_ref = slots[OVERFLOW_SLOT].asGcRef() orelse return null;
            const ov_slots = slotSlice(heap, ov_ref) orelse return null;
            const ov_idx = slot - inline_cap;
            if (ov_idx >= ov_slots.len) return null;
            break :blk_ov ov_slots[ov_idx];
        };
        if (v.bits == DELETED_PROP_VAL.bits) return null;
        return v;
    }

    pub fn getProp(heap: *const gc_heap.GcHeap, shapes: *const ShapeTable, obj: value_mod.GcRef, atom: atom_mod.Atom) value_mod.DynVal {
        var cur = obj;
        var depth: u32 = 0;
        while (depth < 32) : (depth += 1) {
            if (getOwnProp(heap, shapes, cur, atom)) |v| return v;
            const proto = getProto(heap, cur);
            cur = proto.asGcRef() orelse break;
        }
        return value_mod.DynVal.undefined_val;
    }

    pub fn hasOwnProp(heap: *const gc_heap.GcHeap, shapes: *const ShapeTable, obj: value_mod.GcRef, atom: atom_mod.Atom) bool {
        return getOwnProp(heap, shapes, obj, atom) != null;
    }

    pub fn deleteOwnProp(heap: *gc_heap.GcHeap, shapes: *const ShapeTable, obj: value_mod.GcRef, atom: atom_mod.Atom) bool {
        const hdr = heap.headerPtr(obj) orelse return false;
        if (hdr.layout != .shape_obj or (hdr.shape_or_type & 0x8000_0000) != 0) return false;
        const slot = shapes.findProp(hdr.shape_or_type, atom) orelse return true;
        const slots = slotSlice(heap, obj) orelse return false;
        const inline_cap = slots.len - META_SLOTS;
        if (slot < inline_cap) {
            slots[META_SLOTS + slot] = DELETED_PROP_VAL;
            return true;
        }
        const ov_ref = slots[OVERFLOW_SLOT].asGcRef() orelse return true;
        const ov_slots = slotSlice(heap, ov_ref) orelse return false;
        const ov_idx = slot - inline_cap;
        if (ov_idx < ov_slots.len) ov_slots[ov_idx] = DELETED_PROP_VAL;
        return true;
    }

    pub fn setProp(
        heap: *gc_heap.GcHeap,
        arena: *arena_mod.PalArena,
        shapes: *ShapeTable,
        obj: value_mod.GcRef,
        atom: atom_mod.Atom,
        val: value_mod.DynVal,
    ) bool {
        const hdr = heap.headerPtr(obj) orelse return false;
        if (hdr.layout != .shape_obj or (hdr.shape_or_type & 0x8000_0000) != 0) return false;
        const tr = shapes.transition(hdr.shape_or_type, atom) orelse return false;
        const slots = slotSlice(heap, obj) orelse return false;
        const inline_cap = slots.len - META_SLOTS;
        if (tr.slot < inline_cap) {
            hdr.shape_or_type = tr.shape;
            slots[META_SLOTS + tr.slot] = val;
            gc_barrier.barrierDynVal(heap, arena, obj, val);
            return true;
        }
        // Spill into growable overflow `dyn_array`.
        const ov_idx: usize = tr.slot - inline_cap;
        var ov_ref = slots[OVERFLOW_SLOT].asGcRef();
        var cur_cap: usize = 0;
        if (ov_ref) |r| {
            if (slotSlice(heap, r)) |os| cur_cap = os.len;
        }
        if (ov_idx >= cur_cap) {
            var new_cap: usize = if (cur_cap == 0) 16 else cur_cap * 2;
            while (new_cap <= ov_idx) new_cap *= 2;
            if (new_cap > 32768) return false;
            const new_ref = heap.allocObject(new_cap * @sizeOf(value_mod.DynVal), .dyn_array, 0, @intCast(new_cap)) orelse return false;
            const new_slots = slotSlice(heap, new_ref) orelse return false;
            for (new_slots) |*s| s.* = value_mod.DynVal.undefined_val;
            if (ov_ref) |old_r| {
                if (slotSlice(heap, old_r)) |old_s| {
                    @memcpy(new_slots[0..old_s.len], old_s);
                }
            }
            ov_ref = new_ref;
            // Re-fetch slots in case heap metadata changed.
            const slots2 = slotSlice(heap, obj) orelse return false;
            slots2[OVERFLOW_SLOT] = value_mod.DynVal.fromGcRef(new_ref);
            gc_barrier.barrierDynVal(heap, arena, obj, slots2[OVERFLOW_SLOT]);
        }
        const ov_slots = slotSlice(heap, ov_ref.?) orelse return false;
        hdr.shape_or_type = tr.shape;
        ov_slots[ov_idx] = val;
        gc_barrier.barrierDynVal(heap, arena, ov_ref.?, val);
        return true;
    }
};

/// UTF-8 JS string on `GcHeap` (`LayoutKind.blob`, `shape_or_type = KIND_STRING`).
/// Payload: `[byte_len: u32][utf8_bytes...]`.
pub const JsString = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, src: []const u8) ?value_mod.GcRef {
        const ref = heap.allocObject(4 + src.len, .blob, KIND_STRING, 0) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        std.mem.writeInt(u32, raw[0..4], @intCast(src.len), .little);
        if (src.len > 0) @memcpy(raw[4 .. 4 + src.len], src);
        return ref;
    }

    pub fn concat(heap: *gc_heap.GcHeap, a: []const u8, b: []const u8) ?value_mod.GcRef {
        const total = a.len + b.len;
        const ref = heap.allocObject(4 + total, .blob, KIND_STRING, 0) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        std.mem.writeInt(u32, raw[0..4], @intCast(total), .little);
        if (a.len > 0) @memcpy(raw[4 .. 4 + a.len], a);
        if (b.len > 0) @memcpy(raw[4 + a.len .. 4 + total], b);
        return ref;
    }

    pub inline fn isString(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .blob and hdr.shape_or_type == KIND_STRING;
    }

    pub fn bytes(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]const u8 {
        if (!isString(heap, ref)) return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        const len = std.mem.readInt(u32, raw[0..4], .little);
        return raw[4 .. 4 + len];
    }
};

/// Non-moving byte buffer (`Buffer` / `Uint8Array`) on `GcHeap`
/// (`LayoutKind.blob`, `shape_or_type = KIND_BUFFER`).
/// Payload: `[byte_len: u32][bytes...]`.
pub const JsBuffer = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, len: usize) ?value_mod.GcRef {
        const ref = heap.allocObject(4 + len, .blob, KIND_BUFFER, 0) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        std.mem.writeInt(u32, raw[0..4], @intCast(len), .little);
        if (len > 0) @memset(raw[4 .. 4 + len], 0);
        return ref;
    }

    pub fn fromBytes(heap: *gc_heap.GcHeap, src: []const u8) ?value_mod.GcRef {
        const ref = alloc(heap, src.len) orelse return null;
        const dst = sliceMut(heap, ref) orelse return null;
        if (src.len > 0) @memcpy(dst, src);
        return ref;
    }

    pub inline fn isBuffer(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .blob and hdr.shape_or_type == KIND_BUFFER;
    }

    pub inline fn sliceMut(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]u8 {
        if (!isBuffer(heap, ref)) return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        const len = std.mem.readInt(u32, raw[0..4], .little);
        return raw[4 .. 4 + len];
    }
};

/// Growable JS Array on `GcHeap` (`LayoutKind.dyn_array`, `shape_or_type = KIND_ARRAY`).
/// Header object has 3 `DynVal` slots:
/// - `slot[0]`: length (`DynVal.fromInt32(len)`)
/// - `slot[1]`: backing `dyn_array` `GcRef`
/// - `slot[2]`: extra properties `JsObject` (or `null_val`)
pub const JsArray = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, initial_cap: u16) ?value_mod.GcRef {
        const cap: u16 = @max(initial_cap, 4);
        const backing = heap.allocObject(@as(usize, cap) * @sizeOf(value_mod.DynVal), .dyn_array, 0, cap) orelse return null;
        const bslots = JsObject.slotSlice(heap, backing) orelse return null;
        for (bslots) |*s| s.* = value_mod.DynVal.undefined_val;

        const hdr_ref = heap.allocObject(3 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_ARRAY, 3) orelse return null;
        const hslots = JsObject.slotSlice(heap, hdr_ref) orelse return null;
        hslots[0] = value_mod.DynVal.fromInt32(0);
        hslots[1] = value_mod.DynVal.fromGcRef(backing);
        hslots[2] = value_mod.DynVal.null_val;
        return hdr_ref;
    }

    pub fn isArray(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_ARRAY;
    }

    pub fn length(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) u32 {
        if (!isArray(heap, ref)) return 0;
        const hslots = JsObject.slotSlice(heap, ref) orelse return 0;
        const n = hslots[0].asInt32() orelse 0;
        return if (n > 0) @intCast(n) else 0;
    }

    pub fn setLength(heap: *gc_heap.GcHeap, ref: value_mod.GcRef, new_len: u32) void {
        if (!isArray(heap, ref)) return;
        const hslots = JsObject.slotSlice(heap, ref) orelse return;
        hslots[0] = value_mod.DynVal.fromInt32(@intCast(new_len));
    }

    pub fn getElem(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef, idx: u32) value_mod.DynVal {
        if (!isArray(heap, ref)) return value_mod.DynVal.undefined_val;
        const hslots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.undefined_val;
        const len = length(heap, ref);
        if (idx >= len) return value_mod.DynVal.undefined_val;
        const backing = hslots[1].asGcRef() orelse return value_mod.DynVal.undefined_val;
        const bslots = JsObject.slotSlice(heap, backing) orelse return value_mod.DynVal.undefined_val;
        if (idx >= bslots.len) return value_mod.DynVal.undefined_val;
        return bslots[idx];
    }

    pub fn setElem(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, ref: value_mod.GcRef, idx: u32, val: value_mod.DynVal) bool {
        if (!isArray(heap, ref)) return false;
        const hslots = JsObject.slotSlice(heap, ref) orelse return false;
        var backing = hslots[1].asGcRef() orelse return false;
        var bslots = JsObject.slotSlice(heap, backing) orelse return false;
        if (idx >= bslots.len) {
            var new_cap: usize = @max(bslots.len * 2, 8);
            while (new_cap <= idx) new_cap *= 2;
            if (new_cap > 32768) return false;
            const new_backing = heap.allocObject(new_cap * @sizeOf(value_mod.DynVal), .dyn_array, 0, @intCast(new_cap)) orelse return false;
            const new_slots = JsObject.slotSlice(heap, new_backing) orelse return false;
            for (new_slots) |*s| s.* = value_mod.DynVal.undefined_val;
            @memcpy(new_slots[0..bslots.len], bslots);
            backing = new_backing;
            bslots = new_slots;
            const h2 = JsObject.slotSlice(heap, ref) orelse return false;
            h2[1] = value_mod.DynVal.fromGcRef(new_backing);
            gc_barrier.barrierDynVal(heap, arena, ref, h2[1]);
        }
        bslots[idx] = val;
        gc_barrier.barrierDynVal(heap, arena, backing, val);
        const cur_len = length(heap, ref);
        if (idx + 1 > cur_len) setLength(heap, ref, idx + 1);
        return true;
    }

    pub fn push(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, ref: value_mod.GcRef, val: value_mod.DynVal) bool {
        const len = length(heap, ref);
        return setElem(heap, arena, ref, len, val);
    }

    pub fn pop(heap: *gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const len = length(heap, ref);
        if (len == 0) return value_mod.DynVal.undefined_val;
        const v = getElem(heap, ref, len - 1);
        setLength(heap, ref, len - 1);
        return v;
    }
};

/// JS Closure (`LayoutKind.dyn_array`, `shape_or_type = KIND_CLOSURE`).
/// Slots: `[func_id: i32, env_ref: GcRef/null, proto_obj: GcRef/null, bound_this: DynVal, extra_props: GcRef/null, super_ctor: DynVal]`.
pub const JsClosure = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, func_id: u32, env_ref: value_mod.DynVal, proto_obj: value_mod.DynVal) ?value_mod.GcRef {
        const ref = heap.allocObject(6 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_CLOSURE, 6) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromInt32(@intCast(func_id));
        slots[1] = env_ref;
        slots[2] = proto_obj;
        slots[3] = value_mod.DynVal.undefined_val;
        slots[4] = value_mod.DynVal.null_val;
        slots[5] = value_mod.DynVal.null_val;
        return ref;
    }

    pub inline fn isClosure(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_CLOSURE;
    }

    pub inline fn funcId(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?u32 {
        if (!isClosure(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        const id = slots[0].asInt32() orelse return null;
        return @intCast(id);
    }

    pub inline fn protoObj(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.null_val;
        return slots[2];
    }

    pub inline fn envRef(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.null_val;
        return slots[1];
    }

    pub inline fn extraProps(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.null_val;
        return if (slots.len > 4) slots[4] else value_mod.DynVal.null_val;
    }

    pub inline fn superCtor(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.null_val;
        return if (slots.len > 5) slots[5] else value_mod.DynVal.null_val;
    }
};

/// JS Promise (`LayoutKind.dyn_array`, `shape_or_type = KIND_PROMISE`).
/// Slots: `[state: i32 (0=pending,1=fulfilled,2=rejected), value: DynVal, on_fulfill_arr: GcRef, on_reject_arr: GcRef]`.
pub const JsPromise = struct {
    pub const STATE_PENDING: i32 = 0;
    pub const STATE_FULFILLED: i32 = 1;
    pub const STATE_REJECTED: i32 = 2;

    pub fn alloc(heap: *gc_heap.GcHeap) ?value_mod.GcRef {
        const f_arr = JsArray.alloc(heap, 2) orelse return null;
        const r_arr = JsArray.alloc(heap, 2) orelse return null;
        const ref = heap.allocObject(4 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_PROMISE, 4) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromInt32(STATE_PENDING);
        slots[1] = value_mod.DynVal.undefined_val;
        slots[2] = value_mod.DynVal.fromGcRef(f_arr);
        slots[3] = value_mod.DynVal.fromGcRef(r_arr);
        return ref;
    }

    pub inline fn isPromise(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_PROMISE;
    }

    pub inline fn state(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) i32 {
        if (!isPromise(heap, ref)) return -1;
        const slots = JsObject.slotSlice(heap, ref) orelse return -1;
        return slots[0].asInt32() orelse -1;
    }

    pub inline fn value(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.undefined_val;
        return slots[1];
    }

    pub fn settle(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, ref: value_mod.GcRef, st: i32, val: value_mod.DynVal) bool {
        if (!isPromise(heap, ref)) return false;
        const slots = JsObject.slotSlice(heap, ref) orelse return false;
        if ((slots[0].asInt32() orelse -1) != STATE_PENDING) return false;
        slots[0] = value_mod.DynVal.fromInt32(st);
        slots[1] = val;
        gc_barrier.barrierDynVal(heap, arena, ref, val);
        return true;
    }
};

/// JS Map (`LayoutKind.dyn_array`, `shape_or_type = KIND_MAP`).
/// Slots: `[keys_arr: GcRef, vals_arr: GcRef]`.
pub const JsMap = struct {
    pub fn alloc(heap: *gc_heap.GcHeap) ?value_mod.GcRef {
        const ka = JsArray.alloc(heap, 4) orelse return null;
        const va = JsArray.alloc(heap, 4) orelse return null;
        const ref = heap.allocObject(2 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_MAP, 2) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromGcRef(ka);
        slots[1] = value_mod.DynVal.fromGcRef(va);
        return ref;
    }

    pub inline fn isMap(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_MAP;
    }

    pub inline fn keysArr(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?value_mod.GcRef {
        if (!isMap(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        return slots[0].asGcRef();
    }

    pub inline fn valsArr(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?value_mod.GcRef {
        if (!isMap(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        return slots[1].asGcRef();
    }
};

/// JS Set (`LayoutKind.dyn_array`, `shape_or_type = KIND_SET`).
/// Slots: `[vals_arr: GcRef]`.
pub const JsSet = struct {
    pub fn alloc(heap: *gc_heap.GcHeap) ?value_mod.GcRef {
        const va = JsArray.alloc(heap, 4) orelse return null;
        const ref = heap.allocObject(@sizeOf(value_mod.DynVal), .dyn_array, KIND_SET, 1) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromGcRef(va);
        return ref;
    }

    pub inline fn isSet(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_SET;
    }

    pub inline fn valsArr(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?value_mod.GcRef {
        if (!isSet(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        return slots[0].asGcRef();
    }
};

/// JS RegExp (`LayoutKind.dyn_array`, `shape_or_type = KIND_REGEXP`).
/// Slots: `[pattern_str: GcRef, flags_str: GcRef, last_index: i32]`.
pub const JsRegExp = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, pattern: []const u8, flags: []const u8) ?value_mod.GcRef {
        const p_ref = JsString.alloc(heap, pattern) orelse return null;
        const f_ref = JsString.alloc(heap, flags) orelse return null;
        const ref = heap.allocObject(3 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_REGEXP, 3) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromGcRef(p_ref);
        slots[1] = value_mod.DynVal.fromGcRef(f_ref);
        slots[2] = value_mod.DynVal.fromInt32(0);
        return ref;
    }

    pub inline fn isRegExp(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_REGEXP;
    }

    pub inline fn patternBytes(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]const u8 {
        if (!isRegExp(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        const pr = slots[0].asGcRef() orelse return null;
        return JsString.bytes(heap, pr);
    }

    pub inline fn flagsBytes(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]const u8 {
        if (!isRegExp(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        const fr = slots[1].asGcRef() orelse return null;
        return JsString.bytes(heap, fr);
    }
};

/// JS Symbol (`LayoutKind.dyn_array`, `shape_or_type = KIND_SYMBOL`).
/// Slots: `[sym_id: i32, desc_str: DynVal]`.
pub const JsSymbol = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, sym_id: i32, desc: value_mod.DynVal) ?value_mod.GcRef {
        const ref = heap.allocObject(2 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_SYMBOL, 2) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromInt32(sym_id);
        slots[1] = desc;
        return ref;
    }

    pub inline fn isSymbol(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_SYMBOL;
    }

    pub inline fn symId(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?i32 {
        if (!isSymbol(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        return slots[0].asInt32();
    }

    pub inline fn description(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        if (!isSymbol(heap, ref)) return value_mod.DynVal.undefined_val;
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.undefined_val;
        return slots[1];
    }
};

/// JS BigInt (`LayoutKind.blob`, `shape_or_type = KIND_BIGINT`).
/// Payload: `[sign: u8, pad: 3, limb_count: u32, limbs: [limb_count]u32]` little-endian.
/// `sign = 0` for >= 0, `sign = 1` for < 0; `0n` has `sign = 0, limb_count = 0`.
pub const JsBigInt = struct {
    pub fn allocLimbs(heap: *gc_heap.GcHeap, neg: bool, limbs: []const u32) ?value_mod.GcRef {
        var n = limbs.len;
        while (n > 0 and limbs[n - 1] == 0) n -= 1;
        const payload_bytes: u32 = @intCast(8 + n * 4);
        const ref = heap.allocObject(payload_bytes, .blob, KIND_BIGINT, 0) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        raw[0] = if (n > 0 and neg) 1 else 0;
        raw[1] = 0;
        raw[2] = 0;
        raw[3] = 0;
        std.mem.writeInt(u32, raw[4..8], @intCast(n), .little);
        for (0..n) |i| {
            std.mem.writeInt(u32, raw[8 + i * 4 ..][0..4], limbs[i], .little);
        }
        return ref;
    }

    pub fn alloc(heap: *gc_heap.GcHeap, v: i64) ?value_mod.GcRef {
        if (v == 0) return allocLimbs(heap, false, &.{});
        const neg = v < 0;
        const mag: u64 = if (neg) @as(u64, @bitCast(-%v)) else @intCast(v);
        var limbs: [2]u32 = .{ @truncate(mag), @truncate(mag >> 32) };
        return allocLimbs(heap, neg, &limbs);
    }

    pub fn allocU64(heap: *gc_heap.GcHeap, v: u64) ?value_mod.GcRef {
        if (v == 0) return allocLimbs(heap, false, &.{});
        var limbs: [2]u32 = .{ @truncate(v), @truncate(v >> 32) };
        return allocLimbs(heap, false, &limbs);
    }

    pub inline fn isBigInt(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .blob and hdr.shape_or_type == KIND_BIGINT;
    }

    pub inline fn isNeg(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        if (!isBigInt(heap, ref)) return false;
        const raw = heap.payloadBytes(ref) orelse return false;
        return raw[0] != 0;
    }

    pub inline fn limbCount(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) usize {
        if (!isBigInt(heap, ref)) return 0;
        const raw = heap.payloadBytes(ref) orelse return 0;
        return @intCast(std.mem.readInt(u32, raw[4..8], .little));
    }

    pub inline fn limbAt(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef, idx: usize) u32 {
        const raw = heap.payloadBytes(ref) orelse return 0;
        const off = 8 + idx * 4;
        return std.mem.readInt(u32, raw[off..][0..4], .little);
    }

    pub fn valueU64(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?u64 {
        if (!isBigInt(heap, ref)) return null;
        const n = limbCount(heap, ref);
        const lo: u64 = if (n >= 1) limbAt(heap, ref, 0) else 0;
        const hi: u64 = if (n >= 2) limbAt(heap, ref, 1) else 0;
        const mag = lo | (hi << 32);
        return if (isNeg(heap, ref)) (0 -% mag) else mag;
    }

    pub fn value(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?i64 {
        const u = valueU64(heap, ref) orelse return null;
        return @bitCast(u);
    }

    pub fn cmpMag(heap: *const gc_heap.GcHeap, a: value_mod.GcRef, b: value_mod.GcRef) std.math.Order {
        const na = limbCount(heap, a);
        const nb = limbCount(heap, b);
        if (na != nb) return std.math.order(na, nb);
        var i = na;
        while (i > 0) {
            i -= 1;
            const la = limbAt(heap, a, i);
            const lb = limbAt(heap, b, i);
            if (la != lb) return std.math.order(la, lb);
        }
        return .eq;
    }

    pub fn cmp(heap: *const gc_heap.GcHeap, a: value_mod.GcRef, b: value_mod.GcRef) std.math.Order {
        const na = isNeg(heap, a);
        const nb = isNeg(heap, b);
        if (na != nb) return if (na) .lt else .gt;
        const mo = cmpMag(heap, a, b);
        return if (na) mo.invert() else mo;
    }

    pub fn equals(heap: *const gc_heap.GcHeap, a: value_mod.GcRef, b: value_mod.GcRef) bool {
        return cmp(heap, a, b) == .eq;
    }

    pub fn negate(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef) ?value_mod.GcRef {
        const n = limbCount(heap, a);
        if (n == 0) return allocLimbs(heap, false, &.{});
        var limbs: arena_mod.PalVec(u32) = .{};
        defer limbs.deinit(arena);
        for (0..n) |i| _ = limbs.append(arena, limbAt(heap, a, i));
        return allocLimbs(heap, !isNeg(heap, a), limbs.items);
    }

    fn addMag(heap: *const gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, b: value_mod.GcRef, out: *arena_mod.PalVec(u32)) void {
        const na = limbCount(heap, a);
        const nb = limbCount(heap, b);
        const m = @max(na, nb);
        var carry: u64 = 0;
        for (0..m) |i| {
            const la: u64 = if (i < na) limbAt(heap, a, i) else 0;
            const lb: u64 = if (i < nb) limbAt(heap, b, i) else 0;
            const sum = la + lb + carry;
            _ = out.append(arena, @truncate(sum));
            carry = sum >> 32;
        }
        if (carry != 0) _ = out.append(arena, @truncate(carry));
    }

    // Assumes |a| >= |b|
    fn subMag(heap: *const gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, b: value_mod.GcRef, out: *arena_mod.PalVec(u32)) void {
        const na = limbCount(heap, a);
        const nb = limbCount(heap, b);
        var borrow: i64 = 0;
        for (0..na) |i| {
            const la: i64 = limbAt(heap, a, i);
            const lb: i64 = if (i < nb) limbAt(heap, b, i) else 0;
            var diff = la - lb - borrow;
            if (diff < 0) {
                diff += 0x1_0000_0000;
                borrow = 1;
            } else {
                borrow = 0;
            }
            _ = out.append(arena, @intCast(diff));
        }
    }

    pub fn add(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, b: value_mod.GcRef) ?value_mod.GcRef {
        const na = isNeg(heap, a);
        const nb = isNeg(heap, b);
        var out: arena_mod.PalVec(u32) = .{};
        defer out.deinit(arena);
        if (na == nb) {
            addMag(heap, arena, a, b, &out);
            return allocLimbs(heap, na, out.items);
        }
        const ord = cmpMag(heap, a, b);
        if (ord == .eq) return allocLimbs(heap, false, &.{});
        if (ord == .gt) {
            subMag(heap, arena, a, b, &out);
            return allocLimbs(heap, na, out.items);
        } else {
            subMag(heap, arena, b, a, &out);
            return allocLimbs(heap, nb, out.items);
        }
    }

    pub fn sub(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, b: value_mod.GcRef) ?value_mod.GcRef {
        const nb_neg = negate(heap, arena, b) orelse return null;
        return add(heap, arena, a, nb_neg);
    }

    pub fn mul(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, b: value_mod.GcRef) ?value_mod.GcRef {
        const na = limbCount(heap, a);
        const nb = limbCount(heap, b);
        if (na == 0 or nb == 0) return allocLimbs(heap, false, &.{});
        var out: arena_mod.PalVec(u32) = .{};
        defer out.deinit(arena);
        for (0..na + nb) |_| _ = out.append(arena, 0);
        for (0..na) |i| {
            const la: u64 = limbAt(heap, a, i);
            var carry: u64 = 0;
            for (0..nb) |j| {
                const lb: u64 = limbAt(heap, b, j);
                const prod = la * lb + out.items[i + j] + carry;
                out.items[i + j] = @truncate(prod);
                carry = prod >> 32;
            }
            var k = i + nb;
            while (carry > 0 and k < out.items.len) : (k += 1) {
                const s = @as(u64, out.items[k]) + carry;
                out.items[k] = @truncate(s);
                carry = s >> 32;
            }
        }
        return allocLimbs(heap, isNeg(heap, a) != isNeg(heap, b), out.items);
    }

    pub fn pow(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, base: value_mod.GcRef, exp_u: u64) ?value_mod.GcRef {
        var acc = alloc(heap, 1) orelse return null;
        var b = base;
        var e = exp_u;
        while (e > 0) : (e >>= 1) {
            if ((e & 1) != 0) acc = mul(heap, arena, acc, b) orelse return null;
            if (e > 1) b = mul(heap, arena, b, b) orelse return null;
        }
        return acc;
    }

    pub fn shl(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, bits: u32) ?value_mod.GcRef {
        const na = limbCount(heap, a);
        if (na == 0 or bits == 0) return a;
        const word_sh = bits / 32;
        const bit_sh: u5 = @intCast(bits % 32);
        var out: arena_mod.PalVec(u32) = .{};
        defer out.deinit(arena);
        for (0..word_sh) |_| _ = out.append(arena, 0);
        var carry: u32 = 0;
        for (0..na) |i| {
            const w = limbAt(heap, a, i);
            const lo = if (bit_sh == 0) w else ((w << bit_sh) | carry);
            carry = if (bit_sh == 0) 0 else @intCast(@as(u64, w) >> @intCast(32 - @as(u6, bit_sh)));
            _ = out.append(arena, lo);
        }
        if (carry != 0) _ = out.append(arena, carry);
        return allocLimbs(heap, isNeg(heap, a), out.items);
    }

    pub fn shr(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, a: value_mod.GcRef, bits: u32) ?value_mod.GcRef {
        const na = limbCount(heap, a);
        if (na == 0 or bits == 0) return a;
        const word_sh = bits / 32;
        if (word_sh >= na) return alloc(heap, if (isNeg(heap, a)) -1 else 0);
        const bit_sh: u5 = @intCast(bits % 32);
        var out: arena_mod.PalVec(u32) = .{};
        defer out.deinit(arena);
        for (word_sh..na) |i| {
            const cur = limbAt(heap, a, i);
            const next = if (i + 1 < na) limbAt(heap, a, i + 1) else 0;
            const v = if (bit_sh == 0) cur else ((cur >> bit_sh) | @as(u32, @truncate(@as(u64, next) << @intCast(32 - @as(u6, bit_sh)))));
            _ = out.append(arena, v);
        }
        return allocLimbs(heap, isNeg(heap, a), out.items);
    }

    pub fn formatRadix(heap: *const gc_heap.GcHeap, arena: *arena_mod.PalArena, ref: value_mod.GcRef, radix: u32, out: *arena_mod.PalVec(u8)) void {
        const n = limbCount(heap, ref);
        if (n == 0) {
            _ = out.append(arena, '0');
            return;
        }
        const r: u64 = if (radix >= 2 and radix <= 36) radix else 10;
        var tmp: arena_mod.PalVec(u32) = .{};
        defer tmp.deinit(arena);
        for (0..n) |i| _ = tmp.append(arena, limbAt(heap, ref, i));
        var digs: arena_mod.PalVec(u8) = .{};
        defer digs.deinit(arena);
        const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
        while (tmp.items.len > 0) {
            var rem: u64 = 0;
            var i = tmp.items.len;
            while (i > 0) {
                i -= 1;
                const cur = (rem << 32) | tmp.items[i];
                tmp.items[i] = @intCast(cur / r);
                rem = cur % r;
            }
            while (tmp.items.len > 0 and tmp.items[tmp.items.len - 1] == 0) tmp.items.len -= 1;
            _ = digs.append(arena, alphabet[@intCast(rem)]);
        }
        if (isNeg(heap, ref)) _ = out.append(arena, '-');
        var k = digs.items.len;
        while (k > 0) {
            k -= 1;
            _ = out.append(arena, digs.items[k]);
        }
    }

    pub fn parseStr(heap: *gc_heap.GcHeap, arena: *arena_mod.PalArena, raw: []const u8) ?value_mod.GcRef {
        var s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len == 0) return alloc(heap, 0);
        var neg = false;
        if (s[0] == '-') {
            neg = true;
            s = s[1..];
        } else if (s[0] == '+') {
            s = s[1..];
        }
        var radix: u64 = 10;
        if (s.len >= 2 and s[0] == '0') {
            if (s[1] == 'x' or s[1] == 'X') {
                radix = 16;
                s = s[2..];
            } else if (s[1] == 'o' or s[1] == 'O') {
                radix = 8;
                s = s[2..];
            } else if (s[1] == 'b' or s[1] == 'B') {
                radix = 2;
                s = s[2..];
            }
        }
        if (s.len == 0) return null;
        var limbs: arena_mod.PalVec(u32) = .{};
        defer limbs.deinit(arena);
        for (s) |ch| {
            if (ch == '_') continue;
            const d: u64 = if (ch >= '0' and ch <= '9')
                ch - '0'
            else if (ch >= 'a' and ch <= 'z')
                ch - 'a' + 10
            else if (ch >= 'A' and ch <= 'Z')
                ch - 'A' + 10
            else
                return null;
            if (d >= radix) return null;
            var carry: u64 = d;
            for (limbs.items) |*w| {
                const v = @as(u64, w.*) * radix + carry;
                w.* = @truncate(v);
                carry = v >> 32;
            }
            if (carry != 0) _ = limbs.append(arena, @truncate(carry));
        }
        return allocLimbs(heap, neg, limbs.items);
    }
};

/// JS Proxy (`LayoutKind.dyn_array`, `shape_or_type = KIND_PROXY`).
/// Slots: `[target: DynVal, handler: DynVal]`.
pub const JsProxy = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, target_v: value_mod.DynVal, handler_v: value_mod.DynVal) ?value_mod.GcRef {
        const ref = heap.allocObject(2 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_PROXY, 2) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = target_v;
        slots[1] = handler_v;
        return ref;
    }

    pub inline fn isProxy(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_PROXY;
    }

    pub inline fn target(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.undefined_val;
        return slots[0];
    }

    pub inline fn handler(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.undefined_val;
        return slots[1];
    }
};

/// JS Property Accessor (`LayoutKind.dyn_array`, `shape_or_type = KIND_ACCESSOR`).
/// Slots: `[getter: DynVal, setter: DynVal]`.
pub const JsAccessor = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, getter: value_mod.DynVal, setter: value_mod.DynVal) ?value_mod.GcRef {
        const ref = heap.allocObject(2 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_ACCESSOR, 2) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = getter;
        slots[1] = setter;
        return ref;
    }

    pub inline fn isAccessor(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_ACCESSOR;
    }
};

/// JS TypedArray / DataView view over a `JsBuffer` (`LayoutKind.dyn_array`, `shape_or_type = KIND_TYPED_VIEW`).
/// Slots: `[backing_buf: GcRef, byte_offset: i32, byte_length: i32, view_kind: i32, custom_proto: DynVal]`.
/// `view_kind`: 0=DataView, 1=Uint8Array, 2=Int8Array, 3=Uint16Array, 4=Int16Array,
///              5=Uint32Array, 6=Int32Array, 7=Float32Array, 8=Float64Array, 9=BigInt64Array, 10=BigUint64Array.
pub const JsTypedView = struct {
    pub const KIND_DATAVIEW: i32 = 0;
    pub const KIND_UINT8: i32 = 1;
    pub const KIND_INT8: i32 = 2;
    pub const KIND_UINT16: i32 = 3;
    pub const KIND_INT16: i32 = 4;
    pub const KIND_UINT32: i32 = 5;
    pub const KIND_INT32: i32 = 6;
    pub const KIND_FLOAT32: i32 = 7;
    pub const KIND_FLOAT64: i32 = 8;
    pub const KIND_BIGINT64: i32 = 9;
    pub const KIND_BIGUINT64: i32 = 10;
    pub const KIND_UINT8_CLAMPED: i32 = 11;

    pub inline fn elemSize(kind: i32) u32 {
        return switch (kind) {
            KIND_UINT8, KIND_INT8, KIND_UINT8_CLAMPED => 1,
            KIND_UINT16, KIND_INT16 => 2,
            KIND_UINT32, KIND_INT32, KIND_FLOAT32 => 4,
            KIND_FLOAT64, KIND_BIGINT64, KIND_BIGUINT64 => 8,
            else => 1,
        };
    }

    pub inline fn viewKind(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) i32 {
        const slots = JsObject.slotSlice(heap, ref) orelse return KIND_UINT8;
        return if (slots.len > 3) (slots[3].asInt32() orelse KIND_UINT8) else KIND_UINT8;
    }

    pub fn alloc(heap: *gc_heap.GcHeap, backing: value_mod.GcRef, byte_offset: u32, byte_length: u32, kind: i32) ?value_mod.GcRef {
        const ref = heap.allocObject(5 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_TYPED_VIEW, 5) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromGcRef(backing);
        slots[1] = value_mod.DynVal.fromInt32(@intCast(byte_offset));
        slots[2] = value_mod.DynVal.fromInt32(@intCast(byte_length));
        slots[3] = value_mod.DynVal.fromInt32(kind);
        slots[4] = value_mod.DynVal.null_val;
        return ref;
    }

    pub inline fn customProto(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) value_mod.DynVal {
        const slots = JsObject.slotSlice(heap, ref) orelse return value_mod.DynVal.null_val;
        return if (slots.len > 4) slots[4] else value_mod.DynVal.null_val;
    }

    pub inline fn isTypedView(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_TYPED_VIEW;
    }

    pub fn sliceMut(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]u8 {
        if (!isTypedView(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        const buf_r = slots[0].asGcRef() orelse return null;
        const full = JsBuffer.sliceMut(heap, buf_r) orelse return null;
        const off: usize = @intCast(@max(0, slots[1].asInt32() orelse 0));
        const len: usize = @intCast(@max(0, slots[2].asInt32() orelse 0));
        if (off > full.len) return full[0..0];
        return full[off..@min(off + len, full.len)];
    }
};

/// Native Zig host function callable from JS (`LayoutKind.dyn_array`, `shape_or_type = KIND_NATIVE_FN`).
/// Slots: `[native_id: i32, bound_this: DynVal, extra_props: DynVal]`.
pub const JsNativeFn = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, native_id: u32, bound_this: value_mod.DynVal) ?value_mod.GcRef {
        const ref = heap.allocObject(3 * @sizeOf(value_mod.DynVal), .dyn_array, KIND_NATIVE_FN, 3) orelse return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        slots[0] = value_mod.DynVal.fromInt32(@intCast(native_id));
        slots[1] = bound_this;
        slots[2] = value_mod.DynVal.null_val;
        return ref;
    }

    pub inline fn isNativeFn(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .dyn_array and hdr.shape_or_type == KIND_NATIVE_FN;
    }

    pub inline fn nativeId(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?u32 {
        if (!isNativeFn(heap, ref)) return null;
        const slots = JsObject.slotSlice(heap, ref) orelse return null;
        const id = slots[0].asInt32() orelse return null;
        return @intCast(id);
    }
};

test "ShapeTable transitions share hidden classes, overflow, and prototype lookup" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var heap = gc_heap.GcHeap.init(arena_mod.TestBacking.vtable(), 128 * 1024).?;
    defer heap.deinit(&arena);

    var atoms = atom_mod.AtomTable.init(&arena);
    defer atoms.deinit();
    var shapes = ShapeTable.init(&arena).?;
    defer shapes.deinit();

    const a_x = atoms.intern("x").?;
    const a_y = atoms.intern("y").?;

    const p1 = JsObject.alloc(&heap, 4).?;
    const p2 = JsObject.alloc(&heap, 4).?;
    try std.testing.expect(JsObject.setProp(&heap, &arena, &shapes, p1, a_x, value_mod.DynVal.fromInt32(10)));
    try std.testing.expect(JsObject.setProp(&heap, &arena, &shapes, p1, a_y, value_mod.DynVal.fromInt32(20)));
    try std.testing.expect(JsObject.setProp(&heap, &arena, &shapes, p2, a_x, value_mod.DynVal.fromInt32(30)));
    try std.testing.expect(JsObject.setProp(&heap, &arena, &shapes, p2, a_y, value_mod.DynVal.fromInt32(40)));

    // Both `{x, y}` objects share the exact same hidden-class ShapeId!
    try std.testing.expectEqual(heap.headerPtr(p1).?.shape_or_type, heap.headerPtr(p2).?.shape_or_type);
    try std.testing.expectEqual(@as(i32, 10), JsObject.getProp(&heap, &shapes, p1, a_x).asInt32().?);
    try std.testing.expectEqual(@as(i32, 40), JsObject.getProp(&heap, &shapes, p2, a_y).asInt32().?);

    // Overflow beyond inline slots (> 8 properties).
    var buf: [16]u8 = undefined;
    for (0..20) |i| {
        const name = std.fmt.bufPrint(&buf, "prop_{d}", .{i}) catch unreachable;
        const a = atoms.intern(name).?;
        try std.testing.expect(JsObject.setProp(&heap, &arena, &shapes, p1, a, value_mod.DynVal.fromInt32(@intCast(i * 3))));
    }
    const a_19 = atoms.intern("prop_19").?;
    try std.testing.expectEqual(@as(i32, 57), JsObject.getProp(&heap, &shapes, p1, a_19).asInt32().?);

    // Prototype inheritance.
    const child = JsObject.allocWithProto(&heap, 4, value_mod.DynVal.fromGcRef(p1)).?;
    try std.testing.expectEqual(@as(i32, 57), JsObject.getProp(&heap, &shapes, child, a_19).asInt32().?);

    // JsString & JsArray
    const s = JsString.alloc(&heap, "hello").?;
    try std.testing.expectEqualStrings("hello", JsString.bytes(&heap, s).?);
    const arr = JsArray.alloc(&heap, 2).?;
    for (0..10) |i| {
        try std.testing.expect(JsArray.push(&heap, &arena, arr, value_mod.DynVal.fromInt32(@intCast(i))));
    }
    try std.testing.expectEqual(@as(u32, 10), JsArray.length(&heap, arr));
    try std.testing.expectEqual(@as(i32, 9), JsArray.getElem(&heap, arr, 9).asInt32().?);
}
