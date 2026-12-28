use std::process::Command;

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
}
