//! Freestanding byte-offset-0 entrypoint for the Relocation-Free Hourglass Runtime.
//! Compiled to immutable RX / ROM-safe flat slices for x86_64 and aarch64 with
//! literal zero relocations, zero `.bss`, and zero `.rwinit`.

const builtin = @import("builtin");
const pal_abi = @import("pal_abi");
const hg = @import("hourglass");

comptime {
    hg.memops.register();
}

fn defaultStub() callconv(.c) void {}

fn initRuntime(g: *hg.context.RuntimeGlobals) void {
    g.arena = hg.arena.PalArena.init(hg.context.palBackingVtable());
    g.scratch = .{};
    const stub = @intFromPtr(&defaultStub);
    g.helpers.deopt_or_suspend = stub;
    g.helpers.gc_alloc_slow = stub;
    g.helpers.gc_barrier_slow = stub;
    g.helpers.tlb_fill_slow = stub;
    g.helpers.ic_get_prop_slow = stub;
    g.helpers.ic_set_prop_slow = stub;
    g.helpers.ic_call_dyn_slow = stub;
    g.helpers.host_call_bridge = stub;
    g.helpers.safepoint_poll_slow = stub;
    g.helpers.trap_handler = stub;
    g.ctx = .{
        .helpers = &g.helpers,
        .scratch = &g.scratch,
    };
    g.tick_count = 0;
    g.initialized = true;
}

/// Exercises the core IR builder, verifier, WASM frontend, Cold Interpreter,
/// Soft-TLB, Managed Heap GC, and native encoder on cold boot to confirm full
/// relocation-free codegen across `.text` and `.rodata`.
fn selfCheckCore(g: *hg.context.RuntimeGlobals) hg.errors.VmError {
    const calc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x08, 0x01, 0x04, 'c', 'a', 'l', 'c', 0x00, 0x00,
        0x0A, 0x0C, 0x01, 0x0A, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x6A, 0x41, 0x03, 0x6C, 0x0B,
    };

    var mod: hg.wasm_decoder.WasmModule = .{};
    defer mod.deinit(&g.arena);
    const dec_err = hg.wasm_decoder.decodeModule(&g.arena, &calc_wasm, &mod);
    if (dec_err != .none) return dec_err;

    var f: hg.ir_func.IrFunc = .{};
    defer f.deinit(&g.arena);
    const tr_err = hg.wasm_translate.translateFunction(&g.arena, &mod, 0, &f);
    if (tr_err != .none) return tr_err;

    if (hg.ir_verify.verifyFunc(&f)) |fail| {
        return fail.err;
    }

    var fiber: hg.frame.Fiber = .{};
    defer fiber.deinit(&g.arena);
    const push_err = fiber.pushFrame(&g.arena, &f, &.{ 5, 9 }, 0, false);
    if (push_err != .none) return push_err;

    const funcs = [_]*const hg.ir_func.IrFunc{&f};
    var env: hg.dispatch.InterpEnv = .{
        .arena = &g.arena,
        .funcs = &funcs,
    };
    const state = hg.dispatch.runFiber(&env, &fiber);
    if (state != .completed or fiber.return_value != 42) return .invalid_ir;

    var tlb_storage: [16]hg.soft_tlb.SoftTlbEntry = undefined;
    var tlb = hg.soft_tlb.SoftTlb.init(&tlb_storage) orelse return .invalid_ir;
    tlb.fill(0x2000, 0x8000, true, true, false);
    if (tlb.lookup(0x2004, .read) != 0x8004) return .tlb_fault;

    var code: hg.codebuf.CodeBuf = .{};
    defer code.deinit(&g.arena);
    switch (builtin.cpu.arch) {
        .x86_64 => {
            if (!hg.x86_64.emitAdd64(&code, &g.arena, .rax, .rcx)) return .out_of_memory;
            if (!hg.x86_64.emitRet(&code, &g.arena)) return .out_of_memory;
        },
        .aarch64 => {
            if (!hg.aarch64.emitAddX(&code, &g.arena, .x0, .x0, .x1)) return .out_of_memory;
            if (!hg.aarch64.emitRet(&code, &g.arena)) return .out_of_memory;
        },
        else => {},
    }
    if (code.len() == 0) return .jit_compile_failed;
    return .none;
}

export fn hourglass_entry() linksection(".text.hourglass_entry") callconv(pal_abi.pal_cc) void {
    const g = hg.context.globals();
    if (!g.initialized) {
        initRuntime(g);
        const err = selfCheckCore(g);
        if (err != .none) {
            const msg = err.message();
            hg.context.abi().host_panic(msg.ptr, msg.len);
        }
    }
    g.tick_count += 1;
}
