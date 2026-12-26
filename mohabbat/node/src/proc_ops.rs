use boa_engine::{
    Context, JsArgs, JsBigInt, JsNativeError, JsObject, JsResult, JsValue, NativeFunction,
    builtins::promise::PromiseState,
    js_string,
    object::{
        ObjectInitializer,
        builtins::{JsArray, JsPromise, JsUint8Array},
    },
    property::Attribute,
    vm::SyncIoContinuation,
};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::io::{AsyncRead, AsyncWrite};
use std::tty::{stderr, stdin, stdout};

use crate::event_loop;

#[repr(C)]
struct ProcessSpawnOverlapped {
    header: std::abi::Overlapped,
    child_handle: u64,
    pty_handle: u64,
    in_handle: u64,
    out_handle: u64,
    err_handle: u64,
}

struct ChildEntry {
    child_handle: u64,
    in_handle: u64,
    out_handle: u64,
    err_handle: u64,
}

std::thread_local! {
    static CHILDREN: RefCell<HashMap<u32, ChildEntry>> = RefCell::new(HashMap::new());
    static NEXT_CHILD_ID: Cell<u32> = Cell::new(100);
}

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn fd_isatty(fd: u32) -> u32;
    fn tty_get_size(handle: u64) -> u32;
}

std::thread_local! {
    static START_NS: Cell<u64> = Cell::new(0);
}

