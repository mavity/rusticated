//! Auxiliary Kabibi subsystems ported from Go `kabibi/`:
//! - `url_open`: safe cross-platform async URL opener (`http`/`https`)
//! - `updater`: semver comparison and GitHub release metadata parsing
//! - `browser_cdp`: Chrome DevTools Protocol JSON-RPC builders and `/json` target parser
//! - `mount`: async filesystem mount / drive-letter enumeration
//! - `vscode_rpc`: JSON-RPC 2.0 tool-server message dispatcher

#![allow(dead_code)]

use std::process::Command;

/// Validates that `url` uses an allowed web scheme (`http://` or `https://`).
pub fn is_safe_web_url(url: &str) -> bool {
    let trimmed = url.trim();
    (trimmed.starts_with("https://") || trimmed.starts_with("http://"))
        && !trimmed.chars().any(|c| c.is_control() || c.is_whitespace())
}

/// Opens `url` in the system browser asynchronously (Linux/macOS/Windows/WSL).
pub async fn open_url(url: &str) -> Result<(), String> {
    if !is_safe_web_url(url) {
        return Err(format!("refusing to open non-http(s) URL: {url}"));
    }
    let is_windows = std::env::var("OS")
        .map(|v| v.to_lowercase().contains("windows"))
        .unwrap_or(false)
        || std::env::var("USERPROFILE").is_ok();
    let is_wsl = std::env::var("WSL_DISTRO_NAME").is_ok();

    let (prog, args): (&str, Vec<&str>) = if is_windows || is_wsl {
        ("cmd.exe", vec!["/c", "start", "", url])
    } else if std::env::var("HOME")
        .map(|h| h.starts_with("/Users/"))
        .unwrap_or(false)
    {
        ("open", vec![url])
    } else {
        ("xdg-open", vec![url])
    };

    let mut cmd = Command::new(prog);
    cmd.args(args);
    cmd.spawn()
        .await
        .map(|_| ())
        .map_err(|e| format!("failed to launch {prog}: {e:?}"))
}

/// Compares two semantic version strings (`v0.10.8` vs `0.11.0`).
/// Returns `Ordering::Less` when `current < latest` (update available).
pub fn compare_semver(current: &str, latest: &str) -> core::cmp::Ordering {
    let parse = |s: &str| -> (u32, u32, u32) {
        let clean = s
            .trim()
            .trim_start_matches(['v', 'V'])
            .split(['-', '+'])
            .next()
            .unwrap_or("");
        let mut it = clean.split('.').map(|p| p.parse::<u32>().unwrap_or(0));
        (
            it.next().unwrap_or(0),
            it.next().unwrap_or(0),
            it.next().unwrap_or(0),
        )
    };
    parse(current).cmp(&parse(latest))
}

/// Extracts `"tag_name"` from a GitHub Releases API JSON payload.
pub fn parse_github_release_tag(json: &str) -> Option<String> {
    extract_json_str(json, "tag_name")
}

/// Builds a Chrome DevTools Protocol JSON-RPC 2.0 request frame.
pub fn build_cdp_request(id: u64, method: &str, params_json: &str) -> String {
    format!("{{\"id\":{id},\"method\":\"{method}\",\"params\":{params_json}}}")
}

/// Extracts `"webSocketDebuggerUrl"` from Chrome's `/json` endpoint payload.
pub fn parse_cdp_ws_url(json: &str) -> Option<String> {
    extract_json_str(json, "webSocketDebuggerUrl")
}

/// Mounted filesystem entry (`source`, `target`, `fstype`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MountEntry {
    pub source: String,
    pub target: String,
    pub fstype: String,
}

/// Parses Linux `/proc/mounts` lines into `MountEntry` items.
pub fn parse_proc_mounts(content: &str) -> Vec<MountEntry> {
    let mut out = Vec::new();
    for line in content.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() >= 3 {
            out.push(MountEntry {
                source: parts[0].to_string(),
                target: parts[1].to_string(),
                fstype: parts[2].to_string(),
            });
        }
    }
    out
}

/// Enumerates active mount points asynchronously (`/proc/mounts` on Unix, or drive roots on Windows).
pub async fn list_mounts() -> Vec<MountEntry> {
    if let Ok(raw) = std::fs::read_to_string("/proc/mounts").await {
        return parse_proc_mounts(&raw);
    }
    let mut drives = Vec::new();
    for letter in b'A'..=b'Z' {
        let root = format!("{}:\\", letter as char);
        if std::fs::metadata(&root).await.is_ok() {
            drives.push(MountEntry {
                source: root.clone(),
                target: root,
                fstype: String::from("ntfs"),
            });
        }
    }
    drives
}

/// Dispatches a JSON-RPC 2.0 request for the embedded VS Code tool server (`ping`, `version`, `cwd`).
pub fn dispatch_vscode_rpc(req_json: &str, cwd: &str) -> String {
    let method = extract_json_str(req_json, "method").unwrap_or_default();
    let id = extract_json_str(req_json, "id").unwrap_or_else(|| String::from("1"));
    match method.as_str() {
        "ping" => format!("{{\"jsonrpc\":\"2.0\",\"id\":\"{id}\",\"result\":\"pong\"}}"),
        "version" => format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":\"{id}\",\"result\":\"{}\"}}",
            crate::cli::VERSION
        ),
        "cwd" => format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":\"{id}\",\"result\":\"{}\"}}",
            cwd.replace('\\', "\\\\").replace('"', "\\\"")
        ),
        other => format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":\"{id}\",\"error\":{{\"code\":-32601,\"message\":\"method not found: {other}\"}}}}"
        ),
    }
}

fn extract_json_str(json: &str, field: &str) -> Option<String> {
    let needle = format!("\"{field}\"");
    let idx = json.find(&needle)?;
    let rest = &json[idx + needle.len()..];
    let colon = rest.find(':')?;
    let after = rest[colon + 1..].trim_start();
    if !after.starts_with('"') {
        return None;
    }
    let mut out = String::new();
    let mut chars = after[1..].chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next()? {
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                other => out.push(other),
            }
        } else if c == '"' {
            return Some(out);
        } else {
            out.push(c);
        }
    }
    None
}
