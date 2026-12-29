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
    "echo", "pwd", "env", "tty", "basename", "dirname", "cat", "head", "tail", "wc", "ls", "mkdir",
    "rm", "cp", "mv", "touch", "tr", "grep", "sort", "uniq", "cut", "find", "sed", "stat",
    "readlink", "which", "tee", "chmod", "ln", "xargs",
];

/// Dispatches an in-process coreutil command by name, returning `Some(exit_code)` if handled.
pub fn dispatch(ctx: &CoreutilCtx, name: &str, argv: &[String]) -> Option<i32> {
    if name == "xargs" {
        return Some(cmd_xargs(ctx, argv));
    }
    dispatch_leaf(ctx, name, argv)
}

fn dispatch_leaf(ctx: &CoreutilCtx, name: &str, argv: &[String]) -> Option<i32> {
    match name {
        "echo" => Some(cmd_echo(argv)),
        "pwd" => Some(cmd_pwd()),
        "env" => Some(cmd_env(argv)),
        "tty" => Some(cmd_tty(ctx, argv)),
        "basename" => Some(cmd_basename(argv)),
        "dirname" => Some(cmd_dirname(argv)),
        "cat" => Some(cmd_cat(ctx, argv)),
        "head" => Some(cmd_head(ctx, argv)),
        "tail" => Some(cmd_tail(ctx, argv)),
        "wc" => Some(cmd_wc(ctx, argv)),
        "ls" => Some(cmd_ls(ctx, argv)),
        "mkdir" => Some(cmd_mkdir(argv)),
        "rm" => Some(cmd_rm(argv)),
        "cp" => Some(cmd_cp(argv)),
        "mv" => Some(cmd_mv(argv)),
        "touch" => Some(cmd_touch(argv)),
        "tr" => Some(cmd_tr(ctx, argv)),
        "grep" => Some(cmd_grep(ctx, argv)),
        "sort" => Some(cmd_sort(ctx, argv)),
        "uniq" => Some(cmd_uniq(ctx, argv)),
        "cut" => Some(cmd_cut(ctx, argv)),
        "find" => Some(cmd_find(argv)),
        "sed" => Some(cmd_sed(ctx, argv)),
        "stat" => Some(cmd_stat(argv)),
        "readlink" => Some(cmd_readlink(argv)),
        "which" => Some(cmd_which(argv)),
        "tee" => Some(cmd_tee(ctx, argv)),
        "chmod" => Some(cmd_chmod(argv)),
        "ln" => Some(cmd_ln(argv)),
        _ => None,
    }
}

