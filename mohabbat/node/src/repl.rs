use boa_engine::{
    Context, JsError, JsValue, Script, Source, builtins::promise::PromiseState, js_string,
    job::JobExecutor, object::builtins::JsPromise,
};
use std::cell::RefCell;
use std::io::AsyncRead;
use std::rc::Rc;
use std::tty::{stdin, stdout};

use crate::{VM_BUDGET, esm_loader, event_loop, fs_ops, proc_ops};

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn fd_isatty(fd: u32) -> u32;
    fn tty_get_size(handle: u64) -> u32;
}

const HISTORY_LIMIT: usize = 1000;

pub fn is_stdin_tty() -> bool {
    unsafe { fd_isatty(0) != 0 }
}

fn is_stdout_tty() -> bool {
    unsafe { fd_isatty(1) != 0 }
}

fn term_cols() -> usize {
    let packed = unsafe { tty_get_size(1) };
    let cols = if packed == 0 {
        80
    } else {
        ((packed >> 16) & 0xFFFF) as usize
    };
    cols.max(20)
}

fn set_raw_mode(raw: bool) {
    unsafe {
        std::abi::imports::tty_set_mode(0, if raw { 1 } else { 0 });
    }
}

async fn write_out(s: &str) {
    let mut out = stdout();
    proc_ops::write_all_stream(&mut out, s.as_bytes()).await;
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_' || c == '$'
}

fn prev_word_pos(buf: &[char], cursor: usize) -> usize {
    let mut i = cursor;
    while i > 0 && !is_word_char(buf[i - 1]) {
        i -= 1;
    }
    while i > 0 && is_word_char(buf[i - 1]) {
        i -= 1;
    }
    i
}

fn next_word_pos(buf: &[char], cursor: usize) -> usize {
    let mut i = cursor;
    while i < buf.len() && is_word_char(buf[i]) {
        i += 1;
    }
    while i < buf.len() && !is_word_char(buf[i]) {
        i += 1;
    }
    i
}

struct TermEditor {
    history: Vec<String>,
    pending_bytes: Vec<u8>,
    last_rows: usize,
    last_cursor_row: usize,
    ctrl_c_armed: bool,
    eof: bool,
}

impl TermEditor {
    fn new(history: Vec<String>) -> Self {
        Self {
            history,
            pending_bytes: Vec::new(),
            last_rows: 1,
            last_cursor_row: 0,
            ctrl_c_armed: false,
            eof: false,
        }
    }

    async fn read_more(&mut self) -> bool {
        let mut input = stdin();
        let (res, buf) = input.read(Vec::with_capacity(256)).await;
        match res {
            Ok(0) | Err(_) => {
                self.eof = true;
                false
            }
            Ok(n) => {
                self.pending_bytes.extend_from_slice(&buf[..n]);
                true
            }
        }
    }

    async fn next_byte(&mut self) -> Option<u8> {
        while self.pending_bytes.is_empty() {
            if !self.read_more().await {
                return None;
            }
        }
        Some(self.pending_bytes.remove(0))
    }

    async fn render(&mut self, prompt: &str, buf: &[char], cursor: usize) {
        let cols = term_cols();
        let text: String = buf.iter().collect();
        let mut seq = String::new();

        // Move up to row 0 of the previous render and clear down.
        if self.last_cursor_row > 0 {
            seq.push_str(&format!("\x1b[{}A", self.last_cursor_row));
        }
        seq.push_str("\r\x1b[J");
        seq.push_str(prompt);
        seq.push_str(&text);

        let prompt_len = prompt.chars().count();
        let total_len = prompt_len + buf.len();
        let cursor_abs = prompt_len + cursor;

        let end_row = if total_len == 0 {
            0
        } else {
            (total_len - 1) / cols
        };
        let end_col = total_len % cols;
        if end_col == 0 && total_len > 0 {
            // Avoid soft-wrap ambiguity by forcing newline? Keep simple column placement.
        }
        let target_row = cursor_abs / cols;
        let target_col = cursor_abs % cols;

        if end_row > target_row {
            seq.push_str(&format!("\x1b[{}A", end_row - target_row));
        }
        seq.push('\r');
        if target_col > 0 {
            seq.push_str(&format!("\x1b[{}C", target_col));
        }

        self.last_rows = end_row + 1;
        self.last_cursor_row = target_row;
        write_out(&seq).await;
    }

