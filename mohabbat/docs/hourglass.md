# Five-Layer Hourglass Architecture & Delivery Plan

Mohabbat's unified runtime consolidates WASM execution (`zwasm`), AArch64 Linux process emulation (`kwemu.wasm`), JavaScript/Node execution (`node.wasm`), and native scripting/systems execution (Bash, Python, Go) into a single **relocation-free, freestanding Zig engine** structured as a five-layer hourglass:

- **Frontend Translators:** Six input languages and binary formats (**JavaScript**, **Python**, **Bash**, **Go**, **WASM**, **ARM64**) lower through thin, stateless translators into one shared intermediate representation, the **SSA Runtime Kernel**.
- **SSA Runtime Kernel (the optionally-typed waist):** One compact, flat SSA representation carrying unboxed machine types when statically known or guard-specialized, uniform NaN-boxed dynamic values when unknown, and implicit safepoint metadata for uncolored suspension.
- **Dual Execution Engine:** A **Cold Interpreter** for zero-latency startup, heap-allocated frames, and profiling paired with a **Dynamic Despatch Lowering JIT** (Go-SSA rewrite/CSE/proof/liveness/regalloc pipeline) sharing exact frame handoff through safepoint side-tables.
- **Dual Memory Substrates:** Strictly isolated **Managed Heap Substrate** (precise tri-color GC fed by safepoint pointer bitmaps) and **Linear / Virtual Memory Substrate** (fixed-base slabs, explicit bounds checks, and software TLB completely invisible to GC).
- **Target Backends:** Three execution targets (**ARM64 Native Backend**, **AMD64 Native Backend**, **WASM Target Backend**) sitting directly on Mohabbat's `PalAbiTable` (or embedded no-OS / kernel PAL implementations).

```text
  JavaScript    Python      Bash         Go         WASM       ARM64 ELF
  ──────────   ────────   ────────    ────────    ────────    ───────────
  Dynamic & Managed Translators       Static      Binary & Linear-Memory
  (NaN-boxed + IC hooks)              Managed     Translators (Scalars)
        \          |         /           |            /           /
         v         v        v            v           v           v
      ┌─────────────────────────────────────────────────────────────┐
      │                     SSA Runtime Kernel                      │
      │   Flat SSA  •  Unboxed + NaN-Boxed  •  Implicit Safepoints  │
      └─────────────────────────────────────────────────────────────┘
                         /                       \
                        v                         v
      ┌───────────────────────────┐   ┌───────────────────────────────┐
      │     Cold Interpreter      │◄─►│ Dynamic Despatch Lowering JIT │
      │  Heap Frames • IC Counters│   │  .rules • CSE • Prove • Live  │
      └───────────────────────────┘   └───────────────────────────────┘
      ┌───────────────────────────┐   ┌───────────────────────────────┐
      │  Managed Heap Substrate   │   │   Linear / Virtual Substrate  │
      │  Precise GC • Write Barr. │   │   Fixed Slabs • Soft-TLB/MMU  │
      └───────────────────────────┘   └───────────────────────────────┘
               /                        |                        \
              v                         v                         v
  ┌─────────────────────┐   ┌─────────────────────┐   ┌─────────────────────┐
  │ ARM64 Native Target │   │ AMD64 Native Target │   │ WASM Target Backend │
  │  aarch64 CodeBuf    │   │   x86_64 CodeBuf    │   │ Dynamic Wasm Module │
  └─────────────────────┘   └─────────────────────┘   └─────────────────────┘
      └─────────────────────────────────┴─────────────────────────────────┘
                                        ▼
               Relocation-Free PAL Boundary (OS / Embedded / Kernel)
```

---

## Core Architectural Mandates

### Literal Zero-Relocation & RO/ROM Residency Mandate

Native runtime slices (`runtime-x86_64`, `runtime-aarch64`, and future embedded/kernel slices) must execute with **literal zero load-time relocations**—capable of running directly out of immutable `RX` pages, execute-in-place flash/ROM on no-OS microcontrollers, or pinned kernel text segments in high-throughput router and HFT deployments:

- **Eliminating current `.rwinit` relocations:** As documented in [zwasm.md](./zwasm.md), the legacy `zwasm` runtime required an exemption in `mohabbat/build/elf_inspect.go` (`cfg.IsRuntime`) and a cold-boot `ABS64` patchup pass because Zig `std` emitted `std.mem.Allocator.VTable` / `std.Io.Writer.VTable` pointer structs and LLVM lowered `@errorName` into a `[]const []const u8` slice table in `.data.rel.ro`.
- **Concrete allocators and buffers:** All internal subsystems take concrete `*PalArena` or `*CodeBuf` pointers rather than type-erased `std.mem.Allocator` or `std.Io.Writer` interfaces.
- **Dense integer error codes:** Internal failure paths use explicit `enum(u16)` error codes (`VmError`) formatted via a PC-relative byte table and offset index—never `@errorName(err)`.
- **PC-relative static tables and vtables:** Static dispatch tables, opcode metadata, language type descriptors, and rewrite tables use either dense `switch` statements (compiled to PC-relative jump tables under `-fPIC`) or signed `i32` relative offsets (`entry_addr = table_base + rel_offset`) stored in `.rodata` with zero `R_X86_64_64` / `R_AARCH64_ABS64` entries.
- **Zero mutable static globals:** Mutable state (`VmInstance`, scheduler queues, mount tables, allocator headers, JIT helper pointers) resides exclusively inside the PAL-supplied RW prefix (`[-0x10000 .. 0x00000)`) or PAL-allocated RW slabs (`PalAbiTable.alloc_mem` with `MEM_READWRITE`). The `.payload` section (`[0x00000 .. +N)`) contains only `.text` and `.rodata` and requires zero `.bss` or `.rwinit` sections.
- **Runtime-populated `VmHelpers` table:** At cold boot, `VmInstance` populates a RAM-resident `VmHelpers` struct of native stub addresses computed via PC-relative `lea`/`adr` from `sliceOrigin()`. Emitted **Dynamic Despatch Lowering JIT** code loads helper targets through a pinned `VmCtx` register—never baking absolute host addresses into code templates.

### Strictly Asynchronous Control Inversion

All host interaction preserves the non-blocking contract defined in [abi.md](./abi.md) and [async-pal.md](./async-pal.md):

- **Canonical `PalAbiTable` boundary:** The runtime communicates with the host solely through `PalAbiTable` (`mohabbat/pal/abi/guest.zig`, 53 × 8-byte slots / 424 bytes, using Win64 calling convention on `x86_64` and AAPCS64 on `aarch64`), with zero direct syscalls (`syscall`/`svc` traps are rejected by `validateFlatELF`), zero libc dependencies, and zero WASI imports.
- **Stackless host waiting:** When an I/O operation, timer, process wait, or userland mount request returns without `FLAG_COMPLETED` on its 24-byte `Overlapped` struct, the active fiber captures its execution state at the current safepoint into a heap-allocated `InterpFrame` chain, parks on the `Overlapped` completion slot, and yields to the in-runtime cooperative scheduler.
- **Quiescent unwind:** Once all runnable fibers across the root guest and spawned virtual children park, byte-offset `0` unwinds its native call stack completely and returns to the PAL demultiplexer (IOCP, `io_uring`, `kqueue`, browser/Node event loop, or kernel/embedded poll ring).
- **Zero environment-variable signaling:** Runtime configuration, debugging, mounts, and child dispatch never read or invent environment variables for control flow; flags travel exclusively through `AbiPlatformInfo`, `PalAbiTable` slots, and explicit boot structures.

### Fixed-Base Linear Memory Stability

Because PAL workers, `io_uring` SQEs, IOCP overlapped buffers, and zero-copy kernel/NIC rings retain raw host pointers into guest linear memory across asynchronous waits while sibling fibers or goroutines execute `memory.grow` or `brk`/`mmap`, **`guest_mem_base` never relocates**. Linear memory backing reserves contiguous virtual address ranges upfront via `PalAbiTable.alloc_mem(..., MEM_RESERVE_ONLY)` and commits pages in place via `protect_mem(..., MEM_READWRITE)`.

---

## Proposed Workspace Layout

The hourglass engine lives in `mohabbat/hourglass/`, and the native `runtime-x86_64` and `runtime-aarch64` slices are now built from it. The tree below is the target layout, not an inventory: many listed files do not exist yet, and some existing files (such as `ir/ssa_builder.zig`, `jit/compile.zig`, `jit/code_cache.zig`, and `host/mount_user.zig`) are not listed.

