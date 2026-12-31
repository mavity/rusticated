#![no_std]
#![no_main]

//! Relocation-free `no_std` Rust Unix `brot` launcher for Linux (`aarch64` & `x86_64`),
//! compiled via `rustc_codegen_srk -C llvm-args=--emit-flat-pic={aarch64,x86_64-sysv}`
//! and wrapped in a minimal static-PIE ELF64 header so the kernel executes it directly.

#[path = "../../rust/src/base122.rs"]
mod base122;
#[path = "../../rust/src/pool.rs"]
mod pool;
#[path = "../../rust/src/zstd_dec.rs"]
mod zstd_dec;

use core::ptr;

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    unsafe {
        let _ = __srk_syscall6(SYS_EXIT_GROUP, 101, 0, 0, 0, 0, 0);
    }
    loop {}
}

unsafe extern "C" {
    fn __srk_host_syscall6(
        num: u64,
        a0: u64,
        a1: u64,
        a2: u64,
        a3: u64,
        a4: u64,
        a5: u64,
    ) -> i64;
    fn __srk_dmb();
    fn __srk_isb();
    fn __srk_icache_invalidate(addr: *const u8);
}

#[inline(always)]
unsafe fn __srk_syscall6(
    num: usize,
    a0: usize,
    a1: usize,
    a2: usize,
    a3: usize,
    a4: usize,
    a5: usize,
) -> isize {
    unsafe {
        __srk_host_syscall6(
            num as u64,
            a0 as u64,
            a1 as u64,
            a2 as u64,
            a3 as u64,
            a4 as u64,
            a5 as u64,
        ) as isize
    }
}

const PREFIX_ABI_OFFSET: usize = 0x20000;
const AT_FDCWD: usize = (-100isize) as usize;
const PROT_READ: usize = 1;
const PROT_WRITE: usize = 2;
const PROT_EXEC: usize = 4;
const MAP_PRIVATE: usize = 0x02;
const MAP_ANONYMOUS: usize = 0x20;
const SEEK_SET: usize = 0;

#[cfg(srk_arch = "x86_64")]
const SYS_READ: usize = 0;
#[cfg(srk_arch = "x86_64")]
const SYS_WRITE: usize = 1;
#[cfg(srk_arch = "x86_64")]
const SYS_CLOSE: usize = 3;
#[cfg(srk_arch = "x86_64")]
const SYS_LSEEK: usize = 8;
#[cfg(srk_arch = "x86_64")]
const SYS_MMAP: usize = 9;
#[cfg(srk_arch = "x86_64")]
const SYS_MPROTECT: usize = 10;
#[cfg(srk_arch = "x86_64")]
const SYS_MUNMAP: usize = 11;
#[cfg(srk_arch = "x86_64")]
const SYS_GETPID: usize = 39;
#[cfg(srk_arch = "x86_64")]
const SYS_EXIT_GROUP: usize = 231;
#[cfg(srk_arch = "x86_64")]
const SYS_OPENAT: usize = 257;
#[cfg(srk_arch = "x86_64")]
const SYS_UNLINKAT: usize = 263;
#[cfg(srk_arch = "x86_64")]
const SYS_READLINKAT: usize = 267;
#[cfg(srk_arch = "x86_64")]
const PAL_NAME: &[u8] = b"platform-linux-x86_64";
#[cfg(srk_arch = "x86_64")]
const RUNTIME_NAME: &[u8] = b"runtime-x86_64";

#[cfg(not(srk_arch = "x86_64"))]
const SYS_UNLINKAT: usize = 35;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_OPENAT: usize = 56;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_CLOSE: usize = 57;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_LSEEK: usize = 62;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_READ: usize = 63;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_WRITE: usize = 64;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_READLINKAT: usize = 78;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_EXIT_GROUP: usize = 94;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_GETPID: usize = 172;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_MUNMAP: usize = 215;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_MMAP: usize = 222;
#[cfg(not(srk_arch = "x86_64"))]
const SYS_MPROTECT: usize = 226;
#[cfg(not(srk_arch = "x86_64"))]
const PAL_NAME: &[u8] = b"platform-linux-aarch64";
#[cfg(not(srk_arch = "x86_64"))]
const RUNTIME_NAME: &[u8] = b"runtime-aarch64";

#[repr(C)]
struct UnixPlatformHost {
    runtime_slice: *const u8,
    runtime_slice_size: usize,
    argv: *const *const u8,
    argc: usize,
    envp: *const *const u8,
    envc: usize,
    pid: u32,
    _pad: u32,
    wasm_bytes: *const u8,
    wasm_len: usize,
    kwemu_bytes: *const u8,
    kwemu_len: usize,
    node_bytes: *const u8,
    node_len: usize,
}

#[inline(always)]
fn page_align(n: usize) -> usize {
    (n.wrapping_add(4095)) & !4095usize
}

