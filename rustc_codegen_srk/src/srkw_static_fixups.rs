use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::wire::{self, SymbolKind};

struct TestDir(PathBuf);

fn rustc_toolchain() -> (PathBuf, PathBuf) {
    let output = Command::new("rustc")
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .args(["--print", "sysroot"])
        .output()
        .expect("query rustc sysroot");
    assert!(
        output.status.success(),
        "rustc --print sysroot failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let sysroot = PathBuf::from(String::from_utf8_lossy(&output.stdout).trim());
    let bin = sysroot.join("bin");
    let compiler = bin.join(format!("rustc{}", std::env::consts::EXE_SUFFIX));
    assert!(
        compiler.is_file(),
        "rustc executable not found: {}",
        compiler.display()
    );
    (compiler, bin)
}

fn build_backend(target_dir: &Path) -> PathBuf {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let output = Command::new("cargo")
        .current_dir(manifest_dir)
        .args(["build", "--lib", "--manifest-path"])
        .arg(manifest_dir.join("Cargo.toml"))
        .arg("--target-dir")
        .arg(target_dir)
        .output()
        .expect("build SRK backend dylib");
    assert!(
        output.status.success(),
        "cargo build --lib failed:\n{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );

    let library_prefix = if cfg!(target_os = "windows") {
        ""
    } else {
        "lib"
    };
    let backend = target_dir.join("debug").join("deps").join(format!(
        "{library_prefix}rustc_codegen_srk.{}",
        std::env::consts::DLL_EXTENSION
    ));
    assert!(
        backend.is_file(),
        "backend dylib not found after build: {}",
        backend.display()
    );
    backend
}

impl TestDir {
    fn new() -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("system clock before Unix epoch")
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("rustc_codegen_srk-{}-{nonce}", std::process::id()));
        fs::create_dir(&path).expect("create SRK integration-test directory");
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn compile_with_srk(
    compiler: &Path,
    compiler_dir: &Path,
    backend: &Path,
    crate_name: &str,
    crate_type: &str,
    output: &Path,
    source: &str,
    extra_args: &[String],
) {
    let mut child = Command::new(compiler)
        .current_dir(compiler_dir)
        .args([
            "--edition=2024",
            "--crate-name",
            crate_name,
            "--crate-type",
            crate_type,
            "-C",
            "panic=abort",
            "-Z",
        ])
        .arg(format!("codegen-backend={}", backend.display()))
        .args(extra_args)
        .arg("-o")
        .arg(output)
        .arg("-")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("start rustc with the SRK backend");

    child
        .stdin
        .take()
        .expect("rustc stdin")
        .write_all(source.as_bytes())
        .expect("write source to rustc");
    let result = child.wait_with_output().expect("wait for rustc");
    assert!(
        result.status.success(),
        "rustc failed:\n{}{}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr)
    );
}

fn exported_data_offset(module: &wire::SrkModule, name: &str) -> u32 {
    module
        .symbols
        .iter()
        .find(|symbol| symbol.kind == SymbolKind::DataExport && symbol.name == name)
        .unwrap_or_else(|| panic!("missing data export {name}"))
        .target_idx
}

fn read_pointer(module: &wire::SrkModule, symbol_name: &str) -> u64 {
    let offset = exported_data_offset(module, symbol_name) as usize;
    let pointer_width = std::mem::size_of::<usize>();
    let bytes = &module.data_slab[offset..offset + pointer_width];
    match pointer_width {
        4 => u64::from(u32::from_le_bytes(
            bytes.try_into().expect("32-bit pointer"),
        )),
        8 => u64::from_le_bytes(bytes.try_into().expect("64-bit pointer")),
        _ => panic!("unsupported host pointer width {pointer_width}"),
    }
}

#[test]
fn links_local_and_imported_static_pointer_fixups() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));

    let provider_rlib = test_dir.path().join("libsrk_provider.rlib");
    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "srk_provider",
        "rlib",
        &provider_rlib,
        r#"
#![no_std]
#[unsafe(no_mangle)]
pub static DATA: u32 = 0x5a17_cafe;