```text
mohabbat/
  hourglass/
    core/
      arena.zig             # Concrete TLSF + PAL slab allocator (zero vtables)
      relptr.zig            # Signed i32 PC-relative tables & ROM-safe slices
      errors.zig            # Dense enum(u16) error codes (zero @errorName)
      value.zig             # NaN-boxed dyn_val, compressed gc_ref, scalar tags
      context.zig           # VmInstance, VmHelpers, pinned VmCtx layout
    ir/
      types.zig             # Optional type lattice & narrowing predicates
      opcode.zig            # Compact 16-byte SSA IrInst & opcode metadata
      func.zig              # Arena-backed IrFunc, basic blocks, block params
      safepoint.zig         # SafepointTable, deopt slot maps, GC bitmaps
      verify.zig            # Dominance, SSA type, and safepoint invariants
      print.zig             # Deterministic text/HTML SSA Runtime Kernel dumper for tests
    interp/
      bytecode.zig          # Register-allocated linear bytecode for Cold Interpreter
      frame.zig             # Heap-allocated InterpFrame, v128 bank, root bitmap
      dispatch.zig          # PC-relative switch loop & profiling counters
      ic.zig                # Monomorphic/polymorphic inline cache records
      suspend.zig           # Safepoint capture, fiber park, & resume logic
    jit/
      pipeline.zig          # Dynamic Despatch Lowering JIT driver & compilation budget
      cse.zig               # Value-numbering common subexpression elimination
      prove.zig             # Dominator-tree range, tag, & bounds elimination
      liveness.zig          # Backward dataflow GC stack maps & deopt snapshots
      regalloc.zig          # Greedy single-pass linear-scan register allocator
      deopt_stub.zig        # Shared architecture-specific deopt/suspend stub
      rules/
        generic.rules       # Target-independent algebraic & guard rewrites
        aarch64.rules       # ARM64 instruction selection & addressing modes
        x86_64.rules        # AMD64 instruction selection & addressing modes
        wasm.rules          # Wasm stackifier & bounds/TLB lowering rules
    mem/
      gc_heap.zig           # Block/ATB allocator & incremental tri-color GC
      gc_barrier.zig        # Hybrid write barrier fast path & gray worklist
      linear_slab.zig       # Fixed-base MEM_RESERVE_ONLY linear memory slabs
      soft_tlb.zig          # 32-byte QEMU-style SoftTlbEntry fast/slow paths
      sv48_mmu.zig          # 4-level Sv48 page tables, VMAs, & COW frames
    backend/
      codebuf.zig           # Concrete W^X machine-code & patch buffer
      aarch64.zig           # Self-hosted packed-u32 AArch64 encoder
      x86_64.zig            # Lean REX/ModRM/SIB/VEX AMD64 encoder
      wasm_emit.zig         # Dynamic Wasm binary module & LEB128 emitter
    frontend/
      wasm/                 # Streaming binary decoder & stack-to-SSA translator
      arm64/                # A64 basic-block decoder & NZCV flag lifter
      js/                   # ECMAScript parser, shapes, CJS/ESM, Node runtime
      bash/                 # POSIX/Bash parser, word expansion, pipeline lowering
      python/               # Python parser, slot/descriptor ICs, builtins
      go/                   # Typed Go AST/SSA translator, itab, goroutines
    host/
      pal_entry.zig         # Freestanding byte-offset 0 entrypoint & scheduler
      wasm_env_adapter.zig  # 46-import Rusticated "env" host binding layer
      linux_abi_adapter.zig # AArch64 Linux syscall/signal-to-PAL adapter
      virtual_io.zig        # HandleTable, virtual pipes, PTYs, child procs
      mounts.zig            # Archive, shallow toolchain, micro-Git, user mounts
  build/
    rulegen/                # Go build-time compiler: .rules -> relocation-free Zig
```

---

## SSA Runtime Kernel Specification

### Value Representation & Type Lattice

Every SSA value carries an explicit `IrType` drawn from a small, closed lattice separating GC-traced references from raw machine values:

| `IrType` | Width | GC Traced | Primary Producers | Representation |
| --- | ---: | :---: | --- | --- |
| `i32`, `i64` | 32 / 64 b | No | WASM, ARM64, Go, specialized JS/Py | Unboxed two's-complement integer |
| `f32`, `f64` | 32 / 64 b | No | WASM, ARM64, Go, specialized JS/Py | Unboxed IEEE-754 floating point |
| `v128` | 128 b | No | WASM SIMD, ARM64 NEON | Unboxed 128-bit vector register / spill slot |
| `raw_ptr` | 64 b | No | Linear memory / soft-TLB address calc | Untyped host/guest linear address (invisible to GC) |
| `gc_ref` | 32 / 64 b | **Yes** | Go pointers, WasmGC refs, unboxed shapes | Non-null/nullable **Managed Heap** compressed offset |
| `dyn_val` | 64 b | **Conditional** | JavaScript, Python, Bash | Quiet-NaN-boxed 64-bit dynamic value |

#### Compressed-Offset `dyn_val` Encoding

Storing raw 48-bit host pointers inside NaN-boxed `f64` values breaks on Linux 5-level paging (`LA57` 57-bit virtual addresses), conflicts with ARM64 TBI/PAC top-byte tags, and diverges between `wasm32` and 64-bit native hosts. Instead, `dyn_val` encodes **40-bit Managed Heap unit offsets** shifted by 8-byte object alignment (addressing up to **8 TiB** of managed heap from `gc_heap_base`):

- **Unboxed IEEE-754 `f64`:** Any `u64` pattern strictly below `0xFFFA_0000_0000_0000`. This preserves all finite positive/negative doubles, `±0.0`, `±Inf`, positive canonical quiet `NaN` (`0x7FF8_0000_0000_0000`), **and** `x86_64` SSE hardware indefinite quiet `NaN` (`0xFFF8_0000_0000_0000`) without extra instructions on FP arithmetic; `box_f64` canonicalizes any exotic payload `NaN` (`>= 0xFFFA_0000_0000_0000`) to `0x7FF8_0000_0000_0000`.
- **Tagged immediates & references (`(val >> 48)` in `0xFFFA .. 0xFFFF`):**
  - `0xFFFA` (`TAG_IMM`): `null`, `undefined`, `false`, `true`, `empty_sentinel`, `stop_iteration`.
  - `0xFFFB` (`TAG_INT32`): 32-bit signed small integer in bits `0..31` (`0` in bits `32..47`).
  - `0xFFFC` (`TAG_SYM`): 32-bit interned atom / `qstr` / property key identifier in bits `0..31`.
  - `0xFFFF` (`TAG_GCREF`): 40-bit 8-byte-aligned unit offset in bits `0..39` plus an 8-bit fast kind/tag hint in bits `40..47` (`host_offset_bytes = (val & 0x0000_00FF_FFFF_FFFF) << 3`). A single unsigned compare `(val >> 48) == 0xFFFF` identifies heap references during GC root scanning and write barriers identically on 64-bit native and `wasm32` hosts.

### Flat SSA Instruction Format

Inspired by LuaJIT's linear `IRIns` array (`external/luajit/src/lj_ir.h`) and Go SSA's compact `AuxInt` split (`external/go/src/cmd/compile/internal/ssa/value.go`), instructions avoid pointer-chasing graphs altogether. Every `IrFunc` owns a contiguous `[]IrInst` slice in a bump arena:

```zig
pub const ValueId = enum(u32) { none = 0, _ };

pub const IrInst = extern struct {
    op: Opcode,          // u16: dense semantic opcode
    ty: IrType,          // u8:  result type in the lattice
    flags: InstFlags,    // u8:  commutative, can_fault, is_safepoint, etc.
    arg0: ValueId,       // u32: first SSA operand (or constant/aux index)
    arg1: ValueId,       // u32: second SSA operand (or block/call arg span index)
    aux: u32,            // u32: immediate i32, IC slot ID, offset, or side-table index
};
comptime {
    if (@sizeOf(IrInst) != 16) @compileError("IrInst must be 16 bytes");
}
```

Basic blocks (`IrBlock`) store `(first_inst: u32, inst_count: u32, param_start: u32, param_count: u16, succ_count: u16, succ0: BlockId, succ1: BlockId)` using block parameters rather than variable-arity `phi` instruction nodes, keeping instruction width fixed at 16 bytes and simplifying critical-edge splitting prior to register allocation.