    fn reset_render_state(&mut self) {
        self.last_rows = 1;
        self.last_cursor_row = 0;
    }

    async fn read_line_raw(&mut self, prompt: &str, ctx: &mut Context) -> LineEvent {
        let mut buf: Vec<char> = Vec::new();
        let mut cursor: usize = 0;
        let mut hist_idx: Option<usize> = None;
        let mut saved_draft = String::new();
        self.reset_render_state();
        self.render(prompt, &buf, cursor).await;

        let mut in_paste = false;
        let mut esc_buf = Vec::new();

        loop {
            let Some(b) = self.next_byte().await else {
                return LineEvent::Eof;
            };

            if in_paste {
                if b == 0x1b {
                    esc_buf.clear();
                    esc_buf.push(b);
                    continue;
                }
                if !esc_buf.is_empty() {
                    esc_buf.push(b);
                    if esc_buf == b"\x1b[201~" {
                        in_paste = false;
                        esc_buf.clear();
                        self.render(prompt, &buf, cursor).await;
                        continue;
                    }
                    if esc_buf.len() < 6 && b"\x1b[201~".starts_with(&esc_buf) {
                        continue;
                    }
                    for eb in esc_buf.drain(..) {
                        buf.insert(cursor, eb as char);
                        cursor += 1;
                    }
                    continue;
                }
                if b == b'\r' || b == b'\n' {
                    buf.insert(cursor, '\n');
                    cursor += 1;
                } else if b >= 0x20 {
                    buf.insert(cursor, b as char);
                    cursor += 1;
                }
                continue;
            }

            match b {
                b'\r' | b'\n' => {
                    self.ctrl_c_armed = false;
                    // Move cursor to end before newline.
                    let prompt_len = prompt.chars().count();
                    let total_len = prompt_len + buf.len();
                    let end_row = if total_len == 0 {
                        0
                    } else {
                        (total_len - 1) / term_cols()
                    };
                    if end_row > self.last_cursor_row {
                        write_out(&format!("\x1b[{}B", end_row - self.last_cursor_row)).await;
                    }
                    write_out("\r\n").await;
                    self.reset_render_state();
                    return LineEvent::Line(buf.into_iter().collect());
                }
                0x03 => {
                    // Ctrl-C
                    if buf.is_empty() {
                        if self.ctrl_c_armed {
                            write_out("\r\n").await;
                            return LineEvent::Exit;
                        }
                        self.ctrl_c_armed = true;
                        write_out("\r\n(To exit, press Ctrl+C again or Ctrl+D or type .exit)\r\n")
                            .await;
                        return LineEvent::Cancel;
                    }
                    self.ctrl_c_armed = false;
                    write_out("^C\r\n").await;
                    return LineEvent::Cancel;
                }
                0x04 => {
                    // Ctrl-D
                    self.ctrl_c_armed = false;
                    if buf.is_empty() {
                        write_out("\r\n").await;
                        return LineEvent::Eof;
                    }
                    if cursor < buf.len() {
                        buf.remove(cursor);
                        self.render(prompt, &buf, cursor).await;
                    }
                }
                0x01 => {
                    // Ctrl-A (Home)
                    cursor = 0;
                    self.render(prompt, &buf, cursor).await;
                }
                0x05 => {
                    // Ctrl-E (End)
                    cursor = buf.len();
                    self.render(prompt, &buf, cursor).await;
                }
                0x0b => {
                    // Ctrl-K (kill to end)
                    buf.truncate(cursor);
                    self.render(prompt, &buf, cursor).await;
                }
                0x15 => {
                    // Ctrl-U (kill to start)
                    buf.drain(..cursor);
                    cursor = 0;
                    self.render(prompt, &buf, cursor).await;
                }
                0x17 => {
                    // Ctrl-W (kill prev word)
                    let start = prev_word_pos(&buf, cursor);
                    buf.drain(start..cursor);
                    cursor = start;
                    self.render(prompt, &buf, cursor).await;
                }
                0x0c => {
                    // Ctrl-L (clear screen)
                    write_out("\x1b[2J\x1b[H").await;
                    self.reset_render_state();
                    self.render(prompt, &buf, cursor).await;
                }
                0x12 => {
                    // Ctrl-R incremental reverse history search
                    if let Some(found) = self.reverse_search().await {
                        buf = found.chars().collect();
                        cursor = buf.len();
                    }
                    self.reset_render_state();
                    self.render(prompt, &buf, cursor).await;
                }
                0x09 => {
                    // Tab completion
                    let prefix: String = buf[..cursor].iter().collect();
                    if let Some((hits, common)) = complete_via_js(&prefix, ctx) {
                        if hits.len() == 1 && !common.is_empty() {
                            let suffix = &common;
                            for ch in suffix.chars() {
                                buf.insert(cursor, ch);
                                cursor += 1;
                            }
                        } else if hits.len() > 1 {
                            if !common.is_empty() {
                                for ch in common.chars() {
                                    buf.insert(cursor, ch);
                                    cursor += 1;
                                }
                            } else {
                                write_out(&format!("\r\n{}\r\n", hits.join("  "))).await;
                                self.reset_render_state();
                            }
                        }
                        self.render(prompt, &buf, cursor).await;
                    }
                }
                0x7f | 0x08 => {
                    // Backspace
                    self.ctrl_c_armed = false;
                    if cursor > 0 {
                        cursor -= 1;
                        buf.remove(cursor);
                        self.render(prompt, &buf, cursor).await;
                    }
                }
                0x1b => {
                    // Escape sequence
                    let Some(b1) = self.next_byte().await else {
                        continue;
                    };
                    if b1 == b'[' {
                        let mut seq = Vec::new();
                        loop {
                            let Some(sb) = self.next_byte().await else {
                                break;
                            };
                            seq.push(sb);
                            if (0x40..=0x7e).contains(&sb) {
                                break;
                            }
                        }
                        match seq.as_slice() {
                            b"A" => {
                                // Up
                                if !self.history.is_empty() {
                                    match hist_idx {
                                        None => {
                                            saved_draft = buf.iter().collect();
                                            hist_idx = Some(self.history.len() - 1);
                                        }
                                        Some(i) if i > 0 => hist_idx = Some(i - 1),
                                        _ => {}
                                    }
                                    if let Some(i) = hist_idx {
                                        buf = self.history[i].chars().collect();
                                        cursor = buf.len();
                                        self.render(prompt, &buf, cursor).await;
                                    }
                                }
                            }
                            b"B" => {
                                // Down
                                if let Some(i) = hist_idx {
                                    if i + 1 < self.history.len() {
                                        hist_idx = Some(i + 1);
                                        buf = self.history[i + 1].chars().collect();
                                    } else {
                                        hist_idx = None;
                                        buf = saved_draft.chars().collect();
                                    }
                                    cursor = buf.len();
                                    self.render(prompt, &buf, cursor).await;
                                }
                            }
                            b"C" => {
                                if cursor < buf.len() {
                                    cursor += 1;
                                    self.render(prompt, &buf, cursor).await;
                                }
                            }
                            b"D" => {
                                if cursor > 0 {
                                    cursor -= 1;
                                    self.render(prompt, &buf, cursor).await;
                                }
                            }
                            b"H" | b"1~" => {
                                cursor = 0;
                                self.render(prompt, &buf, cursor).await;
                            }
                            b"F" | b"4~" => {
                                cursor = buf.len();
                                self.render(prompt, &buf, cursor).await;
                            }
                            b"3~" => {
                                if cursor < buf.len() {
                                    buf.remove(cursor);
                                    self.render(prompt, &buf, cursor).await;
                                }
                            }
                            b"1;5D" | b"1;3D" => {
                                cursor = prev_word_pos(&buf, cursor);
                                self.render(prompt, &buf, cursor).await;
                            }
                            b"1;5C" | b"1;3C" => {
                                cursor = next_word_pos(&buf, cursor);
                                self.render(prompt, &buf, cursor).await;
                            }
                            b"200~" => {
                                in_paste = true;
                                esc_buf.clear();
                            }
                            _ => {}
                        }
                    } else if b1 == b'b' {
                        cursor = prev_word_pos(&buf, cursor);
                        self.render(prompt, &buf, cursor).await;
                    } else if b1 == b'f' {
                        cursor = next_word_pos(&buf, cursor);
                        self.render(prompt, &buf, cursor).await;
                    }
                }
                c if c >= 0x20 => {
                    self.ctrl_c_armed = false;
                    // Decode UTF-8 multi-byte character if needed.
                    let mut utf8 = vec![c];
                    let expected = if c < 0x80 {
                        1
                    } else if (c & 0xE0) == 0xC0 {
                        2
                    } else if (c & 0xF0) == 0xE0 {
                        3
                    } else if (c & 0xF8) == 0xF0 {
                        4
                    } else {
                        1
                    };
                    while utf8.len() < expected {
                        if let Some(nb) = self.next_byte().await {
                            utf8.push(nb);
                        } else {
                            break;
                        }
                    }
                    if let Ok(s) = core::str::from_utf8(&utf8) {
                        for ch in s.chars() {
                            buf.insert(cursor, ch);
                            cursor += 1;
                        }
                        self.render(prompt, &buf, cursor).await;
                    }
                }
                _ => {}
            }
        }
    }

