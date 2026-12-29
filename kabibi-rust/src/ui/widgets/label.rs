#![allow(dead_code)]
//! `Label` and `TextBlock` widgets ported 1:1 from Go `kabibi/ui/widgets/label.go`.

use crate::ui::terminal::{
    CellBuf, CursorPos, Rect, Style, char_display_width, str_display_width,
};
use crate::ui::widget::{Constraints, Event, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::style_or;

/// Truncates `s` to fit within `max_width` display columns, appending `…` if clipped.
pub fn truncate_end(s: &str, max_width: usize) -> String {
    if max_width == 0 {
        return String::new();
    }
    if str_display_width(s) <= max_width {
        return s.to_string();
    }
    if max_width == 1 {
        return String::from("…");
    }
    let mut out = String::new();
    let mut w = 0usize;
    for ch in s.chars() {
        let cw = char_display_width(ch);
        if w + cw > max_width - 1 {
            break;
        }
        out.push(ch);
        w += cw;
    }
    out.push('…');
    out
}

/// Middle-truncates `s` (e.g. long paths) to fit within `max_width` columns.
pub fn middle_truncate(s: &str, max_width: usize) -> String {
    if max_width == 0 {
        return String::new();
    }
    if str_display_width(s) <= max_width {
        return s.to_string();
    }
    if max_width <= 3 {
        return truncate_end(s, max_width);
    }
    let chars: Vec<char> = s.chars().collect();
    let left_budget = (max_width - 1) / 2;
    let right_budget = max_width - 1 - left_budget;
    let mut left = String::new();
    let mut lw = 0usize;
    for &c in &chars {
        let cw = char_display_width(c);
        if lw + cw > left_budget {
            break;
        }
        left.push(c);
        lw += cw;
    }
    let mut right_chars = Vec::new();
    let mut rw = 0usize;
    for &c in chars.iter().rev() {
        let cw = char_display_width(c);
        if rw + cw > right_budget {
            break;
        }
        right_chars.push(c);
        rw += cw;
    }
    right_chars.reverse();
    let right: String = right_chars.into_iter().collect();
    format!("{left}…{right}")
}

/// Writes `text` into `buf` at `(x, y)` with `style`.
pub fn write_text(buf: &mut CellBuf, x: usize, y: usize, text: &str, style: Style) -> usize {
    buf.write_str(x, y, text, style)
}

/// Word-wraps `text` into lines of at most `width` columns.
pub fn wrap_text(text: &str, width: usize) -> Vec<String> {
    let w = width.max(1);
    let mut rows = Vec::new();
    for para in text.split('\n') {
        let words: Vec<&str> = para.split_whitespace().collect();
        if words.is_empty() {
            rows.push(String::new());
            continue;
        }
        let mut line = String::new();
        for word in words {
            if line.is_empty() {
                line = truncate_end(word, w);
                continue;
            }
            let cand = format!("{line} {word}");
            if str_display_width(&cand) <= w {
                line = cand;
            } else {
                rows.push(line);
                line = truncate_end(word, w);
            }
        }
        rows.push(line);
    }
    rows
}

#[derive(Clone, Debug, Default)]
pub struct Label {
    pub text: String,
    pub style: Style,
}

impl Label {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            style: Style(0),
        }
    }
}

impl Widget for Label {
    fn measure(&self, c: Constraints) -> Size {
        if c.max_h > 0 && c.max_h < 1 {
            return Size::default();
        }
        let mut width = str_display_width(&self.text);
        if c.max_w > 0 && width > c.max_w {
            width = c.max_w;
        }
        Size { w: width, h: 1 }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let style = style_or(self.style, Style::reset_default());
        write_text(&mut buf, 0, 0, &truncate_end(&self.text, width), style);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, _ev: &Event) -> bool {
        false
    }
}

#[derive(Clone, Debug, Default)]
pub struct TextBlock {
    pub text: String,
    pub style: Style,
}

impl TextBlock {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            style: Style(0),
        }
    }
}

impl Widget for TextBlock {
    fn measure(&self, c: Constraints) -> Size {
        if c.max_h > 0 && c.max_h < 1 {
            return Size::default();
        }
        let wrap_w = if c.max_w > 0 {
            c.max_w
        } else {
            self.text
                .split('\n')
                .map(str_display_width)
                .max()
                .unwrap_or(1)
                .max(1)
        };
        let lines = wrap_text(&self.text, wrap_w);
        let mut max_w = lines.iter().map(|l| str_display_width(l)).max().unwrap_or(0);
        if c.max_w > 0 && max_w > c.max_w {
            max_w = c.max_w;
        }
        let mut height = lines.len();
        if c.max_h > 0 && height > c.max_h {
            height = c.max_h;
        }
        Size {
            w: max_w,
            h: height,
        }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let style = style_or(self.style, Style::reset_default());
        let lines = wrap_text(&self.text, width);
        for (y, line) in lines.iter().take(height).enumerate() {
            let text = if y + 1 == height && lines.len() > height {
                truncate_end(&format!("{line}…"), width)
            } else {
                truncate_end(line, width)
            };
            write_text(&mut buf, 0, y, &text, style);
        }
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, _ev: &Event) -> bool {
        false
    }
}
