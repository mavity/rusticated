//! Full-screen Text, Hex, and Unified Diff editor implementing `ui::Widget`,
//! aligned with Go `kabibi/ui/editor/`.

use crate::ui;
use crate::ui::dialog::{COLOR_DLG_BG, COLOR_DLG_BORDER, COLOR_DLG_TEXT, apply_dialog_shadow};
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, Terminal, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::{Button, ButtonRow, TextInput};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditorOutcome {
    Continue,
    Close,
    SaveAndClose,
}

pub enum EditorPrompt {
    None,
    Find {
        input: TextInput,
        buttons: ButtonRow,
        focus: usize,
    },
    Replace {
        find: TextInput,
        replace: TextInput,
        buttons: ButtonRow,
        focus: usize,
    },
    ConfirmQuit {
        buttons: ButtonRow,
    },
}

pub struct Editor {
    pub path: String,
    pub lines: Vec<String>,
    pub original_lines: Vec<String>,
    pub cursor_row: usize,
    pub cursor_col: usize,
    pub scroll_y: usize,
    pub dirty: bool,
    pub status: String,
    pub prompt: EditorPrompt,
    pub last_search: String,
    pub standalone: bool,
    pub hex_mode: bool,
    pub diff_mode: bool,
    pub viewport_height: usize,
    compositor: Terminal,
}

impl Editor {
    pub async fn open(path: String, standalone: bool) -> Self {
        let (lines, status) = match std::fs::read_to_string(&path).await {
            Ok(content) => {
                let mut ls: Vec<String> = content
                    .split('\n')
                    .map(|l| l.strip_suffix('\r').unwrap_or(l).to_string())
                    .collect();
                if ls.is_empty() {
                    ls.push(String::new());
                }
                (ls, format!("Opened {path}"))
            }
            Err(_) => (vec![String::new()], format!("New file {path}")),
        };
        let original_lines = lines.clone();
        Self {
            path,
            lines,
            original_lines,
            cursor_row: 0,
            cursor_col: 0,
            scroll_y: 0,
            dirty: false,
            status,
            prompt: EditorPrompt::None,
            last_search: String::new(),
            standalone,
            hex_mode: false,
            diff_mode: false,
            viewport_height: 22,
            compositor: Terminal::new(1, 1),
        }
    }