### Opcode Families

- **Constants & Materialization:** `const_i32`, `const_i64`, `const_f32`, `const_f64`, `const_v128`, `const_dyn`, `const_gc_null`, `func_addr`, `block_param`.
- **Scalar & Vector Compute:** Integer arithmetic/shifts/rotates (`add`, `sub`, `mul`, `sdiv`, `udiv`, `and`, `or`, `xor`, `shl`, `shr_s`, `shr_u`, `clz`, `ctz`, `popcnt`, `bswap`), overflow-checked arithmetic (`add_ovf`, `sub_ovf`, `mul_ovf` for JS/Python small-int fast paths), IEEE-754 floating-point ops (`fadd`, `fsub`, `fmul`, `fdiv`, `fsqrt`, `fmin`, `fmax`, `fceil`, `ffloor`, `fnearest`), comparisons/selects (`icmp_*`, `fcmp_*`, `select`), conversions (`sext`, `zext`, `trunc`, `bitcast`, `fcvt_*`), and `v128` lane/shuffle/SIMD arithmetic.
- **Boxing, Narrowing & Speculative Guards:** `box_i32`, `box_f64`, `box_gcref`, `unbox_i32`, `unbox_f64`, `unbox_gcref`, `guard_tag`, `guard_shape`, `guard_itab`, `guard_nonnull`, `guard_bounds`, `guard_true`. Any failed guard transfers control to the shared deoptimization stub using the attached safepoint snapshot.
- **Managed Heap & Inline-Cache Dispatch:** `gc_alloc`, `gc_alloc_array`, `gc_load_field`, `gc_store_field`, `gc_load_elem`, `gc_store_elem`, `gc_barrier` (write barrier), `ic_get_prop`, `ic_set_prop`, `ic_get_elem`, `ic_call_dyn` (runtime inline-cache hooks for JS/Python/Bash), and `go_chan_send` / `go_chan_recv` / `go_select` / `go_defer_push`.
- **Linear & Virtual Memory:** `lin_load`, `lin_store`, `lin_memory_size`, `lin_memory_grow`, `lin_memory_copy`, `lin_memory_fill`, `lin_atomic_rmw`, `lin_atomic_cmpxchg` (WASM linear memory), and `tlb_load`, `tlb_store`, `tlb_ic_ivau` (ARM64 virtual memory over `SoftTlbEntry`).
- **Control Flow & Implicit Suspension:** `br`, `br_if`, `br_table`, `call`, `call_indirect`, `tail_call`, `ret`, `trap`, `safepoint_poll` (loop back-edges and function prologues), and `call_host` (PAL / `"env"` / syscall / dynamic slow-path invocations).

### Implicitly Suspendable Safepoints

Suspension is never encoded as colored `async`/`await` state machines in the SSA Runtime Kernel. Instead, every point capable of pausing, allocating on the managed heap, faulting a virtual page, or deoptimizing (`safepoint_poll`, `call_host`, slow-path IC calls, `gc_alloc`, `tlb_load`/`tlb_store` misses, and `guard_*` exits) carries a `SafepointEntry` index:

```zig
pub const SafepointEntry = extern struct {
    native_pc_rel: u32,   // Byte offset from compiled function start
    ir_inst_idx: u32,     // Exact IrInst / Cold Interpreter resume PC
    deopt_map_off: u32,   // Offset into compactPhysLoc[] reconstructing InterpFrame slots
    gc_bitmap_off: u32,   // Offset into bit-packed live gc_ref / dyn_val bitmap
    live_slots: u16,      // Number of live abstract frame slots
    flags: u16,           // Call-site vs. guard-exit vs. back-edge poll
};
```

Because JS property getters, Node `fs.readFileSync`, Python async coroutines, Bash command substitutions (`$(...)`), Go channel/network parks, WASM async `"env"` imports, and ARM64 page faults or budget slices all hit the exact same safepoint capture path, **every guest language automatically composes over Mohabbat's async `Overlapped` PAL** without Binaryen Asyncify, host stack switching, or OS threads.

---

## Dual Execution Engine

### Cold Interpreter

The **Cold Interpreter** executes lowered `IrFunc` register bytecode immediately with zero compilation latency:

- **Heap-allocated `InterpFrame` chains:** Activation records live in a bump-chunked fiber stack arena inside PAL RW memory—never on the native C/Zig call stack or WASM execution stack. Suspending a deep cross-language call chain (e.g., Bash → Python → JS → WASM `"env"` read) costs storing one pointer to the top `InterpFrame` on the `SuspendedFiber`.
- **Frame layout:** Each frame holds a header (`prev_frame`, `func_id`, `pc`, `return_reg`, `hotness_ptr`), a contiguous `[]u64` slot file (storing scalars, compressed `gc_ref`s, and `dyn_val`s), an optional side `[]v128` vector bank for SIMD-using functions, and a compact type-tag bitvector so the GC identifies `gc_ref` and `dyn_val` slots precisely without conservative scanning.
- **Dispatch & inline caches:** Opcode dispatch uses a single tight `switch` loop over dense `u8` bytecode ops (lowered by Zig `-fPIC` into a PC-relative jump table with zero relocations). Dynamic ops (`ic_get_prop`, `ic_set_prop`, `ic_call_dyn`) update per-callsite `InlineCacheSlot` records (tracking hidden-class `ShapeId`, slot offset, or monomorphic target `FuncId`) and increment a saturating `u16` hotness counter on function entry and loop back-edges.

### Dynamic Despatch Lowering JIT

When a function's entry or loop back-edge hotness counter crosses threshold (and the PAL supports executable code emission or dynamic Wasm compilation), the **Dynamic Despatch Lowering JIT** compiles the `IrFunc` through a lean, compile-speed-first pipeline modeled on `external/go/src/cmd/compile/internal/ssa`:

- **Inline-Cache Speculation & Inlining:** Reads recorded `InlineCacheSlot` shapes/types from the **Cold Interpreter**, inserts `guard_tag` / `guard_shape` / `guard_itab` checks, unboxes `dyn_val` loops into typed `i32`/`f64`/`gc_ref` SSA values, and inlines tiny monomorphic callees.
- **Generic Algebraic & Guard Rewrite (`generic.rules`):** Runs build-time-generated Zig pattern matchers folding constants, strength-reducing multiplies/divides, simplifying `box(unbox(x))` / `unbox(box(x))` pairs, and canonicalizing comparisons.
- **Common Subexpression Elimination (`cse.zig`):** Partition-refinement value numbering hoisted over the dominator tree to eliminate redundant address calculations, bounds masks, shape loads, and pure arithmetic.
- **Range & Bounds Proof Elimination (`prove.zig`):** Dominator-walk inequality solver (`external/go/src/cmd/compile/internal/ssa/prove.go` subset) proving non-negativity, induction-variable bounds, redundant `guard_tag`/`guard_nonnull` checks, and redundant WASM bounds checks.
- **Target Lowering Rewrite (`aarch64.rules` / `x86_64.rules` / `wasm.rules`):** Lowers generic SSA ops into target-specific addressing modes (`base + index << scale + disp` on AMD64, shifted/extended register + scaled immediate offsets on ARM64, stackified local trees on WASM).
- **Safepoint Liveness & Snapshot Analysis (`liveness.zig`):** Backward bitvector dataflow (`external/go/src/cmd/compile/internal/liveness/plive.go` + LuaJIT `lj_snap.c`) computing exact live `gc_ref`/`dyn_val` bitmaps at every safepoint and compact deopt value maps for every guard exit and host call.
- **Greedy Single-Pass Register Allocation (`regalloc.zig`):** Linear-scan greedy allocator (`external/go/src/cmd/compile/internal/ssa/regalloc.go` design) over split-critical-edge blocks, spilling the value with the farthest next use and emitting edge shuffle moves without iterative graph coloring.
- **Machine / Wasm Code Emission:** Emits directly into `CodeBuf`, appends the packed `SafepointTable` immediately after the function's constant/jump pool, flips pages RX via `PalAbiTable.protect_mem(..., MEM_CODE_EXEC_RX)`, calls `PalAbiTable.flush_icache`, and installs the entry pointer on `IrFunc`.

#### Pinned Register Convention & Shared Deopt / Suspend Stub

To guarantee zero relocations and fast safepoint transitions:

