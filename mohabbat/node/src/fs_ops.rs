use boa_engine::{
    Context, JsArgs, JsNativeError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::{
        ObjectInitializer,
        builtins::{JsArray, JsUint8Array},
    },
    property::Attribute,
    vm::SyncIoContinuation,
};
use std::fs::{File, OpenOptions};
use std::io::{AsyncRead, AsyncWrite};

use crate::event_loop;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn path_remove(
        overlapped: *mut std::abi::Overlapped,
        path_ptr: *const u8,
        path_len: u32,
        flags: u32,
    );
    fn path_mkdir(
        overlapped: *mut std::abi::Overlapped,
        path_ptr: *const u8,
        path_len: u32,
        mode: u32,
    );
    fn path_rename(
        overlapped: *mut std::abi::Overlapped,
        old_ptr: *const u8,
        old_len: u32,
        new_ptr: *const u8,
        new_len: u32,
    );
}

#[derive(Clone, Copy)]
struct StatInfo {
    size: u64,
    mode: u32,
    is_file: bool,
    is_dir: bool,
    is_symlink: bool,
    mtime_ms: f64,
    atime_ms: f64,
    ctime_ms: f64,
    birthtime_ms: f64,
}

impl StatInfo {
    fn to_js(&self, ctx: &mut Context) -> JsObject {
        ObjectInitializer::new(ctx)
            .property(js_string!("size"), JsValue::from(self.size as f64), Attribute::all())
            .property(js_string!("mode"), JsValue::from(self.mode), Attribute::all())
            .property(js_string!("_isFile"), JsValue::from(self.is_file), Attribute::all())
            .property(js_string!("_isDirectory"), JsValue::from(self.is_dir), Attribute::all())
            .property(js_string!("_isSymbolicLink"), JsValue::from(self.is_symlink), Attribute::all())
            .property(js_string!("mtimeMs"), JsValue::from(self.mtime_ms), Attribute::all())
            .property(js_string!("atimeMs"), JsValue::from(self.atime_ms), Attribute::all())
            .property(js_string!("ctimeMs"), JsValue::from(self.ctime_ms), Attribute::all())
            .property(js_string!("birthtimeMs"), JsValue::from(self.birthtime_ms), Attribute::all())
            .build()
    }
}

fn extract_bytes_arg(val: &JsValue, ctx: &mut Context) -> JsResult<Vec<u8>> {
    if let Some(obj) = val.as_object() {
        if let Ok(arr) = JsUint8Array::from_object(obj.clone()) {
            let len = arr.length(ctx)?;
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                let b = arr.get(i, ctx)?.to_u32(ctx)? as u8;
                out.push(b);
            }
            return Ok(out);
        }
    }
    Ok(val.to_string(ctx)?.to_std_string_escaped().into_bytes())
}

fn is_utf8_encoding(val: Option<&JsValue>, ctx: &mut Context) -> bool {
    let Some(v) = val else { return false };
    if v.is_undefined() || v.is_null() {
        return false;
    }
    if let Some(s) = v.as_string() {
        let enc = s.to_std_string_escaped();
        return enc.eq_ignore_ascii_case("utf8") || enc.eq_ignore_ascii_case("utf-8");
    }
    if let Some(obj) = v.as_object()
        && let Ok(enc_val) = obj.get(js_string!("encoding"), ctx)
        && let Some(s) = enc_val.as_string()
    {
        let enc = s.to_std_string_escaped();
        return enc.eq_ignore_ascii_case("utf8") || enc.eq_ignore_ascii_case("utf-8");
    }
    false
}

pub async fn read_file_bytes(path: String) -> Result<Vec<u8>, String> {
    let mut file = File::open(&path)
        .await
        .map_err(|e| format!("ENOENT: no such file or directory, open '{path}' ({e})"))?;
    let mut out = Vec::new();
    loop {
        let (res, buf) = file.read(Vec::with_capacity(8192)).await;
        match res {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(e) => return Err(format!("EIO: read '{path}' failed ({e})")),
        }
    }
    Ok(out)
}