    pub async fn save(&mut self) -> bool {
        let content = self.lines.join("\n");
        match std::fs::write(&self.path, content.as_bytes()).await {
            Ok(()) => {
                self.dirty = false;
                self.status = format!("Saved {} ({} lines)", self.path, self.lines.len());
                true
            }
            Err(e) => {
                self.status = format!("Save failed: {e:?}");
                false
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
        } else if lower.ends_with(".js") || lower.ends_with(".ts") {
            "JS"
        } else if lower.ends_with(".py") {
            "Python"
        } else if lower.ends_with(".sh") || lower.ends_with(".bash") {
            "Shell"
        } else {
            "Text"
        }
    }

    pub fn find_next(&mut self, query: &str) -> bool {
        if query.is_empty() {
            return false;
        }
        let n = self.lines.len();
        for offset in 0..n {
            let r = (self.cursor_row + offset) % n;
            let start_char = if offset == 0 { self.cursor_col + 1 } else { 0 };
            let line = &self.lines[r];
            let byte_start = char_to_byte(line, start_char);
            if let Some(rel) = line[byte_start..].find(query) {
                self.cursor_row = r;
                self.cursor_col = line[..byte_start + rel].chars().count();
                self.status = format!("Found '{query}' at line {}", r + 1);
                return true;
            }
        }
        self.status = format!("Not found: '{query}'");
        false
    }

    pub fn replace_all(&mut self, query: &str, replacement: &str) -> usize {
        if query.is_empty() {
            return 0;
        }
        let mut total = 0usize;
        for line in &mut self.lines {
            let matches = line.matches(query).count();
            if matches > 0 {
                *line = line.replace(query, replacement);
                total += matches;
            }
        }
        if total > 0 {
            self.dirty = true;
        }
        total
    }

    fn ensure_cursor_visible(&mut self, viewport_h: usize) {
        let vh = viewport_h.max(1);
        if self.cursor_row < self.scroll_y {
            self.scroll_y = self.cursor_row;
        } else if self.cursor_row >= self.scroll_y + vh {
            self.scroll_y = self.cursor_row + 1 - vh;
        }
    }

    fn clamp_cursor_col(&mut self) {
        let len = self
            .lines
            .get(self.cursor_row)
            .map(|l| l.chars().count())
            .unwrap_or(0);
        if self.cursor_col > len {
            self.cursor_col = len;
        }
    }

    /// Handles canonical `ui::Event`s for the editor and its active prompts.
    pub fn handle_ui_event(&mut self, ev: &Event) -> EditorOutcome {
        let vh = self.viewport_height;

        // Handle active modal prompts first.
        match core::mem::replace(&mut self.prompt, EditorPrompt::None) {
            EditorPrompt::ConfirmQuit { mut buttons } => {
                if let Event::Key(ke) = ev {
                    match ke.code {
                        KeyCode::Esc | KeyCode::Char('c') | KeyCode::Char('C') => {
                            return EditorOutcome::Continue;
                        }
                        KeyCode::Char('y') | KeyCode::Char('Y') => {
                            return EditorOutcome::SaveAndClose;
                        }
                        KeyCode::Char('n') | KeyCode::Char('N') => {
                            return EditorOutcome::Close;
                        }
                        _ => {}
                    }
                }
                buttons.handle_event(ev);
                if let Some(id) = buttons.take_activated() {
                    return match id {
                        "save" => EditorOutcome::SaveAndClose,
                        "discard" => EditorOutcome::Close,
                        _ => EditorOutcome::Continue,
                    };
                }
                self.prompt = EditorPrompt::ConfirmQuit { buttons };
                return EditorOutcome::Continue;
            }
            EditorPrompt::Find {
                mut input,
                mut buttons,
                mut focus,
            } => {
                if let Event::Key(ke) = ev {
                    if ke.code == KeyCode::Esc {
                        return EditorOutcome::Continue;
                    }
                    if ke.code == KeyCode::Tab {
                        focus = 1 - focus;
                        self.prompt = EditorPrompt::Find {
                            input,
                            buttons,
                            focus,
                        };
                        return EditorOutcome::Continue;
                    }
                }
                if focus == 0 {
                    input.handle_event(ev);
                    if let Some(q) = input.take_submitted() {
                        self.last_search = q.clone();
                        self.find_next(&q);
                        self.ensure_cursor_visible(vh);
                        return EditorOutcome::Continue;
                    }
                } else {
                    buttons.handle_event(ev);
                    if let Some(id) = buttons.take_activated() {
                        if id == "find" {
                            let q = input.value();
                            self.last_search = q.clone();
                            self.find_next(&q);
                            self.ensure_cursor_visible(vh);
                        }
                        return EditorOutcome::Continue;
                    }
                }
                self.prompt = EditorPrompt::Find {
                    input,
                    buttons,
                    focus,
                };
                return EditorOutcome::Continue;
            }
            EditorPrompt::Replace {
                mut find,
                mut replace,
                mut buttons,
                mut focus,
            } => {
                if let Event::Key(ke) = ev {
                    if ke.code == KeyCode::Esc {
                        return EditorOutcome::Continue;
                    }
                    if ke.code == KeyCode::Tab {
                        focus = (focus + 1) % 3;
                        self.prompt = EditorPrompt::Replace {
                            find,
                            replace,
                            buttons,
                            focus,
                        };
                        return EditorOutcome::Continue;
                    }
                }
                if focus == 0 {
                    find.handle_event(ev);
                    if find.take_submitted().is_some() {
                        focus = 1;
                    }
                } else if focus == 1 {
                    replace.handle_event(ev);
                    if let Some(r) = replace.take_submitted() {
                        let q = find.value();
                        self.last_search = q.clone();
                        let count = self.replace_all(&q, &r);
                        self.status = format!("Replaced {count} occurrence(s)");
                        return EditorOutcome::Continue;
                    }
                } else {
                    buttons.handle_event(ev);
                    if let Some(id) = buttons.take_activated() {
                        if id == "replace" {
                            let q = find.value();
                            let r = replace.value();
                            self.last_search = q.clone();
                            let count = self.replace_all(&q, &r);
                            self.status = format!("Replaced {count} occurrence(s)");
                        }
                        return EditorOutcome::Continue;
                    }
                }
                self.prompt = EditorPrompt::Replace {
                    find,
                    replace,
                    buttons,
                    focus,
                };
                return EditorOutcome::Continue;
            }
            EditorPrompt::None => {}
        }

        let Event::Key(ke) = ev else {
            return EditorOutcome::Continue;
        };

        if ke.mods.ctrl && !ke.mods.alt {
            match ke.code {
                KeyCode::Char('q') | KeyCode::Char('c') => {
                    if self.dirty {
                        self.prompt = EditorPrompt::ConfirmQuit {
                            buttons: ButtonRow::new(vec![
                                Button::new("save", "Save", Some('y')),
                                Button::new("discard", "Discard", Some('n')),
                                Button::new("cancel", "Cancel", Some('c')),
                            ]),
                        };
                        return EditorOutcome::Continue;
                    }
                    return EditorOutcome::Close;
                }
                KeyCode::Char('f') => {
                    let mut input = TextInput::new_dialog_input(&self.last_search, true);
                    input.prompt_text = String::from("> ");
                    self.prompt = EditorPrompt::Find {
                        input,
                        buttons: ButtonRow::new(vec![
                            Button::new("find", "Find", Some('f')),
                            Button::new("cancel", "Cancel", None),
                        ]),
                        focus: 0,
                    };
                    return EditorOutcome::Continue;
                }
                KeyCode::Char('r') => {
                    let mut find = TextInput::new_dialog_input(&self.last_search, true);
                    find.prompt_text = String::from("Find: ");
                    let mut replace = TextInput::new_dialog_input("", false);
                    replace.prompt_text = String::from("With: ");
                    self.prompt = EditorPrompt::Replace {
                        find,
                        replace,
                        buttons: ButtonRow::new(vec![
                            Button::new("replace", "Replace All", Some('r')),
                            Button::new("cancel", "Cancel", None),
                        ]),
                        focus: 0,
                    };
                    return EditorOutcome::Continue;
                }
                KeyCode::Char('g') => {
                    let q = self.last_search.clone();
                    self.find_next(&q);
                    self.ensure_cursor_visible(vh);
                    return EditorOutcome::Continue;
                }
                KeyCode::Char('x') => {
                    self.hex_mode = !self.hex_mode;
                    if self.hex_mode {
                        self.diff_mode = false;
                    }
                    self.scroll_y = 0;
                    return EditorOutcome::Continue;
                }
                KeyCode::Char('d') => {
                    self.diff_mode = !self.diff_mode;
                    if self.diff_mode {
                        self.hex_mode = false;
                    }
                    self.scroll_y = 0;
                    return EditorOutcome::Continue;
                }
                _ => return EditorOutcome::Continue,
            }
        }

        match ke.code {
            KeyCode::Esc => {
                if self.dirty {
                    self.prompt = EditorPrompt::ConfirmQuit {
                        buttons: ButtonRow::new(vec![
                            Button::new("save", "Save", Some('y')),
                            Button::new("discard", "Discard", Some('n')),
                            Button::new("cancel", "Cancel", Some('c')),
                        ]),
                    };
                    return EditorOutcome::Continue;
                }
                return EditorOutcome::Close;
            }
            KeyCode::Up => {
                self.cursor_row = self.cursor_row.saturating_sub(1);
                self.clamp_cursor_col();
            }
            KeyCode::Down => {
                if self.cursor_row + 1 < self.lines.len() {
                    self.cursor_row += 1;
                    self.clamp_cursor_col();
                }
            }
            KeyCode::Left => {
                if self.cursor_col > 0 {
                    self.cursor_col -= 1;
                } else if self.cursor_row > 0 {
                    self.cursor_row -= 1;
                    self.cursor_col = self.lines[self.cursor_row].chars().count();
                }
            }
            KeyCode::Right => {
                let len = self.lines[self.cursor_row].chars().count();
                if self.cursor_col < len {
                    self.cursor_col += 1;
                } else if self.cursor_row + 1 < self.lines.len() {
                    self.cursor_row += 1;
                    self.cursor_col = 0;
                }
            }
            KeyCode::Home => self.cursor_col = 0,
            KeyCode::End => self.cursor_col = self.lines[self.cursor_row].chars().count(),
            KeyCode::PageUp => {
                self.cursor_row = self.cursor_row.saturating_sub(vh);
                self.clamp_cursor_col();
            }
            KeyCode::PageDown => {
                self.cursor_row = (self.cursor_row + vh).min(self.lines.len().saturating_sub(1));
                self.clamp_cursor_col();
            }
            KeyCode::Enter if !self.hex_mode && !self.diff_mode => {
                let byte_idx = char_to_byte(&self.lines[self.cursor_row], self.cursor_col);
                let tail = self.lines[self.cursor_row].split_off(byte_idx);
                self.cursor_row += 1;
                self.lines.insert(self.cursor_row, tail);
                self.cursor_col = 0;
                self.dirty = true;
            }
            KeyCode::Backspace if !self.hex_mode && !self.diff_mode => {
                if self.cursor_col > 0 {
                    let start = char_to_byte(&self.lines[self.cursor_row], self.cursor_col - 1);
                    let end = char_to_byte(&self.lines[self.cursor_row], self.cursor_col);
                    self.lines[self.cursor_row].replace_range(start..end, "");
                    self.cursor_col -= 1;
                    self.dirty = true;
                } else if self.cursor_row > 0 {
                    let cur = self.lines.remove(self.cursor_row);
                    self.cursor_row -= 1;
                    self.cursor_col = self.lines[self.cursor_row].chars().count();
                    self.lines[self.cursor_row].push_str(&cur);
                    self.dirty = true;
                }
            }
            KeyCode::Char(c) if !ke.mods.alt && !self.hex_mode && !self.diff_mode => {
                let byte_idx = char_to_byte(&self.lines[self.cursor_row], self.cursor_col);
                self.lines[self.cursor_row].insert(byte_idx, c);
                self.cursor_col += 1;
                self.dirty = true;
            }
            _ => {}
        }

        self.ensure_cursor_visible(vh);
        EditorOutcome::Continue
    }

    /// Renders the full-screen editor (gold header, navy body, syntax/hex/diff, footer, modal)
    /// into a `CellBuf` + `CursorPos`.
    pub fn render_cellbuf(&mut self, width: usize, height: usize) -> (CellBuf, CursorPos) {
        let editor_bg = Color(0x000078);
        let gutter_bg = Color(0x00004E);
        let body_style = Style::new(Color(0xE6EDF7), editor_bg, 0);
        let mut buf = CellBuf::filled(width, height, body_style);
        if height < 2 || width < 4 {
            return (buf, CursorPos::default());
        }
        self.viewport_height = height.saturating_sub(2);

        // Non-bold gold header bar with navy text (matches Go `ui/editor/render.go:71-127`).
        let header_style = Style::new(Color(0x000080), Color(0xFFD700), 0);
        buf.fill(
            Rect {
                x: 0,
                y: 0,
                w: width as i32,
                h: 1,
            },
            &Cell {
                grapheme: String::from(" "),
                style: header_style,
            },
        );
        let dirty_mark = if self.dirty { " *" } else { "" };
        let title_name = if self.path.is_empty() {
            "[untitled]"
        } else {
            &self.path
        };
        let left_header = format!(" {title_name}{dirty_mark} ");
        let right_badge = format!(" {} ", self.language_label());
        buf.write_str(0, 0, &left_header, header_style);
        let badge_w = right_badge.chars().count();
        if width > badge_w {
            buf.write_str(width - badge_w, 0, &right_badge, header_style);
        }

        let body_h = height.saturating_sub(2);
        let gutter_style = Style::new(Color(0x94A3B8), gutter_bg, 0);
        let active_gutter_style = Style::new(Color(0xFFD700), gutter_bg, CHAR_BOLD);
        let digits = self.lines.len().max(1).to_string().len();
        let gutter_width = (digits + 1).max(4);
        let lang = self.language_label();

        if self.hex_mode {
            let joined = self.lines.join("\n");
            let raw = joined.as_bytes();
            let total_rows = raw.len().div_ceil(16).max(1);
            for row_offset in 0..body_h {
                let y = 1 + row_offset;
                let row_idx = self.scroll_y + row_offset;
                if row_idx < total_rows {
                    let start = row_idx * 16;
                    let end = (start + 16).min(raw.len());
                    let slice = &raw[start..end];
                    let off_str = format!("{start:08X}: ");
                    buf.write_str(0, y, &off_str, gutter_style);
                    let mut hex_part = String::new();
                    let mut ascii_part = String::new();
                    for i in 0..16 {
                        if i == 8 {
                            hex_part.push_str("│ ");
                        }
                        if let Some(&b) = slice.get(i) {
                            hex_part.push_str(&format!("{b:02X} "));
                            ascii_part.push(if b.is_ascii_graphic() || b == b' ' {
                                b as char
                            } else {
                                '.'
                            });
                        } else {
                            hex_part.push_str("   ");
                            ascii_part.push(' ');
                        }
                    }
                    let line = format!("{hex_part} {ascii_part}");
                    buf.write_str(off_str.len(), y, &line, body_style);
                }
            }
        } else if self.diff_mode {
            let diff_lines = compute_unified_diff(&self.original_lines, &self.lines);
            let add_style = Style::new(Color(0x9ECE6A), Color(0x0E3A2A), 0);
            let del_style = Style::new(Color(0xF7768E), Color(0x3E1620), 0);
            let hdr_style = Style::new(Color(0x7DCFFF), Color(0x102A3A), CHAR_BOLD);
            for row_offset in 0..body_h {
                let y = 1 + row_offset;
                let idx = self.scroll_y + row_offset;
                if let Some(dl) = diff_lines.get(idx) {
                    let style = if dl.starts_with('+') {
                        add_style
                    } else if dl.starts_with('-') {
                        del_style
                    } else if dl.starts_with("@@") {
                        hdr_style
                    } else {
                        body_style
                    };
                    buf.fill(
                        Rect {
                            x: 0,
                            y: y as i32,
                            w: width as i32,
                            h: 1,
                        },
                        &Cell {
                            grapheme: String::from(" "),
                            style,
                        },
                    );
                    buf.write_str(0, y, dl, style);
                }
            }
        } else {
            let content_w = width.saturating_sub(gutter_width + 1);
            let num_w = gutter_width - 1;
            for row_offset in 0..body_h {
                let y = 1 + row_offset;
                let line_idx = self.scroll_y + row_offset;
                buf.fill(
                    Rect {
                        x: 0,
                        y: y as i32,
                        w: gutter_width as i32,
                        h: 1,
                    },
                    &Cell {
                        grapheme: String::from(" "),
                        style: gutter_style,
                    },
                );
                if line_idx < self.lines.len() {
                    let g_style = if line_idx == self.cursor_row {
                        active_gutter_style
                    } else {
                        gutter_style
                    };
                    let gutter = format!("{:>num_w$} ", line_idx + 1);
                    buf.write_str(0, y, &gutter, g_style);
                    write_highlighted_line(
                        &mut buf,
                        gutter_width,
                        y,
                        content_w,
                        &self.lines[line_idx],
                        lang,
                        editor_bg,
                    );
                }
                let thumb_row = if self.lines.len() <= body_h {
                    0
                } else {
                    (self.scroll_y * body_h) / self.lines.len().max(1)
                };
                let bar_ch = if row_offset == thumb_row || self.lines.len() <= body_h {
                    "█"
                } else {
                    "│"
                };
                buf.write_str(width - 1, y, bar_ch, Style::new(Color(0x94A3B8), editor_bg, 0));
            }
        }

        // Go status bar colors (`render.go:17-23, 270-377`): `#3A3A3A` bg, `#E5E5E5` fg.
        let footer_style = Style::new(Color(0xE5E5E5), Color(0x3A3A3A), 0);
        buf.fill(
            Rect {
                x: 0,
                y: (height - 1) as i32,
                w: width as i32,
                h: 1,
            },
            &Cell {
                grapheme: String::from(" "),
                style: footer_style,
            },
        );
        let left_footer = match &self.prompt {
            EditorPrompt::None => format!(
                " {}:{}  {}",
                self.cursor_row + 1,
                self.cursor_col + 1,
                self.status
            ),
            EditorPrompt::Find { .. } => {
                String::from(" Find: Enter search, Tab switch focus, Esc cancel ")
            }
            EditorPrompt::Replace { .. } => {
                String::from(" Replace: Tab switch fields, Enter apply, Esc cancel ")
            }
            EditorPrompt::ConfirmQuit { .. } => {
                String::from(" Unsaved changes! [Y] Save  [N] Discard  [C/Esc] Cancel ")
            }
        };
        buf.write_str(0, height - 1, &left_footer, footer_style);
        let right_footer = format!(
            " {}UTF-8 · {} ",
            if self.hex_mode { "HEX · " } else if self.diff_mode { "DIFF · " } else { "" },
            lang
        );
        let rfw = right_footer.chars().count();
        if width > rfw + 2 {
            buf.write_str(width - rfw, height - 1, &right_footer, footer_style);
        }

        let cursor_y = (1 + self.cursor_row.saturating_sub(self.scroll_y)).min(height - 2);
        let visual_col: usize = self
            .lines
            .get(self.cursor_row)
            .map(|l| l.chars().take(self.cursor_col).map(char_display_width).sum())
            .unwrap_or(0);
        let cursor_x = (gutter_width + visual_col).min(width.saturating_sub(1));
        let mut cursor = CursorPos {
            x: cursor_x,
            y: cursor_y,
            visible: true,
        };

        // Composite active editor prompt dialog with feathered shadow.
        let ctx = RenderContext::default();
        match &mut self.prompt {
            EditorPrompt::None => {}
            EditorPrompt::Find {
                input,
                buttons,
                focus,
            } if width >= 24 && height >= 6 => {
                let mw = ui::stable_dialog_width(width, 28, 56).clamp(20, width);
                let mh = 7usize.min(height);
                let mx = width.saturating_sub(mw) / 2;
                let my = height.saturating_sub(mh) / 2;
                let dlg_rect = Rect {
                    x: mx as i32,
                    y: my as i32,
                    w: mw as i32,
                    h: mh as i32,
                };
                apply_dialog_shadow(&mut buf, dlg_rect, ctx.theme);
                draw_simple_box(&mut buf, dlg_rect, "Find (^F)");
                let in_rect = Rect {
                    x: (mx + 2) as i32,
                    y: (my + 2) as i32,
                    w: mw.saturating_sub(4) as i32,
                    h: 1,
                };
                let in_ctx = ctx.for_child(*focus == 0);
                let in_ansi = input.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: in_rect.w,
                        h: 1,
                    },
                    &in_ctx,
                );
                cursor = in_ctx.composite_ansi(&mut buf, &mut self.compositor, in_rect, &in_ansi);
                let btn_rect = Rect {
                    x: (mx + 2) as i32,
                    y: (my + 4) as i32,
                    w: mw.saturating_sub(4) as i32,
                    h: 1,
                };
                let btn_ctx = ctx.for_child(*focus == 1);
                let btn_ansi = buttons.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: btn_rect.w,
                        h: 1,
                    },
                    &btn_ctx,
                );
                btn_ctx.composite_ansi(&mut buf, &mut self.compositor, btn_rect, &btn_ansi);
            }
            EditorPrompt::Replace {
                find,
                replace,
                buttons,
                focus,
            } if width >= 28 && height >= 8 => {
                let mw = ui::stable_dialog_width(width, 32, 58).clamp(24, width);
                let mh = 8usize.min(height);
                let mx = width.saturating_sub(mw) / 2;
                let my = height.saturating_sub(mh) / 2;
                let dlg_rect = Rect {
                    x: mx as i32,
                    y: my as i32,
                    w: mw as i32,
                    h: mh as i32,
                };
                apply_dialog_shadow(&mut buf, dlg_rect, ctx.theme);
                draw_simple_box(&mut buf, dlg_rect, "Replace (^R)");
                let iw = mw.saturating_sub(4) as i32;
                let f_ctx = ctx.for_child(*focus == 0);
                let f_ansi = find.render(Rect { x: 0, y: 0, w: iw, h: 1 }, &f_ctx);
                let c0 = f_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: (mx + 2) as i32,
                        y: (my + 2) as i32,
                        w: iw,
                        h: 1,
                    },
                    &f_ansi,
                );
                let r_ctx = ctx.for_child(*focus == 1);
                let r_ansi = replace.render(Rect { x: 0, y: 0, w: iw, h: 1 }, &r_ctx);
                let c1 = r_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: (mx + 2) as i32,
                        y: (my + 3) as i32,
                        w: iw,
                        h: 1,
                    },
                    &r_ansi,
                );
                let b_ctx = ctx.for_child(*focus == 2);
                let b_ansi = buttons.render(Rect { x: 0, y: 0, w: iw, h: 1 }, &b_ctx);
                b_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: (mx + 2) as i32,
                        y: (my + 5) as i32,
                        w: iw,
                        h: 1,
                    },
                    &b_ansi,
                );
                cursor = if *focus == 0 {
                    c0
                } else if *focus == 1 {
                    c1
                } else {
                    CursorPos::default()
                };
            }
            EditorPrompt::ConfirmQuit { buttons } if width >= 28 && height >= 6 => {
                let mw = ui::stable_dialog_width(width, 34, 52).clamp(24, width);
                let mh = 6usize.min(height);
                let mx = width.saturating_sub(mw) / 2;
                let my = height.saturating_sub(mh) / 2;
                let dlg_rect = Rect {
                    x: mx as i32,
                    y: my as i32,
                    w: mw as i32,
                    h: mh as i32,
                };
                apply_dialog_shadow(&mut buf, dlg_rect, ctx.theme);
                draw_simple_box(&mut buf, dlg_rect, "Unsaved Changes");
                let text_st = Style::new(COLOR_DLG_TEXT, COLOR_DLG_BG, 0);
                buf.write_str(mx + 2, my + 2, "Save changes before closing?", text_st);
                let iw = mw.saturating_sub(4) as i32;
                let b_ctx = ctx.for_child(true);
                let b_ansi = buttons.render(Rect { x: 0, y: 0, w: iw, h: 1 }, &b_ctx);
                b_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: (mx + 2) as i32,
                        y: (my + 4) as i32,
                        w: iw,
                        h: 1,
                    },
                    &b_ansi,
                );
                cursor = CursorPos::default();
            }
            _ => cursor = CursorPos::default(),
        }

        (buf, cursor)
    }
}

