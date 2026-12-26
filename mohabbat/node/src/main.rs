#![cfg_attr(not(test), no_main)]

mod event_loop;
mod fs_ops;
mod proc_ops;

use boa_engine::{
    Context, Script, Source, js_string,
    object::ObjectInitializer,
    property::Attribute,
};
use std::tty::stderr;

const SELF_HOSTED_JS: &str = include_str!("self_hosted.js");
const NODE_STDLIB_JS: &str = include_str!("node_stdlib.js");
const VM_BUDGET: u32 = 4096;
const VERSION_STR: &str = "v22.0.0-mohabbat\n";

std::main!(async_main());

enum CliAction {
    Version,
    Help,
    Eval(String, Vec<String>),
    File(String, Vec<String>),
}

fn parse_cli() -> CliAction {
    let raw: Vec<String> = std::env::args().collect();
    let exe = raw.first().cloned().unwrap_or_else(|| "node".to_string());
    let mut i = 1;
    while i < raw.len() {
        match raw[i].as_str() {
            "-v" | "--version" => return CliAction::Version,
            "-h" | "--help" => return CliAction::Help,
            "-e" | "--eval" => {
                let code = raw.get(i + 1).cloned().unwrap_or_default();
                let mut js_argv = vec![exe];
                if i + 2 < raw.len() {
                    js_argv.extend_from_slice(&raw[i + 2..]);
                }
                return CliAction::Eval(code, js_argv);
            }
            arg if !arg.starts_with('-') => {
                let mut js_argv = vec![exe, arg.to_string()];
                if i + 1 < raw.len() {
                    js_argv.extend_from_slice(&raw[i + 1..]);
                }
                return CliAction::File(arg.to_string(), js_argv);
            }
            _ => i += 1,
        }
    }
    CliAction::Help
}

fn bootstrap_context(ctx: &mut Context, js_argv: &[String]) -> boa_engine::JsResult<()> {
    let fs_obj = fs_ops::build_fs_object(ctx);
    let (proc_obj, sys_obj) = proc_ops::build_process_and_sys(ctx, js_argv);

    let rusticated_obj = ObjectInitializer::new(ctx)
        .property(js_string!("fs"), fs_obj, Attribute::all())
        .property(js_string!("process"), proc_obj, Attribute::all())
        .property(js_string!("sys"), sys_obj, Attribute::all())
        .build();

    ctx.register_global_property(js_string!("__rusticated"), rusticated_obj, Attribute::all())?;
    event_loop::register_timers(ctx)?;
    ctx.eval(Source::from_bytes(SELF_HOSTED_JS))?;
    ctx.eval(Source::from_bytes(NODE_STDLIB_JS))?;
    Ok(())
}

async fn run_event_loop(ctx: &mut Context) {
    loop {
        // 1. Drain ECMAScript microtasks / Promise reactions.
        let _ = ctx.run_jobs();
        // 2. Drain ready async I/O & timer callbacks.
        let drained = event_loop::drain_ready(ctx);
        if drained > 0 {
            let _ = ctx.run_jobs();
            continue;
        }
        if event_loop::exit_code().is_some() || !event_loop::has_pending_work() {
            break;
        }
        event_loop::wait_for_event().await;
    }
}

fn exit_now(code: i32) {
    unsafe {
        std::abi::imports::process_exit(code, core::ptr::null());
    }
}

async fn async_main() {
    let mut err_out = stderr();
    let (entry_code, js_argv, is_file_path) = match parse_cli() {
        CliAction::Version => {
            let mut out = std::tty::stdout();
            proc_ops::write_all_stream(&mut out, VERSION_STR.as_bytes()).await;
            exit_now(0);
            return;
        }
        CliAction::Help => {
            let mut out = std::tty::stdout();
            proc_ops::write_all_stream(
                &mut out,
                b"Usage: node [-v|--version] [-e|--eval <code>] [<script.js> [args...]]\n",
            )
            .await;
            exit_now(0);
            return;
        }
        CliAction::Eval(code, argv) => (code, argv, None),
        CliAction::File(path, argv) => match fs_ops::read_file_bytes(path.clone()).await {
            Ok(bytes) => {
                let text = String::from_utf8_lossy(&bytes).into_owned();
                (text, argv, Some(path))
            }
            Err(e) => {
                proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
                exit_now(1);
                return;
            }
        },
    };

    let mut ctx = Context::default();
    if let Err(e) = bootstrap_context(&mut ctx, &js_argv) {
        proc_ops::write_all_stream(&mut err_out, format!("bootstrap error: {e}\n").as_bytes())
            .await;
        exit_now(1);
        return;
    }

    // For file execution, wrap with CommonJS module scope (__filename, __dirname, require, module, exports).
    let final_src = if let Some(ref file_path) = is_file_path {
        let escaped = file_path.replace('\\', "\\\\").replace('\'', "\\'");
        format!(
            "(function(){{ const __filename = require('node:path').resolve('{escaped}'); const __dirname = require('node:path').dirname(__filename); const module = {{ id: __filename, filename: __filename, exports: {{}}, loaded: false }}; const exports = module.exports; const require = globalThis.__mohabbatMakeRequire(__dirname); {entry_code}\nmodule.loaded = true; }})();"
        )
    } else {
        entry_code
    };

    let parsed = match Script::parse(Source::from_bytes(final_src.as_bytes()), None, &mut ctx) {
        Ok(s) => s,
        Err(e) => {
            proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
            exit_now(1);
            return;
        }
    };

    if let Err(e) = parsed.evaluate_async_with_budget(&mut ctx, VM_BUDGET).await {
        proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
        exit_now(1);
        return;
    }

    run_event_loop(&mut ctx).await;
    exit_now(event_loop::exit_code().unwrap_or(0));
}