async fn write_file_bytes(path: String, data: Vec<u8>, append: bool) -> Result<(), String> {
    let mut opts = OpenOptions::new();
    opts.write(true).create(true);
    if append {
        opts.append(true);
    } else {
        opts.truncate(true);
    }
    let mut file = opts
        .open(&path)
        .await
        .map_err(|e| format!("EIO: open '{path}' failed ({e})"))?;
    let mut off = 0;
    while off < data.len() {
        let chunk = data[off..].to_vec();
        let (res, _) = file.write(chunk).await;
        match res {
            Ok(0) => return Err(format!("EIO: short write on '{path}'")),
            Ok(n) => off += n,
            Err(e) => return Err(format!("EIO: write '{path}' failed ({e})")),
        }
    }
    Ok(())
}

async fn stat_path(path: String) -> Result<StatInfo, String> {
    let meta = std::fs::metadata(&path)
        .await
        .map_err(|e| format!("ENOENT: stat '{path}' failed ({e})"))?;
    Ok(StatInfo {
        size: meta.len(),
        mode: meta.mode(),
        is_file: meta.is_file(),
        is_dir: meta.is_dir(),
        is_symlink: (meta.mode() & 0o170000) == 0o120000,
        mtime_ms: (meta.modified_ns() as f64) / 1_000_000.0,
        atime_ms: (meta.accessed_ns() as f64) / 1_000_000.0,
        ctime_ms: (meta.modified_ns() as f64) / 1_000_000.0,
        birthtime_ms: (meta.created_ns() as f64) / 1_000_000.0,
    })
}

async fn readdir_path(path: String) -> Result<Vec<String>, String> {
    let rd = std::fs::read_dir(&path)
        .await
        .map_err(|e| format!("ENOENT: scandir '{path}' failed ({e})"))?;
    let mut names = Vec::new();
    for entry in rd {
        if let Ok(e) = entry {
            names.push(e.file_name().to_string());
        }
    }
    Ok(names)
}

async fn mkdir_path(path: String, recursive: bool) -> Result<(), String> {
    if !recursive {
        let bytes = path.as_bytes().to_vec();
        let len = bytes.len() as u32;
        let (err, _, _, _) =
            std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                path_mkdir(ov, ptr, len, 0o755);
            })
            .await;
        if err == 0 {
            return Ok(());
        }
        return Err(format!("mkdir '{path}' failed: errno {err}"));
    }

    let mut acc = String::new();
    let is_abs = path.starts_with('/') || path.starts_with('\\');
    if is_abs {
        acc.push('/');
    }
    for part in path.split(['/', '\\']) {
        if part.is_empty() {
            continue;
        }
        if !acc.is_empty() && !acc.ends_with('/') {
            acc.push('/');
        }
        acc.push_str(part);
        let bytes = acc.as_bytes().to_vec();
        let len = bytes.len() as u32;
        let (err, _, _, _) =
            std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                path_mkdir(ov, ptr, len, 0o755);
            })
            .await;
        // 0 = ok, 20 = ERROR_EXIST
        if err != 0 && err != 20 {
            return Err(format!("mkdir '{acc}' failed: errno {err}"));
        }
    }
    Ok(())
}

async fn remove_path(path: String, flags: u32) -> Result<(), String> {
    let bytes = path.as_bytes().to_vec();
    let len = bytes.len() as u32;
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
            path_remove(ov, ptr, len, flags);
        })
        .await;
    if err == 0 {
        Ok(())
    } else {
        Err(format!("remove '{path}' failed: errno {err}"))
    }
}

async fn rename_path(old_path: String, new_path: String) -> Result<(), String> {
    let old_len = old_path.len();
    let new_len = new_path.len();
    let mut combined = Vec::with_capacity(old_len + new_len);
    combined.extend_from_slice(old_path.as_bytes());
    combined.extend_from_slice(new_path.as_bytes());
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            path_rename(
                ov,
                ptr,
                old_len as u32,
                ptr.add(old_len),
                new_len as u32,
            );
        })
        .await;
    if err == 0 {
        Ok(())
    } else {
        Err(format!("rename '{old_path}' -> '{new_path}' failed: errno {err}"))
    }
}

// ── Synchronous bindings (via Boa linear-memory Suspend) ─────────────────────