fn cmd_tty(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let silent = argv.iter().any(|a| a == "-s" || a == "--silent" || a == "--quiet");
    if ctx.stdin_is_tty() {
        if !silent {
            println!("/dev/tty");
        }
        0
    } else {
        if !silent {
            println!("not a tty");
        }
        1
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

fn cmd_cat(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    if argv.is_empty() {
        let input = ctx.read_stdin_string();
        if !input.is_empty() {
            print!("{input}");
        }
        return 0;
    }
    let mut status = 0;
    for path in argv {
        if path == "-" {
            let input = ctx.read_stdin_string();
            print!("{input}");
            continue;
        }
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

fn cmd_head(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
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
    if idx >= argv.len() {
        let content = ctx.read_stdin_string();
        for line in content.lines().take(count) {
            println!("{line}");
        }
        return 0;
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

fn cmd_tail(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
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
    if idx >= argv.len() {
        let content = ctx.read_stdin_string();
        let lines: Vec<&str> = content.lines().collect();
        let start = lines.len().saturating_sub(count);
        for line in &lines[start..] {
            println!("{line}");
        }
        return 0;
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

fn cmd_wc(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut lines_only = false;
    let mut idx = 0usize;
    if argv.first().map(|s| s.as_str()) == Some("-l") {
        lines_only = true;
        idx = 1;
    }
    if idx >= argv.len() {
        let content = ctx.read_stdin_string();
        let line_count = content.lines().count();
        if lines_only {
            println!("{line_count}");
        } else {
            let word_count = content.split_whitespace().count();
            let byte_count = content.len();
            println!("{line_count} {word_count} {byte_count}");
        }
        return 0;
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

fn cmd_ls(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut show_all = false;
    let mut long_fmt = false;
    let mut one_per_line = false;
    let mut color_override: Option<bool> = None;
    let mut targets: Vec<&str> = Vec::new();
    for arg in argv {
        if arg == "--color=always" || arg == "--color" {
            color_override = Some(true);
        } else if arg == "--color=never" {
            color_override = Some(false);
        } else if arg == "--color=auto" {
            color_override = None;
        } else if arg.starts_with('-') && arg.len() > 1 {
            for ch in arg[1..].chars() {
                match ch {
                    'a' | 'A' => show_all = true,
                    'l' => long_fmt = true,
                    '1' => one_per_line = true,
                    _ => {}
                }
            }
        } else {
            targets.push(arg.as_str());
        }
    }
    if targets.is_empty() {
        targets.push(".");
    }
    let colorize = color_override.unwrap_or_else(|| ctx.should_colorize());
    let term_w = ctx.term_cols();
    let multi_col = !long_fmt && !one_per_line && ctx.stdout_is_tty();

    let mut status = 0;
    for target in targets {
        let full = resolve_path(target);
        match std::fs::read_dir(&full) {
            Ok(entries) => {
                // (name, is_dir, is_exec, size)
                let mut items: Vec<(String, bool, bool, u64)> = Vec::new();
                for entry in entries {
                    if let Ok(entry) = entry {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        if !show_all && name.starts_with('.') {
                            continue;
                        }
                        let meta = entry.metadata().ok();
                        let is_dir = meta.as_ref().map(|m| m.is_dir()).unwrap_or(false);
                        let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
                        let is_exec = !is_dir
                            && (name.ends_with(".sh")
                                || name.ends_with(".exe")
                                || name.ends_with(".bat"));
                        items.push((name, is_dir, is_exec, size));
                    }
                }
                items.sort_by(|a, b| a.0.cmp(&b.0));

                let fmt_name = |name: &str, is_dir: bool, is_exec: bool| -> String {
                    if !colorize {
                        return name.to_string();
                    }
                    if is_dir {
                        format!("\x1b[1;34m{name}\x1b[0m")
                    } else if is_exec {
                        format!("\x1b[1;32m{name}\x1b[0m")
                    } else {
                        name.to_string()
                    }
                };

                if long_fmt {
                    for (name, is_dir, is_exec, size) in &items {
                        let perm = if *is_dir {
                            "drwxr-xr-x"
                        } else if *is_exec {
                            "-rwxr-xr-x"
                        } else {
                            "-rw-r--r--"
                        };
                        let shown = fmt_name(name, *is_dir, *is_exec);
                        println!("{perm} {size:>8} {shown}");
                    }
                } else if multi_col && !items.is_empty() {
                    let max_len = items.iter().map(|i| i.0.chars().count()).max().unwrap_or(1);
                    let col_w = max_len + 2;
                    let cols = (term_w / col_w).max(1);
                    let rows = items.len().div_ceil(cols);
                    for r in 0..rows {
                        let mut line = String::new();
                        for c in 0..cols {
                            let idx = c * rows + r;
                            if idx >= items.len() {
                                continue;
                            }
                            let (name, is_dir, is_exec, _) = &items[idx];
                            line.push_str(&fmt_name(name, *is_dir, *is_exec));
                            if c + 1 < cols && (c + 1) * rows + r < items.len() {
                                let pad = col_w.saturating_sub(name.chars().count());
                                for _ in 0..pad {
                                    line.push(' ');
                                }
                            }
                        }
                        println!("{line}");
                    }
                } else {
                    for (name, is_dir, is_exec, _) in &items {
                        println!("{}", fmt_name(name, *is_dir, *is_exec));
                    }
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

fn cmd_tr(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    if argv.len() < 2 {
        eprintln!("tr: usage: tr <from> <to> [text]");
        return 1;
    }
    let from: Vec<char> = argv[0].chars().collect();
    let to: Vec<char> = argv[1].chars().collect();
    let input = if let Some(inline) = argv.get(2) {
        inline.clone()
    } else {
        ctx.read_stdin_string()
    };
    let mut out = String::new();
    for ch in input.chars() {
        if let Some(pos) = from.iter().position(|&c| c == ch) {
            if let Some(&rep) = to.get(pos).or_else(|| to.last()) {
                out.push(rep);
                continue;
            }
        }
        out.push(ch);
    }
    if argv.len() >= 3 {
        println!("{out}");
    } else {
        print!("{out}");
    }
    0
}

fn highlight_grep_line(line: &str, pattern: &str, ignore_case: bool, colorize: bool) -> Option<String> {
    if pattern.is_empty() {
        return Some(line.to_string());
    }
    if !ignore_case {
        if !line.contains(pattern) {
            return None;
        }
        if !colorize {
            return Some(line.to_string());
        }
        let highlighted = line.replace(pattern, &format!("\x1b[1;31m{pattern}\x1b[0m"));
        return Some(highlighted);
    }
    let low_line = line.to_lowercase();
    let low_pat = pattern.to_lowercase();
    if !low_line.contains(&low_pat) {
        return None;
    }
    if !colorize {
        return Some(line.to_string());
    }
    // Highlight case-insensitive matches when byte lengths match
    if low_line.len() == line.len() {
        let mut out = String::with_capacity(line.len() + 16);
        let mut pos = 0usize;
        while let Some(rel) = low_line[pos..].find(&low_pat) {
            let start = pos + rel;
            let end = start + low_pat.len();
            out.push_str(&line[pos..start]);
            out.push_str("\x1b[1;31m");
            out.push_str(&line[start..end]);
            out.push_str("\x1b[0m");
            pos = end;
        }
        out.push_str(&line[pos..]);
        Some(out)
    } else {
        Some(line.to_string())
    }
}

fn cmd_grep(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut ignore_case = false;
    let mut line_numbers = false;
    let mut color_override: Option<bool> = None;
    let mut positional: Vec<&str> = Vec::new();
    for arg in argv {
        if arg == "--color=always" || arg == "--color" {
            color_override = Some(true);
        } else if arg == "--color=never" {
            color_override = Some(false);
        } else if arg == "--color=auto" {
            color_override = None;
        } else if arg == "-i" {
            ignore_case = true;
        } else if arg == "-n" {
            line_numbers = true;
        } else {
            positional.push(arg.as_str());
        }
    }
    let Some(&pattern) = positional.first() else {
        eprintln!("grep: usage: grep [-i] [-n] [--color=auto|always|never] <pattern> [file...]");
        return 2;
    };
    let colorize = color_override.unwrap_or_else(|| ctx.should_colorize());
    let mut matched = false;
    if positional.len() == 1 {
        let content = ctx.read_stdin_string();
        for (idx, line) in content.lines().enumerate() {
            if let Some(out) = highlight_grep_line(line, pattern, ignore_case, colorize) {
                if line_numbers {
                    println!("{}:{out}", idx + 1);
                } else {
                    println!("{out}");
                }
                matched = true;
            }
        }
        return if matched { 0 } else { 1 };
    }
    let multi = positional.len() > 2;
    for &path in &positional[1..] {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for (idx, line) in content.lines().enumerate() {
                    if let Some(out) = highlight_grep_line(line, pattern, ignore_case, colorize) {
                        match (multi, line_numbers) {
                            (true, true) => println!("{path}:{}:{out}", idx + 1),
                            (true, false) => println!("{path}:{out}"),
                            (false, true) => println!("{}:{out}", idx + 1),
                            (false, false) => println!("{out}"),
                        }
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

fn cmd_sort(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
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
    if files.is_empty() {
        for line in ctx.read_stdin_string().lines() {
            all_lines.push(line.to_string());
        }
    } else {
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

fn cmd_uniq(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let content = if let Some(path) = argv.first() {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("uniq: {path}: {e:?}");
                return 1;
            }
        }
    } else {
        ctx.read_stdin_string()
    };
    let mut prev: Option<&str> = None;
    for line in content.lines() {
        if prev != Some(line) {
            println!("{line}");
            prev = Some(line);
        }
    }
    0
}

fn cmd_cut(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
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
    if idx >= argv.len() {
        for line in ctx.read_stdin_string().lines() {
            let piece = line.split(delim).nth(field - 1).unwrap_or("");
            println!("{piece}");
        }
        return 0;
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

fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

fn cmd_find(argv: &[String]) -> i32 {
    let mut root = String::from(".");
    let mut name_pat: Option<String> = None;
    let mut type_filter: Option<char> = None;
    let mut max_depth: Option<usize> = None;

    let mut i = 0usize;
    if let Some(first) = argv.first() {
        if !first.starts_with('-') {
            root = first.clone();
            i = 1;
        }
    }
    while i < argv.len() {
        match argv[i].as_str() {
            "-name" | "-iname" if i + 1 < argv.len() => {
                name_pat = Some(argv[i + 1].clone());
                i += 2;
            }
            "-type" if i + 1 < argv.len() => {
                type_filter = argv[i + 1].chars().next();
                i += 2;
            }
            "-maxdepth" if i + 1 < argv.len() => {
                max_depth = argv[i + 1].parse::<usize>().ok();
                i += 2;
            }
            _ => {
                i += 1;
            }
        }
    }

    let root_full = resolve_path(&root);
    let mut stack: Vec<(String, String, usize)> = vec![(root.clone(), root_full, 0)];
    while let Some((disp, full, depth)) = stack.pop() {
        let meta = match std::fs::metadata(&full) {
            Ok(m) => m,
            Err(e) => {
                eprintln!("find: {disp}: {e:?}");
                continue;
            }
        };
        let is_dir = meta.is_dir();
        let base = disp
            .trim_end_matches(['/', '\\'])
            .rsplit_once(['/', '\\'])
            .map(|(_, t)| t)
            .unwrap_or(disp.as_str());
        let type_ok = match type_filter {
            Some('d') => is_dir,
            Some('f') => !is_dir,
            _ => true,
        };
        let name_ok = match &name_pat {
            Some(pat) => glob_match(pat, base),
            None => true,
        };
        if type_ok && name_ok {
            println!("{disp}");
        }
        if is_dir && max_depth.map(|m| depth < m).unwrap_or(true) {
            if let Ok(entries) = std::fs::read_dir(&full) {
                let mut children: Vec<(String, String)> = Vec::new();
                for entry in entries.flatten() {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    let child_disp = if disp == "/" {
                        format!("/{name}")
                    } else if disp.ends_with('/') {
                        format!("{disp}{name}")
                    } else {
                        format!("{disp}/{name}")
                    };
                    let child_full = if full.ends_with('/') {
                        format!("{full}{name}")
                    } else {
                        format!("{full}/{name}")
                    };
                    children.push((child_disp, child_full));
                }
                children.sort_by(|a, b| b.0.cmp(&a.0));
                for (cd, cf) in children {
                    stack.push((cd, cf, depth + 1));
                }
            }
        }
    }
    0
}

fn apply_sed_expr(line: &str, expr: &str) -> String {
    let trimmed = expr.trim();
    if let Some(rest) = trimmed.strip_prefix('s') {
        let mut chars = rest.chars();
        if let Some(delim) = chars.next() {
            let parts: Vec<&str> = chars.as_str().split(delim).collect();
            if parts.len() >= 2 {
                let pat = parts[0];
                let rep = parts[1];
                let flags = parts.get(2).copied().unwrap_or("");
                if pat.is_empty() {
                    return line.to_string();
                }
                if flags.contains('g') {
                    return line.replace(pat, rep);
                } else {
                    return line.replacen(pat, rep, 1);
                }
            }
        }
    }
    line.to_string()
}

fn cmd_sed(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut exprs: Vec<String> = Vec::new();
    let mut files: Vec<&str> = Vec::new();
    let mut i = 0usize;
    while i < argv.len() {
        if argv[i] == "-e" && i + 1 < argv.len() {
            exprs.push(argv[i + 1].clone());
            i += 2;
        } else if exprs.is_empty() && !argv[i].starts_with('-') {
            exprs.push(argv[i].clone());
            i += 1;
        } else if argv[i].starts_with('-') {
            i += 1;
        } else {
            files.push(argv[i].as_str());
            i += 1;
        }
    }
    if exprs.is_empty() {
        eprintln!("sed: missing script expression");
        return 1;
    }
    let process_content = |content: &str, exprs: &[String]| {
        let mut out = Vec::new();
        for line in content.lines() {
            let mut cur = line.to_string();
            for e in exprs {
                cur = apply_sed_expr(&cur, e);
            }
            out.push(cur);
        }
        out
    };
    if files.is_empty() {
        let content = ctx.read_stdin_string();
        for line in process_content(&content, &exprs) {
            println!("{line}");
        }
        return 0;
    }
    let mut status = 0;
    for path in files {
        let full = resolve_path(path);
        match std::fs::read_to_string(&full) {
            Ok(content) => {
                for line in process_content(&content, &exprs) {
                    println!("{line}");
                }
            }
            Err(e) => {
                eprintln!("sed: {path}: {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn cmd_stat(argv: &[String]) -> i32 {
    if argv.is_empty() {
        eprintln!("stat: missing operand");
        return 1;
    }
    let mut status = 0;
    for path in argv {
        if path.starts_with('-') {
            continue;
        }
        let full = resolve_path(path);
        match std::fs::metadata(&full) {
            Ok(meta) => {
                let kind = if meta.is_dir() {
                    "directory"
                } else if meta.is_file() {
                    "regular file"
                } else {
                    "other"
                };
                println!("  File: {path}");
                println!("  Size: {}\tType: {kind}", meta.len());
            }
            Err(e) => {
                eprintln!("stat: cannot stat '{path}': {e:?}");
                status = 1;
            }
        }
    }
    status
}

fn normalize_lexical(path: &str) -> String {
    let abs = path.starts_with('/');
    let mut parts: Vec<&str> = Vec::new();
    for seg in path.split(['/', '\\']) {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            other => parts.push(other),
        }
    }
    if abs {
        format!("/{}", parts.join("/"))
    } else if parts.is_empty() {
        String::from(".")
    } else {
        parts.join("/")
    }
}

fn cmd_readlink(argv: &[String]) -> i32 {
    let mut targets: Vec<&str> = Vec::new();
    for arg in argv {
        if !arg.starts_with('-') {
            targets.push(arg.as_str());
        }
    }
    if targets.is_empty() {
        eprintln!("readlink: missing operand");
        return 1;
    }
    for path in targets {
        let full = resolve_path(path);
        println!("{}", normalize_lexical(&full));
    }
    0
}

fn cmd_which(argv: &[String]) -> i32 {
    if argv.is_empty() {
        return 1;
    }
    let mut status = 0;
    let path_env = std::env::var("PATH").unwrap_or_default();
    for name in argv {
        if name.starts_with('-') {
            continue;
        }
        if SUPPORTED_COMMANDS.contains(&name.as_str()) || name == "git" || name == "more" {
            println!("kabibi-builtin:{name}");
            continue;
        }
        let mut found = false;
        for dir in path_env.split([':', ';']) {
            if dir.is_empty() {
                continue;
            }
            let cand = if dir.ends_with('/') || dir.ends_with('\\') {
                format!("{dir}{name}")
            } else {
                format!("{dir}/{name}")
            };
            if std::fs::metadata(&cand).is_ok() {
                println!("{cand}");
                found = true;
                break;
            }
        }
        if !found {
            eprintln!("which: no {name} in ({path_env})");
            status = 1;
        }
    }
    status
}

fn cmd_tee(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut append = false;
    let mut files: Vec<&str> = Vec::new();
    for arg in argv {
        if arg == "-a" || arg == "--append" {
            append = true;
        } else if !arg.starts_with('-') {
            files.push(arg.as_str());
        }
    }
    let content = ctx.read_stdin_string();
    print!("{content}");
    let mut status = 0;
    for path in files {
        let full = resolve_path(path);
        let data = if append {
            let mut existing = std::fs::read_to_string(&full).unwrap_or_default();
            existing.push_str(&content);
            existing
        } else {
            content.clone()
        };
        if let Err(e) = std::fs::write(&full, data.as_bytes()) {
            eprintln!("tee: {path}: {e:?}");
            status = 1;
        }
    }
    status
}

fn cmd_chmod(argv: &[String]) -> i32 {
    if argv.len() < 2 {
        eprintln!("chmod: missing operand");
        return 1;
    }
    let mut status = 0;
    for path in &argv[1..] {
        if path.starts_with('-') {
            continue;
        }
        let full = resolve_path(path);
        if let Err(e) = std::fs::metadata(&full) {
            eprintln!("chmod: cannot access '{path}': {e:?}");
            status = 1;
        }
    }
    status
}

fn cmd_ln(argv: &[String]) -> i32 {
    let mut positional: Vec<&str> = Vec::new();
    for arg in argv {
        if !arg.starts_with('-') {
            positional.push(arg.as_str());
        }
    }
    if positional.len() < 2 {
        eprintln!("ln: missing file operand");
        return 1;
    }
    let src = resolve_path(positional[0]);
    let dst = resolve_path(positional[1]);
    match std::fs::copy(&src, &dst) {
        Ok(_) => 0,
        Err(e) => {
            eprintln!("ln: {e:?}");
            1
        }
    }
}

fn cmd_xargs(ctx: &CoreutilCtx, argv: &[String]) -> i32 {
    let mut max_args: Option<usize> = None;
    let mut cmd_start = 0usize;
    while cmd_start < argv.len() {
        if argv[cmd_start] == "-n" && cmd_start + 1 < argv.len() {
            max_args = argv[cmd_start + 1].parse::<usize>().ok().map(|n| n.max(1));
            cmd_start += 2;
        } else if argv[cmd_start].starts_with('-') {
            cmd_start += 1;
        } else {
            break;
        }
    }
    let (target, base_args): (&str, &[String]) = if cmd_start < argv.len() {
        (argv[cmd_start].as_str(), &argv[cmd_start + 1..])
    } else {
        ("echo", &[])
    };
    let input = ctx.read_stdin_string();
    let tokens: Vec<String> = input.split_whitespace().map(|s| s.to_string()).collect();
    if tokens.is_empty() {
        return 0;
    }
    let chunk_size = max_args.unwrap_or(tokens.len());
    let mut status = 0;
    for chunk in tokens.chunks(chunk_size) {
        let mut call_args: Vec<String> = base_args.to_vec();
        call_args.extend_from_slice(chunk);
        match dispatch_leaf(ctx, target, &call_args) {
            Some(code) => {
                if code != 0 {
                    status = code;
                }
            }
            None => {
                eprintln!("xargs: {target}: unsupported in-process command");
                return 127;
            }
        }
    }
    status
}
