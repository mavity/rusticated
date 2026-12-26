use boa_engine::{
    Context, JsArgs, JsError, JsNativeError, JsObject, JsResult, JsValue, NativeFunction,
    js_string,
    object::{
        ObjectInitializer,
        builtins::{JsArray, JsUint8Array},
    },
    property::Attribute,
    vm::SyncIoContinuation,
};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{AsyncRead, AsyncWrite, ErrorKind};

use crate::event_loop;

struct OpenFd {
    handle: u64,
    path: String,
}

std::thread_local! {
    static FD_TABLE: RefCell<HashMap<i32, OpenFd>> = RefCell::new(HashMap::new());
    static NEXT_FD: Cell<i32> = Cell::new(3);
}

fn alloc_fd(handle: u64, path: String) -> i32 {
    let fd = NEXT_FD.with(|n| {
        let cur = n.get();
        n.set(cur.wrapping_add(1).max(3));
        cur
    });
    FD_TABLE.with(|t| t.borrow_mut().insert(fd, OpenFd { handle, path }));
    fd
}

fn lookup_fd(fd: i32) -> Option<(u64, String)> {
    FD_TABLE.with(|t| t.borrow().get(&fd).map(|e| (e.handle, e.path.clone())))
}

fn remove_fd(fd: i32) -> Option<OpenFd> {
    FD_TABLE.with(|t| t.borrow_mut().remove(&fd))
}

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn path_stat(
        overlapped: *mut std::abi::Overlapped,
        path_ptr: *const u8,
        path_len: u32,
        flags: u32,
        out_ptr: *mut u8,
        out_len: u32,
    );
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
    fn path_readlink(
        overlapped: *mut std::abi::Overlapped,
        path_ptr: *const u8,
        path_len: u32,
        out_ptr: *mut u8,
        out_len: u32,
    );
    fn path_symlink(
        overlapped: *mut std::abi::Overlapped,
        target_ptr: *const u8,
        target_len: u32,
        link_ptr: *const u8,
        link_len: u32,
        flags: u32,
    );
    fn path_chmod(
        overlapped: *mut std::abi::Overlapped,
        path_ptr: *const u8,
        path_len: u32,
        mode: u32,
    );
}

const PATH_REMOVE_FLAG_DIR: u32 = 1 << 0;

pub struct FsError {
    pub code: &'static str,
    pub errno: i32,
    pub syscall: &'static str,
    pub path: String,
    pub message: String,
}

impl FsError {
    fn from_pal_errno(errno: u32, syscall: &'static str, path: &str) -> Self {
        let code = match errno {
            2 => "EACCES",
            6 => "EAGAIN",
            8 => "EBADF",
            11 => "ECANCELED",
            20 => "EEXIST",
            28 => "EINVAL",
            29 => "EIO",
            31 => "EISDIR",
            44 => "ENOENT",
            48 => "ENOMEM",
            52 => "ENOSYS",
            54 => "ENOTDIR",
            55 => "ENOTEMPTY",
            63 => "EPERM",
            64 => "EPIPE",
            69 => "EROFS",
            _ => "EIO",
        };
        Self {
            code,
            errno: -(errno as i32),
            syscall,
            path: path.to_string(),
            message: format!("{code}: {syscall} '{path}' (errno {errno})"),
        }
    }

    fn from_io(err: std::io::Error, syscall: &'static str, path: &str) -> Self {
        let (code, errno) = match err.kind() {
            ErrorKind::NotFound => ("ENOENT", -2),
            ErrorKind::PermissionDenied => ("EACCES", -13),
            ErrorKind::AlreadyExists => ("EEXIST", -17),
            ErrorKind::InvalidInput => ("EINVAL", -22),
            ErrorKind::BrokenPipe => ("EPIPE", -32),
            _ => {
                let raw = err.raw_os_error().unwrap_or(29) as u32;
                return Self::from_pal_errno(raw, syscall, path);
            }
        };
        Self {
            code,
            errno,
            syscall,
            path: path.to_string(),
            message: format!("{code}: {syscall} '{path}' ({err})"),
        }
    }

    pub fn to_js_error(&self, ctx: &mut Context) -> JsError {
        let err = JsError::from_native(JsNativeError::error().with_message(self.message.clone()));
        let val = err.to_opaque(ctx);
        if let Some(obj) = val.as_object() {
            let _ = obj.set(js_string!("code"), JsValue::from(js_string!(self.code)), false, ctx);
            let _ = obj.set(js_string!("errno"), JsValue::from(self.errno), false, ctx);
            let _ = obj.set(
                js_string!("syscall"),
                JsValue::from(js_string!(self.syscall)),
                false,
                ctx,
            );
            let _ = obj.set(
                js_string!("path"),
                JsValue::from(js_string!(self.path.as_str())),
                false,
                ctx,
            );
        }
        JsError::from_opaque(val)
    }
}

#[derive(Clone, Copy)]
struct StatInfo {
    kind: u32,
    size: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    nlink: u64,
    ino: u64,
    dev: u64,
    rdev: u64,
    blksize: i64,
    blocks: i64,
    mtime_ms: f64,
    atime_ms: f64,
    ctime_ms: f64,
    birthtime_ms: f64,
}

