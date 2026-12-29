//! Workspace-wide "Find References" wavefront migration engine supporting unified
//! `Async`, `Context` (`&CoreutilCtx`), and typed `Exit` (`Result<_, CoreutilExit>`)
//! colouring in a single immutable snapshot pass.
//!
//! 1. Seed wave 0 from sync I/O, ambient-context, macro-stdio, and `process::exit` anchors.
//! 2. Find all workspace references to the current frontier (`Definition::usages`).
//! 3. Record call-site edits (`.await`, `ctx,`, `?`, or anchor `call_rewrite`).
//! 4. Stop propagating any colour once the enclosing callable already carries it.
//! 5. Escalate trait methods per-method (not whole-trait), jumping across the trait
//!    to colour and migrate all implementors' corresponding methods.
//! 6. Surface exact diagnostics for uncolourable boundaries (`Drop`, `const fn`,
//!    `extern` ABI, external traits, sync closures, intercepted `Exit` errors).
//! 7. Apply all collected [`SpanEdit`]s atomically back-to-front.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fmt;
use std::path::PathBuf;

use ra_ap_hir::{self as hir, AsAssocItem, AssocItemContainer, Function, HasSource, Semantics, Trait};
use ra_ap_ide_db::RootDatabase;
use ra_ap_ide_db::defs::Definition;
use ra_ap_ide_db::search::SearchScope;
use ra_ap_syntax::ast::{self, AstNode, HasArgList, HasName, HasVisibility};
use ra_ap_syntax::{SyntaxKind, SyntaxNode};
use ra_ap_vfs::FileId;

use crate::anchors::{AnchorSpec, ColorSet, ResolvedAnchorTarget, resolve_anchors};
use crate::edit::{EditError, FileMigration, SpanEdit, apply_edits, line_col, unified_diff};
use crate::ssr::{PatternRule, SsrError, run_ssr_rules};
use crate::workspace::WorkspaceSession;

/// Configuration for a workspace-wide wavefront migration.
#[derive(Clone, Debug)]
pub struct MigrationConfig {
    /// Anchor functions, methods, and macros that seed wave 0.
    pub anchors: Vec<AnchorSpec>,
    /// Optional `regast`-style SSR rules applied alongside the wavefront edits.
    pub ssr_rules: Vec<PatternRule>,
    /// Optional explicit trait rename map (`OldTraitName` -> `NewAsyncTraitName`)
    /// used when moving escalated trait methods onto a new trait.
    pub trait_migration_map: BTreeMap<String, String>,
    /// Type name threaded for `Context` colouring (e.g. `CoreutilCtx` -> `ctx: &CoreutilCtx`).
    pub ctx_type: String,
    /// Parameter name inserted for `Context` colouring (default: `ctx`).
    pub ctx_param: String,
    /// Error type used for typed `Result` exit propagation (default: `CoreutilExit`).
    pub exit_type: String,
    /// When `true`, a coloured `fn main()` is rewritten to
    /// `fn main() { std::spawn!(async_main()); }` + `async fn async_main()`.
    pub rewrite_main: bool,
    /// Safety cap on BFS wavefront depth.
    pub max_waves: usize,
}

impl Default for MigrationConfig {
    fn default() -> Self {
        Self {
            anchors: crate::anchors::rusticated_default_anchors(),
            ssr_rules: Vec::new(),
            trait_migration_map: BTreeMap::new(),
            ctx_type: String::from("CoreutilCtx"),
            ctx_param: String::from("ctx"),
            exit_type: String::from("CoreutilExit"),
            rewrite_main: true,
            max_waves: 128,
        }
    }
}

/// Classification of an uncolourable boundary or migration note encountered during expansion.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BoundaryKind {
    /// `impl Drop for T { fn drop(&mut self) }` cannot be `async` or receive `ctx`/`Result`.
    DropImpl,
    /// `const fn` cannot be `async` or receive `CoreutilCtx`.
    ConstFn,
    /// `extern "..." fn` cannot change signature/ABI.
    ExternAbiFn,
    /// Method belongs to an external sync trait not owned by this workspace.
    ExternalTraitImpl,
    /// Call occurs inside a non-async closure (e.g. `.map(|x| ...)`).
    SyncClosure,
    /// Call occurs inside a `const` or `static` initializer.
    StaticOrConstInit,
    /// Call site comes from a macro expansion without a direct call-site AST node.
    MacroExpandedCallSite,
    /// A generic bound or `dyn Trait` references a trait whose method was migrated.
    TraitBoundMigrationNote,
    /// An `Exit`-propagating call is wrapped in `match` / `if let` / `.unwrap_or*` / `.map_err`
    /// that could swallow the typed exit error mid-flight.
    ExitIntercepted,
    /// Caller already returns `Result<T, E>` where `E` is not `exit_type`; ensure `From<exit_type> for E`.
    ResultErrorConversionNote,
}

/// Diagnostic emitted when the wavefront hits a boundary or notable migration site.
#[derive(Clone, Debug)]
pub struct Diagnostic {
    /// Category of boundary encountered.
    pub kind: BoundaryKind,
    /// File containing the boundary.
    pub file: PathBuf,
    /// 1-based line number.
    pub line: usize,
    /// 1-based column number.
    pub col: usize,
    /// Enclosing symbol or expression description.
    pub symbol: String,
    /// Chain of symbols from the originating anchor to this site.
    pub provenance: Vec<String>,
    /// Human-readable explanation.
    pub message: String,
}

/// Summary of a single BFS wavefront step.
#[derive(Clone, Debug)]
pub struct WaveReport {
    /// Zero-based wave number (0 = seed anchors).
    pub wave_index: usize,
    /// Canonical names of targets whose references were expanded in this wave.
    pub targets: Vec<String>,
    /// Number of call / macro invocation sites discovered in this wave.
    pub call_sites_found: usize,
    /// Number of trait implementor methods migrated via trait escalation.
    pub trait_impls_migrated: usize,
    /// Number of call sites where all incoming colours were already present on the caller.
    pub stopped_at_existing_colour: usize,
}

/// Complete, auditable result of running the wavefront migration engine.
#[derive(Clone, Debug)]
pub struct MigrationPlan {
    /// Per-file rewritten sources and applied edits (only files with changes).
    pub files: BTreeMap<PathBuf, FileMigration>,
    /// Boundary diagnostics and migration notes discovered during expansion.
    pub diagnostics: Vec<Diagnostic>,
    /// Per-wave audit log.
    pub waves: Vec<WaveReport>,
    /// Anchor paths that matched at least one HIR item in the workspace.
    pub matched_anchors: Vec<String>,
}

impl MigrationPlan {
    /// Returns a combined unified diff across all changed files.
    pub fn preview_diff(&self) -> String {
        let mut out = String::new();
        for mig in self.files.values() {
            out.push_str(&unified_diff(&mig.path, &mig.original, &mig.rewritten));
        }
        out
    }

    /// Writes all changed files to disk. Only files whose content actually changed are written.
    pub fn apply(&self) -> std::io::Result<usize> {
        let mut written = 0usize;
        for mig in self.files.values() {
            if mig.original != mig.rewritten {
                std::fs::write(&mig.path, &mig.rewritten)?;
                written += 1;
            }
        }
        Ok(written)
    }
}

