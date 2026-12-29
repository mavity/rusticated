# `rustc_codegen_srk`: Mandate and Technical Specification

> Direct Rust MIR-to-SRK codegen backend for the Hourglass / DDLJ execution and AOT pipeline.
> Companion to [hourglass.md](./hourglass.md), [abi.md](./abi.md), and [async-pal.md](./async-pal.md).

---

## Mandate

### Mission
Provide a custom `rustc` codegen backend (`rustc_codegen_srk`) that lowers monomorphized Rust MIR directly into Mohabbat's SSA Resume Kernel (SRK) and compiles linked SRK modules ahead-of-time through DDLJ into:

- **Relocation-free native flat payloads (`SRKA`)** for AArch64 and x86_64, hosted by the Hourglass runtime.
- **Resumable multi-function WebAssembly modules (`.wasm`)** targeting the same Hourglass `"env"` ABI.

This removes LLVM from the Rust guest compilation path, eliminates load-time relocations by construction, feeds Rust's type-level facts directly into DDLJ's optimizer, and establishes a clean path to writing Mohabbat userland and runtime components in Rust.

### Locked Scope
- **Seam inside `rustc`:** Implement `rustc_codegen_ssa::traits::CodegenBackend` directly over monomorphized `MonoItem`s (`rustc_middle::mir`), following the `rustc_codegen_cranelift` architecture. Do **not** implement `rustc_codegen_ssa::traits::BuilderMethods` (which assumes LLVM-shaped `alloca`/GEP/C-ABI/relocated-static semantics).
- **AOT execution model:** **Hourglass-hosted SRK AOT.** Native `SRKA` binaries execute inside Hourglass against a pinned `VmCtx` register (`x19` on AArch64, `r15` on x86_64), using Hourglass for linear memory, fiber scheduling, and async PAL I/O through the canonical `"env"` host import table.
- **Panic model:** `-C panic=abort` is mandatory. Unwinding tables (`.eh_frame`, SEH, landing pads) are out of scope.
- **I/O model:** All guest/host I/O is asynchronous through Hourglass's `"env"` ABI. Blocking I/O is forbidden.
- **Fail-loud soundness:** Any unsupported MIR construct, constant, intrinsic, or type must abort compilation via `tcx.dcx().fatal(...)`. Silent zero/placeholder emission is forbidden.
- **Configuration discipline:** Compiler and runtime behavior is passed through explicit CLI flags, crate attributes, and wire headers—never invented environment variables.

### Explicit Non-Goals
- **Standalone Hourglass-less OS/bare-metal ELF binaries:** `rustc_codegen_srk` does not replace `ld`/`lld` to emit self-bootstrapping ELF images independent of Hourglass. The `validateFlatELF` gate in [elf_inspect.go](../build/elf_inspect.go) continues to govern the Hourglass runtime image itself, not individual `SRKA` guest payloads.
- **Dynamic linking or load-time relocations:** No `.got`, `.plt`, `.rela.*`, or `.data.rel.ro` sections exist in any final artifact.
- **Interpreter fallback in strict AOT mode:** A pure `SRKA` artifact executes natively with zero JIT compilation at startup and zero fallback to the Cold Interpreter; DDLJ must therefore cover every SRK opcode emitted for `core`, `alloc`, and userland.

---

## Locked Cross-Boundary Contracts

### Wire Format & Link-Time Fixups (`SRKW`)
Shared between [wire.rs](../../rustc_codegen_srk/src/wire.rs) and [wire.zig](../hourglass/srk/wire.zig):