    async fn reverse_search(&mut self) -> Option<String> {
        let mut query = String::new();
        loop {
            let matched = self
                .history
                .iter()
                .rev()
                .find(|h| query.is_empty() || h.contains(&query))
                .cloned();
            let preview = matched.as_deref().unwrap_or("");
            write_out(&format!("\r\x1b[2K(reverse-i-search)`{query}': {preview}")).await;
            let Some(b) = self.next_byte().await else {
                write_out("\r\n").await;
                return None;
            };
            match b {
                b'\r' | b'\n' => {
                    write_out("\r\n").await;
                    return matched;
                }
                0x03 | 0x07 | 0x1b => {
                    write_out("\r\n").await;
                    return None;
                }
                0x7f | 0x08 => {
                    query.pop();
                }
                c if c >= 0x20 && c < 0x7f => {
                    query.push(c as char);
                }
                _ => {}
            }
        }
    }

    async fn read_line_cooked(&mut self, prompt: &str) -> LineEvent {
        write_out(prompt).await;
        let mut line = Vec::new();
        loop {
            if let Some(pos) = self.pending_bytes.iter().position(|&b| b == b'\n') {
                let mut chunk: Vec<u8> = self.pending_bytes.drain(..=pos).collect();
                chunk.pop(); // remove \n
                if chunk.last() == Some(&b'\r') {
                    chunk.pop();
                }
                line.extend_from_slice(&chunk);
                return LineEvent::Line(String::from_utf8_lossy(&line).into_owned());
            }
            if !self.pending_bytes.is_empty() {
                line.append(&mut self.pending_bytes);
            }
            if !self.read_more().await {
                if !line.is_empty() {
                    if line.last() == Some(&b'\r') {
                        line.pop();
                    }
                    return LineEvent::Line(String::from_utf8_lossy(&line).into_owned());
                }
                return LineEvent::Eof;
            }
        }
    }