/// Error returned if the migration engine encounters an edit conflict or SSR error.
#[derive(Debug)]
pub enum WavefrontError {
    /// An SSR rule failed to parse or execute.
    Ssr(SsrError),
    /// Generated byte-span edits overlapped or were out of bounds.
    Edit { path: PathBuf, err: EditError },
    /// Wavefront exceeded `config.max_waves`.
    MaxWavesExceeded(usize),
}

impl fmt::Display for WavefrontError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Ssr(e) => write!(f, "SSR error: {e}"),
            Self::Edit { path, err } => write!(f, "edit conflict in {}: {err}", path.display()),
            Self::MaxWavesExceeded(n) => write!(f, "wavefront exceeded max_waves limit ({n})"),
        }
    }
}

impl std::error::Error for WavefrontError {}

#[derive(Clone)]
struct WaveItem {
    target: ResolvedAnchorTarget,
    colors: ColorSet,
    call_rewrite: Option<String>,
    label: String,
    provenance: Vec<String>,
}

/// Executes the workspace-wide "Find References" wavefront migration against `session`.
pub fn run_wavefront(
    session: &WorkspaceSession,
    config: &MigrationConfig,
) -> Result<MigrationPlan, WavefrontError> {
    hir::attach_db(&session.db, || run_wavefront_attached(session, config))
}