- **Encoding:** `SRKW` v3 is little-endian with a 36-byte `WireHeader` and 52-byte `WireFuncHeader`. Rust and Zig read v1 and v2; v1 uses a 32-byte header and v2 uses the 36-byte header with 16-byte legacy fixups.
- **Static data addressing:** `FLAG_DATA_SLAB_IN_LINEAR_MEM` places the module's `data_slab` at a known offset inside linear memory.
- **Link-time-only fixup table:** Intermediate crate objects (`.rlib` payloads) carry link-time metadata that is **applied and stripped by `merge_modules` before final AOT emission**. Each v3 record is 24 bytes: `source_kind:u8`, `width:u8`, `target_kind:u8`, `reserved:u8`, `source_func_id:u32`, `source_idx:u32`, `target_idx:u32`, and signed `addend:i64`. Sources are `data_slab` (byte offset; 4- or 8-byte write) or `function_const_u64` (function ID and constant-pool index; 8-byte write). Targets are `slab_offset`, `data_symbol` (symbol-table index), or `func_table_slot`; target and addend are range-checked before applying.
  - **Legacy fixup conversion:** A v2 16-byte slab record is read and converted to a v3 `data_slab` source, retaining its `slab_offset`/`data_symbol` target and signed 32-bit addend. v1 modules have no fixup records.
  - **Fixup production/application:** Static initializer provenance, recursively discovered allocations, pointer constants in function constant pools, static-string pointer cells, and vtable function slots produce fixups instead of embedding module-local offsets/table indices. `merge_modules` rebases and resolves these, patches data-slab or function-constant sources, and strips all applied records from the linked output.
  - **Cross-crate symbol resolution:** Every `FnImport` and `DataImport` symbol binds to its matching `FnExport` / `DataExport` across merged crates, rewriting call target IDs, `FuncAddr` table bases, function-table entries, and slab offsets deterministically. Function-table entries may refer to declared function imports before merge.
  - **Dead stripping:** Unreachable functions and symbols are removed after resolution, with call IDs, function IDs, symbol indices, and function-constant fixup sources remapped. Function-table slots remain stable for now because legacy data-slab vtables do not identify all slot references; table compaction is deferred until every producer is tracked by fixup metadata.

### Calling Convention & Value Layout (`mir-abi`)
Governed by [despatch.zig](../hourglass/interp/despatch.zig), [frame.zig](../hourglass/interp/frame.zig), and [compile.zig](../hourglass/jit/compile.zig):

- **Scalar arguments and returns:** Scalar values (`bool`, `i8..i64`, `u8..u64`, `f32`, `f64`, thin pointers) pass through SRK's argument span (hard-capped at 32 `u64` slots) and single scalar return slot.
- **Multi-word values (`sret` & frame-slot convention):** Values that do not fit in one scalar register—aggregates larger than 64 bits, fat pointers (`&[T]`, `&dyn Trait` as `(ptr, meta)`), `i128`/`u128`, `(T, bool)` checked-arithmetic results, and call signatures exceeding 32 scalar arguments—use a deterministic linear-memory stack-frame convention managed via `SP_GLOBAL_ID`:
  - Callers allocate aligned space in their linear-memory frame and pass the linear-memory pointer (`sret` / by-pointer argument).
  - Callees write multi-word return values through the `sret` pointer and return void.
- **Indirect calls & function pointers:**
  - Every address-taken function receives an integer index in the module `func_table`.
  - `Opcode::FuncAddr` materializes that function's `func_table` index/handle (must be implemented identically in both [compile.zig](../hourglass/jit/compile.zig) and [despatch.zig](../hourglass/interp/despatch.zig)).
  - `Opcode::CallIndirect` passes the callee `func_table` index in `arg0`, followed by the callee's arguments.
- **`ValueFacts` soundness:**
  - `IS_BOOL` applies only to `bool` (`0` or `1`).
  - `NON_NULL` applies only to references (`&T`, `&mut T`), `NonNull<T>`, and `fn` pointers.
  - `NON_NEGATIVE` applies **only** to values guaranteed `>= 0` as signed `i64` (`bool`, `u8`, `u16`, or proven-bounded ranges)—never unconditionally to `u32`, `u64`, or `usize`, because [prove.zig](../hourglass/srk/prove.zig) interprets `non_negative` as signed `i64 >= 0`.

