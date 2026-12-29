//! End-to-end integration tests for `rustast` using real temporary Cargo workspaces
//! loaded through `ra_ap_load_cargo`.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rustast::anchors::{AnchorSpec, ColorSet};
use rustast::edit::{EditError, SpanEdit, apply_edits, line_col};
use rustast::ssr::PatternRule;
use rustast::wavefront::{BoundaryKind, MigrationConfig, run_wavefront};
use rustast::workspace::{LoadOptions, WorkspaceSession};

static COUNTER: AtomicU64 = AtomicU64::new(1);

struct TempCrate {
    dir: PathBuf,
}

impl TempCrate {
    fn new(name: &str, files: &[(&str, &str)]) -> Self {
        let id = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "rustast_test_{name}_{}_{id}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp crate dir");

        let cargo_toml = format!(
            "[package]\nname = \"{name}\"\nversion = \"0.1.0\"\nedition = \"2021\"\n"
        );
        std::fs::write(dir.join("Cargo.toml"), cargo_toml).expect("write Cargo.toml");

        for (rel, content) in files {
            let full = dir.join(rel);
            if let Some(parent) = full.parent() {
                std::fs::create_dir_all(parent).expect("create parent dir");
            }
            std::fs::write(&full, content).expect("write source file");
        }

        Self { dir }
    }

    fn manifest(&self) -> PathBuf {
        self.dir.join("Cargo.toml")
    }

    fn file(&self, rel: &str) -> PathBuf {
        let p = std::fs::canonicalize(self.dir.join(rel)).expect("canonicalize file");
        #[cfg(windows)]
        {
            let s = p.to_string_lossy();
            if let Some(stripped) = s.strip_prefix(r"\\?\") {
                return PathBuf::from(stripped);
            }
        }
        p
    }
}

