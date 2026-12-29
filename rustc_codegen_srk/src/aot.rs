//! Safe Rust wrapper around the in-process Hourglass SRK AOT static library
//! (`mohabbat/hourglass/backend/srk_aot_cabi.zig`).

use std::ptr;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostAbi {
    Aapcs64 = 0,
    Win64 = 1,
    SysV64 = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AotTarget {
    Wasm32,
    Aarch64,
    X86_64 { host_abi: HostAbi },
    FlatPicAarch64,
    FlatPicX86_64 { host_abi: HostAbi },
}

unsafe extern "C" {
    fn srk_aot_compile(
        srkw_ptr: *const u8,
        srkw_len: usize,
        target_kind: u8,
        host_abi: u8,
        out_ptr: *mut *mut u8,
        out_len: *mut usize,
    ) -> u32;

    fn srk_aot_free(ptr: *mut u8, len: usize);
}

/// Compiles a linked, fixup-free `SRKW` v4 module into the requested target
/// artifact (`.wasm` for `Wasm32`, W^X `SRKA` v2 for `Aarch64` / `X86_64`,
/// or relocation-free flat PIC blob for `FlatPicAarch64` / `FlatPicX86_64`).
pub fn compile_srkw_to_target(srkw: &[u8], target: AotTarget) -> Result<Vec<u8>, u32> {
    let (target_kind, host_abi) = match target {
        AotTarget::Wasm32 => (0u8, HostAbi::Aapcs64 as u8),
        AotTarget::Aarch64 => (1u8, HostAbi::Aapcs64 as u8),
        AotTarget::X86_64 { host_abi } => (2u8, host_abi as u8),
        AotTarget::FlatPicAarch64 => (3u8, HostAbi::Aapcs64 as u8),
        AotTarget::FlatPicX86_64 { host_abi } => (4u8, host_abi as u8),
    };

    let mut out_ptr: *mut u8 = ptr::null_mut();
    let mut out_len: usize = 0;

    // SAFETY: `srkw` is a valid readable slice; `out_ptr` and `out_len` are valid writable out-params.
    let rc = unsafe {
        srk_aot_compile(
            srkw.as_ptr(),
            srkw.len(),
            target_kind,
            host_abi,
            &mut out_ptr,
            &mut out_len,
        )
    };
    if rc != 0 {
        return Err(rc);
    }
    if out_ptr.is_null() || out_len == 0 {
        return Err(u32::MAX);
    }

    // SAFETY: `srk_aot_compile` returned 0 and populated `out_ptr[0..out_len]` via `page_allocator`.
    let bytes = unsafe { std::slice::from_raw_parts(out_ptr, out_len).to_vec() };
    // SAFETY: `out_ptr` / `out_len` were allocated by `srk_aot_compile` and are freed exactly once.
    unsafe {
        srk_aot_free(out_ptr, out_len);
    }
    Ok(bytes)
}
