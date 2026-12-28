//! Freestanding JavaScript / TypeScript execution runtime (`JsRuntime`) over
//! the Hourglass Managed Heap (`GcHeap`), `AtomTable`, `ShapeTable`, and
//! SSA Runtime Kernel (`IrFunc`). Zero relocations.

const std = @import("std");
const arena_mod = @import("../../core/arena.zig");
const errors = @import("../../core/errors.zig");
const value_mod = @import("../../core/value.zig");
const func_mod = @import("../../srk/func.zig");
const gc_heap_mod = @import("../../mem/gc_heap.zig");
const frame_mod = @import("../../interp/frame.zig");
const despatch = @import("../../interp/despatch.zig");
const atom_mod = @import("atom.zig");
const shape_mod = @import("shape.zig");
const parser_mod = @import("parser.zig");

pub const JsRuntime = struct {
    arena: *arena_mod.PalArena,
    heap: gc_heap_mod.GcHeap,
    atoms: atom_mod.AtomTable,
    shapes: shape_mod.ShapeTable,

    pub fn init(arena: *arena_mod.PalArena, heap_backing: arena_mod.BackingVtable, heap_bytes: usize) ?JsRuntime {
        var heap = gc_heap_mod.GcHeap.init(heap_backing, heap_bytes) orelse return null;
        const shapes = shape_mod.ShapeTable.init(arena) orelse {
            heap.deinit(arena);
            return null;
        };
        return .{
            .arena = arena,
            .heap = heap,
            .atoms = atom_mod.AtomTable.init(arena),
            .shapes = shapes,
        };
    }

    pub fn deinit(self: *JsRuntime) void {
        self.shapes.deinit();
        self.atoms.deinit();
        self.heap.deinit(self.arena);
    }

    fn icGetProp(ctx: ?*anyopaque, obj_bits: u64, atom_raw: u32) u64 {
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const dv: value_mod.DynVal = .{ .bits = obj_bits };
        const ref = dv.asGcRef() orelse return value_mod.DynVal.undefined_val.bits;
        return shape_mod.JsObject.getProp(&self.heap, &self.shapes, ref, @enumFromInt(atom_raw)).bits;
    }

    fn icSetProp(ctx: ?*anyopaque, obj_bits: u64, atom_raw: u32, val_bits: u64) bool {
        const self: *JsRuntime = @ptrCast(@alignCast(ctx.?));
        const dv: value_mod.DynVal = .{ .bits = obj_bits };
        const ref = dv.asGcRef() orelse return false;
        return shape_mod.JsObject.setProp(&self.heap, self.arena, &self.shapes, ref, @enumFromInt(atom_raw), .{ .bits = val_bits });
    }

    /// Compiles a JS/TS function source string into an SSA Resume kernel `SrkFunc`
    /// and invokes it with `args` over the Managed Heap and inline caches.
    pub fn evalFunction(self: *JsRuntime, src: []const u8, args: []const u64) errors.Result(u64) {
        var f: func_mod.SrkFunc = .{};
        defer f.deinit(self.arena);

        var p = parser_mod.Parser.init(self.arena, &self.atoms, src, &f);
        defer p.deinit();
        const perr = p.compileFunction();
        if (perr != .none) return .{ .err = perr };

        var env: despatch.InterpEnv = .{
            .arena = self.arena,
            .gc_heap = &self.heap,
            .ic_ctx = self,
            .ic_get_prop_fn = icGetProp,
            .ic_set_prop_fn = icSetProp,
        };
        var fiber: frame_mod.Fiber = .{};
        defer fiber.deinit(self.arena);
        const push_err = fiber.pushFrame(self.arena, &f, args, 0, false);
        if (push_err != .none) return .{ .err = push_err };

        const st = despatch.runFiber(&env, &fiber);
        if (st == .trapped) return .{ .err = fiber.last_error };
        return .{ .ok = fiber.return_value };
    }
};

test "JsRuntime executes TypeScript function with Managed Heap objects, hidden classes, for-loop, and ternary" {
    var arena = arena_mod.PalArena.init(arena_mod.TestBacking.vtable());
    defer arena.deinit();

    var rt = JsRuntime.init(&arena, arena_mod.TestBacking.vtable(), 64 * 1024).?;
    defer rt.deinit();

    const ts_src =
        \\interface Point { x: number; y: number; }
        \\export function walk(n: number): number {
        \\  let pt: Point = { x: n, y: n * 2 };
        \\  for (let i: number = 0; i < 3; i = i + 1) {
        \\    pt.x = pt.x + pt.y;
        \\  }
        \\  return pt.x > 50 ? pt.x : 0;
        \\}
    ;

    // n = 10 -> y = 20; pt.x = 10 + 20 + 20 + 20 = 70 (> 50 -> 70)
    const r1 = rt.evalFunction(ts_src, &.{10});
    try std.testing.expect(!r1.isErr());
    try std.testing.expectEqual(@as(u64, 70), r1.ok);

    // n = 5 -> y = 10; pt.x = 5 + 10 + 10 + 10 = 35 (<= 50 -> 0)
    const r2 = rt.evalFunction(ts_src, &.{5});
    try std.testing.expect(!r2.isErr());
    try std.testing.expectEqual(@as(u64, 0), r2.ok);
}
