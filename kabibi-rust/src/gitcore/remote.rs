//! Async Git remote URL parser and HTTP credential resolver (`~/.git-credentials`,
//! `~/.netrc`, `GITHUB_TOKEN`/`GIT_TOKEN`) ported from Go `kabibi/gitcore/remote.go`.

#![allow(dead_code)]

/// Parsed Git remote URL (HTTPS, HTTP, or SCP-style SSH).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RemoteUrl {
    pub scheme: String,
    pub host: String,
    pub port: Option<u16>,
    pub user: Option<String>,
    pub pass: Option<String>,
    pub path: String,
}

impl RemoteUrl {
    /// Parses `https://...`, `http://...`, `ssh://...`, or `git@host:owner/repo.git`.
    pub fn parse(raw: &str) -> Option<Self> {
        let s = raw.trim();
        if let Some((scheme, rest)) = s.split_once("://") {
            let (authority, path) = match rest.find('/') {
                Some(idx) => (&rest[..idx], &rest[idx..]),
                None => (rest, "/"),
            };
            let (userinfo, hostport) = match authority.rsplit_once('@') {
                Some((u, h)) => (Some(u), h),
                None => (None, authority),
            };
            let (user, pass) = match userinfo {
                Some(u) => match u.split_once(':') {
                    Some((usr, pw)) => (Some(usr.to_string()), Some(pw.to_string())),
                    None => (Some(u.to_string()), None),
                },
                None => (None, None),
            };
            let (host, port) = match hostport.rsplit_once(':') {
                Some((h, p)) => (h.to_string(), p.parse::<u16>().ok()),
                None => (hostport.to_string(), None),
            };
            if host.is_empty() {
                return None;
            }
            return Some(Self {
                scheme: scheme.to_lowercase(),
                host,
                port,
                user,
                pass,
                path: path.to_string(),
            });
        }
        // SCP-style `git@github.com:owner/repo.git`
        if let Some((left, path)) = s.split_once(':') {
            if !left.contains('/') {
                let (user, host) = match left.split_once('@') {
                    Some((u, h)) => (Some(u.to_string()), h.to_string()),
                    None => (None, left.to_string()),
                };
                if !host.is_empty() {
                    return Some(Self {
                        scheme: String::from("ssh"),
                        host,
                        port: None,
                        user,
                        pass: None,
                        path: format!("/{}", path.trim_start_matches('/')),
                    });
                }
            }
        }
        None
    }

    /// Formats the Smart-HTTP `info/refs?service=<service>` endpoint URL.
    pub fn smart_http_info_refs(&self, service: &str) -> String {
        let base_scheme = if self.scheme == "http" { "http" } else { "https" };
        let port_part = self.port.map(|p| format!(":{p}")).unwrap_or_default();
        let clean_path = self.path.trim_end_matches('/');
        format!(
            "{base_scheme}://{}{port_part}{clean_path}/info/refs?service={service}",
            self.host
        )
    }
}

/// Resolved HTTP credentials for a Git remote host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitCredential {
    pub username: String,
    pub password: String,
}

impl GitCredential {
    /// Encodes `Basic <base64(user:pass)>` for an HTTP `Authorization` header.
    pub fn basic_auth_header(&self) -> String {
        let raw = format!("{}:{}", self.username, self.password);
        format!("Basic {}", base64_encode(raw.as_bytes()))
    }
}

/// Resolves credentials for `url` from URL userinfo, `~/.git-credentials`, `~/.netrc`,
/// or `GITHUB_TOKEN`/`GIT_TOKEN` environment variables strictly asynchronously.
pub async fn resolve_credentials(url: &RemoteUrl) -> Option<GitCredential> {
    if let (Some(u), Some(p)) = (&url.user, &url.pass) {
        return Some(GitCredential {
            username: u.clone(),
            password: p.clone(),
        });
    }
    if let Ok(home) = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")) {
        let trimmed = home.trim_end_matches(['/', '\\']);
        if let Ok(raw) = std::fs::read_to_string(&format!("{trimmed}/.git-credentials")).await {
            if let Some(c) = parse_git_credentials(&raw, &url.host) {
                return Some(c);
            }
        }
        for fname in [".netrc", "_netrc"] {
            if let Ok(raw) = std::fs::read_to_string(&format!("{trimmed}/{fname}")).await {
                if let Some(c) = parse_netrc(&raw, &url.host) {
                    return Some(c);
                }
            }
        }
    }
    if let Ok(tok) = std::env::var("GITHUB_TOKEN").or_else(|_| std::env::var("GIT_TOKEN")) {
        if !tok.is_empty() {
            return Some(GitCredential {
                username: String::from("x-access-token"),
                password: tok,
            });
        }
    }
    None
}

