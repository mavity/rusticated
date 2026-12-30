//! Interactive `--More--` pager overlay ported from Go `kabibi/ui/shell/pager.go`.

use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, char_display_width, from_ansi_string,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};

/// Interactive `--More--` pager widget supporting ANSI-styled lines, live streaming chunks,
/// scrolling, and `/` search.
pub struct PagerWidget {
    pub title: String,
    pub content: String,
    pub streaming: bool,
    pub scroll: usize,
    pub search_active: bool,
    pub search_query: String,
    pub closed: bool,
    last_height: usize,
}

impl PagerWidget {
    pub fn new(title: impl Into<String>, content: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            content: content.into(),
            streaming: false,
            scroll: 0,
            search_active: false,
            search_query: String::new(),
            closed: false,
            last_height: 24,
        }
    }

    /// Creates a streaming pager that accepts incremental chunks via [`PagerWidget::append_chunk`].
    pub fn new_streaming(title: impl Into<String>) -> Self {
        let mut p = Self::new(title, String::new());
        p.streaming = true;
        p
    }

    /// Appends a live chunk of ANSI text into the streaming pager.
    pub fn append_chunk(&mut self, chunk: &str) {
        self.content.push_str(chunk);
    }

    /// Marks the upstream stream finished.
    pub fn finish_stream(&mut self) {
        self.streaming = false;
    }

    pub fn render_cellbuf(&mut self, width: usize, height: usize) -> CellBuf {
        self.last_height = height.max(1);
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return buf;
        }
        let body_h = height.saturating_sub(1).max(1);
        let rendered = from_ansi_string(&self.content, width);
        let total = rendered.height.max(1);
        let max_scroll = total.saturating_sub(body_h);
        if self.scroll > max_scroll {
            self.scroll = max_scroll;
        }

        for vr in 0..body_h {
            let src_y = self.scroll + vr;
            if src_y >= rendered.height {
                break;
            }
            for x in 0..width {
                let cell = rendered.get(x as i32, src_y as i32);
                buf.set(x as i32, vr as i32, cell);
            }
        }

        if height >= 2 {
            let sy = (height - 1) as i32;
            let bar_style = Style::new(Color(0x111827), Color(0xFFD700), CHAR_BOLD);
            for x in 0..width {
                buf.set(
                    x as i32,
                    sy,
                    Cell {
                        grapheme: String::from(" "),
                        style: bar_style,
                    },
                );
            }
            let pct = if total <= body_h {
                100
            } else {
                (((self.scroll + body_h).min(total)) * 100) / total
            };
            let status = if self.search_active {
                format!(" /{}  [Enter:find Esc:cancel]", self.search_query)
            } else if self.streaming {
                format!(
                    " --More-- (streaming {pct}%) {}  [Space:page  j/k:scroll  /:find  q:quit]",
                    self.title
                )
            } else {
                format!(
                    " --More-- ({pct}%) {}  [Space:page  Enter/j:line  b/k:up  /:find  q:quit]",
                    self.title
                )
            };
            let mut x = 0usize;
            for ch in status.chars() {
                let cw = char_display_width(ch).max(1);
                if x + cw > width {
                    break;
                }
                buf.set(
                    x as i32,
                    sy,
                    Cell {
                        grapheme: ch.to_string(),
                        style: bar_style,
                    },
                );
                x += cw;
            }
        }
        buf
    }

    fn jump_search(&mut self) {
        if self.search_query.is_empty() {
            return;
        }
        let needle = self.search_query.to_lowercase();
        let lines: Vec<&str> = self.content.lines().collect();
        for (idx, line) in lines.iter().enumerate().skip(self.scroll + 1) {
            if line.to_lowercase().contains(&needle) {
                self.scroll = idx;
                return;
            }
        }
        for (idx, line) in lines.iter().enumerate().take(self.scroll + 1) {
            if line.to_lowercase().contains(&needle) {
                self.scroll = idx;
                return;
            }
        }
    }
}

impl Widget for PagerWidget {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: if c.max_w > 0 { c.max_w } else { 80 },
            h: if c.max_h > 0 { c.max_h } else { 24 },
        }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let buf = self.render_cellbuf(r.w.max(1) as usize, r.h.max(1) as usize);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::Mouse(me) = ev {
            match me.button {
                crate::ui::widget::MouseButton::WheelUp => {
                    self.scroll = self.scroll.saturating_sub(3);
                    return true;
                }
                crate::ui::widget::MouseButton::WheelDown => {
                    self.scroll = self.scroll.saturating_add(3);
                    return true;
                }
                _ => return false,
            }
        }
        let Event::Key(ke) = ev else {
            return false;
        };
        if self.search_active {
            match ke.code {
                KeyCode::Esc => {
                    self.search_active = false;
                }
                KeyCode::Enter => {
                    self.search_active = false;
                    self.jump_search();
                }
                KeyCode::Backspace => {
                    self.search_query.pop();
                }
                KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
                    self.search_query.push(c);
                }
                _ => {}
            }
            return true;
        }

        let page = self.last_height.saturating_sub(2).max(1);
        match ke.code {
            KeyCode::Char('q' | 'Q') | KeyCode::Esc => {
                self.closed = true;
            }
            KeyCode::Char(' ') | KeyCode::PageDown => {
                self.scroll = self.scroll.saturating_add(page);
            }
            KeyCode::Char('b' | 'B') | KeyCode::PageUp => {
                self.scroll = self.scroll.saturating_sub(page);
            }
            KeyCode::Enter | KeyCode::Down | KeyCode::Char('j') => {
                self.scroll = self.scroll.saturating_add(1);
            }
            KeyCode::Up | KeyCode::Char('k') => {
                self.scroll = self.scroll.saturating_sub(1);
            }
            KeyCode::Home | KeyCode::Char('g') => {
                self.scroll = 0;
            }
            KeyCode::End | KeyCode::Char('G') => {
                self.scroll = usize::MAX / 2;
            }
            KeyCode::Char('/') => {
                self.search_active = true;
                self.search_query.clear();
            }
            KeyCode::Char('n') => {
                self.jump_search();
            }
            _ => {}
        }
        true
    }
}
