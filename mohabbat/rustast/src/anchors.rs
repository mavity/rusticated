//! Sync I/O, ambient-context, macro-stdio, and exit anchor specifications and resolution
//! against a loaded `RootDatabase`.

use std::collections::{HashMap, HashSet};

use ra_ap_hir::{self as hir, Adt, Crate, Function, Impl, Macro, Module, ModuleDef};
use ra_ap_ide_db::RootDatabase;

/// Bitmask of migration colours propagated by the wavefront engine.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct ColorSet {
    /// Requires `async fn` and `.await` at call sites.
    pub is_async: bool,
    /// Requires `ctx: &<CtxType>` parameter and `ctx` argument at call sites.
    pub needs_ctx: bool,
    /// Requires typed `Result<_, <ExitType>>` exit propagation and `?` at call sites.
    pub needs_exit: bool,
}

impl ColorSet {
    /// Async-only colour.
    pub const ASYNC: Self = Self {
        is_async: true,
        needs_ctx: false,
        needs_exit: false,
    };

    /// Context-only colour (`ctx: &CoreutilCtx`).
    pub const CONTEXT: Self = Self {
        is_async: false,
        needs_ctx: true,
        needs_exit: false,
    };

    /// Both `Async` and `Context` colours.
    pub const ASYNC_CONTEXT: Self = Self {
        is_async: true,
        needs_ctx: true,
        needs_exit: false,
    };

    /// Typed `Result` exit propagation colour.
    pub const EXIT: Self = Self {
        is_async: false,
        needs_ctx: false,
        needs_exit: true,
    };

    /// Returns `true` if no colours are set.
    pub const fn is_empty(self) -> bool {
        !self.is_async && !self.needs_ctx && !self.needs_exit
    }

    /// Returns the union of `self` and `other`.
    pub const fn union(self, other: Self) -> Self {
        Self {
            is_async: self.is_async || other.is_async,
            needs_ctx: self.needs_ctx || other.needs_ctx,
            needs_exit: self.needs_exit || other.needs_exit,
        }
    }

    /// Returns colours present in `self` that are NOT yet present in `other`.
    pub const fn difference(self, other: Self) -> Self {
        Self {
            is_async: self.is_async && !other.is_async,
            needs_ctx: self.needs_ctx && !other.needs_ctx,
            needs_exit: self.needs_exit && !other.needs_exit,
        }
    }

    /// Returns a compact human-readable label for diagnostics and logs.
    pub fn label(self) -> String {
        let mut parts = Vec::new();
        if self.is_async {
            parts.push("async");
        }
        if self.needs_ctx {
            parts.push("ctx");
        }
        if self.needs_exit {
            parts.push("exit");
        }
        if parts.is_empty() {
            String::from("none")
        } else {
            parts.join("+")
        }
    }
}

/// Kind of symbol referenced by an [`AnchorSpec`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AnchorKind {
    /// A function or method (`hir::Function`).
    #[default]
    Function,
    /// A macro such as `println!` / `eprintln!` (`hir::Macro`).
    Macro,
}

/// Specification of an anchor symbol that seeds the migration wavefront.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnchorSpec {
    /// Canonical item path, e.g. `std::fs::File::open`, `std::env::current_dir`,
    /// `std::println`, or a workspace-local path like `my_crate::io::read_sync`.
    pub path: String,
    /// Whether this anchor names a function/method or a macro.
    pub kind: AnchorKind,
    /// Colours seeded at every reference to this anchor.
    pub colors: ColorSet,
    /// Optional replacement expression callee/method at the anchor call site.
    /// For example, `ctx.current_dir` rewrites `std::env::current_dir()` -> `ctx.current_dir()`.
    /// When `None`, normal wavefront edits (`.await` / `ctx,` / `?`) are applied.
    pub call_rewrite: Option<String>,
    /// Optional replacement async trait when this anchor is a sync trait method
    /// (e.g. `std::io::Read` -> `std::io::AsyncRead`).
    pub replacement_trait: Option<String>,
    /// Optional migration note surfaced when signature adaptation is also needed.
    pub note: Option<String>,
}

impl AnchorSpec {
    /// Creates an `Async`-coloured function anchor matching a canonical path.
    pub fn new(path: impl Into<String>) -> Self {
        Self {
            path: path.into(),
            kind: AnchorKind::Function,
            colors: ColorSet::ASYNC,
            call_rewrite: None,
            replacement_trait: None,
            note: None,
        }
    }

    /// Creates a `Macro` anchor (e.g. `std::println`).
    pub fn macro_anchor(path: impl Into<String>, colors: ColorSet) -> Self {
        Self {
            path: path.into(),
            kind: AnchorKind::Macro,
            colors,
            call_rewrite: None,
            replacement_trait: None,
            note: None,
        }
    }

