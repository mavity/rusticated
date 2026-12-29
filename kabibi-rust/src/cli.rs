use std::io::{AsyncRead, AsyncWrite};
use crate::classifier::{InputRoute, classify_input};
use std::process::{Command, Stdio};
use std::tty::{is_stdin_a_tty, stderr, stdin, stdout, Tty};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CliAction {
    Version,
    Help,
    Command(String),
    Prompt(String),
    Edit(String),
    Script(String),
    Piped,
    Tui,
}

#[derive(Debug, Clone)]
pub struct CliConfig {
    pub action: CliAction,
    pub verbose: bool,
    pub disable_ai: bool,
}

pub fn parse_args(args: &[String]) -> Result<CliConfig, String> {
    let mut verbose = false;
    let mut disable_ai = false;
    let mut command: Option<String> = None;
    let mut prompt: Option<String> = None;
    let mut edit_path: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();
    let mut i = 1usize; // skip argv[0]

    while i < args.len() {
        let arg = args[i].as_str();
        match arg {
            "-V" | "--version" => {
                return Ok(CliConfig {
                    action: CliAction::Version,
                    verbose,
                    disable_ai,
                });
            }
            "-h" | "--help" | "help" => {
                return Ok(CliConfig {
                    action: CliAction::Help,
                    verbose,
                    disable_ai,
                });
            }
            "-v" | "--verbose" => {
                verbose = true;
            }
            "--disable-ai" => {
                disable_ai = true;
            }
            "-c" | "--command" => {
                i += 1;
                if i >= args.len() {
                    return Err(String::from("missing argument for -c/--command"));
                }
                command = Some(args[i].clone());
            }
            "-p" | "--prompt" => {
                i += 1;
                if i >= args.len() {
                    return Err(String::from("missing argument for -p/--prompt"));
                }
                prompt = Some(args[i].clone());
            }
            "--check-update" | "--update" | "--force-update" => {
                return Ok(CliConfig {
                    action: CliAction::Version,
                    verbose,
                    disable_ai,
                });
            }
            "--edit" | "edit" => {
                i += 1;
                if i >= args.len() {
                    return Err(String::from("missing file path for --edit"));
                }
                edit_path = Some(args[i].clone());
            }
            "--" => {
                positional.extend_from_slice(&args[i + 1..]);
                break;
            }
            other if other.starts_with('-') => {
                return Err(format!("unknown option: {}", other));
            }
            other => {
                positional.push(other.to_string());
            }
        }
        i += 1;
    }

    let action = if let Some(cmd) = command {
        CliAction::Command(cmd)
    } else if let Some(p) = prompt {
        CliAction::Prompt(p)
    } else if let Some(path) = edit_path {
        CliAction::Edit(path)
    } else if !positional.is_empty() {
        CliAction::Script(positional.join(" "))
    } else if !is_stdin_a_tty() {
        CliAction::Piped
    } else {
        CliAction::Tui
    };

    Ok(CliConfig {
        action,
        verbose,
        disable_ai,
    })
}

pub fn help_text() -> &'static str {
    "Usage: kabibi-rust [OPTIONS] [SCRIPT]\n\
     \n\
     Options:\n\
       -h, --help             Print CLI usage\n\
       -V, --version          Print version information\n\
       -c, --command <CMD>    Execute a shell command in batch mode and exit\n\
           --edit <FILE>      Open a file in the async editor and exit on close\n\
           --disable-ai       Disable AI chat behavior\n\
       -v, --verbose          Print verbose diagnostics to stderr\n"
}

pub async fn write_tty_all(out: &mut Tty, bytes: &[u8]) {
    let mut buf = bytes.to_vec();
    while !buf.is_empty() {
        let (res, mut returned) = out.write(buf).await;
        match res {
            Ok(0) | Err(_) => break,
            Ok(n) => buf = returned.split_off(n),
        }
    }
}

pub async fn run_command_batch(cmd: &str) -> i32 {
    let mut out = stdout();
    let mut err = stderr();

    let mut proc_cmd = Command::new("/bin/sh");
    proc_cmd
        .arg("-c")
        .arg(cmd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    match proc_cmd.output().await {
        Ok(output) => {
            if !output.stdout.is_empty() {
                write_tty_all(&mut out, &output.stdout).await;
            }
            if !output.stderr.is_empty() {
                write_tty_all(&mut err, &output.stderr).await;
            }
            output.status.code().unwrap_or(1)
        }
        Err(e) => {
            let msg = format!("kabibi-rust: sh: {:?}\n", e);
            write_tty_all(&mut err, msg.as_bytes()).await;
            127
        }
    }
}

pub async fn run_piped_stdin(verbose: bool, disable_ai: bool) -> i32 {
    let mut input = stdin();
    let mut script = Vec::new();
    loop {
        let (res, chunk) = input.read(Vec::with_capacity(4096)).await;
        match res {
            Ok(0) | Err(_) => break,
            Ok(n) => script.extend_from_slice(&chunk[..n]),
        }
    }
    if script.is_empty() {
        return 0;
    }
    let raw = String::from_utf8_lossy(&script);
    let text = raw.strip_prefix('\u{feff}').unwrap_or(raw.as_ref());
    if verbose {
        let mut err = stderr();
        let msg = format!("[kabibi-rust] piped ({} bytes): {:?}\n", script.len(), text);
        write_tty_all(&mut err, msg.as_bytes()).await;
    }

    let mut pending = String::new();
    let mut last_code = 0i32;

    for line in text.lines() {
        if !pending.is_empty() {
            pending.push('\n');
        }
        pending.push_str(line);

        match classify_input(&pending, disable_ai) {
            InputRoute::Empty => {
                pending.clear();
            }
            InputRoute::Incomplete => {
                // Keep accumulating until the compound block or quote closes.
            }
            InputRoute::Builtin => {
                let cmd = core::mem::take(&mut pending);
                match cmd.trim() {
                    "exit" | "quit" => return last_code,
                    _ => {
                        last_code = run_command_batch(&cmd).await;
                    }
                }
            }
            InputRoute::Ai => {
                let msg = format!(
                    "kabibi-rust: AI route unavailable in headless piped mode: {}\n",
                    pending.trim()
                );
                let mut err = stderr();
                write_tty_all(&mut err, msg.as_bytes()).await;
                pending.clear();
                last_code = 1;
            }
            InputRoute::Shell => {
                let cmd = core::mem::take(&mut pending);
                last_code = run_command_batch(&cmd).await;
            }
        }
    }

    if !pending.trim().is_empty() {
        last_code = run_command_batch(&pending).await;
    }
    last_code
}
