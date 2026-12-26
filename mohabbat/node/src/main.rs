#![cfg_attr(not(test), no_main)]

mod crypto_zlib;
mod esm_loader;
mod event_loop;
mod fs_ops;
mod net_ops;
mod proc_ops;
mod repl;
mod tls_ops;

use boa_engine::{
    Context, JsValue, Module, Script, Source,
    context::ContextBuilder,
    job::JobExecutor,
    js_string,
    object::ObjectInitializer,
    property::Attribute,
};
use std::cell::RefCell;
use std::io::AsyncRead;
use std::path::Path;
use std::rc::Rc;
use std::tty::{stderr, stdin};

const SELF_HOSTED_JS: &str = include_str!("self_hosted.js");
const NODE_STDLIB_JS: &str = include_str!("node_stdlib.js");
const NPM_CLI_JS: &str = include_str!("npm_cli.js");
const VM_BUDGET: u32 = 262_144;
const VERSION_STR: &str = "v22.0.0-mohabbat\n";

std::main!(async_main());

struct CliOptions {
    action: CliAction,
    preloads: Vec<String>,
    exec_argv: Vec<String>,
    check_only: bool,
    print_result: bool,
    input_type_module: bool,
    interactive: bool,
    repl_await: bool,
}

enum CliAction {
    Version,
    Help,
    Eval(String, Vec<String>),
    File(String, Vec<String>),
    Stdin(Vec<String>),
    BuiltinTool(&'static str, Vec<String>),
}

fn detect_builtin_tool(exe: &str) -> Option<&'static str> {
    let base = exe.rsplit(['/', '\\']).next().unwrap_or(exe);
    let stem = base
        .strip_suffix(".wasm")
        .or_else(|| base.strip_suffix(".exe"))
        .unwrap_or(base);
    if stem.eq_ignore_ascii_case("npm") {
        Some("npm")
    } else if stem.eq_ignore_ascii_case("npx") {
        Some("npx")
    } else {
        None
    }
}

fn parse_cli() -> CliOptions {
    let raw: Vec<String> = std::env::args().collect();
    let exe = raw.first().cloned().unwrap_or_else(|| "node".to_string());
    if let Some(tool) = detect_builtin_tool(&exe) {
        return CliOptions {
            action: CliAction::BuiltinTool(tool, raw),
            preloads: Vec::new(),
            exec_argv: Vec::new(),
            check_only: false,
            print_result: false,
            input_type_module: false,
            interactive: false,
            repl_await: true,
        };
    }
    if let Some(first) = raw.get(1) {
        if first == "--mohabbat-npm" || first == "--mohabbat-npx" {
            let tool = if first == "--mohabbat-npx" { "npx" } else { "npm" };
            let mut forwarded = vec![tool.to_string()];
            forwarded.extend_from_slice(&raw[2..]);
            return CliOptions {
                action: CliAction::BuiltinTool(tool, forwarded),
                preloads: Vec::new(),
                exec_argv: Vec::new(),
                check_only: false,
                print_result: false,
                input_type_module: false,
                interactive: false,
                repl_await: true,
            };
        }
    }
    let mut preloads = Vec::new();
    let mut exec_argv = Vec::new();
    let mut check_only = false;
    let mut print_result = false;
    let mut input_type_module = false;
    let mut interactive = false;
    let mut repl_await = true;
    let mut i = 1;
    let mut end_of_opts = false;

    while i < raw.len() {
        let arg = raw[i].as_str();
        if !end_of_opts {
            match arg {
                "--" => {
                    end_of_opts = true;
                    i += 1;
                    continue;
                }
                "-v" | "--version" => {
                    return CliOptions {
                        action: CliAction::Version,
                        preloads,
                        exec_argv,
                        check_only,
                        print_result,
                        input_type_module,
                        interactive,
                        repl_await,
                    };
                }
                "-h" | "--help" => {
                    return CliOptions {
                        action: CliAction::Help,
                        preloads,
                        exec_argv,
                        check_only,
                        print_result,
                        input_type_module,
                        interactive,
                        repl_await,
                    };
                }
                "-c" | "--check" => {
                    check_only = true;
                    exec_argv.push(arg.to_string());
                    i += 1;
                    continue;
                }
                "-i" | "--interactive" => {
                    interactive = true;
                    exec_argv.push(arg.to_string());
                    i += 1;
                    continue;
                }
                "--no-experimental-repl-await" => {
                    repl_await = false;
                    exec_argv.push(arg.to_string());
                    i += 1;
                    continue;
                }
                "--input-type=module" => {
                    input_type_module = true;
                    exec_argv.push(arg.to_string());
                    i += 1;
                    continue;
                }
                "--input-type" => {
                    exec_argv.push(arg.to_string());
                    if let Some(t) = raw.get(i + 1) {
                        if t == "module" {
                            input_type_module = true;
                        }
                        exec_argv.push(t.clone());
                        i += 2;
                    } else {
                        i += 1;
                    }
                    continue;
                }
                "-r" | "--require" => {
                    exec_argv.push(arg.to_string());
                    if let Some(m) = raw.get(i + 1) {
                        preloads.push(m.clone());
                        exec_argv.push(m.clone());
                        i += 2;
                    } else {
                        i += 1;
                    }
                    continue;
                }
                "-e" | "--eval" | "-p" | "--print" => {
                    if arg == "-p" || arg == "--print" {
                        print_result = true;
                    }
                    let code = raw.get(i + 1).cloned().unwrap_or_default();
                    let mut js_argv = vec![exe];
                    if i + 2 < raw.len() {
                        js_argv.extend_from_slice(&raw[i + 2..]);
                    }
                    return CliOptions {
                        action: CliAction::Eval(code, js_argv),
                        preloads,
                        exec_argv,
                        check_only,
                        print_result,
                        input_type_module,
                        interactive,
                        repl_await,
                    };
                }
                _ if arg.starts_with('-') => {
                    exec_argv.push(arg.to_string());
                    i += 1;
                    continue;
                }
                _ => {}
            }
        }
        let mut js_argv = vec![exe, arg.to_string()];
        if i + 1 < raw.len() {
            js_argv.extend_from_slice(&raw[i + 1..]);
        }
        return CliOptions {
            action: CliAction::File(arg.to_string(), js_argv),
            preloads,
            exec_argv,
            check_only,
            print_result,
            input_type_module,
            interactive,
            repl_await,
        };
    }

    CliOptions {
        action: CliAction::Stdin(vec![exe]),
        preloads,
        exec_argv,
        check_only,
        print_result,
        input_type_module,
        interactive,
        repl_await,
    }
}

