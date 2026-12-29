//! CLI entrypoint for `rustast`: workspace-wide async/context/exit wavefront migration and SSR.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::process::ExitCode;

use rustast::anchors::{
    AnchorSpec, ColorSet, rusticated_context_anchors, rusticated_default_anchors,
};
use rustast::ssr::PatternRule;
use rustast::wavefront::{MigrationConfig, run_wavefront};
use rustast::workspace::{LoadOptions, WorkspaceSession};

fn usage() -> &'static str {
    "Usage: rustast --manifest <Cargo.toml|dir> [options]\n\n\
Options:\n\
  --manifest <path>          Path to workspace Cargo.toml or directory (default: .)\n\
  --anchor <canonical::path> Add an async anchor function/method (repeatable)\n\
  --ctx-anchor <path>        Add a context-threading anchor function/method (repeatable)\n\
  --default-anchors          Include built-in rusticated-rust std sync anchors\n\
  --context-anchors          Include built-in env/cwd/stdio/macro/exit isolation anchors\n\
  --ctx-type <Type>          Context reference type (default: CoreutilCtx)\n\
  --exit-type <Type>         Typed exit error type (default: CoreutilExit)\n\
  --migrate-trait <Old=New>  Map a sync trait name to its new trait name (repeatable)\n\
  --ssr <pat ==>> repl>      Add a regast-like structural rewrite rule (repeatable)\n\
  --no-sysroot               Skip loading Rust sysroot (faster for local-anchor runs)\n\
  --no-rewrite-main          Do not wrap `fn main()` with `std::spawn!(async_main())`\n\
  --apply                    Write rewritten files in place (default is dry-run diff preview)\n\
  --verbose                  Print per-phase and per-wave progress timings to stderr\n\
  -h, --help                 Show this help message\n"
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut manifest = PathBuf::from(".");
    let mut custom_anchors: Vec<AnchorSpec> = Vec::new();
    let mut include_defaults = false;
    let mut include_context = false;
    let mut ctx_type = String::from("CoreutilCtx");
    let mut exit_type = String::from("CoreutilExit");
    let mut trait_map: BTreeMap<String, String> = BTreeMap::new();
    let mut ssr_rules: Vec<PatternRule> = Vec::new();
    let mut load_sysroot = true;
    let mut rewrite_main = true;
    let mut apply = false;
    let mut verbose = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                print!("{}", usage());
                return ExitCode::SUCCESS;
            }
            "--manifest" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --manifest requires a path");
                    return ExitCode::FAILURE;
                };
                manifest = PathBuf::from(val);
            }
            "--anchor" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --anchor requires a canonical path");
                    return ExitCode::FAILURE;
                };
                custom_anchors.push(AnchorSpec::new(val));
            }
            "--ctx-anchor" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --ctx-anchor requires a canonical path");
                    return ExitCode::FAILURE;
                };
                custom_anchors.push(AnchorSpec::new(val).with_colors(ColorSet::CONTEXT));
            }
            "--default-anchors" => include_defaults = true,
            "--context-anchors" => include_context = true,
            "--ctx-type" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --ctx-type requires a type name");
                    return ExitCode::FAILURE;
                };
                ctx_type = val.clone();
            }
            "--exit-type" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --exit-type requires a type name");
                    return ExitCode::FAILURE;
                };
                exit_type = val.clone();
            }
            "--migrate-trait" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --migrate-trait requires Old=New");
                    return ExitCode::FAILURE;
                };
                let Some((old, new)) = val.split_once('=') else {
                    eprintln!("error: invalid --migrate-trait {val:?}, expected Old=New");
                    return ExitCode::FAILURE;
                };
                trait_map.insert(old.trim().to_string(), new.trim().to_string());
            }
            "--ssr" => {
                i += 1;
                let Some(val) = args.get(i) else {
                    eprintln!("error: --ssr requires `pattern ==>> replacement`");
                    return ExitCode::FAILURE;
                };
                match PatternRule::parse(val) {
                    Ok(rule) => ssr_rules.push(rule),
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::FAILURE;
                    }
                }
            }
            "--no-sysroot" => load_sysroot = false,
            "--no-rewrite-main" => rewrite_main = false,
            "--apply" => apply = true,
            "--verbose" | "-v" => verbose = true,
            other => {
                eprintln!("error: unknown argument {other:?}\n{}", usage());
                return ExitCode::FAILURE;
            }
        }
        i += 1;
    }

    let mut anchors = Vec::new();
    if custom_anchors.is_empty() || include_defaults {
        anchors.extend(rusticated_default_anchors());
    }
    if include_context {
        anchors.extend(rusticated_context_anchors());
    }
    anchors.extend(custom_anchors);

    let load_opts = LoadOptions {
        load_sysroot,
        ..LoadOptions::default()
    };

    let t_load = std::time::Instant::now();
    let session = match WorkspaceSession::load(&manifest, &load_opts) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("error: {e}");
            return ExitCode::FAILURE;
        }
    };
    eprintln!(
        "rustast: loaded workspace in {:.2}s",
        t_load.elapsed().as_secs_f32()
    );

    let config = MigrationConfig {
        anchors,
        ssr_rules,
        trait_migration_map: trait_map,
        ctx_type,
        exit_type,
        rewrite_main,
        verbose,
        ..MigrationConfig::default()
    };

    let t_run = std::time::Instant::now();
    let plan = match run_wavefront(&session, &config) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("error: {e}");
            return ExitCode::FAILURE;
        }
    };

    eprintln!(
        "rustast: matched {} anchor(s), {} wave(s), {} file(s) changed, {} diagnostic(s) in {:.2}s",
        plan.matched_anchors.len(),
        plan.waves.len(),
        plan.files.len(),
        plan.diagnostics.len(),
        t_run.elapsed().as_secs_f32()
    );

    for wave in &plan.waves {
        eprintln!(
            "  wave {}: {} target(s), {} call site(s), {} trait impl(s) migrated, {} stopped at existing colour",
            wave.wave_index,
            wave.targets.len(),
            wave.call_sites_found,
            wave.trait_impls_migrated,
            wave.stopped_at_existing_colour
        );
    }

    for diag in &plan.diagnostics {
        eprintln!(
            "  [{:?}] {}:{}:{} ({}) — {} [via {}]",
            diag.kind,
            diag.file.display(),
            diag.line,
            diag.col,
            diag.symbol,
            diag.message,
            diag.provenance.join(" -> ")
        );
    }

    if apply {
        match plan.apply() {
            Ok(n) => {
                eprintln!("rustast: applied edits to {n} file(s)");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("error writing files: {e}");
                ExitCode::FAILURE
            }
        }
    } else {
        print!("{}", plan.preview_diff());
        ExitCode::SUCCESS
    }
}