    fn push_history(&mut self, entry: &str) {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            return;
        }
        if self.history.last().map(|s| s.as_str()) == Some(trimmed) {
            return;
        }
        self.history.push(trimmed.to_string());
        if self.history.len() > HISTORY_LIMIT {
            let excess = self.history.len() - HISTORY_LIMIT;
            self.history.drain(..excess);
        }
    }
}

enum LineEvent {
    Line(String),
    Cancel,
    Eof,
    Exit,
}

fn complete_via_js(prefix: &str, ctx: &mut Context) -> Option<(Vec<String>, String)> {
    let helper = ctx
        .global_object()
        .get(js_string!("__mohabbatReplComplete"), ctx)
        .ok()?
        .as_callable()?;
    let res = helper
        .call(
            &JsValue::undefined(),
            &[JsValue::from(js_string!(prefix))],
            ctx,
        )
        .ok()?;
    let obj = res.as_object()?;
    let common = obj
        .get(js_string!("common"), ctx)
        .ok()
        .and_then(|v| v.to_string(ctx).ok())
        .map(|s| s.to_std_string_escaped())
        .unwrap_or_default();
    let mut hits = Vec::new();
    if let Ok(arr_v) = obj.get(js_string!("hits"), ctx)
        && let Some(arr) = arr_v.as_object()
    {
        let len = arr
            .get(js_string!("length"), ctx)
            .ok()
            .and_then(|v| v.to_u32(ctx).ok())
            .unwrap_or(0);
        for i in 0..len {
            if let Ok(item) = arr.get(i, ctx)
                && let Ok(s) = item.to_string(ctx)
            {
                hits.push(s.to_std_string_escaped());
            }
        }
    }
    Some((hits, common))
}