### Relocation-Free Data & Vtables
- All `MonoItem::Static` allocations and promoted `AllocId`s are packed into a single aligned `data_slab` per crate and merged into one contiguous `data_slab` at link time.
- Any static pointer to data stores its integer offset within `data_slab` (rebased at link time via the link-time fixup table).
- Vtables for `dyn Trait` store `(size, align, drop_fn_table_idx, method_fn_table_idx...)` as integer offsets and `func_table` indices—never raw memory addresses.
- `AllocId` resolution is recursive and uniform across static initializers and function-body constants (`Const::Val` and `Const::Unevaluated` via `tcx.const_eval_resolve`).

### Host `"env"` Boundary
- Rust host declarations (`#[link(wasm_import_module = "env")] unsafe extern "C"`, as defined in [abi.rs](../../rusticated-rust/src/abi.rs)) lower to `Opcode::CallHost`.
- Host import IDs bind to the canonical closed 46-entry `EnvImportId` table in [wasm_env_adapter.zig](../hourglass/host/wasm_env_adapter.zig) (`host_panic = 0` through `mount_reply = 45`).
- Guest dynamic memory allocation uses `RusticatedAllocator` ([lib.rs](../../rusticated-rust/src/lib.rs)) backed by Hourglass linear memory; no libc/`malloc` dependency exists.

### Native AOT Payload (`SRKA`)
Owned by [srk_aot.zig](../hourglass/backend/srk_aot.zig) and loaded by Hourglass ([pal_entry.zig](../hourglass/host/pal_entry.zig), [spawn_despatch.zig](../hourglass/host/spawn_despatch.zig)):

- **W^X-safe segment layout:**
  - Header (`FlatAotHeader`) + `fn_offsets` + `func_table` + `host_imports` metadata.
  - Aligned `data_slab` payload (copied/mapped into RW linear memory at load time).
  - **Page-aligned `code` segment** containing 16-byte-aligned compiled functions (mapped strictly **RX** at load time; never RWX).
- **Header metadata:** Carries `magic = "SRKA"`, `version`, `arch` (`aarch64` | `x86_64`), `host_abi` (`aapcs64` | `win64` | `sysv64`), `entry_func_id`, `func_count`, `func_table_len`, `host_import_count`, `data_slab_offset`, `data_slab_len`, `data_slab_align`, `code_offset` (page-aligned), and `code_len`.
- **Runtime load contract:**
  - Classify `"SRKA"` header in [spawn_despatch.zig](../hourglass/host/spawn_despatch.zig) alongside `\x00asm` and `\x7fELF`.
  - Map `code_offset..code_offset+code_len` as RX via PAL.
  - Initialize linear memory and copy `data_slab` into its slab base offset.
  - Populate `jit_entries[i] = code_base + fn_offsets[i]` and `func_table`.
  - Bind `VmCtx` (`linear_mem_base`, `globals_ptr`, `helpers`, `jit_entries_ptr`, `func_table`, `"env"` adapter) and invoke `entry_func_id`.
- **Direct-call tightening (post-bringup optimization):** Once `jit_entries_ptr` dispatch is verified end-to-end, intra-module `Opcode::Call` sites in `SRKA` may be patched directly to PC-relative `BL` (AArch64) / `CALL rel32` (x86_64) offsets inside the code segment—remaining 100% relocation-free.

### WASM AOT Module
Owned by [wasm_emit.zig](../hourglass/backend/wasm_emit.zig):

- Emits a complete, valid multi-function `.wasm` module from a linked `SrkModule`:
  - `"env"` host function imports matching `host_imports` (preserving import index ordering ahead of defined functions).
  - Full function index space and `call` rewriting across imports and defined functions.
  - Indirect function table (`table` + `elem` segments) populated from `func_table` for `call_indirect`.
  - Linear memory with `data_slab` emitted as an active data segment at the slab base offset.
  - Mutable `SP_GLOBAL_ID` global for linear-memory frame allocation.
  - Exported entry function (`_start` / `run` / `initialize` per Hourglass conventions).

---

## Workstreams