impl StatInfo {
    fn from_abi(s: std::abi::AbiStat) -> Self {
        Self {
            kind: s.kind,
            size: s.size,
            mode: s.mode,
            uid: s.uid,
            gid: s.gid,
            nlink: s.nlink,
            ino: s.inode,
            dev: s.dev,
            rdev: s.rdev,
            blksize: s.blksize,
            blocks: s.blocks,
            mtime_ms: (s.modified_ns as f64) / 1_000_000.0,
            atime_ms: (s.accessed_ns as f64) / 1_000_000.0,
            ctime_ms: (s.changed_ns as f64) / 1_000_000.0,
            birthtime_ms: (s.created_ns as f64) / 1_000_000.0,
        }
    }

    fn to_js(&self, ctx: &mut Context) -> JsObject {
        ObjectInitializer::new(ctx)
            .property(js_string!("size"), JsValue::from(self.size as f64), Attribute::all())
            .property(js_string!("mode"), JsValue::from(self.mode), Attribute::all())
            .property(js_string!("uid"), JsValue::from(self.uid), Attribute::all())
            .property(js_string!("gid"), JsValue::from(self.gid), Attribute::all())
            .property(js_string!("nlink"), JsValue::from(self.nlink as f64), Attribute::all())
            .property(js_string!("ino"), JsValue::from(self.ino as f64), Attribute::all())
            .property(js_string!("dev"), JsValue::from(self.dev as f64), Attribute::all())
            .property(js_string!("rdev"), JsValue::from(self.rdev as f64), Attribute::all())
            .property(js_string!("blksize"), JsValue::from(self.blksize as f64), Attribute::all())
            .property(js_string!("blocks"), JsValue::from(self.blocks as f64), Attribute::all())
            .property(js_string!("_kind"), JsValue::from(self.kind), Attribute::all())
            .property(
                js_string!("_isFile"),
                JsValue::from(self.kind == 1),
                Attribute::all(),
            )
            .property(
                js_string!("_isDirectory"),
                JsValue::from(self.kind == 2),
                Attribute::all(),
            )
            .property(
                js_string!("_isSymbolicLink"),
                JsValue::from(self.kind == 3 || (self.mode & 0o170000) == 0o120000),
                Attribute::all(),
            )
            .property(js_string!("mtimeMs"), JsValue::from(self.mtime_ms), Attribute::all())
            .property(js_string!("atimeMs"), JsValue::from(self.atime_ms), Attribute::all())
            .property(js_string!("ctimeMs"), JsValue::from(self.ctime_ms), Attribute::all())
            .property(
                js_string!("birthtimeMs"),
                JsValue::from(self.birthtime_ms),
                Attribute::all(),
            )
            .build()
    }
}

fn extract_bytes_arg(val: &JsValue, ctx: &mut Context) -> JsResult<Vec<u8>> {
    if let Some(obj) = val.as_object() {
        if let Ok(arr) = JsUint8Array::from_object(obj.clone()) {
            let len = arr.length(ctx)?;
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(arr.get(i, ctx)?.to_u32(ctx)? as u8);
            }
            return Ok(out);
        }
    }
    Ok(val.to_string(ctx)?.to_std_string_escaped().into_bytes())
}

pub async fn read_file_bytes(path: String) -> Result<Vec<u8>, FsError> {
    let mut file = File::open(&path)
        .await
        .map_err(|e| FsError::from_io(e, "open", &path))?;
    let mut out = Vec::new();
    loop {
        let (res, buf) = file.read(Vec::with_capacity(16384)).await;
        match res {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(e) => return Err(FsError::from_io(e, "read", &path)),
        }
    }
    Ok(out)
}

pub async fn write_file_bytes_pub(path: String, data: Vec<u8>) -> Result<(), FsError> {
    write_file_bytes(path, data, false).await
}

async fn write_file_bytes(path: String, data: Vec<u8>, append: bool) -> Result<(), FsError> {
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
        .map_err(|e| FsError::from_io(e, "open", &path))?;
    let mut off = 0;
    while off < data.len() {
        let chunk = data[off..].to_vec();
        let (res, _) = file.write(chunk).await;
        match res {
            Ok(0) => return Err(FsError::from_pal_errno(29, "write", &path)),
            Ok(n) => off += n,
            Err(e) => return Err(FsError::from_io(e, "write", &path)),
        }
    }
    Ok(())
}

pub async fn is_file(path: &str) -> bool {
    stat_path_raw(path.to_string(), false)
        .await
        .is_ok_and(|st| st.kind == 1)
}

async fn stat_path_raw(path: String, nofollow: bool) -> Result<StatInfo, FsError> {
    let syscall = if nofollow { "lstat" } else { "stat" };
    let path_len = path.len();
    let stat_size = core::mem::size_of::<std::abi::AbiStat>();
    let mut combined = vec![0u8; path_len + stat_size];
    combined[..path_len].copy_from_slice(path.as_bytes());
    let flags = if nofollow {
        std::abi::STAT_FLAG_NOFOLLOW
    } else {
        0
    };
    let (err, _result_ext, _, buf) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            path_stat(
                ov,
                ptr,
                path_len as u32,
                flags,
                ptr.add(path_len),
                stat_size as u32,
            );
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, syscall, &path));
    }
    let mut abi_stat = std::abi::AbiStat::default();
    unsafe {
        core::ptr::copy_nonoverlapping(
            buf.as_ptr().add(path_len),
            core::ptr::from_mut(&mut abi_stat).cast::<u8>(),
            stat_size,
        );
    }
    Ok(StatInfo::from_abi(abi_stat))
}

