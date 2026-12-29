# `rustast` — Workspace-Wide Rust-Analyzer Async Migration & Structural Rewrite Library

`rustast` is a standalone host-side Rust library and CLI built on `rust-analyzer`'s IDE analysis stack (`ra_ap_load-cargo`, `ra_ap_hir`, `ra_ap_ide_db`, `ra_ap_ide_ssr`, `ra_ap_syntax`). It is the Rust-native counterpart to [`mohabbat/regast`](../regast/README.md), designed to make synchronous-to-asynchronous migration for the **Rusticated** custom async sysroot (`rusticated-rust`) **algorithmic, deterministic, and workspace-wide** rather than manual and heuristic.

---

## Core Design: The "Find References" Wavefront

Instead of scanning files one by one with fragile regexes or syntax-only heuristics, `rustast` loads the **entire Cargo workspace** into a static `rust-analyzer` `RootDatabase` and drives an immutable breadth-first **Find References** wavefront (`Definition::usages(&sema)`):

```text
  Sync Anchor Signatures (std::io::*, std::fs::*, std::net::*, std::process::*, custom)
                                          │
                                          ▼
                   Wave 0: Find All References across workspace
                                          │
          ┌───────────────────────────────┼───────────────────────────────┐
          ▼                               ▼                               ▼
   Already-`async` fn             Sync `fn` / inherent             Trait method or
   ─────────────────              ────────────────────             `impl Trait for T`
   • Emit `.await`                • Emit `.await`                  • Emit `.await`
   • STOP propagation             • Mark decl `async `             • Escalate ONLY that
     naturally                    • Enqueue into Wave k+1            method (not whole trait)
                                                                   • Jump through trait to
                                                                     ALL implementors (`impl Trait`)
                                                                   • Migrate corresponding methods
                                                                     & enqueue into Wave k+1
                                          │
                                          ▼
                 Fixpoint reached on immutable workspace snapshot
                                          │
                                          ▼
         Merge optional `ra_ap_ide_ssr` rules + apply all `SpanEdit`s
                        atomically back-to-front per file
```

### Why Immutable Wavefront First, Atomic Edit Second?
Running **Find References** for the next wave *before* mutating source text avoids:
1. Byte-offset drift between overlapping waves.
2. Repeatedly re-indexing `RootDatabase` mid-migration.
3. Partial/half-migrated states if an edit conflict or boundary is hit.

All edits are collected as lossless byte-range [`SpanEdit`](src/edit.rs) values against the original snapshot, deduplicated, verified for non-overlap, and applied back-to-front in a single deterministic pass. Whitespace, formatting, and comments are preserved untouched.

---

## Key Semantic Rules

### 1. Natural Stop Condition at Already-`async` Callers
Whenever a newly `async` function or method is called from a function (or closure) that is **already `async`**:
- `rustast` inserts `.await` at the call site (unless already awaited), and
- **stops propagation** at that caller — it is not added to the next wave.

### 2. Per-Method Trait Escalation & Implementor Migration
When a sync call site lands inside a trait method or an `impl Trait for T` method:
- **Only the touched method is escalated** — pure sibling methods on the same trait remain synchronous.
- `rustast` resolves the `hir::Trait` and jumps across it via `hir::Impl::all_for_trait` to locate **every implementor** in the workspace, colouring the corresponding method on the trait and on every `impl` block.
- Both the trait method (to catch callers via `T: Trait` / `dyn Trait`) and every concrete implementor method (to catch direct calls) are enqueued into the next wave.
- If `--migrate-trait OldTrait=NewAsyncTrait` (or `MigrationConfig::trait_migration_map`) is provided:
  - Single-method `impl OldTrait for T` blocks are automatically retargeted to `impl NewAsyncTrait for T`.
  - Multi-method `impl OldTrait for T` blocks and generic-bound / `dyn OldTrait` reference sites emit explicit `TraitBoundMigrationNote` diagnostics with exact `file:line:col` coordinates and provenance chains.