impl Widget for Editor {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: c.max_w,
            h: c.max_h,
        }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let (buf, cur) = self.render_cellbuf(r.w.max(0) as usize, r.h.max(0) as usize);
        ansi_frame(&buf, cur)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        self.handle_ui_event(ev);
        true
    }
}

fn draw_simple_box(buf: &mut CellBuf, r: Rect, title: &str) {
    let fill = Cell {
        grapheme: String::from(" "),
        style: Style::new(COLOR_DLG_TEXT, COLOR_DLG_BG, 0),
    };
    buf.fill(r, &fill);
    let border = Style::new(COLOR_DLG_BORDER, COLOR_DLG_BG, 0);
    for x in (r.x + 1)..(r.x + r.w - 1) {
        buf.set(
            x,
            r.y,
            Cell {
                grapheme: String::from("─"),
                style: border,
            },
        );
        buf.set(
            x,
            r.y + r.h - 1,
            Cell {
                grapheme: String::from("─"),
                style: border,
            },
        );
    }
    for y in (r.y + 1)..(r.y + r.h - 1) {
        buf.set(
            r.x,
            y,
            Cell {
                grapheme: String::from("│"),
                style: border,
            },
        );
        buf.set(
            r.x + r.w - 1,
            y,
            Cell {
                grapheme: String::from("│"),
                style: border,
            },
        );
    }
    buf.set(
        r.x,
        r.y,
        Cell {
            grapheme: String::from("╭"),
            style: border,
        },
    );
    buf.set(
        r.x + r.w - 1,
        r.y,
        Cell {
            grapheme: String::from("╮"),
            style: border,
        },
    );
    buf.set(
        r.x,
        r.y + r.h - 1,
        Cell {
            grapheme: String::from("╰"),
            style: border,
        },
    );
    buf.set(
        r.x + r.w - 1,
        r.y + r.h - 1,
        Cell {
            grapheme: String::from("╯"),
            style: border,
        },
    );
    let label = format!(" {title} ");
    let tx = (r.x as usize) + (r.w as usize).saturating_sub(label.chars().count()) / 2;
    let title_st = Style::new(Color(0x1A1F26), COLOR_DLG_BORDER, CHAR_BOLD);
    buf.write_str(tx, r.y as usize, &label, title_st);
}

