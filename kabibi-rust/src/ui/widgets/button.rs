//! `Button` and `ButtonRow` ported 1:1 from Go `kabibi/ui/widgets/button.go`
//! (exact 2-space gap between buttons matching `button.go:119`).

use crate::ui::terminal::{
    CHAR_BOLD, CHAR_DIM, CHAR_RESET_BACKGROUND_DEFAULT, CHAR_UNDERLINE, Cell, CellBuf, Color,
    CursorPos, Rect, Style, char_display_width, str_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, KeyEvent, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::style_or;

#[derive(Clone, Debug)]
pub struct Button {
    pub label: String,
    pub hotkey: Option<char>,
    pub disabled: bool,
    pub id: &'static str,
}

impl Button {
    pub fn new(id: &'static str, label: impl Into<String>, hotkey: Option<char>) -> Self {
        Self {
            label: label.into(),
            hotkey,
            disabled: false,
            id,
        }
    }
}

#[derive(Copy, Clone, Debug, Default)]
pub struct ButtonStyles {
    pub normal: Style,
    pub focused: Style,
    pub disabled: Style,
}

#[derive(Clone, Debug, Default)]
pub struct ButtonRow {
    pub buttons: Vec<Button>,
    pub index: usize,
    pub styles: ButtonStyles,
    pub activated: Option<&'static str>,
}

struct ButtonPlacement {
    index: usize,
    x: usize,
    y: usize,
    text: String,
    width: usize,
}

impl ButtonRow {
    pub fn new(buttons: Vec<Button>) -> Self {
        Self {
            buttons,
            index: 0,
            styles: ButtonStyles::default(),
            activated: None,
        }
    }

    pub fn take_activated(&mut self) -> Option<&'static str> {
        self.activated.take()
    }

    fn layout_buttons(&self, max_width: usize) -> (Vec<ButtonPlacement>, Size) {
        if self.buttons.is_empty() {
            return (Vec::new(), Size::default());
        }
        let mut placements = Vec::with_capacity(self.buttons.len());
        let mut x = 0usize;
        let mut y = 0usize;
        let mut max_row_w = 0usize;

        for (i, btn) in self.buttons.iter().enumerate() {
            let mut text = format!("[ {} ]", btn.label);
            let mut text_w = str_display_width(&text);
            if max_width > 0 && text_w > max_width {
                text = format!("[{}]", btn.label);
                text_w = str_display_width(&text);
            }
            if max_width > 0 && x > 0 && x + text_w > max_width {
                x = 0;
                y += 1;
            }
            let draw_w = if max_width > 0 {
                text_w.min(max_width.saturating_sub(x))
            } else {
                text_w
            };
            placements.push(ButtonPlacement {
                index: i,
                x,
                y,
                text,
                width: draw_w,
            });
            if x + draw_w > max_row_w {
                max_row_w = x + draw_w;
            }
            x += text_w + 2; // exact match to Go `button.go:119`
        }

        if max_width > 0 {
            let total_rows = y + 1;
            let mut row_widths = vec![0usize; total_rows];
            for p in &placements {
                let end = p.x + p.width;
                if end > row_widths[p.y] {
                    row_widths[p.y] = end;
                }
            }
            for p in &mut placements {
                let rw = row_widths[p.y];
                if max_width > rw {
                    p.x += (max_width - rw) / 2;
                }
            }
        }

        (
            placements,
            Size {
                w: max_row_w,
                h: y + 1,
            },
        )
    }

    fn move_sel(&mut self, delta: isize) {
        let len = self.buttons.len();
        if len == 0 {
            return;
        }
        for _ in 0..len {
            let next = ((self.index as isize + delta).rem_euclid(len as isize)) as usize;
            self.index = next;
            if !self.buttons[next].disabled {
                break;
            }
        }
    }

    pub fn activate_hotkey(&mut self, ke: &KeyEvent) -> bool {
        if ke.mods.ctrl || ke.mods.alt {
            return false;
        }
        let KeyCode::Char(c) = ke.code else {
            return false;
        };
        for (i, btn) in self.buttons.iter().enumerate() {
            if !btn.disabled
                && btn.hotkey.is_some_and(|h| h.eq_ignore_ascii_case(&c))
            {
                self.index = i;
                self.activated = Some(btn.id);
                return true;
            }
        }
        false
    }
}

impl Widget for ButtonRow {
    fn measure(&self, c: Constraints) -> Size {
        let (_, mut sz) = self.layout_buttons(c.max_w);
        if c.max_w > 0 && sz.w > c.max_w {
            sz.w = c.max_w;
        }
        if c.max_h > 0 && sz.h > c.max_h {
            sz.h = c.max_h;
        }
        sz
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let normal = style_or(
            self.styles.normal,
            Style::new(Color(0xE5E5E5), Color(0x3D4856), 0),
        );
        let focused = style_or(
            self.styles.focused,
            Style::new(Color(0x1A1F26), Color(0xFFD700), CHAR_BOLD),
        );
        let disabled = style_or(
            self.styles.disabled,
            Style::new(
                Color(0x8A95A5),
                Color(0),
                CHAR_DIM | CHAR_RESET_BACKGROUND_DEFAULT,
            ),
        );
        let (placements, _) = self.layout_buttons(width);
        for p in placements {
            if p.y >= height {
                break;
            }
            let btn = &self.buttons[p.index];
            let style = if btn.disabled {
                disabled
            } else if p.index == self.index && ctx.focused {
                focused
            } else {
                normal
            };
            let prefix_offset = if p.text.starts_with("[ ") { 2 } else { 1 };
            let label_hotkey = btn.hotkey.and_then(|hk| {
                btn.label
                    .chars()
                    .position(|c| c.eq_ignore_ascii_case(&hk))
                    .map(|pos| pos + prefix_offset)
            });

            let mut col = p.x;
            for (text_idx, ch) in p.text.chars().enumerate() {
                let rw = char_display_width(ch).max(1);
                if col + rw > width {
                    break;
                }
                let cell_style = if label_hotkey == Some(text_idx) {
                    style.add_attribute(CHAR_UNDERLINE)
                } else {
                    style
                };
                buf.set(
                    col as i32,
                    p.y as i32,
                    Cell {
                        grapheme: ch.to_string(),
                        style: cell_style,
                    },
                );
                if rw == 2 {
                    buf.set(
                        (col + 1) as i32,
                        p.y as i32,
                        Cell {
                            grapheme: String::new(),
                            style: cell_style,
                        },
                    );
                }
                col += rw;
            }
        }
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if self.buttons.is_empty() {
            return false;
        }
        let Event::Key(ke) = ev else {
            return false;
        };
        match ke.code {
            KeyCode::Left | KeyCode::Up | KeyCode::BackTab => {
                self.move_sel(-1);
                true
            }
            KeyCode::Right | KeyCode::Down | KeyCode::Tab => {
                self.move_sel(1);
                true
            }
            KeyCode::Enter | KeyCode::Char(' ') => {
                if let Some(btn) = self.buttons.get(self.index) {
                    if !btn.disabled {
                        self.activated = Some(btn.id);
                    }
                }
                true
            }
            _ => self.activate_hotkey(ke),
        }
    }
}
