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
"#,
        &[],
    );

    let linked_output = test_dir.path().join("linked.srkw");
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

#[unsafe(no_mangle)]
pub static LOCAL: u32 = 0x1357_2468;
#[unsafe(no_mangle)]
pub static LOCAL_PTR: &u32 = &LOCAL;
#[unsafe(no_mangle)]
pub static REMOTE_PTR: &u32 = &srk_provider::DATA;

#[unsafe(no_mangle)]
pub extern "C" fn main() {}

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

    let linked_bytes = fs::read(linked_output).expect("read linked SRKW module");
    let linked = wire::decode(&linked_bytes).expect("decode linked SRKW module");
    assert!(linked.link_fixups.is_empty(), "link left unapplied fixups");

    let local_offset = exported_data_offset(&linked, "LOCAL");
    let provider_offset = exported_data_offset(&linked, "DATA");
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
}