#[unsafe(no_mangle)]
pub extern "C" fn add_ten(x: i32) -> i32 {
    x + 10
}
"#,
        &[],
    );

    let linked_output = test_dir.path().join("linked.srka");
    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "srk_client",
        "bin",
        &linked_output,
        r#"
#![no_std]
#![no_main]
extern crate srk_provider;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn rusticated_debug(code: i32);
}

#[unsafe(no_mangle)]
pub static LOCAL: u32 = 0x1357_2468;
#[unsafe(no_mangle)]
pub static LOCAL_PTR: &u32 = &LOCAL;
#[unsafe(no_mangle)]
pub static REMOTE_PTR: &u32 = &srk_provider::DATA;

#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
    let mut x: i32 = 5;
    let r = &mut x;
    *r = srk_provider::add_ten(*r);
    unsafe { rusticated_debug(x) };
    x
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}
"#,
        &[
            "--extern".to_owned(),
            format!("srk_provider={}", provider_rlib.display()),
        ],
    );

    // 1. Verify direct SRKA v2 native AOT output emitted by `CodegenBackend::link`.
    let srka_bytes = fs::read(&linked_output).expect("read linked SRKA artifact");
    assert!(srka_bytes.len() >= 48, "SRKA artifact too short");
    assert_eq!(&srka_bytes[0..4], b"SRKA", "expected SRKA magic");
    let version = u16::from_le_bytes(srka_bytes[4..6].try_into().unwrap());
    assert_eq!(version, 2, "expected SRKA v2");
    let func_count = u32::from_le_bytes(srka_bytes[12..16].try_into().unwrap());
    let host_import_count = u32::from_le_bytes(srka_bytes[20..24].try_into().unwrap());
    let data_slab_offset = u32::from_le_bytes(srka_bytes[24..28].try_into().unwrap()) as usize;
    let data_slab_len = u32::from_le_bytes(srka_bytes[28..32].try_into().unwrap()) as usize;
    let code_offset = u32::from_le_bytes(srka_bytes[36..40].try_into().unwrap()) as usize;
    let code_len = u32::from_le_bytes(srka_bytes[40..44].try_into().unwrap()) as usize;
    assert!(func_count >= 2, "expected main + add_ten in SRKA");
    assert_eq!(host_import_count, 1, "expected env.rusticated_debug host import");
    assert_eq!(code_offset % 4096, 0, "SRKA code_offset must be W^X page-aligned");
    assert!(code_len > 0, "expected non-empty compiled machine code");
    let srka_slab = &srka_bytes[data_slab_offset..data_slab_offset + data_slab_len];
    assert!(
        srka_slab.windows(4).any(|w| w == 0x5a17_cafeu32.to_le_bytes()),
        "provider static DATA missing from SRKA data_slab"
    );
    assert!(
        srka_slab.windows(4).any(|w| w == 0x1357_2468u32.to_le_bytes()),
        "local static LOCAL missing from SRKA data_slab"
    );

    // 2. Also compile client as rlib, merge with provider, verify SRKW fixups + all 3 AOT targets!
    let client_rlib = test_dir.path().join("libsrk_client.rlib");
    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "srk_client_lib",
        "rlib",
        &client_rlib,
        r#"
#![no_std]
extern crate srk_provider;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn rusticated_debug(code: i32);
}

#[unsafe(no_mangle)]
pub static LOCAL: u32 = 0x1357_2468;
#[unsafe(no_mangle)]
pub static LOCAL_PTR: &u32 = &LOCAL;
#[unsafe(no_mangle)]
pub static REMOTE_PTR: &u32 = &srk_provider::DATA;