fn format_inspect(val: &JsValue, use_colors: bool, ctx: &mut Context) -> String {
    if let Ok(helper) = ctx.global_object().get(js_string!("__mohabbatReplFormat"), ctx)
        && let Some(f) = helper.as_callable()
        && let Ok(res) = f.call(
            &JsValue::undefined(),
            &[val.clone(), JsValue::from(use_colors)],
            ctx,
        )
        && let Ok(s) = res.to_string(ctx)
    {
        return s.to_std_string_escaped();
    }
    val.to_string(ctx)
        .map(|s| s.to_std_string_escaped())
        .unwrap_or_else(|_| "undefined".to_string())
}

fn is_recoverable_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("unexpected end of input")
        || lower.contains("unexpected token 'eof'")
        || lower.contains("unexpected eof")
        || lower.contains("unterminated")
        || lower.contains("expected token '}'")
        || lower.contains("expected token ')'")
        || lower.contains("expected token ']'")
        || lower.contains("missing '}'")
        || lower.contains("missing ')'")
        || lower.contains("missing ']'")
}

fn is_object_literal_candidate(s: &str) -> bool {
    let t = s.trim();
    t.starts_with('{') && t.ends_with('}') && !t.contains(';')
}

fn has_top_level_await(s: &str) -> bool {
    // Simple token check for `await` outside quotes.
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut quote: u8 = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if quote != 0 {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == quote {
                quote = 0;
            }
            i += 1;
            continue;
        }
        if b == b'\'' || b == b'"' || b == b'`' {
            quote = b;
            i += 1;
            continue;
        }
        if bytes[i..].starts_with(b"await") {
            let before_ok = i == 0 || !is_word_char(bytes[i - 1] as char);
            let after_ok = i + 5 >= bytes.len() || !is_word_char(bytes[i + 5] as char);
            if before_ok && after_ok {
                return true;
            }
        }
        i += 1;
    }
    false
}