fn run_wavefront_attached(
    session: &WorkspaceSession,
    config: &MigrationConfig,
) -> Result<MigrationPlan, WavefrontError> {
    let db = &session.db;
    let sema = Semantics::new(db);

    let resolved_anchors = resolve_anchors(db, &config.anchors);
    let matched_anchors: Vec<String> = resolved_anchors
        .iter()
        .map(|a| a.resolved_path.clone())
        .collect();

    let mut pending_edits: BTreeMap<FileId, Vec<SpanEdit>> = BTreeMap::new();
    let mut diagnostics: Vec<Diagnostic> = Vec::new();
    let mut waves: Vec<WaveReport> = Vec::new();

    // Colours already expanded (queued for Find References) per target.
    let mut expanded_colors: HashMap<ResolvedAnchorTarget, ColorSet> = HashMap::new();
    // Colours already applied to declarations per function.
    let mut coloured_decls: HashMap<Function, ColorSet> = HashMap::new();
    // Colours already escalated per trait method so we jump to implementors once per new colour.
    let mut escalated_trait_colors: HashMap<Function, ColorSet> = HashMap::new();
    // Cache of file texts for line/col diagnostic reporting.
    let mut file_text_cache: HashMap<FileId, String> = HashMap::new();
    // Tail expressions to wrap in `Ok(...)` after all call-site `.await`/`?` edits are placed.
    let mut ok_wrap_tails: Vec<(FileId, usize, usize)> = Vec::new();

    let mut frontier: VecDeque<WaveItem> = VecDeque::new();
    for anchor in resolved_anchors {
        let already = expanded_colors.get(&anchor.target).copied().unwrap_or_default();
        let added = anchor.spec.colors.difference(already);
        if !added.is_empty() {
            expanded_colors.insert(anchor.target, already.union(added));
            frontier.push_back(WaveItem {
                target: anchor.target,
                colors: added,
                call_rewrite: anchor.spec.call_rewrite,
                label: anchor.resolved_path.clone(),
                provenance: vec![anchor.resolved_path],
            });
        }
    }

    let workspace_scope = build_workspace_scope(session, &sema);

    let mut wave_index = 0usize;
    while !frontier.is_empty() {
        if wave_index >= config.max_waves {
            return Err(WavefrontError::MaxWavesExceeded(config.max_waves));
        }

        let current_wave: Vec<WaveItem> = frontier.drain(..).collect();
        let mut report = WaveReport {
            wave_index,
            targets: current_wave
                .iter()
                .map(|w| format!("{} [{}]", w.label, w.colors.label()))
                .collect(),
            call_sites_found: 0,
            trait_impls_migrated: 0,
            stopped_at_existing_colour: 0,
        };

        for item in current_wave {
            let def = match item.target {
                ResolvedAnchorTarget::Function(f) => Definition::Function(f),
                ResolvedAnchorTarget::Macro(m) => Definition::Macro(m),
            };
            let usages = def.usages(&sema).in_scope(&workspace_scope).all();

            for (file_id, refs) in usages.references {
                let real_file_id = file_id.file_id(db);
                if !session.is_workspace_file(real_file_id) {
                    continue;
                }
                let Some(path) = session.file_path(real_file_id) else {
                    continue;
                };
                let text = file_text_cache
                    .entry(real_file_id)
                    .or_insert_with(|| session.file_text(real_file_id))
                    .clone();
                let source_file = sema.parse(file_id);

                for fref in refs {
                    let ref_range = fref.range;
                    let Some(token) = source_file
                        .syntax()
                        .token_at_offset(ref_range.start())
                        .right_biased()
                    else {
                        let (line, col) = line_col(&text, usize::from(ref_range.start()));
                        diagnostics.push(Diagnostic {
                            kind: BoundaryKind::MacroExpandedCallSite,
                            file: path.clone(),
                            line,
                            col,
                            symbol: item.label.clone(),
                            provenance: item.provenance.clone(),
                            message: String::from(
                                "reference could not be mapped to a source token (macro expansion?)",
                            ),
                        });
                        continue;
                    };

                    let Some(parent) = token.parent() else {
                        continue;
                    };

                    // Determine the call or macro-call node and apply call-site edits.
                    let (site_node, replaced_full_expr) = match item.target {
                        ResolvedAnchorTarget::Macro(_) => {
                            let Some(mac_node) = find_enclosing_macro_call(&parent) else {
                                continue;
                            };
                            report.call_sites_found += 1;
                            if let Some(ref tpl) = item.call_rewrite {
                                if let Some(mac_ast) = ast::MacroCall::cast(mac_node.clone()) {
                                    if let (Some(mac_path), Some(tt)) = (mac_ast.path(), mac_ast.token_tree()) {
                                        if let Some((prefix, suffix)) = tpl.split_once("$args") {
                                            let prefix = render_rewrite_template(prefix, "", config);
                                            let suffix = render_rewrite_template(suffix, "", config);
                                            let path_start = usize::from(mac_path.syntax().text_range().start());
                                            let tt_start = usize::from(tt.syntax().text_range().start());
                                            let tt_end = usize::from(tt.syntax().text_range().end());
                                            let tt_raw = tt.syntax().text().to_string();
                                            let is_empty_args = tt_raw.len() >= 2
                                                && tt_raw[1..tt_raw.len() - 1].trim().is_empty();
                                            // For zero-arg macros like `println!()`, emit `format_args!("")`
                                            // rather than invalid `format_args!()`.
                                            let head_repl = if is_empty_args && prefix.contains("format_args!(") {
                                                format!("{prefix}\"\"")
                                            } else {
                                                prefix
                                            };
                                            pending_edits.entry(real_file_id).or_default().push(SpanEdit {
                                                start: path_start,
                                                end: tt_start + 1,
                                                replacement: head_repl,
                                                reason: format!("rewrite macro head {}", item.label),
                                            });
                                            pending_edits.entry(real_file_id).or_default().push(SpanEdit {
                                                start: tt_end - 1,
                                                end: tt_end,
                                                replacement: suffix,
                                                reason: format!("rewrite macro tail {}", item.label),
                                            });
                                        }
                                    }
                                }
                            }
                            (mac_node, true)
                        }
                        ResolvedAnchorTarget::Function(_) => {
                            if let Some(call_node) = find_enclosing_call(&parent) {
                                report.call_sites_found += 1;
                                let replaced = apply_call_site_edits(
                                    real_file_id,
                                    &call_node,
                                    &item,
                                    config,
                                    &mut pending_edits,
                                );
                                (call_node, replaced)
                            } else if parent.kind() == SyntaxKind::TOKEN_TREE {
                                // Call nested inside a macro invocation's unparsed token tree
                                // (e.g. `println!("{}", read_cwd())`): emit `ctx` / `.await` / `?`
                                // and fall through so the enclosing `fn` is also coloured.
                                let Some((lparen, rparen)) = find_tt_call_parens(&token) else {
                                    continue;
                                };
                                report.call_sites_found += 1;
                                if item.colors.needs_ctx {
                                    let has_args = tt_call_has_args(&lparen);
                                    let repl = if has_args {
                                        format!("{}, ", config.ctx_param)
                                    } else {
                                        config.ctx_param.clone()
                                    };
                                    let pos = usize::from(lparen.text_range().end());
                                    pending_edits.entry(real_file_id).or_default().push(SpanEdit {
                                        start: pos,
                                        end: pos,
                                        replacement: repl,
                                        reason: format!(
                                            "pass `{}` to {} inside macro call",
                                            config.ctx_param, item.label
                                        ),
                                    });
                                }
                                if item.colors.is_async || item.colors.needs_exit {
                                    let mut suffix = String::new();
                                    if item.colors.is_async {
                                        suffix.push_str(".await");
                                    }
                                    if item.colors.needs_exit {
                                        suffix.push('?');
                                    }
                                    let pos = usize::from(rparen.text_range().end());
                                    pending_edits.entry(real_file_id).or_default().push(SpanEdit {
                                        start: pos,
                                        end: pos,
                                        replacement: suffix,
                                        reason: format!(
                                            "propagate [{}] at {} inside macro call",
                                            item.colors.label(),
                                            item.label
                                        ),
                                    });
                                }
                                (parent, false)
                            } else {
                                continue;
                            }
                        }
                    };

                    // Check for Exit-error interceptors around an Exit-propagating call site.
                    if item.colors.needs_exit && !replaced_full_expr {
                        if let Some(intercept_kind) = detect_exit_interceptor(&site_node) {
                            let (line, col) =
                                line_col(&text, usize::from(site_node.text_range().start()));
                            diagnostics.push(Diagnostic {
                                kind: BoundaryKind::ExitIntercepted,
                                file: path.clone(),
                                line,
                                col,
                                symbol: item.label.clone(),
                                provenance: item.provenance.clone(),
                                message: format!(
                                    "call to `{}` propagates `{}` but sits inside `{intercept_kind}`, which may swallow the exit",
                                    item.label, config.exit_type
                                ),
                            });
                        }
                    }

                    // Walk up from the call site to determine the enclosing callable.
                    match find_enclosing_callable(&site_node) {
                        EnclosingCallable::Closure(closure) => {
                            if item.colors.is_async && closure.async_token().is_some()
                                && !item.colors.needs_ctx
                                && !item.colors.needs_exit
                            {
                                report.stopped_at_existing_colour += 1;
                            } else {
                                let offset = usize::from(closure.syntax().text_range().start());
                                let (line, col) = line_col(&text, offset);
                                diagnostics.push(Diagnostic {
                                    kind: BoundaryKind::SyncClosure,
                                    file: path.clone(),
                                    line,
                                    col,
                                    symbol: String::from("<closure>"),
                                    provenance: item.provenance.clone(),
                                    message: format!(
                                        "call to `{}` [{}] inside closure cannot be coloured automatically",
                                        item.label,
                                        item.colors.label()
                                    ),
                                });
                            }
                        }
                        EnclosingCallable::ConstOrStatic(node) => {
                            let offset = usize::from(node.text_range().start());
                            let (line, col) = line_col(&text, offset);
                            diagnostics.push(Diagnostic {
                                kind: BoundaryKind::StaticOrConstInit,
                                file: path.clone(),
                                line,
                                col,
                                symbol: String::from("<const/static>"),
                                provenance: item.provenance.clone(),
                                message: format!(
                                    "call to `{}` [{}] inside const/static initializer cannot be coloured",
                                    item.label,
                                    item.colors.label()
                                ),
                            });
                        }
                        EnclosingCallable::Fn(ast_fn) => {
                            let fn_name = ast_fn
                                .name()
                                .map(|n| n.text().to_string())
                                .unwrap_or_else(|| String::from("<fn>"));

                            let existing_colors = detect_existing_fn_colors(db, caller_fn_opt(&sema, &ast_fn), &ast_fn, config);
                            let missing_colors = item.colors.difference(existing_colors);

                            // Natural stop: caller already carries every incoming colour.
                            if missing_colors.is_empty() {
                                report.stopped_at_existing_colour += 1;
                                continue;
                            }

                            let fn_offset = usize::from(ast_fn.syntax().text_range().start());
                            let (line, col) = line_col(&text, fn_offset);

                            if ast_fn.const_token().is_some() {
                                diagnostics.push(Diagnostic {
                                    kind: BoundaryKind::ConstFn,
                                    file: path.clone(),
                                    line,
                                    col,
                                    symbol: fn_name,
                                    provenance: item.provenance.clone(),
                                    message: format!(
                                        "`const fn` cannot be coloured [{}]",
                                        missing_colors.label()
                                    ),
                                });
                                continue;
                            }

                            if ast_fn.abi().is_some() {
                                diagnostics.push(Diagnostic {
                                    kind: BoundaryKind::ExternAbiFn,
                                    file: path.clone(),
                                    line,
                                    col,
                                    symbol: fn_name,
                                    provenance: item.provenance.clone(),
                                    message: format!(
                                        "`extern` ABI function cannot be coloured [{}]",
                                        missing_colors.label()
                                    ),
                                });
                                continue;
                            }

                            let Some(caller_fn) = sema.to_def(&ast_fn) else {
                                continue;
                            };

                            let mut next_prov = item.provenance.clone();
                            next_prov.push(fn_name.clone());

                            match caller_fn.as_assoc_item(db).map(|ai| ai.container(db)) {
                                Some(AssocItemContainer::Trait(tr)) => {
                                    let migrated = escalate_trait_method(
                                        session,
                                        &sema,
                                        tr,
                                        caller_fn,
                                        missing_colors,
                                        &next_prov,
                                        config,
                                        &mut escalated_trait_colors,
                                        &mut coloured_decls,
                                        &mut expanded_colors,
                                        &mut frontier,
                                        &mut pending_edits,
                                        &mut ok_wrap_tails,
                                        &mut diagnostics,
                                        &mut file_text_cache,
                                    );
                                    report.trait_impls_migrated += migrated;
                                }
                                Some(AssocItemContainer::Impl(imp)) => {
                                    if let Some(tr) = imp.trait_(db) {
                                        let tr_name = tr.name(db).as_str().to_string();
                                        if tr_name == "Drop" && fn_name == "drop" {
                                            diagnostics.push(Diagnostic {
                                                kind: BoundaryKind::DropImpl,
                                                file: path.clone(),
                                                line,
                                                col,
                                                symbol: format!("Drop::{fn_name}"),
                                                provenance: next_prov,
                                                message: String::from(
                                                    "`Drop::drop` cannot be coloured",
                                                ),
                                            });
                                            continue;
                                        }

                                        let trait_owned = tr
                                            .source(db)
                                            .map(|src| {
                                                session.is_workspace_file(
                                                    src.file_id.original_file(db).file_id(db),
                                                )
                                            })
                                            .unwrap_or(false);

                                        if !trait_owned
                                            && !config.trait_migration_map.contains_key(&tr_name)
                                        {
                                            diagnostics.push(Diagnostic {
                                                kind: BoundaryKind::ExternalTraitImpl,
                                                file: path.clone(),
                                                line,
                                                col,
                                                symbol: format!("{tr_name}::{fn_name}"),
                                                provenance: next_prov,
                                                message: format!(
                                                    "method `{fn_name}` implements external sync trait `{tr_name}`; map it via `trait_migration_map` or adapt at boundary"
                                                ),
                                            });
                                            continue;
                                        }

                                        if let Some(trait_fn) = find_trait_method(db, tr, &fn_name) {
                                            let migrated = escalate_trait_method(
                                                session,
                                                &sema,
                                                tr,
                                                trait_fn,
                                                missing_colors,
                                                &next_prov,
                                                config,
                                                &mut escalated_trait_colors,
                                                &mut coloured_decls,
                                                &mut expanded_colors,
                                                &mut frontier,
                                                &mut pending_edits,
                                                &mut ok_wrap_tails,
                                                &mut diagnostics,
                                                &mut file_text_cache,
                                            );
                                            report.trait_impls_migrated += migrated;
                                        }
                                    } else {
                                        colour_plain_fn(
                                            db,
                                            real_file_id,
                                            &path,
                                            &text,
                                            &ast_fn,
                                            caller_fn,
                                            &fn_name,
                                            missing_colors,
                                            &next_prov,
                                            config,
                                            &mut coloured_decls,
                                            &mut expanded_colors,
                                            &mut frontier,
                                            &mut pending_edits,
                                            &mut ok_wrap_tails,
                                            &mut diagnostics,
                                        );
                                    }
                                }
                                _ => {
                                    colour_plain_fn(
                                        db,
                                        real_file_id,
                                        &path,
                                        &text,
                                        &ast_fn,
                                        caller_fn,
                                        &fn_name,
                                        missing_colors,
                                        &next_prov,
                                        config,
                                        &mut coloured_decls,
                                        &mut expanded_colors,
                                        &mut frontier,
                                        &mut pending_edits,
                                        &mut ok_wrap_tails,
                                        &mut diagnostics,
                                    );
                                }
                            }
                        }
                        EnclosingCallable::None => {}
                    }
                }
            }
        }

        waves.push(report);
        wave_index += 1;
    }

    // Apply `Ok(...)` tail-expression wrappers, coalescing with any `.await`/`?` suffix
    // inserted at the exact same end offset so postfix operators stay inside `Ok(...)`.
    let mut seen_tails: HashSet<(FileId, usize, usize)> = HashSet::new();
    for (file_id, start, end) in ok_wrap_tails {
        if !seen_tails.insert((file_id, start, end)) {
            continue;
        }
        let edits = pending_edits.entry(file_id).or_default();
        edits.push(SpanEdit {
            start,
            end: start,
            replacement: String::from("Ok("),
            reason: String::from("wrap tail expression in Ok(...)"),
        });
        if let Some(existing) = edits
            .iter_mut()
            .find(|e| e.start == end && e.end == end && (e.replacement.starts_with('.') || e.replacement.starts_with('?')))
        {
            existing.replacement.push(')');
        } else {
            edits.push(SpanEdit {
                start: end,
                end,
                replacement: String::from(")"),
                reason: String::from("close Ok(...) wrapper"),
            });
        }
    }

    // Merge optional `regast`-style SSR rules into the same atomic edit batch.
    let ssr_edits = run_ssr_rules(session, &config.ssr_rules).map_err(WavefrontError::Ssr)?;
    for (file_id, edits) in ssr_edits {
        pending_edits.entry(file_id).or_default().extend(edits);
    }

    // Apply all collected edits back-to-front per file.
    let mut files = BTreeMap::new();
    for (file_id, edits) in pending_edits {
        let Some(path) = session.file_path(file_id) else {
            continue;
        };
        let original = file_text_cache
            .remove(&file_id)
            .unwrap_or_else(|| session.file_text(file_id));
        let (rewritten, applied) =
            apply_edits(&original, &edits).map_err(|err| WavefrontError::Edit {
                path: path.clone(),
                err,
            })?;
        if rewritten != original {
            files.insert(
                path.clone(),
                FileMigration {
                    path,
                    original,
                    rewritten,
                    edits: applied,
                },
            );
        }
    }

    Ok(MigrationPlan {
        files,
        diagnostics,
        waves,
        matched_anchors,
    })
}

