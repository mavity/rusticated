//! Recursive `Grid` and `Frame` modal layout containers matching `kabibi/docs/widgets.md`.

use crate::ui::cellbuf::{Cell, CellBuf, STYLE_BOLD, Style};
use crate::ui::widget::{Constraints, CursorPos, Event, Rect, RenderContext, Size, Widget};
use crate::ui::widgets::{THEME_BG, THEME_FG, THEME_GOLD};

/// Sizing policy for a `Grid` row or column track.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrackKind {
    /// Measure children automatically.
    Auto,
    /// Fixed number of terminal cells.
    Fixed,
    /// Proportional share of remaining space.
    Fraction,
}

/// One row or column definition in a [`Grid`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Track {
    /// Sizing policy.
    pub kind: TrackKind,
    /// Cell count for `Fixed`, or weight for `Fraction`.
    pub value: usize,
}

impl Track {
    /// Creates an auto-sized track.
    pub const fn auto() -> Self {
        Self { kind: TrackKind::Auto, value: 0 }
    }

    /// Creates a fixed-size track in terminal cells.
    pub const fn fixed(value: usize) -> Self {
        Self { kind: TrackKind::Fixed, value }
    }

    /// Creates a fractional-weight track.
    pub const fn fraction(weight: usize) -> Self {
        Self {
            kind: TrackKind::Fraction,
            value: if weight == 0 { 1 } else { weight },
        }
    }
}

/// Placed child widget inside a [`Grid`].
pub struct GridChild {
    /// Starting row index.
    pub row: usize,
    /// Starting column index.
    pub col: usize,
    /// Number of rows spanned.
    pub row_span: usize,
    /// Number of columns spanned.
    pub col_span: usize,
    /// Child widget instance.
    pub child: Box<dyn Widget>,
}

/// Explicit row/column layout container with `squeeze_auto_tracks` shortage handling.
pub struct Grid {
    /// Row tracks.
    pub rows: Vec<Track>,
    /// Column tracks.
    pub cols: Vec<Track>,
    /// Child widgets.
    pub children: Vec<GridChild>,
    /// Currently focused child index (if any).
    pub focused_child: Option<usize>,
}

impl Grid {
    /// Creates a new `Grid` with explicit row and column tracks.
    pub fn new(rows: Vec<Track>, cols: Vec<Track>, children: Vec<GridChild>) -> Self {
        Self {
            rows,
            cols,
            children,
            focused_child: None,
        }
    }

    /// Computes final column widths, squeezing `Auto` tracks when space is tight.
    pub fn resolve_col_widths(&self, avail_w: usize) -> Vec<usize> {
        let mut sizes = vec![0usize; self.cols.len()];
        let mut auto_indices = Vec::new();
        let mut frac_weight = 0usize;

        for (i, tr) in self.cols.iter().enumerate() {
            match tr.kind {
                TrackKind::Fixed => sizes[i] = tr.value,
                TrackKind::Auto => {
                    auto_indices.push(i);
                    let measured = self
                        .children
                        .iter()
                        .filter(|ch| ch.col == i && ch.col_span <= 1)
                        .map(|ch| ch.child.measure(Constraints::loose(avail_w, usize::MAX)).width)
                        .max()
                        .unwrap_or(0);
                    sizes[i] = measured;
                }
                TrackKind::Fraction => frac_weight += tr.value.max(1),
            }
        }

        let used: usize = sizes.iter().sum();
        if used > avail_w {
            squeeze_auto_tracks(&mut sizes, &auto_indices, used - avail_w);
        } else if frac_weight > 0 {
            let rem = avail_w - used;
            for (i, tr) in self.cols.iter().enumerate() {
                if tr.kind == TrackKind::Fraction {
                    sizes[i] = rem * tr.value.max(1) / frac_weight;
                }
            }
        }
        sizes
    }

    /// Computes final row heights, squeezing `Auto` tracks when space is tight.
    pub fn resolve_row_heights(&self, avail_h: usize, col_widths: &[usize]) -> Vec<usize> {
        let mut sizes = vec![0usize; self.rows.len()];
        let mut auto_indices = Vec::new();
        let mut frac_weight = 0usize;

        for (i, tr) in self.rows.iter().enumerate() {
            match tr.kind {
                TrackKind::Fixed => sizes[i] = tr.value,
                TrackKind::Auto => {
                    auto_indices.push(i);
                    let measured = self
                        .children
                        .iter()
                        .filter(|ch| ch.row == i && ch.row_span <= 1)
                        .map(|ch| {
                            let w = col_widths.get(ch.col).copied().unwrap_or(0);
                            ch.child.measure(Constraints::loose(w, avail_h)).height
                        })
                        .max()
                        .unwrap_or(1);
                    sizes[i] = measured;
                }
                TrackKind::Fraction => frac_weight += tr.value.max(1),
            }
        }

        let used: usize = sizes.iter().sum();
        if used > avail_h {
            squeeze_auto_tracks(&mut sizes, &auto_indices, used - avail_h);
        } else if frac_weight > 0 {
            let rem = avail_h - used;
            for (i, tr) in self.rows.iter().enumerate() {
                if tr.kind == TrackKind::Fraction {
                    sizes[i] = rem * tr.value.max(1) / frac_weight;
                }
            }
        }
        sizes
    }
}