fn wrap_top_level_await(src: &str) -> String {
    let t = src.trim();
    let stripped = t.strip_suffix(';').unwrap_or(t).trim();
    // Convert `const/let/var name = expr` into `globalThis.name = expr` so bindings persist.
    for kw in ["const ", "let ", "var "] {
        if let Some(rest) = stripped.strip_prefix(kw)
            && let Some((name, rhs)) = rest.split_once('=')
        {
            let name_t = name.trim();
            if !name_t.is_empty() && name_t.chars().all(is_word_char) {
                return format!("(async () => {{ return (globalThis.{name_t} = ({})); }})()", rhs.trim());
            }
        }
    }
    if stripped.contains(';') {
        format!("(async () => {{ {t} }})()")
    } else {
        format!("(async () => {{ return ({stripped}); }})()")
    }
}

fn set_global_binding(ctx: &mut Context, name: &str, val: JsValue) {
    let _ = ctx.global_object().set(js_string!(name), val, false, ctx);
}

fn history_file_path() -> Option<String> {
    let probe = unsafe { std::abi::imports::get_env(core::ptr::null_mut(), 0) };
    let need = (probe & 0xFFFF_FFFF) as usize;
    if need == 0 {
        return None;
    }
    let mut buf = vec![0u8; need];
    let res = unsafe { std::abi::imports::get_env(buf.as_mut_ptr(), need as u32) };
    let written = ((res & 0xFFFF_FFFF) as usize).min(buf.len());
    for entry in buf[..written].split(|&b| b == 0) {
        if let Ok(s) = core::str::from_utf8(entry)
            && let Some((k, v)) = s.split_once('=')
            && (k == "HOME" || k == "USERPROFILE")
            && !v.is_empty()
        {
            return Some(format!("{v}/.node_repl_history"));
        }
    }
    None
}

async fn load_history(path: Option<&str>) -> Vec<String> {
    let Some(p) = path else {
        return Vec::new();
    };
    let Ok(bytes) = fs_ops::read_file_bytes(p.to_string()).await else {
        return Vec::new();
    };
    let text = String::from_utf8_lossy(&bytes);
    text.lines()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty())
        .map(|l| l.to_string())
        .collect()
}

async fn save_history(path: Option<&str>, history: &[String]) {
    let Some(p) = path else {
        return;
    };
    let mut content = String::new();
    for line in history {
        content.push_str(line);
        content.push('\n');
    }
    let _ = fs_ops::write_file_bytes_pub(p.to_string(), content.into_bytes()).await;
}