fn fs_read_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let utf8 = is_utf8_encoding(args.get(1), ctx);
    ctx.suspend_sync_io(async move {
        let res = read_file_bytes(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(bytes) => {
                if utf8 {
                    let s = String::from_utf8_lossy(&bytes);
                    Ok(JsValue::from(js_string!(s.as_ref())))
                } else {
                    Ok(JsUint8Array::from_iter(bytes, ctx)?.into())
                }
            }
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_write_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = write_file_bytes(path, data, false).await;
        Box::new(move |_ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_append_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = write_file_bytes(path, data, true).await;
        Box::new(move |_ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_stat_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = stat_path(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(st) => Ok(st.to_js(ctx).into()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_exists_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let exists = std::fs::metadata(&path).await.is_ok();
        Box::new(move |_ctx: &mut Context| Ok(JsValue::from(exists))) as SyncIoContinuation
    })
}

fn fs_readdir_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = readdir_path(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(names) => {
                let arr = JsArray::from_iter(
                    names.into_iter().map(|n| JsValue::from(js_string!(n))),
                    ctx,
                );
                Ok(arr.into())
            }
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_mkdir_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args
        .get(1)
        .and_then(|v| v.as_object())
        .and_then(|o| o.get(js_string!("recursive"), ctx).ok())
        .is_some_and(|v| v.to_boolean());
    ctx.suspend_sync_io(async move {
        let res = mkdir_path(path, recursive).await;
        Box::new(move |_ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_unlink_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = remove_path(path, 0).await;
        Box::new(move |_ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

fn fs_rename_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let old_path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let new_path = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = rename_path(old_path, new_path).await;
        Box::new(move |_ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(msg) => Err(JsNativeError::error().with_message(msg).into()),
        }) as SyncIoContinuation
    })
}

// ── Asynchronous Promise bindings ────────────────────────────────────────────

fn fs_read_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let utf8 = is_utf8_encoding(args.get(1), ctx);
    event_loop::spawn_promise(ctx, read_file_bytes(path), move |bytes, ctx| {
        if utf8 {
            let s = String::from_utf8_lossy(&bytes);
            Ok(JsValue::from(js_string!(s.as_ref())))
        } else {
            Ok(JsUint8Array::from_iter(bytes, ctx)?.into())
        }
    })
}

fn fs_write_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    event_loop::spawn_promise(ctx, write_file_bytes(path, data, false), |(), _| {
        Ok(JsValue::undefined())
    })
}

fn fs_stat_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(ctx, stat_path(path), |st, ctx| Ok(st.to_js(ctx).into()))
}

fn fs_readdir_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(ctx, readdir_path(path), |names, ctx| {
        let arr = JsArray::from_iter(
            names.into_iter().map(|n| JsValue::from(js_string!(n))),
            ctx,
        );
        Ok(arr.into())
    })
}

fn fs_mkdir_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args
        .get(1)
        .and_then(|v| v.as_object())
        .and_then(|o| o.get(js_string!("recursive"), ctx).ok())
        .is_some_and(|v| v.to_boolean());
    event_loop::spawn_promise(ctx, mkdir_path(path, recursive), |(), _| {
        Ok(JsValue::undefined())
    })
}

fn fs_unlink_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(ctx, remove_path(path, 0), |(), _| Ok(JsValue::undefined()))
}

fn fs_rename_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let old_path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let new_path = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(ctx, rename_path(old_path, new_path), |(), _| {
        Ok(JsValue::undefined())
    })
}

pub fn build_fs_object(ctx: &mut Context) -> JsObject {
    ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(fs_read_file_sync), js_string!("readFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_write_file_sync), js_string!("writeFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_append_file_sync), js_string!("appendFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_stat_sync), js_string!("statSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_exists_sync), js_string!("existsSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_readdir_sync), js_string!("readdirSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_mkdir_sync), js_string!("mkdirSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_unlink_sync), js_string!("unlinkSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rename_sync), js_string!("renameSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_read_file_async), js_string!("readFile"), 2)
        .function(NativeFunction::from_fn_ptr(fs_write_file_async), js_string!("writeFile"), 2)
        .function(NativeFunction::from_fn_ptr(fs_stat_async), js_string!("stat"), 1)
        .function(NativeFunction::from_fn_ptr(fs_readdir_async), js_string!("readdir"), 1)
        .function(NativeFunction::from_fn_ptr(fs_mkdir_async), js_string!("mkdir"), 2)
        .function(NativeFunction::from_fn_ptr(fs_unlink_async), js_string!("unlink"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rename_async), js_string!("rename"), 2)
        .build()
}
