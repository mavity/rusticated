//! Responsive Hex/ASCII viewer & overwrite editor ported from Go `kabibi/ui/editor/hex.go`.

use crate::ui::terminal::{CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Style};

pub const COLOR_HEX_BG: Color = Color(0x000078);
pub const COLOR_HEX_GUTTER_BG: Color = Color(0x00004E);
pub const COLOR_HEX_OFFSET: Color = Color(0x94A3B8);
pub const COLOR_HEX_SEP: Color = Color(0x64748B);
pub const COLOR_HEX_ZERO: Color = Color(0x94A3B8);
pub const COLOR_HEX_BYTE: Color = Color(0xE6EDF7);
pub const COLOR_HEX_ASCII: Color = Color(0x56D4DD);
pub const COLOR_HEX_NONPRINT: Color = Color(0x94A3B8);
pub const COLOR_HEX_ACTIVE_FG: Color = Color(0x000080);
pub const COLOR_HEX_ACTIVE_BG: Color = Color(0xFFD700);
pub const COLOR_HEX_PAIRED_FG: Color = Color(0x000080);
pub const COLOR_HEX_PAIRED_BG: Color = Color(0x38BDF8);
pub const COLOR_HEX_SEL_FG: Color = Color(0xFFFFFF);
pub const COLOR_HEX_SEL_BG: Color = Color(0x254E70);

/// Responsive bytes-per-row ladder up to 256B matching Go `hexBytesPerRow`.
pub fn hex_bytes_per_row(width: usize) -> usize {
    const CANDIDATES: [usize; 10] = [256, 192, 128, 96, 64, 48, 32, 24, 16, 8];
    let avail = width.saturating_sub(1); // reserve 1 col for scrollbar
    for &bpr in &CANDIDATES {
        let needed = hex_row_width(bpr);
        if needed <= avail {
            return bpr;
        }
    }
    8
}

fn hex_group_sep(col: usize) -> &'static str {
    if col == 0 {
        ""
    } else if col % 64 == 0 {
        "  █  "
    } else if col % 32 == 0 {
        "  ┃  "
    } else if col % 16 == 0 {
        "   "
    } else if col % 8 == 0 {
        " │ "
    } else if col % 4 == 0 {
        "  "
    } else {
        " "
    }
}

fn hex_row_width(bpr: usize) -> usize {
    // `00000000: ` (10) + hex bytes + separators + `  ` (2) + ASCII (bpr)
    let mut w = 10usize;
    for c in 0..bpr {
        w += hex_group_sep(c).chars().count() + 2;
    }
    w + 2 + bpr
}