fn char_to_byte(s: &str, char_idx: usize) -> usize {
    s.char_indices()
        .nth(char_idx)
        .map(|(b, _)| b)
        .unwrap_or(s.len())
}

fn compute_unified_diff(orig: &[String], curr: &[String]) -> Vec<String> {
    if orig == curr {
        return vec![String::from("(no changes from saved file)")];
    }
    let mut out = vec![format!("@@ -1,{} +1,{} @@", orig.len(), curr.len())];
    let max_len = orig.len().max(curr.len());
    for i in 0..max_len {
        let a = orig.get(i).map(|s| s.as_str());
        let b = curr.get(i).map(|s| s.as_str());
        if a == b {
            if let Some(same) = a {
                out.push(format!(" {same}"));
            }
        } else {
            if let Some(old) = a {
                out.push(format!("-{old}"));
            }
            if let Some(new) = b {
                out.push(format!("+{new}"));
            }
        }
    }
    out
}

fn is_keyword(lang: &str, word: &str) -> bool {
    match lang {
        "Rust" => matches!(
            word,
            "fn" | "let" | "mut" | "pub" | "struct" | "enum" | "impl" | "trait" | "for"
                | "in" | "while" | "loop" | "if" | "else" | "match" | "return" | "use"
                | "mod" | "async" | "await" | "const" | "static" | "type" | "where"
                | "true" | "false" | "self" | "Self" | "break" | "continue"
        ),
        "Go" => matches!(
            word,
            "package" | "import" | "func" | "var" | "const" | "type" | "struct"
                | "interface" | "return" | "if" | "else" | "for" | "range" | "switch"
                | "case" | "default" | "go" | "defer" | "select" | "chan" | "map"
                | "true" | "false" | "nil" | "break" | "continue"
        ),
        "Zig" => matches!(
            word,
            "const" | "var" | "fn" | "pub" | "struct" | "enum" | "union" | "return"
                | "if" | "else" | "while" | "for" | "switch" | "try" | "catch" | "defer"
                | "errdefer" | "comptime" | "inline" | "true" | "false" | "null"
                | "undefined" | "break" | "continue"
        ),
        "JS" => matches!(
            word,
            "function" | "const" | "let" | "var" | "return" | "if" | "else" | "for"
                | "while" | "switch" | "case" | "default" | "class" | "import" | "export"
                | "from" | "async" | "await" | "new" | "try" | "catch" | "finally"
                | "throw" | "true" | "false" | "null" | "undefined"
        ),
        "Python" => matches!(
            word,
            "def" | "class" | "return" | "if" | "elif" | "else" | "for" | "in" | "while"
                | "import" | "from" | "as" | "with" | "try" | "except" | "finally"
                | "raise" | "async" | "await" | "pass" | "break" | "continue" | "lambda"
                | "True" | "False" | "None" | "and" | "or" | "not"
        ),
        "Shell" => matches!(
            word,
            "if" | "then" | "else" | "elif" | "fi" | "for" | "in" | "do" | "done"
                | "while" | "until" | "case" | "esac" | "function" | "return" | "local"
                | "export" | "unset" | "shift" | "break" | "continue"
        ),
        _ => false,
    }
}