Each workstream is identified by a distinct short reference name. Dependencies are stated explicitly by name rather than by sequential order.

### `srk-wire` — Shared Wire Codec & Link-Time Fixups
- **Goal:** Keep [wire.rs](../../rustc_codegen_srk/src/wire.rs) and [wire.zig](../hourglass/srk/wire.zig) byte-for-byte compatible and encode link-time fixups for local data/function-table references and symbol imports.
- **Current baseline:** Both codecs use the v3 record shape, retain v1/v2 decoding, and encode/decode the shared [wire_v3_fixture.hex](../hourglass/srk/wire_v3_fixture.hex). Rust merging resolves data/function imports, rebases `FuncAddr`, applies data and constant-pool fixups—including for a single input module—and removes applied records. MIR and slab-builder paths produce fixups; dead stripping remaps function/symbol IDs while preserving table slots. The backend integration test in [srkw_static_fixups.rs](../../rustc_codegen_srk/src/srkw_static_fixups.rs) compiles provider/client crates and verifies local and imported static pointers are fixed up through final linking. Malformed or unreadable dependency archives and invalid embedded SRKW modules now fail with diagnostics; valid non-SRK archives without a `module.srkw` member are ignored.

### `backend-dylib` — Pinned Nightly Backend & Cargo Integration
- **Goal:** Maintain a reproducible `rustc_codegen_srk` dylib crate that integrates cleanly with `rustc` and `cargo`.
- **Current baseline:** Dylib builds and runs via `rustc -Z codegen-backend=rustc_codegen_srk.dll`, with [rust-toolchain.toml](../../rustc_codegen_srk/rust-toolchain.toml) selecting `nightly-aarch64-pc-windows-gnullvm` + `rustc-dev`.
- **Remaining work:** Pin an exact nightly date in [rust-toolchain.toml](../../rustc_codegen_srk/rust-toolchain.toml) to eliminate daily `rustc_private` drift; fix [backend.rs](../../rustc_codegen_srk/src/backend.rs) to resolve output paths via `rustc_session::output::out_filename` (fixing `cdylib`/`bin` output naming); embed `.srkw` objects inside `.rlib` archives for multi-crate Cargo builds.

### `mir-abi` — Complete, Sound MIR-to-SRK Lowering
- **Goal:** Lower all Rust MIR constructs needed by `core`, `alloc`, and userland cleanly onto SRK without silent miscompilations.
- **Current baseline:** Scalar ops, sound `SwitchInt` chains, `Assert` traps, `BinOp::Offset`, recursive `resolve_alloc_id`, `ConstantIndex`, float/int casts, `CallIndirect` (`arg0`), and fail-loud guards are in place in [mir_lower.rs](../../rustc_codegen_srk/src/mir_lower.rs).
- **Remaining work:**
  - Implement the `sret` / linear-memory frame convention for aggregates, fat pointers (`&[T]`, `&dyn Trait`), `i128`/`u128`, `(T, bool)` checked arithmetic (`*WithOverflow`), and calls exceeding 32 scalar args.
  - Lower `UnOp::PtrMetadata`, `BinOp::Cmp`, `Rvalue::ShallowInitBox`, `Rvalue::ThreadLocalRef` (rejected or single-fiber slot), `ProjectionElem::Index`, `ProjectionElem::Subslice`, and `ProjectionElem::Downcast` + niche/enum discriminant reads and writes.
  - Lower `core::intrinsics::*` (`copy_nonoverlapping`, `copy`, `write_bytes`, `cttz`, `ctlz`, `ctpop`, `bitreverse`, `bswap`, `transmute`, `volatile_*`, `atomic_*`, `likely`/`unlikely`, `assume`).
  - Wire vtable generation and `&'static str` / slice static emission using the slab fixup records from `srk-wire`.
  - Bind `#[link(wasm_import_module = "env")]` extern calls directly to `Opcode::CallHost` with canonical `EnvImportId` indices.