fn bootstrap_context(
    ctx: &mut Context,
    js_argv: &[String],
    exec_argv: &[String],
) -> boa_engine::JsResult<()> {
    let fs_obj = fs_ops::build_fs_object(ctx);
    let (proc_obj, sys_obj) = proc_ops::build_process_and_sys(ctx, js_argv, exec_argv);
    let timers_obj = event_loop::build_timers_object(ctx);
    let (crypto_obj, zlib_obj) = crypto_zlib::build_crypto_and_zlib(ctx);
    let net_obj = net_ops::build_net_object(ctx);
    let tls_obj = tls_ops::build_tls_object(ctx);

    let rusticated_obj = ObjectInitializer::new(ctx)
        .property(js_string!("fs"), fs_obj, Attribute::all())
        .property(js_string!("process"), proc_obj, Attribute::all())
        .property(js_string!("sys"), sys_obj, Attribute::all())
        .property(js_string!("timers"), timers_obj, Attribute::all())
        .property(js_string!("crypto"), crypto_obj, Attribute::all())
        .property(js_string!("zlib"), zlib_obj, Attribute::all())
        .property(js_string!("net"), net_obj, Attribute::all())
        .property(js_string!("tls"), tls_obj, Attribute::all())
        .build();

    ctx.register_global_property(js_string!("__rusticated"), rusticated_obj, Attribute::all())?;
    ctx.eval(Source::from_bytes(SELF_HOSTED_JS))?;
    ctx.eval(Source::from_bytes(NODE_STDLIB_JS))?;
    Ok(())
}

fn emit_process_event(ctx: &mut Context, name: &str, arg: Option<JsValue>) {
    let global = ctx.global_object();
    if let Ok(proc_val) = global.get(js_string!("process"), ctx)
        && let Some(proc_obj) = proc_val.as_object()
        && let Ok(emit_fn) = proc_obj.get(js_string!("emit"), ctx)
        && let Some(callable) = emit_fn.as_callable()
    {
        let mut args = vec![JsValue::from(js_string!(name))];
        if let Some(a) = arg {
            args.push(a);
        }
        if let Err(e) = callable.call(&proc_val, &args, ctx) {
            event_loop::handle_js_exception(ctx, e);
        }
    }
}

fn read_process_exit_code(ctx: &mut Context) -> i32 {
    let global = ctx.global_object();
    if let Ok(proc_val) = global.get(js_string!("process"), ctx)
        && let Some(proc_obj) = proc_val.as_object()
        && let Ok(ec) = proc_obj.get(js_string!("exitCode"), ctx)
        && !ec.is_undefined()
        && !ec.is_null()
        && let Ok(code) = ec.to_i32(ctx)
    {
        return code;
    }
    0
}