#[inline(always)]
fn mmap_alloc(len: usize) -> *mut u8 {
    let sz = if len < 4096 { 4096 } else { page_align(len) };
    let rc = unsafe {
        __srk_host_syscall6(
            SYS_MMAP as u64,
            0,
            sz as u64,
            (PROT_READ | PROT_WRITE) as u64,
            (MAP_PRIVATE | MAP_ANONYMOUS) as u64,
            u64::MAX,
            0,
        )
    };
    if rc < 0 && rc >= -4095 {
        ptr::null_mut()
    } else {
        rc as usize as *mut u8
    }
}

fn mmap_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        let sz = if len < 4096 { 4096 } else { page_align(len) };
        unsafe {
            let _ = __srk_host_syscall6(SYS_MUNMAP as u64, ptr as u64, sz as u64, 0, 0, 0, 0);
        }
    }
}

struct MmapAlloc;

impl zstd_dec::ZstdAlloc for MmapAlloc {
    fn alloc(&mut self, len: usize) -> *mut u8 {
        mmap_alloc(len)
    }
    fn free(&mut self, ptr: *mut u8, len: usize) {
        mmap_free(ptr, len);
    }
}

fn write_err(msg: &[u8]) {
    unsafe {
        let _ = __srk_syscall6(SYS_WRITE, 2, msg.as_ptr() as usize, msg.len(), 0, 0, 0);
    }
}