pub fn mark_process_start() {
    START_NS.with(|c| c.set(std::time::now_ns()));
}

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
        event_loop::spawn_bg_refed(async move {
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
        event_loop::spawn_bg_refed(async move {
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
    let dir = args
        .get_or_undefined(0)
        .to_string(ctx)?
        .to_std_string_escaped();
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

fn proc_hrtime_bigint(_this: &JsValue, _args: &[JsValue], _ctx: &mut Context) -> JsResult<JsValue> {
    Ok(JsValue::from(JsBigInt::from(std::time::now_ns())))
}

fn proc_uptime(_this: &JsValue, _args: &[JsValue], _ctx: &mut Context) -> JsResult<JsValue> {
    let start = START_NS.with(|c| c.get());
    let now = std::time::now_ns();
    let elapsed_s = (now.saturating_sub(start) as f64) / 1_000_000_000.0;
    Ok(JsValue::from(elapsed_s))
}

fn proc_isatty(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_u32(ctx).unwrap_or(0);
    let is_tty = unsafe { fd_isatty(fd) != 0 };
    Ok(JsValue::from(is_tty))
}

fn proc_tty_size(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_u32(ctx).unwrap_or(1);
    let packed = unsafe { tty_get_size(fd as u64) };
    let cols = if packed == 0 { 80 } else { (packed >> 16) & 0xFFFF };
    let rows = if packed == 0 { 24 } else { packed & 0xFFFF };
    let arr = JsArray::from_iter([JsValue::from(cols), JsValue::from(rows)], ctx);
    Ok(arr.into())
}

fn proc_tty_set_raw_mode(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_u32(ctx).unwrap_or(0);
    let raw = args.get(1).is_some_and(|v| v.to_boolean());
    unsafe {
        std::abi::imports::tty_set_mode(fd as u64, if raw { 1 } else { 0 });
    }
    Ok(JsValue::undefined())
}

fn proc_stdin_read(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let max_len = args
        .first()
        .and_then(|v| v.to_u32(ctx).ok())
        .unwrap_or(4096)
        .min(65536) as usize;
    event_loop::spawn_promise(
        ctx,
        async move {
            let mut input = stdin();
            let (res, mut buf) = input.read(Vec::with_capacity(max_len)).await;
            match res {
                Ok(n) => {
                    buf.truncate(n);
                    Ok(buf)
                }
                Err(e) => Err(format!("stdin read: {e}")),
            }
        },
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn proc_signal_wait(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let signum = args.get_or_undefined(0).to_u32(ctx).unwrap_or(2);
    event_loop::spawn_promise(
        ctx,
        async move {
            let (err, _, _) = std::rt::wasm::OverlappedFuture::new(move |ov| unsafe {
                std::abi::imports::signal_wait(ov, signum);
            })
            .await;
            if err != 0 {
                Err(format!("signal_wait({signum}) failed: errno {err}"))
            } else {
                Ok(signum)
            }
        },
        |s, _| Ok(JsValue::from(s)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn encode_spawn_config(
    program: &str,
    args: &[String],
    env: &[(String, String)],
    cwd: Option<&str>,
) -> Vec<u8> {
    let mut cfg = Vec::new();
    cfg.extend_from_slice(program.as_bytes());
    cfg.push(0);
    for a in args {
        cfg.extend_from_slice(a.as_bytes());
        cfg.push(0);
    }
    cfg.push(0);
    for (k, v) in env {
        cfg.extend_from_slice(k.as_bytes());
        cfg.push(b'=');
        cfg.extend_from_slice(v.as_bytes());
        cfg.push(0);
    }
    cfg.push(0);
    if let Some(dir) = cwd {
        if !dir.is_empty() {
            cfg.extend_from_slice(dir.as_bytes());
            cfg.push(0);
        }
    }
    cfg.push(0);
    // Section 3: stdio (stdin=null, stdout=pipe, stderr=pipe)
    cfg.extend_from_slice(b"null\0pipe\0pipe\0\0");
    cfg
}

async fn spawn_child_raw(
    program: String,
    args: Vec<String>,
    env: Vec<(String, String)>,
    cwd: Option<String>,
) -> Result<(u32, bool, bool, bool), String> {
    let cfg = encode_spawn_config(&program, &args, &env, cwd.as_deref());
    struct SpawnFut {
        cfg: Vec<u8>,
        submitted: bool,
        ov: Box<ProcessSpawnOverlapped>,
    }
    impl core::future::Future for SpawnFut {
        type Output = (u32, u64, u64, u64, u64);
        fn poll(
            mut self: core::pin::Pin<&mut Self>,
            _cx: &mut core::task::Context<'_>,
        ) -> core::task::Poll<Self::Output> {
            if !self.submitted {
                self.submitted = true;
                let ptr = self.cfg.as_ptr();
                let len = self.cfg.len() as u32;
                let ov_ptr: *mut std::abi::Overlapped = &mut self.ov.header;
                unsafe {
                    std::abi::imports::process_spawn(ov_ptr, ptr, len);
                }
                if !self.ov.header.is_complete() {
                    return core::task::Poll::Pending;
                }
            }
            if self.ov.header.is_complete() {
                let err = self.ov.header.error;
                let ch = if self.ov.child_handle != 0 {
                    self.ov.child_handle
                } else {
                    self.ov.header.result_ext
                };
                core::task::Poll::Ready((
                    err,
                    ch,
                    self.ov.in_handle,
                    self.ov.out_handle,
                    self.ov.err_handle,
                ))
            } else {
                core::task::Poll::Pending
            }
        }
    }

    let (err, child_handle, in_h, out_h, err_h) = SpawnFut {
        cfg,
        submitted: false,
        ov: Box::new(ProcessSpawnOverlapped {
            header: std::abi::Overlapped::default(),
            child_handle: 0,
            pty_handle: 0,
            in_handle: 0,
            out_handle: 0,
            err_handle: 0,
        }),
    }
    .await;

    if err != 0 {
        return Err(format!("ENOENT: spawn '{program}' failed (errno {err})"));
    }

    let id = NEXT_CHILD_ID.with(|n| {
        let cur = n.get();
        n.set(cur.wrapping_add(1).max(100));
        cur
    });
    CHILDREN.with(|m| {
        m.borrow_mut().insert(
            id,
            ChildEntry {
                child_handle,
                in_handle: in_h,
                out_handle: out_h,
                err_handle: err_h,
            },
        );
    });
    Ok((id, in_h != 0, out_h != 0, err_h != 0))
}

async fn read_handle_chunk(handle: u64, max_len: usize) -> Result<Vec<u8>, String> {
    if handle == 0 {
        return Ok(Vec::new());
    }
    let buf = vec![0u8; max_len];
    let (err, res_ext, _, mut out) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, cap| unsafe {
            std::abi::imports::read(ov, handle, ptr, cap as u32);
        })
        .await;
    if err != 0 {
        return Ok(Vec::new());
    }
    out.truncate((res_ext as usize).min(max_len));
    Ok(out)
}

async fn wait_child_raw(id: u32) -> Result<i32, String> {
    let handle = CHILDREN.with(|m| m.borrow().get(&id).map(|e| e.child_handle));
    let Some(handle) = handle else {
        return Err("ESRCH: unknown child handle".to_string());
    };
    let (err, result, _) = std::rt::wasm::OverlappedFuture::new(move |ov| unsafe {
        std::abi::imports::process_wait(ov, handle);
    })
    .await;
    if let Some(entry) = CHILDREN.with(|m| m.borrow_mut().remove(&id)) {
        if entry.child_handle != 0 {
            unsafe { std::abi::imports::handle_close(entry.child_handle) };
        }
        if entry.in_handle != 0 {
            unsafe { std::abi::imports::handle_close(entry.in_handle) };
        }
        if entry.out_handle != 0 {
            unsafe { std::abi::imports::handle_close(entry.out_handle) };
        }
        if entry.err_handle != 0 {
            unsafe { std::abi::imports::handle_close(entry.err_handle) };
        }
    }
    if err != 0 {
        return Err(format!("process_wait failed (errno {err})"));
    }
    let high = (result >> 32) as i32;
    let low = (result & 0xFFFF_FFFF) as i32;
    Ok(if high != 0 || low == 0 { high } else { low })
}

fn extract_str_array(val: &JsValue, ctx: &mut Context) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(obj) = val.as_object() {
        if let Ok(len_val) = obj.get(js_string!("length"), ctx) {
            let len = len_val.to_u32(ctx).unwrap_or(0);
            for i in 0..len {
                if let Ok(v) = obj.get(i, ctx)
                    && let Ok(s) = v.to_string(ctx)
                {
                    out.push(s.to_std_string_escaped());
                }
            }
        }
    }
    out
}

fn extract_env_pairs(val: &JsValue, ctx: &mut Context) -> Vec<(String, String)> {
    let mut out = Vec::new();
    if let Some(obj) = val.as_object() {
        if let Ok(keys) = obj.own_property_keys(ctx) {
            for k in keys {
                if let boa_engine::property::PropertyKey::String(ks) = k {
                    if let Ok(v) = obj.get(ks.clone(), ctx)
                        && !v.is_undefined()
                        && let Ok(vs) = v.to_string(ctx)
                    {
                        out.push((ks.to_std_string_escaped(), vs.to_std_string_escaped()));
                    }
                }
            }
        }
    }
    out
}

fn child_spawn_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let program = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let argv = extract_str_array(args.get_or_undefined(1), ctx);
    let env = extract_env_pairs(args.get_or_undefined(2), ctx);
    let cwd = args.get(3).and_then(|v| {
        if v.is_undefined() || v.is_null() {
            None
        } else {
            v.to_string(ctx).ok().map(|s| s.to_std_string_escaped())
        }
    });
    event_loop::spawn_promise(
        ctx,
        spawn_child_raw(program, argv, env, cwd),
        |(id, has_in, has_out, has_err), ctx| {
            Ok(ObjectInitializer::new(ctx)
                .property(js_string!("id"), JsValue::from(id), Attribute::all())
                .property(js_string!("hasIn"), JsValue::from(has_in), Attribute::all())
                .property(js_string!("hasOut"), JsValue::from(has_out), Attribute::all())
                .property(js_string!("hasErr"), JsValue::from(has_err), Attribute::all())
                .build()
                .into())
        },
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn child_wait_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    event_loop::spawn_promise(
        ctx,
        wait_child_raw(id),
        |code, _| Ok(JsValue::from(code)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn child_read_stream_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let is_stderr = args.get(1).is_some_and(|v| v.to_boolean());
    let handle = CHILDREN.with(|m| {
        m.borrow()
            .get(&id)
            .map(|e| if is_stderr { e.err_handle } else { e.out_handle })
            .unwrap_or(0)
    });
    event_loop::spawn_promise(
        ctx,
        read_handle_chunk(handle, 16384),
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn child_kill(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let sig = args.get(1).and_then(|v| v.to_u32(ctx).ok()).unwrap_or(15);
    let handle = CHILDREN.with(|m| m.borrow().get(&id).map(|e| e.child_handle));
    if let Some(h) = handle {
        unsafe {
            std::abi::imports::process_signal(h, sig);
        }
        Ok(JsValue::from(true))
    } else {
        Ok(JsValue::from(false))
    }
}

fn child_spawn_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let program = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let argv = extract_str_array(args.get_or_undefined(1), ctx);
    let env = extract_env_pairs(args.get_or_undefined(2), ctx);
    let cwd = args.get(3).and_then(|v| {
        if v.is_undefined() || v.is_null() {
            None
        } else {
            v.to_string(ctx).ok().map(|s| s.to_std_string_escaped())
        }
    });
    ctx.suspend_sync_io(async move {
        let res = async {
            let (id, _hi, has_out, has_err) = spawn_child_raw(program, argv, env, cwd).await?;
            let mut stdout_bytes = Vec::new();
            let mut stderr_bytes = Vec::new();
            if has_out {
                let h = CHILDREN.with(|m| m.borrow().get(&id).map(|e| e.out_handle).unwrap_or(0));
                loop {
                    let chunk = read_handle_chunk(h, 16384).await?;
                    if chunk.is_empty() {
                        break;
                    }
                    stdout_bytes.extend_from_slice(&chunk);
                }
            }
            if has_err {
                let h = CHILDREN.with(|m| m.borrow().get(&id).map(|e| e.err_handle).unwrap_or(0));
                loop {
                    let chunk = read_handle_chunk(h, 16384).await?;
                    if chunk.is_empty() {
                        break;
                    }
                    stderr_bytes.extend_from_slice(&chunk);
                }
            }
            let status = wait_child_raw(id).await?;
            Ok::<(i32, Vec<u8>, Vec<u8>), String>((status, stdout_bytes, stderr_bytes))
        }
        .await;
        Box::new(move |ctx: &mut Context| match res {
            Ok((status, out, err)) => {
                let out_u8 = JsUint8Array::from_iter(out, ctx)?;
                let err_u8 = JsUint8Array::from_iter(err, ctx)?;
                Ok(ObjectInitializer::new(ctx)
                    .property(js_string!("status"), JsValue::from(status), Attribute::all())
                    .property(js_string!("stdout"), out_u8, Attribute::all())
                    .property(js_string!("stderr"), err_u8, Attribute::all())
                    .build()
                    .into())
            }
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn proc_inspect_promise_state(
    _this: &JsValue,
    args: &[JsValue],
    ctx: &mut Context,
) -> JsResult<JsValue> {
    let val = args.get_or_undefined(0);
    if let Some(obj) = val.as_object()
        && let Ok(p) = JsPromise::from_object(obj.clone())
    {
        return match p.state() {
            PromiseState::Pending => Ok(ObjectInitializer::new(ctx)
                .property(js_string!("state"), JsValue::from(js_string!("pending")), Attribute::all())
                .build()
                .into()),
            PromiseState::Fulfilled(v) => Ok(ObjectInitializer::new(ctx)
                .property(js_string!("state"), JsValue::from(js_string!("fulfilled")), Attribute::all())
                .property(js_string!("value"), v, Attribute::all())
                .build()
                .into()),
            PromiseState::Rejected(r) => Ok(ObjectInitializer::new(ctx)
                .property(js_string!("state"), JsValue::from(js_string!("rejected")), Attribute::all())
                .property(js_string!("value"), r, Attribute::all())
                .build()
                .into()),
        };
    }
    Ok(JsValue::null())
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
    exec_argv: &[String],
) -> (JsObject, JsObject) {
    let argv_arr = JsArray::from_iter(
        js_argv.iter().map(|a| JsValue::from(js_string!(a.as_str()))),
        ctx,
    );
    let exec_argv_arr = JsArray::from_iter(
        exec_argv
            .iter()
            .map(|a| JsValue::from(js_string!(a.as_str()))),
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
        .property(
            js_string!("platform"),
            JsValue::from(js_string!(platform)),
            Attribute::all(),
        )
        .property(
            js_string!("arch"),
            JsValue::from(js_string!(arch)),
            Attribute::all(),
        )
        .property(
            js_string!("homedir"),
            JsValue::from(js_string!(homedir)),
            Attribute::all(),
        )
        .property(
            js_string!("tmpdir"),
            JsValue::from(js_string!(tmpdir)),
            Attribute::all(),
        )
        .property(
            js_string!("hostname"),
            JsValue::from(js_string!(hostname)),
            Attribute::all(),
        )
        .property(
            js_string!("eol"),
            JsValue::from(js_string!(eol)),
            Attribute::all(),
        )
        .build();

    let proc_obj = ObjectInitializer::new(ctx)
        .property(js_string!("argv"), argv_arr, Attribute::all())
        .property(js_string!("execArgv"), exec_argv_arr, Attribute::all())
        .property(
            js_string!("platform"),
            JsValue::from(js_string!(platform)),
            Attribute::all(),
        )
        .property(
            js_string!("arch"),
            JsValue::from(js_string!(arch)),
            Attribute::all(),
        )
        .property(js_string!("env"), env_obj, Attribute::all())
        .function(
            NativeFunction::from_fn_ptr(proc_stdout_write),
            js_string!("stdoutWrite"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_stderr_write),
            js_string!("stderrWrite"),
            1,
        )
        .function(NativeFunction::from_fn_ptr(proc_cwd), js_string!("cwd"), 0)
        .function(
            NativeFunction::from_fn_ptr(proc_chdir),
            js_string!("chdir"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_exit),
            js_string!("exit"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_hrtime_ns),
            js_string!("hrtimeNs"),
            0,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_hrtime_bigint),
            js_string!("hrtimeBigInt"),
            0,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_uptime),
            js_string!("uptime"),
            0,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_isatty),
            js_string!("isTTY"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_tty_size),
            js_string!("ttySize"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_tty_set_raw_mode),
            js_string!("ttySetRawMode"),
            2,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_stdin_read),
            js_string!("stdinRead"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_signal_wait),
            js_string!("signalWait"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(child_spawn_async),
            js_string!("childSpawn"),
            3,
        )
        .function(
            NativeFunction::from_fn_ptr(child_wait_async),
            js_string!("childWait"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(child_read_stream_async),
            js_string!("childReadStream"),
            2,
        )
        .function(
            NativeFunction::from_fn_ptr(child_kill),
            js_string!("childKill"),
            2,
        )
        .function(
            NativeFunction::from_fn_ptr(proc_inspect_promise_state),
            js_string!("inspectPromiseState"),
            1,
        )
        .function(
            NativeFunction::from_fn_ptr(child_spawn_sync),
            js_string!("childSpawnSync"),
            3,
        )
        .build();

    (proc_obj, sys_obj)
}
