#![no_std]
#![no_main]

//! Relocation-free `no_std` Rust Darwin (macOS) `brot` launcher (`aarch64` & `x86_64`),
//! compiled via `rustc_codegen_srk -C llvm-args=--emit-flat-pic={aarch64,x86_64-sysv}`
//! and wrapped into a Mach-O64 executable with a `dyld`-bound `libSystem.B.dylib`
//! import table passed to `_start`.

#[path = "../../rust/src/base122.rs"]
mod base122;
#[path = "../../rust/src/pool.rs"]
mod pool;
#[path = "../../rust/src/zstd_dec.rs"]
mod zstd_dec;

use core::ptr;

const PREFIX_ABI_OFFSET: usize = 0x20000;
const PROT_READ: i32 = 1;
const PROT_WRITE: i32 = 2;
const PROT_EXEC: i32 = 4;
const MAP_PRIVATE: i32 = 0x0002;
const MAP_ANON: i32 = 0x1000;

#[cfg(srk_arch = "x86_64")]
const PAL_NAME: &[u8] = b"platform-darwin-x86_64";
#[cfg(srk_arch = "x86_64")]
const RUNTIME_NAME: &[u8] = b"runtime-x86_64";

#[cfg(not(srk_arch = "x86_64"))]
const PAL_NAME: &[u8] = b"platform-darwin-aarch64";
#[cfg(not(srk_arch = "x86_64"))]
const RUNTIME_NAME: &[u8] = b"runtime-aarch64";

type LoadLibraryFn = extern "C" fn(*const u8, i32) -> *mut u8;
type GetProcAddressFn = extern "C" fn(*mut u8, *const u8) -> *mut u8;
type HostAllocFn = extern "C" fn(usize) -> *mut u8;
type HostFreeFn = extern "C" fn(*mut u8, usize);
type FlushCacheFn = extern "C" fn(*const u8, usize);
type SetJitWpFn = extern "C" fn(i32);

#[repr(C)]
pub struct DarwinBootImports {
    pub open: extern "C" fn(*const u8, i32, u32) -> i32,
    pub lseek: extern "C" fn(i32, i64, i32) -> i64,
    pub read: extern "C" fn(i32, *mut u8, usize) -> isize,
    pub close: extern "C" fn(i32) -> i32,
    pub unlink: extern "C" fn(*const u8) -> i32,
    pub write: extern "C" fn(i32, *const u8, usize) -> isize,
    pub exit: extern "C" fn(i32) -> !,
    pub dlopen: LoadLibraryFn,
    pub dlsym: GetProcAddressFn,
    pub sys_icache_invalidate: FlushCacheFn,
    pub pthread_jit_write_protect_np: SetJitWpFn,
    pub ns_get_executable_path: extern "C" fn(*mut u8, *mut u32) -> i32,
    pub mmap: extern "C" fn(*mut u8, usize, i32, i32, i32, i64) -> *mut u8,
    pub munmap: extern "C" fn(*mut u8, usize) -> i32,
    pub mprotect: extern "C" fn(*mut u8, usize, i32) -> i32,
    pub alloc_jit: HostAllocFn,
    pub free_jit: HostFreeFn,
}

#[repr(C)]
struct UnixPlatformHost {
    load_library: LoadLibraryFn,
    get_proc_address: GetProcAddressFn,
    alloc: HostAllocFn,
    free: HostFreeFn,
    flush_cache: FlushCacheFn,
    set_jit_write_protect: SetJitWpFn,
    runtime_slice: *const u8,
    runtime_slice_size: usize,
    argv: *const *const u8,
    argc: usize,
    wasm_bytes: *const u8,
    wasm_len: usize,
    kwemu_bytes: *const u8,
    kwemu_len: usize,
    node_bytes: *const u8,
    node_len: usize,
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}

#[inline(always)]
fn page_align(n: usize) -> usize {
    (n.wrapping_add(16383)) & !16383usize
}