### 3. `fn main()` Entrypoint Wrapping
When `rewrite_main` is enabled (the default) and top-level `fn main()` is reached by the wavefront, it is rewritten to the Rusticated async entrypoint convention used by [`kabibi-rust/src/main.rs`](../../kabibi-rust/src/main.rs):

```rust
fn main() {
    std::spawn!(async_main());
}

async fn async_main() {
    // ...
}
```

### 4. Explicit Uncolourable Boundary Diagnostics
Rather than silently emitting uncompilable Rust, `rustast` records a structured `Diagnostic` (with `file:line:col`, symbol, and full `anchor -> ... -> site` provenance chain) whenever the wavefront hits a hard Rust boundary:
- `DropImpl` — `impl Drop for T { fn drop(&mut self) }`
- `ConstFn` — `const fn`
- `ExternAbiFn` — `extern "C" fn` (or any explicit ABI)
- `ExternalTraitImpl` — implementing a sync trait not owned by the workspace (unless mapped via `trait_migration_map`)
- `SyncClosure` — call inside a non-`async` closure (e.g. `.map(|x| ...)`)
- `StaticOrConstInit` — call inside a `const` or `static` initializer
- `MacroExpandedCallSite` — reference whose span cannot be mapped back to a call-site AST token

### 5. Unified `Async` + `Context` + Typed `Exit` Colouring
The same immutable BFS wavefront propagates three orthogonal colours simultaneously via `ColorSet`:

| Colour | Anchor Examples | Declaration Edit | Call-Site Edit | Natural Stop |
| --- | --- | --- | --- | --- |
| **`Async`** | `std::io::*`, `std::fs::*`, `std::net::*`, `std::process::*`, `std::thread::sleep` | Insert `async ` | Append `.await` | Enclosing `fn` is already `async` |
| **`Context`** | `std::env::*`, `std::io::{stdin,stdout,stderr}`, stdio macros (`print!`, `println!`, `eprint!`, `eprintln!`) | Insert `ctx: &CoreutilCtx` (after `self` if present) | Prepend `ctx, ` (or rewrite anchor callee to `ctx.*`) | Enclosing `fn` already takes `&CoreutilCtx` |
| **`Exit`** | `std::process::exit` | Wrap return type in `Result<T, CoreutilExit>` (and tail expr in `Ok(...)`) | Rewrite anchor to `return Err(CoreutilExit(code).into())`; append `?` at callers | Enclosing `fn` already returns `Result<_, CoreutilExit>` |

Why **`&CoreutilCtx` (interior mutability)**? Shared references are `Copy`, so nested calls like `f(g())` rewrite cleanly to `f(ctx, g(ctx))` without borrow-checker conflicts (E0499) or temporary-variable hoisting.

Why **typed `Result` propagation** for `std::process::exit`? The workspace builds with `panic = "abort"` and `rusticated-rust` only re-exports `core::panic::*` (no `catch_unwind`). Typed `Result<T, CoreutilExit>` unwinds deterministically across every `.await` frame, runs all `Drop` guards, and flags `ExitIntercepted` if a caller wraps an exit-propagating call in `match` / `if let` / `.unwrap_or*` / `.map_err`.

Why **macro stdio anchors**? In `rusticated-rust`, `print!` / `println!` / `eprint!` / `eprintln!` are silent no-ops on `wasm32` and spawn blocking global stdout writes on native. Macro anchors rewrite them directly to `ctx.println(format_args!(...)).await` / `ctx.eprintln(...).await`.

### 6. `regast`-Like Structural Search & Replace (`ra_ap_ide_ssr`)
Alongside the wavefront, `rustast` exposes [`ssr::PatternRule`](src/ssr.rs) wrapping `ra_ap_ide_ssr`:
- Syntax: `pattern ==>> replacement` with metavariables (`$a`, `$b`, …).
- Matches against resolved Rust syntax and types (ignoring whitespace and comments, respecting `use` aliases and AST node boundaries).
- Example:
  ```text
  std::process::exit($code) ==>> return $code
  ```
- SSR edits are merged into the same atomic `SpanEdit` batch as wavefront edits.

---

