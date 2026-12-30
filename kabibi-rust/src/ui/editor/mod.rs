//! Full-fidelity modular text, hex, and diff editor ported from Go `kabibi/ui/editor/`.

pub mod diff;
pub mod diff_render;
pub mod encoding;
pub mod grapheme;
pub mod hex;
pub mod input;
pub mod modals;
pub mod render;
pub mod search;

use crate::ui::editor::diff::{DiffResult, compute_diff};
use crate::ui::editor::encoding::{
    LineEnding, TextEncoding, decode_bytes, detect_encoding, encode_lines, looks_binary,
};
use crate::ui::editor::grapheme::{
    char_idx_for_visual_col, char_to_byte, next_grapheme_char_idx, prev_grapheme_char_idx,
    snap_char_idx_to_grapheme, visual_col_for_line,
};
use crate::ui::editor::modals::EditorModal;
use crate::ui::editor::render::render_editor_cellbuf;
use crate::ui::editor::search::{
    JumpTarget, SearchMatch, SearchOptions, find_all_matches, find_next_match, find_prev_match,
    replace_all_in_lines, scroll_top_with_find_margin,
};
use crate::ui::terminal::{CellBuf, CursorPos, Rect};
use crate::ui::widget::{Constraints, Event, RenderContext, Size, Widget, ansi_frame};

const MAX_UNDO_SNAPSHOTS: usize = 128;

/// Snapshot of editable text state for undo/redo.
#[derive(Clone, Debug)]
struct EditorSnapshot {
    lines: Vec<String>,
    cursor_row: usize,
    cursor_col: usize,
    dirty: bool,
}

/// Outcome returned by `Editor::handle_ui_event`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditorOutcome {
    Continue,
    Save,
    Close,
    SaveAndClose,
}

/// Full-featured text, hex, and diff editor widget.
pub struct Editor {
    pub path: String,
    pub standalone: bool,
    pub read_only: bool,
    pub ro_unlock_active: bool,
    pub ro_unlock_buf: String,

    pub lines: Vec<String>,
    pub raw_bytes: Vec<u8>,
    pub encoding: TextEncoding,
    pub line_ending: LineEnding,
    pub dirty: bool,
    pub wrap_mode: bool,

    pub cursor_row: usize,
    pub cursor_col: usize,
    pub pref_vcol: Option<usize>,
    pub scroll_row: usize,
    pub scroll_col: usize,
    pub selection: Option<((usize, usize), (usize, usize))>,
    pub clipboard: String,
    pub pending_clipboard_write: Option<String>,
    undo_stack: Vec<EditorSnapshot>,
    redo_stack: Vec<EditorSnapshot>,

    // Search & instant search
    pub search_query: String,
    pub search_opts: SearchOptions,
    pub search_matches: Vec<SearchMatch>,
    pub instant_search_active: bool,
    pub instant_search_origin: (usize, usize),

    // Hex mode
    pub hex_mode: bool,
    pub hex_read_only: bool,
    pub hex_cursor: usize,
    pub hex_scroll_row: usize,
    pub hex_ascii_focus: bool,
    pub hex_nibble_high: bool,
    pub hex_sel: Option<(usize, usize)>,
    pub last_hex_bpr: usize,

    // Diff mode
    pub diff_mode: bool,
    pub diff_base_lines: Vec<String>,
    pub diff_left_label: String,
    pub diff_right_label: String,
    pub diff_sbs_override: Option<bool>,
    pub diff_scroll_row: usize,
    pub diff_result: DiffResult,

    pub modal: EditorModal,
    pub status_msg: String,
    pub last_width: usize,
    pub last_height: usize,
}

impl Editor {
    /// Opens a file asynchronously, detecting encoding, CRLF, and binary content.
    pub async fn open(path: String, standalone: bool) -> Self {
        let mut ed = Self::empty(path.clone(), standalone, false);
        match std::fs::read(&path).await {
            Ok(raw) => ed.load_raw_bytes(raw),
            Err(_) => {
                ed.status_msg = format!("New file {path}");
            }
        }
        ed
    }

    /// Opens an existing file in read-only mode (can be unlocked by typing `edit`).
    pub async fn open_read_only(path: String, standalone: bool) -> Self {
        let mut ed = Self::open(path, standalone).await;
        ed.read_only = true;
        ed
    }

    /// Opens in-memory content in read-only mode (used by Git Snapshot / Commit diff views).
    pub fn open_read_only_content(title: String, raw: Vec<u8>) -> Self {
        let mut ed = Self::empty(title, false, true);
        ed.load_raw_bytes(raw);
        ed
    }