- **Pinned `VmCtx` register:** Compiled native code pins one callee-saved register to `*VmCtx` (`r15` on `x86_64`, `x19` on `aarch64`—preserving `x18` untouched as required by Apple/Windows ARM64 ABI and `mohabbat/build.zig`). `VmCtx` holds `gc_heap_base`, `linear_mem_base`, `linear_mem_len`, `soft_tlb_mask`, `soft_tlb_table`, `safepoint_countdown`, `helpers: *const VmHelpers`, and a fixed `ScratchRegs` spill area.
- **Deopt & suspend handoff:** Failed guards, soft-TLB misses that fault/yield, and pending `call_host` returns branch to `VmCtx.helpers.deopt_or_suspend_stub`. The stub dumps all GPRs and `v128` registers into `VmCtx.scratch_regs`, locates the active `SafepointEntry` via binary search on `native_pc_rel`, reconstructs the exact `InterpFrame` (or chain of inlined `InterpFrame`s), and either continues immediately in the **Cold Interpreter** (on type/shape guard failure) or parks the `SuspendedFiber` and unwinds to the PAL (on async `Overlapped` yield).
- **On-Stack Replacement (OSR):** Hot loops entered in the **Cold Interpreter** transfer directly into compiled loop headers at `safepoint_poll` back-edges by loading `InterpFrame` slots into the entry register map recorded for that loop header.

---

## Dual Memory Substrates

### Managed Heap Substrate

All managed language allocations (**JavaScript**, **Python**, **Bash**, **Go**, and **WasmGC**) share one precise, non-moving (with optional size-class arena sweep) freestanding collector isolated from linear memory:

- **Block & size-class allocator:** Combines segregated 16/32/64/128/256-byte fast bump slabs with a 2-bit-per-block Allocation Table Byte (`ATB`, adapted from `external/micropython/py/gc.c`) for medium spans and dedicated PAL-backed regions for large arrays/strings, all anchored under a reserved `gc_heap_base` range so 40-bit compressed `gc_ref` offsets remain valid.
- **Uniform 8-byte `GcHeader`:** Carries `(type_or_shape_id: u32, gc_color_and_flags: u8, layout_kind: u8, aux_u16: u16)`. `layout_kind` selects fast pointer-field traversal: pointer-free scalar blob (strings, byte buffers), dense `gc_ref`/`dyn_val` array, shape-indexed JS/Python object, or Go/WasmGC pointer-bitmap descriptor (resolved via PC-relative / heap-table descriptor IDs, never raw static function pointers).
- **Incremental tri-color mark-sweep & write barrier:** Borrowed from `external/luajit/src/lj_gc.c`. Heap stores of `gc_ref` or `dyn_val` execute an inline `gc_barrier` check (`if ((obj.flags & BLACK) != 0 and (val_is_white)) call helpers.gc_barrier_slow`), pushing mutated black objects onto the gray worklist (`retraversing` backward barrier for tables/arrays, forward barrier for fixed structs) so incremental GC slices run at `safepoint_poll` in bounded microsecond quanta suitable for HFT and router workloads.
- **Precise root scanning:** Scans only `InterpFrame` slot bitmaps of parked/active fibers, active **Dynamic Despatch Lowering JIT** stack frames via `SafepointEntry.gc_bitmap_off`, and explicit persistent handle tables. Linear memory is **never** scanned.

### Linear / Virtual Memory Substrate

Raw byte memories (**WASM** linear memory and **ARM64** virtual address spaces) live in dedicated PAL-reserved slabs completely invisible to the GC:

- **WASM Linear Memory (`linear_slab.zig`):** Contiguous `MEM_RESERVE_ONLY` reservation up to the module/configured cap with fixed `linear_mem_base`. Baseline sandboxing emits explicit software bounds checks (`prove.zig` hoists and coalesces checks for constant offsets and induction loops) so behavior is deterministic without OS signal handlers.
- **ARM64 Soft-TLB & Sv48 MMU (`soft_tlb.zig`, `sv48_mmu.zig`):** Adapts QEMU's 32-byte `CPUTLBEntry` (`external/qemu/include/exec/tlb-common.h`) and Mohabbat's proven `mohabbat/kwemu/src/mmu.zig`:
  ```zig
  pub const SoftTlbEntry = extern struct {
      addr_read: u64,   // Page-aligned guest VA tag (or ~0 if invalid/unreadable)
      addr_write: u64,  // Page-aligned guest VA tag (or ~0 if invalid/COW/unwritable)
      addr_exec: u64,   // Page-aligned guest VA tag
      addend: u64,      // 64-bit wrapping addend: host_or_linear_addr = guest_va +% addend
  };
  comptime {
      if (@sizeOf(SoftTlbEntry) != 32) @compileError("SoftTlbEntry must be 32 bytes");
  }
  ```
  In **Dynamic Despatch Lowering JIT** code, a virtual load/store executes in 5–6 instructions (`idx = (va >> 12) & tlb_mask`, compare `va & ~0xFFF` against `entry.addr_read`/`addr_write`, load/store `[va + entry.addend]`), branching on miss to `VmCtx.helpers.tlb_fill_stub`. Demand-zero allocation, COW page splits (`PTE_COW`), and file-backed `mmap` page faults (via positional async `PalAbiTable.read` at the current safepoint!) execute transparently on the miss path.
- **Optional PAL Guard-Page Fastmem:** On 64-bit OS PALs that advertise an optional fault-recovery capability flag in `AbiPlatformInfo.flags`, 4 GiB + guard-zone reservations can elide explicit WASM bounds branches while keeping software bounds checks + soft-TLB as the universal zero-signal baseline for freestanding, kernel, embedded, and WASM targets.

---

## Target Backends

| Target | Cold Execution | Hot Execution | Memory Sandboxing | W^X / Deployment Mechanism |
| --- | --- | --- | --- | --- |
| **ARM64** | Freestanding Zig **Cold Interpreter** | Self-hosted `aarch64` `CodeBuf` encoder | Explicit bounds + 32 B Soft-TLB (+ opt-in guard pages) | `PalAbiTable.{alloc_mem, protect_mem, flush_icache}` (`MAP_JIT` inside Darwin PAL) |
| **AMD64** | Freestanding Zig **Cold Interpreter** | Self-hosted `x86_64` `CodeBuf` encoder | Explicit bounds + 32 B Soft-TLB (+ opt-in guard pages) | `PalAbiTable.{alloc_mem, protect_mem}` (`RX` transition) |
| **WASM** | `wasm32` Zig **Cold Interpreter** | **WASM Dynamic Emitter** (or interpreter-only profile) | Explicit bounds checks + 32 B Soft-TLB | Batched dynamic `WebAssembly.Module` compilation into shared `Table` |

### ARM64 Native Backend (`backend/aarch64.zig`)

Adapts `packed struct(u32)` bitfield encodings from `external/zig/src/codegen/aarch64/encoding.zig` directly over `CodeBuf` (zero `std.Io.Writer`, zero lookup tables). Supports GPR arithmetic/shifts/bitfields, scalar FP & 128-bit NEON (`v0`–`v31`), load/store pairs (`ldp`/`stp`), PC-relative literals (`adr`/`ldr`), conditional branches/selects (`cbz`/`tbz`/`csel`), atomics (`ldadd`/`casal`/`dmb`), and AAPCS64 calls into `PalAbiTable` while keeping `x18` strictly reserved and `x19` pinned to `*VmCtx`.

### AMD64 Native Backend (`backend/x86_64.zig`)

Implements a purpose-built ~1,500-LOC REX / ModRM / SIB / VEX encoder over `CodeBuf` rather than importing Zig's table-heavy `encodings.zon`. Covers 32/64-bit GPR ops, BMI1/BMI2 bit ops where available (with baseline fallbacks), SSE2/SSE4.1/AVX 128-bit scalar & vector ops (`xmm0`–`xmm15`), `lock cmpxchg`/`xadd` atomics, RIP-relative constant loads, and Win64 `pal_cc` ABI call framing (32-byte shadow space + 16-byte `rsp` alignment) across Windows, Linux, macOS, and kernel PALs.

### WASM Target Backend (`backend/wasm_emit.zig`)

