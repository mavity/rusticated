#![allow(dead_code)]
//! `TextInput` widget ported 1:1 from Go `kabibi/ui/widgets/text_input.go`.

use crate::ui::terminal::{
    CHAR_BOLD, CHAR_RESET_BACKGROUND_DEFAULT, CHAR_SOFT_WRAP, Cell, CellBuf, Color, CursorPos,
    Rect, Style, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::style_or;

#[derive(Copy, Clone, Debug, Default)]
pub struct TextInputStyles {
    pub text: Style,
    pub focused: Style,
    pub selected: Style,
    pub overflow: Style,
    pub background: Style,
}

pub struct TextInput {
    value: Vec<char>,
    cursor: usize,
    anchor: usize,
    selecting: bool,
    scroll_row: usize,
    history: Vec<String>,
    history_idx: Option<usize>,
    pub prompt_text: String,
    pub styles: TextInputStyles,
    pub allow_newlines: bool,
    pub ctrl_a_home: bool,
    pub max_lines: usize,
    pub mask_char: Option<char>,
    pub placeholder: String,
    pub style_input: Option<Box<dyn Fn(&str) -> Vec<Style>>>,
    pub submitted: Option<String>,
}

impl Default for TextInput {
    fn default() -> Self {
        Self::new("")
    }
}

impl TextInput {
    pub fn new(initial: &str) -> Self {
        let value: Vec<char> = initial.chars().collect();
        let len = value.len();
        Self {
            value,
            cursor: len,
            anchor: len,
            selecting: false,
            scroll_row: 0,
            history: Vec::new(),
            history_idx: None,
            prompt_text: String::new(),
            styles: TextInputStyles::default(),
            allow_newlines: false,
            ctrl_a_home: false,
            max_lines: 0,
            mask_char: None,
            placeholder: String::new(),
            style_input: None,
            submitted: None,
        }
    }

    /// Creates a dialog-styled single-line input matching Go `text_input.go:305-311`:
    /// - `text`: `#E5E5E5` on `#1B2129`
    /// - `focused`: `#FFFFFF` bold on `#005F87`
    /// - `selected`: `#1A1F26` on `#FFD700`
    /// - `overflow`: `#FFD700` bold on `#1B2129`
    pub fn new_dialog_input(initial: &str, select_all: bool) -> Self {
        let mut ti = Self::new(initial);
        let bg = Color(0x1B2129);
        ti.styles = TextInputStyles {
            text: Style::new(Color(0xE5E5E5), bg, 0),
            focused: Style::new(Color(0xFFFFFF), Color(0x005F87), CHAR_BOLD),
            selected: Style::new(Color(0x1A1F26), Color(0xFFD700), 0),
            overflow: Style::new(Color(0xFFD700), bg, CHAR_BOLD),
            background: Style::new(Color(0xE5E5E5), bg, 0),
        };
        if select_all && !ti.value.is_empty() {
            ti.anchor = 0;
            ti.cursor = ti.value.len();
            ti.selecting = true;
        }
        ti
    }

    pub fn value(&self) -> String {
        self.value.iter().collect()
    }

    pub fn set_value(&mut self, s: &str) {
        self.value = s.chars().collect();
        self.cursor = self.value.len();
        self.anchor = self.cursor;
        self.selecting = false;
    }

    pub fn reset(&mut self) {
        self.value.clear();
        self.cursor = 0;
        self.anchor = 0;
        self.selecting = false;
        self.history_idx = None;
        self.scroll_row = 0;
    }

    pub fn cursor_pos(&self) -> usize {
        self.cursor
    }

    pub fn set_cursor_pos(&mut self, pos: usize) {
        self.cursor = pos.min(self.value.len());
        self.anchor = self.cursor;
        self.selecting = false;
    }

    pub fn add_history(&mut self, entry: &str) {
        if !entry.trim().is_empty() && self.history.last().map(|s| s.as_str()) != Some(entry) {
            self.history.push(entry.to_string());
        }
        self.history_idx = None;
    }

    pub fn take_submitted(&mut self) -> Option<String> {
        self.submitted.take()
    }

    fn selection_bounds(&self) -> Option<(usize, usize)> {
        if !self.selecting || self.anchor == self.cursor {
            return None;
        }
        Some((self.anchor.min(self.cursor), self.anchor.max(self.cursor)))
    }

    fn delete_selection(&mut self) -> bool {
        let Some((start, end)) = self.selection_bounds() else {
            return false;
        };
        self.value.drain(start..end);
        self.cursor = start;
        self.anchor = start;
        self.selecting = false;
        true
    }

    pub fn insert_str(&mut self, s: &str) {
        self.delete_selection();
        for ch in s.chars() {
            let c = if ch == '\n' && !self.allow_newlines {
                ' '
            } else {
                ch
            };
            self.value.insert(self.cursor, c);
            self.cursor += 1;
        }
        self.anchor = self.cursor;
        self.selecting = false;
    }

    fn move_cursor(&mut self, next: usize, extend_sel: bool) {
        let clamped = next.min(self.value.len());
        if extend_sel {
            if !self.selecting {
                self.anchor = self.cursor;
                self.selecting = true;
            }
            self.cursor = clamped;
        } else {
            self.cursor = clamped;
            self.anchor = clamped;
            self.selecting = false;
        }
    }

    fn word_boundary(&self, dir: isize) -> usize {
        let mut i = self.cursor as isize;
        let len = self.value.len() as isize;
        if dir < 0 {
            while i > 0 && self.value[(i - 1) as usize].is_whitespace() {
                i -= 1;
            }
            while i > 0 && !self.value[(i - 1) as usize].is_whitespace() {
                i -= 1;
            }
        } else {
            while i < len && !self.value[i as usize].is_whitespace() {
                i += 1;
            }
            while i < len && self.value[i as usize].is_whitespace() {
                i += 1;
            }
        }
        i.clamp(0, len) as usize
    }

    fn recall_history(&mut self, delta: isize) -> bool {
        if self.history.is_empty() {
            return false;
        }
        let next = match self.history_idx {
            None if delta < 0 => Some(self.history.len() - 1),
            None => return false,
            Some(i) if delta < 0 => Some(i.saturating_sub(1)),
            Some(i) if i + 1 < self.history.len() => Some(i + 1),
            Some(_) => None,
        };
        self.history_idx = next;
        match next {
            Some(i) => {
                let s = self.history[i].clone();
                self.set_value(&s);
            }
            None => self.set_value(""),
        }
        true
    }

    fn build_layout(&self, width: usize, focused: bool) -> (Vec<Vec<Cell>>, Vec<bool>, usize, usize) {
        let w = width.max(1);
        let default_style = if focused && self.styles.focused.0 != 0 {
            self.styles.focused
        } else {
            style_or(self.styles.text, Style::reset_default())
        };
        let selected_style = style_or(
            self.styles.selected,
            Style::new(Color(0x1A1F26), Color(0xFFD700), 0),
        );
        let blank_style = style_or(self.styles.background, Style::reset_default());
        let blank = Cell {
            grapheme: String::from(" "),
            style: blank_style,
        };

        let mut rows: Vec<Vec<Cell>> = vec![vec![blank.clone(); w]];
        let mut soft_wraps: Vec<bool> = vec![false];
        let mut row = 0usize;
        let mut col = 0usize;

        let put_ch = |rows: &mut Vec<Vec<Cell>>,
                      soft_wraps: &mut Vec<bool>,
                      row: &mut usize,
                      col: &mut usize,
                      ch: char,
                      st: Style| {
            if ch == '\n' {
                rows.push(vec![blank.clone(); w]);
                soft_wraps.push(false);
                *row += 1;
                *col = 0;
                return;
            }
            let rw = char_display_width(ch).max(1).min(w);
            if *col + rw > w {
                soft_wraps[*row] = true;
                rows.push(vec![blank.clone(); w]);
                soft_wraps.push(false);
                *row += 1;
                *col = 0;
            }
            rows[*row][*col] = Cell {
                grapheme: ch.to_string(),
                style: st,
            };
            if rw == 2 && *col + 1 < w {
                rows[*row][*col + 1] = Cell {
                    grapheme: String::new(),
                    style: st,
                };
            }
            *col += rw;
        };

        let prompt_style = style_or(
            self.styles.text,
            Style::new(Color(0), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );
        for ch in self.prompt_text.chars() {
            put_ch(&mut rows, &mut soft_wraps, &mut row, &mut col, ch, prompt_style);
        }

        let per_char_styles = self
            .style_input
            .as_ref()
            .map(|f| f(&self.value()))
            .unwrap_or_default();
        let sel = self.selection_bounds();

        let mut cur_x = col;
        let mut cur_y = row;
        if self.value.is_empty() && !self.placeholder.is_empty() {
            let ph_style = Style::new(Color(0x6B7280), blank_style.background(), 0);
            for ch in self.placeholder.chars() {
                put_ch(&mut rows, &mut soft_wraps, &mut row, &mut col, ch, ph_style);
            }
        } else {
            for (idx, &ch) in self.value.iter().enumerate() {
                if idx == self.cursor {
                    cur_x = col;
                    cur_y = row;
                }
                let mut st = per_char_styles
                    .get(idx)
                    .copied()
                    .filter(|s| s.0 != 0)
                    .unwrap_or(default_style);
                if let Some((s, e)) = sel {
                    if idx >= s && idx < e {
                        st = selected_style;
                    }
                }
                let shown = self.mask_char.unwrap_or(ch);
                put_ch(&mut rows, &mut soft_wraps, &mut row, &mut col, shown, st);
            }
            if self.cursor >= self.value.len() {
                cur_x = col;
                cur_y = row;
            }
        }
        if cur_x >= w {
            cur_x = w - 1;
        }

        (rows, soft_wraps, cur_x, cur_y)
    }
}

impl Widget for TextInput {
    fn measure(&self, c: Constraints) -> Size {
        // Default unconstrained width matches Go `text_input.go:265` (40).
        let w = if c.max_w > 0 { c.max_w } else { 40 };
        let (rows, _, _, _) = self.build_layout(w, false);
        let mut h = rows.len();
        if self.max_lines > 0 && h > self.max_lines {
            h = self.max_lines;
        }
        if c.max_h > 0 {
            h = h.min(c.max_h);
        }
        Size { w, h: h.max(1) }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let width = r.w.max(1) as usize;
        let mut max_h = r.h.max(1) as usize;
        if self.max_lines > 0 && max_h > self.max_lines {
            max_h = self.max_lines;
        }
        let (rows, soft_wraps, cur_x, cur_y) = self.build_layout(width, ctx.focused);
        let total_lines = rows.len();
        let vis_h = total_lines.min(max_h);

        let mut scroll_row = self.scroll_row;
        if total_lines <= vis_h {
            scroll_row = 0;
        } else {
            if cur_y < scroll_row {
                scroll_row = cur_y;
            } else if cur_y >= scroll_row + vis_h {
                scroll_row = cur_y - vis_h + 1;
            }
            scroll_row = scroll_row.min(total_lines - vis_h);
        }
        self.scroll_row = scroll_row;

        let mut buf = CellBuf::new(width, vis_h);
        for y in 0..vis_h {
            let src = scroll_row + y;
            if src >= rows.len() {
                break;
            }
            for x in 0..width.min(rows[src].len()) {
                let mut cell = rows[src][x].clone();
                if x + 1 == width && soft_wraps[src] && y + 1 < vis_h {
                    cell.style = cell.style.add_attribute(CHAR_SOFT_WRAP);
                }
                buf.set(x as i32, y as i32, cell);
            }
        }
        ansi_frame(
            &buf,
            CursorPos {
                x: cur_x,
                y: cur_y.saturating_sub(scroll_row).min(vis_h.saturating_sub(1)),
                visible: ctx.focused,
            },
        )
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        match ev {
            Event::Paste(text) => {
                self.insert_str(text);
                true
            }
            Event::Key(ke) => {
                if ke.mods.ctrl && !ke.mods.alt {
                    match ke.code {
                        KeyCode::Char('a') => {
                            if self.ctrl_a_home && !ke.mods.shift {
                                self.move_cursor(0, false);
                            } else {
                                self.anchor = 0;
                                self.cursor = self.value.len();
                                self.selecting = !self.value.is_empty();
                            }
                            return true;
                        }
                        KeyCode::Char('e') => {
                            self.move_cursor(self.value.len(), ke.mods.shift);
                            return true;
                        }
                        KeyCode::Char('u') => {
                            self.value.drain(0..self.cursor);
                            self.cursor = 0;
                            self.anchor = 0;
                            self.selecting = false;
                            return true;
                        }
                        KeyCode::Char('k') => {
                            self.value.truncate(self.cursor);
                            self.anchor = self.cursor;
                            self.selecting = false;
                            return true;
                        }
                        KeyCode::Char('w') | KeyCode::Char('h') => {
                            let target = self.word_boundary(-1);
                            self.value.drain(target..self.cursor);
                            self.cursor = target;
                            self.anchor = target;
                            self.selecting = false;
                            return true;
                        }
                        KeyCode::Left => {
                            let t = self.word_boundary(-1);
                            self.move_cursor(t, ke.mods.shift);
                            return true;
                        }
                        KeyCode::Right => {
                            let t = self.word_boundary(1);
                            self.move_cursor(t, ke.mods.shift);
                            return true;
                        }
                        KeyCode::Char('p') => return self.recall_history(-1),
                        KeyCode::Char('n') => return self.recall_history(1),
                        _ => return false,
                    }
                }
                if ke.mods.alt && !ke.mods.ctrl {
                    match ke.code {
                        KeyCode::Char('b') | KeyCode::Left => {
                            let t = self.word_boundary(-1);
                            self.move_cursor(t, ke.mods.shift);
                            return true;
                        }
                        KeyCode::Char('f') | KeyCode::Right => {
                            let t = self.word_boundary(1);
                            self.move_cursor(t, ke.mods.shift);
                            return true;
                        }
                        KeyCode::Char('d') | KeyCode::Delete => {
                            let t = self.word_boundary(1);
                            self.value.drain(self.cursor..t);
                            self.anchor = self.cursor;
                            self.selecting = false;
                            return true;
                        }
                        KeyCode::Backspace => {
                            let t = self.word_boundary(-1);
                            self.value.drain(t..self.cursor);
                            self.cursor = t;
                            self.anchor = t;
                            self.selecting = false;
                            return true;
                        }
                        _ => return false,
                    }
                }
                match ke.code {
                    KeyCode::Enter => {
                        self.submitted = Some(self.value());
                        true
                    }
                    KeyCode::Left => {
                        self.move_cursor(self.cursor.saturating_sub(1), ke.mods.shift);
                        true
                    }
                    KeyCode::Right => {
                        self.move_cursor(self.cursor.saturating_add(1), ke.mods.shift);
                        true
                    }
                    KeyCode::Home => {
                        self.move_cursor(0, ke.mods.shift);
                        true
                    }
                    KeyCode::End => {
                        self.move_cursor(self.value.len(), ke.mods.shift);
                        true
                    }
                    KeyCode::Backspace => {
                        if !self.delete_selection() && self.cursor > 0 {
                            self.cursor -= 1;
                            self.value.remove(self.cursor);
                            self.anchor = self.cursor;
                        }
                        true
                    }
                    KeyCode::Delete => {
                        if !self.delete_selection() && self.cursor < self.value.len() {
                            self.value.remove(self.cursor);
                        }
                        true
                    }
                    KeyCode::Up => self.recall_history(-1),
                    KeyCode::Down => self.recall_history(1),
                    KeyCode::Char(c) => {
                        if !ke.text.is_empty() {
                            self.insert_str(&ke.text);
                        } else {
                            self.insert_str(&c.to_string());
                        }
                        true
                    }
                    _ => false,
                }
            }
            _ => false,
        }
    }
}