fn write_highlighted_line(
    buf: &mut CellBuf,
    x: usize,
    y: usize,
    max_w: usize,
    line: &str,
    lang: &str,
    bg: Color,
) {
    let default_style = Style::new(Color(0xE6EDF7), bg, 0);
    let keyword_style = Style::new(Color(0xD2A8FF), bg, 0);
    let string_style = Style::new(Color(0x9ECE6A), bg, 0);
    let comment_style = Style::new(Color(0x8FA3BF), bg, crate::ui::CHAR_ITALIC);
    let number_style = Style::new(Color(0xFFAB70), bg, 0);

    if lang == "Text" || max_w == 0 {
        let clipped: String = line.chars().take(max_w).collect();
        buf.write_str(x, y, &clipped, default_style);
        return;
    }

    let chars: Vec<char> = line.chars().collect();
    let mut i = 0usize;
    let mut col = 0usize;
    let hash_comments = matches!(lang, "Python" | "Shell");
    let slash_comments = matches!(lang, "Rust" | "Go" | "Zig" | "JS");

    while i < chars.len() && col < max_w {
        let ch = chars[i];
        if (hash_comments && ch == '#')
            || (slash_comments && ch == '/' && chars.get(i + 1) == Some(&'/'))
        {
            let rest: String = chars[i..].iter().take(max_w - col).collect();
            buf.write_str(x + col, y, &rest, comment_style);
            break;
        }
        if ch == '"' || ch == '\'' || (lang == "Go" && ch == '`') {
            let quote = ch;
            let start = i;
            i += 1;
            let mut escaped = false;
            while i < chars.len() {
                let c = chars[i];
                i += 1;
                if escaped {
                    escaped = false;
                } else if c == '\\' && quote != '`' {
                    escaped = true;
                } else if c == quote {
                    break;
                }
            }
            let seg: String = chars[start..i].iter().take(max_w - col).collect();
            let seg_w = seg.chars().count();
            buf.write_str(x + col, y, &seg, string_style);
            col += seg_w;
            continue;
        }
        if ch.is_ascii_alphabetic() || ch == '_' {
            let start = i;
            while i < chars.len() && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            let style = if is_keyword(lang, &word) {
                keyword_style
            } else {
                default_style
            };
            let seg: String = word.chars().take(max_w - col).collect();
            let seg_w = seg.chars().count();
            buf.write_str(x + col, y, &seg, style);
            col += seg_w;
            continue;
        }
        if ch.is_ascii_digit() {
            let start = i;
            while i < chars.len()
                && (chars[i].is_ascii_alphanumeric() || chars[i] == '_' || chars[i] == '.')
            {
                i += 1;
            }
            let seg: String = chars[start..i].iter().take(max_w - col).collect();
            let seg_w = seg.chars().count();
            buf.write_str(x + col, y, &seg, number_style);
            col += seg_w;
            continue;
        }
        let s = ch.to_string();
        let w = char_display_width(ch).max(1);
        buf.write_str(x + col, y, &s, default_style);
        col += w;
        i += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_editor(path: &str, lines: Vec<&str>) -> Editor {
        let ls: Vec<String> = lines.into_iter().map(String::from).collect();
        Editor {
            path: String::from(path),
            original_lines: ls.clone(),
            lines: ls,
            cursor_row: 0,
            cursor_col: 0,
            scroll_y: 0,
            dirty: false,
            status: String::new(),
            prompt: EditorPrompt::None,
            last_search: String::new(),
            standalone: false,
            hex_mode: false,
            diff_mode: false,
            viewport_height: 10,
            compositor: Terminal::new(1, 1),
        }
    }

    #[test]
    fn test_editor_syntax_highlighting_and_header() {
        let mut ed = test_editor(
            "demo.rs",
            vec!["fn main() { let x = 42; // hi", "    let s = \"ok\";"],
        );
        let (buf, _) = ed.render_cellbuf(60, 6);
        assert_eq!(buf.get(0, 0).style.background(), Color(0xFFD700));
        assert_eq!(buf.get(0, 0).style.foreground(), Color(0x000080));
        assert!(!buf.get(0, 0).style.has_attribute(CHAR_BOLD));
        // Dynamic gutter is 4 chars (`  1 `), so `fn` starts at x=4, y=1.
        assert_eq!(buf.get(0, 1).style.background(), Color(0x00004E));
        assert_eq!(buf.get(4, 1).grapheme, "f");
        assert_eq!(buf.get(4, 1).style.foreground(), Color(0xD2A8FF));
        assert_eq!(buf.get(24, 1).grapheme, "4");
        assert_eq!(buf.get(24, 1).style.foreground(), Color(0xFFAB70));
        assert_eq!(buf.get(28, 1).grapheme, "/");
        assert_eq!(buf.get(28, 1).style.foreground(), Color(0x8FA3BF));
        assert_eq!(buf.get(16, 2).grapheme, "\"");
        assert_eq!(buf.get(16, 2).style.foreground(), Color(0x9ECE6A));
    }

    #[test]
    fn test_editor_hex_mode_render() {
        let mut ed = test_editor("bin.dat", vec!["AB"]);
        ed.hex_mode = true;
        let (buf, _) = ed.render_cellbuf(80, 5);
        let row1: String = (0..80).map(|x| buf.get(x, 1).grapheme).collect();
        assert!(row1.contains("00000000:"), "expected uppercase hex offset with colon, got: {row1}");
        assert!(row1.contains("41 42"), "expected hex bytes for AB, got: {row1}");
        assert!(row1.contains("│"), "expected hex group divider, got: {row1}");
        assert!(row1.contains("AB"), "expected ascii preview, got: {row1}");
    }

    #[test]
    fn test_editor_unified_diff_view() {
        let mut ed = test_editor("demo.rs", vec!["let a = 1;", "let b = 2;"]);
        ed.lines[1] = String::from("let b = 3;");
        ed.diff_mode = true;
        let (buf, _) = ed.render_cellbuf(60, 6);
        assert_eq!(buf.get(0, 1).grapheme, "@");
        assert_eq!(buf.get(0, 1).style.background(), Color(0x102A3A));
        assert_eq!(buf.get(0, 3).grapheme, "-");
        assert_eq!(buf.get(0, 3).style.background(), Color(0x3E1620));
        assert_eq!(buf.get(0, 4).grapheme, "+");
        assert_eq!(buf.get(0, 4).style.background(), Color(0x0E3A2A));
    }

    #[test]
    fn test_editor_replace_all_and_wide_char_cursor() {
        let mut ed = test_editor("demo.rs", vec!["// 日本語 foo", "let foo = 1;"]);
        ed.cursor_row = 0;
        ed.cursor_col = 6;
        let (_, cur) = ed.render_cellbuf(60, 6);
        assert_eq!(cur.x, 4 + 9);

        let n = ed.replace_all("foo", "bar");
        assert_eq!(n, 2);
        assert!(ed.dirty);
        assert_eq!(ed.lines[0], "// 日本語 bar");
        assert_eq!(ed.lines[1], "let bar = 1;");
    }
}