async fn readdir_path(path: String) -> Result<Vec<(String, u32)>, FsError> {
    let bytes = path.as_bytes().to_vec();
    let len = bytes.len() as u32;
    let (err, handle, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
            std::abi::imports::path_open(ov, ptr, len, 0x2000);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "scandir", &path));
    }

    let mut all = Vec::new();
    loop {
        let buf = vec![0u8; 4096];
        let (rerr, rlen, _, out) =
            std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, cap| unsafe {
                std::abi::imports::dir_read(ov, handle, ptr, cap as u32);
            })
            .await;
        if rerr != 0 {
            unsafe {
                std::abi::imports::handle_close(handle);
            }
            return Err(FsError::from_pal_errno(rerr, "scandir", &path));
        }
        if rlen == 0 {
            break;
        }
        all.extend_from_slice(&out[..(rlen as usize).min(out.len())]);
    }
    unsafe {
        std::abi::imports::handle_close(handle);
    }

    // Parse Mohabbat dir_read wire format: [1-byte kind/attr][utf8 name][\0].
    let mut entries = Vec::new();
    let mut start = 0usize;
    for (i, &b) in all.iter().enumerate() {
        if b == 0 {
            if i > start + 1 {
                let raw_kind = all[start];
                let kind = if raw_kind == 2 || (raw_kind & 0x10) != 0 {
                    2
                } else if raw_kind == 3 {
                    3
                } else {
                    1
                };
                let name = String::from_utf8_lossy(&all[start + 1..i]).into_owned();
                if name != "." && name != ".." {
                    entries.push((name, kind));
                }
            }
            start = i + 1;
        }
    }
    Ok(entries)
}

async fn mkdir_path(path: String, recursive: bool, mode: u32) -> Result<(), FsError> {
    if !recursive {
        let bytes = path.as_bytes().to_vec();
        let len = bytes.len() as u32;
        let (err, _, _, _) =
            std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                path_mkdir(ov, ptr, len, mode);
            })
            .await;
        if err == 0 {
            return Ok(());
        }
        return Err(FsError::from_pal_errno(err, "mkdir", &path));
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
        // Skip Windows drive-letter roots like "C:" which cannot be created via mkdir.
        if acc.len() == 2
            && acc.as_bytes()[0].is_ascii_alphabetic()
            && acc.as_bytes()[1] == b':'
        {
            continue;
        }
        let bytes = acc.as_bytes().to_vec();
        let len = bytes.len() as u32;
        let (err, _, _, _) =
            std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                path_mkdir(ov, ptr, len, mode);
            })
            .await;
        if err != 0 && err != 20 {
            return Err(FsError::from_pal_errno(err, "mkdir", &acc));
        }
    }
    Ok(())
}

async fn remove_path(path: String, flags: u32) -> Result<(), FsError> {
    let syscall = if (flags & PATH_REMOVE_FLAG_DIR) != 0 {
        "rmdir"
    } else {
        "unlink"
    };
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
        Err(FsError::from_pal_errno(err, syscall, &path))
    }
}

async fn rm_recursive_path(path: String, recursive: bool, force: bool) -> Result<(), FsError> {
    let st = match stat_path_raw(path.clone(), true).await {
        Ok(s) => s,
        Err(e) => {
            if force && e.code == "ENOENT" {
                return Ok(());
            }
            return Err(e);
        }
    };
    if st.kind != 2 {
        return remove_path(path, 0).await;
    }
    if !recursive {
        return Err(FsError::from_pal_errno(31, "rm", &path));
    }
    // Iterative DFS directory deletion (avoids async recursion Box overhead).
    let mut stack: Vec<(String, bool)> = vec![(path, false)];
    while let Some((cur, visited)) = stack.pop() {
        if visited {
            remove_path(cur, PATH_REMOVE_FLAG_DIR).await?;
            continue;
        }
        stack.push((cur.clone(), true));
        let entries = readdir_path(cur.clone()).await?;
        for (name, kind) in entries {
            let child = if cur.ends_with('/') {
                format!("{cur}{name}")
            } else {
                format!("{cur}/{name}")
            };
            if kind == 2 {
                stack.push((child, false));
            } else {
                remove_path(child, 0).await?;
            }
        }
    }
    Ok(())
}

async fn rename_path(old_path: String, new_path: String) -> Result<(), FsError> {
    let old_len = old_path.len();
    let new_len = new_path.len();
    let mut combined = Vec::with_capacity(old_len + new_len);
    combined.extend_from_slice(old_path.as_bytes());
    combined.extend_from_slice(new_path.as_bytes());
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            path_rename(ov, ptr, old_len as u32, ptr.add(old_len), new_len as u32);
        })
        .await;
    if err == 0 {
        Ok(())
    } else {
        Err(FsError::from_pal_errno(err, "rename", &old_path))
    }
}