fn build_workspace_scope(
    session: &WorkspaceSession,
    sema: &Semantics<'_, RootDatabase>,
) -> SearchScope {
    let mut files = Vec::new();
    for (file_id, _) in session.vfs.iter() {
        if session.is_workspace_file(file_id) {
            files.push(sema.attach_first_edition(file_id));
        }
    }
    SearchScope::files(&files)
}

fn apply_call_site_edits(
    file_id: FileId,
    call_node: &SyntaxNode,
    item: &WaveItem,
    config: &MigrationConfig,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
) -> bool {
    // Handle explicit anchor call rewrite first.
    if let Some(ref tpl) = item.call_rewrite {
        if tpl.contains("$args") {
            let args_text = extract_call_args_inner(call_node);
            let repl = render_rewrite_template(tpl, &args_text, config);
            let r = call_node.text_range();
            pending_edits.entry(file_id).or_default().push(SpanEdit {
                start: usize::from(r.start()),
                end: usize::from(r.end()),
                replacement: repl,
                reason: format!("rewrite call to {}", item.label),
            });
            return true;
        }
        // Callee-only rewrite (e.g. `std::env::current_dir` -> `ctx.current_dir`).
        if let Some(call) = ast::CallExpr::cast(call_node.clone()) {
            if let Some(callee) = call.expr() {
                let r = callee.syntax().text_range();
                pending_edits.entry(file_id).or_default().push(SpanEdit {
                    start: usize::from(r.start()),
                    end: usize::from(r.end()),
                    replacement: tpl.clone(),
                    reason: format!("rewrite callee {} -> {tpl}", item.label),
                });
            }
        }
        // If this anchor also carries `Async`, still append `.await` below.
        if item.colors.is_async && !is_already_awaited(call_node) {
            let pos = usize::from(call_node.text_range().end());
            pending_edits.entry(file_id).or_default().push(SpanEdit {
                start: pos,
                end: pos,
                replacement: String::from(".await"),
                reason: format!("await call to {}", item.label),
            });
        }
        return false;
    }

    // Standard propagated `Context` call-site edit: prepend `ctx` / `ctx, ` into arg list.
    if item.colors.needs_ctx {
        emit_ctx_arg_edit(file_id, call_node, &config.ctx_param, &item.label, pending_edits);
    }

    // Standard propagated `Async` + `Exit` suffix edit (combined when both apply so
    // two zero-length insertions at the same offset never conflict).
    let need_await = item.colors.is_async && !is_already_awaited(call_node);
    let need_try = item.colors.needs_exit && !is_already_tried(call_node);
    if need_await || need_try {
        let mut suffix = String::new();
        if need_await {
            suffix.push_str(".await");
        }
        if need_try {
            suffix.push('?');
        }
        let pos = usize::from(call_node.text_range().end());
        pending_edits.entry(file_id).or_default().push(SpanEdit {
            start: pos,
            end: pos,
            replacement: suffix,
            reason: format!("propagate [{}] at call to {}", item.colors.label(), item.label),
        });
    }

    false
}

