//! Standard synchronous Rust coreutils source crate.
//!
//! `mohabbat/rustast` deterministically rewrites every function in this crate
//! touching `std::fs::*`, `std::env::*`, `println!`/`eprintln!`, or
//! `std::process::exit` into strictly asynchronous `async fn` + `ctx: &CoreutilCtx`
//! + `Result<_, CoreutilExit>` under `mohabbat/rusticated-jit/kabibi-coreutils/`.

pub mod ctx;

pub use ctx::{CoreutilCtx, CoreutilExit, CtxStderr, CtxStdin, CtxStdout, VarError};

/// Returns the list of in-process coreutil command names supported by this crate.
pub const SUPPORTED_COMMANDS: &[&str] = &[
    "echo", "pwd", "env", "basename", "dirname", "cat", "head", "tail", "wc", "ls", "mkdir", "rm",
    "cp", "mv", "touch", "tr", "grep", "sort", "uniq", "cut",
];

/// Dispatches an in-process coreutil command by name, returning `Some(exit_code)` if handled.
pub fn dispatch(name: &str, argv: &[String]) -> Option<i32> {
    match name {
        "echo" => Some(cmd_echo(argv)),
        "pwd" => Some(cmd_pwd()),
        "env" => Some(cmd_env(argv)),
        "basename" => Some(cmd_basename(argv)),
        "dirname" => Some(cmd_dirname(argv)),
        "cat" => Some(cmd_cat(argv)),
        "head" => Some(cmd_head(argv)),
        "tail" => Some(cmd_tail(argv)),
        "wc" => Some(cmd_wc(argv)),
        "ls" => Some(cmd_ls(argv)),
        "mkdir" => Some(cmd_mkdir(argv)),
        "rm" => Some(cmd_rm(argv)),
        "cp" => Some(cmd_cp(argv)),
        "mv" => Some(cmd_mv(argv)),
        "touch" => Some(cmd_touch(argv)),
        "tr" => Some(cmd_tr(argv)),
        "grep" => Some(cmd_grep(argv)),
        "sort" => Some(cmd_sort(argv)),
        "uniq" => Some(cmd_uniq(argv)),
        "cut" => Some(cmd_cut(argv)),
        _ => None,
    }
}

fn resolve_path(path: &str) -> String {
    if path.starts_with('/') || path.starts_with('\\') || (path.len() >= 2 && path.as_bytes()[1] == b':') {
        return path.to_string();
    }
    match std::env::current_dir() {
        Ok(cwd) => {
            let base = cwd.to_string_lossy();
            if base.is_empty() || base == "." {
                path.to_string()
            } else if base.ends_with('/') || base.ends_with('\\') {
                format!("{base}{path}")
            } else {
                format!("{base}/{path}")
            }
        }
        Err(_) => path.to_string(),
    }
}

fn cmd_echo(argv: &[String]) -> i32 {
    let mut no_newline = false;
    let mut idx = 0usize;
    if argv.first().map(|s| s.as_str()) == Some("-n") {
        no_newline = true;
        idx = 1;
    }
    let joined = argv[idx..].join(" ");
    if no_newline {
        print!("{joined}");
    } else {
        println!("{joined}");
    }
    0
}

fn cmd_pwd() -> i32 {
    match std::env::current_dir() {
        Ok(p) => {
            println!("{}", p.to_string_lossy());
            0
        }
        Err(e) => {
            eprintln!("pwd: {e:?}");
            1
        }
    }
}

fn cmd_env(argv: &[String]) -> i32 {
    if let Some(key) = argv.first() {
        match std::env::var(key) {
            Ok(val) => {
                println!("{val}");
                return 0;
            }
            Err(_) => {
                std::process::exit(1);
            }
        }
    }
    let mut pairs: Vec<(String, String)> = std::env::vars().collect();
    pairs.sort_by(|a, b| a.0.cmp(&b.0));
    for (k, v) in pairs {
        println!("{k}={v}");
    }
    0
}

fn cmd_basename(argv: &[String]) -> i32 {
    let Some(raw) = argv.first() else {
        eprintln!("basename: missing operand");
        return 1;
    };
    let trimmed = raw.trim_end_matches(['/', '\\']);
    let mut base = if trimmed.is_empty() {
        "/"
    } else if let Some((_, tail)) = trimmed.rsplit_once(['/', '\\']) {
        tail
    } else {
        trimmed
    };
    if let Some(suffix) = argv.get(1) {
        if let Some(stripped) = base.strip_suffix(suffix.as_str()) {
            if !stripped.is_empty() {
                base = stripped;
            }
        }
    }
    println!("{base}");
    0
}

fn cmd_dirname(argv: &[String]) -> i32 {
    let Some(raw) = argv.first() else {
        eprintln!("dirname: missing operand");
        return 1;
    };
    let trimmed = raw.trim_end_matches(['/', '\\']);
    let dir = if trimmed.is_empty() {
        "/"
    } else if let Some((head, _)) = trimmed.rsplit_once(['/', '\\']) {
        if head.is_empty() { "/" } else { head }
    } else {
        "."
    };
    println!("{dir}");
    0
}

