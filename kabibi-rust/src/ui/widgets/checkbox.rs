//! `Checkbox` widget ported 1:1 from Go `kabibi/ui/widgets/checkbox.go`.

use crate::ui::terminal::{
    CHAR_BOLD, CHAR_DIM, CHAR_RESET_BACKGROUND_DEFAULT, CellBuf, Color, CursorPos, Rect, Style,
    str_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::label::{truncate_end, write_text};
use crate::ui::widgets::style_or;

#[derive(Copy, Clone, Debug, Default)]
pub struct CheckboxStyles {
    pub normal: Style,
    pub focused: Style,
    pub disabled: Style,
}

#[derive(Clone, Debug, Default)]
pub struct Checkbox {
    pub label: String,
    pub hotkey: Option<char>,
    pub checked: bool,
    pub disabled: bool,
    pub styles: CheckboxStyles,
}

impl Checkbox {
    pub fn new(label: impl Into<String>, checked: bool) -> Self {
        Self {
            label: label.into(),
            hotkey: None,
            checked,
            disabled: false,
            styles: CheckboxStyles::default(),
        }
    }
}

impl Widget for Checkbox {
    fn measure(&self, c: Constraints) -> Size {
        if c.max_h > 0 && c.max_h < 1 {
            return Size::default();
        }
        let mut width = str_display_width(&format!("[ ] {}", self.label));
        if c.max_w > 0 && width > c.max_w {
            width = c.max_w;
        }
        Size { w: width, h: 1 }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let mut buf = CellBuf::new(width, 1);
        if width == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let style = if self.disabled {
            style_or(
                self.styles.disabled,
                Style::new(
                    Color(0x8A95A5),
                    Color(0),
                    CHAR_DIM | CHAR_RESET_BACKGROUND_DEFAULT,
                ),
            )
        } else if ctx.focused {
            style_or(
                self.styles.focused,
                Style::new(Color(0x1A1F26), Color(0xFFD700), CHAR_BOLD),
            )
        } else {
            style_or(
                self.styles.normal,
                Style::new(Color(0xE5E5E5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
            )
        };
        let mark = if self.checked { "x" } else { " " };
        let line = truncate_end(&format!("[{mark}] {}", self.label), width);
        write_text(&mut buf, 0, 0, &line, style);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if self.disabled {
            return false;
        }
        let Event::Key(ke) = ev else {
            return false;
        };
        let toggle = match ke.code {
            KeyCode::Char(' ') if !ke.mods.ctrl && !ke.mods.alt => true,
            KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
                self.hotkey.is_some_and(|h| h.eq_ignore_ascii_case(&c))
            }
            _ => false,
        };
        if toggle {
            self.checked = !self.checked;
            return true;
        }
        false
    }
}
