//! QuickJS-inspired hidden-class `ShapeTable` and Managed Heap `JsObject`
//! property storage with tri-color GC write barriers.
//! Zero relocations; backed by concrete `*PalArena` and `*GcHeap`.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const value_mod = @import("../../core/value.zig");
const gc_heap = @import("../../mem/gc_heap.zig");
const gc_barrier = @import("../../mem/gc_barrier.zig");
const atom_mod = @import("atom.zig");

pub const ShapeId = u32;
pub const ROOT_SHAPE: ShapeId = 0;

pub const PropFlags = packed struct(u8) {
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
    _pad: u5 = 0,
};

const ShapeNode = struct {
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
};

/// Inline-slot JS object on `GcHeap` (`LayoutKind.shape_obj`).
/// Payload holds `slot_cap` contiguous `DynVal`s (8 bytes each).
pub const JsObject = struct {
    pub fn alloc(heap: *gc_heap.GcHeap, slot_cap: u16) ?value_mod.GcRef {
        const cap = @max(slot_cap, 4);
        const ref = heap.allocObject(@as(usize, cap) * @sizeOf(value_mod.DynVal), .shape_obj, ROOT_SHAPE, cap) orelse return null;
        const slots = slotSlice(heap, ref) orelse return null;
        for (slots) |*s| s.* = value_mod.DynVal.undefined_val;
        return ref;
    }

    pub inline fn slotSlice(heap: *const gc_heap.GcHeap, ref: value_mod.GcRef) ?[]value_mod.DynVal {
        const hdr = heap.headerPtr(ref) orelse return null;
        const raw = heap.payloadBytes(ref) orelse return null;
        const ptr: [*]value_mod.DynVal = @ptrCast(@alignCast(raw));
        return ptr[0..hdr.slot_count];
    }

    pub fn getProp(heap: *const gc_heap.GcHeap, shapes: *const ShapeTable, obj: value_mod.GcRef, atom: atom_mod.Atom) value_mod.DynVal {
        const hdr = heap.headerPtr(obj) orelse return value_mod.DynVal.undefined_val;
        const slot = shapes.findProp(hdr.shape_or_type, atom) orelse return value_mod.DynVal.undefined_val;
        const slots = slotSlice(heap, obj) orelse return value_mod.DynVal.undefined_val;
        if (slot >= slots.len) return value_mod.DynVal.undefined_val;
        return slots[slot];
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
        const tr = shapes.transition(hdr.shape_or_type, atom) orelse return false;
        const slots = slotSlice(heap, obj) orelse return false;
        if (tr.slot >= slots.len) return false;
        hdr.shape_or_type = tr.shape;
        slots[tr.slot] = val;
        gc_barrier.barrierDynVal(heap, arena, obj, val);
        return true;
    }
};

test "ShapeTable transitions share hidden classes and JsObject stores/loads DynVal properties" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var heap = gc_heap.GcHeap.init(arena_mod.TestBacking.vtable(), 64 * 1024).?;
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
}
