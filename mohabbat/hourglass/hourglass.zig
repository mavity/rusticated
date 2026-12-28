//! Five-Layer Hourglass freestanding Zig runtime root module.

pub const errors = @import("core/errors.zig");
pub const relptr = @import("core/relptr.zig");
pub const value = @import("core/value.zig");
pub const arena = @import("core/arena.zig");
pub const context = @import("core/context.zig");
pub const memops = @import("core/memops.zig");

pub const srk_types = @import("srk/types.zig");
pub const opcode = @import("srk/opcode.zig");
pub const safepoint = @import("srk/safepoint.zig");
pub const srk_func = @import("srk/func.zig");
pub const srk_verify = @import("srk/verify.zig");
pub const ssa_builder = @import("srk/ssa_builder.zig");

pub const linear_slab = @import("mem/linear_slab.zig");
pub const soft_tlb = @import("mem/soft_tlb.zig");
pub const sv48_mmu = @import("mem/sv48_mmu.zig");
pub const gc_heap = @import("mem/gc_heap.zig");
pub const gc_barrier = @import("mem/gc_barrier.zig");
pub const ic = @import("interp/ic.zig");
pub const frame = @import("interp/frame.zig");
pub const despatch = @import("interp/despatch.zig");

pub const codebuf = @import("backend/codebuf.zig");
pub const aarch64 = @import("backend/aarch64.zig");
pub const x86_64 = @import("backend/x86_64.zig");
pub const wasm_emit = @import("backend/wasm_emit.zig");

pub const jit_ssa_promote = @import("jit/ssa_promote.zig");
pub const jit_rewrite = @import("jit/rewrite.zig");
pub const jit_cse = @import("jit/cse.zig");
pub const jit_prove = @import("jit/prove.zig");
pub const jit_liveness = @import("jit/liveness.zig");
pub const jit_regalloc = @import("jit/regalloc.zig");
pub const jit_deopt = @import("jit/deopt_stub.zig");
pub const jit_code_cache = @import("jit/code_cache.zig");
pub const jit_compile = @import("jit/compile.zig");

pub const wasm_decoder = @import("frontend/wasm/decoder.zig");
pub const wasm_translate = @import("frontend/wasm/translate.zig");
pub const arm64_decoder = @import("frontend/arm64/decoder.zig");
pub const arm64_translate = @import("frontend/arm64/translate.zig");
pub const arm64_elf = @import("frontend/arm64/elf_loader.zig");
pub const js_atom = @import("frontend/js/atom.zig");
pub const js_shape = @import("frontend/js/shape.zig");
pub const js_lexer = @import("frontend/js/lexer.zig");
pub const js_parser = @import("frontend/js/parser.zig");
pub const js_runtime = @import("frontend/js/runtime.zig");
pub const linux_abi = @import("host/linux_abi_adapter.zig");
pub const virtual_io = @import("host/virtual_io.zig");
pub const scheduler = @import("host/scheduler.zig");
pub const spawn_despatch = @import("host/spawn_despatch.zig");
pub const mount_user = @import("host/mount_user.zig");
pub const wasm_env_adapter = @import("host/wasm_env_adapter.zig");

test {
    _ = errors;
    _ = relptr;
    _ = value;
    _ = arena;
    _ = context;
    _ = srk_types;
    _ = opcode;
    _ = safepoint;
    _ = srk_func;
    _ = srk_verify;
    _ = ssa_builder;
    _ = linear_slab;
    _ = soft_tlb;
    _ = sv48_mmu;
    _ = gc_heap;
    _ = gc_barrier;
    _ = ic;
    _ = frame;
    _ = despatch;
    _ = codebuf;
    _ = aarch64;
    _ = x86_64;
    _ = wasm_emit;
    _ = jit_ssa_promote;
    _ = jit_rewrite;
    _ = jit_cse;
    _ = jit_prove;
    _ = jit_liveness;
    _ = jit_regalloc;
    _ = jit_deopt;
    _ = jit_code_cache;
    _ = jit_compile;
    _ = wasm_decoder;
    _ = wasm_translate;
    _ = arm64_decoder;
    _ = arm64_translate;
    _ = arm64_elf;
    _ = js_atom;
    _ = js_shape;
    _ = js_lexer;
    _ = js_parser;
    _ = js_runtime;
    _ = linux_abi;
    _ = virtual_io;
    _ = scheduler;
    _ = spawn_despatch;
    _ = mount_user;
    _ = wasm_env_adapter;
}
