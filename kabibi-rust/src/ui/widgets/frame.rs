//! `Frame` container widget ported 1:1 from Go `kabibi/ui/widgets/frame.go`.

use crate::ui::terminal::{
    CHAR_BOLD, CHAR_RESET_BACKGROUND_DEFAULT, Cell, CellBuf, Color, CursorPos, Rect, Style,
    Terminal, str_display_width,
};
use crate::ui::widget::{Constraints, Event, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::label::{truncate_end, write_text};
use crate::ui::widgets::style_or;

#[derive(Copy, Clone, Debug, Default)]
pub struct FrameStyles {
    pub border: Style,
    pub title: Style,
    pub fill: Style,
}

pub struct Frame {
    pub title: String,
    pub child: Option<Box<dyn Widget>>,
    pub padding_x: usize,
    pub padding_y: usize,
    pub styles: FrameStyles,
    compositor: Terminal,
}

impl Frame {
    pub fn new(title: impl Into<String>, child: Box<dyn Widget>) -> Self {
        Self {
            title: title.into(),
            child: Some(child),
            padding_x: 0,
            padding_y: 0,
            styles: FrameStyles::default(),
            compositor: Terminal::new(1, 1),
        }
    }
}

impl Widget for Frame {
    fn measure(&self, c: Constraints) -> Size {
        if (c.max_w > 0 && c.max_w < 2) || (c.max_h > 0 && c.max_h < 2) {
            return match &self.child {
                Some(ch) => ch.measure(c),
                None => Size {
                    w: c.max_w,
                    h: c.max_h,
                },
            };
        }
        let mut border_w = 2 + self.padding_x * 2;
        let mut border_h = 2 + self.padding_y * 2;
        if c.max_w > 0 && c.max_w <= border_w {
            border_w = 2;
        }
        if c.max_h > 0 && c.max_h <= border_h {
            border_h = 2;
        }
        let child_max_w = if c.max_w > 0 {
            c.max_w.saturating_sub(border_w).max(1)
        } else {
            0
        };
        let child_max_h = if c.max_h > 0 {
            c.max_h.saturating_sub(border_h).max(1)
        } else {
            0
        };
        let child_sz = self
            .child
            .as_ref()
            .map(|ch| {
                ch.measure(Constraints {
                    max_w: child_max_w,
                    max_h: child_max_h,
                })
            })
            .unwrap_or_default();
        let title_w = if self.title.is_empty() {
            0
        } else {
            str_display_width(&self.title) + 4
        };
        let mut total_w = (child_sz.w + border_w).max(title_w);
        let mut total_h = child_sz.h + border_h;
        if c.max_w > 0 && total_w > c.max_w {
            total_w = c.max_w;
        }
        if c.max_h > 0 && total_h > c.max_h {
            total_h = c.max_h;
        }
        Size {
            w: total_w,
            h: total_h,
        }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        if self.styles.fill.0 != 0 {
            buf.fill(
                Rect {
                    x: 0,
                    y: 0,
                    w: width as i32,
                    h: height as i32,
                },
                &Cell {
                    grapheme: String::from(" "),
                    style: self.styles.fill,
                },
            );
        }
        if width < 2 || height < 2 {
            let cur = if let Some(ch) = self.child.as_mut() {
                let child_ansi = ch.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: width as i32,
                        h: height as i32,
                    },
                    ctx,
                );
                ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: 0,
                        y: 0,
                        w: width as i32,
                        h: height as i32,
                    },
                    &child_ansi,
                )
            } else {
                CursorPos::default()
            };
            return ansi_frame(&buf, cur);
        }
        let border_style = style_or(
            self.styles.border,
            Style::new(Color(0x8A95A5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );
        let title_style = style_or(
            self.styles.title,
            Style::new(
                Color(0xFFD700),
                Color(0),
                CHAR_BOLD | CHAR_RESET_BACKGROUND_DEFAULT,
            ),
        );
        for x in 1..(width - 1) {
            buf.set(x as i32, 0, Cell { grapheme: String::from("─"), style: border_style });
            buf.set(x as i32, (height - 1) as i32, Cell { grapheme: String::from("─"), style: border_style });
        }
        for y in 1..(height - 1) {
            buf.set(0, y as i32, Cell { grapheme: String::from("│"), style: border_style });
            buf.set((width - 1) as i32, y as i32, Cell { grapheme: String::from("│"), style: border_style });
        }
        buf.set(0, 0, Cell { grapheme: String::from("╭"), style: border_style });
        buf.set((width - 1) as i32, 0, Cell { grapheme: String::from("╮"), style: border_style });
        buf.set(0, (height - 1) as i32, Cell { grapheme: String::from("╰"), style: border_style });
        buf.set((width - 1) as i32, (height - 1) as i32, Cell { grapheme: String::from("╯"), style: border_style });
        if !self.title.is_empty() && width > 4 {
            let t = format!(" {} ", truncate_end(&self.title, width - 4));
            write_text(&mut buf, 2, 0, &t, title_style);
        }

        let pad_x = if width <= 2 + self.padding_x * 2 { 0 } else { self.padding_x };
        let pad_y = if height <= 2 + self.padding_y * 2 { 0 } else { self.padding_y };
        let inner = Rect {
            x: (1 + pad_x) as i32,
            y: (1 + pad_y) as i32,
            w: width.saturating_sub(2 + pad_x * 2) as i32,
            h: height.saturating_sub(2 + pad_y * 2) as i32,
        };
        let mut cursor = CursorPos::default();
        if let Some(ch) = self.child.as_mut() {
            if inner.w > 0 && inner.h > 0 {
                let child_ansi = ch.render(
                    Rect { x: 0, y: 0, w: inner.w, h: inner.h },
                    ctx,
                );
                cursor = ctx.composite_ansi(&mut buf, &mut self.compositor, inner, &child_ansi);
            }
        }
        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        self.child.as_mut().is_some_and(|ch| ch.handle_event(ev))
    }
}