    fn empty(path: String, standalone: bool, read_only: bool) -> Self {
        Self {
            path,
            standalone,
            read_only,
            ro_unlock_active: false,
            ro_unlock_buf: String::new(),
            lines: vec![String::new()],
            raw_bytes: Vec::new(),
            encoding: TextEncoding::Utf8,
            line_ending: LineEnding::Lf,
            dirty: false,
            wrap_mode: true,
            cursor_row: 0,
            cursor_col: 0,
            pref_vcol: None,
            scroll_row: 0,
            scroll_col: 0,
            selection: None,
            clipboard: String::new(),
            pending_clipboard_write: None,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
            search_query: String::new(),
            search_opts: SearchOptions::default(),
            search_matches: Vec::new(),
            instant_search_active: false,
            instant_search_origin: (0, 0),
            hex_mode: false,
            hex_read_only: false,
            hex_cursor: 0,
            hex_scroll_row: 0,
            hex_ascii_focus: false,
            hex_nibble_high: true,
            hex_sel: None,
            last_hex_bpr: 16,
            diff_mode: false,
            diff_base_lines: vec![String::new()],
            diff_left_label: String::from("Original"),
            diff_right_label: String::from("Modified"),
            diff_sbs_override: None,
            diff_scroll_row: 0,
            diff_result: DiffResult::default(),
            modal: EditorModal::None,
            status_msg: String::new(),
            last_width: 80,
            last_height: 24,
        }
    }

    fn load_raw_bytes(&mut self, raw: Vec<u8>) {
        let binary = looks_binary(&raw);
        let enc = detect_encoding(&raw);
        let (lines, le) = decode_bytes(&raw, enc);
        self.raw_bytes = raw;
        self.encoding = enc;
        self.line_ending = le;
        self.diff_base_lines = lines.clone();
        self.lines = lines;
        if binary {
            self.read_only = true;
            self.hex_read_only = true;
            self.hex_mode = true;
            self.status_msg = String::from("Binary file opened in read-only hex mode");
        }
        self.recompute_diff();
    }

    /// Sets an explicit diff base (e.g. parent commit file contents) and labels.
    pub fn set_diff_sides(
        &mut self,
        base_lines: Vec<String>,
        left_label: impl Into<String>,
        right_label: impl Into<String>,
    ) {
        self.diff_base_lines = base_lines;
        self.diff_left_label = left_label.into();
        self.diff_right_label = right_label.into();
        self.recompute_diff();
    }

    /// Saves the current buffer asynchronously, preserving encoding and CRLF/LF.
    pub async fn save(&mut self) {
        if self.path.is_empty() {
            self.status_msg = String::from("Cannot save: no file path");
            return;
        }
        if !self.hex_mode {
            self.sync_raw_bytes_from_lines();
        }
        match std::fs::write(&self.path, &self.raw_bytes).await {
            Ok(()) => {
                self.dirty = false;
                self.diff_base_lines = self.lines.clone();
                self.recompute_diff();
                self.status_msg = format!("Saved {}", self.path);
            }
            Err(e) => {
                self.status_msg = format!("Save failed: {e}");
            }
        }
    }