#[inline(always)]
fn mmap_alloc(imp: &DarwinBootImports, len: usize) -> *mut u8 {
    let sz = if len < 4096 { 4096 } else { (len.wrapping_add(4095)) & !4095usize };
    let p = (imp.mmap)(ptr::null_mut(), sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if p.is_null() || p as usize == usize::MAX {
        ptr::null_mut()
    } else {
        p
    }
}

#[inline(always)]
fn mmap_free(imp: &DarwinBootImports, p: *mut u8, len: usize) {
    if !p.is_null() && len > 0 {
        let sz = if len < 4096 { 4096 } else { (len.wrapping_add(4095)) & !4095usize };
        let _ = (imp.munmap)(p, sz);
    }
}

struct DarwinMmapAlloc {
    imp: *const DarwinBootImports,
}

impl zstd_dec::ZstdAlloc for DarwinMmapAlloc {
    fn alloc(&mut self, len: usize) -> *mut u8 {
        mmap_alloc(unsafe { &*self.imp }, len)
    }
    fn free(&mut self, ptr: *mut u8, len: usize) {
        mmap_free(unsafe { &*self.imp }, ptr, len);
    }
}

fn die(imp: &DarwinBootImports, msg: &[u8], code: i32) -> ! {
    let _ = (imp.write)(2, msg.as_ptr(), msg.len());
    (imp.exit)(code);
}

unsafe fn cstr_slice<'a>(p: *const u8) -> &'a [u8] {
    if p.is_null() {
        return b"";
    }
    let mut n = 0usize;
    while unsafe { *p.add(n) } != 0 {
        n = n.wrapping_add(1);
    }
    unsafe { core::slice::from_raw_parts(p, n) }
}

fn bytes_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut i = 0usize;
    while i < a.len() {
        if a[i] != b[i] {
            return false;
        }
        i = i.wrapping_add(1);
    }
    true
}

