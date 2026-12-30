//! Diff header bar, Unified & Side-by-Side diff rendering ported from
//! Go `kabibi/ui/editor/diff_render.go`.

use crate::ui::editor::diff::{DiffResult, DiffRowKind, SideCell};
use crate::ui::editor::render::{draw_scrollbar, tokenize_line_colors};
use crate::ui::terminal::{CHAR_BOLD, Cell, CellBuf, Color, Style, char_display_width};

pub const COLOR_DIFF_HDR_BG: Color = Color(0x102A3A);
pub const COLOR_DIFF_HDR_FG: Color = Color(0xE2E8F0);
pub const COLOR_DIFF_ARROW: Color = Color(0xFFD700);
pub const COLOR_DIFF_ADD_BG: Color = Color(0x0E3A2A);
pub const COLOR_DIFF_ADD_INTRA: Color = Color(0x1A6B44);
pub const COLOR_DIFF_DEL_BG: Color = Color(0x3E1620);
pub const COLOR_DIFF_DEL_INTRA: Color = Color(0x752635);
pub const COLOR_DIFF_FILLER_BG: Color = Color(0x000058);
pub const COLOR_DIFF_EQ_BG: Color = Color(0x000078);
pub const COLOR_DIFF_GUTTER_BG: Color = Color(0x00004E);
pub const COLOR_DIFF_GUTTER_FG: Color = Color(0x94A3B8);
pub const COLOR_DIFF_PLUS: Color = Color(0x4CE896);
pub const COLOR_DIFF_MINUS: Color = Color(0xFF6B6B);

/// Renders the diff header bar (row 1) + either Unified or Side-by-Side diff body.
#[allow(clippy::too_many_arguments)]
pub fn render_diff_view(
    buf: &mut CellBuf,
    diff: &DiffResult,
    left_label: &str,
    right_label: &str,
    side_by_side: bool,
    scroll_row: usize,
    body_top: usize,
    body_h: usize,
    width: usize,
    lang: &str,
) {
    if body_h == 0 || width == 0 {
        return;
    }

    // Row `body_top`: Diff header bar
    draw_diff_header(buf, body_top, width, left_label, right_label, side_by_side);
    if body_h <= 1 {
        return;
    }
    let rows_top = body_top + 1;
    let rows_h = body_h - 1;
    let content_w = width.saturating_sub(1);

    if side_by_side && content_w >= 24 {
        let total = diff.sbs.len().max(1);
        let half_w = (content_w.saturating_sub(1)) / 2;
        let right_x = half_w + 1;
        let right_w = content_w.saturating_sub(right_x);
        for vr in 0..rows_h {
            let y = (rows_top + vr) as i32;
            let idx = scroll_row + vr;
            if let Some(row) = diff.sbs.get(idx) {
                render_sbs_half(buf, 0, y, half_w, &row.left, lang);
                // Center divider
                buf.set(
                    half_w as i32,
                    y,
                    Cell {
                        grapheme: String::from("│"),
                        style: Style::new(COLOR_DIFF_GUTTER_FG, COLOR_DIFF_GUTTER_BG, 0),
                    },
                );
                render_sbs_half(buf, right_x, y, right_w, &row.right, lang);
            } else {
                fill_diff_row(buf, 0, y, content_w, COLOR_DIFF_EQ_BG);
            }
        }
        draw_scrollbar(buf, width - 1, rows_top, rows_h, scroll_row, total);
    } else {
        let total = diff.unified.len().max(1);
        let num_w = diff
            .unified
            .len()
            .max(1)
            .to_string()
            .len()
            .max(3);
        let gutter_w = num_w * 2 + 4; // `old new S `
        for vr in 0..rows_h {
            let y = (rows_top + vr) as i32;
            let idx = scroll_row + vr;
            let Some(row) = diff.unified.get(idx) else {
                fill_diff_row(buf, 0, y, content_w, COLOR_DIFF_EQ_BG);
                continue;
            };
            let (bg, intra_bg, sign, sign_fg) = match row.kind {
                DiffRowKind::Add => (COLOR_DIFF_ADD_BG, COLOR_DIFF_ADD_INTRA, '+', COLOR_DIFF_PLUS),
                DiffRowKind::Delete => (COLOR_DIFF_DEL_BG, COLOR_DIFF_DEL_INTRA, '-', COLOR_DIFF_MINUS),
                DiffRowKind::Equal => (COLOR_DIFF_EQ_BG, COLOR_DIFF_EQ_BG, ' ', COLOR_DIFF_GUTTER_FG),
                DiffRowKind::Filler => (COLOR_DIFF_FILLER_BG, COLOR_DIFF_FILLER_BG, ' ', COLOR_DIFF_GUTTER_FG),
            };
            fill_diff_row(buf, 0, y, content_w, bg);

            // Gutter: `old new S `
            let old_s = row
                .old_line
                .map(|n| format!("{n:>num_w$}"))
                .unwrap_or_else(|| " ".repeat(num_w));
            let new_s = row
                .new_line
                .map(|n| format!("{n:>num_w$}"))
                .unwrap_or_else(|| " ".repeat(num_w));
            let g_style = Style::new(COLOR_DIFF_GUTTER_FG, COLOR_DIFF_GUTTER_BG, 0);
            let prefix = format!("{old_s} {new_s} ");
            for (i, ch) in prefix.chars().enumerate() {
                if i < content_w {
                    buf.set(
                        i as i32,
                        y,
                        Cell {
                            grapheme: ch.to_string(),
                            style: g_style,
                        },
                    );
                }
            }
            let sign_x = num_w * 2 + 2;
            if sign_x < content_w {
                buf.set(
                    sign_x as i32,
                    y,
                    Cell {
                        grapheme: sign.to_string(),
                        style: Style::new(sign_fg, bg, CHAR_BOLD),
                    },
                );
            }
            write_diff_text_with_syntax(
                buf,
                gutter_w,
                y,
                content_w.saturating_sub(gutter_w),
                &row.text,
                &row.intra_ranges,
                bg,
                intra_bg,
                lang,
            );
        }
        draw_scrollbar(buf, width - 1, rows_top, rows_h, scroll_row, total);
    }
}