/// Shrinks `Auto` tracks evenly until `deficit` cells are reclaimed.
pub fn squeeze_auto_tracks(sizes: &mut [usize], auto_indices: &[usize], mut deficit: usize) {
    while deficit > 0 {
        let mut shrank = false;
        for &idx in auto_indices {
            if deficit == 0 {
                break;
            }
            if let Some(slot) = sizes.get_mut(idx) {
                if *slot > 0 {
                    *slot -= 1;
                    deficit -= 1;
                    shrank = true;
                }
            }
        }
        if !shrank {
            break;
        }
    }
}

/// Computes `stableDialogWidth` (`avail_w * 3 / 4`, clamped to `[min_w, max_w]` and `avail_w`).
pub fn stable_dialog_width(avail_w: usize, min_w: usize, max_w: usize) -> usize {
    let preferred = (avail_w * 3) / 4;
    preferred.clamp(min_w, max_w).min(avail_w)
}

impl Widget for Grid {
    fn measure(&self, c: Constraints) -> Size {
        let col_widths = self.resolve_col_widths(c.max_w);
        let row_heights = self.resolve_row_heights(c.max_h, &col_widths);
        Size {
            width: col_widths.iter().sum::<usize>().min(c.max_w).max(c.min_w),
            height: row_heights.iter().sum::<usize>().min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let bg = Style { fg: THEME_FG, bg: THEME_BG, flags: 0 };
        let mut buf = CellBuf::filled(r.width, r.height, bg);
        let col_widths = self.resolve_col_widths(r.width);
        let row_heights = self.resolve_row_heights(r.height, &col_widths);

        let mut cursor = CursorPos::default();
        for (idx, item) in self.children.iter().enumerate() {
            let x: usize = col_widths.iter().take(item.col).sum();
            let y: usize = row_heights.iter().take(item.row).sum();
            let w: usize = col_widths
                .iter()
                .skip(item.col)
                .take(item.col_span.max(1))
                .sum();
            let h: usize = row_heights
                .iter()
                .skip(item.row)
                .take(item.row_span.max(1))
                .sum();
            if w == 0 || h == 0 || x >= r.width || y >= r.height {
                continue;
            }
            let is_focused = ctx.focused && self.focused_child == Some(idx);
            let (child_buf, child_cur) = item.child.render(
                Rect { x: 0, y: 0, width: w, height: h },
                RenderContext { focused: is_focused, ..ctx },
            );
            buf.blit(&child_buf, x, y);
            if is_focused && child_cur.visible {
                cursor = CursorPos {
                    x: x + child_cur.x,
                    y: y + child_cur.y,
                    visible: true,
                };
            }
        }
        (buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Some(idx) = self.focused_child {
            if let Some(item) = self.children.get_mut(idx) {
                return item.child.handle_event(ev);
            }
        }
        false
    }
}

/// Bordered title frame container wrapping one child widget.
pub struct Frame {
    /// Optional centered title displayed in the top border.
    pub title: String,
    /// Wrapped child widget.
    pub child: Box<dyn Widget>,
}

impl Frame {
    /// Creates a new bordered frame with default dark-gray / gold theme.
    pub fn new(title: impl Into<String>, child: Box<dyn Widget>) -> Self {
        Self {
            title: title.into(),
            child,
        }
    }
}

impl Widget for Frame {
    fn measure(&self, c: Constraints) -> Size {
        let inner = self.child.measure(Constraints::loose(
            c.max_w.saturating_sub(2),
            c.max_h.saturating_sub(2),
        ));
        Size {
            width: (inner.width + 2).min(c.max_w).max(c.min_w),
            height: (inner.height + 2).min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let border_style = Style { fg: THEME_GOLD, bg: THEME_BG, flags: 0 };
        let title_style = Style { fg: THEME_GOLD, bg: THEME_BG, flags: STYLE_BOLD };
        let mut buf = CellBuf::filled(r.width, r.height, border_style);
        if r.width < 2 || r.height < 2 {
            return (buf, CursorPos::default());
        }

        buf.set(0, 0, Cell { ch: '┌', style: border_style });
        buf.set(r.width - 1, 0, Cell { ch: '┐', style: border_style });
        buf.set(0, r.height - 1, Cell { ch: '└', style: border_style });
        buf.set(r.width - 1, r.height - 1, Cell { ch: '┘', style: border_style });
        for x in 1..(r.width - 1) {
            buf.set(x, 0, Cell { ch: '─', style: border_style });
            buf.set(x, r.height - 1, Cell { ch: '─', style: border_style });
        }
        for y in 1..(r.height - 1) {
            buf.set(0, y, Cell { ch: '│', style: border_style });
            buf.set(r.width - 1, y, Cell { ch: '│', style: border_style });
        }
        if !self.title.is_empty() {
            let label = format!(" {} ", self.title);
            let label_w = label.chars().count();
            let start_x = r.width.saturating_sub(label_w) / 2;
            buf.write_str(start_x.max(1), 0, &label, title_style);
        }

        let (inner_buf, inner_cur) = self.child.render(
            Rect {
                x: 0,
                y: 0,
                width: r.width - 2,
                height: r.height - 2,
            },
            ctx,
        );
        buf.blit(&inner_buf, 1, 1);
        let cursor = if inner_cur.visible {
            CursorPos {
                x: inner_cur.x + 1,
                y: inner_cur.y + 1,
                visible: true,
            }
        } else {
            CursorPos::default()
        };
        (buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        self.child.handle_event(ev)
    }
}