/// Renders the hex/ASCII body rows `[body_top..body_top+body_h)` into `buf`,
/// returning `(bytes_per_row, total_rows, hardware_cursor_pos)`.
#[allow(clippy::too_many_arguments)]
pub fn render_hex_body(
    buf: &mut CellBuf,
    raw: &[u8],
    hex_cursor: usize,
    hex_ascii_focus: bool,
    hex_nibble_high: bool,
    hex_sel: Option<(usize, usize)>,
    scroll_row: usize,
    body_top: usize,
    body_h: usize,
    width: usize,
) -> (usize, usize, CursorPos) {
    let bpr = hex_bytes_per_row(width);
    let total_rows = raw.len().div_ceil(bpr).max(1);
    let text_w = width.saturating_sub(1);
    let gutter_style = Style::new(COLOR_HEX_OFFSET, COLOR_HEX_GUTTER_BG, 0);
    let sep_style = Style::new(COLOR_HEX_SEP, COLOR_HEX_BG, 0);
    let body_bg = Style::new(COLOR_HEX_BYTE, COLOR_HEX_BG, 0);

    let sel_range = hex_sel.map(|(a, b)| if a <= b { (a, b) } else { (b, a) });
    let mut cursor = CursorPos::default();

    for vr in 0..body_h {
        let y = (body_top + vr) as i32;
        let row_idx = scroll_row + vr;
        // Fill row background
        for x in 0..text_w {
            buf.set(
                x as i32,
                y,
                Cell {
                    grapheme: String::from(" "),
                    style: if x < 9 { gutter_style } else { body_bg },
                },
            );
        }
        let start = row_idx * bpr;
        if start >= raw.len() && !(raw.is_empty() && row_idx == 0) {
            continue;
        }
        let off_str = format!("{start:08X}:");
        for (i, ch) in off_str.chars().enumerate() {
            if i < text_w {
                buf.set(
                    i as i32,
                    y,
                    Cell {
                        grapheme: ch.to_string(),
                        style: gutter_style,
                    },
                );
            }
        }

        let mut x = 10usize;
        for c in 0..bpr {
            let sep = hex_group_sep(c);
            for ch in sep.chars() {
                if x < text_w {
                    buf.set(
                        x as i32,
                        y,
                        Cell {
                            grapheme: ch.to_string(),
                            style: sep_style,
                        },
                    );
                }
                x += 1;
            }
            let idx = start + c;
            if idx < raw.len() {
                let b = raw[idx];
                let is_cur = idx == hex_cursor;
                let in_sel = sel_range.is_some_and(|(s, e)| idx >= s && idx <= e);
                let style = if is_cur {
                    if hex_ascii_focus {
                        Style::new(COLOR_HEX_PAIRED_FG, COLOR_HEX_PAIRED_BG, CHAR_BOLD)
                    } else {
                        Style::new(COLOR_HEX_ACTIVE_FG, COLOR_HEX_ACTIVE_BG, CHAR_BOLD)
                    }
                } else if in_sel {
                    Style::new(COLOR_HEX_SEL_FG, COLOR_HEX_SEL_BG, 0)
                } else if b == 0 {
                    Style::new(COLOR_HEX_ZERO, COLOR_HEX_BG, 0)
                } else {
                    Style::new(COLOR_HEX_BYTE, COLOR_HEX_BG, 0)
                };
                let hex_str = format!("{b:02X}");
                let byte_x = x;
                for ch in hex_str.chars() {
                    if x < text_w {
                        buf.set(
                            x as i32,
                            y,
                            Cell {
                                grapheme: ch.to_string(),
                                style,
                            },
                        );
                    }
                    x += 1;
                }
                if is_cur && !hex_ascii_focus {
                    let cx = byte_x + if hex_nibble_high { 0 } else { 1 };
                    if cx < text_w {
                        cursor = CursorPos {
                            x: cx,
                            y: body_top + vr,
                            visible: true,
                        };
                    }
                }
            } else {
                x += 2;
            }
        }

        x += 2;
        for c in 0..bpr {
            let idx = start + c;
            if idx >= raw.len() || x >= text_w {
                break;
            }
            let b = raw[idx];
            let printable = (0x20..=0x7E).contains(&b);
            let ch = if printable { b as char } else { '.' };
            let is_cur = idx == hex_cursor;
            let in_sel = sel_range.is_some_and(|(s, e)| idx >= s && idx <= e);
            let style = if is_cur {
                if hex_ascii_focus {
                    Style::new(COLOR_HEX_ACTIVE_FG, COLOR_HEX_ACTIVE_BG, CHAR_BOLD)
                } else {
                    Style::new(COLOR_HEX_PAIRED_FG, COLOR_HEX_PAIRED_BG, CHAR_BOLD)
                }
            } else if in_sel {
                Style::new(COLOR_HEX_SEL_FG, COLOR_HEX_SEL_BG, 0)
            } else if printable {
                Style::new(COLOR_HEX_ASCII, COLOR_HEX_BG, 0)
            } else {
                Style::new(COLOR_HEX_NONPRINT, COLOR_HEX_BG, 0)
            };
            buf.set(
                x as i32,
                y,
                Cell {
                    grapheme: ch.to_string(),
                    style,
                },
            );
            if is_cur && hex_ascii_focus {
                cursor = CursorPos {
                    x,
                    y: body_top + vr,
                    visible: true,
                };
            }
            x += 1;
        }
    }

    // Proportional scrollbar on rightmost column
    if width >= 2 && body_h > 0 {
        crate::ui::editor::render::draw_scrollbar(
            buf,
            width - 1,
            body_top,
            body_h,
            scroll_row,
            total_rows,
        );
    }

    (bpr, total_rows, cursor)
}
