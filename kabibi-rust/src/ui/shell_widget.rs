//! Stateful `ShellWidget` ported from Go `kabibi/ui/shell/shell_widget.go`.
//!
//! Implements `ui::Widget`: owns `BlockBanner` + append-only `ShellBlock`s
//! (rendered through `ui::terminal::Terminal`), `TextInput` with syntax-aware
//! command highlighting, monotonic scrollback ejection, bottom-aligned panel
//! integration, and the 1-row reserved footer.

use crate::classifier::{InputRoute, classify_input};
use crate::cli;
use crate::ui::terminal::{
    CHAR_BOLD, CHAR_ITALIC, CHAR_RESET_BACKGROUND_DEFAULT, CHAR_RESET_FOREGROUND_DEFAULT,
    CellBuf, Color, Rect, Style, Terminal, from_ansi_string,
};
use crate::ui::widget::{
    Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame,
};
use crate::ui::widgets::TextInput;

/// Prompt glyph matching `kabibi/ui/app/snapshot/initial_w80h24.snap`.
pub const PROMPT_GLYPH: &str = "፧";

const RESERVED_FOOTER_ROWS: usize = 1;

/// Kind of block in the unified append-only shell stream.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum BlockKind {
    Banner,
    Command,
    AiTurn,
}

/// Execution status of a block.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum BlockStatus {
    Active,
    Success,
    Failure,
}

/// One append-only block in `ShellWidget`'s stream.
#[derive(Clone, Debug)]
pub struct ShellBlock {
    pub id: u64,
    pub kind: BlockKind,
    pub prompt: String,
    pub input: String,
    pub output: String,
    pub status: BlockStatus,
    pub exit_code: Option<i32>,
    pub anim_line: String,
    /// Persistent incremental VT emulator state for live streaming command output.
    live_vt: Option<Terminal>,
    live_vt_width: usize,
    live_vt_fed: usize,
}

impl ShellBlock {
    pub fn banner(ai_enabled: bool, session_err: Option<&str>) -> Self {
        let mut lines = vec![
            format!("🐚︎ K A B I B I : wearable shell v{}", cli::VERSION),
            String::from("   - bash + /download"),
            String::from("   - file manager (Escape)"),
        ];
        if ai_enabled {
            lines.push(String::from("   - AI in shell prompt"));
        }
        if let Some(err) = session_err {
            lines.push(format!("Shell initialization failed: {err}"));
        }
        Self {
            id: 0,
            kind: BlockKind::Banner,
            prompt: String::new(),
            input: String::new(),
            output: lines.join("\n"),
            status: BlockStatus::Success,
            exit_code: Some(0),
            anim_line: String::new(),
            live_vt: None,
            live_vt_width: 0,
            live_vt_fed: 0,
        }
    }

    /// Feeds any unconsumed `self.output` bytes into the persistent incremental `live_vt`
    /// so carriage-return progress bars (`\r`, `\x1b[2K`) update in place without full re-parse.
    pub fn render_buf_mut(&mut self, width: usize) -> CellBuf {
        let w = width.max(1);
        if self.kind == BlockKind::Command && self.status == BlockStatus::Active {
            if self.live_vt.is_none() || self.live_vt_width != w {
                let mut vt = Terminal::new(w, 1);
                if !self.prompt.is_empty() || !self.input.is_empty() {
                    let hdr = format!("{}{}\n", self.prompt, self.input);
                    vt.write_str(&hdr);
                }
                vt.write_str(&self.output);
                self.live_vt_width = w;
                self.live_vt_fed = self.output.len();
                self.live_vt = Some(vt);
            } else if self.live_vt_fed < self.output.len() {
                if let Some(ref mut vt) = self.live_vt {
                    vt.write_str(&self.output[self.live_vt_fed..]);
                    self.live_vt_fed = self.output.len();
                }
            }
            if let Some(ref vt) = self.live_vt {
                let (mut buf, _cur) = vt.snapshot();
                if !self.anim_line.is_empty() {
                    let anim_buf = from_ansi_string(&self.anim_line, w);
                    let mut combined = CellBuf::new(w, buf.height + anim_buf.height);
                    combined.blit(&buf, 0, 0);
                    combined.blit(&anim_buf, 0, buf.height as i32);
                    buf = combined;
                }
                if buf.height == 0 {
                    buf = CellBuf::new(w, 1);
                }
                return buf;
            }
        }
        self.render_buf(w)
    }