pub async fn run_repl(
    ctx: &mut Context,
    job_exec: &Rc<esm_loader::MohabbatJobExecutor>,
    allow_await: bool,
) {
    let tty = is_stdin_tty();
    let use_colors = is_stdout_tty();
    let hist_path = if tty { history_file_path() } else { None };
    let initial_history = load_history(hist_path.as_deref()).await;

    if tty {
        set_raw_mode(true);
    }

    write_out("Welcome to Node.js v22.0.0-mohabbat.\nType \".help\" for more information.\n").await;

    let mut editor = TermEditor::new(initial_history);
    let mut buffer = String::new();
    let mut in_editor_mode = false;
    let mut history_dirty = false;

    loop {
        let prompt = if !buffer.is_empty() || in_editor_mode {
            "... "
        } else {
            "> "
        };
        let event = if tty {
            editor.read_line_raw(prompt, ctx).await
        } else {
            editor.read_line_cooked(prompt).await
        };

        let line = match event {
            LineEvent::Line(l) => l,
            LineEvent::Cancel => {
                buffer.clear();
                in_editor_mode = false;
                continue;
            }
            LineEvent::Exit => break,
            LineEvent::Eof => {
                if in_editor_mode {
                    in_editor_mode = false;
                    let code = core::mem::take(&mut buffer);
                    if !code.trim().is_empty() {
                        eval_repl_code(ctx, job_exec, &code, allow_await, use_colors).await;
                    }
                    continue;
                }
                break;
            }
        };

        // Handle dot-commands when starting a fresh command.
        if buffer.is_empty() && !in_editor_mode && line.trim().starts_with('.') {
            let trimmed = line.trim();
            let (cmd, rest) = match trimmed.split_once(char::is_whitespace) {
                Some((c, r)) => (c, r.trim()),
                None => (trimmed, ""),
            };
            match cmd {
                ".exit" => break,
                ".break" => {
                    buffer.clear();
                    continue;
                }
                ".clear" => {
                    buffer.clear();
                    write_out("Clearing context...\n").await;
                    continue;
                }
                ".help" => {
                    write_out(
                        ".break    Sometimes you get stuck, this gets you out\n\
                         .clear    Alias for .break\n\
                         .editor   Enter editor mode (Ctrl+D to finish, Ctrl+C to cancel)\n\
                         .exit     Exit the REPL\n\
                         .help     Print this help message\n\
                         .load     Load JS from a file into the REPL session\n\
                         .save     Save all evaluated commands in this REPL session to a file\n",
                    )
                    .await;
                    continue;
                }
                ".editor" => {
                    in_editor_mode = true;
                    write_out("// Entering editor mode (Ctrl+D to finish, Ctrl+C to cancel)\n")
                        .await;
                    continue;
                }
                ".load" => {
                    if rest.is_empty() {
                        write_out("Usage: .load <filename>\n").await;
                        continue;
                    }
                    match fs_ops::read_file_bytes(rest.to_string()).await {
                        Ok(bytes) => {
                            let src = String::from_utf8_lossy(&bytes).into_owned();
                            eval_repl_code(ctx, job_exec, &src, allow_await, use_colors).await;
                        }
                        Err(e) => write_out(&format!("Failed to load: {}\n", e.message)).await,
                    }
                    continue;
                }
                ".save" => {
                    if rest.is_empty() {
                        write_out("Usage: .save <filename>\n").await;
                        continue;
                    }
                    let mut content = String::new();
                    for h in &editor.history {
                        content.push_str(h);
                        content.push('\n');
                    }
                    match fs_ops::write_file_bytes_pub(rest.to_string(), content.into_bytes()).await
                    {
                        Ok(()) => write_out(&format!("Session saved to: {rest}\n")).await,
                        Err(e) => write_out(&format!("Failed to save: {}\n", e.message)).await,
                    }
                    continue;
                }
                _ => {
                    // Check custom commands registered via node:repl defineCommand().
                    let handled = run_custom_dot_command(cmd, rest, ctx);
                    if !handled {
                        write_out(&format!("Invalid REPL keyword\n")).await;
                    }
                    continue;
                }
            }
        }

        if in_editor_mode {
            buffer.push_str(&line);
            buffer.push('\n');
            continue;
        }

        if buffer.is_empty() && line.trim().is_empty() {
            continue;
        }

        if !buffer.is_empty() {
            buffer.push('\n');
        }
        buffer.push_str(&line);

        let candidate = buffer.clone();
        let src_to_parse = if is_object_literal_candidate(&candidate) {
            format!("({candidate})")
        } else if allow_await && has_top_level_await(&candidate) {
            wrap_top_level_await(&candidate)
        } else {
            candidate.clone()
        };

        match Script::parse(Source::from_bytes(src_to_parse.as_bytes()), None, ctx) {
            Ok(script) => {
                buffer.clear();
                editor.push_history(&candidate);
                history_dirty = true;
                run_parsed_repl_script(ctx, job_exec, script, use_colors).await;
            }
            Err(e) => {
                let msg = e.to_string();
                if is_recoverable_error(&msg) {
                    continue;
                }
                // Try fallback: if object literal wrapping failed, try raw candidate.
                if is_object_literal_candidate(&candidate)
                    && let Ok(script) =
                        Script::parse(Source::from_bytes(candidate.as_bytes()), None, ctx)
                {
                    buffer.clear();
                    editor.push_history(&candidate);
                    history_dirty = true;
                    run_parsed_repl_script(ctx, job_exec, script, use_colors).await;
                    continue;
                }
                buffer.clear();
                editor.push_history(&candidate);
                history_dirty = true;
                let err_val = e.to_opaque(ctx);
                set_global_binding(ctx, "_error", err_val);
                write_out(&format!("Uncaught {msg}\n")).await;
            }
        }

        if event_loop::exit_code().is_some() {
            break;
        }
    }

    if history_dirty {
        save_history(hist_path.as_deref(), &editor.history).await;
    }
    if tty {
        set_raw_mode(false);
    }
}

