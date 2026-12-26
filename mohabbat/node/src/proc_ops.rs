use boa_engine::{
    Context, JsArgs, JsNativeError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::{ObjectInitializer, builtins::JsArray},
    property::Attribute,
    vm::SyncIoContinuation,
};
use std::io::AsyncWrite;
use std::tty::{stderr, stdout};

use crate::event_loop;

fn cstr_from_buf(buf: &[u8]) -> &str {
    let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    core::str::from_utf8(&buf[..len]).unwrap_or("")
}

pub async fn write_all_stream<W: AsyncWrite>(w: &mut W, data: &[u8]) {
    let mut off = 0;
    while off < data.len() {
        let chunk = data[off..].to_vec();
        let (res, _) = w.write(chunk).await;
        match res {
            Ok(0) | Err(_) => break,
            Ok(n) => off += n,
        }
    }
}

fn proc_stdout_write(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = args
        .get_or_undefined(0)
        .to_string(ctx)?
        .to_std_string_escaped()
        .into_bytes();
    if ctx.can_suspend() {
        ctx.suspend_sync_io(async move {
            let mut out = stdout();
            write_all_stream(&mut out, &data).await;
            Box::new(|_ctx: &mut Context| Ok(JsValue::from(true))) as SyncIoContinuation
        })
    } else {
        event_loop::spawn_bg(async move {
            let mut out = stdout();
            write_all_stream(&mut out, &data).await;
        });
        Ok(JsValue::from(true))
    }
}

fn proc_stderr_write(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = args
        .get_or_undefined(0)
        .to_string(ctx)?
        .to_std_string_escaped()
        .into_bytes();
    if ctx.can_suspend() {
        ctx.suspend_sync_io(async move {
            let mut err = stderr();
            write_all_stream(&mut err, &data).await;
            Box::new(|_ctx: &mut Context| Ok(JsValue::from(true))) as SyncIoContinuation
        })
    } else {
        event_loop::spawn_bg(async move {
            let mut err = stderr();
            write_all_stream(&mut err, &data).await;
        });
        Ok(JsValue::from(true))
    }
}

fn proc_cwd(_this: &JsValue, _args: &[JsValue], _ctx: &mut Context) -> JsResult<JsValue> {
    let cwd = std::env::current_dir()
        .map(|p| p.as_str().to_string())
        .unwrap_or_else(|_| "/".to_string());
    Ok(JsValue::from(js_string!(cwd)))
}

fn proc_chdir(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let dir = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    std::env::set_current_dir(std::path::Path::new(&dir))
        .map_err(|e| JsNativeError::error().with_message(format!("chdir '{dir}': {e}")))?;
    Ok(JsValue::undefined())
}

fn proc_exit(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let code = args.first().and_then(|v| v.to_i32(ctx).ok()).unwrap_or(0);
    event_loop::set_exit_code(code);
    // SAFETY: `process_exit` terminates the guest cleanly via Mohabbat.
    unsafe {
        std::abi::imports::process_exit(code, core::ptr::null());
    }
    Ok(JsValue::undefined())
}

fn proc_hrtime_ns(_this: &JsValue, _args: &[JsValue], _ctx: &mut Context) -> JsResult<JsValue> {
    Ok(JsValue::from(std::time::now_ns() as f64))
}

fn read_host_env() -> Vec<(String, String)> {
    // SAFETY: probing required size with null pointer is defined by Rusticated ABI.
    let probe = unsafe { std::abi::imports::get_env(core::ptr::null_mut(), 0) };
    let bytes_needed = (probe & 0xFFFF_FFFF) as usize;
    if bytes_needed == 0 {
        return Vec::new();
    }
    let mut buf = vec![0u8; bytes_needed];
    // SAFETY: `buf` is valid writable memory of `bytes_needed` bytes.
    let res = unsafe { std::abi::imports::get_env(buf.as_mut_ptr(), bytes_needed as u32) };
    let written = ((res & 0xFFFF_FFFF) as usize).min(buf.len());
    let mut out = Vec::new();
    for entry in buf[..written].split(|&b| b == 0) {
        if entry.is_empty() {
            continue;
        }
        if let Ok(s) = core::str::from_utf8(entry)
            && let Some((k, v)) = s.split_once('=')
        {
            out.push((k.to_string(), v.to_string()));
        }
    }
    out
}

pub fn build_process_and_sys(
    ctx: &mut Context,
    js_argv: &[String],
) -> (JsObject, JsObject) {
    let argv_arr = JsArray::from_iter(
        js_argv.iter().map(|a| JsValue::from(js_string!(a.as_str()))),
        ctx,
    );

    let mut env_init = ObjectInitializer::new(ctx);
    for (k, v) in read_host_env() {
        env_init.property(js_string!(k), JsValue::from(js_string!(v)), Attribute::all());
    }
    let env_obj = env_init.build();

    let mut pi = std::abi::AbiPlatformInfo::default();
    // SAFETY: `pi` is a valid writable `AbiPlatformInfo` buffer.
    unsafe {
        std::abi::imports::get_platform_info(
            core::ptr::from_mut(&mut pi).cast::<u8>(),
            core::mem::size_of::<std::abi::AbiPlatformInfo>() as u32,
        );
    }

    let platform = match pi.os_kind {
        1 => "win32",
        2 => "linux",
        3 => "darwin",
        4 => "freebsd",
        _ => "linux",
    };
    let arch = match pi.cpu_type {
        1 => "x64",
        2 => "arm64",
        _ => "wasm32",
    };
    let eol = if pi.os_kind == 1 { "\r\n" } else { "\n" };
    let homedir = cstr_from_buf(&pi.user_home_dir);
    let tmpdir = cstr_from_buf(&pi.temp_dir);
    let hostname = cstr_from_buf(&pi.hostname);

    let sys_obj = ObjectInitializer::new(ctx)
        .property(js_string!("platform"), JsValue::from(js_string!(platform)), Attribute::all())
        .property(js_string!("arch"), JsValue::from(js_string!(arch)), Attribute::all())
        .property(js_string!("homedir"), JsValue::from(js_string!(homedir)), Attribute::all())
        .property(js_string!("tmpdir"), JsValue::from(js_string!(tmpdir)), Attribute::all())
        .property(js_string!("hostname"), JsValue::from(js_string!(hostname)), Attribute::all())
        .property(js_string!("eol"), JsValue::from(js_string!(eol)), Attribute::all())
        .build();

    let proc_obj = ObjectInitializer::new(ctx)
        .property(js_string!("argv"), argv_arr, Attribute::all())
        .property(js_string!("env"), env_obj, Attribute::all())
        .property(js_string!("platform"), JsValue::from(js_string!(platform)), Attribute::all())
        .property(js_string!("arch"), JsValue::from(js_string!(arch)), Attribute::all())
        .function(NativeFunction::from_fn_ptr(proc_stdout_write), js_string!("stdoutWrite"), 1)
        .function(NativeFunction::from_fn_ptr(proc_stderr_write), js_string!("stderrWrite"), 1)
        .function(NativeFunction::from_fn_ptr(proc_cwd), js_string!("cwd"), 0)
        .function(NativeFunction::from_fn_ptr(proc_chdir), js_string!("chdir"), 1)
        .function(NativeFunction::from_fn_ptr(proc_exit), js_string!("exit"), 1)
        .function(NativeFunction::from_fn_ptr(proc_hrtime_ns), js_string!("hrtimeNs"), 0)
        .build();

    (proc_obj, sys_obj)
}