fn emit_ctx_arg_edit(
    file_id: FileId,
    call_node: &SyntaxNode,
    ctx_param: &str,
    label: &str,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
) {
    let arg_list = ast::CallExpr::cast(call_node.clone())
        .and_then(|c| c.arg_list())
        .or_else(|| ast::MethodCallExpr::cast(call_node.clone()).and_then(|m| m.arg_list()));
    let Some(arg_list) = arg_list else {
        return;
    };
    let Some(lparen) = arg_list.l_paren_token() else {
        return;
    };
    let has_args = arg_list.args().next().is_some();
    let repl = if has_args {
        format!("{ctx_param}, ")
    } else {
        ctx_param.to_string()
    };
    let pos = usize::from(lparen.text_range().end());
    pending_edits.entry(file_id).or_default().push(SpanEdit {
        start: pos,
        end: pos,
        replacement: repl,
        reason: format!("pass `{ctx_param}` to {label}"),
    });
}

fn caller_fn_opt(sema: &Semantics<'_, RootDatabase>, ast_fn: &ast::Fn) -> Option<Function> {
    sema.to_def(ast_fn)
}

fn is_hir_result_type(db: &RootDatabase, func: Option<Function>) -> bool {
    let Some(f) = func else {
        return false;
    };
    f.ret_type(db)
        .as_adt()
        .map(|adt| adt.name(db).as_str() == "Result")
        .unwrap_or(false)
}