Compiles the hourglass runtime itself to `wasm32-freestanding` for browser (`mohabbat/js/browser/`) and Node (`mohabbat/js/node/`) hosts. The **Cold Interpreter** runs all six input languages immediately inside a single WASM instance; when hot functions/loops trigger compilation and the host provides JIT table hooks, `wasm_emit.zig` serializes compact Core 2.0 Wasm modules (`std.wasm.Opcode` + LEB128, adapted from `external/zig/src/codegen/wasm/Emit.zig`) importing the shared linear/GC memory and indirect function table:

- **CFG structuring (`backend/wasm_structure.zig`):** Implements Go's dominator-tree Ramsey *"Beyond Relooper"* pass (`external/go/src/cmd/compile/internal/ssacompile/wasmstructure.go`) for reducible graphs, falling back automatically to a `loop { block { br_table $pc } }` dispatch loop for irreducible CFGs.
- **Uniform ABI & host hook:** Emitted functions use `(vm_ctx: i32, args_ptr: i32) -> i64`, write `trap_code` at `[vm_ctx + 104]`, and install into the shared `WebAssembly.Table` via `env.jit_install(wasm_ptr, wasm_len, slot_idx)`. A compile-time option (`enable_wasm_jit = false`) produces an interpreter-only slice for strict-CSP browsers and minimal-footprint deployments.

---

## Frontend Translators

### WASM Frontend (`frontend/wasm/`)

Single-pass streaming binary validator and stack-to-SSA translator (modeled on `external/wasm-tools/crates/wasmparser`) supporting WebAssembly Core 2.0, fixed-width SIMD (`v128`), bulk memory, multi-value, tail calls, reference types, and WasmGC (`struct`/`array`/`i31` lowered onto the **Managed Heap Substrate**). Enforces Mohabbat's strict `"env"`-only import gate (rejecting `wasi_snapshot_preview1` or foreign namespaces), lowering the 46 Rusticated `"env"` imports directly to `call_host` safepoints.

### ARM64 Frontend (`frontend/arm64/`)