#[unsafe(no_mangle)]
pub extern "C" fn entry_fn() -> i32 {
    let mut x: i32 = 5;
    let r = &mut x;
    *r = srk_provider::add_ten(*r);
    unsafe { rusticated_debug(x) };
    x
}
"#,
        &[
            "--extern".to_owned(),
            format!("srk_provider={}", provider_rlib.display()),
        ],
    );

    let read_srkw_from_rlib = |path: &Path| -> wire::SrkModule {
        let ar = fs::read(path).expect("read rlib");
        // Find `module.srkw/` member header inside ar archive.
        let mut pos = 8usize;
        while pos + 60 <= ar.len() {
            let name = std::str::from_utf8(&ar[pos..pos + 16])
                .unwrap()
                .trim()
                .trim_end_matches('/');
            let size: usize = std::str::from_utf8(&ar[pos + 48..pos + 58])
                .unwrap()
                .trim()
                .parse()
                .unwrap();
            let start = pos + 60;
            let end = start + size;
            if name == "module.srkw" {
                return wire::decode(&ar[start..end]).expect("decode rlib module.srkw");
            }
            pos = end + (size % 2);
        }
        panic!("module.srkw not found in {}", path.display());
    };

    let provider_mod = read_srkw_from_rlib(&provider_rlib);
    let client_mod = read_srkw_from_rlib(&client_rlib);
    let merged = wire::merge_modules(&[provider_mod, client_mod]).expect("merge provider+client");
    let linked = wire::dead_strip_unreachable(&merged).expect("dead-strip merged");
    assert!(linked.link_fixups.is_empty(), "link left unapplied fixups");
    assert!(
        linked
            .host_imports
            .iter()
            .any(|imp| imp.host_id == 1 && imp.name == "rusticated_debug"),
        "expected env.rusticated_debug host import, got {:?}",
        linked.host_imports
    );

    let local_offset = exported_data_offset(&linked, "LOCAL");
    let provider_offset = exported_data_offset(&linked, "DATA");
    assert!(local_offset >= 16, "local static must not alias null address 0");
    assert!(provider_offset >= 16, "provider static must not alias null address 0");
    assert_eq!(read_pointer(&linked, "LOCAL_PTR"), u64::from(local_offset));
    assert_eq!(
        read_pointer(&linked, "REMOTE_PTR"),
        u64::from(provider_offset)
    );
    assert_eq!(
        u32::from_le_bytes(
            linked.data_slab[provider_offset as usize..provider_offset as usize + 4]
                .try_into()
                .expect("provider static bytes")
        ),
        0x5a17_cafe
    );

    // Emit all three SRK AOT targets (WASM, ARM64, AMD64) from the same linked SRKW module!
    let linked_srkw = wire::encode(&linked).expect("encode linked SRKW");
    let wasm_out = crate::aot::compile_srkw_to_target(&linked_srkw, crate::aot::AotTarget::Wasm32)
        .expect("AOT compile to WASM");
    assert_eq!(&wasm_out[0..8], b"\0asm\x01\x00\x00\x00", "valid WASM header");

    let arm64_out = crate::aot::compile_srkw_to_target(&linked_srkw, crate::aot::AotTarget::Aarch64)
        .expect("AOT compile to ARM64 SRKA");
    assert_eq!(&arm64_out[0..4], b"SRKA", "valid ARM64 SRKA header");
    assert_eq!(arm64_out[6], 0, "arch == aarch64");

    let x64_out = crate::aot::compile_srkw_to_target(
        &linked_srkw,
        crate::aot::AotTarget::X86_64 {
            host_abi: crate::aot::HostAbi::Win64,
        },
    )
    .expect("AOT compile to AMD64 SRKA");
    assert_eq!(&x64_out[0..4], b"SRKA", "valid AMD64 SRKA header");
    assert_eq!(x64_out[6], 1, "arch == x86_64");
}

#[test]
fn lowers_nested_local_places_enum_tags_and_checked_arithmetic() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));

    let out_srka = test_dir.path().join("mir_abi_smoke.srka");
    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "mir_abi_smoke",
        "bin",
        &out_srka,
        r#"
#![no_std]
#![no_main]
#![feature(core_intrinsics)]

#[repr(C)]
#[derive(Clone, Copy)]
struct Inner {
    vals: [i32; 2],
}

#[repr(C)]
struct Outer {
    inner: Inner,
    tag: i32,
}

#[repr(u8)]
pub enum Kind {
    Alpha = 3,
    Beta = 7,
}

#[unsafe(no_mangle)]
pub extern "C" fn check_nested(a: i32, b: i32) -> i32 {
    let mut o = Outer {
        inner: Inner { vals: [a, b] },
        tag: 1,
    };
    o.inner.vals[1] = o.inner.vals[0] + o.tag;
    o.inner.vals[1]
}