    /// Renders this block to a `CellBuf` using the stateful VT emulator (`from_ansi_string`),
    /// applying Markdown ANSI formatting for `BlockKind::AiTurn`.
    pub fn render_buf(&self, width: usize) -> CellBuf {
        let w = width.max(1);
        let mut raw = String::new();
        match self.kind {
            BlockKind::Banner => {
                raw.push_str(&self.output);
            }
            BlockKind::Command => {
                if !self.prompt.is_empty() || !self.input.is_empty() {
                    raw.push_str(&self.prompt);
                    raw.push_str(&self.input);
                    if !self.output.is_empty()
                        || (self.status == BlockStatus::Active && !self.anim_line.is_empty())
                    {
                        raw.push('\n');
                    }
                }
                raw.push_str(&self.output);
            }
            BlockKind::AiTurn => {
                if !self.prompt.is_empty() || !self.input.is_empty() {
                    raw.push_str(&self.prompt);
                    raw.push_str(&self.input);
                    if !self.output.is_empty()
                        || (self.status == BlockStatus::Active && !self.anim_line.is_empty())
                    {
                        raw.push('\n');
                    }
                }
                raw.push_str(&render_markdown_ansi(&self.output));
            }
        }
        if self.status == BlockStatus::Active && !self.anim_line.is_empty() {
            if !raw.is_empty() && !raw.ends_with('\n') {
                raw.push('\n');
            }
            raw.push_str(&self.anim_line);
        }
        let mut buf = from_ansi_string(&raw, w);
        if buf.height == 0 {
            buf = CellBuf::new(w, 1);
        }
        buf
    }
}

/// Renders Markdown text (headings, fenced code blocks, inline code, bold, italic,
/// bullets, blockquotes) into rich ANSI escape sequences for AI blocks.
pub fn render_markdown_ansi(md: &str) -> String {
    let mut out = String::with_capacity(md.len() + 64);
    let mut in_code_block = false;
    let lines: Vec<&str> = md.split('\n').collect();
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") {
            in_code_block = !in_code_block;
            let lang = trimmed.trim_start_matches('`').trim();
            if in_code_block && !lang.is_empty() {
                out.push_str(&format!("\x1b[2;38;2;148;163;184m── {lang} ──\x1b[0m"));
            } else {
                out.push_str("\x1b[2;38;2;148;163;184m──────────\x1b[0m");
            }
        } else if in_code_block {
            out.push_str("\x1b[38;2;121;192;255m  ");
            out.push_str(line);
            out.push_str("\x1b[0m");
        } else if line.contains('\x1b') {
            // Preserve pre-styled ANSI lines (e.g. `render_thought_ansi`).
            out.push_str(line);
        } else if let Some(h) = trimmed.strip_prefix("### ") {
            out.push_str("\x1b[1;38;2;86;212;221m");
            out.push_str(h);
            out.push_str("\x1b[0m");
        } else if let Some(h) = trimmed.strip_prefix("## ") {
            out.push_str("\x1b[1;38;2;121;192;255m");
            out.push_str(h);
            out.push_str("\x1b[0m");
        } else if let Some(h) = trimmed.strip_prefix("# ") {
            out.push_str("\x1b[1;38;2;255;215;0m");
            out.push_str(h);
            out.push_str("\x1b[0m");
        } else if let Some(q) = trimmed.strip_prefix("> ") {
            out.push_str("\x1b[3;38;2;148;163;184m│ ");
            out.push_str(q);
            out.push_str("\x1b[0m");
        } else if let Some(item) = trimmed.strip_prefix("- ").or_else(|| trimmed.strip_prefix("* ")) {
            let indent = line.len() - trimmed.len();
            for _ in 0..indent {
                out.push(' ');
            }
            out.push_str("\x1b[38;2;255;215;0m•\x1b[0m ");
            out.push_str(&render_inline_markdown_ansi(item));
        } else {
            out.push_str(&render_inline_markdown_ansi(line));
        }
        if idx + 1 < lines.len() {
            out.push('\n');
        }
    }
    out
}