fn detect_existing_fn_colors(
    db: &RootDatabase,
    func: Option<Function>,
    ast_fn: &ast::Fn,
    config: &MigrationConfig,
) -> ColorSet {
    let is_async = ast_fn.async_token().is_some();
    let needs_ctx = ast_fn
        .param_list()
        .map(|pl| {
            pl.params().any(|p| {
                p.ty()
                    .map(|t| t.syntax().text().to_string().contains(&config.ctx_type))
                    .unwrap_or(false)
            })
        })
        .unwrap_or(false);
    let ret_text = ast_fn
        .ret_type()
        .and_then(|rt| rt.ty())
        .map(|t| t.syntax().text().to_string())
        .unwrap_or_default();
    let is_result = is_hir_result_type(db, func)
        || ret_text.contains("Result<")
        || ret_text.contains("::Result<");
    let needs_exit = is_result && ret_text.contains(&config.exit_type);

    ColorSet {
        is_async,
        needs_ctx,
        needs_exit,
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_fn_decl_edits(
    db: &RootDatabase,
    func: Option<Function>,
    file_id: FileId,
    path: &PathBuf,
    text: &str,
    ast_fn: &ast::Fn,
    fn_name: &str,
    newly_added: ColorSet,
    provenance: &[String],
    config: &MigrationConfig,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
    ok_wrap_tails: &mut Vec<(FileId, usize, usize)>,
    diagnostics: &mut Vec<Diagnostic>,
) {
    let is_main = fn_name == "main" && config.rewrite_main && is_top_level_main(ast_fn);

    if is_main && (newly_added.is_async || newly_added.needs_exit) {
        emit_main_wrapper_edit(file_id, ast_fn, newly_added.needs_exit, &config.exit_type, pending_edits);
        if newly_added.needs_exit {
            emit_exit_ret_type_edit(
                db,
                func,
                file_id,
                path,
                text,
                ast_fn,
                fn_name,
                provenance,
                config,
                pending_edits,
                ok_wrap_tails,
                diagnostics,
            );
        }
        return;
    }

    if newly_added.is_async && ast_fn.async_token().is_none() {
        if let Some(pos) = async_insertion_offset(ast_fn) {
            pending_edits.entry(file_id).or_default().push(SpanEdit {
                start: pos,
                end: pos,
                replacement: String::from("async "),
                reason: format!("colour fn `{fn_name}` async"),
            });
        }
    }

    if newly_added.needs_ctx {
        emit_ctx_param_edit(file_id, ast_fn, fn_name, config, pending_edits);
    }

    if newly_added.needs_exit {
        emit_exit_ret_type_edit(
            db,
            func,
            file_id,
            path,
            text,
            ast_fn,
            fn_name,
            provenance,
            config,
            pending_edits,
            ok_wrap_tails,
            diagnostics,
        );
    }
}

fn emit_ctx_param_edit(
    file_id: FileId,
    ast_fn: &ast::Fn,
    fn_name: &str,
    config: &MigrationConfig,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
) {
    let Some(param_list) = ast_fn.param_list() else {
        return;
    };
    let ctx_decl = format!("{}: &{}", config.ctx_param, config.ctx_type);
    if let Some(self_param) = param_list.self_param() {
        let pos = usize::from(self_param.syntax().text_range().end());
        pending_edits.entry(file_id).or_default().push(SpanEdit {
            start: pos,
            end: pos,
            replacement: format!(", {ctx_decl}"),
            reason: format!("add `{ctx_decl}` parameter to `{fn_name}`"),
        });
    } else if let Some(lparen) = param_list.l_paren_token() {
        let has_params = param_list.params().next().is_some();
        let repl = if has_params {
            format!("{ctx_decl}, ")
        } else {
            ctx_decl.clone()
        };
        let pos = usize::from(lparen.text_range().end());
        pending_edits.entry(file_id).or_default().push(SpanEdit {
            start: pos,
            end: pos,
            replacement: repl,
            reason: format!("add `{ctx_decl}` parameter to `{fn_name}`"),
        });
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_exit_ret_type_edit(
    db: &RootDatabase,
    func: Option<Function>,
    file_id: FileId,
    path: &PathBuf,
    text: &str,
    ast_fn: &ast::Fn,
    fn_name: &str,
    provenance: &[String],
    config: &MigrationConfig,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
    ok_wrap_tails: &mut Vec<(FileId, usize, usize)>,
    diagnostics: &mut Vec<Diagnostic>,
) {
    if let Some(ret_type) = ast_fn.ret_type() {
        if let Some(ty) = ret_type.ty() {
            let ty_str = ty.syntax().text().to_string();
            let is_result = is_hir_result_type(db, func)
                || ty_str.contains("Result<")
                || ty_str.contains("::Result<");
            if is_result {
                if !ty_str.contains(&config.exit_type) {
                    let (line, col) =
                        line_col(text, usize::from(ret_type.syntax().text_range().start()));
                    diagnostics.push(Diagnostic {
                        kind: BoundaryKind::ResultErrorConversionNote,
                        file: path.clone(),
                        line,
                        col,
                        symbol: fn_name.to_string(),
                        provenance: provenance.to_vec(),
                        message: format!(
                            "fn `{fn_name}` returns `{ty_str}`; ensure `From<{}>` conversion exists",
                            config.exit_type
                        ),
                    });
                }
                return;
            }
            let r = ty.syntax().text_range();
            pending_edits.entry(file_id).or_default().push(SpanEdit {
                start: usize::from(r.start()),
                end: usize::from(r.end()),
                replacement: format!("Result<{ty_str}, {}>", config.exit_type),
                reason: format!("wrap `{fn_name}` return type in Result<_, {}>", config.exit_type),
            });
            if let Some(tail) = ast_fn
                .body()
                .and_then(|b| b.stmt_list())
                .and_then(|s| s.tail_expr())
            {
                let tr = tail.syntax().text_range();
                ok_wrap_tails.push((file_id, usize::from(tr.start()), usize::from(tr.end())));
            }
            wrap_explicit_returns_in_ok(file_id, ast_fn, &config.exit_type, pending_edits);
        }
    } else if let Some(param_list) = ast_fn.param_list() {
        let pos = usize::from(param_list.syntax().text_range().end());
        pending_edits.entry(file_id).or_default().push(SpanEdit {
            start: pos,
            end: pos,
            replacement: format!(" -> Result<(), {}>", config.exit_type),
            reason: format!("add Result<(), {}> return type to `{fn_name}`", config.exit_type),
        });
        wrap_explicit_returns_in_ok(file_id, ast_fn, &config.exit_type, pending_edits);
        if let Some(body) = ast_fn.body() {
            if let Some(stmt_list) = body.stmt_list() {
                if let Some(rbrace) = stmt_list.r_curly_token() {
                    let pos = usize::from(rbrace.text_range().start());
                    pending_edits.entry(file_id).or_default().push(SpanEdit {
                        start: pos,
                        end: pos,
                        replacement: String::from("    Ok(())\n"),
                        reason: format!("return Ok(()) at end of `{fn_name}`"),
                    });
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn colour_plain_fn(
    db: &RootDatabase,
    file_id: FileId,
    path: &PathBuf,
    text: &str,
    ast_fn: &ast::Fn,
    func: Function,
    fn_name: &str,
    incoming_colors: ColorSet,
    provenance: &[String],
    config: &MigrationConfig,
    coloured_decls: &mut HashMap<Function, ColorSet>,
    expanded_colors: &mut HashMap<ResolvedAnchorTarget, ColorSet>,
    frontier: &mut VecDeque<WaveItem>,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
    ok_wrap_tails: &mut Vec<(FileId, usize, usize)>,
    diagnostics: &mut Vec<Diagnostic>,
) {
    let prev_decl = coloured_decls.get(&func).copied().unwrap_or_default();
    let decl_add = incoming_colors.difference(prev_decl);
    if !decl_add.is_empty() {
        coloured_decls.insert(func, prev_decl.union(decl_add));
        emit_fn_decl_edits(
            db,
            Some(func),
            file_id,
            path,
            text,
            ast_fn,
            fn_name,
            decl_add,
            provenance,
            config,
            pending_edits,
            ok_wrap_tails,
            diagnostics,
        );
    }

    let target = ResolvedAnchorTarget::Function(func);
    let prev_exp = expanded_colors.get(&target).copied().unwrap_or_default();
    let exp_add = incoming_colors.difference(prev_exp);
    if !exp_add.is_empty() {
        expanded_colors.insert(target, prev_exp.union(exp_add));
        frontier.push_back(WaveItem {
            target,
            colors: exp_add,
            call_rewrite: None,
            label: fn_name.to_string(),
            provenance: provenance.to_vec(),
        });
    }
}

#[allow(clippy::too_many_arguments)]
fn escalate_trait_method(
    session: &WorkspaceSession,
    sema: &Semantics<'_, RootDatabase>,
    tr: Trait,
    trait_fn: Function,
    incoming_colors: ColorSet,
    provenance: &[String],
    config: &MigrationConfig,
    escalated_trait_colors: &mut HashMap<Function, ColorSet>,
    coloured_decls: &mut HashMap<Function, ColorSet>,
    expanded_colors: &mut HashMap<ResolvedAnchorTarget, ColorSet>,
    frontier: &mut VecDeque<WaveItem>,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
    ok_wrap_tails: &mut Vec<(FileId, usize, usize)>,
    diagnostics: &mut Vec<Diagnostic>,
    file_text_cache: &mut HashMap<FileId, String>,
) -> usize {
    let prev_esc = escalated_trait_colors
        .get(&trait_fn)
        .copied()
        .unwrap_or_default();
    let esc_add = incoming_colors.difference(prev_esc);
    if esc_add.is_empty() {
        return 0;
    }
    escalated_trait_colors.insert(trait_fn, prev_esc.union(esc_add));

    let db = &session.db;
    let tr_name = tr.name(db).as_str().to_string();
    let method_name = trait_fn.name(db).as_str().to_string();
    let target_trait_name = config.trait_migration_map.get(&tr_name).cloned();

    // 1. Colour the trait method declaration itself (if workspace-owned).
    if let Some(src) = trait_fn.source(db) {
        let fid = src.file_id.original_file(db).file_id(db);
        if session.is_workspace_file(fid) {
            let prev_decl = coloured_decls.get(&trait_fn).copied().unwrap_or_default();
            let decl_add = esc_add.difference(prev_decl);
            if !decl_add.is_empty() {
                coloured_decls.insert(trait_fn, prev_decl.union(decl_add));
                let path = session.file_path(fid).unwrap_or_default();
                let text = file_text_cache
                    .entry(fid)
                    .or_insert_with(|| session.file_text(fid))
                    .clone();
                emit_fn_decl_edits(
                    db,
                    Some(trait_fn),
                    fid,
                    &path,
                    &text,
                    &src.value,
                    &format!("{tr_name}::{method_name}"),
                    decl_add,
                    provenance,
                    config,
                    pending_edits,
                    ok_wrap_tails,
                    diagnostics,
                );
            }
        }
    }

    let trait_target = ResolvedAnchorTarget::Function(trait_fn);
    let prev_exp = expanded_colors.get(&trait_target).copied().unwrap_or_default();
    let exp_add = esc_add.difference(prev_exp);
    if !exp_add.is_empty() {
        expanded_colors.insert(trait_target, prev_exp.union(exp_add));
        frontier.push_back(WaveItem {
            target: trait_target,
            colors: exp_add,
            call_rewrite: None,
            label: format!("{tr_name}::{method_name}"),
            provenance: provenance.to_vec(),
        });
    }

    // 2. Jump through the trait to find EVERY implementor in the workspace and colour/migrate
    //    the corresponding method on each `impl Trait for T`.
    let mut migrated_count = 0usize;
    for imp in hir::Impl::all_for_trait(db, tr) {
        for item in imp.items(db) {
            let hir::AssocItem::Function(impl_fn) = item else {
                continue;
            };
            if impl_fn.name(db).as_str() != method_name {
                continue;
            }
            if let Some(src) = impl_fn.source(db) {
                let fid = src.file_id.original_file(db).file_id(db);
                if session.is_workspace_file(fid) {
                    let prev_decl = coloured_decls.get(&impl_fn).copied().unwrap_or_default();
                    let decl_add = esc_add.difference(prev_decl);
                    if !decl_add.is_empty() {
                        coloured_decls.insert(impl_fn, prev_decl.union(decl_add));
                        let path = session.file_path(fid).unwrap_or_default();
                        let text = file_text_cache
                            .entry(fid)
                            .or_insert_with(|| session.file_text(fid))
                            .clone();
                        emit_fn_decl_edits(
                            db,
                            Some(impl_fn),
                            fid,
                            &path,
                            &text,
                            &src.value,
                            &method_name,
                            decl_add,
                            provenance,
                            config,
                            pending_edits,
                            ok_wrap_tails,
                            diagnostics,
                        );
                        migrated_count += 1;
                    }
                }
            }

            if let Some(ref new_tr) = target_trait_name {
                if let Some(imp_src) = imp.source(db) {
                    let fid = imp_src.file_id.original_file(db).file_id(db);
                    if session.is_workspace_file(fid) {
                        if let Some(trait_ty) = imp_src.value.trait_() {
                            let all_items_count = imp.items(db).len();
                            if all_items_count == 1 {
                                let r = trait_ty.syntax().text_range();
                                pending_edits.entry(fid).or_default().push(SpanEdit {
                                    start: usize::from(r.start()),
                                    end: usize::from(r.end()),
                                    replacement: new_tr.clone(),
                                    reason: format!("migrate impl trait `{tr_name}` -> `{new_tr}`"),
                                });
                            } else if let Some(path) = session.file_path(fid) {
                                let text = file_text_cache
                                    .entry(fid)
                                    .or_insert_with(|| session.file_text(fid));
                                let (line, col) = line_col(
                                    text,
                                    usize::from(trait_ty.syntax().text_range().start()),
                                );
                                diagnostics.push(Diagnostic {
                                    kind: BoundaryKind::TraitBoundMigrationNote,
                                    file: path,
                                    line,
                                    col,
                                    symbol: format!("impl {tr_name}"),
                                    provenance: provenance.to_vec(),
                                    message: format!(
                                        "impl `{tr_name}` has {all_items_count} methods; move `{method_name}` into `impl {new_tr}`"
                                    ),
                                });
                            }
                        }
                    }
                }
            }

            let impl_target = ResolvedAnchorTarget::Function(impl_fn);
            let prev_exp = expanded_colors.get(&impl_target).copied().unwrap_or_default();
            let exp_add = esc_add.difference(prev_exp);
            if !exp_add.is_empty() {
                expanded_colors.insert(impl_target, prev_exp.union(exp_add));
                frontier.push_back(WaveItem {
                    target: impl_target,
                    colors: exp_add,
                    call_rewrite: None,
                    label: format!("<impl {tr_name}>::{method_name}"),
                    provenance: provenance.to_vec(),
                });
            }
        }
    }

    // 3. Surface generic-bound / `dyn` references when renaming a trait.
    if let Some(ref new_tr) = target_trait_name {
        let workspace_scope = build_workspace_scope(session, sema);
        let tr_usages = Definition::Trait(tr)
            .usages(sema)
            .in_scope(&workspace_scope)
            .all();
        for (file_id, refs) in tr_usages.references {
            let fid = file_id.file_id(db);
            if !session.is_workspace_file(fid) {
                continue;
            }
            let Some(path) = session.file_path(fid) else {
                continue;
            };
            let text = file_text_cache
                .entry(fid)
                .or_insert_with(|| session.file_text(fid));
            for fref in refs {
                let (line, col) = line_col(text, usize::from(fref.range.start()));
                diagnostics.push(Diagnostic {
                    kind: BoundaryKind::TraitBoundMigrationNote,
                    file: path.clone(),
                    line,
                    col,
                    symbol: tr_name.clone(),
                    provenance: provenance.to_vec(),
                    message: format!(
                        "trait `{tr_name}` reference may need bound update to `{new_tr}` for escalated method `{method_name}`"
                    ),
                });
            }
        }
    }

    migrated_count
}

fn find_trait_method(db: &RootDatabase, tr: Trait, name: &str) -> Option<Function> {
    for item in tr.items(db) {
        if let hir::AssocItem::Function(f) = item {
            if f.name(db).as_str() == name {
                return Some(f);
            }
        }
    }
    None
}

fn find_enclosing_macro_call(node: &SyntaxNode) -> Option<SyntaxNode> {
    for anc in node.ancestors() {
        if anc.kind() == SyntaxKind::MACRO_CALL {
            if let Some(mc) = ast::MacroCall::cast(anc.clone()) {
                if let Some(path) = mc.path() {
                    if path.syntax().text_range().contains_range(node.text_range()) {
                        return Some(anc);
                    }
                }
            }
        }
        if anc.kind() == SyntaxKind::TOKEN_TREE || anc.kind() == SyntaxKind::FN {
            return None;
        }
    }
    None
}

fn extract_call_args_inner(call_node: &SyntaxNode) -> String {
    let arg_list = ast::CallExpr::cast(call_node.clone())
        .and_then(|c| c.arg_list())
        .or_else(|| ast::MethodCallExpr::cast(call_node.clone()).and_then(|m| m.arg_list()));
    let Some(arg_list) = arg_list else {
        return String::new();
    };
    let raw = arg_list.syntax().text().to_string();
    let trimmed = raw.trim();
    if trimmed.len() >= 2 {
        trimmed[1..trimmed.len() - 1].trim().to_string()
    } else {
        String::new()
    }
}

fn render_rewrite_template(tpl: &str, args: &str, config: &MigrationConfig) -> String {
    tpl.replace("$args", args)
        .replace("$CtxType", &config.ctx_type)
        .replace("$ExitType", &config.exit_type)
}

/// Wraps explicit early `return expr;` and bare `return;` statements belonging to
/// `ast_fn` (skipping nested functions, closures, and async blocks, and leaving
/// `return Err(<ExitType>(...))` untouched).
fn wrap_explicit_returns_in_ok(
    file_id: FileId,
    ast_fn: &ast::Fn,
    exit_type: &str,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
) {
    let Some(body) = ast_fn.body() else {
        return;
    };
    let mut stack = vec![body.syntax().clone()];
    while let Some(node) = stack.pop() {
        if node.text_range() != body.syntax().text_range()
            && matches!(
                node.kind(),
                SyntaxKind::FN | SyntaxKind::CLOSURE_EXPR
            )
        {
            continue;
        }
        if let Some(ret_expr) = ast::ReturnExpr::cast(node.clone()) {
            if let Some(expr) = ret_expr.expr() {
                let expr_text = expr.syntax().text().to_string();
                if !expr_text.starts_with("Err(") || !expr_text.contains(exit_type) {
                    let r = expr.syntax().text_range();
                    pending_edits.entry(file_id).or_default().push(SpanEdit {
                        start: usize::from(r.start()),
                        end: usize::from(r.start()),
                        replacement: String::from("Ok("),
                        reason: String::from("wrap early return expression in Ok(...)"),
                    });
                    pending_edits.entry(file_id).or_default().push(SpanEdit {
                        start: usize::from(r.end()),
                        end: usize::from(r.end()),
                        replacement: String::from(")"),
                        reason: String::from("close Ok(...) wrapper on early return"),
                    });
                }
            } else if let Some(ret_tok) = ret_expr.return_token() {
                let pos = usize::from(ret_tok.text_range().end());
                pending_edits.entry(file_id).or_default().push(SpanEdit {
                    start: pos,
                    end: pos,
                    replacement: String::from(" Ok(())"),
                    reason: String::from("wrap bare return in Ok(())"),
                });
            }
            continue;
        }
        for child in node.children() {
            stack.push(child);
        }
    }
}

fn find_tt_call_parens(
    token: &ra_ap_syntax::SyntaxToken,
) -> Option<(ra_ap_syntax::SyntaxToken, ra_ap_syntax::SyntaxToken)> {
    let mut cur = token.next_token();
    let mut lparen = None;
    while let Some(tok) = cur {
        match tok.kind() {
            SyntaxKind::WHITESPACE | SyntaxKind::COMMENT => cur = tok.next_token(),
            SyntaxKind::L_PAREN => {
                lparen = Some(tok);
                break;
            }
            _ => return None,
        }
    }
    let lp = lparen?;
    let mut depth = 1usize;
    let mut scan = lp.next_token();
    while let Some(tok) = scan {
        match tok.kind() {
            SyntaxKind::L_PAREN => depth += 1,
            SyntaxKind::R_PAREN => {
                depth -= 1;
                if depth == 0 {
                    return Some((lp, tok));
                }
            }
            _ => {}
        }
        scan = tok.next_token();
    }
    None
}

fn tt_call_has_args(lparen: &ra_ap_syntax::SyntaxToken) -> bool {
    let mut cur = lparen.next_token();
    while let Some(tok) = cur {
        match tok.kind() {
            SyntaxKind::WHITESPACE | SyntaxKind::COMMENT => cur = tok.next_token(),
            SyntaxKind::R_PAREN => return false,
            _ => return true,
        }
    }
    false
}

/// Finds the `CallExpr` or `MethodCallExpr` that directly invokes `node`.
fn find_enclosing_call(node: &SyntaxNode) -> Option<SyntaxNode> {
    for anc in node.ancestors() {
        match anc.kind() {
            SyntaxKind::METHOD_CALL_EXPR => {
                if let Some(mc) = ast::MethodCallExpr::cast(anc.clone()) {
                    if let Some(name_ref) = mc.name_ref() {
                        if name_ref.syntax().text_range().contains_range(node.text_range()) {
                            return Some(anc);
                        }
                    }
                }
            }
            SyntaxKind::CALL_EXPR => {
                if let Some(call) = ast::CallExpr::cast(anc.clone()) {
                    if let Some(callee) = call.expr() {
                        if callee.syntax().text_range().contains_range(node.text_range()) {
                            return Some(anc);
                        }
                    }
                }
            }
            SyntaxKind::ARG_LIST | SyntaxKind::BLOCK_EXPR | SyntaxKind::FN => return None,
            _ => {}
        }
    }
    None
}

fn is_already_awaited(call_node: &SyntaxNode) -> bool {
    call_node
        .parent()
        .map(|p| p.kind() == SyntaxKind::AWAIT_EXPR)
        .unwrap_or(false)
}

fn is_already_tried(call_node: &SyntaxNode) -> bool {
    let mut cur = call_node.clone();
    if let Some(parent) = cur.parent() {
        if parent.kind() == SyntaxKind::AWAIT_EXPR {
            cur = parent;
        }
    }
    cur.parent()
        .map(|p| p.kind() == SyntaxKind::TRY_EXPR)
        .unwrap_or(false)
}

fn detect_exit_interceptor(site_node: &SyntaxNode) -> Option<String> {
    for anc in site_node.ancestors().skip(1) {
        match anc.kind() {
            SyntaxKind::AWAIT_EXPR => continue,
            SyntaxKind::MATCH_EXPR => return Some(String::from("match")),
            SyntaxKind::IF_EXPR => {
                if let Some(if_expr) = ast::IfExpr::cast(anc) {
                    if if_expr
                        .condition()
                        .map(|c| c.syntax().text_range().contains_range(site_node.text_range()))
                        .unwrap_or(false)
                    {
                        return Some(String::from("if let"));
                    }
                }
                return None;
            }
            SyntaxKind::METHOD_CALL_EXPR => {
                if let Some(mc) = ast::MethodCallExpr::cast(anc) {
                    if let Some(name) = mc.name_ref() {
                        let m = name.text().to_string();
                        if matches!(
                            m.as_str(),
                            "unwrap_or"
                                | "unwrap_or_else"
                                | "unwrap_or_default"
                                | "map_err"
                                | "or_else"
                                | "or"
                                | "ok"
                                | "is_err"
                        ) {
                            return Some(format!(".{m}()"));
                        }
                    }
                }
            }
            SyntaxKind::STMT_LIST | SyntaxKind::LET_STMT | SyntaxKind::FN => return None,
            _ => {}
        }
    }
    None
}

enum EnclosingCallable {
    Fn(ast::Fn),
    Closure(ast::ClosureExpr),
    ConstOrStatic(SyntaxNode),
    None,
}

fn find_enclosing_callable(node: &SyntaxNode) -> EnclosingCallable {
    for anc in node.ancestors().skip(1) {
        if let Some(closure) = ast::ClosureExpr::cast(anc.clone()) {
            return EnclosingCallable::Closure(closure);
        }
        if let Some(func) = ast::Fn::cast(anc.clone()) {
            return EnclosingCallable::Fn(func);
        }
        if anc.kind() == SyntaxKind::CONST || anc.kind() == SyntaxKind::STATIC {
            return EnclosingCallable::ConstOrStatic(anc);
        }
    }
    EnclosingCallable::None
}

fn async_insertion_offset(ast_fn: &ast::Fn) -> Option<usize> {
    if let Some(unsafe_tok) = ast_fn.unsafe_token() {
        return Some(usize::from(unsafe_tok.text_range().start()));
    }
    ast_fn
        .fn_token()
        .map(|tok| usize::from(tok.text_range().start()))
}

fn is_top_level_main(ast_fn: &ast::Fn) -> bool {
    ast_fn.visibility().is_none()
        && ast_fn
            .syntax()
            .parent()
            .map(|p| p.kind() == SyntaxKind::SOURCE_FILE)
            .unwrap_or(false)
}

fn emit_main_wrapper_edit(
    file_id: FileId,
    ast_fn: &ast::Fn,
    with_exit: bool,
    exit_type: &str,
    pending_edits: &mut BTreeMap<FileId, Vec<SpanEdit>>,
) {
    let Some(fn_tok) = ast_fn.fn_token() else {
        return;
    };
    let Some(name) = ast_fn.name() else {
        return;
    };
    let start = usize::from(fn_tok.text_range().start());
    let end = usize::from(name.syntax().text_range().end());
    let replacement = if with_exit {
        format!(
            "fn main() {{\n    std::spawn!(async {{\n        let _ = async_main().await;\n    }});\n}}\n\nasync fn async_main"
        )
    } else {
        String::from("fn main() {\n    std::spawn!(async_main());\n}\n\nasync fn async_main")
    };
    let reason = if with_exit {
        format!("wrap `fn main()` with `std::spawn!` handling `{exit_type}`")
    } else {
        String::from("wrap `fn main()` with `std::spawn!(async_main())`")
    };
    pending_edits.entry(file_id).or_default().push(SpanEdit {
        start,
        end,
        replacement,
        reason,
    });
}