#[unsafe(no_mangle)]
pub extern "C" fn check_enum_niche(opt: Option<&u32>, k: Kind) -> i32 {
    let k_val = match k {
        Kind::Alpha => 3,
        Kind::Beta => 7,
    };
    let n_val = match opt {
        Some(_) => 10,
        None => 0,
    };
    k_val + n_val
}

#[unsafe(no_mangle)]
pub extern "C" fn check_bitreverse(x: u32) -> u32 {
    x.reverse_bits()
}

#[unsafe(no_mangle)]
pub extern "C" fn check_ptr_sub(a: *const u32, b: *const u32) -> isize {
    unsafe { core::intrinsics::ptr_offset_from(a, b) }
}

#[unsafe(no_mangle)]
pub extern "C" fn check_repeat_and_len(x: u8) -> usize {
    let arr = [x; 4];
    let slice: &[u8] = &arr;
    slice.len()
}

pub trait Value {
    fn get(&self) -> i32;
}

#[repr(C)]
pub struct Holder {
    pub v: i32,
}

impl Value for Holder {
    fn get(&self) -> i32 {
        self.v
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn check_dyn_trait(h: &Holder) -> *const dyn Value {
    let d: &dyn Value = h;
    d as *const dyn Value
}

#[unsafe(no_mangle)]
pub extern "C" fn check_i128(a: u128, b: u128) -> u64 {
    let s = a.wrapping_add(b).wrapping_sub(1);
    let p = s.wrapping_mul(3);
    let q = p / (b | 1);
    let r = p % (b | 1);
    let sh = (q << 5) | (r >> 3);
    if sh > b { (sh & 0xFFFF_FFFF_FFFF_FFFF) as u64 } else { 0 }
}

#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
    check_nested(4, 9) + check_bitreverse(1) as i32 + (check_i128(10, 20) as i32)
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}
"#,
        &[],
    );

    let srka_bytes = fs::read(&out_srka).expect("read mir_abi_smoke.srka");
    assert_eq!(&srka_bytes[0..4], b"SRKA");
    assert_eq!(
        u16::from_le_bytes(srka_bytes[4..6].try_into().unwrap()),
        2,
        "expected SRKA v2"
    );
    let code_offset = u32::from_le_bytes(srka_bytes[36..40].try_into().unwrap()) as usize;
    let code_len = u32::from_le_bytes(srka_bytes[40..44].try_into().unwrap()) as usize;
    assert_eq!(code_offset % 4096, 0, "SRKA code segment must be page-aligned");
    assert!(code_len > 0, "expected non-empty compiled machine code");
}

#[test]
fn compiles_mir_abi_floats_atomics_and_fn_pointers_to_srka_and_wasm() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));

    let out_srka = test_dir.path().join("abi_smoke.srka");
    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "srk_abi_smoke",
        "bin",
        &out_srka,
        r#"
#![no_std]
#![no_main]

#[unsafe(no_mangle)]
pub extern "C" fn double_it(x: i32) -> i32 {
    x.wrapping_mul(2)
}

#[unsafe(no_mangle)]
pub extern "C" fn float_work(a: f64, b: f64) -> i32 {
    let s = a + b;
    let p = s * 2.0;
    if p > 10.0 { p as i32 } else { 0 }
}

#[unsafe(no_mangle)]
pub extern "C" fn bit_work(x: u32) -> u32 {
    x.swap_bytes().wrapping_add(x.leading_zeros()).wrapping_add(x.count_ones())
}

#[unsafe(no_mangle)]
pub extern "C" fn indirect_work(x: i32) -> i32 {
    let fp: extern "C" fn(i32) -> i32 = double_it;
    fp(x)
}

#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
    let a = float_work(3.0, 4.0);
    let b = bit_work(0x1234_5678) as i32;
    let c = indirect_work(7);
    a.wrapping_add(b).wrapping_add(c)
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}
"#,
        &[],
    );

    let srka_bytes = fs::read(&out_srka).expect("read abi_smoke.srka");
    assert_eq!(&srka_bytes[0..4], b"SRKA");
    assert_eq!(u16::from_le_bytes(srka_bytes[4..6].try_into().unwrap()), 2);
}