fn die(msg: &[u8], code: usize) -> ! {
    write_err(msg);
    unsafe {
        let _ = __srk_syscall6(SYS_EXIT_GROUP, code, 0, 0, 0, 0, 0);
    }
    loop {}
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

fn starts_with(hay: &[u8], needle: &[u8]) -> bool {
    if hay.len() < needle.len() {
        return false;
    }
    let prefix = unsafe { core::slice::from_raw_parts(hay.as_ptr(), needle.len()) };
    bytes_eq(prefix, needle)
}

#[unsafe(no_mangle)]
pub extern "C" fn _start(sp: *const usize) -> i32 {
    if sp.is_null() {
        die(b"brot: null stack pointer\n", 9);
    }
    let argc = unsafe { *sp };
    let argv_ptr = unsafe { sp.add(1) as *const *const u8 };
    let envp_ptr = unsafe { argv_ptr.add(argc + 1) };
    let mut envc = 0usize;
    while !unsafe { *envp_ptr.add(envc) }.is_null() {
        envc = envc.wrapping_add(1);
    }

    let mut self_buf = [0u8; 4096];
    let rl = unsafe {
        __srk_syscall6(
            SYS_READLINKAT,
            AT_FDCWD,
            b"/proc/self/exe\0".as_ptr() as usize,
            self_buf.as_mut_ptr() as usize,
            4095,
            0,
            0,
        )
    };
    if rl <= 0 {
        die(b"brot: readlinkat /proc/self/exe failed\n", 10);
    }
    let self_len = rl as usize;
    self_buf[self_len] = 0;
    let self_slice = unsafe { core::slice::from_raw_parts(self_buf.as_ptr(), self_len) };

    // Unlink temporary launcher immediately.
    unsafe {
        let _ = __srk_syscall6(SYS_UNLINKAT, AT_FDCWD, self_buf.as_ptr() as usize, 0, 0, 0, 0);
    }

    let marker_prefix = "🐚︎".as_bytes();
    let own_base = pool::get_basename(self_slice);
    let marker_base = if starts_with(own_base, marker_prefix) {
        own_base
    } else if argc > 0 {
        pool::get_basename(unsafe { cstr_slice(*argv_ptr) })
    } else {
        own_base
    };

    let mut match_idx: Option<usize> = None;
    let mut i = 0usize;
    while i < argc {
        let arg_s = unsafe { cstr_slice(*argv_ptr.add(i)) };
        if bytes_eq(pool::get_basename(arg_s), marker_base) {
            match_idx = Some(i);
        }
        i = i.wrapping_add(1);
    }
    let base_idx = match match_idx {
        Some(idx) => idx,
        None => die(b"brot: argv demarcation failed\n", 11),
    };
    if !starts_with(own_base, marker_prefix) {
        unsafe {
            let _ = __srk_syscall6(
                SYS_UNLINKAT,
                AT_FDCWD,
                (*argv_ptr.add(base_idx)) as usize,
                0,
                0,
                0,
                0,
            );
        }
    }
    if base_idx + 3 >= argc {
        die(b"brot: missing bundle arguments\n", 12);
    }

    let me_path_z = unsafe { *argv_ptr.add(base_idx + 1) };
    let pool_off = match pool::parse_u64(unsafe { cstr_slice(*argv_ptr.add(base_idx + 2)) }) {
        Some(v) => v,
        None => die(b"brot: bad pool_off\n", 13),
    };
    let pool_len_u64 = match pool::parse_u64(unsafe { cstr_slice(*argv_ptr.add(base_idx + 3)) }) {
        Some(v) => v,
        None => die(b"brot: bad pool_len\n", 14),
    };
    if pool_len_u64 == 0 || pool_len_u64 > 128 * 1024 * 1024 {
        die(b"brot: invalid pool_len\n", 15);
    }
    let pool_len = pool_len_u64 as usize;

    let tail_count = argc - (base_idx + 4);
    let user_argc = 1 + tail_count;
    let user_argv_raw = mmap_alloc(user_argc * 8) as *mut *const u8;
    if user_argv_raw.is_null() {
        die(b"brot: alloc argv failed\n", 18);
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

    let fd = unsafe { __srk_syscall6(SYS_OPENAT, AT_FDCWD, me_path_z as usize, 0, 0, 0, 0) };
    if fd < 0 {
        die(b"brot: open bundle failed\n", 16);
    }
    let seek = unsafe { __srk_syscall6(SYS_LSEEK, fd as usize, pool_off as usize, SEEK_SET, 0, 0, 0) };
    if seek < 0 {
        die(b"brot: lseek failed\n", 17);
    }

    let comp_ptr = mmap_alloc(pool_len);
    if comp_ptr.is_null() {
        die(b"brot: alloc compressed failed\n", 18);
    }
    let mut total_read = 0usize;
    while total_read < pool_len {
        let r = unsafe {
            __srk_syscall6(
                SYS_READ,
                fd as usize,
                comp_ptr.add(total_read) as usize,
                pool_len - total_read,
                0,
                0,
                0,
            )
        };
        if r <= 0 {
            die(b"brot: read pool failed\n", 19);
        }
        total_read = total_read.wrapping_add(r as usize);
    }
    unsafe {
        let _ = __srk_syscall6(SYS_CLOSE, fd as usize, 0, 0, 0, 0, 0);
    }

    let comp_slice = unsafe { core::slice::from_raw_parts_mut(comp_ptr, pool_len) };
    let decoded_len = match base122::decode_in_place(comp_slice) {
        Ok(n) => n,
        Err(_) => die(b"brot: base122 decode failed\n", 20),
    };
    let mut alloc = MmapAlloc;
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
        die(b"brot: zstd decompress failed\n", 20);
    }
    mmap_free(comp_ptr, pool_len);

    let raw_pool = unsafe { core::slice::from_raw_parts(raw_pool_ptr, raw_pool_len) };
    let pal_slice = match pool::find_entry(raw_pool, PAL_NAME) {
        Some(s) => s,
        None => die(b"brot: PAL not found in pool\n", 21),
    };
    let runtime_slice = match pool::find_entry(raw_pool, RUNTIME_NAME) {
        Some(s) => s,
        None => die(b"brot: runtime not found in pool\n", 22),
    };
    let wasm_slice = match pool::find_entry(raw_pool, b"brain.wasm") {
        Some(s) => s,
        None => die(b"brot: application brain not found in pool\n", 28),
    };
    let kwemu_slice = pool::find_entry(raw_pool, b"ddlj.wasm")
        .or_else(|| pool::find_entry(raw_pool, b"kwemu.wasm"));
    let node_slice = pool::find_entry(raw_pool, b"node.wasm").or(kwemu_slice);

    let code_aligned = page_align(pal_slice.len());
    let total_map = PREFIX_ABI_OFFSET.wrapping_add(code_aligned);
    let pal_base_raw = unsafe {
        __srk_syscall6(
            SYS_MMAP,
            0,
            total_map,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS,
            (-1isize) as usize,
            0,
        )
    };
    if pal_base_raw < 0 && pal_base_raw >= -4095 {
        die(b"brot: mmap PAL failed\n", 23);
    }
    let pal_base = pal_base_raw as *mut u8;
    let host = pal_base as *mut UnixPlatformHost;
    let pid = unsafe { __srk_syscall6(SYS_GETPID, 0, 0, 0, 0, 0, 0) } as u32;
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
            runtime_slice: runtime_slice.as_ptr(),
            runtime_slice_size: runtime_slice.len(),
            argv: user_argv_raw,
            argc: user_argc,
            envp: envp_ptr,
            envc,
            pid,
            _pad: 0,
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
    unsafe {
        __srk_dmb();
        let _ = __srk_syscall6(
            SYS_MPROTECT,
            code_ptr as usize,
            code_aligned,
            PROT_READ | PROT_EXEC,
            0,
            0,
            0,
        );
        let mut ic = 0usize;
        while ic < pal_slice.len() {
            __srk_icache_invalidate(code_ptr.add(ic));
            ic = ic.wrapping_add(64);
        }
        __srk_dmb();
        __srk_isb();
    }

    let entry: extern "C" fn() -> i32 = unsafe { core::mem::transmute(code_ptr) };
    let exit_code = entry();
    unsafe {
        let _ = __srk_syscall6(SYS_EXIT_GROUP, (exit_code as u32 & 0xff) as usize, 0, 0, 0, 0, 0);
    }
    0
}