### `reloc-free-link` — Cross-Crate SRK Linker & DDLJ Driver
- **Goal:** Replace native `ld`/`lld` inside `CodegenBackend::link` with SRK module merging, fixup resolution, dead stripping, and DDLJ AOT invocation.
- **Depends on:** `srk-wire`, `backend-dylib`.
- **Current baseline:** `merge_modules` resolves function/data imports, unifies `host_imports`, rebases function-table references and data fixups; `dead_strip_unreachable` remaps reachable functions and symbols. `CodegenBackend::link` reads embedded `module.srkw` members from dependency archives, merges and dead-strips final inputs, and writes linked SRKW.
- **Remaining work:** Connect `CodegenBackend::link` to DDLJ AOT (via a thin C-ABI library or build-time Hourglass AOT driver) to emit `.srka` (native ARM64/x64) or `.wasm` according to target selection. Function-table compaction remains deferred until every table reference is tracked by fixup metadata.

### `ddlj-rust-parity` — DDLJ Full-Type & Atomic Parity
- **Goal:** Close every opcode and register-allocation gap in DDLJ so strict AOT can compile all functions emitted for `core`, `alloc`, and userland without interpreter fallback.
- **Current baseline:** Integer/pointer GPR register allocation, dominator-tree [prove.zig](../hourglass/srk/prove.zig), binary-search `findFact`, and AArch64/x86_64 integer + bitop emitters work.
- **Remaining work:**
  - Add FP/SIMD register class (`v0..v31` on AArch64, `xmm0..xmm15` on x86_64) and spill slots to [regalloc.zig](../hourglass/jit/regalloc.zig) and [liveness.zig](../hourglass/jit/liveness.zig).
  - Implement `f32`/`f64` (and `v128` where required) instruction encoders in [aarch64.zig](../hourglass/backend/aarch64.zig), [x86_64.zig](../hourglass/backend/x86_64.zig), and lowering in [compile.zig](../hourglass/jit/compile.zig).
  - Implement `lin_atomic_rmw` and `lin_atomic_cmpxchg` in [aarch64.zig](../hourglass/backend/aarch64.zig) (`LDAXR`/`STLXR` or LSE) and lower atomics in [compile.zig](../hourglass/jit/compile.zig) for both AArch64 and x86_64.
  - Add SysV x86_64 (`rdi`/`rsi`/`rdx`/`rcx`) helper-call ABI support alongside the existing Windows x64 (`rcx`/`rdx`/`r8`/`r9` + shadow space) ABI in [compile.zig](../hourglass/jit/compile.zig).
  - Implement `Opcode::FuncAddr` in [despatch.zig](../hourglass/interp/despatch.zig) so Cold Interpreter and DDLJ semantics stay identical for differential testing.

### `srk-aot-native` — W^X `SRKA` Emitter & Hourglass Loader
- **Goal:** Produce W^X-safe, relocation-free `SRKA` native payloads and execute them directly in Hourglass.
- **Depends on:** `srk-wire`, `ddlj-rust-parity` (integer-only bringup can start ahead of FP/SIMD/atomics).
- **Current baseline:** [srk_aot.zig](../hourglass/backend/srk_aot.zig) emits `SRKA` v1 payloads in unit tests for simple scalar functions on AArch64 and x86_64, with no runtime loader yet.
- **Remaining work:**
  - Upgrade `FlatAotHeader` to W^X layout (page-aligned `code_offset`, `host_abi`, `entry_func_id`, `host_imports` table).
  - Add `.srka_module` classification in [spawn_despatch.zig](../hourglass/host/spawn_despatch.zig) and an `SRKA` loader in Hourglass ([pal_entry.zig](../hourglass/host/pal_entry.zig) / runtime module loader) that maps code RX, loads `data_slab` into linear memory, populates `jit_entries` + `func_table`, binds `VmCtx`, and runs the entry point.
  - Optionally patch intra-module `call` sites to PC-relative `BL` / `CALL rel32` to eliminate `jit_entries_ptr` indirection on direct calls.