    /// Sets the [`ColorSet`] propagated from this anchor.
    pub fn with_colors(mut self, colors: ColorSet) -> Self {
        self.colors = colors;
        self
    }

    /// Sets the replacement callee path/method written at direct anchor call sites.
    pub fn with_call_rewrite(mut self, rewrite: impl Into<String>) -> Self {
        self.call_rewrite = Some(rewrite.into());
        self
    }

    /// Attaches an async replacement trait name to this anchor.
    pub fn with_replacement_trait(mut self, trait_path: impl Into<String>) -> Self {
        self.replacement_trait = Some(trait_path.into());
        self
    }

    /// Attaches a human-readable adaptation note to this anchor.
    pub fn with_note(mut self, note: impl Into<String>) -> Self {
        self.note = Some(note.into());
        self
    }
}

/// Resolved HIR handle for an anchor.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ResolvedAnchorTarget {
    /// Function or method anchor.
    Function(Function),
    /// Macro anchor.
    Macro(Macro),
}

/// An [`AnchorSpec`] resolved to a concrete HIR item in the workspace database.
#[derive(Clone, Debug)]
pub struct ResolvedAnchor {
    /// The originating specification.
    pub spec: AnchorSpec,
    /// Resolved HIR target handle.
    pub target: ResolvedAnchorTarget,
    /// Canonical path discovered in HIR.
    pub resolved_path: String,
}

/// Default synchronous I/O and stdio anchor set for migrating standard Rust code
/// to the `rusticated-rust` asynchronous sysroot.
pub fn rusticated_default_anchors() -> Vec<AnchorSpec> {
    vec![
        // Synchronous stdio & io traits
        AnchorSpec::new("std::io::Read::read")
            .with_replacement_trait("std::io::AsyncRead")
            .with_note("rusticated-rust AsyncRead::read takes owned Vec<u8>"),
        AnchorSpec::new("std::io::Read::read_to_end")
            .with_replacement_trait("std::io::AsyncRead"),
        AnchorSpec::new("std::io::Read::read_to_string")
            .with_replacement_trait("std::io::AsyncRead"),
        AnchorSpec::new("std::io::Read::read_exact")
            .with_replacement_trait("std::io::AsyncRead"),
        AnchorSpec::new("std::io::BufRead::read_line")
            .with_replacement_trait("std::io::AsyncBufRead"),
        AnchorSpec::new("std::io::Write::write")
            .with_replacement_trait("std::io::AsyncWrite")
            .with_note("rusticated-rust AsyncWrite::write takes owned Vec<u8>"),
        AnchorSpec::new("std::io::Write::write_all")
            .with_replacement_trait("std::io::AsyncWrite"),
        AnchorSpec::new("std::io::Write::flush")
            .with_replacement_trait("std::io::AsyncWrite"),
        AnchorSpec::new("std::io::stdin")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stdin"),
        AnchorSpec::new("std::io::stdout")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stdout"),
        AnchorSpec::new("std::io::stderr")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stderr"),
        // Synchronous filesystem
        AnchorSpec::new("std::fs::read"),
        AnchorSpec::new("std::fs::read_to_string"),
        AnchorSpec::new("std::fs::write"),
        AnchorSpec::new("std::fs::read_dir"),
        AnchorSpec::new("std::fs::metadata"),
        AnchorSpec::new("std::fs::symlink_metadata"),
        AnchorSpec::new("std::fs::create_dir"),
        AnchorSpec::new("std::fs::create_dir_all"),
        AnchorSpec::new("std::fs::remove_file"),
        AnchorSpec::new("std::fs::remove_dir"),
        AnchorSpec::new("std::fs::remove_dir_all"),
        AnchorSpec::new("std::fs::rename"),
        AnchorSpec::new("std::fs::copy"),
        AnchorSpec::new("std::fs::File::open"),
        AnchorSpec::new("std::fs::File::create"),
        AnchorSpec::new("std::fs::OpenOptions::open"),
        // Synchronous networking
        AnchorSpec::new("std::net::TcpStream::connect"),
        AnchorSpec::new("std::net::TcpListener::bind"),
        AnchorSpec::new("std::net::TcpListener::accept"),
        // Synchronous process & timers
        AnchorSpec::new("std::process::Command::spawn"),
        AnchorSpec::new("std::process::Command::output"),
        AnchorSpec::new("std::process::Command::status"),
        AnchorSpec::new("std::process::Child::wait"),
        AnchorSpec::new("std::process::Child::wait_with_output"),
        AnchorSpec::new("std::thread::sleep"),
    ]
}