fn draw_diff_header(
    buf: &mut CellBuf,
    row_y: usize,
    width: usize,
    left_label: &str,
    right_label: &str,
    side_by_side: bool,
) {
    let hdr_style = Style::new(COLOR_DIFF_HDR_FG, COLOR_DIFF_HDR_BG, 0);
    let arrow_style = Style::new(COLOR_DIFF_ARROW, COLOR_DIFF_HDR_BG, CHAR_BOLD);
    for x in 0..width {
        buf.set(
            x as i32,
            row_y as i32,
            Cell {
                grapheme: String::from(" "),
                style: hdr_style,
            },
        );
    }
    if side_by_side && width >= 40 {
        let half = width / 2;
        write_hdr_str(buf, 1, row_y, half.saturating_sub(2), &format!("- {left_label}"), hdr_style);
        buf.set(
            half as i32,
            row_y as i32,
            Cell {
                grapheme: String::from("│"),
                style: arrow_style,
            },
        );
        write_hdr_str(
            buf,
            half + 2,
            row_y,
            width.saturating_sub(half + 3),
            &format!("+ {right_label}"),
            hdr_style,
        );
    } else {
        let mut x = 1usize;
        x = write_hdr_str(buf, x, row_y, width.saturating_sub(x), left_label, hdr_style);
        x = write_hdr_str(buf, x, row_y, width.saturating_sub(x), " ↔ ", arrow_style);
        let _ = write_hdr_str(buf, x, row_y, width.saturating_sub(x), right_label, hdr_style);
    }
}

fn write_hdr_str(
    buf: &mut CellBuf,
    mut x: usize,
    y: usize,
    max_w: usize,
    s: &str,
    style: Style,
) -> usize {
    let end = x + max_w;
    for ch in s.chars() {
        let cw = char_display_width(ch).max(1);
        if x + cw > end {
            break;
        }
        buf.set(
            x as i32,
            y as i32,
            Cell {
                grapheme: ch.to_string(),
                style,
            },
        );
        x += cw;
    }
    x
}

