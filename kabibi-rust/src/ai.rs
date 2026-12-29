//! Async AI runner, `/model` configuration, strictly-async HTTP/HTTPS (TLS) SSE
//! streaming client, context compaction, and the 5-tool agent surface
//! (`run`, `run_read`, `run_send`, `file_read`, `file_write`).

use crate::coreutil_ctx;
use crate::shell::JobTable;
use rustls::{
    ClientConfig, DigitallySignedStruct, Error as TlsError, SignatureScheme,
    client::{
        UnbufferedClientConnection,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    },
    crypto::{WebPkiSupportedAlgorithms, verify_tls12_signature, verify_tls13_signature},
    time_provider::TimeProvider,
    unbuffered::{ConnectionState, UnbufferedStatus},
};
use rustls_pki_types::{CertificateDer, ServerName, UnixTime};
use std::collections::HashMap;
use std::io::{AsyncRead, AsyncWrite};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, TcpStream};
use std::sync::{Arc, Mutex};

fn rusticated_getrandom(buf: &mut [u8]) -> Result<(), getrandom::Error> {
    if !buf.is_empty() {
        unsafe {
            std::abi::imports::get_random(buf.as_mut_ptr(), buf.len() as u32);
        }
    }
    Ok(())
}

getrandom::register_custom_getrandom!(rusticated_getrandom);

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn net_lookup(
        overlapped: *mut std::abi::Overlapped,
        host_ptr: *const u8,
        host_len: u32,
        out_ptr: *mut u8,
        out_len: u32,
    );
    fn net_cert_verify(
        overlapped: *mut std::abi::Overlapped,
        name_ptr: *const u8,
        name_len: u32,
        chain_ptr: *const u8,
        chain_len: u32,
    );
}

#[derive(Debug)]
struct RusticatedTimeProvider;

impl TimeProvider for RusticatedTimeProvider {
    fn current_time(&self) -> Option<UnixTime> {
        let ns = unsafe { std::abi::imports::get_time() };
        Some(UnixTime::since_unix_epoch(core::time::Duration::from_nanos(ns)))
    }
}

#[derive(Debug)]
struct CapturingCertVerifier {
    captured: Arc<Mutex<Option<Vec<Vec<u8>>>>>,
    verify_algs: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for CapturingCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let mut chain = Vec::with_capacity(1 + intermediates.len());
        chain.push(end_entity.as_ref().to_vec());
        for cert in intermediates {
            chain.push(cert.as_ref().to_vec());
        }
        *self.captured.lock() = Some(chain);
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(message, cert, dss, &self.verify_algs)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(message, cert, dss, &self.verify_algs)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.verify_algs.supported_schemes()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModelConfig {
    pub provider: String,
    pub model: String,
    pub endpoint: String,
    pub api_key: String,
}

impl Default for ModelConfig {
    fn default() -> Self {
        Self {
            provider: String::from("gemini"),
            model: String::from("gemini-2.5-flash"),
            endpoint: String::from("https://generativelanguage.googleapis.com/v1beta"),
            api_key: String::new(),
        }
    }
}

impl ModelConfig {
    pub fn parse_command(args: &str) -> Result<Self, String> {
        let parts: Vec<&str> = args.split_whitespace().collect();
        if parts.is_empty() {
            return Err(String::from(
                "Usage: /model <provider> <model> [endpoint] [api_key]",
            ));
        }
        let provider = parts[0].to_string();
        let model = parts
            .get(1)
            .copied()
            .unwrap_or("gemini-2.5-flash")
            .to_string();
        let endpoint = parts
            .get(2)
            .copied()
            .unwrap_or_else(|| match provider.as_str() {
                "openai" => "https://api.openai.com/v1",
                "anthropic" => "https://api.anthropic.com/v1",
                "ollama" => "http://127.0.0.1:11434/v1",
                _ => "https://generativelanguage.googleapis.com/v1beta",
            })
            .to_string();
        let api_key = parts.get(3).copied().unwrap_or("").to_string();
        Ok(Self {
            provider,
            model,
            endpoint,
            api_key,
        })
    }

    pub fn effective_api_key(&self) -> String {
        if !self.api_key.is_empty() {
            return self.api_key.clone();
        }
        let env_name = match self.provider.as_str() {
            "openai" => "OPENAI_API_KEY",
            "anthropic" => "ANTHROPIC_API_KEY",
            _ => "GEMINI_API_KEY",
        };
        std::env::var(env_name).unwrap_or_default()
    }