/// Default context-isolation and typed-exit anchors for running coreutils concurrently
/// inside a single process (`env`, `cwd`, `args`, stdio macros, `process::exit`).
pub fn rusticated_context_anchors() -> Vec<AnchorSpec> {
    vec![
        // Ambient process environment & cwd -> ctx methods
        AnchorSpec::new("std::env::args")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.args"),
        AnchorSpec::new("std::env::args_os")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.args_os"),
        AnchorSpec::new("std::env::var")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.var"),
        AnchorSpec::new("std::env::var_os")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.var_os"),
        AnchorSpec::new("std::env::vars")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.vars"),
        AnchorSpec::new("std::env::vars_os")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.vars_os"),
        AnchorSpec::new("std::env::set_var")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.set_var"),
        AnchorSpec::new("std::env::remove_var")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.remove_var"),
        AnchorSpec::new("std::env::current_dir")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.current_dir"),
        AnchorSpec::new("std::env::set_current_dir")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.set_current_dir"),
        // Ambient stdio handles
        AnchorSpec::new("std::io::stdin")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stdin"),
        AnchorSpec::new("std::io::stdout")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stdout"),
        AnchorSpec::new("std::io::stderr")
            .with_colors(ColorSet::CONTEXT)
            .with_call_rewrite("ctx.stderr"),
        // Stdio macros (silent no-ops on WASM and global blocking on native in rusticated-rust)
        AnchorSpec::macro_anchor("std::print", ColorSet::ASYNC_CONTEXT)
            .with_call_rewrite("ctx.print(format_args!($args)).await"),
        AnchorSpec::macro_anchor("std::println", ColorSet::ASYNC_CONTEXT)
            .with_call_rewrite("ctx.println(format_args!($args)).await"),
        AnchorSpec::macro_anchor("std::eprint", ColorSet::ASYNC_CONTEXT)
            .with_call_rewrite("ctx.eprint(format_args!($args)).await"),
        AnchorSpec::macro_anchor("std::eprintln", ColorSet::ASYNC_CONTEXT)
            .with_call_rewrite("ctx.eprintln(format_args!($args)).await"),
        // Typed Result propagation for process exit
        AnchorSpec::new("std::process::exit")
            .with_colors(ColorSet::EXIT)
            .with_call_rewrite("return Err($ExitType($args).into())")
            .with_note("rewritten to typed Result exit propagation (no panic/abort)"),
    ]
}

/// Resolves all matching [`AnchorSpec`]s to HIR targets across all crates in `db`.
pub fn resolve_anchors(db: &RootDatabase, specs: &[AnchorSpec]) -> Vec<ResolvedAnchor> {
    if specs.is_empty() {
        return Vec::new();
    }

    let wanted_fns: HashSet<&str> = specs
        .iter()
        .filter(|s| s.kind == AnchorKind::Function)
        .map(|s| s.path.as_str())
        .collect();
    let wanted_macros: HashSet<&str> = specs
        .iter()
        .filter(|s| s.kind == AnchorKind::Macro)
        .map(|s| s.path.as_str())
        .collect();

    // Only walk crates and module/type paths that are strict prefixes of a wanted anchor.
    // Without this pruning, walking `module.scope(db, None)` with `load_sysroot = true`
    // traverses tens of thousands of re-exported items across `std`, `windows-sys`, etc.
    let mut wanted_crates: HashSet<&str> = HashSet::new();
    let mut wanted_prefixes: HashSet<String> = HashSet::new();
    for spec in specs {
        let mut parts = spec.path.split("::");
        if let Some(first) = parts.next() {
            wanted_crates.insert(first);
            let mut acc = first.to_string();
            wanted_prefixes.insert(acc.clone());
            for seg in parts {
                acc.push_str("::");
                acc.push_str(seg);
                wanted_prefixes.insert(acc.clone());
            }
        }
    }

    let mut resolved = Vec::new();
    let mut seen = HashSet::new();
    let mut visited_modules = HashSet::new();
    let mut impl_cache: HashMap<Crate, HashMap<Adt, Vec<Impl>>> = HashMap::new();

    for krate in Crate::all(db) {
        let crate_name = krate
            .display_name(db)
            .map(|n| n.canonical_name().as_str().to_string())
            .unwrap_or_default();
        if !wanted_crates.contains(crate_name.as_str()) {
            continue;
        }
        let root_mod = krate.root_module(db);
        visit_module(
            db,
            root_mod,
            &crate_name,
            specs,
            &wanted_fns,
            &wanted_macros,
            &wanted_prefixes,
            &mut impl_cache,
            &mut visited_modules,
            &mut seen,
            &mut resolved,
        );
    }

    resolved
}