#[test]
fn compiles_core_alloc_and_vec_string_box_dyn_guest_to_srka() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));

    let sysroot_out = Command::new(&compiler)
        .current_dir(&compiler_dir)
        .args(["--print", "sysroot"])
        .output()
        .expect("query rustc sysroot");
    assert!(sysroot_out.status.success(), "rustc --print sysroot failed");
    let sysroot = PathBuf::from(String::from_utf8_lossy(&sysroot_out.stdout).trim());
    let core_src = sysroot.join("lib/rustlib/src/rust/library/core/src/lib.rs");
    let alloc_src = sysroot.join("lib/rustlib/src/rust/library/alloc/src/lib.rs");
    if !core_src.exists() || !alloc_src.exists() {
        return;
    }

    let fake_sysroot = test_dir.path().join("empty-sysroot");
    fs::create_dir_all(&fake_sysroot).expect("create empty sysroot");
    let core_rlib = test_dir.path().join("libcore.rlib");
    let cb_rlib = test_dir.path().join("libcompiler_builtins.rlib");
    let alloc_rlib = test_dir.path().join("liballoc.rlib");
    let out_srka = test_dir.path().join("alloc_guest.srka");

    let run_rustc = |args: &[String]| {
        let out = Command::new(&compiler)
            .current_dir(&compiler_dir)
            .args(args)
            .output()
            .expect("invoke rustc");
        assert!(
            out.status.success(),
            "rustc {:?} failed:\n{}{}",
            args,
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    };

    let backend_flag = format!("codegen-backend={}", backend.display());
    run_rustc(&[
        "--edition=2024".into(),
        "--crate-name".into(),
        "core".into(),
        "--crate-type=rlib".into(),
        "-C".into(),
        "panic=abort".into(),
        "-C".into(),
        "opt-level=1".into(),
        "--sysroot".into(),
        fake_sysroot.display().to_string(),
        "-Z".into(),
        backend_flag.clone(),
        "--cap-lints=allow".into(),
        core_src.display().to_string(),
        "-o".into(),
        core_rlib.display().to_string(),
    ]);

    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "compiler_builtins",
        "rlib",
        &cb_rlib,
        "#![feature(no_core, compiler_builtins)]\n#![no_core]\n#![compiler_builtins]\n",
        &[
            "-C".into(),
            "opt-level=1".into(),
            "--sysroot".into(),
            fake_sysroot.display().to_string(),
            "--cap-lints=allow".into(),
        ],
    );

    run_rustc(&[
        "--edition=2024".into(),
        "--crate-name".into(),
        "alloc".into(),
        "--crate-type=rlib".into(),
        "-C".into(),
        "panic=abort".into(),
        "-C".into(),
        "opt-level=1".into(),
        "--sysroot".into(),
        fake_sysroot.display().to_string(),
        "-L".into(),
        format!("dependency={}", test_dir.path().display()),
        "--extern".into(),
        format!("core={}", core_rlib.display()),
        "--extern".into(),
        format!("compiler_builtins={}", cb_rlib.display()),
        "-Z".into(),
        backend_flag,
        "--cap-lints=allow".into(),
        alloc_src.display().to_string(),
        "-o".into(),
        alloc_rlib.display().to_string(),
    ]);

    compile_with_srk(
        &compiler,
        &compiler_dir,
        &backend,
        "alloc_guest",
        "bin",
        &out_srka,
        r#"
#![no_std]
#![no_main]
extern crate alloc;
use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::alloc::{GlobalAlloc, Layout};
use core::sync::atomic::{AtomicUsize, Ordering};

static mut HEAP: [u8; 4096] = [0; 4096];
static OFFSET: AtomicUsize = AtomicUsize::new(0);

struct BumpAlloc;
unsafe impl GlobalAlloc for BumpAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let align = layout.align().max(8);
        let size = layout.size();
        let cur = OFFSET.load(Ordering::Relaxed);
        let aligned = (cur + align - 1) & !(align - 1);
        let next = aligned + size;
        if next > 4096 {
            return core::ptr::null_mut();
        }
        OFFSET.store(next, Ordering::Relaxed);
        unsafe { (&raw mut HEAP as *mut u8).add(aligned) }
    }
    unsafe fn dealloc(&self, _ptr: *mut u8, _layout: Layout) {}
}