    pub fn language_label(&self) -> &'static str {
        let lower = self.path.to_lowercase();
        if lower.ends_with(".rs") {
            "Rust"
        } else if lower.ends_with(".go") {
            "Go"
        } else if lower.ends_with(".zig") {
            "Zig"
        } else if lower.ends_with(".js") || lower.ends_with(".mjs") || lower.ends_with(".jsx") {
            "JS"
        } else if lower.ends_with(".ts") || lower.ends_with(".tsx") {
            "TS"
        } else if lower.ends_with(".py") {
            "Python"
        } else if lower.ends_with(".sh") || lower.ends_with(".bash") || lower.ends_with(".zsh") {
            "Shell"
        } else if lower.ends_with(".toml") {
            "TOML"
        } else if lower.ends_with(".yaml") || lower.ends_with(".yml") {
            "YAML"
        } else if lower.ends_with(".json") {
            "JSON"
        } else if lower.ends_with(".md") {
            "Markdown"
        } else {
            "Text"
        }
    }

    pub fn current_line(&self) -> &str {
        self.lines
            .get(self.cursor_row)
            .map(|s| s.as_str())
            .unwrap_or("")
    }

    pub fn cursor_offsets(&self) -> (usize, usize) {
        let mut char_off = 0usize;
        let mut byte_off = 0usize;
        let nl_bytes = self.line_ending.as_str().len();
        for (i, line) in self.lines.iter().enumerate() {
            if i == self.cursor_row {
                let c = self.cursor_col.min(line.chars().count());
                char_off += c;
                byte_off += char_to_byte(line, c);
                break;
            }
            char_off += line.chars().count() + 1;
            byte_off += line.len() + nl_bytes;
        }
        (char_off, byte_off)
    }

    pub fn normalized_selection(&self) -> Option<((usize, usize), (usize, usize))> {
        let (a, b) = self.selection?;
        if a == b {
            return None;
        }
        if a <= b {
            Some((a, b))
        } else {
            Some((b, a))
        }
    }

    pub fn ensure_writable(&mut self) -> bool {
        let locked = if self.hex_mode {
            self.read_only || self.hex_read_only
        } else {
            self.read_only
        };
        if !locked {
            return true;
        }
        self.ro_unlock_active = true;
        self.ro_unlock_buf.clear();
        false
    }

    pub fn sync_raw_bytes_from_lines(&mut self) {
        self.raw_bytes = encode_lines(&self.lines, self.line_ending, self.encoding);
    }

    pub fn sync_lines_from_raw_bytes(&mut self) {
        let (lines, le) = decode_bytes(&self.raw_bytes, self.encoding);
        self.lines = lines;
        self.line_ending = le;
        if self.cursor_row >= self.lines.len() {
            self.cursor_row = self.lines.len().saturating_sub(1);
        }
        let max_c = self.current_line().chars().count();
        self.cursor_col = self.cursor_col.min(max_c);
        self.recompute_diff();
    }

    pub fn recompute_diff(&mut self) {
        self.diff_result = compute_diff(&self.diff_base_lines, &self.lines);
    }

    pub fn effective_diff_sbs(&self, width: usize) -> bool {
        self.diff_sbs_override.unwrap_or(width >= 100)
    }

    pub fn toggle_hex_mode(&mut self) {
        if !self.hex_mode {
            self.sync_raw_bytes_from_lines();
            let (_, byte_off) = self.cursor_offsets();
            self.hex_cursor = byte_off.min(self.raw_bytes.len().saturating_sub(1));
            self.hex_mode = true;
            self.diff_mode = false;
            self.ensure_hex_cursor_visible();
        } else {
            self.hex_mode = false;
        }
    }

    pub fn toggle_diff_mode(&mut self) {
        self.diff_mode = !self.diff_mode;
        if self.diff_mode {
            self.hex_mode = false;
            self.recompute_diff();
            self.diff_scroll_row = 0;
        }
    }

    pub fn jump_diff_hunk(&mut self, forward: bool) {
        let hunks = if self.effective_diff_sbs(self.last_width) {
            &self.diff_result.hunks_sbs
        } else {
            &self.diff_result.hunks_uni
        };
        if hunks.is_empty() {
            return;
        }
        if forward {
            if let Some(&next) = hunks.iter().find(|&&h| h > self.diff_scroll_row) {
                self.diff_scroll_row = next;
            } else {
                self.diff_scroll_row = hunks[0];
            }
        } else if let Some(&prev) = hunks.iter().rev().find(|&&h| h < self.diff_scroll_row) {
            self.diff_scroll_row = prev;
        } else {
            self.diff_scroll_row = *hunks.last().unwrap_or(&0);
        }
    }

    pub fn ensure_hex_cursor_visible(&mut self) {
        let bpr = self.last_hex_bpr.max(8);
        let row = self.hex_cursor / bpr;
        let body_h = self.last_height.saturating_sub(2).max(1);
        if row < self.hex_scroll_row {
            self.hex_scroll_row = row;
        } else if row >= self.hex_scroll_row + body_h {
            self.hex_scroll_row = row + 1 - body_h;
        }
    }

    pub fn open_find_replace_modal(&mut self, replace_mode: bool) {
        let prefill = if let Some(((sr, _), (er, _))) = self.normalized_selection() {
            if sr == er {
                let sel = self.selected_text();
                if !sel.is_empty() { sel } else { self.search_query.clone() }
            } else {
                self.search_query.clone()
            }
        } else {
            self.search_query.clone()
        };
        self.modal = EditorModal::FindReplace {
            replace_mode,
            focus_field: 0,
            find_buf: prefill,
            replace_buf: String::new(),
            case_sensitive: self.search_opts.case_sensitive,
            whole_word: self.search_opts.whole_word,
        };
    }

    pub fn open_encoding_modal(&mut self) {
        let idx = TextEncoding::ALL
            .iter()
            .position(|&e| e == self.encoding)
            .unwrap_or(0);
        self.modal = EditorModal::Encoding {
            selected: idx,
            save_as: false,
        };
    }

    pub fn refresh_search_matches(&mut self) {
        self.search_matches = find_all_matches(&self.lines, &self.search_query, self.search_opts);
    }

    pub fn find_next(&mut self, inclusive: bool) {
        if self.search_query.is_empty() {
            return;
        }
        if self.search_matches.is_empty() {
            self.refresh_search_matches();
        }
        if let Some(m) = find_next_match(&self.search_matches, self.cursor_row, self.cursor_col, inclusive) {
            self.cursor_row = m.row;
            self.cursor_col = m.start_char;
            self.scroll_row = scroll_top_with_find_margin(
                m.row,
                self.last_height.saturating_sub(2).max(1),
                self.scroll_row,
            );
            let idx = self
                .search_matches
                .iter()
                .position(|x| x.row == m.row && x.start_char == m.start_char)
                .map(|i| i + 1)
                .unwrap_or(1);
            self.status_msg = format!(
                "Match {}/{} for '{}'",
                idx,
                self.search_matches.len(),
                self.search_query
            );
        } else {
            self.status_msg = format!("Not found: {}", self.search_query);
        }
    }

    pub fn find_prev(&mut self) {
        if self.search_query.is_empty() {
            return;
        }
        if self.search_matches.is_empty() {
            self.refresh_search_matches();
        }
        if let Some(m) = find_prev_match(&self.search_matches, self.cursor_row, self.cursor_col) {
            self.cursor_row = m.row;
            self.cursor_col = m.start_char;
            self.scroll_row = scroll_top_with_find_margin(
                m.row,
                self.last_height.saturating_sub(2).max(1),
                self.scroll_row,
            );
            let idx = self
                .search_matches
                .iter()
                .position(|x| x.row == m.row && x.start_char == m.start_char)
                .map(|i| i + 1)
                .unwrap_or(1);
            self.status_msg = format!(
                "Match {}/{} for '{}'",
                idx,
                self.search_matches.len(),
                self.search_query
            );
        } else {
            self.status_msg = format!("Not found: {}", self.search_query);
        }
    }

    pub fn replace_current(&mut self, replacement: &str) {
        self.refresh_search_matches();
        if let Some(m) = find_next_match(&self.search_matches, self.cursor_row, self.cursor_col, true) {
            self.push_undo_snapshot();
            if let Some(line) = self.lines.get_mut(m.row) {
                let b0 = char_to_byte(line, m.start_char);
                let b1 = char_to_byte(line, m.end_char);
                line.replace_range(b0..b1, replacement);
                self.cursor_row = m.row;
                self.cursor_col = m.start_char + replacement.chars().count();
                self.dirty = true;
                self.sync_raw_bytes_from_lines();
                self.recompute_diff();
                self.refresh_search_matches();
                self.status_msg = String::from("Replaced 1 occurrence");
            }
        }
    }

    pub fn replace_all(&mut self, replacement: &str) {
        let snap = EditorSnapshot {
            lines: self.lines.clone(),
            cursor_row: self.cursor_row,
            cursor_col: self.cursor_col,
            dirty: self.dirty,
        };
        let count = replace_all_in_lines(
            &mut self.lines,
            &self.search_query,
            replacement,
            self.search_opts,
        );
        if count > 0 {
            if self.undo_stack.len() >= MAX_UNDO_SNAPSHOTS {
                self.undo_stack.remove(0);
            }
            self.undo_stack.push(snap);
            self.redo_stack.clear();
            self.dirty = true;
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
            self.refresh_search_matches();
        }
        self.status_msg = format!("Replaced {count} occurrence(s)");
    }

    pub fn jump_to(&mut self, target: JumpTarget) {
        match target {
            JumpTarget::LineCol { line, col } => {
                let row = line.saturating_sub(1).min(self.lines.len().saturating_sub(1));
                let c = col
                    .unwrap_or(1)
                    .saturating_sub(1)
                    .min(self.lines[row].chars().count());
                self.cursor_row = row;
                self.cursor_col = snap_char_idx_to_grapheme(&self.lines[row], c);
                self.scroll_row = scroll_top_with_find_margin(
                    row,
                    self.last_height.saturating_sub(2).max(1),
                    self.scroll_row,
                );
            }
            JumpTarget::CharOffset(mut rem) => {
                for (r, line) in self.lines.iter().enumerate() {
                    let lc = line.chars().count();
                    if rem <= lc {
                        self.cursor_row = r;
                        self.cursor_col = snap_char_idx_to_grapheme(line, rem);
                        return;
                    }
                    rem = rem.saturating_sub(lc + 1);
                }
                self.move_to_doc_end(false);
            }
            JumpTarget::ByteOffset(off) => {
                if self.hex_mode {
                    self.hex_cursor = off.min(self.raw_bytes.len().saturating_sub(1));
                    self.ensure_hex_cursor_visible();
                } else {
                    let nl = self.line_ending.as_str().len();
                    let mut rem = off;
                    for (r, line) in self.lines.iter().enumerate() {
                        if rem <= line.len() {
                            let mut col = 0usize;
                            for (ci, (bi, _)) in line.char_indices().enumerate() {
                                if bi >= rem {
                                    col = ci;
                                    break;
                                }
                                col = ci + 1;
                            }
                            self.cursor_row = r;
                            self.cursor_col = snap_char_idx_to_grapheme(line, col);
                            return;
                        }
                        rem = rem.saturating_sub(line.len() + nl);
                    }
                    self.move_to_doc_end(false);
                }
            }
        }
    }

    // --- Selection & cursor movement ---

    fn update_selection(&mut self, shift: bool, prev: (usize, usize)) {
        if shift {
            let anchor = self.selection.map(|(a, _)| a).unwrap_or(prev);
            self.selection = Some((anchor, (self.cursor_row, self.cursor_col)));
        } else {
            self.selection = None;
        }
    }

    pub fn move_left(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        if self.cursor_col > 0 {
            self.cursor_col = prev_grapheme_char_idx(self.current_line(), self.cursor_col);
        } else if self.cursor_row > 0 {
            self.cursor_row -= 1;
            self.cursor_col = self.current_line().chars().count();
        }
        self.update_selection(shift, prev);
    }

    pub fn move_right(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        let len = self.current_line().chars().count();
        if self.cursor_col < len {
            self.cursor_col = next_grapheme_char_idx(self.current_line(), self.cursor_col);
        } else if self.cursor_row + 1 < self.lines.len() {
            self.cursor_row += 1;
            self.cursor_col = 0;
        }
        self.update_selection(shift, prev);
    }

    pub fn move_up(&mut self, shift: bool) {
        self.move_vertical(-1, shift);
    }

    pub fn move_down(&mut self, shift: bool) {
        self.move_vertical(1, shift);
    }

    pub fn move_vertical(&mut self, delta: isize, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        if self.wrap_mode && delta.abs() == 1 {
            let gutter_w = self.lines.len().max(1).to_string().len().max(2) + 2;
            let text_w = self.last_width.saturating_sub(gutter_w + 1).max(8);
            let cur_vcol = visual_col_for_line(self.current_line(), self.cursor_col);
            let cur_sub = cur_vcol / text_w;
            let total_vcol = visual_col_for_line(self.current_line(), self.current_line().chars().count());
            let total_subs = (total_vcol / text_w) + 1;
            let col_in_sub = self.pref_vcol.unwrap_or(cur_vcol % text_w) % text_w;
            self.pref_vcol = Some(col_in_sub);
            if delta > 0 && cur_sub + 1 < total_subs {
                let target_v = (cur_sub + 1) * text_w + col_in_sub;
                self.cursor_col = char_idx_for_visual_col(self.current_line(), target_v);
                self.update_selection(shift, prev);
                return;
            }
            if delta < 0 && cur_sub > 0 {
                let target_v = (cur_sub - 1) * text_w + col_in_sub;
                self.cursor_col = char_idx_for_visual_col(self.current_line(), target_v);
                self.update_selection(shift, prev);
                return;
            }
            let new_row = (self.cursor_row as isize + delta)
                .clamp(0, self.lines.len().saturating_sub(1) as isize) as usize;
            self.cursor_row = new_row;
            if delta < 0 {
                let next_total = visual_col_for_line(&self.lines[new_row], self.lines[new_row].chars().count());
                let last_sub = next_total / text_w;
                self.cursor_col = char_idx_for_visual_col(&self.lines[new_row], last_sub * text_w + col_in_sub);
            } else {
                self.cursor_col = char_idx_for_visual_col(&self.lines[new_row], col_in_sub);
            }
            self.update_selection(shift, prev);
            return;
        }
        let target_vcol = self
            .pref_vcol
            .unwrap_or_else(|| visual_col_for_line(self.current_line(), self.cursor_col));
        self.pref_vcol = Some(target_vcol);
        let new_row = (self.cursor_row as isize + delta)
            .clamp(0, self.lines.len().saturating_sub(1) as isize) as usize;
        self.cursor_row = new_row;
        self.cursor_col = char_idx_for_visual_col(&self.lines[new_row], target_vcol);
        self.update_selection(shift, prev);
    }

    pub fn move_to_line_start(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        self.cursor_col = 0;
        self.update_selection(shift, prev);
    }

    pub fn move_to_line_end(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        self.cursor_col = self.current_line().chars().count();
        self.update_selection(shift, prev);
    }

    pub fn move_to_doc_start(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.update_selection(shift, prev);
    }

    pub fn move_to_doc_end(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        self.cursor_row = self.lines.len().saturating_sub(1);
        self.cursor_col = self.current_line().chars().count();
        self.update_selection(shift, prev);
    }

    pub fn move_word_left(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        let chars: Vec<char> = self.current_line().chars().collect();
        if self.cursor_col == 0 {
            if self.cursor_row > 0 {
                self.cursor_row -= 1;
                self.cursor_col = self.current_line().chars().count();
            }
        } else {
            let mut i = self.cursor_col;
            while i > 0 && !is_word_ch(chars[i - 1]) {
                i -= 1;
            }
            while i > 0 && is_word_ch(chars[i - 1]) {
                i -= 1;
            }
            self.cursor_col = i;
        }
        self.update_selection(shift, prev);
    }

    pub fn move_word_right(&mut self, shift: bool) {
        let prev = (self.cursor_row, self.cursor_col);
        self.pref_vcol = None;
        let chars: Vec<char> = self.current_line().chars().collect();
        if self.cursor_col >= chars.len() {
            if self.cursor_row + 1 < self.lines.len() {
                self.cursor_row += 1;
                self.cursor_col = 0;
            }
        } else {
            let mut i = self.cursor_col;
            while i < chars.len() && is_word_ch(chars[i]) {
                i += 1;
            }
            while i < chars.len() && !is_word_ch(chars[i]) {
                i += 1;
            }
            self.cursor_col = i;
        }
        self.update_selection(shift, prev);
    }

    // --- Editing & clipboard ---

    fn delete_selection_inner(&mut self) -> bool {
        let Some(((sr, sc), (er, ec))) = self.normalized_selection() else {
            return false;
        };
        if sr == er {
            let line = &mut self.lines[sr];
            let b0 = char_to_byte(line, sc);
            let b1 = char_to_byte(line, ec);
            line.replace_range(b0..b1, "");
        } else {
            let head = {
                let l = &self.lines[sr];
                l[..char_to_byte(l, sc)].to_string()
            };
            let tail = {
                let l = &self.lines[er];
                l[char_to_byte(l, ec)..].to_string()
            };
            self.lines[sr] = format!("{head}{tail}");
            self.lines.drain(sr + 1..=er);
        }
        self.cursor_row = sr;
        self.cursor_col = sc;
        self.selection = None;
        self.dirty = true;
        true
    }

    pub fn selected_text(&self) -> String {
        let Some(((sr, sc), (er, ec))) = self.normalized_selection() else {
            return String::new();
        };
        if sr == er {
            let l = &self.lines[sr];
            let b0 = char_to_byte(l, sc);
            let b1 = char_to_byte(l, ec);
            return l[b0..b1].to_string();
        }
        let mut out = String::new();
        let first = &self.lines[sr];
        out.push_str(&first[char_to_byte(first, sc)..]);
        for r in sr + 1..er {
            out.push('\n');
            out.push_str(&self.lines[r]);
        }
        out.push('\n');
        let last = &self.lines[er];
        out.push_str(&last[..char_to_byte(last, ec)]);
        out
    }

    pub fn push_undo_snapshot(&mut self) {
        if self.undo_stack.len() >= MAX_UNDO_SNAPSHOTS {
            self.undo_stack.remove(0);
        }
        self.undo_stack.push(EditorSnapshot {
            lines: self.lines.clone(),
            cursor_row: self.cursor_row,
            cursor_col: self.cursor_col,
            dirty: self.dirty,
        });
        self.redo_stack.clear();
    }

    pub fn undo(&mut self) -> bool {
        let Some(snap) = self.undo_stack.pop() else {
            return false;
        };
        self.redo_stack.push(EditorSnapshot {
            lines: self.lines.clone(),
            cursor_row: self.cursor_row,
            cursor_col: self.cursor_col,
            dirty: self.dirty,
        });
        self.lines = snap.lines;
        self.cursor_row = snap.cursor_row;
        self.cursor_col = snap.cursor_col;
        self.dirty = snap.dirty;
        self.selection = None;
        self.pref_vcol = None;
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
        self.status_msg = String::from("Undo");
        true
    }

    pub fn redo(&mut self) -> bool {
        let Some(snap) = self.redo_stack.pop() else {
            return false;
        };
        self.undo_stack.push(EditorSnapshot {
            lines: self.lines.clone(),
            cursor_row: self.cursor_row,
            cursor_col: self.cursor_col,
            dirty: self.dirty,
        });
        self.lines = snap.lines;
        self.cursor_row = snap.cursor_row;
        self.cursor_col = snap.cursor_col;
        self.dirty = snap.dirty;
        self.selection = None;
        self.pref_vcol = None;
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
        self.status_msg = String::from("Redo");
        true
    }

    pub fn take_pending_clipboard_write(&mut self) -> Option<String> {
        self.pending_clipboard_write.take()
    }

    pub fn copy_selection(&mut self) {
        let s = self.selected_text();
        if !s.is_empty() {
            self.clipboard = s.clone();
            self.pending_clipboard_write = Some(s);
            self.status_msg = String::from("Copied selection");
        }
    }

    pub fn cut_selection(&mut self) {
        let s = self.selected_text();
        if !s.is_empty() {
            self.push_undo_snapshot();
            self.clipboard = s.clone();
            self.pending_clipboard_write = Some(s);
            self.delete_selection_inner();
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
            self.status_msg = String::from("Cut selection");
        }
    }

    pub fn copy_hex_selection(&mut self) {
        if let Some((a, b)) = self.hex_sel {
            let (s, e) = if a <= b { (a, b) } else { (b, a) };
            let end = (e + 1).min(self.raw_bytes.len());
            if s < end {
                let text = if self.hex_ascii_focus {
                    String::from_utf8_lossy(&self.raw_bytes[s..end]).into_owned()
                } else {
                    self.raw_bytes[s..end]
                        .iter()
                        .map(|byte| format!("{byte:02X}"))
                        .collect::<Vec<_>>()
                        .join(" ")
                };
                self.clipboard = text.clone();
                self.pending_clipboard_write = Some(text);
                self.status_msg = format!(
                    "Copied {} {} byte(s)",
                    end - s,
                    if self.hex_ascii_focus { "ASCII" } else { "hex" }
                );
            }
        }
    }

    pub fn insert_text(&mut self, text: &str) {
        self.push_undo_snapshot();
        self.delete_selection_inner();
        let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
        let parts: Vec<&str> = normalized.split('\n').collect();
        if parts.len() == 1 {
            let line = &mut self.lines[self.cursor_row];
            let b = char_to_byte(line, self.cursor_col);
            line.insert_str(b, parts[0]);
            self.cursor_col += parts[0].chars().count();
        } else {
            let (head, tail) = {
                let l = &self.lines[self.cursor_row];
                let b = char_to_byte(l, self.cursor_col);
                (l[..b].to_string(), l[b..].to_string())
            };
            self.lines[self.cursor_row] = format!("{head}{}", parts[0]);
            let last_idx = parts.len() - 1;
            for (k, &mid) in parts[1..last_idx].iter().enumerate() {
                self.lines.insert(self.cursor_row + 1 + k, mid.to_string());
            }
            let end_row = self.cursor_row + last_idx;
            self.lines
                .insert(end_row, format!("{}{tail}", parts[last_idx]));
            self.cursor_row = end_row;
            self.cursor_col = parts[last_idx].chars().count();
        }
        self.pref_vcol = None;
        self.dirty = true;
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
    }

    pub fn insert_newline(&mut self) {
        self.insert_text("\n");
    }

    pub fn backspace(&mut self) {
        self.push_undo_snapshot();
        if self.delete_selection_inner() {
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
            return;
        }
        if self.cursor_col > 0 {
            let prev_c = prev_grapheme_char_idx(self.current_line(), self.cursor_col);
            let line = &mut self.lines[self.cursor_row];
            let b0 = char_to_byte(line, prev_c);
            let b1 = char_to_byte(line, self.cursor_col);
            line.replace_range(b0..b1, "");
            self.cursor_col = prev_c;
            self.dirty = true;
        } else if self.cursor_row > 0 {
            let cur = self.lines.remove(self.cursor_row);
            self.cursor_row -= 1;
            self.cursor_col = self.lines[self.cursor_row].chars().count();
            self.lines[self.cursor_row].push_str(&cur);
            self.dirty = true;
        }
        self.pref_vcol = None;
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
    }

    pub fn delete_forward(&mut self) {
        self.push_undo_snapshot();
        if self.delete_selection_inner() {
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
            return;
        }
        let len = self.current_line().chars().count();
        if self.cursor_col < len {
            let next_c = next_grapheme_char_idx(self.current_line(), self.cursor_col);
            let line = &mut self.lines[self.cursor_row];
            let b0 = char_to_byte(line, self.cursor_col);
            let b1 = char_to_byte(line, next_c);
            line.replace_range(b0..b1, "");
            self.dirty = true;
        } else if self.cursor_row + 1 < self.lines.len() {
            let next = self.lines.remove(self.cursor_row + 1);
            self.lines[self.cursor_row].push_str(&next);
            self.dirty = true;
        }
        self.pref_vcol = None;
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
    }

    pub fn delete_word_backward(&mut self) {
        self.push_undo_snapshot();
        let start = (self.cursor_row, self.cursor_col);
        self.move_word_left(false);
        self.selection = Some(((self.cursor_row, self.cursor_col), start));
        self.delete_selection_inner();
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
    }

    pub fn delete_word_forward(&mut self) {
        self.push_undo_snapshot();
        let start = (self.cursor_row, self.cursor_col);
        self.move_word_right(false);
        self.selection = Some((start, (self.cursor_row, self.cursor_col)));
        self.delete_selection_inner();
        self.sync_raw_bytes_from_lines();
        self.recompute_diff();
    }

    pub fn kill_to_line_start(&mut self) {
        if self.cursor_col > 0 {
            self.push_undo_snapshot();
            let line = &mut self.lines[self.cursor_row];
            let b = char_to_byte(line, self.cursor_col);
            let killed = line[..b].to_string();
            self.clipboard = killed.clone();
            self.pending_clipboard_write = Some(killed);
            line.replace_range(..b, "");
            self.cursor_col = 0;
            self.dirty = true;
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
        }
    }

    pub fn kill_to_line_end(&mut self) {
        let line = &mut self.lines[self.cursor_row];
        let b = char_to_byte(line, self.cursor_col);
        if b < line.len() {
            let killed = line[b..].to_string();
            self.push_undo_snapshot();
            let line = &mut self.lines[self.cursor_row];
            self.clipboard = killed.clone();
            self.pending_clipboard_write = Some(killed);
            line.truncate(b);
            self.dirty = true;
            self.sync_raw_bytes_from_lines();
            self.recompute_diff();
        }
    }

    /// Renders into a `CellBuf` + `CursorPos`.
    pub fn render_cellbuf(&mut self, width: usize, height: usize) -> (CellBuf, CursorPos) {
        render_editor_cellbuf(self, width, height)
    }

    /// Dispatches a `ui::Event` and returns `EditorOutcome`.
    pub fn handle_ui_event(&mut self, ev: &Event) -> EditorOutcome {
        input::handle_editor_event(self, ev)
    }
}

