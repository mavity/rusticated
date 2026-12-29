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

    pub inline fn bytes(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]const u8 {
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
/// Payload: `[val: i64]` little-endian.
pub const JsBigInt = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, v: i64) ?value_mod.GcRef {
        const ref = heap.allocObject(8, .blob, KIND_BIGINT, 0) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        std.mem.writeInt(i64, raw[0..8], v, .little);
        return ref;
    }

    pub inline fn isBigInt(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) bool {
        const hdr = heap.headerPtr(ref) orelse return false;
        return hdr.layout == .blob and hdr.shape_or_type == KIND_BIGINT;
    }

    pub inline fn value(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?i64 {
        if (!isBigInt(heap, ref)) return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        return std.mem.readInt(i64, raw[0..8], .little);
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