async fn readlink_path(path: String) -> Result<String, FsError> {
    let path_len = path.len();
    let out_cap = 4096usize;
    let mut combined = vec![0u8; path_len + out_cap];
    combined[..path_len].copy_from_slice(path.as_bytes());
    let (err, res_ext, _, buf) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            path_readlink(
                ov,
                ptr,
                path_len as u32,
                ptr.add(path_len),
                out_cap as u32,
            );
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "readlink", &path));
    }
    let n = (res_ext as usize).min(out_cap);
    Ok(String::from_utf8_lossy(&buf[path_len..path_len + n]).into_owned())
}

async fn symlink_path(target: String, link: String) -> Result<(), FsError> {
    let t_len = target.len();
    let l_len = link.len();
    let mut combined = Vec::with_capacity(t_len + l_len);
    combined.extend_from_slice(target.as_bytes());
    combined.extend_from_slice(link.as_bytes());
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            path_symlink(ov, ptr, t_len as u32, ptr.add(t_len), l_len as u32, 0);
        })
        .await;
    if err == 0 {
        Ok(())
    } else {
        Err(FsError::from_pal_errno(err, "symlink", &link))
    }
}

async fn chmod_path(path: String, mode: u32) -> Result<(), FsError> {
    let bytes = path.as_bytes().to_vec();
    let len = bytes.len() as u32;
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
            path_chmod(ov, ptr, len, mode);
        })
        .await;
    if err == 0 {
        Ok(())
    } else {
        Err(FsError::from_pal_errno(err, "chmod", &path))
    }
}

async fn copy_file_path(src: String, dst: String) -> Result<(), FsError> {
    let bytes = read_file_bytes(src).await?;
    write_file_bytes(dst, bytes, false).await
}

fn parse_open_flags(flags: &str) -> u32 {
    const O_WRONLY: u32 = 1;
    const O_RDWR: u32 = 2;
    const O_CREAT: u32 = 0x40;
    const O_EXCL: u32 = 0x80;
    const O_TRUNC: u32 = 0x200;
    const O_APPEND: u32 = 0x400;
    match flags {
        "r" | "rs" | "sr" => 0,
        "r+" | "rs+" | "sr+" => O_RDWR,
        "w" => O_WRONLY | O_CREAT | O_TRUNC,
        "wx" | "xw" => O_WRONLY | O_CREAT | O_EXCL | O_TRUNC,
        "w+" => O_RDWR | O_CREAT | O_TRUNC,
        "wx+" | "xw+" => O_RDWR | O_CREAT | O_EXCL | O_TRUNC,
        "a" | "as" | "sa" => O_WRONLY | O_CREAT | O_APPEND,
        "ax" | "xa" => O_WRONLY | O_CREAT | O_EXCL | O_APPEND,
        "a+" | "as+" | "sa+" => O_RDWR | O_CREAT | O_APPEND,
        "ax+" | "xa+" => O_RDWR | O_CREAT | O_EXCL | O_APPEND,
        _ => 0,
    }
}

async fn open_fd_path(path: String, flags: u32) -> Result<i32, FsError> {
    let bytes = path.as_bytes().to_vec();
    let len = bytes.len() as u32;
    let (err, handle, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
            std::abi::imports::path_open(ov, ptr, len, flags);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "open", &path));
    }
    Ok(alloc_fd(handle, path))
}

fn close_fd_sync_impl(fd: i32) -> Result<(), FsError> {
    let entry = remove_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "close", ""))?;
    unsafe {
        std::abi::imports::handle_close(entry.handle);
    }
    Ok(())
}

async fn read_fd_bytes(fd: i32, len: usize, position: Option<u64>) -> Result<Vec<u8>, FsError> {
    let (handle, path) = lookup_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "read", ""))?;
    let cap = len.min(16 * 1024 * 1024);
    let buf = vec![0u8; cap];
    let (err, res_ext, _, mut out) = if let Some(pos) = position {
        #[repr(C)]
        struct PositionalOv {
            ov: std::abi::Overlapped,
            offset: u64,
        }
        struct PosReadFut {
            handle: u64,
            buf: Vec<u8>,
            submitted: bool,
            pov: Box<PositionalOv>,
        }
        impl core::future::Future for PosReadFut {
            type Output = (u32, u64, Vec<u8>);
            fn poll(
                mut self: core::pin::Pin<&mut Self>,
                _cx: &mut core::task::Context<'_>,
            ) -> core::task::Poll<Self::Output> {
                if !self.submitted {
                    self.submitted = true;
                    let ptr = self.buf.as_mut_ptr();
                    let cap = self.buf.len() as u32;
                    let ov_ptr: *mut std::abi::Overlapped = &mut self.pov.ov;
                    let handle = self.handle;
                    unsafe {
                        std::abi::imports::read(ov_ptr, handle, ptr, cap);
                    }
                    if !self.pov.ov.is_complete() {
                        return core::task::Poll::Pending;
                    }
                }
                if self.pov.ov.is_complete() {
                    let err = self.pov.ov.error;
                    let ext = self.pov.ov.result_ext;
                    let out = core::mem::take(&mut self.buf);
                    core::task::Poll::Ready((err, ext, out))
                } else {
                    core::task::Poll::Pending
                }
            }
        }
        let mut pov = Box::new(PositionalOv {
            ov: std::abi::Overlapped::default(),
            offset: pos,
        });
        pov.ov.flags = std::abi::imports::READ_FLAG_POSITIONAL;
        let (e, r, b) = PosReadFut {
            handle,
            buf,
            submitted: false,
            pov,
        }
        .await;
        (e, r, 0u64, b)
    } else {
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, c| unsafe {
            std::abi::imports::read(ov, handle, ptr, c as u32);
        })
        .await
    };
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "read", &path));
    }
    out.truncate((res_ext as usize).min(cap));
    Ok(out)
}

