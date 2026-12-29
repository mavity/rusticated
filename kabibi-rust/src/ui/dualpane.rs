//! Dual-pane Commander file manager widget ported from Go `kabibi/ui/filemanager/`.
//!
//! Composes `left: FilePaneWidget` and `right: FilePaneWidget` sharing a single
//! center divider (`┬`, `│`, `┼`, `┴`), routing `Tab` pane switching and all
//! navigation/marking/search/open events through `Widget::handle_event`.

use crate::ui::filepane::{COLOR_BLUE, COLOR_GRAY, FilePaneWidget, PaneAction};
use crate::ui::terminal::{Cell, CellBuf, CursorPos, Rect, Style};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};

/// Composes two side-by-side `FilePaneWidget`s sharing a single center border column.
pub struct DualPaneWidget {
    pub left: FilePaneWidget,
    pub right: FilePaneWidget,
    /// `0` = left pane active, `1` = right pane active.
    pub active_pane: usize,
}

impl DualPaneWidget {
    pub fn new(left_dir: &str, right_dir: &str) -> Self {
        Self {
            left: FilePaneWidget::new(left_dir),
            right: FilePaneWidget::new(right_dir),
            active_pane: 0,
        }
    }

    pub fn active(&self) -> &FilePaneWidget {
        if self.active_pane == 0 {
            &self.left
        } else {
            &self.right
        }
    }

    pub fn active_mut(&mut self) -> &mut FilePaneWidget {
        if self.active_pane == 0 {
            &mut self.left
        } else {
            &mut self.right
        }
    }

    pub fn inactive(&self) -> &FilePaneWidget {
        if self.active_pane == 0 {
            &self.right
        } else {
            &self.left
        }
    }

    pub fn toggle_pane(&mut self) {
        self.active_pane = 1 - self.active_pane;
    }

    pub fn drain_active_actions(&mut self) -> Vec<PaneAction> {
        self.active_mut().drain_actions()
    }
}

impl Widget for DualPaneWidget {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: c.max_w,
            h: c.max_h,
        }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let w = r.w.max(0) as usize;
        let h = r.h.max(0) as usize;
        let mut buf = CellBuf::new(w, h);
        if w < 5 || h < 4 {
            return ansi_frame(&buf, CursorPos::default());
        }

        // Exact Go `DualPaneWidget` split (`filepane_widget.go:2204-2339`):
        // At w=80: leftW=39 (cols 0..38), shared divider at col 39, rightW=40 (cols 40..79).
        let mid = w.saturating_sub(1) / 2;
        let left_w = mid;
        let right_w = w.saturating_sub(mid + 1);
        let left_focused = ctx.focused && self.active_pane == 0;
        let right_focused = ctx.focused && self.active_pane == 1;

        let left_buf = self.left.render_buf(left_w + 1, h, left_focused);
        let right_buf = self.right.render_buf(right_w + 1, h, right_focused);

        buf.blit(&left_buf, 0, 0);
        buf.blit(&right_buf, mid as i32, 0);

        let border_style = Style::new(COLOR_GRAY, COLOR_BLUE, 0);
        buf.set(
            mid as i32,
            0,
            Cell {
                grapheme: String::from("┬"),
                style: border_style,
            },
        );
        for y in 1..(h - 1) {
            let left_g = if mid > 0 {
                buf.get((mid - 1) as i32, y as i32).grapheme
            } else {
                String::new()
            };
            let right_g = if mid + 1 < w {
                buf.get((mid + 1) as i32, y as i32).grapheme
            } else {
                String::new()
            };
            let joins_left = left_g == "─";
            let joins_right = right_g == "─";
            let g = match (joins_left, joins_right) {
                (true, true) => "┼",
                (true, false) => "┤",
                (false, true) => "├",
                (false, false) => "│",
            };
            buf.set(
                mid as i32,
                y as i32,
                Cell {
                    grapheme: String::from(g),
                    style: border_style,
                },
            );
        }
        buf.set(
            mid as i32,
            (h - 1) as i32,
            Cell {
                grapheme: String::from("┴"),
                style: border_style,
            },
        );

        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::Key(ke) = ev {
            if ke.code == KeyCode::Tab && !ke.mods.ctrl && !ke.mods.alt {
                self.toggle_pane();
                return true;
            }
        }
        self.active_mut().handle_event(ev)
    }
}