fn has_process_listener(ctx: &mut Context, name: &str) -> bool {
    let global = ctx.global_object();
    let Ok(proc_val) = global.get(js_string!("process"), ctx) else {
        return false;
    };
    let Some(proc_obj) = proc_val.as_object() else {
        return false;
    };
    let Ok(lc_fn) = proc_obj.get(js_string!("listenerCount"), ctx) else {
        return false;
    };
    let Some(callable) = lc_fn.as_callable() else {
        return false;
    };
    callable
        .call(&proc_val, &[JsValue::from(js_string!(name))], ctx)
        .ok()
        .and_then(|v| v.to_u32(ctx).ok())
        .is_some_and(|n| n > 0)
}

async fn run_event_loop(ctx: &mut Context, job_exec: &Rc<esm_loader::MohabbatJobExecutor>) {
    // Un-ref'd default SIGINT (Ctrl+C) handler: matches Node.js by terminating with
    // exit code 130 (128 + SIGINT) unless user code registered `process.on('SIGINT')`.
    event_loop::spawn_bg(async {
        let (err, _, _) = std::rt::wasm::OverlappedFuture::new(|ov| unsafe {
            std::abi::imports::signal_wait(ov, 2);
        })
        .await;
        if err == 0 {
            event_loop::push_ready(Box::new(|ctx: &mut Context| {
                if !has_process_listener(ctx, "SIGINT") {
                    event_loop::set_exit_code(130);
                }
            }));
        }
    });

    loop {
        let mut progressed = false;
        if event_loop::drain_next_ticks(ctx) > 0 {
            progressed = true;
        }
        if job_exec.has_pending() {
            progressed = true;
            let cell = RefCell::new(&mut *ctx);
            if let Err(e) = job_exec.clone().run_jobs_async(&cell).await {
                event_loop::handle_js_exception(ctx, e);
            }
        }
        if event_loop::drain_next_ticks(ctx) > 0 {
            progressed = true;
        }
        if event_loop::exit_code().is_some() {
            break;
        }
        if event_loop::drain_immediates(ctx) > 0 {
            progressed = true;
        }
        if event_loop::exit_code().is_some() {
            break;
        }
        if event_loop::drain_ready(ctx) > 0 {
            progressed = true;
        }
        if event_loop::exit_code().is_some() {
            break;
        }
        if progressed {
            continue;
        }
        if !event_loop::has_pending_work() && !job_exec.has_pending() {
            let ec = read_process_exit_code(ctx);
            emit_process_event(ctx, "beforeExit", Some(JsValue::from(ec)));
            let _ = event_loop::drain_next_ticks(ctx);
            if job_exec.has_pending() {
                let cell = RefCell::new(&mut *ctx);
                let _ = job_exec.clone().run_jobs_async(&cell).await;
            }
            if event_loop::exit_code().is_some()
                || (!event_loop::has_pending_work() && !job_exec.has_pending())
            {
                break;
            }
            continue;
        }
        event_loop::wait_for_event().await;
    }
}

fn exit_now(code: i32) {
    unsafe {
        std::abi::imports::process_exit(code, core::ptr::null());
    }
}

async fn read_stdin_all() -> Vec<u8> {
    let mut input = stdin();
    let mut out = Vec::new();
    loop {
        let (res, buf) = input.read(Vec::with_capacity(4096)).await;
        match res {
            Ok(0) | Err(_) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
        }
    }
    out
}