fn cmd_cat(argv: &[String]) -> i32 {
    if argv.is_empty() {
        return 0;
    }
    let mut status = 0;
    for path in argv {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => print!("{content}"),
            Err(e) => {
                eprintln!("cat: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_head(argv: &[String]) -> i32 {
    let mut count = 10usize;
    let mut idx = 0usize;
    if argv.get(0).map(|s| s.as_str()) == Some("-n") {
        if let Some(n_str) = argv.get(1) {
            if let Ok(n) = n_str.parse::<usize>() {
                count = n;
                idx = 2;
            }
        }
    }
    let mut status = 0;
    for path in &argv[idx..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for line in content.lines().take(count) {
                    println!("{line}");
                }
            }
            Err(e) => {
                eprintln!("head: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_tail(argv: &[String]) -> i32 {
    let mut count = 10usize;
    let mut idx = 0usize;
    if argv.get(0).map(|s| s.as_str()) == Some("-n") {
        if let Some(n_str) = argv.get(1) {
            if let Ok(n) = n_str.parse::<usize>() {
                count = n;
                idx = 2;
            }
        }
    }
    let mut status = 0;
    for path in &argv[idx..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                let lines: Vec<&str> = content.lines().collect();
                let start = lines.len().saturating_sub(count);
                for line in &lines[start..] {
                    println!("{line}");
                }
            }
            Err(e) => {
                eprintln!("tail: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_wc(argv: &[String]) -> i32 {
    let mut lines_only = false;
    let mut idx = 0usize;
    if argv.first().map(|s| s.as_str()) == Some("-l") {
        lines_only = true;
        idx = 1;
    }
    let mut status = 0;
    for path in &argv[idx..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                let line_count = content.lines().count();
                if lines_only {
                    println!("{line_count} {path}");
                } else {
                    let word_count = content.split_whitespace().count();
                    let byte_count = content.len();
                    println!("{line_count} {word_count} {byte_count} {path}");
                }
            }
            Err(e) => {
                eprintln!("wc: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_ls(argv: &[String]) -> i32 {
    let mut show_all = false;
    let mut targets: Vec<&str> = Vec::new();
    for arg in argv {
        if arg == "-a" || arg == "-la" || arg == "-al" {
            show_all = true;
        } else if !arg.starts_with('-') {
            targets.push(arg.as_str());
        }
    }
    if targets.is_empty() {
        targets.push(".");
    }
    let mut status = 0;
    for target in targets {
        let full = resolve_path(target);
        match std::fs::read_dir(&full) {
            Ok(entries) => {
                let mut names: Vec<String> = Vec::new();
                for entry in entries {
                    if let Ok(entry) = entry {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        if !show_all && name.starts_with('.') {
                            continue;
                        }
                        names.push(name);
                    }
                }
                names.sort();
                for name in names {
                    println!("{name}");
                }
            }
            Err(e) => {
                eprintln!("ls: {target}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn mkdir_p(path: &str) -> std::io::Result<()> {
    let mut cur = String::new();
    for part in path.split('/') {
        if part.is_empty() {
            if cur.is_empty() {
                cur.push('/');
            }
            continue;
        }
        if !cur.is_empty() && !cur.ends_with('/') {
            cur.push('/');
        }
        cur.push_str(part);
        if std::fs::metadata(&cur).is_err() {
            let _ = std::fs::create_dir(&cur);
        }
    }
    if std::fs::metadata(path).is_ok() {
        Ok(())
    } else {
        std::fs::create_dir(path)
    }
}

fn rm_rf(root: &str) -> std::io::Result<()> {
    if std::fs::remove_file(root).is_ok() {
        return Ok(());
    }
    let mut dirs_to_visit = vec![root.to_string()];
    let mut dirs_postorder: Vec<String> = Vec::new();
    while let Some(dir) = dirs_to_visit.pop() {
        dirs_postorder.push(dir.clone());
        let entries = std::fs::read_dir(&dir)?;
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name().to_string_lossy().into_owned();
            let child = if dir.ends_with('/') {
                format!("{dir}{name}")
            } else {
                format!("{dir}/{name}")
            };
            if entry.metadata().map(|m| m.is_dir()).unwrap_or(false) {
                dirs_to_visit.push(child);
            } else {
                std::fs::remove_file(&child)?;
            }
        }
    }
    for dir in dirs_postorder.into_iter().rev() {
        std::fs::remove_dir(&dir)?;
    }
    Ok(())
}

fn cmd_mkdir(argv: &[String]) -> i32 {
    let mut parents = false;
    let mut status = 0;
    for arg in argv {
        if arg == "-p" {
            parents = true;
            continue;
        }
        let full = resolve_path(arg);
        let res = if parents {
            mkdir_p(&full)
        } else {
            std::fs::create_dir(&full)
        };
        if let Err(e) = res {
            eprintln!("mkdir: {arg}: {e:?}");
            status = 1;
        }
    }
    status
}

fn cmd_rm(argv: &[String]) -> i32 {
    let mut recursive = false;
    let mut force = false;
    let mut status = 0;
    for arg in argv {
        if arg.starts_with('-') && arg.len() > 1 {
            if arg.contains('r') || arg.contains('R') {
                recursive = true;
            }
            if arg.contains('f') {
                force = true;
            }
            continue;
        }
        let full = resolve_path(arg);
        let res = if recursive {
            rm_rf(&full)
        } else {
            std::fs::remove_file(&full)
        };
        if let Err(e) = res {
            if !force {
                eprintln!("rm: {arg}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_cp(argv: &[String]) -> i32 {
    if argv.len() < 2 {
        eprintln!("cp: missing file operand");
        return 1;
    }
    let src = resolve_path(&argv[0]);
    let dst = resolve_path(&argv[1]);
    match std::fs::copy(&src, &dst) {
        Ok(_) => 0,
        Err(e) => {
            eprintln!("cp: {e:?}");
            1
        }
    }
}

fn cmd_mv(argv: &[String]) -> i32 {
    if argv.len() < 2 {
        eprintln!("mv: missing file operand");
        return 1;
    }
    let src = resolve_path(&argv[0]);
    let dst = resolve_path(&argv[1]);
    match std::fs::rename(&src, &dst) {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("mv: {e:?}");
            1
        }
    }
}

fn cmd_touch(argv: &[String]) -> i32 {
    let mut status = 0;
    for arg in argv {
        let full = resolve_path(arg);
        if std::fs::metadata(&full).is_err() {
            if let Err(e) = std::fs::write(&full, b"") {
                eprintln!("touch: {arg}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_tr(argv: &[String]) -> i32 {
    if argv.len() < 3 {
        eprintln!("tr: usage: tr <from> <to> <text>");
        return 1;
    }
    let from: Vec<char> = argv[0].chars().collect();
    let to: Vec<char> = argv[1].chars().collect();
    let mut out = String::new();
    for ch in argv[2].chars() {
        if let Some(pos) = from.iter().position(|&c| c == ch) {
            if let Some(&rep) = to.get(pos).or_else(|| to.last()) {
                out.push(rep);
                continue;
            }
        }
        out.push(ch);
    }
    println!("{out}");
    0
}

fn cmd_grep(argv: &[String]) -> i32 {
    if argv.len() < 2 {
        eprintln!("grep: usage: grep <pattern> <file...>");
        return 2;
    }
    let pattern = &argv[0];
    let mut matched = false;
    for path in &argv[1..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for line in content.lines() {
                    if line.contains(pattern.as_str()) {
                        println!("{line}");
                        matched = true;
                    }
                }
            }
            Err(e) => {
                eprintln!("grep: {path}: {e:?}");
                return 2;
            }
        }
    }
    if matched { 0 } else { 1 }
}

fn cmd_sort(argv: &[String]) -> i32 {
    let mut reverse = false;
    let mut files: Vec<&str> = Vec::new();
    for arg in argv {
        if arg == "-r" {
            reverse = true;
        } else {
            files.push(arg.as_str());
        }
    }
    let mut all_lines: Vec<String> = Vec::new();
    for path in files {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for line in content.lines() {
                    all_lines.push(line.to_string());
                }
            }
            Err(e) => {
                eprintln!("sort: {path}: {e:?}");
                return 1;
            }
        }
    }
    all_lines.sort();
    if reverse {
        all_lines.reverse();
    }
    for line in all_lines {
        println!("{line}");
    }
    0
}

fn cmd_uniq(argv: &[String]) -> i32 {
    let Some(path) = argv.first() else {
        return 0;
    };
    let full = resolve_path(path);
    match std::fs::read_to_string(&full) {
        Ok(content) => {
            let mut prev: Option<&str> = None;
            for line in content.lines() {
                if prev != Some(line) {
                    println!("{line}");
                    prev = Some(line);
                }
            }
            0
        }
        Err(e) => {
            eprintln!("uniq: {path}: {e:?}");
            1
        }
    }
}

fn cmd_cut(argv: &[String]) -> i32 {
    let mut delim = '\t';
    let mut field = 1usize;
    let mut idx = 0usize;
    while idx < argv.len() {
        if argv[idx] == "-d" && idx + 1 < argv.len() {
            if let Some(ch) = argv[idx + 1].chars().next() {
                delim = ch;
            }
            idx += 2;
        } else if argv[idx] == "-f" && idx + 1 < argv.len() {
            if let Ok(n) = argv[idx + 1].parse::<usize>() {
                field = n.max(1);
            }
            idx += 2;
        } else {
            break;
        }
    }
    let mut status = 0;
    for path in &argv[idx..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for line in content.lines() {
                    let piece = line.split(delim).nth(field - 1).unwrap_or("");
                    println!("{piece}");
                }
            }
            Err(e) => {
                eprintln!("cut: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}