async fn write_fd_bytes(fd: i32, data: Vec<u8>) -> Result<usize, FsError> {
    let (handle, path) = lookup_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "write", ""))?;
    let data_len = data.len() as u32;
    let (err, res_ext, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(data, move |ov, ptr, _cap| unsafe {
            std::abi::imports::write(ov, handle, ptr, data_len);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "write", &path));
    }
    Ok(res_ext as usize)
}

async fn fstat_fd_path(fd: i32) -> Result<StatInfo, FsError> {
    let (_handle, path) = lookup_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "fstat", ""))?;
    stat_path_raw(path, false).await
}

async fn ftruncate_fd_len(fd: i32, len: i64) -> Result<(), FsError> {
    let (handle, path) =
        lookup_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "ftruncate", ""))?;
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(Vec::new(), move |ov, _ptr, _cap| unsafe {
            std::abi::imports::handle_truncate(ov, handle, len);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "ftruncate", &path));
    }
    Ok(())
}

async fn truncate_path_len(path: String, len: i64) -> Result<(), FsError> {
    let fd = open_fd_path(path, 1).await?;
    let res = ftruncate_fd_len(fd, len).await;
    let _ = close_fd_sync_impl(fd);
    res
}

async fn link_path_raw(src: String, dst: String) -> Result<(), FsError> {
    let s_len = src.len();
    let d_len = dst.len();
    let mut combined = Vec::with_capacity(s_len + d_len);
    combined.extend_from_slice(src.as_bytes());
    combined.extend_from_slice(dst.as_bytes());
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(combined, move |ov, ptr, _cap| unsafe {
            std::abi::imports::path_link(ov, ptr, s_len as u32, ptr.add(s_len), d_len as u32, 0);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "link", &dst));
    }
    Ok(())
}

async fn utimes_path_raw(path: String, atime_sec: i64, atime_nsec: u32, mtime_sec: i64, mtime_nsec: u32) -> Result<(), FsError> {
    let bytes = path.as_bytes().to_vec();
    let len = bytes.len() as u32;
    let (err, _, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
            std::abi::imports::path_set_times(ov, ptr, len, atime_sec, atime_nsec, mtime_sec, mtime_nsec, 0);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "utime", &path));
    }
    Ok(())
}

async fn mkdtemp_path_raw(prefix: String) -> Result<String, FsError> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for _ in 0..16 {
        let mut rnd = [0u8; 6];
        unsafe {
            std::abi::imports::get_random(rnd.as_mut_ptr(), rnd.len() as u32);
        }
        let mut candidate = String::with_capacity(prefix.len() + 6);
        candidate.push_str(&prefix);
        for b in rnd {
            candidate.push(HEX[(b & 0x0F) as usize] as char);
        }
        match mkdir_path(candidate.clone(), false, 0o700).await {
            Ok(()) => return Ok(candidate),
            Err(e) if e.code == "EEXIST" => continue,
            Err(e) => return Err(e),
        }
    }
    Err(FsError::from_pal_errno(20, "mkdtemp", &prefix))
}

async fn watch_open_path(path: String) -> Result<i32, FsError> {
    match open_fd_path(path.clone(), 0x2000).await {
        Ok(fd) => Ok(fd),
        Err(_) => open_fd_path(path, 0).await,
    }
}

async fn watch_next_events(fd: i32) -> Result<Vec<(String, String)>, FsError> {
    let (handle, path) = lookup_fd(fd).ok_or_else(|| FsError::from_pal_errno(8, "watch", ""))?;
    let buf = vec![0u8; 4096];
    let (err, res_ext, _, out) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, c| unsafe {
            std::abi::imports::watch_read(ov, handle, ptr, c as u32);
        })
        .await;
    if err != 0 {
        return Err(FsError::from_pal_errno(err, "watch", &path));
    }
    let total = (res_ext as usize).min(out.len());
    let mut events = Vec::new();
    let mut off = 0usize;
    let hdr_size = core::mem::size_of::<std::abi::AbiWatchEvent>();
    while off + hdr_size <= total {
        let mut hdr = std::abi::AbiWatchEvent::default();
        unsafe {
            core::ptr::copy_nonoverlapping(
                out.as_ptr().add(off),
                core::ptr::from_mut(&mut hdr).cast::<u8>(),
                hdr_size,
            );
        }
        off += hdr_size;
        let plen = (hdr.path_len as usize).min(total.saturating_sub(off));
        let fname = String::from_utf8_lossy(&out[off..off + plen]).into_owned();
        off += plen;
        let event_type = if (hdr.events & (std::abi::WATCH_EVENT_CREATE | std::abi::WATCH_EVENT_REMOVE | std::abi::WATCH_EVENT_RENAME_FROM | std::abi::WATCH_EVENT_RENAME_TO)) != 0 {
            "rename"
        } else {
            "change"
        };
        events.push((event_type.to_string(), fname));
    }
    Ok(events)
}

