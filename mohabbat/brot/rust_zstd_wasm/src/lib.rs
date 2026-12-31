#![no_std]

//! `no_std` Rust WebAssembly equivalent of `mohabbat/brot/node/zstd_wasm.zig`,
//! reusing `mohabbat/brot/rust/src/{base122,pool,zstd_dec}.rs`.
//!
//! Note: `brot_decompress_xz` currently returns `0` (unsupported) until a
//! `no_std` Rust XZ decoder is added.

#[path = "../../rust/src/base122.rs"]
mod base122;
#[path = "../../rust/src/pool.rs"]
mod pool;
#[path = "../../rust/src/zstd_dec.rs"]
mod zstd_dec;

use core::arch::wasm32;
use core::ptr;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn js_eval(ptr: *const u8, len: usize);
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    wasm32::unreachable()
}

const PAGE_SIZE: usize = 64 * 1024;

static mut G_POOL_PTR: *const u8 = ptr::null();
static mut G_POOL_LEN: usize = 0;
static mut EMPTY_SENTINEL: u8 = 0;

struct WasmPageAlloc;

impl zstd_dec::ZstdAlloc for WasmPageAlloc {
    fn alloc(&mut self, len: usize) -> *mut u8 {
        if len == 0 {
            return ptr::null_mut();
        }
        let aligned = match len.checked_add(PAGE_SIZE - 1) {
            Some(v) => v,
            None => return ptr::null_mut(),
        };
        let pages = aligned / PAGE_SIZE;
        let prev = wasm32::memory_grow::<0>(pages);
        if prev == usize::MAX {
            return ptr::null_mut();
        }
        (prev * PAGE_SIZE) as *mut u8
    }

    fn free(&mut self, _ptr: *mut u8, _len: usize) {
        // Bump-allocated WASM linear memory pages cannot be shrunk.
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn zstd_alloc(len: usize) -> *mut u8 {
    if len == 0 {
        return &raw mut EMPTY_SENTINEL;
    }
    let mut alloc = WasmPageAlloc;
    zstd_dec::ZstdAlloc::alloc(&mut alloc, len)
}

#[unsafe(no_mangle)]
pub extern "C" fn brot_alloc(len: usize) -> *mut u8 {
    zstd_alloc(len)
}

#[unsafe(no_mangle)]
pub extern "C" fn b122_decode_inplace(ptr: *mut u8, len: usize) -> usize {
    if ptr.is_null() || len == 0 {
        return 0;
    }
    let slice = unsafe { core::slice::from_raw_parts_mut(ptr, len) };
    base122::decode_in_place(slice).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn zstd_decompress(in_ptr: *const u8, in_len: usize) -> u64 {
    if in_ptr.is_null() || in_len == 0 {
        return 0;
    }
    let mut alloc = WasmPageAlloc;
    let mut out_ptr: *mut u8 = ptr::null_mut();
    let mut out_len: usize = 0;
    let rc = zstd_dec::decompress_zstd_raw(
        &mut alloc,
        in_ptr,
        in_len,
        &raw mut out_ptr,
        &raw mut out_len,
    );
    if rc != 0 {
        return 0;
    }
    ((out_len as u64) << 32) | (out_ptr as usize as u64)
}

#[unsafe(no_mangle)]
pub extern "C" fn brot_decompress_zstd(in_ptr: *const u8, in_len: usize) -> u64 {
    zstd_decompress(in_ptr, in_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn brot_decompress_xz(_in_ptr: *const u8, _in_len: usize) -> u64 {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn pool_ptr() -> *const u8 {
    unsafe { G_POOL_PTR }
}

#[unsafe(no_mangle)]
pub extern "C" fn pool_len() -> usize {
    unsafe { G_POOL_LEN }
}

#[unsafe(no_mangle)]
pub extern "C" fn browser_boot(in_ptr: *mut u8, in_len: usize) -> u32 {
    if in_ptr.is_null() || in_len == 0 {
        return 1;
    }
    let slice = unsafe { core::slice::from_raw_parts_mut(in_ptr, in_len) };
    let decoded_len = match base122::decode_in_place(slice) {
        Ok(n) => n,
        Err(_) => return 1,
    };
    let mut alloc = WasmPageAlloc;
    let mut out_ptr: *mut u8 = ptr::null_mut();
    let mut out_len: usize = 0;
    let rc = zstd_dec::decompress_zstd_raw(
        &mut alloc,
        in_ptr,
        decoded_len,
        &raw mut out_ptr,
        &raw mut out_len,
    );
    if rc != 0 {
        // Error code 16 == ZstdError::OutOfMemory (15 + 1)
        return if rc == 16 { 4 } else { 2 };
    }
    unsafe {
        G_POOL_PTR = out_ptr;
        G_POOL_LEN = out_len;
    }
    let raw_pool = unsafe { core::slice::from_raw_parts(out_ptr, out_len) };
    let boot_js = match pool::find_entry(raw_pool, b"browser-boot.js") {
        Some(s) => s,
        None => return 3,
    };
    unsafe {
        js_eval(boot_js.as_ptr(), boot_js.len());
    }
    0
}