#[unsafe(no_mangle)]
pub extern "C" fn _start(
    argc: usize,
    argv_ptr: *const *const u8,
    imports_ptr: *const DarwinBootImports,
) -> i32 {
    if imports_ptr.is_null() {
        return 9;
    }
    let imp = unsafe { &*imports_ptr };

    let mut self_buf = [0u8; 4096];
    let mut buf_len: u32 = 4095;
    if (imp.ns_get_executable_path)(self_buf.as_mut_ptr(), &raw mut buf_len) != 0 {
        die(imp, b"brot: _NSGetExecutablePath failed\n", 10);
    }
    let self_slice = unsafe { cstr_slice(self_buf.as_ptr()) };
    let _ = (imp.unlink)(self_buf.as_ptr());

    let own_base = pool::get_basename(self_slice);
    let mut match_idx: Option<usize> = None;
    let mut i = 0usize;
    while i < argc {
        let arg_s = unsafe { cstr_slice(*argv_ptr.add(i)) };
        if bytes_eq(pool::get_basename(arg_s), own_base) {
            match_idx = Some(i);
        }
        i = i.wrapping_add(1);
    }
    let base_idx = match match_idx {
        Some(idx) => idx,
        None => die(imp, b"brot: argv demarcation failed\n", 11),
    };
    if base_idx + 3 >= argc {
        die(imp, b"brot: missing bundle arguments\n", 12);
    }

    let me_path_z = unsafe { *argv_ptr.add(base_idx + 1) };
    let pool_off = match pool::parse_u64(unsafe { cstr_slice(*argv_ptr.add(base_idx + 2)) }) {
        Some(v) => v,
        None => die(imp, b"brot: bad pool_off\n", 13),
    };
    let pool_len_u64 = match pool::parse_u64(unsafe { cstr_slice(*argv_ptr.add(base_idx + 3)) }) {
        Some(v) => v,
        None => die(imp, b"brot: bad pool_len\n", 14),
    };
    if pool_len_u64 == 0 || pool_len_u64 > 128 * 1024 * 1024 {
        die(imp, b"brot: invalid pool_len\n", 15);
    }
    let pool_len = pool_len_u64 as usize;

    let tail_count = argc - (base_idx + 4);
    let user_argc = 1 + tail_count;
    let user_argv_raw = mmap_alloc(imp, user_argc * 8) as *mut *const u8;
    if user_argv_raw.is_null() {
        die(imp, b"brot: alloc argv failed\n", 18);
    }
    unsafe {
        *user_argv_raw = me_path_z;
    }
    let mut k = 0usize;
    while k < tail_count {
        unsafe {
            *user_argv_raw.add(1 + k) = *argv_ptr.add(base_idx + 4 + k);
        }
        k = k.wrapping_add(1);
    }

    let fd = (imp.open)(me_path_z, 0, 0);
    if fd < 0 {
        die(imp, b"brot: open bundle failed\n", 16);
    }
    if (imp.lseek)(fd, pool_off as i64, 0) < 0 {
        die(imp, b"brot: lseek failed\n", 17);
    }

    let comp_ptr = mmap_alloc(imp, pool_len);
    if comp_ptr.is_null() {
        die(imp, b"brot: alloc compressed failed\n", 18);
    }
    let mut total_read = 0usize;
    while total_read < pool_len {
        let r = (imp.read)(fd, unsafe { comp_ptr.add(total_read) }, pool_len - total_read);
        if r <= 0 {
            die(imp, b"brot: read pool failed\n", 19);
        }
        total_read = total_read.wrapping_add(r as usize);
    }
    let _ = (imp.close)(fd);

    let comp_slice = unsafe { core::slice::from_raw_parts_mut(comp_ptr, pool_len) };
    let decoded_len = match base122::decode_in_place(comp_slice) {
        Ok(n) => n,
        Err(_) => die(imp, b"brot: base122 decode failed\n", 20),
    };
    let mut alloc = DarwinMmapAlloc { imp: imports_ptr };
    let mut raw_pool_ptr: *mut u8 = ptr::null_mut();
    let mut raw_pool_len: usize = 0;
    let zrc = zstd_dec::decompress_zstd_raw(
        &mut alloc,
        comp_ptr,
        decoded_len,
        &raw mut raw_pool_ptr,
        &raw mut raw_pool_len,
    );
    if zrc != 0 {
        die(imp, b"brot: zstd decompress failed\n", 20);
    }
    mmap_free(imp, comp_ptr, pool_len);

    let raw_pool = unsafe { core::slice::from_raw_parts(raw_pool_ptr, raw_pool_len) };
    let pal_slice = match pool::find_entry(raw_pool, PAL_NAME) {
        Some(s) => s,
        None => die(imp, b"brot: PAL not found in pool\n", 21),
    };
    let runtime_slice = match pool::find_entry(raw_pool, RUNTIME_NAME) {
        Some(s) => s,
        None => die(imp, b"brot: runtime not found in pool\n", 22),
    };
    let wasm_slice = match pool::find_entry(raw_pool, b"brain.wasm") {
        Some(s) => s,
        None => die(imp, b"brot: application brain not found in pool\n", 28),
    };
    let kwemu_slice = pool::find_entry(raw_pool, b"ddlj.wasm")
        .or_else(|| pool::find_entry(raw_pool, b"kwemu.wasm"));
    let node_slice = pool::find_entry(raw_pool, b"node.wasm").or(kwemu_slice);

    let code_aligned = page_align(pal_slice.len());
    let total_map = PREFIX_ABI_OFFSET.wrapping_add(code_aligned);
    let pal_base = (imp.mmap)(ptr::null_mut(), total_map, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if pal_base.is_null() || pal_base as usize == usize::MAX {
        die(imp, b"brot: mmap PAL failed\n", 24);
    }
    let host = pal_base as *mut UnixPlatformHost;
    let (kw_ptr, kw_len) = match kwemu_slice {
        Some(s) => (s.as_ptr(), s.len()),
        None => (ptr::null(), 0),
    };
    let (nd_ptr, nd_len) = match node_slice {
        Some(s) => (s.as_ptr(), s.len()),
        None => (ptr::null(), 0),
    };
    unsafe {
        *host = UnixPlatformHost {
            load_library: imp.dlopen,
            get_proc_address: imp.dlsym,
            alloc: imp.alloc_jit,
            free: imp.free_jit,
            flush_cache: imp.sys_icache_invalidate,
            set_jit_write_protect: imp.pthread_jit_write_protect_np,
            runtime_slice: runtime_slice.as_ptr(),
            runtime_slice_size: runtime_slice.len(),
            argv: user_argv_raw,
            argc: user_argc,
            wasm_bytes: wasm_slice.as_ptr(),
            wasm_len: wasm_slice.len(),
            kwemu_bytes: kw_ptr,
            kwemu_len: kw_len,
            node_bytes: nd_ptr,
            node_len: nd_len,
        };
    }

    let code_ptr = unsafe { pal_base.add(PREFIX_ABI_OFFSET) };
    let mut j = 0usize;
    while j < pal_slice.len() {
        unsafe {
            *code_ptr.add(j) = pal_slice[j];
        }
        j = j.wrapping_add(1);
    }
    if (imp.mprotect)(code_ptr, code_aligned, PROT_READ | PROT_EXEC) != 0 {
        die(imp, b"brot: mprotect PAL failed\n", 25);
    }
    (imp.sys_icache_invalidate)(code_ptr, pal_slice.len());

    let entry: extern "C" fn() -> i32 = unsafe { core::mem::transmute(code_ptr) };
    (imp.exit)(entry());
}
