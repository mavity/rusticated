//! Tri-color incremental write barriers (LuaJIT forward/backward barrier model)
//! and bounded-quantum GC step helpers for the Managed Heap Substrate.
//! Zero relocations; backed by concrete `*PalArena`.

const arena_mod = @import("../core/arena.zig");
const value_mod = @import("../core/value.zig");
const gc_heap = @import("gc_heap.zig");

/// Forward barrier for fixed-layout structs/objects: shades a white `child` gray
/// when stored into a black `parent`.
pub inline fn barrierForward(
    heap: *gc_heap.GcHeap,
    arena: *arena_mod.PalArena,
    parent: value_mod.GcRef,
    child: value_mod.GcRef,
) void {
    heap.writeBarrier(arena, parent, child);
}

/// Forward barrier for `DynVal` field/element stores (fast no-op for scalars/immediates).
pub inline fn barrierDynVal(
    heap: *gc_heap.GcHeap,
    arena: *arena_mod.PalArena,
    parent: value_mod.GcRef,
    val: value_mod.DynVal,
) void {
    if (val.asGcRef()) |child| {
        heap.writeBarrier(arena, parent, child);
    }
}

/// Backward barrier for frequently mutated containers (JS objects, arrays, maps):
/// reverts a black `parent` to gray and pushes it onto `gray_stack` so repeated
/// mutations don't re-trigger barriers.
pub fn barrierBack(
    heap: *gc_heap.GcHeap,
    arena: *arena_mod.PalArena,
    parent: value_mod.GcRef,
) void {
    const hdr = heap.headerPtr(parent) orelse return;
    if (hdr.color() != .black) return;
    hdr.setColor(.gray);
    _ = heap.gray_stack.append(arena, parent);
}

test "Write barriers preserve tri-color invariant across forward and backward mutations" {
    const std = @import("std");
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var heap = gc_heap.GcHeap.init(arena_mod.TestBacking.vtable(), 64 * 1024).?;
    defer heap.deinit(&arena);

    const parent = heap.allocObject(16, .shape_obj, 1, 2).?;
    const child = heap.allocObject(16, .blob, 0, 0).?;

    heap.headerPtr(parent).?.setColor(.black);
    try std.testing.expectEqual(gc_heap.GcColor.white, heap.headerPtr(child).?.color());

    barrierDynVal(&heap, &arena, parent, value_mod.DynVal.fromGcRef(child));
    try std.testing.expectEqual(gc_heap.GcColor.gray, heap.headerPtr(child).?.color());

    barrierBack(&heap, &arena, parent);
    try std.testing.expectEqual(gc_heap.GcColor.gray, heap.headerPtr(parent).?.color());
}
