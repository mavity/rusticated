//! `ProgressBar` widget ported 1:1 from Go `kabibi/ui/widgets/progress_bar.go`
//! (uses `B`/`KB`/`MB`/`GB` units matching Go `dialog.go:1825-1840`).

use crate::ui::terminal::{
    CHAR_RESET_BACKGROUND_DEFAULT, Cell, CellBuf, Color, CursorPos, Rect, Style, str_display_width,
};
use crate::ui::widget::{Constraints, Event, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::label::{middle_truncate, write_text};
use crate::ui::widgets::style_or;

fn percent(done: i64, total: i64) -> usize {
    if total <= 0 {
        return 0;
    }
    ((done.clamp(0, total) as f64 / total as f64) * 100.0).round() as usize
}

/// Formats bytes using Go `kabibi`'s `B` / `KB` / `MB` / `GB` labels.
pub fn format_human_bytes(bytes: i64) -> String {
    let b = bytes.max(0) as f64;
    if b < 1024.0 {
        format!("{} B", bytes.max(0))
    } else if b < 1024.0 * 1024.0 {
        format!("{:.1} KB", b / 1024.0)
    } else if b < 1024.0 * 1024.0 * 1024.0 {
        format!("{:.1} MB", b / (1024.0 * 1024.0))
    } else {
        format!("{:.1} GB", b / (1024.0 * 1024.0 * 1024.0))
    }
}

#[derive(Copy, Clone, Debug, Default)]
pub struct ProgressBarStyles {
    pub filled: Style,
    pub empty: Style,
    pub label: Style,
    pub metadata: Style,
}

#[derive(Clone, Debug, Default)]
pub struct ProgressBar {
    pub current: String,
    pub done: i64,
    pub total: i64,
    pub rate: i64,
    pub styles: ProgressBarStyles,
}

impl Widget for ProgressBar {
    fn measure(&self, c: Constraints) -> Size {
        let mut h = if self.current.is_empty() { 1 } else { 3 };
        if c.max_h > 0 && c.max_h < h {
            h = c.max_h;
        }
        Size { w: c.max_w, h }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let label_style = style_or(
            self.styles.label,
            Style::new(Color(0xE5E5E5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );
        let filled_style = style_or(
            self.styles.filled,
            Style::new(Color(0xFFD700), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );
        let empty_style = style_or(
            self.styles.empty,
            Style::new(Color(0x8A95A5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );
        let meta_style = style_or(
            self.styles.metadata,
            Style::new(Color(0x8A95A5), Color(0), CHAR_RESET_BACKGROUND_DEFAULT),
        );

        let draw_bar = |buf: &mut CellBuf, row: usize| {
            let pct = percent(self.done, self.total);
            let suffix = format!(" {pct:3}%");
            let bar_w = width.saturating_sub(str_display_width(&suffix));
            let filled = bar_w * pct / 100;
            for x in 0..bar_w {
                let (ch, st) = if x < filled {
                    ("█", filled_style)
                } else {
                    ("░", empty_style)
                };
                buf.set(
                    x as i32,
                    row as i32,
                    Cell {
                        grapheme: String::from(ch),
                        style: st,
                    },
                );
            }
            write_text(buf, bar_w, row, &suffix, label_style);
        };

        if height == 1 && self.current.is_empty() {
            draw_bar(&mut buf, 0);
            return ansi_frame(&buf, CursorPos::default());
        }
        write_text(
            &mut buf,
            0,
            0,
            &middle_truncate(&self.current, width),
            label_style,
        );
        if height > 1 {
            draw_bar(&mut buf, 1);
        }
        if height > 2 {
            let meta = format!(
                "{} / {}  {}/s",
                format_human_bytes(self.done),
                format_human_bytes(self.total),
                format_human_bytes(self.rate)
            );
            write_text(&mut buf, 0, 2, &middle_truncate(&meta, width), meta_style);
        }
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, _ev: &Event) -> bool {
        false
    }
}