/// Parses `~/.git-credentials` lines (`https://user:pass@host`) matching `host`.
pub fn parse_git_credentials(content: &str, host: &str) -> Option<GitCredential> {
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some(parsed) = RemoteUrl::parse(trimmed) {
            if parsed.host.eq_ignore_ascii_case(host) {
                if let (Some(u), Some(p)) = (parsed.user, parsed.pass) {
                    return Some(GitCredential {
                        username: u,
                        password: p,
                    });
                }
            }
        }
    }
    None
}

/// Parses `~/.netrc` (`machine <host> login <user> password <pass>`).
pub fn parse_netrc(content: &str, host: &str) -> Option<GitCredential> {
    let tokens: Vec<&str> = content.split_whitespace().collect();
    let mut i = 0usize;
    let mut in_match = false;
    let mut login: Option<String> = None;
    let mut password: Option<String> = None;
    while i < tokens.len() {
        match tokens[i] {
            "machine" if i + 1 < tokens.len() => {
                if in_match {
                    break;
                }
                in_match = tokens[i + 1].eq_ignore_ascii_case(host);
                i += 2;
            }
            "default" => {
                if in_match {
                    break;
                }
                in_match = true;
                i += 1;
            }
            "login" if i + 1 < tokens.len() => {
                if in_match {
                    login = Some(tokens[i + 1].to_string());
                }
                i += 2;
            }
            "password" if i + 1 < tokens.len() => {
                if in_match {
                    password = Some(tokens[i + 1].to_string());
                }
                i += 2;
            }
            _ => i += 1,
        }
    }
    Some(GitCredential {
        username: login?,
        password: password?,
    })
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

/// Parses Git Smart-HTTP pkt-line framed response (`001e# service=...\n0000<oid> <ref>\0caps\n...`)
/// into `(ref_name, oid_hex)` pairs.
pub fn parse_pkt_line_refs(data: &[u8]) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos + 4 <= data.len() {
        let Ok(len_str) = core::str::from_utf8(&data[pos..pos + 4]) else {
            break;
        };
        let Ok(pkt_len) = usize::from_str_radix(len_str, 16) else {
            break;
        };
        pos += 4;
        if pkt_len == 0 {
            continue; // flush-pkt `0000`
        }
        if pkt_len < 4 || pos + (pkt_len - 4) > data.len() {
            break;
        }
        let payload = &data[pos..pos + (pkt_len - 4)];
        pos += pkt_len - 4;
        if payload.starts_with(b"# ") {
            continue;
        }
        // Strip capabilities after NUL byte on first ref line
        let line_bytes = match payload.iter().position(|&b| b == 0) {
            Some(nul) => &payload[..nul],
            None => payload,
        };
        let line = String::from_utf8_lossy(line_bytes);
        let trimmed = line.trim();
        if let Some((oid, ref_name)) = trimmed.split_once(' ') {
            if oid.len() == 40 && oid.bytes().all(|b| b.is_ascii_hexdigit()) {
                out.push((ref_name.trim().to_string(), oid.to_string()));
            }
        }
    }
    out
}

/// Builds a Git Smart-HTTP `GET /.../info/refs?service=<service>` request with optional Basic auth.
pub fn build_smart_http_refs_request(
    url: &RemoteUrl,
    service: &str,
    cred: Option<&GitCredential>,
) -> Vec<u8> {
    let clean_path = url.path.trim_end_matches('/');
    let auth = cred
        .map(|c| format!("Authorization: {}\r\n", c.basic_auth_header()))
        .unwrap_or_default();
    format!(
        "GET {clean_path}/info/refs?service={service} HTTP/1.1\r\nHost: {}\r\nUser-Agent: git/kabibi-rust\r\nAccept: application/x-{service}-advertisement\r\n{auth}Connection: close\r\n\r\n",
        url.host
    )
    .into_bytes()
}