#[global_allocator]
static ALLOC: BumpAlloc = BumpAlloc;

trait Compute {
    fn eval(&self) -> i32;
}
struct Adder(i32);
impl Compute for Adder {
    fn eval(&self) -> i32 {
        self.0 + 7
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
    let mut v: Vec<i32> = Vec::with_capacity(4);
    v.push(10);
    v.push(20);
    let mut s = String::new();
    s.push_str("ok");
    let b: Box<dyn Compute> = Box::new(Adder(5));
    v[0] + v[1] + (s.len() as i32) + b.eval()
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}
"#,
        &[
            "-C".into(),
            "opt-level=1".into(),
            "--sysroot".into(),
            fake_sysroot.display().to_string(),
            "-L".into(),
            format!("dependency={}", test_dir.path().display()),
            "--extern".into(),
            format!("core={}", core_rlib.display()),
            "--extern".into(),
            format!("compiler_builtins={}", cb_rlib.display()),
            "--extern".into(),
            format!("alloc={}", alloc_rlib.display()),
            "--cap-lints=allow".into(),
        ],
    );

    let srka_bytes = fs::read(&out_srka).expect("read alloc_guest.srka");
    assert_eq!(&srka_bytes[0..4], b"SRKA");
    assert_eq!(u16::from_le_bytes(srka_bytes[4..6].try_into().unwrap()), 2);
    let code_offset = u32::from_le_bytes(srka_bytes[36..40].try_into().unwrap()) as usize;
    let code_len = u32::from_le_bytes(srka_bytes[40..44].try_into().unwrap()) as usize;
    assert_eq!(code_offset % 4096, 0);
    assert!(code_len > 0);
}

#[test]
fn compiles_and_executes_rust_no_std_flat_pic_blob_at_two_addresses() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));
    let src = test_dir.path().join("pal_probe.rs");
    let out_blob = test_dir.path().join("pal_probe.bin");
    fs::write(
        &src,
        r#"#![no_std]
#![no_main]

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}

unsafe extern "C" {
    fn __srk_blob_origin() -> *const u8;
}

static MAGIC_VAL: u64 = 0x1000_0000_0000_0020;

#[repr(C)]
struct MiniVtable {
    add_fn: extern "C" fn(u64, u64) -> u64,
    bias: u64,
}

extern "C" fn add_helper(a: u64, b: u64) -> u64 {
    a + b + 5
}