fn render_inline_markdown_ansi(line: &str) -> String {
    let chars: Vec<char> = line.chars().collect();
    let mut out = String::with_capacity(line.len() + 16);
    let mut i = 0usize;
    while i < chars.len() {
        if chars[i] == '`' {
            if let Some(end) = chars[i + 1..].iter().position(|&c| c == '`') {
                out.push_str("\x1b[38;2;158;206;106m");
                for &c in &chars[i + 1..i + 1 + end] {
                    out.push(c);
                }
                out.push_str("\x1b[0m");
                i += end + 2;
                continue;
            }
        }
        if chars[i] == '*' && i + 1 < chars.len() && chars[i + 1] == '*' {
            if let Some(end) = chars[i + 2..].windows(2).position(|w| w == ['*', '*']) {
                out.push_str("\x1b[1m");
                for &c in &chars[i + 2..i + 2 + end] {
                    out.push(c);
                }
                out.push_str("\x1b[0m");
                i += end + 4;
                continue;
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// Expands a bash-style `$PS1` template (`\w`, `\W`, `\u`, `\h`, `\$`, `\n`, `\\`) for `cwd`.
pub fn expand_ps1(ps1: &str, cwd: &str) -> String {
    let user = std::env::var("USER")
        .or_else(|_| std::env::var("USERNAME"))
        .unwrap_or_else(|_| String::from("user"));
    let host = std::system_info::hostname().unwrap_or_else(|| String::from("kabibi"));
    let short_dir = format_prompt_prefix(cwd);
    let short_dir = short_dir.trim_end_matches(PROMPT_GLYPH);
    let base_dir = std::path::Path::new(cwd)
        .file_name()
        .unwrap_or("/")
        .to_string();

    let mut out = String::with_capacity(ps1.len() + 16);
    let mut chars = ps1.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('w') => out.push_str(short_dir),
                Some('W') => out.push_str(&base_dir),
                Some('u') => out.push_str(&user),
                Some('h') => out.push_str(host.split('.').next().unwrap_or(&host)),
                Some('H') => out.push_str(&host),
                Some('$') => out.push('$'),
                Some('n') => out.push('\n'),
                Some('\\') => out.push('\\'),
                Some('[') | Some(']') => {}
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// Formats the abbreviated prompt prefix (`~/rustica፧`) or bare `፧` when `cwd` is empty.
pub fn format_prompt_prefix(cwd: &str) -> String {
    if cwd.is_empty() {
        return String::from(PROMPT_GLYPH);
    }
    if let Some(home) = std::system_info::user_home_dir() {
        let cwd_norm = std::path::normalize_separators(cwd);
        let home_norm = std::path::normalize_separators(&home);
        let c_trim = cwd_norm.trim_end_matches('/');
        let h_trim = home_norm.trim_end_matches('/');
        let same = if std::system_info::is_case_sensitive() {
            c_trim == h_trim
        } else {
            c_trim.eq_ignore_ascii_case(h_trim)
        };
        if same {
            return format!("~{PROMPT_GLYPH}");
        }
        if c_trim.len() > h_trim.len() {
            let prefix_eq = if std::system_info::is_case_sensitive() {
                &c_trim[..h_trim.len()] == h_trim
            } else {
                c_trim[..h_trim.len()].eq_ignore_ascii_case(h_trim)
            };
            if prefix_eq {
                if let Some(rest) = c_trim[h_trim.len()..].strip_prefix('/') {
                    return format!("~/{rest}{PROMPT_GLYPH}");
                }
            }
        }
    }
    if let Some(tail) = std::path::Path::new(cwd).file_name() {
        return format!("{tail}{PROMPT_GLYPH}");
    }
    String::from(PROMPT_GLYPH)
}

/// Computes per-character input syntax highlighting styles matching Go
/// `kabibi/ui/shell/prompt_input.go:118-174` (`typing_echo_w80h24.snap`):
/// - Keyword / builtin / command head: bold `#5B82A6`
/// - String literal: bold `#5E8C6A`
/// - Number / `$var`: bold `#A67C52`
/// - Operator / pipe / redirect: bold `#856B9E`
/// - Comment: bold `#76808A`
/// - AI natural language: bold italic default foreground
pub fn style_shell_input(value: &str, disable_ai: bool) -> Vec<Style> {
    let chars: Vec<char> = value.chars().collect();
    if chars.is_empty() {
        return Vec::new();
    }
    let route = classify_input(value, disable_ai);
    let head_style = Style::new(
        Color::rgb(0x5B, 0x82, 0xA6),
        Color(0),
        CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let str_style = Style::new(
        Color::rgb(0x5E, 0x8C, 0x6A),
        Color(0),
        CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let num_style = Style::new(
        Color::rgb(0xA6, 0x7C, 0x52),
        Color(0),
        CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let op_style = Style::new(
        Color::rgb(0x85, 0x6B, 0x9E),
        Color(0),
        CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let comment_style = Style::new(
        Color::rgb(0x76, 0x80, 0x8A),
        Color(0),
        CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let arg_style = Style::new(
        Color(0),
        Color(0),
        CHAR_BOLD | CHAR_RESET_FOREGROUND_DEFAULT | CHAR_RESET_BACKGROUND_DEFAULT,
    );
    let ai_style = Style::new(
        Color(0),
        Color(0),
        CHAR_BOLD | CHAR_ITALIC | CHAR_RESET_FOREGROUND_DEFAULT | CHAR_RESET_BACKGROUND_DEFAULT,
    );

    if matches!(route, InputRoute::Ai) || value.trim_start().starts_with('/') {
        return vec![ai_style; chars.len()];
    }
    if matches!(route, InputRoute::Empty) {
        return vec![Style::reset_default(); chars.len()];
    }

    let mut styles = vec![arg_style; chars.len()];
    let mut i = 0usize;
    let mut expect_cmd = true;
    while i < chars.len() {
        let ch = chars[i];
        if ch.is_whitespace() {
            styles[i] = arg_style;
            i += 1;
            continue;
        }
        if ch == '#' {
            for s in &mut styles[i..] {
                *s = comment_style;
            }
            break;
        }
        if ch == '"' || ch == '\'' {
            let q = ch;
            styles[i] = str_style;
            i += 1;
            while i < chars.len() {
                styles[i] = str_style;
                if chars[i] == q {
                    i += 1;
                    break;
                }
                i += 1;
            }
            expect_cmd = false;
            continue;
        }
        if matches!(ch, '|' | '&' | ';' | '>' | '<') {
            styles[i] = op_style;
            expect_cmd = matches!(ch, '|' | '&' | ';');
            i += 1;
            continue;
        }
        if ch == '$' {
            styles[i] = num_style;
            i += 1;
            while i < chars.len()
                && (chars[i].is_ascii_alphanumeric() || chars[i] == '_' || chars[i] == '?')
            {
                styles[i] = num_style;
                i += 1;
            }
            expect_cmd = false;
            continue;
        }
        if ch.is_ascii_digit() && !expect_cmd {
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '.') {
                styles[i] = num_style;
                i += 1;
            }
            continue;
        }
        let start = i;
        while i < chars.len()
            && !chars[i].is_whitespace()
            && !matches!(chars[i], '|' | '&' | ';' | '>' | '<' | '"' | '\'' | '#')
        {
            i += 1;
        }
        let st = if expect_cmd { head_style } else { arg_style };
        for s in &mut styles[start..i] {
            *s = st;
        }
        expect_cmd = false;
    }
    styles
}

/// Action emitted by `ShellWidget` when the user submits a line or triggers a shell shortcut.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShellAction {
    SubmitLine(String),
    Interrupt,
    EjectBackground,
    RequestCompletion,
}

/// Stateful `ShellWidget` implementing `ui::Widget`.
pub struct ShellWidget {
    pub blocks: Vec<ShellBlock>,
    pub input: TextInput,
    pub cwd: String,
    pub disable_ai: bool,
    pub running: bool,
    pub footer_hint: String,
    pub completion_items: Vec<String>,
    pub completion_idx: usize,
    pub completion_replace: (usize, usize),
    pub bottom_aligned: bool,
    pub previously_ejected: usize,
    pub peak_occupied_height: usize,
    pub pending_actions: Vec<ShellAction>,
    next_block_id: u64,
    compositor: Terminal,
    block_cache: std::cell::RefCell<
        std::collections::HashMap<u64, (usize, usize, usize, BlockStatus, CellBuf)>,
    >,
}

impl ShellWidget {
    /// Creates a new `ShellWidget` initialized with `BlockBanner` (matching Go `shell.New`).
    pub fn new(cwd: &str, disable_ai: bool, prompt_override: Option<&str>) -> Self {
        let mut input = TextInput::new("");
        input.prompt_text = match prompt_override {
            Some(p) => p.to_string(),
            None => match std::env::var("PS1") {
                Ok(ps1) if !ps1.is_empty() => expand_ps1(&ps1, cwd),
                _ => format_prompt_prefix(cwd),
            },
        };
        input.ctrl_a_home = true;
        input.max_lines = 6;
        input.style_input = Some(Box::new(move |val| style_shell_input(val, disable_ai)));

        Self {
            blocks: vec![ShellBlock::banner(!disable_ai, None)],
            input,
            cwd: cwd.to_string(),
            disable_ai,
            running: false,
            footer_hint: String::new(),
            completion_items: Vec::new(),
            completion_idx: 0,
            completion_replace: (0, 0),
            bottom_aligned: false,
            previously_ejected: 0,
            peak_occupied_height: 0,
            pending_actions: Vec::new(),
            next_block_id: 1,
            compositor: Terminal::new(1, 1),
            block_cache: std::cell::RefCell::new(std::collections::HashMap::new()),
        }
    }

    /// Populates the interactive completion menu and selects the first candidate.
    pub fn set_completions(&mut self, items: Vec<String>, replace_start: usize, replace_end: usize) {
        self.completion_items = items;
        self.completion_idx = 0;
        self.completion_replace = (replace_start, replace_end);
        self.footer_hint.clear();
    }

    /// Dismisses any open completion menu.
    pub fn clear_completions(&mut self) {
        self.completion_items.clear();
        self.completion_idx = 0;
    }

    /// Accepts the currently highlighted completion candidate into `self.input`.
    pub fn accept_completion(&mut self) -> bool {
        let Some(cand) = self.completion_items.get(self.completion_idx).cloned() else {
            return false;
        };
        let val = self.input.value();
        let (s, e) = self.completion_replace;
        let s = s.min(val.len());
        let e = e.min(val.len()).max(s);
        let mut new_val = String::with_capacity(val.len() + cand.len());
        new_val.push_str(&val[..s]);
        new_val.push_str(&cand);
        new_val.push_str(&val[e..]);
        self.input.set_value(&new_val);
        self.clear_completions();
        true
    }

    /// Updates the shell working directory and refreshes the prompt prefix (honoring `$PS1`).
    pub fn set_cwd(&mut self, cwd: &str) {
        self.cwd = cwd.to_string();
        self.input.prompt_text = match std::env::var("PS1") {
            Ok(ps1) if !ps1.is_empty() => expand_ps1(&ps1, cwd),
            _ => format_prompt_prefix(cwd),
        };
    }

    /// Sets bottom-aligned mode (used when `DualPaneWidget` is visible above the shell stack).
    pub fn set_bottom_aligned(&mut self, v: bool) {
        self.bottom_aligned = v;
    }

    /// Appends a new `BlockCommand` or `BlockAITurn` and returns its block ID.
    pub fn push_block(&mut self, kind: BlockKind, input: &str, status: BlockStatus) -> u64 {
        let id = self.next_block_id;
        self.next_block_id += 1;
        let prompt = self.input.prompt_text.clone();
        self.blocks.push(ShellBlock {
            id,
            kind,
            prompt,
            input: input.to_string(),
            output: String::new(),
            status,
            exit_code: None,
            anim_line: String::new(),
            live_vt: None,
            live_vt_width: 0,
            live_vt_fed: 0,
        });
        id
    }

    /// Appends streaming output text to the block with `id`.
    pub fn append_output(&mut self, id: u64, chunk: &str) {
        if let Some(b) = self.blocks.iter_mut().find(|b| b.id == id) {
            b.output.push_str(chunk);
        }
    }

    /// Updates the Braille spinner line on an active command/AI block.
    pub fn set_spinner(&mut self, id: u64, tick: usize, label: &str) {
        const FRAMES: &[&str] = &["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
        if let Some(b) = self.blocks.iter_mut().find(|b| b.id == id) {
            if b.status == BlockStatus::Active {
                let f = FRAMES[tick % FRAMES.len()];
                b.anim_line = format!("\x1b[38;2;255;215;0m{f}\x1b[0m \x1b[38;2;138;149;165m{label}\x1b[0m");
            }
        }
    }

    /// Marks the block with `id` finished with `exit_code`.
    pub fn finish_block(&mut self, id: u64, exit_code: i32) {
        if let Some(b) = self.blocks.iter_mut().find(|b| b.id == id) {
            b.exit_code = Some(exit_code);
            b.status = if exit_code == 0 {
                BlockStatus::Success
            } else {
                BlockStatus::Failure
            };
            b.anim_line.clear();
        }
    }

    /// Drains any pending `ShellAction`s produced by `handle_event`.
    pub fn drain_actions(&mut self) -> Vec<ShellAction> {
        core::mem::take(&mut self.pending_actions)
    }

    /// Renders a single block using the per-block `CellBuf` cache (and incremental `live_vt`
    /// for active streaming command blocks) so historical blocks are never re-parsed.
    fn cached_block_buf_mut(&mut self, idx: usize, width: usize) -> CellBuf {
        let (id, olen, alen, st) = {
            let b = &self.blocks[idx];
            (b.id, b.output.len(), b.anim_line.len(), b.status)
        };
        if let Some((cw, co, ca, cs, buf)) = self.block_cache.borrow().get(&id) {
            if *cw == width && *co == olen && *ca == alen && *cs == st {
                return buf.clone();
            }
        }
        let buf = self.blocks[idx].render_buf_mut(width);
        self.block_cache
            .borrow_mut()
            .insert(id, (width, olen, alen, st, buf.clone()));
        buf
    }

    /// Builds the combined visual buffer of all blocks at `width`.
    fn render_all_blocks(&mut self, width: usize) -> CellBuf {
        let w = width.max(1);
        let len = self.blocks.len();
        let mut rendered = Vec::with_capacity(len);
        for i in 0..len {
            rendered.push(self.cached_block_buf_mut(i, w));
        }
        let total_h: usize = rendered.iter().map(|b| b.height).sum();
        let mut combined = CellBuf::new(w, total_h);
        let mut y = 0i32;
        for blk in &rendered {
            combined.blit(blk, 0, y);
            y += blk.height as i32;
        }
        combined
    }
}

impl Widget for ShellWidget {
    fn measure(&self, c: Constraints) -> Size {
        let w = if c.max_w > 0 { c.max_w } else { 80 };
        let h_term = if c.max_h > 0 { c.max_h } else { 24 };
        if self.bottom_aligned {
            return Size { w, h: h_term };
        }
        let blocks_h: usize = self
            .blocks
            .iter()
            .map(|b| {
                if let Some((cw, co, ca, cs, buf)) = self.block_cache.borrow().get(&b.id) {
                    if *cw == w && *co == b.output.len() && *ca == b.anim_line.len() && *cs == b.status {
                        return buf.height;
                    }
                }
                b.render_buf(w).height
            })
            .sum();
        let unejected = blocks_h.saturating_sub(self.previously_ejected);
        let input_h = self
            .input
            .measure(Constraints {
                max_w: w,
                max_h: h_term.saturating_sub(1).max(1),
            })
            .h;
        let total = (unejected + input_h + RESERVED_FOOTER_ROWS).min(h_term);
        Size { w, h: total.max(2) }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let w = r.w.max(1) as usize;
        let h_term = r.h.max(1) as usize;

        let blocks_buf = self.render_all_blocks(w);
        let input_h = self
            .input
            .measure(Constraints {
                max_w: w,
                max_h: h_term.saturating_sub(RESERVED_FOOTER_ROWS).max(1),
            })
            .h
            .min(h_term.saturating_sub(RESERVED_FOOTER_ROWS).max(1));
        let chrome_h = (input_h + RESERVED_FOOTER_ROWS).min(h_term);
        let block_budget = h_term.saturating_sub(chrome_h);

        // Eject overflowing top rows into native terminal scrollback (unless bottom_aligned
        // behind dual panels, where older rows simply sit behind the panel HUD).
        if !self.bottom_aligned {
            let needed_eject = blocks_buf.height.saturating_sub(block_budget);
            if needed_eject > self.previously_ejected {
                let count = needed_eject - self.previously_ejected;
                let ejected = crate::ui::terminal::new_sub_buf(
                    &blocks_buf,
                    self.previously_ejected,
                    count,
                );
                let ansi = crate::ui::terminal::to_ansi(&ejected);
                ctx.host.write_scrollback(ansi);
                self.previously_ejected = needed_eject;
            }
        }

        let start_block_row = if self.bottom_aligned {
            blocks_buf.height.saturating_sub(block_budget)
        } else {
            self.previously_ejected.min(blocks_buf.height)
        };
        let visible_block_rows = (blocks_buf.height - start_block_row).min(block_budget);
        let occ_h = (visible_block_rows + chrome_h).min(h_term);
        if occ_h > self.peak_occupied_height {
            self.peak_occupied_height = occ_h;
        }

        let out_h = if self.bottom_aligned { h_term } else { occ_h };
        let top_offset = if self.bottom_aligned {
            h_term.saturating_sub(occ_h)
        } else {
            0
        };

        let mut buf = CellBuf::new(w, out_h);
        if visible_block_rows > 0 {
            let sub =
                crate::ui::terminal::new_sub_buf(&blocks_buf, start_block_row, visible_block_rows);
            buf.blit(&sub, 0, top_offset as i32);
        }

        let input_y = top_offset + visible_block_rows;
        let cursor = if self.running {
            crate::ui::terminal::CursorPos::default()
        } else {
            let input_ansi = self.input.render(
                Rect {
                    x: 0,
                    y: 0,
                    w: w as i32,
                    h: input_h as i32,
                },
                ctx,
            );
            ctx.composite_ansi(
                &mut buf,
                &mut self.compositor,
                Rect {
                    x: 0,
                    y: input_y as i32,
                    w: w as i32,
                    h: input_h as i32,
                },
                &input_ansi,
            )
        };

        let footer_y = input_y + input_h;
        if footer_y < out_h {
            if !self.completion_items.is_empty() {
                let normal_st = Style::new(Color(0x8A95A5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT);
                let sel_st = Style::new(Color(0x000040), Color(0xFFD700), CHAR_BOLD);
                let mut x = 1usize;
                let window_start = self.completion_idx.saturating_sub(3);
                for (i, cand) in self.completion_items.iter().enumerate().skip(window_start) {
                    let chip = format!(" {cand} ");
                    let cw = chip.chars().count();
                    if x + cw >= w {
                        break;
                    }
                    let st = if i == self.completion_idx { sel_st } else { normal_st };
                    buf.write_str(x, footer_y, &chip, st);
                    x += cw + 1;
                }
            } else if !self.footer_hint.is_empty() {
                let hint_style = Style::new(
                    Color(0x8A95A5),
                    Color(0),
                    CHAR_RESET_BACKGROUND_DEFAULT,
                );
                buf.write_str(0, footer_y, &self.footer_hint, hint_style);
            }
        }

        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::Key(ke) = ev {
            // Interactive completion menu navigation when open
            if !self.completion_items.is_empty() {
                match ke.code {
                    KeyCode::Esc => {
                        self.clear_completions();
                        return true;
                    }
                    KeyCode::Tab | KeyCode::Down | KeyCode::Right => {
                        self.completion_idx = (self.completion_idx + 1) % self.completion_items.len();
                        return true;
                    }
                    KeyCode::BackTab | KeyCode::Up | KeyCode::Left => {
                        let len = self.completion_items.len();
                        self.completion_idx = (self.completion_idx + len - 1) % len;
                        return true;
                    }
                    KeyCode::Enter => {
                        self.accept_completion();
                        return true;
                    }
                    _ => {
                        self.clear_completions();
                    }
                }
            }
            if ke.mods.ctrl && !ke.mods.alt {
                match ke.code {
                    KeyCode::Char('c') => {
                        self.pending_actions.push(ShellAction::Interrupt);
                        return true;
                    }
                    KeyCode::Char('b') if self.running => {
                        self.pending_actions.push(ShellAction::EjectBackground);
                        return true;
                    }
                    KeyCode::Char(' ') => {
                        self.pending_actions.push(ShellAction::RequestCompletion);
                        return true;
                    }
                    _ => {}
                }
            }
            if ke.code == KeyCode::Tab && !ke.mods.ctrl && !ke.mods.alt && !ke.mods.shift {
                self.pending_actions.push(ShellAction::RequestCompletion);
                return true;
            }
            if ke.code == KeyCode::Enter && !ke.mods.ctrl && !ke.mods.alt {
                let cur = self.input.value();
                if classify_input(&cur, self.disable_ai) == InputRoute::Incomplete {
                    let mut next = cur;
                    next.push('\n');
                    self.input.set_value(&next);
                    return true;
                }
            }
        }

        let consumed = self.input.handle_event(ev);
        if let Some(line) = self.input.take_submitted() {
            self.input.add_history(&line);
            self.input.reset();
            self.pending_actions.push(ShellAction::SubmitLine(line));
            return true;
        }
        consumed
    }
}