impl Drop for TempCrate {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn load_no_sysroot(manifest: &Path) -> WorkspaceSession {
    WorkspaceSession::load(
        manifest,
        &LoadOptions {
            load_sysroot: false,
            load_proc_macros: false,
            load_out_dirs_from_check: false,
        },
    )
    .expect("load workspace")
}

#[test]
fn test_edit_dedup_overlap_and_line_col() {
    let src = "fn a() {\n    foo();\n}\n";
    let edits = vec![
        SpanEdit {
            start: 0,
            end: 0,
            replacement: "async ".into(),
            reason: "dup1".into(),
        },
        SpanEdit {
            start: 0,
            end: 0,
            replacement: "async ".into(),
            reason: "dup2".into(),
        },
        SpanEdit {
            start: 18,
            end: 18,
            replacement: ".await".into(),
            reason: "await".into(),
        },
    ];
    let (out, applied) = apply_edits(src, &edits).expect("apply");
    assert_eq!(applied.len(), 2);
    assert_eq!(out, "async fn a() {\n    foo().await;\n}\n");
    assert_eq!(line_col(src, 13), (2, 5));

    let conflict = vec![
        SpanEdit {
            start: 0,
            end: 2,
            replacement: "x".into(),
            reason: "a".into(),
        },
        SpanEdit {
            start: 1,
            end: 3,
            replacement: "y".into(),
            reason: "b".into(),
        },
    ];
    assert!(matches!(apply_edits(src, &conflict), Err(EditError::Overlap { .. })));
}

#[test]
fn test_wavefront_propagation_and_natural_async_stop() {
    let tc = TempCrate::new(
        "wave_demo",
        &[(
            "src/main.rs",
            r#"
pub fn sync_read() -> usize {
    42
}

pub fn pure_add(a: usize, b: usize) -> usize {
    a + b
}

pub fn load_config() -> usize {
    sync_read()
}

pub async fn already_async_entry() -> usize {
    load_config()
}

pub fn caller_of_already_async() {
    let _ = already_async_entry();
}

pub fn run_app() -> usize {
    pure_add(load_config(), 1)
}

fn main() {
    let _ = run_app();
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![AnchorSpec::new("wave_demo::sync_read")],
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    assert_eq!(plan.matched_anchors, vec!["wave_demo::sync_read"]);

    let main_path = tc.file("src/main.rs");
    let mig = plan.files.get(&main_path).expect("src/main.rs modified");
    let out = &mig.rewritten;

    assert!(out.contains("pub fn pure_add(a: usize, b: usize) -> usize"), "{out}");
    assert!(out.contains("pub async fn load_config() -> usize"), "{out}");
    assert!(out.contains("sync_read().await"), "{out}");
    assert!(out.contains("pub async fn run_app() -> usize"), "{out}");
    assert!(out.contains("pure_add(load_config().await, 1)"), "{out}");
    assert!(out.contains("pub async fn already_async_entry() -> usize {\n    load_config().await\n}"), "{out}");
    assert!(out.contains("pub fn caller_of_already_async()"), "{out}");
    assert!(!out.contains("async async"), "{out}");
    assert!(out.contains("std::spawn!(async_main());"), "{out}");
    assert!(out.contains("async fn async_main()"), "{out}");
    assert!(out.contains("run_app().await"), "{out}");
}

#[test]
fn test_per_method_trait_escalation_migrates_all_implementors() {
    let tc = TempCrate::new(
        "trait_demo",
        &[(
            "src/lib.rs",
            r#"
pub fn sync_io() -> usize {
    7
}

pub trait Source {
    fn read_bytes(&self) -> usize;
    fn pure_tag(&self) -> usize;
}

pub struct FileSource;
impl Source for FileSource {
    fn read_bytes(&self) -> usize {
        sync_io()
    }
    fn pure_tag(&self) -> usize {
        1
    }
}

pub struct MemSource;
impl Source for MemSource {
    fn read_bytes(&self) -> usize {
        99
    }
    fn pure_tag(&self) -> usize {
        2
    }
}

pub fn consume<S: Source>(s: &S) -> usize {
    s.read_bytes()
}

pub fn inspect_tag<S: Source>(s: &S) -> usize {
    s.pure_tag()
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![AnchorSpec::new("trait_demo::sync_io")],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    assert!(out.contains("async fn read_bytes(&self) -> usize;"), "{out}");
    assert!(out.contains("fn pure_tag(&self) -> usize;"), "{out}");
    assert!(!out.contains("async fn pure_tag"), "{out}");

    let async_impl_count = out.matches("async fn read_bytes(&self) -> usize {").count();
    assert_eq!(async_impl_count, 2, "expected both impls migrated:\n{out}");

    assert!(out.contains("pub async fn consume<S: Source>(s: &S) -> usize"), "{out}");
    assert!(out.contains("s.read_bytes().await"), "{out}");
    assert!(out.contains("pub fn inspect_tag<S: Source>(s: &S) -> usize"), "{out}");
    assert!(!out.contains("s.pure_tag().await"), "{out}");
}

#[test]
fn test_boundary_diagnostics_and_ssr_rules() {
    let tc = TempCrate::new(
        "boundary_demo",
        &[(
            "src/lib.rs",
            r#"
pub fn sync_io() -> usize {
    1
}

pub fn legacy_exit(code: i32) -> i32 {
    code
}

pub extern "C" fn ffi_entry() -> usize {
    sync_io()
}

pub fn closure_caller() {
    let f = || sync_io();
    let _ = f();
}

pub fn exit_caller() -> i32 {
    legacy_exit(0)
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![AnchorSpec::new("boundary_demo::sync_io")],
        ssr_rules: vec![PatternRule::parse("legacy_exit($c) ==>> return $c").expect("parse ssr")],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");

    assert!(
        plan.diagnostics.iter().any(|d| d.kind == BoundaryKind::ExternAbiFn),
        "expected ExternAbiFn diagnostic, got: {:?}",
        plan.diagnostics
    );
    assert!(
        plan.diagnostics.iter().any(|d| d.kind == BoundaryKind::SyncClosure),
        "expected SyncClosure diagnostic, got: {:?}",
        plan.diagnostics
    );

    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;
    assert!(out.contains("return 0"), "expected SSR rewrite:\n{out}");
}

#[test]
fn test_context_and_macro_stdio_propagation() {
    let tc = TempCrate::new(
        "ctx_demo",
        &[(
            "src/lib.rs",
            r#"
pub struct CoreutilCtx;

#[macro_export]
macro_rules! fake_println {
    ($fmt:literal, $e:expr) => { let _ = ($fmt, $e); };
}

pub fn ambient_cwd() -> &'static str {
    "/"
}

pub fn read_cwd() -> &'static str {
    ambient_cwd()
}

pub fn already_ctx(ctx: &CoreutilCtx) -> &'static str {
    let _ = ctx;
    read_cwd()
}

pub fn log_cwd() {
    fake_println!("{}", read_cwd());
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("ctx_demo::ambient_cwd")
                .with_colors(ColorSet::CONTEXT)
                .with_call_rewrite("ctx.current_dir"),
            AnchorSpec::macro_anchor("ctx_demo::fake_println", ColorSet::ASYNC_CONTEXT)
                .with_call_rewrite("ctx.println(format_args!($args)).await"),
        ],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    // Anchor callee rewritten to `ctx.current_dir`.
    assert!(out.contains("ctx.current_dir()"), "{out}");
    // Caller gets `ctx: &CoreutilCtx` parameter.
    assert!(out.contains("pub fn read_cwd(ctx: &CoreutilCtx) -> &'static str"), "{out}");
    // Already-ctx caller gets `ctx` arg passed, no duplicate param.
    assert!(out.contains("pub fn already_ctx(ctx: &CoreutilCtx) -> &'static str"), "{out}");
    assert!(out.contains("read_cwd(ctx)"), "{out}");
    // Macro stdio site rewritten and escalates caller to `async` + `ctx: &CoreutilCtx`.
    assert!(out.contains("pub async fn log_cwd(ctx: &CoreutilCtx)"), "{out}");
    assert!(out.contains("ctx.println(format_args!(\"{}\", read_cwd(ctx))).await"), "{out}");
}

#[test]
fn test_typed_exit_propagation_and_intercept_diagnostic() {
    let tc = TempCrate::new(
        "exit_demo",
        &[(
            "src/lib.rs",
            r#"
pub struct CoreutilExit(pub i32);

pub fn fake_exit(_code: i32) -> ! {
    loop {}
}

pub fn leaf(code: i32) -> usize {
    if code != 0 {
        fake_exit(code);
    }
    42
}

pub fn mid(code: i32) -> usize {
    leaf(code)
}

pub fn bad_swallow(code: i32) -> usize {
    match leaf(code) {
        x => x,
    }
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("exit_demo::fake_exit")
                .with_colors(ColorSet::EXIT)
                .with_call_rewrite("return Err($ExitType($args).into())"),
        ],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    // Anchor call rewritten to typed Result exit return.
    assert!(out.contains("return Err(CoreutilExit(code).into())"), "{out}");
    // Return types wrapped in Result<usize, CoreutilExit> with Ok(...) tails and `?`.
    assert!(out.contains("pub fn leaf(code: i32) -> Result<usize, CoreutilExit>"), "{out}");
    assert!(out.contains("Ok(42)"), "{out}");
    assert!(out.contains("pub fn mid(code: i32) -> Result<usize, CoreutilExit>"), "{out}");
    assert!(out.contains("Ok(leaf(code)?)"), "{out}");

    // Match wrapper around an Exit-propagating call is flagged.
    assert!(
        plan.diagnostics.iter().any(|d| d.kind == BoundaryKind::ExitIntercepted),
        "expected ExitIntercepted diagnostic, got: {:?}",
        plan.diagnostics
    );
}

#[test]
fn test_early_return_wrapping_and_zero_arg_macro() {
    let tc = TempCrate::new(
        "early_ret_demo",
        &[(
            "src/lib.rs",
            r#"
pub struct CoreutilCtx;
pub struct CoreutilExit(pub i32);

#[macro_export]
macro_rules! fake_println {
    () => {};
    ($fmt:literal, $e:expr) => { let _ = ($fmt, $e); };
}

pub fn fake_exit(_code: i32) -> ! {
    loop {}
}

pub fn with_early_return(code: i32) -> usize {
    if code == 1 {
        return 7;
    }
    if code != 0 {
        fake_exit(code);
    }
    42
}

pub fn with_blank_println() {
    fake_println!();
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("early_ret_demo::fake_exit")
                .with_colors(ColorSet::EXIT)
                .with_call_rewrite("return Err($ExitType($args).into())"),
            AnchorSpec::macro_anchor("early_ret_demo::fake_println", ColorSet::ASYNC_CONTEXT)
                .with_call_rewrite("ctx.println(format_args!($args)).await"),
        ],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    assert!(out.contains("return Ok(7);"), "expected early return wrapped:\n{out}");
    assert!(out.contains("Ok(42)"), "expected tail wrapped:\n{out}");
    assert!(out.contains("return Err(CoreutilExit(code).into())"), "{out}");
    assert!(
        out.contains("ctx.println(format_args!(\"\")).await"),
        "expected zero-arg macro to emit format_args!(\"\"):\n{out}"
    );
}

#[test]
fn test_hir_result_alias_detection_and_main_exit_wrapping() {
    let tc = TempCrate::new(
        "alias_main_demo",
        &[(
            "src/main.rs",
            r#"
pub struct CoreutilExit(pub i32);
pub struct MyErr;
pub enum Result<T, E> { Ok(T), Err(E) }
pub type UResult<T> = Result<T, MyErr>;

pub fn fake_exit(_code: i32) -> ! {
    loop {}
}

pub fn returns_alias(code: i32) -> UResult<usize> {
    if code != 0 {
        fake_exit(code);
    }
    Ok(1)
}

fn main() {
    fake_exit(0);
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("alias_main_demo::fake_exit")
                .with_colors(ColorSet::EXIT)
                .with_call_rewrite("return Err($ExitType($args).into())"),
        ],
        rewrite_main: true,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let main_path = tc.file("src/main.rs");
    let out = &plan.files.get(&main_path).expect("src/main.rs modified").rewritten;

    // `main()` reaching Exit must wrap `async_main()` with `Result<(), CoreutilExit>`.
    assert!(out.contains("let _ = async_main().await;"), "{out}");
    assert!(out.contains("async fn async_main() -> Result<(), CoreutilExit>"), "{out}");
    assert!(out.contains("Ok(())"), "{out}");

    // `UResult<usize>` must NOT be double-wrapped as `Result<UResult<usize>, CoreutilExit>`.
    assert!(
        !out.contains("Result<UResult<usize>"),
        "must not double-wrap Result alias:\n{out}"
    );
}

#[test]
fn test_sync_closure_not_mutated_and_main_combines_async_ctx() {
    let tc = TempCrate::new(
        "closure_main_demo",
        &[(
            "src/main.rs",
            r#"pub struct CoreutilCtx;
impl CoreutilCtx {
    pub fn default() -> Self { Self }
    pub fn current_dir(&self) -> usize { 1 }
}

pub fn fake_io() -> usize { 42 }
pub fn fake_cwd() -> usize { 0 }

fn leaf() -> usize {
    fake_io() + fake_cwd()
}

fn call_in_closure(xs: &[usize]) -> usize {
    let _ = xs.iter().map(|_| leaf());
    leaf()
}

fn main() {
    let _ = call_in_closure(&[1]);
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("closure_main_demo::fake_io"),
            AnchorSpec::new("closure_main_demo::fake_cwd")
                .with_colors(ColorSet::CONTEXT)
                .with_call_rewrite("ctx.current_dir"),
        ],
        rewrite_main: true,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let main_path = tc.file("src/main.rs");
    let out = &plan.files.get(&main_path).expect("src/main.rs modified").rewritten;

    // The sync closure must remain unmutated (no invalid `.await` or `ctx` inside `|_| leaf()`).
    assert!(
        out.contains(".map(|_| leaf())"),
        "sync closure should not be mutated with .await/ctx:\n{out}"
    );
    assert!(
        plan.diagnostics.iter().any(|d| d.kind == BoundaryKind::SyncClosure),
        "expected SyncClosure diagnostic"
    );

    // `main()` received both Async and Context across waves; wrapper must construct `ctx` and pass `&ctx`.
    assert!(out.contains("let ctx = CoreutilCtx::default();"), "{out}");
    assert!(out.contains("async_main(&ctx).await;"), "{out}");
    assert!(out.contains("async fn async_main(ctx: &CoreutilCtx)"), "{out}");
}

#[test]
fn test_macro_generated_trait_impl_and_token_tree_path_rewrite() {
    let tc = TempCrate::new(
        "macro_impl_demo",
        &[(
            "src/lib.rs",
            r#"//! Doc comment on line 1 must never be corrupted by macro-generated impls.
pub struct CoreutilCtx;
impl CoreutilCtx {
    pub fn stdout(&self) -> usize { 0 }
}

pub mod fake_io {
    pub fn stdout() -> usize { 0 }
}

macro_rules! eat_expr {
    ($e:expr) => { let _ = $e; };
}

pub trait Work {
    fn work(&self) -> usize;
}

pub struct A;
pub struct B;

macro_rules! impl_work {
    ($t:ty) => {
        impl Work for $t {
            fn work(&self) -> usize { 1 }
        }
    };
}

impl_work!(A);

impl Work for B {
    fn work(&self) -> usize {
        eat_expr!(fake_io::stdout());
        2
    }
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("macro_impl_demo::fake_io::stdout")
                .with_colors(ColorSet::CONTEXT)
                .with_call_rewrite("ctx.stdout"),
        ],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    // Line 1 doc comment must remain completely intact (no macro-buffer offset corruption).
    assert!(
        out.starts_with("//! Doc comment on line 1 must never be corrupted by macro-generated impls."),
        "doc comment was corrupted:\n{out}"
    );
    // Token-tree qualified path `fake_io::stdout()` must rewrite cleanly to `ctx.stdout()`.
    assert!(
        out.contains("eat_expr!(ctx.stdout());"),
        "expected clean token-tree path rewrite:\n{out}"
    );
    assert!(
        !out.contains("fake_io::ctx.stdout"),
        "must not leave stray path prefix:\n{out}"
    );
    // Macro-generated `impl Work for A` must emit a MacroExpandedCallSite diagnostic.
    assert!(
        plan.diagnostics
            .iter()
            .any(|d| d.kind == BoundaryKind::MacroExpandedCallSite),
        "expected MacroExpandedCallSite diagnostic for macro-generated impl"
    );
}

#[test]
fn test_liftable_iife_and_result_option_combinators() {
    let tc = TempCrate::new(
        "closure_lift_demo",
        &[(
            "src/lib.rs",
            r#"pub enum Result<T, E> {
    Ok(T),
    Err(E),
}
impl<T, E> Result<T, E> {
    pub fn and_then<U, F: FnOnce(T) -> Result<U, E>>(self, f: F) -> Result<U, E> {
        match self { Result::Ok(v) => f(v), Result::Err(e) => Result::Err(e) }
    }
    pub fn or_else<F: FnOnce(E) -> Result<T, E>>(self, f: F) -> Result<T, E> {
        match self { Result::Ok(v) => Result::Ok(v), Result::Err(e) => f(e) }
    }
}

pub enum Option<T> {
    Some(T),
    None,
}
impl<T> Option<T> {
    pub fn map<U, F: FnOnce(T) -> U>(self, f: F) -> Option<U> {
        match self { Option::Some(v) => Option::Some(f(v)), Option::None => Option::None }
    }
    pub fn unwrap_or_else<F: FnOnce() -> T>(self, f: F) -> T {
        match self { Option::Some(v) => v, Option::None => f() }
    }
}

pub mod io {
    use super::Result;
    pub fn open() -> Result<i32, i32> { Result::Ok(1) }
    pub fn read(fd: i32) -> Result<i32, i32> { Result::Ok(fd + 1) }
    pub fn recover(err: i32) -> Result<i32, i32> { Result::Ok(err) }
    pub fn compute(x: i32) -> i32 { x + 1 }
}

pub fn via_iife() -> Result<i32, i32> {
    (|| -> Result<i32, i32> {
        let fd = match io::open() { Result::Ok(v) => v, Result::Err(e) => return Result::Err(e) };
        io::read(fd)
    })()
}

pub fn via_chained_result() -> Result<i32, i32> {
    io::open()
        .and_then(|fd| io::read(fd))
        .or_else(|err| {
            if err == 0 {
                return Result::Ok(0);
            }
            io::recover(err)
        })
}

pub fn via_option_combinators(opt: Option<i32>) -> i32 {
    opt.map(|x| io::compute(x))
        .unwrap_or_else(|| io::compute(0))
}
"#,
        )],
    );

    let session = load_no_sysroot(&tc.manifest());
    let config = MigrationConfig {
        anchors: vec![
            AnchorSpec::new("closure_lift_demo::io::open"),
            AnchorSpec::new("closure_lift_demo::io::read"),
            AnchorSpec::new("closure_lift_demo::io::recover"),
            AnchorSpec::new("closure_lift_demo::io::compute"),
        ],
        rewrite_main: false,
        ..MigrationConfig::default()
    };

    let plan = run_wavefront(&session, &config).expect("run wavefront");
    let lib_path = tc.file("src/lib.rs");
    let out = &plan.files.get(&lib_path).expect("src/lib.rs modified").rewritten;

    assert!(
        plan.diagnostics.is_empty(),
        "expected zero SyncClosure diagnostics, got: {:?}",
        plan.diagnostics
    );
    assert!(out.contains("pub async fn via_iife()"), "{out}");
    assert!(out.contains("(async || -> Result<i32, i32>"), "{out}");
    assert!(out.contains(")().await"), "{out}");
    assert!(out.contains("pub async fn via_chained_result()"), "{out}");
    assert!(out.contains("(match (match io::open().await { Ok(fd) => io::read(fd).await, Err(e) => Err(e) })"), "{out}");
    // Closure with early `return` must wrap arm body in `(async || ...)().await`.
    assert!(out.contains("Err(err) => (async || {"), "{out}");
    assert!(out.contains("pub async fn via_option_combinators("), "{out}");
    assert!(out.contains("(match (match opt { Some(x) => Some(io::compute(x).await), None => None }) { Some(v) => v, None => io::compute(0).await })"), "{out}");
}