fn is_word_ch(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

impl Widget for Editor {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: if c.max_w > 0 { c.max_w } else { 80 },
            h: if c.max_h > 0 { c.max_h } else { 24 },
        }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let w = r.w.max(1) as usize;
        let h = r.h.max(1) as usize;
        let (buf, cursor) = self.render_cellbuf(w, h);
        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        let _ = self.handle_ui_event(ev);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ui::editor::search::parse_jump_target;
    use crate::ui::widget::{KeyCode, KeyEvent, KeyMod};

    fn buf_to_text(buf: &CellBuf) -> String {
        let mut out = String::new();
        for y in 0..buf.height {
            for x in 0..buf.width {
                out.push_str(&buf.get(x as i32, y as i32).grapheme);
            }
            out.push('\n');
        }
        out
    }

    #[test]
    fn test_editor_syntax_highlighting_and_header() {
        let mut ed = Editor::open_read_only_content(
            String::from("demo.rs"),
            b"pub fn main() {\n    let x = 42; // hello\n}\n".to_vec(),
        );
        let (buf, _) = ed.render_cellbuf(80, 12);
        let text = buf_to_text(&buf);
        assert!(text.contains("demo.rs"));
        assert!(text.contains("RO"));
        assert!(text.contains("Rust"));
        assert!(text.contains("pub fn main()"));
    }

    #[test]
    fn test_editor_hex_mode_render_and_ro_unlock() {
        let mut ed = Editor::open_read_only_content(
            String::from("bin.dat"),
            vec![0x7F, b'E', b'L', b'F', 0x00, 0x01, 0x41, 0x42],
        );
        assert!(ed.hex_mode);
        assert!(ed.read_only);
        let (buf, _) = ed.render_cellbuf(80, 10);
        let text = buf_to_text(&buf);
        assert!(text.contains("00000000:"));
        assert!(text.contains("7F 45 4C 46"));

        // Attempting to type triggers RO unlock prompt
        ed.handle_ui_event(&Event::Key(KeyEvent::char('f')));
        assert!(ed.ro_unlock_active);
        for ch in "edit".chars() {
            ed.handle_ui_event(&Event::Key(KeyEvent::char(ch)));
        }
        ed.handle_ui_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
        assert!(!ed.read_only);
        assert!(!ed.ro_unlock_active);
    }

    #[test]
    fn test_editor_myers_diff_and_sbs_toggle() {
        let mut ed = Editor::open_read_only_content(
            String::from("sample.rs"),
            b"line1\nline2_mod\nline3\nline4_added".to_vec(),
        );
        ed.set_diff_sides(
            vec!["line1".into(), "line2".into(), "line3".into()],
            "HEAD",
            "Working Tree",
        );
        assert_eq!(ed.diff_result.added, 2);
        assert_eq!(ed.diff_result.deleted, 1);

        ed.handle_ui_event(&Event::Key(KeyEvent::special(KeyCode::F(6))));
        assert!(ed.diff_mode);
        let (buf_sbs, _) = ed.render_cellbuf(110, 12);
        let text_sbs = buf_to_text(&buf_sbs);
        assert!(text_sbs.contains("- HEAD"));
        assert!(text_sbs.contains("+ Working Tree"));
        assert!(text_sbs.contains("SBS"));

        // Alt+S toggles to Unified
        ed.handle_ui_event(&Event::Key(KeyEvent::alt('s')));
        let (buf_uni, _) = ed.render_cellbuf(110, 12);
        let text_uni = buf_to_text(&buf_uni);
        assert!(text_uni.contains("HEAD ↔ Working Tree"));
        assert!(text_uni.contains("UNI"));
    }

    #[test]
    fn test_editor_replace_all_goto_and_selection() {
        let mut ed = Editor::empty(String::from("notes.txt"), false, false);
        ed.load_raw_bytes(b"foo bar foo\r\nsecond line\r\nthird foo\r\n".to_vec());
        assert_eq!(ed.line_ending, LineEnding::CrLf);

        // Replace all `foo` -> `baz`, then verify Ctrl+Z undoes it and Ctrl+Y redoes it
        ed.search_query = String::from("foo");
        ed.replace_all("baz");
        assert_eq!(ed.lines[0], "baz bar baz");
        assert_eq!(ed.lines[2], "third baz");
        assert!(ed.dirty);
        ed.handle_ui_event(&Event::Key(KeyEvent::ctrl('z')));
        assert_eq!(ed.lines[0], "foo bar foo");
        assert_eq!(ed.lines[2], "third foo");
        ed.handle_ui_event(&Event::Key(KeyEvent::ctrl('y')));
        assert_eq!(ed.lines[0], "baz bar baz");
        assert_eq!(ed.lines[2], "third baz");

        // Go-To `2:4`
        ed.jump_to(parse_jump_target("2:4").unwrap());
        assert_eq!((ed.cursor_row, ed.cursor_col), (1, 3));

        // Shift+Right selection + Ctrl+C copy (and OSC-52 pending write)
        ed.handle_ui_event(&Event::Key(KeyEvent::with_mods(
            KeyCode::Right,
            KeyMod::SHIFT,
        )));
        ed.handle_ui_event(&Event::Key(KeyEvent::with_mods(
            KeyCode::Right,
            KeyMod::SHIFT,
        )));
        ed.handle_ui_event(&Event::Key(KeyEvent::ctrl('c')));
        assert_eq!(ed.clipboard, "on");
        assert_eq!(ed.take_pending_clipboard_write(), Some(String::from("on")));

        // Undo/Redo via Ctrl+Z / Ctrl+Y
        ed.insert_text("XYZ");
        assert!(ed.lines[1].contains("XYZ"));
        ed.handle_ui_event(&Event::Key(KeyEvent::ctrl('z')));
        assert!(!ed.lines[1].contains("XYZ"));
        ed.handle_ui_event(&Event::Key(KeyEvent::ctrl('y')));
        assert!(ed.lines[1].contains("XYZ"));
    }
}
