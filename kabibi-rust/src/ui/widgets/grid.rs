#![allow(dead_code)]
//! `Grid` layout container ported 1:1 from Go `kabibi/ui/widgets/grid.go`
//! (round-robin fraction remainder distribution matching `grid.go:416-423`).

use crate::ui::terminal::{CellBuf, CursorPos, Rect, Terminal};
use crate::ui::widget::{Constraints, Event, RenderContext, Size, Widget, ansi_frame};

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum TrackKind {
    Auto,
    Fixed,
    Fraction,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct Track {
    pub kind: TrackKind,
    pub value: usize,
}

impl Track {
    pub const fn auto() -> Self {
        Self { kind: TrackKind::Auto, value: 0 }
    }
    pub const fn fixed(v: usize) -> Self {
        Self { kind: TrackKind::Fixed, value: v }
    }
    pub const fn fraction(v: usize) -> Self {
        Self { kind: TrackKind::Fraction, value: v }
    }
}

pub struct GridChild {
    pub row: usize,
    pub col: usize,
    pub row_span: usize,
    pub col_span: usize,
    pub child: Box<dyn Widget>,
}

pub struct Grid {
    pub rows: Vec<Track>,
    pub columns: Vec<Track>,
    pub children: Vec<GridChild>,
    pub focused: Option<usize>,
    compositor: Terminal,
}

impl Default for Grid {
    fn default() -> Self {
        Self::new()
    }
}

struct ResolvedGridLayout {
    children: Vec<(usize, Rect)>,
    size: Size,
}

fn squeeze_auto_tracks(sizes: &mut [usize], tracks: &[Track], max_total: usize) {
    let total: usize = sizes.iter().sum();
    if total <= max_total {
        return;
    }
    let mut excess = total - max_total;
    while excess > 0 {
        let mut best_idx = None;
        let mut best_size = 0usize;
        for (i, t) in tracks.iter().enumerate() {
            if t.kind == TrackKind::Auto && sizes[i] > best_size {
                best_size = sizes[i];
                best_idx = Some(i);
            }
        }
        match best_idx {
            Some(i) if sizes[i] > 0 => {
                sizes[i] -= 1;
                excess -= 1;
            }
            _ => break,
        }
    }
}

fn distribute_fractions(sizes: &mut [usize], tracks: &[Track], remaining: usize) {
    let frac_sum: usize = tracks
        .iter()
        .filter(|t| t.kind == TrackKind::Fraction)
        .map(|t| t.value)
        .sum();
    if frac_sum == 0 || remaining == 0 {
        return;
    }
    let mut assigned = 0usize;
    for (i, t) in tracks.iter().enumerate() {
        if t.kind == TrackKind::Fraction {
            let share = remaining * t.value / frac_sum;
            sizes[i] = share;
            assigned += share;
        }
    }
    // Round-robin +1 remainder distribution matching Go `grid.go:416-423`.
    let mut leftover = remaining.saturating_sub(assigned);
    while leftover > 0 {
        let mut progressed = false;
        for (i, t) in tracks.iter().enumerate() {
            if t.kind == TrackKind::Fraction && leftover > 0 {
                sizes[i] += 1;
                leftover -= 1;
                progressed = true;
            }
        }
        if !progressed {
            break;
        }
    }
}

impl Grid {
    pub fn new() -> Self {
        Self {
            rows: Vec::new(),
            columns: Vec::new(),
            children: Vec::new(),
            focused: None,
            compositor: Terminal::new(1, 1),
        }
    }

    fn resolve(&self, c: Constraints) -> ResolvedGridLayout {
        let mut num_rows = self.rows.len();
        let mut num_cols = self.columns.len();
        for ch in &self.children {
            num_rows = num_rows.max(ch.row + ch.row_span.max(1));
            num_cols = num_cols.max(ch.col + ch.col_span.max(1));
        }
        if num_rows == 0 || num_cols == 0 {
            return ResolvedGridLayout {
                children: Vec::new(),
                size: Size::default(),
            };
        }

        let cols: Vec<Track> = if self.columns.is_empty() && num_cols == 1 {
            vec![Track::fraction(1)]
        } else {
            (0..num_cols)
                .map(|i| {
                    let mut t = self.columns.get(i).copied().unwrap_or(Track::auto());
                    if t.kind == TrackKind::Fraction && t.value == 0 {
                        t.value = 1;
                    }
                    t
                })
                .collect()
        };
        let rows: Vec<Track> = (0..num_rows)
            .map(|i| {
                let mut t = self.rows.get(i).copied().unwrap_or(Track::auto());
                if t.kind == TrackKind::Fraction && t.value == 0 {
                    t.value = 1;
                }
                t
            })
            .collect();

        let mut col_widths = vec![0usize; num_cols];
        let mut fixed_w = 0usize;
        for (i, t) in cols.iter().enumerate() {
            if t.kind == TrackKind::Fixed {
                col_widths[i] = t.value;
                fixed_w += t.value;
            }
        }
        let prov_w = if c.max_w > 0 { c.max_w.saturating_sub(fixed_w).max(1) } else { 0 };
        for ch in &self.children {
            let span = ch.col_span.max(1);
            if span == 1
                && (cols[ch.col].kind == TrackKind::Auto
                    || (c.max_w == 0 && cols[ch.col].kind == TrackKind::Fraction))
            {
                let sz = ch.child.measure(Constraints { max_w: prov_w, max_h: c.max_h });
                col_widths[ch.col] = col_widths[ch.col].max(sz.w);
            }
        }
        // Multi-span column deficit distribution across spanned Auto tracks.
        for ch in &self.children {
            let span = ch.col_span.max(1);
            if span > 1 {
                let end = (ch.col + span).min(num_cols);
                let auto_indices: Vec<usize> = (ch.col..end)
                    .filter(|&i| {
                        cols[i].kind == TrackKind::Auto
                            || (c.max_w == 0 && cols[i].kind == TrackKind::Fraction)
                    })
                    .collect();
                if !auto_indices.is_empty() {
                    let sz = ch.child.measure(Constraints { max_w: prov_w, max_h: c.max_h });
                    let cur: usize = col_widths[ch.col..end].iter().sum();
                    if sz.w > cur {
                        let mut deficit = sz.w - cur;
                        let mut idx = 0usize;
                        while deficit > 0 {
                            col_widths[auto_indices[idx % auto_indices.len()]] += 1;
                            deficit -= 1;
                            idx += 1;
                        }
                    }
                }
            }
        }
        if c.max_w > 0 {
            squeeze_auto_tracks(&mut col_widths, &cols, c.max_w);
            let used: usize = col_widths.iter().sum();
            distribute_fractions(&mut col_widths, &cols, c.max_w.saturating_sub(used));
        }

        let mut row_heights = vec![0usize; num_rows];
        let mut fixed_h = 0usize;
        for (i, t) in rows.iter().enumerate() {
            if t.kind == TrackKind::Fixed {
                row_heights[i] = t.value;
                fixed_h += t.value;
            }
        }
        let prov_h = if c.max_h > 0 { c.max_h.saturating_sub(fixed_h).max(1) } else { 0 };
        for ch in &self.children {
            let span = ch.row_span.max(1);
            if span == 1
                && (rows[ch.row].kind == TrackKind::Auto
                    || (c.max_h == 0 && rows[ch.row].kind == TrackKind::Fraction))
            {
                let cw: usize = col_widths.iter().skip(ch.col).take(ch.col_span.max(1)).sum();
                let sz = ch.child.measure(Constraints { max_w: cw, max_h: prov_h });
                row_heights[ch.row] = row_heights[ch.row].max(sz.h);
            }
        }
        // Multi-span row deficit distribution across spanned Auto tracks.
        for ch in &self.children {
            let span = ch.row_span.max(1);
            if span > 1 {
                let end = (ch.row + span).min(num_rows);
                let auto_indices: Vec<usize> = (ch.row..end)
                    .filter(|&i| {
                        rows[i].kind == TrackKind::Auto
                            || (c.max_h == 0 && rows[i].kind == TrackKind::Fraction)
                    })
                    .collect();
                if !auto_indices.is_empty() {
                    let cw: usize = col_widths.iter().skip(ch.col).take(ch.col_span.max(1)).sum();
                    let sz = ch.child.measure(Constraints { max_w: cw, max_h: prov_h });
                    let cur: usize = row_heights[ch.row..end].iter().sum();
                    if sz.h > cur {
                        let mut deficit = sz.h - cur;
                        let mut idx = 0usize;
                        while deficit > 0 {
                            row_heights[auto_indices[idx % auto_indices.len()]] += 1;
                            deficit -= 1;
                            idx += 1;
                        }
                    }
                }
            }
        }
        if c.max_h > 0 {
            squeeze_auto_tracks(&mut row_heights, &rows, c.max_h);
            let used: usize = row_heights.iter().sum();
            distribute_fractions(&mut row_heights, &rows, c.max_h.saturating_sub(used));
        }

        let mut col_x = vec![0usize; num_cols];
        let mut cx = 0usize;
        for (i, &w) in col_widths.iter().enumerate() {
            col_x[i] = cx;
            cx += w;
        }
        let mut row_y = vec![0usize; num_rows];
        let mut ry = 0usize;
        for (i, &h) in row_heights.iter().enumerate() {
            row_y[i] = ry;
            ry += h;
        }

        let children = self
            .children
            .iter()
            .enumerate()
            .map(|(idx, ch)| {
                let w: usize = col_widths.iter().skip(ch.col).take(ch.col_span.max(1)).sum();
                let h: usize = row_heights.iter().skip(ch.row).take(ch.row_span.max(1)).sum();
                (
                    idx,
                    Rect {
                        x: col_x[ch.col] as i32,
                        y: row_y[ch.row] as i32,
                        w: w as i32,
                        h: h as i32,
                    },
                )
            })
            .collect();

        ResolvedGridLayout {
            children,
            size: Size {
                w: if c.max_w > 0 { cx.min(c.max_w) } else { cx },
                h: if c.max_h > 0 { ry.min(c.max_h) } else { ry },
            },
        }
    }
}

impl Widget for Grid {
    fn measure(&self, c: Constraints) -> Size {
        self.resolve(c).size
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let width = r.w.max(0) as usize;
        let height = r.h.max(0) as usize;
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return ansi_frame(&buf, CursorPos::default());
        }
        let layout = self.resolve(Constraints { max_w: width, max_h: height });
        let mut cursor = CursorPos::default();
        for (idx, rect) in layout.children {
            if rect.w <= 0 || rect.h <= 0 {
                continue;
            }
            let child_ctx = ctx.for_child(self.focused == Some(idx));
            let child_ansi = self.children[idx].child.render(
                Rect { x: 0, y: 0, w: rect.w, h: rect.h },
                &child_ctx,
            );
            let child_cur =
                child_ctx.composite_ansi(&mut buf, &mut self.compositor, rect, &child_ansi);
            if child_cur.visible {
                cursor = child_cur;
            }
        }
        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Some(idx) = self.focused {
            if let Some(ch) = self.children.get_mut(idx) {
                return ch.child.handle_event(ev);
            }
        }
        false
    }
}