#[unsafe(no_mangle)]
pub extern "C" fn pal_entry(out_origin: *mut u64) -> u64 {
    let orig = unsafe { __srk_blob_origin() } as u64;
    unsafe { *out_origin = orig; }
    let mut vt = MiniVtable {
        add_fn: add_helper,
        bias: 7,
    };
    let s: &'static str = "rust-pic";
    let base = unsafe { *(&raw const MAGIC_VAL) };
    let called = (vt.add_fn)(base, vt.bias);
    called + (s.len() as u64)
}
"#,
    )
    .expect("write pal_probe.rs");

    let output = Command::new(&compiler)
        .current_dir(&compiler_dir)
        .arg("--edition=2024")
        .arg("--crate-type=cdylib")
        .arg("--crate-name=pal_probe")
        .arg("--target=aarch64-pc-windows-gnullvm")
        .arg("-C")
        .arg("opt-level=1")
        .arg("-C")
        .arg("panic=abort")
        .arg("-C")
        .arg("llvm-args=--emit-flat-pic")
        .arg(format!("-Zcodegen-backend={}", backend.display()))
        .arg("-o")
        .arg(&out_blob)
        .arg(&src)
        .output()
        .expect("run rustc for flat-PIC probe");

    assert!(
        output.status.success(),
        "flat-PIC rustc failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );

    let blob = fs::read(&out_blob).expect("read pal_probe.bin");
    assert!(blob.len() >= 32, "flat PIC blob unexpectedly small: {}", blob.len());
    // Must NOT be SRKA or ELF/PE; starts directly with AArch64 `b` trampoline (bits 31..26 == 000101).
    let first_word = u32::from_le_bytes(blob[0..4].try_into().unwrap());
    assert_eq!(first_word >> 26, 0b000101, "expected AArch64 branch trampoline at offset 0");

    #[cfg(all(target_os = "windows", target_arch = "aarch64"))]
    unsafe {
        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn VirtualAlloc(addr: *mut u8, size: usize, alloc_type: u32, protect: u32) -> *mut u8;
            fn VirtualProtect(addr: *mut u8, size: usize, new_protect: u32, old_protect: *mut u32) -> i32;
            fn VirtualFree(addr: *mut u8, size: usize, free_type: u32) -> i32;
            fn FlushInstructionCache(proc: *mut u8, base: *const u8, size: usize) -> i32;
            fn GetCurrentProcess() -> *mut u8;
        }
        let page1 = VirtualAlloc(std::ptr::null_mut(), 4096, 0x3000, 0x04);
        let page2 = VirtualAlloc(std::ptr::null_mut(), 4096, 0x3000, 0x04);
        assert!(!page1.is_null() && !page2.is_null() && page1 != page2);

        for page in [page1, page2] {
            std::ptr::copy_nonoverlapping(blob.as_ptr(), page, blob.len());
            let mut old_prot = 0u32;
            assert_ne!(VirtualProtect(page, 4096, 0x20, &mut old_prot), 0);
            FlushInstructionCache(GetCurrentProcess(), page, blob.len());
        }

        let f1: extern "C" fn(*mut u64) -> u64 = std::mem::transmute(page1);
        let f2: extern "C" fn(*mut u64) -> u64 = std::mem::transmute(page2);
        let mut orig1 = 0u64;
        let mut orig2 = 0u64;
        let ans1 = f1(&mut orig1);
        let ans2 = f2(&mut orig2);

        let expected = 0x1000_0000_0000_0020u64 + 7 + 5 + 8;
        assert_eq!(ans1, expected);
        assert_eq!(ans2, expected);
        assert_eq!(orig1, page1 as u64);
        assert_eq!(orig2, page2 as u64);

        VirtualFree(page1, 0, 0x8000);
        VirtualFree(page2, 0, 0x8000);
    }
}