fn run_custom_dot_command(cmd: &str, rest: &str, ctx: &mut Context) -> bool {
    let Ok(helper) = ctx
        .global_object()
        .get(js_string!("__mohabbatReplRunCommand"), ctx)
    else {
        return false;
    };
    let Some(f) = helper.as_callable() else {
        return false;
    };
    f.call(
        &JsValue::undefined(),
        &[
            JsValue::from(js_string!(cmd)),
            JsValue::from(js_string!(rest)),
        ],
        ctx,
    )
    .map(|v| v.to_boolean())
    .unwrap_or(false)
}

async fn eval_repl_code(
    ctx: &mut Context,
    job_exec: &Rc<esm_loader::MohabbatJobExecutor>,
    code: &str,
    allow_await: bool,
    use_colors: bool,
) {
    let src = if is_object_literal_candidate(code) {
        format!("({code})")
    } else if allow_await && has_top_level_await(code) {
        wrap_top_level_await(code)
    } else {
        code.to_string()
    };
    match Script::parse(Source::from_bytes(src.as_bytes()), None, ctx) {
        Ok(script) => run_parsed_repl_script(ctx, job_exec, script, use_colors).await,
        Err(e) => {
            let err_val = e.to_opaque(ctx);
            set_global_binding(ctx, "_error", err_val);
            write_out(&format!("Uncaught {e}\n")).await;
        }
    }
}

async fn run_parsed_repl_script(
    ctx: &mut Context,
    job_exec: &Rc<esm_loader::MohabbatJobExecutor>,
    script: Script,
    use_colors: bool,
) {
    match script.evaluate_async_with_budget(ctx, VM_BUDGET).await {
        Ok(mut val) => {
            // Drain microtasks and, if a top-level await wrapper returned a Promise, resolve it.
            if job_exec.has_pending() {
                let cell = RefCell::new(&mut *ctx);
                if let Err(e) = job_exec.clone().run_jobs_async(&cell).await {
                    drop(cell);
                    let ev = e.to_opaque(ctx);
                    set_global_binding(ctx, "_error", ev);
                    write_out(&format!("Uncaught {e}\n")).await;
                    return;
                }
            }
            let _ = event_loop::drain_next_ticks(ctx);
            let _ = event_loop::drain_immediates(ctx);
            let _ = event_loop::drain_ready(ctx);

            if let Some(obj) = val.as_object()
                && let Ok(promise) = JsPromise::from_object(obj.clone())
            {
                match promise.state() {
                    PromiseState::Fulfilled(inner) => {
                        val = inner;
                    }
                    PromiseState::Rejected(reason) => {
                        let e = JsError::from_opaque(reason.clone());
                        set_global_binding(ctx, "_error", reason);
                        write_out(&format!("Uncaught {e}\n")).await;
                        return;
                    }
                    PromiseState::Pending => {}
                }
            }

            set_global_binding(ctx, "_", val.clone());
            let formatted = format_inspect(&val, use_colors, ctx);
            write_out(&format!("{formatted}\n")).await;
        }
        Err(e) => {
            let err_val = e.to_opaque(ctx);
            set_global_binding(ctx, "_error", err_val);
            write_out(&format!("Uncaught {e}\n")).await;
        }
    }
}