async fn async_main() {
    proc_ops::mark_process_start();
    let mut err_out = stderr();
    let cli = parse_cli();

    let (entry_code, js_argv, is_file_path) = match cli.action {
        CliAction::BuiltinTool(tool, raw_args) => {
            let loader = Rc::new(esm_loader::MohabbatModuleLoader::new());
            let job_exec = Rc::new(esm_loader::MohabbatJobExecutor::new());
            let mut ctx = match ContextBuilder::new()
                .module_loader(loader)
                .job_executor(job_exec.clone())
                .build()
            {
                Ok(c) => c,
                Err(e) => {
                    proc_ops::write_all_stream(
                        &mut err_out,
                        format!("context init error: {e}\n").as_bytes(),
                    )
                    .await;
                    exit_now(1);
                    return;
                }
            };
            let mut js_argv = vec![raw_args.first().cloned().unwrap_or_else(|| tool.to_string())];
            if raw_args.len() > 1 {
                js_argv.extend_from_slice(&raw_args[1..]);
            }
            if let Err(e) = bootstrap_context(&mut ctx, &js_argv, &[]) {
                proc_ops::write_all_stream(
                    &mut err_out,
                    format!("bootstrap error: {e}\n").as_bytes(),
                )
                .await;
                exit_now(1);
                return;
            }
            let tool_args = if raw_args.len() > 1 { &raw_args[1..] } else { &[] };
            let arr = boa_engine::object::builtins::JsArray::from_iter(
                tool_args.iter().map(|s| JsValue::from(js_string!(s.as_str()))),
                &mut ctx,
            );
            let _ = ctx.register_global_property(
                js_string!("__mohabbatNpmMode"),
                JsValue::from(js_string!(tool)),
                Attribute::all(),
            );
            let _ = ctx.register_global_property(
                js_string!("__mohabbatNpmArgv"),
                JsValue::from(arr),
                Attribute::all(),
            );
            match Script::parse(Source::from_bytes(NPM_CLI_JS.as_bytes()), None, &mut ctx) {
                Ok(s) => {
                    if let Err(e) = s.evaluate_async_with_budget(&mut ctx, VM_BUDGET).await {
                        event_loop::handle_js_exception(&mut ctx, e);
                    }
                }
                Err(e) => {
                    proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
                    exit_now(1);
                    return;
                }
            }
            if event_loop::exit_code().is_none() {
                run_event_loop(&mut ctx, &job_exec).await;
            }
            if let Some(msg) = event_loop::take_uncaught_error() {
                proc_ops::write_all_stream(&mut err_out, msg.as_bytes()).await;
            }
            let final_code =
                event_loop::exit_code().unwrap_or_else(|| read_process_exit_code(&mut ctx));
            emit_process_event(&mut ctx, "exit", Some(JsValue::from(final_code)));
            exit_now(final_code);
            return;
        }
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
                b"Usage: node [-v|--version] [-i|--interactive] [-e|--eval <code>] [-p|--print <code>] [-r|--require <mod>] [-c|--check] [<script.js> [args...]]\n",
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
                proc_ops::write_all_stream(&mut err_out, format!("{}\n", e.message).as_bytes())
                    .await;
                exit_now(1);
                return;
            }
        },
        CliAction::Stdin(argv) => {
            if cli.interactive || repl::is_stdin_tty() {
                let loader = Rc::new(esm_loader::MohabbatModuleLoader::new());
                let job_exec = Rc::new(esm_loader::MohabbatJobExecutor::new());
                let mut ctx = match ContextBuilder::new()
                    .module_loader(loader)
                    .job_executor(job_exec.clone())
                    .build()
                {
                    Ok(c) => c,
                    Err(e) => {
                        proc_ops::write_all_stream(
                            &mut err_out,
                            format!("context init error: {e}\n").as_bytes(),
                        )
                        .await;
                        exit_now(1);
                        return;
                    }
                };
                if let Err(e) = bootstrap_context(&mut ctx, &argv, &cli.exec_argv) {
                    proc_ops::write_all_stream(
                        &mut err_out,
                        format!("bootstrap error: {e}\n").as_bytes(),
                    )
                    .await;
                    exit_now(1);
                    return;
                }
                for preload in &cli.preloads {
                    let escaped = preload.replace('\\', "\\\\").replace('\'', "\\'");
                    let req_src = format!("require('{escaped}');");
                    if let Ok(s) =
                        Script::parse(Source::from_bytes(req_src.as_bytes()), None, &mut ctx)
                        && let Err(e) = s.evaluate_async_with_budget(&mut ctx, VM_BUDGET).await
                    {
                        proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
                        exit_now(1);
                        return;
                    }
                }
                repl::run_repl(&mut ctx, &job_exec, cli.repl_await).await;
                let final_code =
                    event_loop::exit_code().unwrap_or_else(|| read_process_exit_code(&mut ctx));
                emit_process_event(&mut ctx, "exit", Some(JsValue::from(final_code)));
                exit_now(final_code);
                return;
            }
            let bytes = read_stdin_all().await;
            if bytes.is_empty() {
                exit_now(0);
                return;
            }
            (String::from_utf8_lossy(&bytes).into_owned(), argv, None)
        }
    };

    let loader = Rc::new(esm_loader::MohabbatModuleLoader::new());
    let job_exec = Rc::new(esm_loader::MohabbatJobExecutor::new());
    let mut ctx = match ContextBuilder::new()
        .module_loader(loader.clone())
        .job_executor(job_exec.clone())
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            proc_ops::write_all_stream(&mut err_out, format!("context init error: {e}\n").as_bytes())
                .await;
            exit_now(1);
            return;
        }
    };
    if let Err(e) = bootstrap_context(&mut ctx, &js_argv, &cli.exec_argv) {
        proc_ops::write_all_stream(&mut err_out, format!("bootstrap error: {e}\n").as_bytes())
            .await;
        exit_now(1);
        return;
    }

    // Strip leading shebang (`#!...`) on script files.
    let clean_code = if entry_code.starts_with("#!") {
        match entry_code.find('\n') {
            Some(pos) => &entry_code[pos..],
            None => "",
        }
    } else {
        entry_code.as_str()
    };

    if cli.check_only {
        if let Err(e) = Script::parse(Source::from_bytes(clean_code.as_bytes()), None, &mut ctx) {
            proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
            exit_now(1);
            return;
        }
        exit_now(0);
        return;
    }

    // Execute `-r` / `--require` preloads.
    for preload in &cli.preloads {
        let escaped = preload.replace('\\', "\\\\").replace('\'', "\\'");
        let req_src = format!("require('{escaped}');");
        if let Ok(s) = Script::parse(Source::from_bytes(req_src.as_bytes()), None, &mut ctx)
            && let Err(e) = s.evaluate_async_with_budget(&mut ctx, VM_BUDGET).await
        {
            proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
            exit_now(1);
            return;
        }
    }

    // Determine whether this entrypoint should run as an ES Module.
    let is_esm = if cli.input_type_module {
        true
    } else if let Some(ref file_path) = is_file_path {
        let escaped = file_path.replace('\\', "\\\\").replace('\'', "\\'");
        let check_js = format!("globalThis.__mohabbatIsEsmFile('{escaped}')");
        ctx.eval(Source::from_bytes(check_js.as_bytes()))
            .map(|v| v.to_boolean())
            .unwrap_or(false)
    } else {
        false
    };

    if is_esm {
        let abs_path = if let Some(ref file_path) = is_file_path {
            let escaped = file_path.replace('\\', "\\\\").replace('\'', "\\'");
            let res_js = format!("globalThis.require('node:path').resolve('{escaped}')");
            ctx.eval(Source::from_bytes(res_js.as_bytes()))
                .ok()
                .and_then(|v| v.to_string(&mut ctx).ok())
                .map(|s| s.to_std_string_escaped())
                .unwrap_or_else(|| file_path.clone())
        } else {
            "<eval>.mjs".to_string()
        };
        let src = Source::from_bytes(clean_code.as_bytes()).with_path(Path::new(&abs_path));
        match Module::parse(src, None, &mut ctx) {
            Ok(module) => {
                loader.insert(abs_path, module.clone());
                let promise = module.load_link_evaluate(&mut ctx);
                let cell = RefCell::new(&mut ctx);
                if let Err(e) = job_exec.clone().run_jobs_async(&cell).await {
                    drop(cell);
                    event_loop::handle_js_exception(&mut ctx, e);
                } else {
                    drop(cell);
                    if let boa_engine::builtins::promise::PromiseState::Rejected(reason) =
                        promise.state()
                    {
                        event_loop::handle_js_exception(
                            &mut ctx,
                            boa_engine::JsError::from_opaque(reason),
                        );
                    }
                }
            }
            Err(e) => {
                proc_ops::write_all_stream(&mut err_out, format!("{e}\n").as_bytes()).await;
                exit_now(1);
                return;
            }
        }
    } else {
        let final_src = if let Some(ref file_path) = is_file_path {
            let escaped = file_path.replace('\\', "\\\\").replace('\'', "\\'");
            format!(
                "(function(){{ const __filename = globalThis.require('node:path').resolve('{escaped}'); const __dirname = globalThis.require('node:path').dirname(__filename); const module = {{ id: __filename, filename: __filename, exports: {{}}, loaded: false }}; const exports = module.exports; const require = globalThis.__mohabbatMakeRequire(__dirname); {clean_code}\nmodule.loaded = true; }})();"
            )
        } else if cli.print_result {
            format!(
                "process.stdout.write(globalThis.__mohabbatReplFormat(({clean_code}), !!process.stdout.isTTY) + '\\n');"
            )
        } else {
            clean_code.to_string()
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
            event_loop::handle_js_exception(&mut ctx, e);
        }
    }

    if event_loop::exit_code().is_none() {
        run_event_loop(&mut ctx, &job_exec).await;
    }

    if let Some(msg) = event_loop::take_uncaught_error() {
        proc_ops::write_all_stream(&mut err_out, msg.as_bytes()).await;
    }

    let final_code = event_loop::exit_code().unwrap_or_else(|| read_process_exit_code(&mut ctx));
    emit_process_event(&mut ctx, "exit", Some(JsValue::from(final_code)));
    exit_now(final_code);
}