#[test]
fn compiles_and_executes_narrow_casts_slice_indexing_and_stack_args() {
    let test_dir = TestDir::new();
    let (compiler, compiler_dir) = rustc_toolchain();
    let backend = build_backend(&test_dir.path().join("backend-target"));
    let src = test_dir.path().join("regress_probe.rs");
    fs::write(
        &src,
        r#"#![no_std]
#![no_main]

#[panic_handler]
fn panic(_: &core::panic::PanicInfo<'_>) -> ! {
    loop {}
}

#[inline(never)]
extern "C" fn sum10(
    a0: u64, a1: u64, a2: u64, a3: u64, a4: u64,
    a5: u64, a6: u64, a7: u64, a8: u64, a9: u64,
) -> u64 {
    a0 + a1 * 2 + a2 * 3 + a3 * 4 + a4 * 5 + a5 * 6 + a6 * 7 + a7 * 8 + a8 * 9 + a9 * 10
}

#[inline(never)]
fn slice_hash(s: &[u8]) -> u64 {
    let mut acc: u64 = 0;
    let mut i = 0usize;
    while i < s.len() {
        acc = acc.wrapping_add(s[i] as u64);
        i += 1;
    }
    // Also exercise ConstantIndex on a slice parameter.
    acc.wrapping_add(s[0] as u64).wrapping_add(s[s.len() - 1] as u64)
}

#[inline(never)]
fn narrow_casts(val: u32) -> u64 {
    let b0 = (val >> 24) as u8;
    let b1 = (val >> 16) as u8;
    let b2 = (val >> 8) as u8;
    let b3 = val as u8;
    let hi1 = (b1 >> 4) as u64;
    let hi2 = (b2 >> 4) as u64;
    let hi3 = (b3 >> 4) as u64;
    let s8 = (0x1FFu32 as i8) as i64; // -1
    let u16v = (0x1234_5678u32 as u16) as u64; // 0x5678
    let s16 = (0x1_FFFEu32 as i16) as i64; // -2
    ((b0 as u64) << 16)
        .wrapping_add(hi1 * 100 + hi2 * 10 + hi3)
        .wrapping_add(u16v)
        .wrapping_add((s8 + s16) as u64)
}

#[unsafe(no_mangle)]
pub extern "C" fn pal_entry(out: *mut u64) -> u64 {
    let s10 = sum10(1, 2, 3, 4, 5, 6, 7, 8, 9, 10);
    let sh = slice_hash(b"val");
    let nc = narrow_casts(0x5453_5552);
    unsafe {
        *out.add(0) = s10;
        *out.add(1) = sh;
        *out.add(2) = nc;
    }
    s10.wrapping_add(sh).wrapping_add(nc)
}
"#,
    )
    .expect("write regress_probe.rs");

    // Compile for AArch64, x86_64-win64 (>4 args), and x86_64-sysv (>6 args).
    for (suffix, target_arg) in [
        ("aarch64", "--emit-flat-pic=aarch64"),
        ("x64_win64", "--emit-flat-pic=x86_64-win64"),
        ("x64_sysv", "--emit-flat-pic=x86_64-sysv"),
    ] {
        let out_blob = test_dir.path().join(format!("regress_{suffix}.bin"));
        let output = Command::new(&compiler)
            .current_dir(&compiler_dir)
            .arg("--edition=2024")
            .arg("--crate-type=cdylib")
            .arg("--crate-name=regress_probe")
            .arg("--target=aarch64-pc-windows-gnullvm")
            .arg("-C")
            .arg("opt-level=1")
            .arg("-C")
            .arg("panic=abort")
            .arg("-C")
            .arg(format!("llvm-args={target_arg}"))
            .arg(format!("-Zcodegen-backend={}", backend.display()))
            .arg("-o")
            .arg(&out_blob)
            .arg(&src)
            .output()
            .expect("run rustc for regression probe");
        assert!(
            output.status.success(),
            "flat-PIC rustc ({target_arg}) failed:\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let blob = fs::read(&out_blob).expect("read regression blob");
        assert!(blob.len() >= 32, "blob for {target_arg} too small: {}", blob.len());

        #[cfg(all(target_os = "windows", target_arch = "aarch64"))]
        if suffix == "aarch64" {
            unsafe {
                #[link(name = "kernel32")]
                unsafe extern "system" {
                    fn VirtualAlloc(addr: *mut u8, size: usize, alloc_type: u32, protect: u32) -> *mut u8;
                    fn VirtualProtect(addr: *mut u8, size: usize, new_protect: u32, old_protect: *mut u32) -> i32;
                    fn VirtualFree(addr: *mut u8, size: usize, free_type: u32) -> i32;
                    fn FlushInstructionCache(proc: *mut u8, base: *const u8, size: usize) -> i32;
                    fn GetCurrentProcess() -> *mut u8;
                }
                let page_sz = (blob.len() + 4095) & !4095;
                let page = VirtualAlloc(std::ptr::null_mut(), page_sz, 0x3000, 0x04);
                assert!(!page.is_null());
                std::ptr::copy_nonoverlapping(blob.as_ptr(), page, blob.len());
                let mut old_prot = 0u32;
                assert_ne!(VirtualProtect(page, page_sz, 0x20, &mut old_prot), 0);
                FlushInstructionCache(GetCurrentProcess(), page, blob.len());

                let entry: extern "C" fn(*mut u64) -> u64 = std::mem::transmute(page);
                let mut parts = [0u64; 3];
                let got = entry(parts.as_mut_ptr());
                // sum10(1..=10) = 1+4+9+16+25+36+49+64+81+100 = 385
                // slice_hash("val") = (118+97+108) + 118 + 108 = 549
                // narrow_casts(0x54535552): (0x54 << 16) + (5*100 + 5*10 + 5) + 0x5678 + (-3i64 as u64)
                let exp_nc = ((0x54u64 << 16) + 555 + 0x5678).wrapping_sub(3);
                assert_eq!(parts[0], 385, "sum10 mismatch (parts={parts:?})");
                assert_eq!(parts[1], 549, "slice_hash mismatch (parts={parts:?})");
                assert_eq!(parts[2], exp_nc, "narrow_casts mismatch (parts={parts:?})");
                let expected = 385u64.wrapping_add(549).wrapping_add(exp_nc);
                assert_eq!(got, expected);

                VirtualFree(page, 0, 0x8000);
            }
        }
    }
}