Translates AArch64 userland basic blocks (`ET_EXEC` / `ET_DYN` ELF64 binaries loaded via `kwemu`'s ELF/interpreter loader) into typed `i32`/`i64`/`f32`/`f64`/`v128` SSA Runtime Kernel instructions:

- **Lazy / elided `NZCV` flags:** Intra-block dead flag writes are eliminated by `cse.zig` and dead-code passes before emission.
- **Virtual memory & atomics:** Guest loads, stores, and `ldxr`/`stxr`/LSE atomics lower to `tlb_load`/`tlb_store` ops backed by `sv48_mmu.zig`.
- **Syscalls, faults & preemption:** `svc #0` lowers to `call_host` invoking `linux_abi_adapter.zig` (mapping Linux `arm64` syscalls, `clone`/`fork` COW, `execve`, `epoll`/`ppoll`, `futex`, signals, and synthetic `/proc` + `/dev` onto async PAL `Overlapped` and `virtual_io.zig`); loop back-edges emit `safepoint_poll` for cooperative thread rotation.

### JavaScript / TypeScript Frontend (`frontend/js/`)

Replaces the Rust/Boa `node.wasm` slice (`mohabbat/docs/node.md`) with a native, zero-relocation Zig single-pass ECMAScript + erasable TypeScript parser and SSA Runtime Kernel lowering layer (informed by `external/quickjs/quickjs.c` for zero-AST lowering and `JSShape`/`JSAtom` layout, plus Node 22 / esbuild-style TypeScript syntax stripping):

- **Native `.js`/`.mjs`/`.cjs`/`.ts`/`.mts` execution:** Parses erasable TypeScript syntax (type annotations, `interface`, `type`, `as`, `satisfies`, `import type`, generics) directly without bundling `tsc` or `typescript-go`, forwarding annotations (`number`, `boolean`, `string`, class field shapes) as speculative `guard_tag`/`guard_shape` hints into the **SSA Runtime Kernel**.
- **Values & object model:** Lowers to `dyn_val` with hidden-class `Shape` transitions on the **Managed Heap**, lexical closure environments, generators/async functions (implemented directly via SSA Runtime Kernel safepoint frame capture!), and NFA `RegExp` engine.
- **Inline caches & specialization:** Property reads/writes/calls emit `ic_get_prop` / `ic_set_prop` / `ic_call_dyn`; hot loops specialize shapes and unbox numeric `i32`/`f64` arrays and arithmetic in the **Dynamic Despatch Lowering JIT**.
- **Node.js compatibility layer:** Preserves the exact CLI contract (`-e`, `-p`, `-r`, `-c`, `-i`, ESM/CommonJS resolution), deterministic turn ordering (`process.nextTick` → Promise microtasks → `setImmediate` → `Overlapped` I/O & timers → `'beforeExit'`/`'exit'`), and zero-Asyncify synchronous APIs (`fs.*Sync`, `require()`, `child_process.*Sync`) by suspending at the `call_host` safepoint until the underlying `Overlapped` completes.

### Bash Frontend (`frontend/bash/`)

Adapts the grammar, word-expansion semantics, and runner model of `external/sh/syntax` and `external/sh/interp` directly into the SSA Runtime Kernel:

- **Shell semantics in the SSA Runtime Kernel:**  Parameter/tilde/brace/arithmetic/pathname expansions, quoting rules, `IFS` field splitting, arrays/associative maps (on the **Managed Heap**), functions, traps, and subshells compile into the SSA Runtime Kernel.
- **Zero-blocking pipelines & command substitution:** Pipelines (`cmd1 | cmd2`), redirections, and `$(...)` substitutions wire directly into `virtual_io.zig` in-memory async ring buffers and format-driven executable dispatch (invoking in-process WASM, ARM64 ELF, JS, Python, Go, or Bash entrypoints as sibling fibers without host OS shell dependencies).

### Python Frontend (`frontend/python/`)

Combines `external/micropython/py/{lexer,parse,compile}.c`'s compact compiler footprint with `external/cpython/Python/specialize.c`'s adaptive specialization rules:

- **Lowering & object model:** Indentation-aware lexer/Pratt parser lowers Python 3 ASTs to the SSA Runtime Kernel over `dyn_val`. Builtin types (`int` arbitrary-precision promotion on small-int overflow, `float`, `str`, `bytes`, `list`, `tuple`, `dict`, `set`, classes, bound methods, descriptors) allocate on the **Managed Heap**.
- **Adaptive specialization:** Binary operators (`+`, `-`, `*`, `<`, `[]`), attribute loads (`LOAD_ATTR` descriptor/instance-dict split), and method calls record type pairs in `InlineCacheSlot`s so the **Dynamic Despatch Lowering JIT** guards and unboxes `int`/`float` compute loops and direct slot reads.
- **Uncolored generators & `asyncio`:** `yield`, `await`, and synchronous file/socket reads share the runtime's `InterpFrame` safepoint pause/resume mechanism over PAL `Overlapped` I/O.

### Go Frontend (`frontend/go/`)

Combines `external/go/src/cmd/compile/internal/{types2,ssagen}` lowering principles with `external/yaegi/interp`'s direct source/package execution capability so Go packages and scripts run without an external `go` toolchain step when desired (while precompiled Go WASM/ELF binaries continue working via the **WASM** and **ARM64** frontends):

- **Unboxed static lowering:** Statically typed primitives (`int`, `uint64`, `float64`), value structs, slices (`gc_ref` backing + `i64` len/cap), and strings lower directly to unboxed `i32`/`i64`/`f32`/`f64` and `gc_ref` SSA Runtime Kernel ops—skipping `dyn_val` boxing completely on the fast path.
- **Interfaces, `defer` & goroutines:** Interface calls emit `guard_itab` + direct call or compact `itab` slot load; `defer`/`panic`/`recover` use frame-linked defer records visible to safepoint unwinding; `go f()` spawns lightweight `SuspendedFiber`s scheduled cooperatively at `safepoint_poll`, channel ops (`go_chan_send`/`go_chan_recv`/`go_select`), and async PAL calls.

---

## Delivery Workstreams & Dependency Structure

Every delivery unit is defined and tracked strictly by its semantic workstream name. No code modifications outside documentation occur until a workstream begins, and each workstream must leave all existing build and test suites green.

```text
           ┌────────────────────────────────────────────────────┐
           │ Relocation-Free Core & SSA Runtime Kernel Contract │
           └────────────────────────────────────────────────────┘
                                     │
                                     ▼
            ┌──────────────────────────────────────────────────┐
            │ Cold Interpreter & Linear-Memory Substrate       │
            └──────────────────────────────────────────────────┘
               /                     │                       \
              ▼                      ▼                        ▼
┌───────────────────────────┐ ┌───────────────────────────┐ ┌───────────────────────────┐
│ WASM Frontend &           │ │ Dynamic Despatch Lowering │ │ Managed Heap GC           │
│ zwasm Cutover             │ │ JIT & Native Encoders     │ │ Substrate                 │
└───────────────────────────┘ └───────────────────────────┘ └───────────────────────────┘
              │                 /            \                     │
              │                ▼              ▼                    ├───────────────────┬───────────────┬────────────┐
              │   ┌────────────────────┐ ┌──────────────────────┐  ▼                   ▼               ▼            ▼
              │   │ WASM Dynamic       │ │ Soft-TLB, Sv48 MMU   │ ┌─────────────────┐ ┌─────────────┐ ┌──────────┐ ┌───────────┐
              │   │ Emitter            │ │ & ARM64 Frontend     │ │ JavaScript      │ │ Bash        │ │ Python   │ │ Go        │
              │   └────────────────────┘ │ (kwemu Retirement)   │ │ Frontend        │ │ Frontend    │ │ Frontend │ │ Frontend  │
              │              │           └──────────────────────┘ │ (node Retire.)  │ └─────────────┘ └──────────┘ └───────────┘
              └──────────────┴──────────────────────┴─────────────┴─────────┬─────────┴───────────────┴────────────┘
                                                                            ▼
                                                ┌──────────────────────────────────────────────────┐
                                                │ Unified Pool Consolidation & Legacy Retirement   │
                                                └──────────────────────────────────────────────────┘
```

### Relocation-Free Core & SSA Runtime Kernel Contract

- **Scope:**
  - Implement `hourglass/core/` (`PalArena`, `CodeBuf`, PC-relative `relptr.zig` tables, `VmError` integer codes, NaN-boxed `dyn_val` + 40-bit compressed `gc_ref` `value.zig`, and `VmInstance`/`VmHelpers`/`VmCtx` layout).
  - Implement `hourglass/ir/` (`IrType` lattice, 16-byte `IrInst`, `IrFunc` basic blocks with block parameters, `SafepointTable` binary format, SSA dominance/type verifier, and deterministic text printer).
  - Wire a standalone freestanding Zig build target in `mohabbat/build.zig` compiled for `x86_64-freestanding`, `aarch64-freestanding` (`reserve_x18`), and `wasm32-freestanding`.
- **Verification Gates:**
  - `zig test` unit suite covering `PalArena`, `dyn_val` edge cases (`-0.0`, signaling/quiet NaNs, 32-bit int extremes, 40-bit heap offsets), SSA Runtime Kernel builder/verifier, and `SafepointTable` round-trips.
  - Strict ELF inspection gate via `validateFlatELF` (`mohabbat/build/elf_inspect.go`) with **zero exemptions**: 0 `.rela.*`/`.rel.*` sections, 0 `.got`/`.plt`/`.data`/`.bss`/`.rwinit`, 0 undefined symbols, and 0 direct `syscall`/`svc` instructions across both `x86_64` and `aarch64`.

### Cold Interpreter & Linear-Memory Substrate

- **Scope:**
  - Implement `hourglass/interp/` (`InterpFrame` chunked heap arena, scalar + `v128` register banks, precise frame GC-root bitmaps, PC-relative `switch` dispatch loop, `InlineCacheSlot` array, and `SuspendedFiber` safepoint capture/resume).
  - Implement `hourglass/mem/linear_slab.zig` (`MEM_RESERVE_ONLY` fixed-base reservation, in-place `memory.grow` commit via `protect_mem`, checked software bounds helpers) and port `host/{pal_entry,virtual_io,mounts}.zig` onto concrete `PalArena` (zero `std` vtables).
- **Verification Gates:**
  - Deterministic unit and fuzz tests executing synthetic SSA Runtime Kernel programs exercising arithmetic, `v128` ops, deep recursive heap-frame calls, loop back-edge `safepoint_poll` yields, and concurrent simulated `Overlapped` completions while growing linear memory.
  - Continued literal zero-relocation ELF verification on native slices.

### WASM Frontend & `zwasm` Cutover

- **Scope:**
  - Implement `hourglass/frontend/wasm/` (streaming binary validator, type/import/table/memory/global/elem/data sections, single-pass structured control-flow + stack-to-SSA translator covering Core 2.0 + `v128` SIMD + bulk memory + tail calls).
  - Bind `hourglass/host/wasm_env_adapter.zig` (all 46 `"env"` imports, userland mounts, and `\x00asm` child process spawn).
  - Cut `mohabbat/build.zig` `runtime-x86_64` and `runtime-aarch64` over from `zwasm` to `hourglass/host/pal_entry.zig` and remove the `cfg.IsRuntime` `.rwinit` relocation allowance from `mohabbat/build/elf_inspect.go`.
- **Verification Gates:**
  - Full green pass of `mohabbat/wasm-abi-test/` on `wasm-mohabbat` and `wasm-node`.
  - Full green pass of Rust (`rusticated-test`), Go (`demo-go`, `kabibi`), and Rust (`demo`, `kabibi-rust`) targets under `go run . -t`.
  - `build_test.go` artifact gate enforcing **literal zero relocations** on `runtime-x86_64.elf` and `runtime-aarch64.elf` with `.rwinit` completely gone.

### Dynamic Despatch Lowering JIT & Native Encoders

- **Scope:**
  - Build `mohabbat/build/rulegen/` to compile `generic.rules`, `aarch64.rules`, and `x86_64.rules` into relocation-free Zig `switch` functions.
  - Implement `hourglass/jit/` (`cse.zig`, `prove.zig`, `liveness.zig`, single-pass `regalloc.zig`, OSR loop entry, and `deopt_stub.zig`).
  - Implement `hourglass/backend/{codebuf,aarch64,x86_64}.zig` emitting W^X native code through `PalAbiTable.{alloc_mem, protect_mem, flush_icache}` using pinned `*VmCtx` (`r15` / `x19`) and `VmHelpers`.
- **Verification Gates:**
  - Differential equivalence fuzzing: every SSA Runtime Kernel test case and WASM benchmark runs under both forced **Cold Interpreter** mode and forced threshold-zero **Dynamic Despatch Lowering JIT** mode with bit-identical outputs.
  - Forced deopt stress tests: trigger guard failures, simulated OOM, and async `Overlapped` suspensions on every safepoint inside JIT-compiled frames, verifying exact `InterpFrame` reconstruction and zero memory leaks.
  - Throughput and compile-time benchmarks against the prior `zwasm` JIT baseline on `x86_64` and `aarch64`.

### WASM Dynamic Emitter

- **Scope:**
  - Implement `wasm.rules` stackification and `hourglass/backend/wasm_emit.zig` emitting batched dynamic Wasm modules wired into browser (`mohabbat/js/browser/`) and Node (`mohabbat/js/node/`) hosts, alongside the `enable_wasm_jit = false` interpreter-only build flag.
- **Verification Gates:**
  - Browser and Node host parity across `wasm-abi-test` and compute benchmarks in both dynamic-emitter mode and strict-CSP interpreter-only mode.

### Soft-TLB, Sv48 MMU & ARM64 Frontend (`kwemu` Retirement)

- **Scope:**
  - Port and integrate `hourglass/mem/{soft_tlb,sv48_mmu}.zig` (32-byte `SoftTlbEntry`, 4-level Sv48 page tables, VMAs, COW `fork`, demand-zero and async positional-read file `mmap` faults).
  - Implement `hourglass/frontend/arm64/` (A64 basic-block lifter + `NZCV` dead-flag elimination + NEON `v128` + exclusives/atomics) and `hourglass/host/linux_abi_adapter.zig` (ELF64/`PT_INTERP` loader, Linux `arm64` syscalls, signals, `/proc` + `/dev`, virtual pipes/PTYs).
  - Lower `tlb_load`/`tlb_store` inline fast paths in `aarch64.rules`, `x86_64.rules`, and `wasm.rules`.
  - Route `\x7fELF` (`e_machine == EM_AARCH64`) spawns directly into an isolated in-engine `GuestContext` instead of instantiating `kwemu.wasm`.
- **Verification Gates:**
  - Execute unmodified AArch64 musl/glibc Linux toolchains (`sh`, `go`, `cargo`, `rustc`, `zig`, `gcc`, `python3`) mounted via `--mount` and `?mount` across Windows, Linux, macOS, Node, and browser hosts, matching or exceeding `kwemu` test coverage (`mohabbat/kwemu/test/`).

### Managed Heap GC Substrate

- **Scope:**
  - Implement `hourglass/mem/{gc_heap,gc_barrier}.zig` (reserved 40-bit compressed-offset heap arena, segregated small-object slabs + `ATB` medium-block allocator, incremental tri-color mark-sweep, hybrid write barrier stub in `VmHelpers`, and precise safepoint bitmap root scanner).
  - Extend `frontend/wasm/` with WasmGC (`struct.*`, `array.*`, `ref.test`, `ref.cast`, `br_on_cast`, `i31ref`) backed by `gc_heap.zig`.
- **Verification Gates:**
  - GC torture mode (triggering incremental and full collection at every `safepoint_poll` and `gc_alloc`) across deep **Cold Interpreter** + **Dynamic Despatch Lowering JIT** mixed stacks, verifying zero dangling pointers, zero missed roots across deopts, and zero linear-memory scanning overhead.

### JavaScript Frontend (`node.wasm` Retirement)

- **Scope:**
  - Implement `hourglass/frontend/js/` (ECMAScript lexer/parser, scope resolver, SSA Runtime Kernel emitter, hidden-class `Shape` transitions, prototype/accessor inline caches, Promises/microtasks, generators/async-await over safepoints, and UTF-8/UTF-16 string + `RegExp` engine).
  - Port the Node.js runtime surface (`process`, `Buffer`, `fs` + `fs/promises`, `path`, `url`, `events`, `stream`, `util`, `net`, `tls`, `http`/`https`, `dns`, `child_process`, `crypto`, `zlib`, `module` CommonJS/ESM, `npm`/`npx` CLI entrypoints) onto async PAL `Overlapped` safepoints.
  - Route `/.mohabbat/bin/{node,npm,npx}` and `#!/usr/bin/env node` directly into the hourglass **JavaScript Frontend**.
- **Verification Gates:**
  - Pass `mohabbat/node_compat_test.go`, Test262 core language conformance suites, and pure-JS `npm` package execution across native, Node, and browser hosts with identical sync/async event-loop ordering.

### Bash Frontend

- **Scope:**
  - Implement `hourglass/frontend/bash/` (POSIX/Bash parser, word/parameter/arithmetic/glob expansion, builtins, functions, traps, redirections, async virtual-pipe pipelines, and `$(...)` command substitutions) lowering to the SSA Runtime Kernel over the **Managed Heap** and `virtual_io.zig`.
  - Wire `/bin/sh`, `/bin/bash`, and `#!/bin/sh` / `#!/usr/bin/env bash` shebang dispatch directly to the **Bash Frontend** when no external guest binary override is mounted.
- **Verification Gates:**
  - Conformance suite adapted from `external/sh/interp` test vectors plus multi-stage pipeline backpressure, signal cancellation (`SIGINT`/`SIGTERM`), and cross-language process spawning (`bash` piping `node`, `python`, WASM, and ARM64 ELF tools).

### Python Frontend

- **Scope:**
  - Implement `hourglass/frontend/python/` (Python 3 lexer/parser, SSA Runtime Kernel lowering, `int`/`float`/`str`/`bytes`/`list`/`tuple`/`dict`/`set`/class/descriptor object model on the **Managed Heap**, adaptive `InlineCacheSlot` type/attribute specialization, core freestanding stdlib modules `sys`, `os`, `io`, `json`, `re`, `math`, `collections`, `asyncio`, `pathlib`, `subprocess`, and safepoint-backed sync/async I/O).
- **Verification Gates:**
  - MicroPython / CPython core grammar, descriptor, generator, exception-unwinding, and numeric specialization test suites running identically under both **Cold Interpreter** and **Dynamic Despatch Lowering JIT** with GC torture enabled.

### Go Frontend

- **Scope:**
  - Implement `hourglass/frontend/go/` (Go parser, static type checker, direct unboxed lowering to the SSA Runtime Kernel, slice/map/string/interface `itab` runtime descriptors on the **Managed Heap**, frame-linked `defer`/`panic`/`recover`, M:1 cooperative safepoint goroutines/channels/`select`, and core stdlib bindings bridged to async PAL `Overlapped` operations).
- **Verification Gates:**
  - Direct execution of Go single-file scripts and multi-package modules (including `demo-go` equivalents, concurrent channel/goroutine workloads, and async network/filesystem tests) with zero `dyn_val` boxing on typed paths.

### Unified Pool Consolidation & Legacy Retirement

- **Scope:**
  - Remove `zwasm` overlay (`mohabbat/build/zwasm_overlay.go`), `kwemu.wasm` (`mohabbat/kwemu/`, `mohabbat/patch_kwemu.go`), and `node.wasm` (`mohabbat/node/`, `mohabbat/patch_boa.go`) from `MHBTPOOL` assembly.
  - Reclaim `PalAbiTable` legacy `kwemu_bytes`/`kwemu_len` and `node_bytes`/`node_len` payload overhead (preserving ABI struct layout compatibility or cleanly versioning `PalAbiTable` + `ReloadRequest` in lockstep across all PALs and Brot launchers).
  - Update [README.md](../README.md), [abi.md](./abi.md), [build.md](./build.md), [kwemu.md](./kwemu.md), [node.md](./node.md), [tests.md](./tests.md), and [zwasm.md](./zwasm.md) to reflect the single unified hourglass engine.
- **Verification Gates:**
  - Full `go run ./release --test-all` green across every `Runner × Target` cell, verified reduction in compressed `MHBTPOOL` vegetable size, verified cold-start latency improvement, and literal zero-relocation enforcement across every native slice.

---

## Adversarial Risk Register & Mitigations

- **Hidden compiler-emitted relocations in Zig upgrades:**
  - *Risk:* Subtle Zig patterns (slice literals of slices, `anyerror` formatting, `@typeName` arrays, or trait structs) silently emit `.data.rel.ro` `ABS64` entries.
  - *Mitigation:* Enforce the zero-relocation `validateFlatELF` check on every `zig build` in CI from the very first commit of **Relocation-Free Core & SSA Runtime Kernel Contract**, disassembling and failing immediately with section + symbol names if any relocation entry appears.
- **Dangling host pointers across `Overlapped` suspension:**
  - *Risk:* Passing a pointer into a movable **Managed Heap** `Uint8Array`/`bytes`/`[]byte` directly to an async `PalAbiTable.read`/`write` could corrupt memory if a moving GC ever relocated objects or swept an unrooted buffer while I/O was in flight.
  - *Mitigation:* **Managed Heap** objects are non-moving in place, and every pending `Overlapped` wrapper explicitly roots its guest I/O buffer (or uses pinned `linear_slab.zig` / `PalArena` bounce slabs for small dynamic-language I/O) until `FLAG_COMPLETED` is harvested—including across `cancel(ov)`.
- **Host ABI register clobbering across Win64 vs. System V / AAPCS64:**
  - *Risk:* `PalAbiTable` uses Win64 calling convention on `x86_64` across all OSes (`rcx`, `rdx`, `r8`, `r9` volatile; `rsi`, `rdi`, `rbx`, `rbp`, `r12`–`r15`, `xmm6`–`xmm15` non-volatile). Mismatched clobber masks in `regalloc.zig` will corrupt live JIT registers on PAL calls.
  - *Mitigation:* Encode `pal_cc` volatile/callee-saved register masks in one shared architecture descriptor used by both `regalloc.zig` and `deopt_stub.zig`, verified by register-clobbering canary wrappers in debug/test PAL builds.
- **ARM64 `x18` platform register & W^X `MAP_JIT` hazards:**
  - *Risk:* Touching `x18` crashes Windows/macOS ARM64 processes; writing JIT code without W^X toggling or `flush_icache` causes `SIGBUS` or stale instruction execution on Apple Silicon and weak-memory ARM64 cores.
  - *Mitigation:* Keep `x18` permanently excluded from `regalloc.zig`'s allocatable mask on all ARM64 targets, batch JIT emissions per compile unit so `protect_mem(MEM_CODE_JIT_RW)` → write → `protect_mem(MEM_CODE_EXEC_RX)` → `flush_icache` executes once per compiled function/trace, and support seamless **Cold Interpreter** fallback when `alloc_mem(MEM_CODE_JIT_RW)` returns `null`.
- **Unbounded JIT compile pauses in latency-sensitive / HFT workloads:**
  - *Risk:* Large auto-generated WASM or JS functions can cause quadratic blowup in naive SSA passes.
  - *Mitigation:* Enforce hard instruction/block caps in `pipeline.zig` (falling back to **Cold Interpreter** or per-loop region compilation for pathological mega-functions) and maintain strictly $O(N)$ / $O(N \log N)$ bounds in `cse.zig`, `prove.zig`, `liveness.zig`, and single-pass `regalloc.zig`.

---

## Implemented Status & Verified Checkpoints

### Known Defects

- **No preemption in compiled code:** the JIT emits nothing for `safepoint_poll`.

*(Previously reported AMD64 OOB trap `r15` corruption, `i32` upper-32-bit zero-extension on AMD64 ALU/addressing, duplicate side effects on JIT trap fallback, unguarded >4 KiB JIT stack frames / ARM64 `u12` slot bounds, and missing AMD64 `global_get`/`global_set`/`lin_memory_size` have been fixed and covered by `zig build test-hourglass` plus `GOARCH=amd64` `TestNodeUpstreamCompatSuite` execution.)*

### SSA Runtime Kernel (Partial)

- **Not yet SSA end to end:** `frontend/wasm/translate.zig` still emits mutable `local_get`/`local_set`.
- **Block-argument edges:** `InstFlags.has_edge_args`, `EdgeArgsSpan`, `emitBrWithArgs`, and `emitBrIfWithArgs` exist, and the **Cold Interpreter** performs parallel copies on `br`/`br_if`.
- **`ir/ssa_builder.zig` is an unwired prototype:** it records phi operands in a side list but never attaches them to branch edges, so block parameters would receive no values at run time. Adding a parameter to a block other than the one being built also breaks its contiguous instruction range. Its unit test checks IR shape only.

### Dynamic Despatch Lowering JIT (Partial)

- **Entry ABI:** `fn(*VmCtx, [*]const u64) callconv(pal_cc) u64`, with `x19` (ARM64) or `r15` (AMD64) pinned to `*VmCtx`.
- **Compiles (both ARM64 and AMD64):** functions of up to 65,536 instructions using integer arithmetic, comparisons, `select`, shifts, `extend8_s`/`extend16_s`/`extend32_s`, `br`/`br_if`/`br_table` ($O(1)$ PC-relative jump tables on ARM64 for `count >= 4`), `.trap`, locals, globals (`global_get`/`global_set`), `lin_memory_size`, `lin_memory_grow`, `lin_memory_copy`, `lin_memory_fill`, 8/16/32/64-bit linear loads and stores, and `.call`/`.call_indirect`/`.call_host` with direct JIT→JIT fast paths via `VmCtx.jit_entries_ptr` and callee-saved register allocation (`x20..x22` + `x23..x26` hot-local pinning + `x27`/`x28` pinned linear memory base/len on ARM64; `rbx, rsi, rdi, r12..r14` on AMD64). ARM64 additionally compiles `clz`, `ctz`, NEON `popcnt`, `rotl`, `rotr`, `sdiv`, `udiv`, `srem`, `urem`, immediate `add`/`sub`/`cmp`/shift fusion, single-use folded-constant elision, and indexed `[x27, x16]` loads/stores.
- **Optimization pipeline (`compileFuncInner`):** $O(N)$ `ssa_promote.promoteLocals` → `rewrite.applyGenericRules` (32-bit & 64-bit) → `cse.runCse` → `prove.runProve` → `ssa_promote.eliminateDeadCode` → `liveness` → `regalloc` → native emit.
- **Static JIT-eligible coverage (ARM64):** `kabibi.wasm` **28,481 / 28,947 (98.39%)**; `mohabbat_mohabbat_build.wasm` **12,231 / 12,394 (98.68%)**.
- **Falls back to the Cold Interpreter:** floating point (`f32`/`f64`, ~1.3%–1.6%) and saturating float-to-int truncations (`0xfc 0..7`, ~0.3%), SIMD, functions >65,536 instructions (2 in `kabibi.wasm`), and branches carrying edge arguments.
- **Verified JIT speedups (`go/wasm-mohabbat` on ARM64 & `GOARCH=amd64`):**
  - `kabibi.wasm --version`: `~5.5s` → **`0.617s`** (**8.9×**); standalone `kabibi-hourglass.exe -c "echo hello-hourglass | tr a-z A-Z"`: **`0.795s`**.
  - `TestPolyglotHtmlTokenizer`: `0.48s` → **`0.06s`** (**8.0×**); `TestAssembleRunnerInputDigestStamp`: `0.81s` → **`0.12s`** (**6.8×**); `TestZstandardRoundTrip`: `0.31s` → **`0.07s`** (**4.4×**).
  - `TestZstdWasmMemoryFootprint` (20.12 MiB pure-Go `zstd`): timed out (>3m) → **`25.10s`** (native Go: `10.84s`).
  - `GOARCH=amd64` `TestNodeUpstreamCompatSuite/parallel/test-event-emitter-once.js`: `8.71s` → **`3.20s`** (**2.7×**).
- **Warmup & code cache:** `jit_threshold = 64` with loop back-edge hotness increments; `jit/code_cache.zig` no longer permanently latches `failed_alloc` on a single failure; `rewrite.zig`, `cse.zig`, and `liveness.zig` run in $O(N)$ time on WASM functions.
- **Code cache and registers:** `jit/code_cache.zig` switches pages from `MEM_CODE_JIT_RW` to `MEM_CODE_EXEC_RX` and flushes the instruction cache (no RWX mappings). `jit/regalloc.zig` uses caller-saved registers only and never touches `x18`.
- **Rewrite rules:** `build/rulegen/` generates `jit/rewrite.zig` from `jit/rules/generic.rules`.

### Runtime Cutover

- `runtime-x86_64` and `runtime-aarch64` are built from `hourglass/host/pal_entry.zig` with `IsRuntime: false`, and `TestHourglassZeroRelocationGate` passes with zero relocations.
- Pooling interpreter frames in `interp/frame.zig` cut `kabibi` ConPTY `page_faults` from `581,514` to `3,930` and `kernel_cpu_ms` from `703.1` to `15.6`.
- `host/mount_user.zig` serves userland mounts (`mount_open`/`mount_read`/`mount_reply`).
- `demo-go`, `demo-go/trivial`, and `kabibi` (including zip `--mount`) ran successfully **before** the `VmCtx` ABI change. After it, only the Zig tests, the relocation gate, and `demo-go/trivial` were re-run, so the figures and checks above need repeating.

### Remaining Work

- Finish `node` parity in `frontend/js/`: add strings, arrays, closures, multi-function modules, Promises/async-await over safepoints, `RegExp`, and async-PAL Node.js runtime modules (`process`, `fs`, `path`, `http`, `child_process`, CommonJS/ESM) before retiring `node.wasm`. (`kwemu.wasm` is now replaced across **both** native and WASM targets: native hosts run Hourglass's in-process ARM64 frontend + `LinuxGuest` + **Dynamic Despatch Lowering JIT** with self-loop fusion, lazily-grown multi-slab `Sv48Mmu` up to 512 MiB, 1024-entry `SoftTlb`, and O(1) 4096-entry L1 block cache; browser/Node vegetables bundle `hourglass-wasm32.wasm`—`154,939` B, ~50 KiB zstd, exporting stackless async `run() i32`—as `"kwemu.wasm"`.)
- ARM64 emulation next steps for full CPython/toolchain parity: file-backed `SYS_mmap`, `dirfd`-relative paths (non-`AT_FDCWD`), `SYS_eventfd2`/`SYS_memfd_create`/`SYS_pread64`/`SYS_pwrite64`, broader NEON (`ld1`/`st1`/`tbl`/`zip`/`uzp`/`ext`/FP NEON), and AArch64 → WASM block JIT inside `hourglass-wasm32.wasm`.
- Wire `ir/ssa_builder.zig` into `frontend/wasm/translate.zig` and lower parallel edge copies + floating-point ops in `jit/compile.zig` and `backend/wasm_emit.zig`.
- Wire `backend/wasm_emit.zig` `env.jit_install` hook into `mohabbat/js/browser/` and `mohabbat/js/node/`.
- Add cooperative `safepoint_poll` preemption emission inside JIT-compiled loops.
- Implement **Bash**, **Python**, and **Go** frontends.