### `srk-aot-wasm` — Multi-Function Resumable WASM AOT
- **Goal:** Emit complete, runnable `.wasm` modules from linked `SrkModule`s via [wasm_emit.zig](../hourglass/backend/wasm_emit.zig).
- **Depends on:** `srk-wire`, `reloc-free-link`.
- **Current baseline:** `emitWasmSrkModule` in [wasm_emit.zig](../hourglass/backend/wasm_emit.zig) emits standalone single-function bodies with optimization passes disabled and no import/table/global wiring.
- **Remaining work:** Enable SRK optimization passes, emit `"env"` imports and full call-index remapping, emit `func_table` (`table` + `elem`) for `call_indirect`, emit `data_slab` active data segment, wire `SP_GLOBAL_ID`, and validate output against Hourglass's own WASM decoder/runtime.

### `core-alloc-bringup` — `-Z build-std=core,alloc` Bringup
- **Goal:** Compile `core`, `alloc`, and `rusticated-rust` guest crates through `rustc_codegen_srk` into both `SRKA` and `.wasm` and run them inside Hourglass.
- **Depends on:** `mir-abi`, `reloc-free-link`, `ddlj-rust-parity`, `srk-aot-native`, `srk-aot-wasm`.
- **Remaining work:** Flush out remaining `core`/`alloc` intrinsics, formatting/slice/BTree/Vec/Box paths, `dyn Trait` dispatch, and `RusticatedAllocator` integration; benchmark build speed and artifact size against `rustc -> wasm32 -> Hourglass`.

### `zig-retirement` — In-Process Rust DDLJ (Long-Term)
- **Goal:** Optionally eliminate the Zig toolchain dependency by porting DDLJ (`prove`, `liveness`, `regalloc`, `aarch64`, `x86_64`, `wasm_emit`, `srk_aot`) into Rust so `rustc_codegen_srk` invokes DDLJ in-process with zero FFI boundary.
- **Depends on:** `core-alloc-bringup` (validated parity and benchmark proof against the Zig DDLJ pipeline first).

---

## Verification Gates

Work is only considered complete when the corresponding concrete gate passes:

- **`srk-wire` gate:** Rust-encoded `SRKW` v3 modules with data-slab and function-constant fixups, imported function-table entries, and `host_imports` decode identically in Zig's [wire.zig](../hourglass/srk/wire.zig); v1/v2 fixtures remain readable; merged outputs contain zero unapplied fixup records; a real two-crate Rust compilation verifies local and imported static pointers through final linking.
- **`mir-abi` gate:** End-to-end `rustc -Z codegen-backend` tests pass for structs/enums, slices (`&[T]`), `dyn Trait` vtables, `i128`, checked arithmetic, `core::intrinsics`, and `"env"` host calls; unsupported constructs reliably fail compilation with a diagnostic rather than emitting bogus IR.
- **`ddlj-rust-parity` gate:** Differential tests comparing Cold Interpreter ([despatch.zig](../hourglass/interp/despatch.zig)) vs. DDLJ native output ([compile.zig](../hourglass/jit/compile.zig)) pass across integer, `f32`/`f64`, atomic, `func_addr`, and `call_indirect` workloads on both AArch64 and x86_64.
- **`srk-aot-native` gate:** A Rust `no_std` program compiled to `.srka` loads in Hourglass with strict RX code mapping and RW linear memory, executes `"env"` async host calls, and produces identical output to the interpreted/WASM path with zero runtime JIT compilation and zero relocations.
- **`srk-aot-wasm` gate:** The same linked `SrkModule` compiled via `emitWasmSrkModule` validates and executes identically inside Hourglass's WASM runtime.
- **`core-alloc-bringup` gate:** `cargo build -Z build-std=core,alloc` succeeds using `rustc_codegen_srk` for a guest using `Vec`, `String`, `Box<dyn Trait>`, floats, and async `"env"` I/O, and executes cleanly as both `.srka` and `.wasm` in Hourglass.