    pub fn can_stream_live(&self) -> bool {
        !self.effective_api_key().is_empty() || self.endpoint.starts_with("http://")
    }

    pub fn summary(&self) -> String {
        let key_status = if self.effective_api_key().is_empty() {
            "no key"
        } else {
            "key set"
        };
        format!("{}/{} ({}, {})", self.provider, self.model, self.endpoint, key_status)
    }

    /// Returns `~/.kabibi/config.json` (or `None` if neither `HOME` nor `USERPROFILE` is set).
    pub fn config_path() -> Option<String> {
        let home = std::env::var("HOME")
            .or_else(|_| std::env::var("USERPROFILE"))
            .ok()?;
        let trimmed = home.trim_end_matches(['/', '\\']);
        if trimmed.is_empty() {
            return None;
        }
        Some(format!("{trimmed}/.kabibi/config.json"))
    }

    /// Serializes this `ModelConfig` as compact JSON.
    pub fn to_json(&self) -> String {
        format!(
            "{{\"provider\":\"{}\",\"model\":\"{}\",\"endpoint\":\"{}\",\"api_key\":\"{}\"}}\n",
            json_escape(&self.provider),
            json_escape(&self.model),
            json_escape(&self.endpoint),
            json_escape(&self.api_key),
        )
    }

    /// Parses a `ModelConfig` from JSON produced by [`ModelConfig::to_json`].
    pub fn from_json(raw: &str) -> Option<Self> {
        let provider = extract_json_string_field(raw, "provider")?;
        let model = extract_json_string_field(raw, "model")?;
        let endpoint = extract_json_string_field(raw, "endpoint").unwrap_or_default();
        let api_key = extract_json_string_field(raw, "api_key").unwrap_or_default();
        Some(Self {
            provider,
            model,
            endpoint,
            api_key,
        })
    }

    /// Loads persisted config from `~/.kabibi/config.json` asynchronously, falling back to defaults.
    pub async fn load_from_disk() -> Self {
        if let Some(path) = Self::config_path() {
            if let Ok(raw) = std::fs::read_to_string(&path).await {
                if let Some(cfg) = Self::from_json(&raw) {
                    return cfg;
                }
            }
        }
        Self::default()
    }