fn render_sbs_half(buf: &mut CellBuf, x0: usize, y: i32, w: usize, cell: &SideCell, lang: &str) {
    let (bg, intra_bg, sign, sign_fg) = match cell.kind {
        DiffRowKind::Add => (COLOR_DIFF_ADD_BG, COLOR_DIFF_ADD_INTRA, '+', COLOR_DIFF_PLUS),
        DiffRowKind::Delete => (COLOR_DIFF_DEL_BG, COLOR_DIFF_DEL_INTRA, '-', COLOR_DIFF_MINUS),
        DiffRowKind::Equal => (COLOR_DIFF_EQ_BG, COLOR_DIFF_EQ_BG, ' ', COLOR_DIFF_GUTTER_FG),
        DiffRowKind::Filler => (COLOR_DIFF_FILLER_BG, COLOR_DIFF_FILLER_BG, ' ', COLOR_DIFF_GUTTER_FG),
    };
    fill_diff_row(buf, x0, y, w, bg);
    let num_s = cell
        .line_no
        .map(|n| format!("{n:>4} "))
        .unwrap_or_else(|| String::from("     "));
    let g_style = Style::new(COLOR_DIFF_GUTTER_FG, COLOR_DIFF_GUTTER_BG, 0);
    for (i, ch) in num_s.chars().enumerate() {
        if i < w {
            buf.set(
                (x0 + i) as i32,
                y,
                Cell {
                    grapheme: ch.to_string(),
                    style: g_style,
                },
            );
        }
    }
    if 5 < w {
        buf.set(
            (x0 + 5) as i32,
            y,
            Cell {
                grapheme: sign.to_string(),
                style: Style::new(sign_fg, bg, CHAR_BOLD),
            },
        );
    }
    if w > 7 {
        write_diff_text_with_syntax(
            buf,
            x0 + 7,
            y,
            w - 7,
            &cell.text,
            &cell.intra_ranges,
            bg,
            intra_bg,
            lang,
        );
    }
}

fn fill_diff_row(buf: &mut CellBuf, x0: usize, y: i32, w: usize, bg: Color) {
    let style = Style::new(COLOR_DIFF_HDR_FG, bg, 0);
    for x in x0..x0 + w {
        buf.set(
            x as i32,
            y,
            Cell {
                grapheme: String::from(" "),
                style,
            },
        );
    }
}

#[allow(clippy::too_many_arguments)]
fn write_diff_text_with_syntax(
    buf: &mut CellBuf,
    x0: usize,
    y: i32,
    max_w: usize,
    text: &str,
    intra_ranges: &[(usize, usize)],
    bg: Color,
    intra_bg: Color,
    lang: &str,
) {
    let colors = tokenize_line_colors(text, lang);
    let mut col = 0usize;
    for (ci, ch) in text.chars().enumerate() {
        let in_intra = intra_ranges.iter().any(|&(s, e)| ci >= s && ci < e);
        let cell_bg = if in_intra { intra_bg } else { bg };
        let (fg, attrs) = colors.get(ci).copied().unwrap_or((Color(0xE6EDF7), 0));
        let style = Style::new(fg, cell_bg, attrs);
        if ch == '\t' {
            let spaces = 4 - (col % 4);
            for _ in 0..spaces {
                if col >= max_w {
                    return;
                }
                buf.set(
                    (x0 + col) as i32,
                    y,
                    Cell {
                        grapheme: String::from(" "),
                        style,
                    },
                );
                col += 1;
            }
            continue;
        }
        let cw = char_display_width(ch).max(1);
        if col + cw > max_w {
            return;
        }
        buf.set(
            (x0 + col) as i32,
            y,
            Cell {
                grapheme: ch.to_string(),
                style,
            },
        );
        col += cw;
    }
}