fn readdir_entries_to_js(entries: Vec<(String, u32)>, with_types: bool, ctx: &mut Context) -> JsValue {
    if !with_types {
        let arr = JsArray::from_iter(
            entries
                .into_iter()
                .map(|(n, _)| JsValue::from(js_string!(n))),
            ctx,
        );
        return arr.into();
    }
    let mut vals: Vec<JsValue> = Vec::with_capacity(entries.len());
    for (n, k) in entries {
        vals.push(
            ObjectInitializer::new(ctx)
                .property(js_string!("name"), JsValue::from(js_string!(n)), Attribute::all())
                .property(js_string!("_kind"), JsValue::from(k), Attribute::all())
                .build()
                .into(),
        );
    }
    JsArray::from_iter(vals, ctx).into()
}

// ── Synchronous bindings (via Boa linear-memory Suspend) ─────────────────────

fn fs_read_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = read_file_bytes(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(bytes) => Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_write_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = write_file_bytes(path, data, false).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_append_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = write_file_bytes(path, data, true).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_stat_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let nofollow = args.get(1).is_some_and(|v| v.to_boolean());
    ctx.suspend_sync_io(async move {
        let res = stat_path_raw(path, nofollow).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(st) => Ok(st.to_js(ctx).into()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_exists_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let exists = stat_path_raw(path, false).await.is_ok();
        Box::new(move |_ctx: &mut Context| Ok(JsValue::from(exists))) as SyncIoContinuation
    })
}

fn fs_readdir_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let with_types = args.get(1).is_some_and(|v| v.to_boolean());
    ctx.suspend_sync_io(async move {
        let res = readdir_path(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(entries) => Ok(readdir_entries_to_js(entries, with_types, ctx)),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_mkdir_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args.get(1).is_some_and(|v| v.to_boolean());
    let mode = args.get(2).and_then(|v| v.to_u32(ctx).ok()).unwrap_or(0o777);
    ctx.suspend_sync_io(async move {
        let res = mkdir_path(path, recursive, mode).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_unlink_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = remove_path(path, 0).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_rmdir_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = remove_path(path, PATH_REMOVE_FLAG_DIR).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_rm_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args.get(1).is_some_and(|v| v.to_boolean());
    let force = args.get(2).is_some_and(|v| v.to_boolean());
    ctx.suspend_sync_io(async move {
        let res = rm_recursive_path(path, recursive, force).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_rename_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let old_path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let new_path = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = rename_path(old_path, new_path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_copy_file_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let src = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let dst = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = copy_file_path(src, dst).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_readlink_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = readlink_path(path).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(target) => Ok(JsValue::from(js_string!(target))),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_symlink_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let target = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let link = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = symlink_path(target, link).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_chmod_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let mode = args.get_or_undefined(1).to_u32(ctx)?;
    ctx.suspend_sync_io(async move {
        let res = chmod_path(path, mode).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

// ── Asynchronous Promise bindings ────────────────────────────────────────────

fn fs_read_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        read_file_bytes(path),
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_write_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    event_loop::spawn_promise(
        ctx,
        write_file_bytes(path, data, false),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_append_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    event_loop::spawn_promise(
        ctx,
        write_file_bytes(path, data, true),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_stat_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let nofollow = args.get(1).is_some_and(|v| v.to_boolean());
    event_loop::spawn_promise(
        ctx,
        stat_path_raw(path, nofollow),
        |st, ctx| Ok(st.to_js(ctx).into()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_readdir_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let with_types = args.get(1).is_some_and(|v| v.to_boolean());
    event_loop::spawn_promise(
        ctx,
        readdir_path(path),
        move |entries, ctx| Ok(readdir_entries_to_js(entries, with_types, ctx)),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_mkdir_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args.get(1).is_some_and(|v| v.to_boolean());
    let mode = args.get(2).and_then(|v| v.to_u32(ctx).ok()).unwrap_or(0o777);
    event_loop::spawn_promise(
        ctx,
        mkdir_path(path, recursive, mode),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_unlink_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        remove_path(path, 0),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_rmdir_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        remove_path(path, PATH_REMOVE_FLAG_DIR),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_rm_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let recursive = args.get(1).is_some_and(|v| v.to_boolean());
    let force = args.get(2).is_some_and(|v| v.to_boolean());
    event_loop::spawn_promise(
        ctx,
        rm_recursive_path(path, recursive, force),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_rename_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let old_path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let new_path = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        rename_path(old_path, new_path),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_copy_file_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let src = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let dst = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        copy_file_path(src, dst),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_readlink_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        readlink_path(path),
        |target, _| Ok(JsValue::from(js_string!(target))),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_symlink_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let target = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let link = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        symlink_path(target, link),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_chmod_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let mode = args.get_or_undefined(1).to_u32(ctx)?;
    event_loop::spawn_promise(
        ctx,
        chmod_path(path, mode),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn parse_flags_arg(val: &JsValue, ctx: &mut Context) -> JsResult<u32> {
    if val.is_undefined() || val.is_null() {
        return Ok(0);
    }
    if let Some(n) = val.as_number() {
        return Ok(n as u32);
    }
    let s = val.to_string(ctx)?.to_std_string_escaped();
    Ok(parse_open_flags(&s))
}

fn parse_opt_pos(val: Option<&JsValue>, ctx: &mut Context) -> Option<u64> {
    let v = val?;
    if v.is_undefined() || v.is_null() {
        return None;
    }
    v.to_number(ctx).ok().and_then(|n| if n >= 0.0 { Some(n as u64) } else { None })
}

fn split_sec_nsec(ms: f64) -> (i64, u32) {
    let sec = (ms / 1000.0).floor() as i64;
    let rem_ms = ms - (sec as f64) * 1000.0;
    let nsec = ((rem_ms * 1_000_000.0).round() as i64).clamp(0, 999_999_999) as u32;
    (sec, nsec)
}

fn watch_events_to_js(events: Vec<(String, String)>, ctx: &mut Context) -> JsValue {
    let mut vals = Vec::with_capacity(events.len());
    for (ev, name) in events {
        vals.push(
            ObjectInitializer::new(ctx)
                .property(js_string!("eventType"), JsValue::from(js_string!(ev)), Attribute::all())
                .property(js_string!("filename"), JsValue::from(js_string!(name)), Attribute::all())
                .build()
                .into(),
        );
    }
    JsArray::from_iter(vals, ctx).into()
}

fn fs_open_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let flags = parse_flags_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = open_fd_path(path, flags).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(fd) => Ok(JsValue::from(fd)),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_open_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let flags = parse_flags_arg(args.get_or_undefined(1), ctx)?;
    event_loop::spawn_promise(
        ctx,
        open_fd_path(path, flags),
        |fd, _| Ok(JsValue::from(fd)),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_close_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    close_fd_sync_impl(fd).map_err(|e| e.to_js_error(ctx))?;
    Ok(JsValue::undefined())
}

fn fs_read_fd_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let len = args.get_or_undefined(1).to_u32(ctx)? as usize;
    let pos = parse_opt_pos(args.get(2), ctx);
    ctx.suspend_sync_io(async move {
        let res = read_fd_bytes(fd, len, pos).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(bytes) => Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_read_fd_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let len = args.get_or_undefined(1).to_u32(ctx)? as usize;
    let pos = parse_opt_pos(args.get(2), ctx);
    event_loop::spawn_promise(
        ctx,
        read_fd_bytes(fd, len, pos),
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_write_fd_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    ctx.suspend_sync_io(async move {
        let res = write_fd_bytes(fd, data).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(n) => Ok(JsValue::from(n as f64)),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_write_fd_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let data = extract_bytes_arg(args.get_or_undefined(1), ctx)?;
    event_loop::spawn_promise(
        ctx,
        write_fd_bytes(fd, data),
        |n, _| Ok(JsValue::from(n as f64)),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_fstat_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    ctx.suspend_sync_io(async move {
        let res = fstat_fd_path(fd).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(st) => Ok(st.to_js(ctx).into()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_fstat_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    event_loop::spawn_promise(
        ctx,
        fstat_fd_path(fd),
        |st, ctx| Ok(st.to_js(ctx).into()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_ftruncate_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let len = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0) as i64;
    ctx.suspend_sync_io(async move {
        let res = ftruncate_fd_len(fd, len).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_ftruncate_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    let len = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0) as i64;
    event_loop::spawn_promise(
        ctx,
        ftruncate_fd_len(fd, len),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_truncate_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let len = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0) as i64;
    ctx.suspend_sync_io(async move {
        let res = truncate_path_len(path, len).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_truncate_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let len = args.get(1).and_then(|v| v.to_number(ctx).ok()).unwrap_or(0.0) as i64;
    event_loop::spawn_promise(
        ctx,
        truncate_path_len(path, len),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_link_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let src = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let dst = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = link_path_raw(src, dst).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_link_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let src = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let dst = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        link_path_raw(src, dst),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_utimes_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let (as_, an) = split_sec_nsec(args.get_or_undefined(1).to_number(ctx)?);
    let (ms_, mn) = split_sec_nsec(args.get_or_undefined(2).to_number(ctx)?);
    ctx.suspend_sync_io(async move {
        let res = utimes_path_raw(path, as_, an, ms_, mn).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(()) => Ok(JsValue::undefined()),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_utimes_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let (as_, an) = split_sec_nsec(args.get_or_undefined(1).to_number(ctx)?);
    let (ms_, mn) = split_sec_nsec(args.get_or_undefined(2).to_number(ctx)?);
    event_loop::spawn_promise(
        ctx,
        utimes_path_raw(path, as_, an, ms_, mn),
        |(), _| Ok(JsValue::undefined()),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_mkdtemp_sync(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let prefix = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    ctx.suspend_sync_io(async move {
        let res = mkdtemp_path_raw(prefix).await;
        Box::new(move |ctx: &mut Context| match res {
            Ok(dir) => Ok(JsValue::from(js_string!(dir))),
            Err(e) => Err(e.to_js_error(ctx)),
        }) as SyncIoContinuation
    })
}

fn fs_mkdtemp_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let prefix = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        mkdtemp_path_raw(prefix),
        |dir, _| Ok(JsValue::from(js_string!(dir))),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_watch_open(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let path = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        watch_open_path(path),
        |fd, _| Ok(JsValue::from(fd)),
        |e, ctx| e.to_js_error(ctx),
    )
}

fn fs_watch_next(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let fd = args.get_or_undefined(0).to_i32(ctx)?;
    event_loop::spawn_promise(
        ctx,
        watch_next_events(fd),
        |events, ctx| Ok(watch_events_to_js(events, ctx)),
        |e, ctx| e.to_js_error(ctx),
    )
}

pub fn build_fs_object(ctx: &mut Context) -> JsObject {
    ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(fs_read_file_sync), js_string!("readFileSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_write_file_sync), js_string!("writeFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_append_file_sync), js_string!("appendFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_stat_sync), js_string!("statSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_exists_sync), js_string!("existsSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_readdir_sync), js_string!("readdirSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_mkdir_sync), js_string!("mkdirSync"), 3)
        .function(NativeFunction::from_fn_ptr(fs_unlink_sync), js_string!("unlinkSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rmdir_sync), js_string!("rmdirSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rm_sync), js_string!("rmSync"), 3)
        .function(NativeFunction::from_fn_ptr(fs_rename_sync), js_string!("renameSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_copy_file_sync), js_string!("copyFileSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_readlink_sync), js_string!("readlinkSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_symlink_sync), js_string!("symlinkSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_chmod_sync), js_string!("chmodSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_open_sync), js_string!("openSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_close_sync), js_string!("closeSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_read_fd_sync), js_string!("readSync"), 3)
        .function(NativeFunction::from_fn_ptr(fs_write_fd_sync), js_string!("writeSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_fstat_sync), js_string!("fstatSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_ftruncate_sync), js_string!("ftruncateSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_truncate_sync), js_string!("truncateSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_link_sync), js_string!("linkSync"), 2)
        .function(NativeFunction::from_fn_ptr(fs_utimes_sync), js_string!("utimesSync"), 3)
        .function(NativeFunction::from_fn_ptr(fs_mkdtemp_sync), js_string!("mkdtempSync"), 1)
        .function(NativeFunction::from_fn_ptr(fs_read_file_async), js_string!("readFile"), 1)
        .function(NativeFunction::from_fn_ptr(fs_write_file_async), js_string!("writeFile"), 2)
        .function(NativeFunction::from_fn_ptr(fs_append_file_async), js_string!("appendFile"), 2)
        .function(NativeFunction::from_fn_ptr(fs_stat_async), js_string!("stat"), 2)
        .function(NativeFunction::from_fn_ptr(fs_readdir_async), js_string!("readdir"), 2)
        .function(NativeFunction::from_fn_ptr(fs_mkdir_async), js_string!("mkdir"), 3)
        .function(NativeFunction::from_fn_ptr(fs_unlink_async), js_string!("unlink"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rmdir_async), js_string!("rmdir"), 1)
        .function(NativeFunction::from_fn_ptr(fs_rm_async), js_string!("rm"), 3)
        .function(NativeFunction::from_fn_ptr(fs_rename_async), js_string!("rename"), 2)
        .function(NativeFunction::from_fn_ptr(fs_copy_file_async), js_string!("copyFile"), 2)
        .function(NativeFunction::from_fn_ptr(fs_readlink_async), js_string!("readlink"), 1)
        .function(NativeFunction::from_fn_ptr(fs_symlink_async), js_string!("symlink"), 2)
        .function(NativeFunction::from_fn_ptr(fs_chmod_async), js_string!("chmod"), 2)
        .function(NativeFunction::from_fn_ptr(fs_open_async), js_string!("open"), 2)
        .function(NativeFunction::from_fn_ptr(fs_read_fd_async), js_string!("read"), 3)
        .function(NativeFunction::from_fn_ptr(fs_write_fd_async), js_string!("write"), 2)
        .function(NativeFunction::from_fn_ptr(fs_fstat_async), js_string!("fstat"), 1)
        .function(NativeFunction::from_fn_ptr(fs_ftruncate_async), js_string!("ftruncate"), 2)
        .function(NativeFunction::from_fn_ptr(fs_truncate_async), js_string!("truncate"), 2)
        .function(NativeFunction::from_fn_ptr(fs_link_async), js_string!("link"), 2)
        .function(NativeFunction::from_fn_ptr(fs_utimes_async), js_string!("utimes"), 3)
        .function(NativeFunction::from_fn_ptr(fs_mkdtemp_async), js_string!("mkdtemp"), 1)
        .function(NativeFunction::from_fn_ptr(fs_watch_open), js_string!("watchOpen"), 1)
        .function(NativeFunction::from_fn_ptr(fs_watch_next), js_string!("watchNext"), 1)
        .build()
}