    /// Persists this config to `~/.kabibi/config.json` asynchronously.
    pub async fn save_to_disk(&self) -> Result<String, String> {
        let path = Self::config_path()
            .ok_or_else(|| String::from("HOME/USERPROFILE not set; cannot persist config"))?;
        if let Some((dir, _)) = path.rsplit_once('/') {
            let _ = std::fs::create_dir(dir).await;
        }
        std::fs::write(&path, self.to_json().as_bytes())
            .await
            .map_err(|e| format!("write {path}: {e}"))?;
        Ok(path)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedUrl {
    pub https: bool,
    pub host: String,
    pub port: u16,
    pub base_path: String,
}

pub fn parse_endpoint_url(url: &str) -> Result<ParsedUrl, String> {
    let (https, rest) = if let Some(r) = url.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = url.strip_prefix("http://") {
        (false, r)
    } else {
        return Err(format!("Unsupported URL scheme: {url}"));
    };
    let (host_port, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, ""),
    };
    let (host, port) = match host_port.rsplit_once(':') {
        Some((h, p)) => (
            h.to_string(),
            p.parse::<u16>().map_err(|_| format!("Invalid port: {p}"))?,
        ),
        None => (host_port.to_string(), if https { 443 } else { 80 }),
    };
    if host.is_empty() {
        return Err(String::from("Empty host in endpoint URL"));
    }
    Ok(ParsedUrl {
        https,
        host,
        port,
        base_path: path.trim_end_matches('/').to_string(),
    })
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Builds the HTTP/1.1 request bytes for streaming LLM completions.
pub fn build_http_request(
    cfg: &ModelConfig,
    parsed: &ParsedUrl,
    prompt: &str,
) -> Vec<u8> {
    let key = cfg.effective_api_key();
    let esc_prompt = json_escape(prompt);
    let esc_model = json_escape(&cfg.model);

    let (path, body, auth_header) = match cfg.provider.as_str() {
        "anthropic" => (
            format!("{}/messages", parsed.base_path),
            format!(
                "{{\"model\":\"{esc_model}\",\"max_tokens\":1024,\"stream\":true,\"messages\":[{{\"role\":\"user\",\"content\":\"{esc_prompt}\"}}]}}"
            ),
            format!("x-api-key: {key}\r\nanthropic-version: 2023-06-01\r\n"),
        ),
        "openai" | "ollama" => (
            format!("{}/chat/completions", parsed.base_path),
            format!(
                "{{\"model\":\"{esc_model}\",\"stream\":true,\"messages\":[{{\"role\":\"user\",\"content\":\"{esc_prompt}\"}}]}}"
            ),
            if key.is_empty() {
                String::new()
            } else {
                format!("Authorization: Bearer {key}\r\n")
            },
        ),
        _ => (
            format!(
                "{}/models/{}:streamGenerateContent?alt=sse&key={}",
                parsed.base_path, cfg.model, key
            ),
            format!(
                "{{\"contents\":[{{\"parts\":[{{\"text\":\"{esc_prompt}\"}}]}}]}}"
            ),
            String::new(),
        ),
    };

    let req = format!(
        "POST {path} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nAccept: text/event-stream\r\nConnection: close\r\n{auth_header}Content-Length: {}\r\n\r\n{body}",
        parsed.host,
        body.len()
    );
    req.into_bytes()
}

/// Extracts a JSON string value immediately following `"<key>":` in an SSE data payload.
fn extract_json_string_field(json: &str, field: &str) -> Option<String> {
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

/// Parses a single SSE line (`data: ...`) from Gemini, OpenAI, or Anthropic into text delta.
pub fn parse_sse_line(provider: &str, line: &str) -> Option<String> {
    let trimmed = line.trim();
    let data = trimmed.strip_prefix("data:")?.trim();
    if data.is_empty() || data == "[DONE]" {
        return None;
    }
    match provider {
        "openai" | "ollama" => extract_json_string_field(data, "content"),
        "anthropic" => extract_json_string_field(data, "text"),
        _ => extract_json_string_field(data, "text"),
    }
}

async fn resolve_host_v4(host: &str) -> Result<Ipv4Addr, String> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() == 4 {
        if let (Ok(a), Ok(b), Ok(c), Ok(d)) = (
            parts[0].parse::<u8>(),
            parts[1].parse::<u8>(),
            parts[2].parse::<u8>(),
            parts[3].parse::<u8>(),
        ) {
            return Ok(Ipv4Addr::new(a, b, c, d));
        }
    }
    let host_bytes = host.as_bytes().to_vec();
    let mut out_buf = vec![0u8; 64];
    let out_ptr = out_buf.as_mut_ptr();
    let out_len = out_buf.len() as u32;
    let h_ptr = host_bytes.as_ptr();
    let h_len = host_bytes.len() as u32;
    let (err, _res, written) = std::rt::wasm::OverlappedFuture::new(move |ov| unsafe {
        net_lookup(ov, h_ptr, h_len, out_ptr, out_len);
    })
    .await;
    if err != 0 || written < 4 {
        return Err(format!("DNS lookup failed for {host} (err={err})"));
    }
    Ok(Ipv4Addr::new(out_buf[0], out_buf[1], out_buf[2], out_buf[3]))
}

async fn verify_cert_chain(host: &str, chain: &[Vec<u8>]) -> Result<(), String> {
    let mut packed = Vec::new();
    for cert in chain {
        packed.extend_from_slice(&(cert.len() as u32).to_le_bytes());
        packed.extend_from_slice(cert);
    }
    let h_bytes = host.as_bytes().to_vec();
    let (err, _, _) = std::rt::wasm::OverlappedFuture::new(move |ov| unsafe {
        net_cert_verify(
            ov,
            h_bytes.as_ptr(),
            h_bytes.len() as u32,
            packed.as_ptr(),
            packed.len() as u32,
        );
    })
    .await;
    if err != 0 {
        return Err(format!("TLS certificate verification failed (err={err})"));
    }
    Ok(())
}

async fn write_all_tcp(stream: &mut TcpStream, data: &[u8]) -> Result<(), String> {
    let mut buf = data.to_vec();
    while !buf.is_empty() {
        let (res, mut ret) = stream.write(buf).await;
        match res {
            Ok(0) | Err(_) => return Err(String::from("TCP write closed")),
            Ok(n) => buf = ret.split_off(n),
        }
    }
    Ok(())
}

/// Streams a live LLM response over strictly-async HTTP or HTTPS/TLS (`rustls` + PAL).
pub async fn stream_llm_reply(cfg: &ModelConfig, prompt: &str) -> Result<String, String> {
    let parsed = parse_endpoint_url(&cfg.endpoint)?;
    let ip = resolve_host_v4(&parsed.host).await?;
    let addr = SocketAddr::V4(SocketAddrV4::new(ip, parsed.port));
    let mut stream = TcpStream::connect(addr)
        .await
        .map_err(|e| format!("TCP connect {}:{} failed: {e:?}", parsed.host, parsed.port))?;

    let req_bytes = build_http_request(cfg, &parsed, prompt);
    let raw_response = if !parsed.https {
        write_all_tcp(&mut stream, &req_bytes).await?;
        let mut raw = Vec::new();
        loop {
            let (res, chunk) = stream.read(Vec::with_capacity(4096)).await;
            match res {
                Ok(0) | Err(_) => break,
                Ok(n) => raw.extend_from_slice(&chunk[..n]),
            }
        }
        raw
    } else {
        let crypto = Arc::new(rustls_rustcrypto::provider());
        let captured = Arc::new(Mutex::new(None));
        let verifier = Arc::new(CapturingCertVerifier {
            captured: Arc::clone(&captured),
            verify_algs: crypto.signature_verification_algorithms,
        });
        let tls_cfg = ClientConfig::builder_with_details(crypto, Arc::new(RusticatedTimeProvider))
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("TLS config error: {e:?}"))?
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();
        let server_name = ServerName::try_from(parsed.host.clone())
            .map_err(|_| format!("Invalid TLS server name: {}", parsed.host))?;
        let mut conn = UnbufferedClientConnection::new(Arc::new(tls_cfg), server_name)
            .map_err(|e| format!("TLS init error: {e:?}"))?;

        let mut incoming: Vec<u8> = Vec::new();
        let mut out_scratch = vec![0u8; 16_384];
        let mut req_sent = false;
        let mut cert_verified = false;
        let mut plaintext = Vec::new();

        for _ in 0..512 {
            let UnbufferedStatus { discard, state } = conn.process_tls_records(&mut incoming);
            let mut need_read = false;
            let mut done = false;
            match state.map_err(|e| format!("TLS record error: {e:?}"))? {
                ConnectionState::EncodeTlsData(mut enc) => {
                    if let Ok(n) = enc.encode(&mut out_scratch) {
                        write_all_tcp(&mut stream, &out_scratch[..n]).await?;
                    }
                }
                ConnectionState::TransmitTlsData(tx) => {
                    tx.done();
                }
                ConnectionState::BlockedHandshake => {
                    need_read = true;
                }
                ConnectionState::WriteTraffic(mut w) => {
                    if !cert_verified {
                        if let Some(chain) = captured.lock().take() {
                            verify_cert_chain(&parsed.host, &chain).await?;
                        }
                        cert_verified = true;
                    }
                    if !req_sent {
                        if let Ok(n) = w.encrypt(&req_bytes, &mut out_scratch) {
                            write_all_tcp(&mut stream, &out_scratch[..n]).await?;
                            req_sent = true;
                        }
                    } else {
                        need_read = true;
                    }
                }
                ConnectionState::ReadTraffic(mut rd) => {
                    while let Some(rec) = rd.next_record() {
                        if let Ok(rec) = rec {
                            plaintext.extend_from_slice(rec.payload);
                        }
                    }
                }
                ConnectionState::Closed => {
                    done = true;
                }
                _ => {
                    need_read = true;
                }
            }
            if discard > 0 {
                incoming.drain(..discard);
            }
            if done {
                break;
            }
            if need_read {
                let (res, chunk) = stream.read(Vec::with_capacity(4096)).await;
                match res {
                    Ok(0) | Err(_) => break,
                    Ok(n) => incoming.extend_from_slice(&chunk[..n]),
                }
            }
        }
        plaintext
    };

    let text = String::from_utf8_lossy(&raw_response);
    let (headers_str, raw_body) = match text.find("\r\n\r\n") {
        Some(idx) => (&text[..idx], &text[idx + 4..]),
        None => ("", text.as_ref()),
    };
    if let Some(status_line) = headers_str.lines().next() {
        let mut parts = status_line.split_whitespace();
        let _proto = parts.next();
        if let Some(code_s) = parts.next() {
            if let Ok(code) = code_s.parse::<u16>() {
                if code >= 400 {
                    let snippet: String = raw_body.chars().take(200).collect();
                    return Err(format!("HTTP {code}: {snippet}"));
                }
            }
        }
    }
    let is_chunked = headers_str
        .to_lowercase()
        .contains("transfer-encoding: chunked");
    let decoded_owned = if is_chunked {
        decode_http_chunked(raw_body)
    } else {
        String::new()
    };
    let body = if is_chunked {
        decoded_owned.as_str()
    } else {
        raw_body
    };
    let mut assembled = String::new();
    for line in body.lines() {
        if let Some(delta) = parse_sse_line(&cfg.provider, line) {
            assembled.push_str(&delta);
        }
    }
    if assembled.is_empty() {
        if let Some(single) = extract_json_string_field(body, "text")
            .or_else(|| extract_json_string_field(body, "content"))
        {
            assembled = single;
        }
    }
    if assembled.is_empty() {
        return Err(format!("Empty LLM response (body len={})", body.len()));
    }
    Ok(assembled)
}

/// Decodes an HTTP `Transfer-Encoding: chunked` body into plain payload text.
pub fn decode_http_chunked(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut pos = 0usize;
    let mut out = Vec::with_capacity(bytes.len());
    while pos < bytes.len() {
        let Some(rel_crlf) = bytes[pos..].windows(2).position(|w| w == b"\r\n") else {
            break;
        };
        let size_line = core::str::from_utf8(&bytes[pos..pos + rel_crlf])
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let Ok(chunk_len) = usize::from_str_radix(size_line, 16) else {
            break;
        };
        pos += rel_crlf + 2;
        if chunk_len == 0 {
            break;
        }
        let end = (pos + chunk_len).min(bytes.len());
        out.extend_from_slice(&bytes[pos..end]);
        pos = end;
        if bytes.get(pos..pos + 2) == Some(b"\r\n") {
            pos += 2;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Computes a deterministic 4-hex-digit `hashline` content anchor for a line.
pub fn hashline_tag(line: &str) -> String {
    let mut h: u32 = 0x811c_9dc5;
    for &b in line.trim_end_matches('\r').as_bytes() {
        h ^= b as u32;
        h = h.wrapping_mul(0x0100_0193);
    }
    format!("{:04x}", (h ^ (h >> 16)) & 0xFFFF)
}

/// The 5-tool Kabibi AI agent surface matching Go `kabibi/`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AiTool {
    Run { command: String },
    RunRead { job_id: u64 },
    RunSend { job_id: u64, input: String },
    FileRead { path: String, range: Option<(usize, usize)> },
    FileWrite { path: String, content: String },
    FileEdit { path: String, line_no: usize, expected_hash: String, new_line: String },
}

/// Parses an explicit tool invocation directive (`run <cmd>`, `run_read <id>`,
/// `run_send <id> <text>`, `file_read <path> [start-end]`, `file_write <path> <content>`,
/// `file_edit <path> <line>#<hash> <new_line>`).
pub fn parse_tool_call(line: &str) -> Option<AiTool> {
    let trimmed = line.trim();
    let (name, rest) = trimmed.split_once(' ').unwrap_or((trimmed, ""));
    let rest = rest.trim();
    match name {
        "run" if !rest.is_empty() => Some(AiTool::Run {
            command: rest.to_string(),
        }),
        "run_read" => rest
            .parse::<u64>()
            .ok()
            .map(|job_id| AiTool::RunRead { job_id }),
        "run_send" => {
            let (id_s, inp) = rest.split_once(' ')?;
            let job_id = id_s.parse::<u64>().ok()?;
            Some(AiTool::RunSend {
                job_id,
                input: format!("{inp}\n"),
            })
        }
        "file_read" if !rest.is_empty() => {
            let mut parts = rest.split_whitespace();
            let path = parts.next()?.to_string();
            let range = parts.next().and_then(|r| {
                let (a, b) = r.split_once('-')?;
                Some((a.parse::<usize>().ok()?, b.parse::<usize>().ok()?))
            });
            Some(AiTool::FileRead { path, range })
        }
        "file_write" => {
            let (path, content) = rest.split_once(' ')?;
            if path.is_empty() {
                return None;
            }
            Some(AiTool::FileWrite {
                path: path.to_string(),
                content: content.to_string(),
            })
        }
        "file_edit" => {
            let mut parts = rest.splitn(3, ' ');
            let path = parts.next()?.to_string();
            let anchor = parts.next()?;
            let new_line = parts.next()?.to_string();
            let (ln_s, hash_s) = anchor.split_once('#')?;
            let line_no = ln_s.trim_start_matches('L').parse::<usize>().ok()?;
            Some(AiTool::FileEdit {
                path,
                line_no,
                expected_hash: hash_s.to_lowercase(),
                new_line,
            })
        }
        _ => None,
    }
}

/// Extracts `TOOL: <directive>` lines emitted by an LLM response.
pub fn extract_tool_directives(reply: &str) -> Vec<AiTool> {
    let mut tools = Vec::new();
    for line in reply.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed
            .strip_prefix("TOOL:")
            .or_else(|| trimmed.strip_prefix("tool:"))
        {
            if let Some(t) = parse_tool_call(rest.trim()) {
                tools.push(t);
            }
        }
    }
    tools
}

/// Runs an autonomous LLM -> tool-call -> LLM loop (up to 4 tool rounds) strictly asynchronously,
/// including compacted prior conversation `history` so multi-turn context is preserved.
pub async fn run_agent_turn(
    cfg: &ModelConfig,
    user_prompt: &str,
    history: &mut Vec<(String, String)>,
    cwd: &str,
    jobs: &mut JobTable,
) -> String {
    let mut hist_lines: Vec<String> = history
        .iter()
        .map(|(role, content)| format!("{role}: {content}"))
        .collect();
    compact_history(&mut hist_lines, 8_000);
    history.push((String::from("user"), user_prompt.to_string()));
    let mut transcript = String::new();
    let history_ctx = if hist_lines.is_empty() {
        String::new()
    } else {
        format!("Conversation so far:\n{}\n\n", hist_lines.join("\n"))
    };
    let mut prompt = format!(
        "You are Kabibi AI in directory {cwd}. To invoke a tool, output a line starting with `TOOL: run <cmd>`, `TOOL: file_read <path>`, `TOOL: file_write <path> <content>`, `TOOL: run_read <id>`, or `TOOL: run_send <id> <input>`.\n{history_ctx}User: {user_prompt}"
    );

    for _round in 0..4 {
        match stream_llm_reply(cfg, &prompt).await {
            Ok(reply) => {
                if !transcript.is_empty() {
                    transcript.push('\n');
                }
                transcript.push_str(&reply);
                history.push((String::from("assistant"), reply.clone()));
                let tools = extract_tool_directives(&reply);
                if tools.is_empty() {
                    break;
                }
                let mut tool_results = String::new();
                for tool in tools {
                    let res = execute_tool(tool, cwd, jobs).await;
                    transcript.push_str(&format!("\n[tool] {res}"));
                    tool_results.push_str(&res);
                    tool_results.push('\n');
                }
                prompt = format!(
                    "Previous tool results:\n{tool_results}\nContinue answering the user concisely."
                );
            }
            Err(e) => {
                if !transcript.is_empty() {
                    transcript.push('\n');
                }
                transcript.push_str(&format!("[ai error: {e}]"));
                break;
            }
        }
    }
    transcript
}

/// Executes one of the 5 agent tools strictly asynchronously against `cwd` and `jobs`.
pub async fn execute_tool(tool: AiTool, cwd: &str, jobs: &mut JobTable) -> String {
    match tool {
        AiTool::Run { command } => {
            let mut env = HashMap::new();
            env.insert(String::from("PWD"), cwd.to_string());
            if let Some(outcome) = coreutil_ctx::try_run_in_process_pipeline(
                &command, cwd, &env, 80, 24, false,
            )
            .await
            {
                return format!(
                    "[exit {}] {}{}",
                    outcome.exit_code,
                    outcome.stdout.trim_end(),
                    if outcome.stderr.is_empty() {
                        String::new()
                    } else {
                        format!("\n{}", outcome.stderr.trim_end())
                    }
                );
            }
            // Fallback: run via async `/bin/sh` and record output in `JobTable`
            let mut sh = crate::shell::ShellSession::new();
            let res = sh.execute(&command, cwd).await;
            let jid = jobs.eject(command.clone(), cwd.to_string(), res.lines.clone());
            jobs.mark_done(jid, res.exit_code);
            let joined = res.lines.join("\n");
            format!("[job #{jid} exit {}] {}", res.exit_code, joined.trim_end())
        }
        AiTool::RunRead { job_id } => {
            jobs.drain_live_buffered(job_id);
            match jobs.read_output(job_id) {
                Some((lines, status)) => {
                    let st = match status {
                        Some(c) => format!("exit {c}"),
                        None => String::from("running"),
                    };
                    if lines.is_empty() {
                        format!("[job #{job_id} {st}] (no new output)")
                    } else {
                        format!("[job #{job_id} {st}]\n{}", lines.join("\n"))
                    }
                }
                None => format!("[error] unknown job #{job_id}"),
            }
        }
        AiTool::RunSend { job_id, input } => {
            if jobs.send_input_live(job_id, input).await {
                format!("[job #{job_id}] input sent")
            } else {
                format!("[error] job #{job_id} not accepting input")
            }
        }
        AiTool::FileRead { path, range } => match std::fs::read_to_string(&path).await {
            Ok(content) => {
                if let Some((start, end)) = range {
                    let s = start.max(1);
                    let e = end.max(s);
                    let mut out = String::new();
                    for (idx, line) in content.lines().enumerate() {
                        let ln = idx + 1;
                        if ln >= s && ln <= e {
                            out.push_str(&format!("L{ln}#{}: {line}\n", hashline_tag(line)));
                        }
                    }
                    out
                } else {
                    content.chars().take(4096).collect()
                }
            }
            Err(e) => format!("[file_read error] {path}: {e:?}"),
        },
        AiTool::FileWrite { path, content } => {
            match std::fs::write(&path, content.as_bytes()).await {
                Ok(()) => format!("[file_write ok] wrote {} bytes to {path}", content.len()),
                Err(e) => format!("[file_write error] {path}: {e:?}"),
            }
        }
        AiTool::FileEdit {
            path,
            line_no,
            expected_hash,
            new_line,
        } => match std::fs::read_to_string(&path).await {
            Ok(content) => {
                let mut lines: Vec<String> = content.lines().map(ToString::to_string).collect();
                if line_no == 0 || line_no > lines.len() {
                    return format!("[file_edit error] line {line_no} out of range (1..={})", lines.len());
                }
                let actual = hashline_tag(&lines[line_no - 1]);
                if actual != expected_hash {
                    return format!(
                        "[file_edit hash mismatch] L{line_no} expected #{expected_hash}, found #{actual}"
                    );
                }
                lines[line_no - 1] = new_line;
                let mut updated = lines.join("\n");
                if content.ends_with('\n') {
                    updated.push('\n');
                }
                match std::fs::write(&path, updated.as_bytes()).await {
                    Ok(()) => format!("[file_edit ok] updated L{line_no} in {path}"),
                    Err(e) => format!("[file_edit error] {path}: {e:?}"),
                }
            }
            Err(e) => format!("[file_edit error] {path}: {e:?}"),
        },
    }
}

/// Compacts older chat history entries when total character length exceeds `max_chars`,
/// preserving the newest turns and prepending a compact summary marker.
pub fn compact_history(messages: &mut Vec<String>, max_chars: usize) -> bool {
    let total: usize = messages.iter().map(|m| m.len()).sum();
    if total <= max_chars || messages.len() <= 2 {
        return false;
    }
    let mut dropped = 0usize;
    while messages.len() > 2 && messages.iter().map(|m| m.len()).sum::<usize>() > max_chars {
        messages.remove(0);
        dropped += 1;
    }
    if dropped > 0 {
        messages.insert(
            0,
            format!("[compacted {dropped} earlier message(s) to fit context window]"),
        );
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_model_config_and_tool_parsing() {
        let cfg = ModelConfig::parse_command("openai gpt-4o").expect("valid model");
        assert_eq!(cfg.provider, "openai");
        assert_eq!(cfg.model, "gpt-4o");
        assert_eq!(cfg.endpoint, "https://api.openai.com/v1");

        assert_eq!(
            parse_tool_call("run echo hi"),
            Some(AiTool::Run {
                command: String::from("echo hi")
            })
        );
        assert_eq!(
            parse_tool_call("run_read 3"),
            Some(AiTool::RunRead { job_id: 3 })
        );
        assert_eq!(
            parse_tool_call("run_send 3 yes"),
            Some(AiTool::RunSend {
                job_id: 3,
                input: String::from("yes\n")
            })
        );
        assert_eq!(
            parse_tool_call("file_read Cargo.toml"),
            Some(AiTool::FileRead {
                path: String::from("Cargo.toml"),
                range: None,
            })
        );
        assert_eq!(
            parse_tool_call("file_read Cargo.toml 5-12"),
            Some(AiTool::FileRead {
                path: String::from("Cargo.toml"),
                range: Some((5, 12)),
            })
        );
        assert_eq!(
            parse_tool_call("file_edit out.txt L2#abcd updated line"),
            Some(AiTool::FileEdit {
                path: String::from("out.txt"),
                line_no: 2,
                expected_hash: String::from("abcd"),
                new_line: String::from("updated line"),
            })
        );
        assert_eq!(
            parse_tool_call("file_write out.txt hello world"),
            Some(AiTool::FileWrite {
                path: String::from("out.txt"),
                content: String::from("hello world")
            })
        );
    }

    #[test]
    fn test_http_request_and_sse_parsing() {
        let cfg = ModelConfig::parse_command("openai gpt-4o https://api.openai.com/v1 sk-test")
            .expect("cfg");
        let parsed = parse_endpoint_url(&cfg.endpoint).expect("url");
        assert!(parsed.https);
        assert_eq!(parsed.host, "api.openai.com");
        assert_eq!(parsed.port, 443);

        let req = String::from_utf8(build_http_request(&cfg, &parsed, "hello\nworld")).expect("utf8");
        assert!(req.starts_with("POST /v1/chat/completions HTTP/1.1\r\n"));
        assert!(req.contains("Authorization: Bearer sk-test\r\n"));
        assert!(req.contains("\"stream\":true"));
        assert!(req.contains("hello\\nworld"));

        let oai_sse = r#"data: {"choices":[{"delta":{"content":"Hello "}}]}"#;
        assert_eq!(parse_sse_line("openai", oai_sse), Some(String::from("Hello ")));
        let gem_sse = r#"data: {"candidates":[{"content":{"parts":[{"text":"world!"}]}}]}"#;
        assert_eq!(parse_sse_line("gemini", gem_sse), Some(String::from("world!")));
        assert_eq!(parse_sse_line("openai", "data: [DONE]"), None);
    }

    #[test]
    fn test_compact_history_preserves_recent_turns() {
        let mut msgs = vec![
            String::from("aaaaabbbbb"),
            String::from("cccccddddd"),
            String::from("eeeee"),
            String::from("fffff"),
        ];
        assert!(compact_history(&mut msgs, 15));
        assert!(msgs[0].contains("compacted 2"));
        assert_eq!(msgs[1], "eeeee");
        assert_eq!(msgs[2], "fffff");
    }

    #[test]
    fn test_execute_tool_run_and_job_control() {
        std::spawn!(async {
            let mut jobs = JobTable::new();
            let out = execute_tool(
                AiTool::Run {
                    command: String::from("echo agent_ok"),
                },
                "/work",
                &mut jobs,
            )
            .await;
            assert!(out.contains("agent_ok"), "unexpected run output: {out}");

            let jid = jobs.eject(
                String::from("long_task"),
                String::from("/work"),
                vec![String::from("line1")],
            );
            let rd = execute_tool(AiTool::RunRead { job_id: jid }, "/work", &mut jobs).await;
            assert!(rd.contains("line1"), "unexpected run_read: {rd}");
            let sd = execute_tool(
                AiTool::RunSend {
                    job_id: jid,
                    input: String::from("go\n"),
                },
                "/work",
                &mut jobs,
            )
            .await;
            assert!(sd.contains("input sent"), "unexpected run_send: {sd}");
        });
    }

    #[test]
    fn test_model_config_json_roundtrip_and_tool_extraction() {
        let cfg = ModelConfig::parse_command("anthropic claude-3-7-sonnet https://api.anthropic.com/v1 sk-ant-123")
            .expect("cfg");
        let json = cfg.to_json();
        let parsed = ModelConfig::from_json(&json).expect("roundtrip");
        assert_eq!(parsed.provider, "anthropic");
        assert_eq!(parsed.model, "claude-3-7-sonnet");
        assert_eq!(parsed.endpoint, "https://api.anthropic.com/v1");
        assert_eq!(parsed.api_key, "sk-ant-123");

        let reply = "Let me check.\nTOOL: run echo hi\nTOOL: file_read Cargo.toml\nDone.";
        let tools = extract_tool_directives(reply);
        assert_eq!(tools.len(), 2);
        assert_eq!(
            tools[0],
            AiTool::Run {
                command: String::from("echo hi")
            }
        );
        assert_eq!(
            tools[1],
            AiTool::FileRead {
                path: String::from("Cargo.toml"),
                range: None,
            }
        );
    }
}
