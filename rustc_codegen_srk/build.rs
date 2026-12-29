use std::path::PathBuf;
use std::process::Command;

fn zig_target_triple() -> String {
    let arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_else(|_| "aarch64".to_owned());
    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_else(|_| "windows".to_owned());
    let env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();

    let zig_arch = match arch.as_str() {
        "x86_64" => "x86_64",
        "aarch64" => "aarch64",
        other => other,
    };
    match (os.as_str(), env.as_str()) {
        ("windows", "gnu") => format!("{zig_arch}-windows-gnu"),
        ("windows", "msvc") => format!("{zig_arch}-windows-msvc"),
        ("linux", "musl") => format!("{zig_arch}-linux-musl"),
        ("linux", _) => format!("{zig_arch}-linux-gnu"),
        ("macos", _) => format!("{zig_arch}-macos"),
        (o, _) => format!("{zig_arch}-{o}"),
    }
}

fn main() {
    if cfg!(all(target_os = "windows", target_env = "gnu")) {
        if let Ok(output) = Command::new("rustc").args(["--print", "sysroot"]).output() {
            if output.status.success() {
                let sysroot = String::from_utf8_lossy(&output.stdout).trim().to_owned();
                if !sysroot.is_empty() {
                    println!("cargo:rustc-link-search=native={sysroot}\\bin");
                }
            }
        }
    }

    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let mohabbat_dir = manifest_dir
        .parent()
        .expect("repo root")
        .join("mohabbat");
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    let prefix_dir = out_dir.join("srk-aot-prefix");

    for rel in [
        "build.zig",
        "hourglass/hourglass.zig",
        "hourglass/srk/opcode.zig",
        "hourglass/srk/wire.zig",
        "hourglass/backend/aarch64.zig",
        "hourglass/backend/x86_64.zig",
        "hourglass/backend/srk_aot.zig",
        "hourglass/backend/srk_aot_cabi.zig",
        "hourglass/backend/wasm_emit.zig",
        "hourglass/jit/compile.zig",
        "hourglass/jit/ssa_promote.zig",
        "hourglass/jit/liveness.zig",
        "hourglass/jit/regalloc.zig",
    ] {
        println!(
            "cargo:rerun-if-changed={}",
            mohabbat_dir.join(rel).display()
        );
    }

    let target = zig_target_triple();
    let status = Command::new("zig")
        .current_dir(&mohabbat_dir)
        .args(["build", "srk-aot-lib", "--prefix"])
        .arg(&prefix_dir)
        .arg(format!("-Dtarget={target}"))
        .status()
        .expect("failed to execute `zig build srk-aot-lib`");
    assert!(
        status.success(),
        "`zig build srk-aot-lib -Dtarget={target}` failed with status {status}"
    );

    println!("cargo:rustc-link-search=native={}", prefix_dir.join("lib").display());
    println!("cargo:rustc-link-lib=static=srk_aot");
}