#[allow(clippy::too_many_arguments)]
fn visit_module(
    db: &RootDatabase,
    module: Module,
    prefix: &str,
    specs: &[AnchorSpec],
    wanted_fns: &HashSet<&str>,
    wanted_macros: &HashSet<&str>,
    wanted_prefixes: &HashSet<String>,
    impl_cache: &mut HashMap<Crate, HashMap<Adt, Vec<Impl>>>,
    visited_modules: &mut HashSet<Module>,
    seen: &mut HashSet<ResolvedAnchorTarget>,
    out: &mut Vec<ResolvedAnchor>,
) {
    if !visited_modules.insert(module) {
        return;
    }

    // Walk `module.scope(db, None)` so `pub use` re-exports (e.g. `std::println`,
    // `std::io::Read`, `std::fs::File`) are resolved alongside direct declarations.
    for (name, scope_def) in module.scope(db, None) {
        let hir::ScopeDef::ModuleDef(def) = scope_def else {
            continue;
        };
        let name_str = name.as_str();
        let full_path = join_path(prefix, name_str);
        if !wanted_prefixes.contains(&full_path) {
            continue;
        }

        match def {
            ModuleDef::Function(func) => {
                record_if_matched(
                    &full_path,
                    AnchorKind::Function,
                    ResolvedAnchorTarget::Function(func),
                    specs,
                    wanted_fns,
                    seen,
                    out,
                );
            }
            ModuleDef::Macro(mac) => {
                record_if_matched(
                    &full_path,
                    AnchorKind::Macro,
                    ResolvedAnchorTarget::Macro(mac),
                    specs,
                    wanted_macros,
                    seen,
                    out,
                );
            }
            ModuleDef::Trait(tr) => {
                for item in tr.items(db) {
                    if let hir::AssocItem::Function(func) = item {
                        let fn_name = func.name(db).as_str().to_string();
                        let method_path = join_path(&full_path, &fn_name);
                        record_if_matched(
                            &method_path,
                            AnchorKind::Function,
                            ResolvedAnchorTarget::Function(func),
                            specs,
                            wanted_fns,
                            seen,
                            out,
                        );
                    }
                }
            }
            ModuleDef::Adt(adt) => {
                let def_krate = adt.module(db).krate(db);
                let by_adt = impl_cache.entry(def_krate).or_insert_with(|| {
                    let mut map: HashMap<Adt, Vec<Impl>> = HashMap::new();
                    for imp in hir::Impl::all_in_crate(db, def_krate) {
                        if imp.trait_(db).is_some() {
                            continue;
                        }
                        if let Some(self_adt) = imp.self_ty(db).as_adt() {
                            map.entry(self_adt).or_default().push(imp);
                        }
                    }
                    map
                });
                let Some(impls) = by_adt.get(&adt) else {
                    continue;
                };
                for imp in impls {
                    for item in imp.items(db) {
                        if let hir::AssocItem::Function(func) = item {
                            let fn_name = func.name(db).as_str().to_string();
                            let method_path = join_path(&full_path, &fn_name);
                            record_if_matched(
                                &method_path,
                                AnchorKind::Function,
                                ResolvedAnchorTarget::Function(func),
                                specs,
                                wanted_fns,
                                seen,
                                out,
                            );
                        }
                    }
                }
            }
            ModuleDef::Module(sub) => {
                visit_module(
                    db,
                    sub,
                    &full_path,
                    specs,
                    wanted_fns,
                    wanted_macros,
                    wanted_prefixes,
                    impl_cache,
                    visited_modules,
                    seen,
                    out,
                );
            }
            _ => {}
        }
    }
}

fn record_if_matched(
    full_path: &str,
    kind: AnchorKind,
    target: ResolvedAnchorTarget,
    specs: &[AnchorSpec],
    wanted: &HashSet<&str>,
    seen: &mut HashSet<ResolvedAnchorTarget>,
    out: &mut Vec<ResolvedAnchor>,
) {
    if !wanted.contains(full_path) {
        return;
    }
    if !seen.insert(target) {
        return;
    }
    if let Some(spec) = specs.iter().find(|s| s.kind == kind && s.path == full_path) {
        out.push(ResolvedAnchor {
            spec: spec.clone(),
            target,
            resolved_path: full_path.to_string(),
        });
    }
}

fn join_path(prefix: &str, leaf: &str) -> String {
    if prefix.is_empty() {
        leaf.to_string()
    } else {
        format!("{prefix}::{leaf}")
    }
}