## Module Layout

| Module | Responsibility |
| --- | --- |
| [`src/workspace.rs`](src/workspace.rs) | Loads a Cargo workspace into `RootDatabase` + `Vfs` via `ra_ap_load_cargo::load_workspace_at`. |
| [`src/anchors.rs`](src/anchors.rs) | `AnchorSpec`, built-in `rusticated_default_anchors()` (`std::io`, `std::fs`, `std::net`, `std::process`, `std::thread`), and HIR path resolution. |
| [`src/wavefront.rs`](src/wavefront.rs) | Workspace-wide BFS **Find References** wavefront engine, per-method trait escalation, natural async stop, `main` wrapper, and boundary diagnostics. |
| [`src/ssr.rs`](src/ssr.rs) | `regast`-style `PatternRule` (`pattern ==>> replacement`) powered by `ra_ap_ide_ssr::MatchFinder`. |
| [`src/edit.rs`](src/edit.rs) | Lossless byte-span `SpanEdit`, deduplication, overlap validation, back-to-front applier, `line_col`, and unified diff preview. |
| [`src/main.rs`](src/main.rs) | Standalone host CLI supporting `--manifest`, `--anchor`, `--migrate-trait`, `--ssr`, dry-run diff preview, and `--apply`. |

---

## Usage

### Build & Test (Host-Side Tool)

`mohabbat/rustast` is intentionally excluded from the guest `wasm32-rusticated` workspace in the root [`Cargo.toml`](../../Cargo.toml) because it is a host-side build/migration tool (just like `mohabbat/regast` and `mohabbat/build/rulegen`). Build and test it directly with its own manifest:

```powershell
cargo build --manifest-path mohabbat/rustast/Cargo.toml
cargo test  --manifest-path mohabbat/rustast/Cargo.toml
```

### CLI Examples

**Dry-run preview** against a crate using the default `rusticated-rust` sync std anchors:

```powershell
cargo run --manifest-path mohabbat/rustast/Cargo.toml -- \
  --manifest path/to/crate/Cargo.toml
```

**Apply in place** with a custom workspace anchor, trait migration mapping, and an SSR rule:

```powershell
cargo run --manifest-path mohabbat/rustast/Cargo.toml -- \
  --manifest path/to/crate/Cargo.toml \
  --anchor my_crate::io::read_sync \
  --migrate-trait Reader=AsyncReader \
  --ssr "std::process::exit(\$code) ==>> return \$code" \
  --apply
```

### Library API Example

```rust
use std::path::Path;
use rustast::anchors::AnchorSpec;
use rustast::ssr::PatternRule;
use rustast::wavefront::{MigrationConfig, run_wavefront};
use rustast::workspace::{LoadOptions, WorkspaceSession};

fn migrate(manifest: &Path) -> Result<(), Box<dyn std::error::Error>> {
    let session = WorkspaceSession::load(manifest, &LoadOptions::default())?;

    let mut config = MigrationConfig::default();
    config.anchors.push(AnchorSpec::new("my_crate::io::read_sync"));
    config
        .trait_migration_map
        .insert("Reader".into(), "AsyncReader".into());
    config
        .ssr_rules
        .push(PatternRule::parse("std::process::exit($c) ==>> return $c")?);

    let plan = run_wavefront(&session, &config)?;
    println!("{}", plan.preview_diff());
    // plan.apply()?;
    Ok(())
}
```

---

## Integration with Mohabbat's `rusticated-jit` Overlay

`rustast` follows the same non-destructive overlay pattern as [`mohabbat/patch_go_deps.go`](../patch_go_deps.go) and [`mohabbat/patch_boa.go`](../patch_boa.go):
1. Hydrate upstream Rust crate sources into `target/<crate>-upstream`.
2. Run `rustast --manifest <dir> --apply` (or invoke it in dry-run/CI verification mode) to deterministically colour sync I/O to `async`/`await` and apply SSR rules.
3. Flush only changed files into `mohabbat/rusticated-jit/<crate>` so upstream stays pristine and every transformation is reviewable via diff.
