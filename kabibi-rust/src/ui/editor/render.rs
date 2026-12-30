//! Title bar, status bar, 8-color syntax tokenizer, wrapped/unwrapped text rendering,
//! selection/search-match highlighting, and proportional scrollbar ported from
//! Go `kabibi/ui/editor/render.go`.

use crate::ui::editor::Editor;
use crate::ui::editor::diff_render::render_diff_view;
use crate::ui::editor::grapheme::{TAB_WIDTH, format_commas, visual_col_for_line};
use crate::ui::editor::hex::render_hex_body;
use crate::ui::editor::modals::render_editor_modal;
use crate::ui::terminal::{
    CHAR_BOLD, CHAR_ITALIC, Cell, CellBuf, Color, CursorPos, Style, char_display_width,
    str_display_width,
};

// Exact Go `kabibi/ui/editor/render.go` palette
pub const COLOR_TITLE_BG: Color = Color(0xFFD700);
pub const COLOR_TITLE_FG: Color = Color(0x000080);
pub const COLOR_BADGE_RO_BG: Color = Color(0xB91C1C);
pub const COLOR_BADGE_RO_FG: Color = Color(0xFFFFFF);

pub const COLOR_BODY_BG: Color = Color(0x000078);
pub const COLOR_GUTTER_BG: Color = Color(0x00004E);
pub const COLOR_GUTTER_FG: Color = Color(0x94A3B8);
pub const COLOR_GUTTER_ACTIVE: Color = Color(0xFFD700);

pub const COLOR_SYN_DEFAULT: Color = Color(0xE6EDF7);
pub const COLOR_SYN_KEYWORD: Color = Color(0xD2A8FF);
pub const COLOR_SYN_STRING: Color = Color(0x9ECE6A);
pub const COLOR_SYN_NUMBER: Color = Color(0xFFAB70);
pub const COLOR_SYN_COMMENT: Color = Color(0x8FA3BF);
pub const COLOR_SYN_FUNC: Color = Color(0x79C0FF);
pub const COLOR_SYN_TYPE: Color = Color(0x56D4DD);
pub const COLOR_SYN_OPERATOR: Color = Color(0x89DDFF);

pub const COLOR_SEL_FG: Color = Color(0xFFFFFF);
pub const COLOR_SEL_BG: Color = Color(0x254E70);
pub const COLOR_MATCH_FG: Color = Color(0x111827);
pub const COLOR_MATCH_BG: Color = Color(0xFBBF24);
pub const COLOR_ACTIVE_MATCH_FG: Color = Color(0x111827);
pub const COLOR_ACTIVE_MATCH_BG: Color = Color(0xFB923C);

pub const COLOR_STATUS_BG: Color = Color(0x3A3A3A);
pub const COLOR_STATUS_FG: Color = Color(0xE5E5E5);
pub const COLOR_STATUS_DIFF_AVAIL_BG: Color = Color(0x1B4332);
pub const COLOR_STATUS_DIFF_ACTIVE_BG: Color = Color(0x14532D);
pub const COLOR_STATUS_RO_BG: Color = Color(0x8B1A1A);
pub const COLOR_STATUS_GOLD: Color = Color(0xFFD700);

/// Renders the entire editor frame (title bar + body/hex/diff + status bar + modal).
pub fn render_editor_cellbuf(ed: &mut Editor, width: usize, height: usize) -> (CellBuf, CursorPos) {
    ed.last_width = width.max(1);
    ed.last_height = height.max(1);
    let mut buf = CellBuf::new(width, height);
    if width == 0 || height == 0 {
        return (buf, CursorPos::default());
    }

    // 1. Title bar (row 0)
    render_title_bar(&mut buf, ed, width);

    // 2. Body rows [1..height-1)
    let body_top = 1usize;
    let body_h = height.saturating_sub(2);
    let mut cursor = CursorPos::default();

    if body_h > 0 {
        if ed.hex_mode {
            let (bpr, _total_rows, hex_cur) = render_hex_body(
                &mut buf,
                &ed.raw_bytes,
                ed.hex_cursor,
                ed.hex_ascii_focus,
                ed.hex_nibble_high,
                ed.hex_sel,
                ed.hex_scroll_row,
                body_top,
                body_h,
                width,
            );
            ed.last_hex_bpr = bpr;
            cursor = hex_cur;
        } else if ed.diff_mode {
            let sbs = ed.effective_diff_sbs(width);
            render_diff_view(
                &mut buf,
                &ed.diff_result,
                &ed.diff_left_label,
                &ed.diff_right_label,
                sbs,
                ed.diff_scroll_row,
                body_top,
                body_h,
                width,
                ed.language_label(),
            );
        } else {
            cursor = render_text_body(&mut buf, ed, body_top, body_h, width);
        }
    }

    // 3. Status bar (last row)
    if height >= 2 {
        render_status_bar(&mut buf, ed, height - 1, width);
    }

    // 4. Modal overlay
    if !matches!(ed.modal, crate::ui::editor::modals::EditorModal::None) {
        render_editor_modal(&mut buf, &ed.modal, width, height);
        cursor.visible = false;
    }

    (buf, cursor)
}

fn render_title_bar(buf: &mut CellBuf, ed: &Editor, width: usize) {
    let title_style = Style::new(COLOR_TITLE_FG, COLOR_TITLE_BG, 0);
    for x in 0..width {
        buf.set(
            x as i32,
            0,
            Cell {
                grapheme: String::from(" "),
                style: title_style,
            },
        );
    }
    let name = if ed.path.is_empty() {
        "[untitled]"
    } else {
        ed.path.as_str()
    };
    let dirty = if ed.dirty { " *" } else { "" };
    let left_text = format!(" {name}{dirty}");

    // Build right badges: [RO] [Encoding if non-UTF8] [Lang unless hex]
    let mut badges: Vec<(String, Style)> = Vec::new();
    if ed.read_only {
        badges.push((
            String::from(" RO "),
            Style::new(COLOR_BADGE_RO_FG, COLOR_BADGE_RO_BG, CHAR_BOLD),
        ));
    }
    if !ed.encoding.is_utf8_default() {
        badges.push((
            format!(" {} ", ed.encoding.short_name()),
            Style::new(COLOR_BADGE_RO_FG, COLOR_BADGE_RO_BG, CHAR_BOLD),
        ));
    }
    if !ed.hex_mode {
        badges.push((
            format!(" {} ", ed.language_label()),
            Style::new(COLOR_TITLE_FG, COLOR_TITLE_BG, 0),
        ));
    }

    let right_w: usize = badges.iter().map(|(s, _)| str_display_width(s)).sum();
    let max_left = width.saturating_sub(right_w + 1);
    write_styled_str(buf, 0, 0, max_left, &left_text, title_style);

    let mut rx = width.saturating_sub(right_w);
    for (text, st) in badges {
        let w = str_display_width(&text);
        write_styled_str(buf, rx, 0, w, &text, st);
        rx += w;
    }
}

fn render_text_body(
    buf: &mut CellBuf,
    ed: &mut Editor,
    body_top: usize,
    body_h: usize,
    width: usize,
) -> CursorPos {
    let total_lines = ed.lines.len().max(1);
    let max_digits = format_commas(total_lines).len();
    let gutter_w = (max_digits + 2).max(5).min(width.saturating_sub(4));
    let content_x = gutter_w;
    let text_w = width.saturating_sub(gutter_w + 1).max(1); // reserve 1 col for scrollbar

    // Adjust scroll_row & scroll_col to keep cursor visible
    if ed.cursor_row < ed.scroll_row {
        ed.scroll_row = ed.cursor_row;
    } else if ed.cursor_row >= ed.scroll_row + body_h {
        ed.scroll_row = ed.cursor_row + 1 - body_h;
    }
    let cur_vcol = visual_col_for_line(ed.current_line(), ed.cursor_col);
    if !ed.wrap_mode {
        if cur_vcol < ed.scroll_col {
            ed.scroll_col = cur_vcol;
        } else if cur_vcol >= ed.scroll_col + text_w {
            ed.scroll_col = cur_vcol + 1 - text_w;
        }
    } else {
        ed.scroll_col = 0;
    }

    let sel_norm = ed.normalized_selection();
    let lang = ed.language_label();
    let mut cursor = CursorPos::default();

    // Track multi-line `/* ... */` block comment state across lines (with 400 KB guard).
    let total_bytes: usize = ed.lines.iter().map(|l| l.len()).sum();
    let highlight_enabled = lang != "Text" && total_bytes <= 400_000;
    let mut in_block_comment = false;
    if highlight_enabled && !matches!(lang, "Python" | "Shell" | "TOML" | "YAML" | "Markdown") {
        for l in ed.lines.iter().take(ed.scroll_row) {
            let (_, next_bc) = tokenize_line_colors_stateful(l, lang, in_block_comment);
            in_block_comment = next_bc;
        }
    }

    let mut vr = 0usize;
    let mut line_idx = ed.scroll_row;
    while vr < body_h {
        let y = (body_top + vr) as i32;
        if line_idx >= ed.lines.len() {
            fill_line_bg(buf, y, gutter_w, width.saturating_sub(1));
            vr += 1;
            continue;
        }
        let line = &ed.lines[line_idx];
        let is_active_line = line_idx == ed.cursor_row;
        let colors = if highlight_enabled {
            let (c, next_bc) = tokenize_line_colors_stateful(line, lang, in_block_comment);
            in_block_comment = next_bc;
            c
        } else {
            Vec::new()
        };
        let chars: Vec<char> = line.chars().collect();

        // Build expanded visual cells `(char_idx, ch, fg, attrs)`
        let mut vcells: Vec<(usize, char, Color, u16)> = Vec::with_capacity(chars.len());
        let mut vcol = 0usize;
        for (ci, &ch) in chars.iter().enumerate() {
            let (fg, attrs) = colors.get(ci).copied().unwrap_or((COLOR_SYN_DEFAULT, 0));
            if ch == '\t' {
                let spaces = TAB_WIDTH - (vcol % TAB_WIDTH);
                for _ in 0..spaces {
                    vcells.push((ci, ' ', fg, attrs));
                    vcol += 1;
                }
            } else {
                vcells.push((ci, ch, fg, attrs));
                vcol += char_display_width(ch).max(1);
            }
        }

        if ed.wrap_mode {
            let chunks = if vcells.is_empty() {
                1
            } else {
                vcells.len().div_ceil(text_w)
            };
            for chunk_idx in 0..chunks {
                if vr >= body_h {
                    break;
                }
                let cy = (body_top + vr) as i32;
                fill_line_bg(buf, cy, gutter_w, width.saturating_sub(1));
                if chunk_idx == 0 {
                    draw_gutter_num(buf, cy, gutter_w, line_idx + 1, is_active_line);
                }
                let start = chunk_idx * text_w;
                let end = (start + text_w).min(vcells.len());
                let mut x = 0usize;
                for &(ci, ch, fg, attrs) in &vcells[start..end] {
                    let style = resolve_cell_style(ed, line_idx, ci, fg, attrs, sel_norm);
                    let cw = char_display_width(ch).max(1);
                    if x + cw > text_w {
                        break;
                    }
                    buf.set(
                        (content_x + x) as i32,
                        cy,
                        Cell {
                            grapheme: ch.to_string(),
                            style,
                        },
                    );
                    x += cw;
                }
                if is_active_line {
                    let target_v = cur_vcol;
                    if target_v >= start && (target_v < end || chunk_idx + 1 == chunks) {
                        cursor = CursorPos {
                            x: content_x + (target_v - start).min(text_w.saturating_sub(1)),
                            y: body_top + vr,
                            visible: true,
                        };
                    }
                }
                vr += 1;
            }
        } else {
            fill_line_bg(buf, y, gutter_w, width.saturating_sub(1));
            draw_gutter_num(buf, y, gutter_w, line_idx + 1, is_active_line);
            let mut x = 0usize;
            for (vi, &(ci, ch, fg, attrs)) in vcells.iter().enumerate() {
                if vi < ed.scroll_col {
                    continue;
                }
                let style = resolve_cell_style(ed, line_idx, ci, fg, attrs, sel_norm);
                let cw = char_display_width(ch).max(1);
                if x + cw > text_w {
                    break;
                }
                buf.set(
                    (content_x + x) as i32,
                    y,
                    Cell {
                        grapheme: ch.to_string(),
                        style,
                    },
                );
                x += cw;
            }
            if is_active_line {
                let cx = content_x + cur_vcol.saturating_sub(ed.scroll_col).min(text_w.saturating_sub(1));
                cursor = CursorPos {
                    x: cx,
                    y: body_top + vr,
                    visible: true,
                };
            }
            vr += 1;
        }
        line_idx += 1;
    }

    // Proportional scrollbar
    if width >= 2 {
        draw_scrollbar(buf, width - 1, body_top, body_h, ed.scroll_row, total_lines);
    }

    cursor
}

fn fill_line_bg(buf: &mut CellBuf, y: i32, gutter_w: usize, content_end: usize) {
    let g_st = Style::new(COLOR_GUTTER_FG, COLOR_GUTTER_BG, 0);
    let b_st = Style::new(COLOR_SYN_DEFAULT, COLOR_BODY_BG, 0);
    for x in 0..content_end {
        buf.set(
            x as i32,
            y,
            Cell {
                grapheme: String::from(" "),
                style: if x < gutter_w { g_st } else { b_st },
            },
        );
    }
}

fn draw_gutter_num(buf: &mut CellBuf, y: i32, gutter_w: usize, line_no: usize, active: bool) {
    let num = format_commas(line_no);
    let pad = gutter_w.saturating_sub(num.len() + 1);
    let style = if active {
        Style::new(COLOR_GUTTER_ACTIVE, COLOR_GUTTER_BG, CHAR_BOLD)
    } else {
        Style::new(COLOR_GUTTER_FG, COLOR_GUTTER_BG, 0)
    };
    for (i, ch) in num.chars().enumerate() {
        let x = pad + i;
        if x < gutter_w {
            buf.set(
                x as i32,
                y,
                Cell {
                    grapheme: ch.to_string(),
                    style,
                },
            );
        }
    }
}

fn resolve_cell_style(
    ed: &Editor,
    row: usize,
    char_idx: usize,
    syn_fg: Color,
    syn_attrs: u16,
    sel: Option<((usize, usize), (usize, usize))>,
) -> Style {
    if let Some(((sr, sc), (er, ec))) = sel {
        let in_sel = if sr == er {
            row == sr && char_idx >= sc && char_idx < ec
        } else if row == sr {
            char_idx >= sc
        } else if row == er {
            char_idx < ec
        } else {
            row > sr && row < er
        };
        if in_sel {
            return Style::new(COLOR_SEL_FG, COLOR_SEL_BG, 0);
        }
    }
    for m in &ed.search_matches {
        if m.row == row && char_idx >= m.start_char && char_idx < m.end_char {
            let is_active = ed.cursor_row == m.row && ed.cursor_col == m.start_char;
            if is_active {
                return Style::new(COLOR_ACTIVE_MATCH_FG, COLOR_ACTIVE_MATCH_BG, CHAR_BOLD);
            }
            return Style::new(COLOR_MATCH_FG, COLOR_MATCH_BG, 0);
        }
    }
    Style::new(syn_fg, COLOR_BODY_BG, syn_attrs)
}

fn render_status_bar(buf: &mut CellBuf, ed: &Editor, y: usize, width: usize) {
    let has_diff = ed.diff_result.added > 0 || ed.diff_result.deleted > 0;
    let bg = if ed.ro_unlock_active {
        COLOR_STATUS_RO_BG
    } else if ed.diff_mode {
        COLOR_STATUS_DIFF_ACTIVE_BG
    } else if has_diff {
        COLOR_STATUS_DIFF_AVAIL_BG
    } else {
        COLOR_STATUS_BG
    };
    let fg = if ed.ro_unlock_active {
        Color(0xFFFFFF)
    } else {
        COLOR_STATUS_FG
    };
    let base_style = Style::new(fg, bg, if ed.ro_unlock_active { CHAR_BOLD } else { 0 });
    for x in 0..width {
        buf.set(
            x as i32,
            y as i32,
            Cell {
                grapheme: String::from(" "),
                style: base_style,
            },
        );
    }

    if ed.ro_unlock_active {
        let prompt = format!(
            " Read-only: type 'edit' and press Enter to unlock: {} ",
            ed.ro_unlock_buf
        );
        write_styled_str(buf, 0, y, width, &prompt, base_style);
        return;
    }

    if ed.instant_search_active {
        let prompt = format!(
            " Find: {} ({} matches) [Enter/F3:next Esc:cancel]",
            ed.search_query,
            ed.search_matches.len()
        );
        write_styled_str(buf, 0, y, width, &prompt, base_style);
        return;
    }

    let (char_off, byte_off) = ed.cursor_offsets();
    let left = if ed.hex_mode {
        let total = ed.raw_bytes.len();
        let focus = if ed.hex_ascii_focus { "ASCII" } else { "HEX" };
        format!(
            " 0x{:08X} ({}/{}) [{}]  {}",
            ed.hex_cursor, ed.hex_cursor, total, focus, ed.status_msg
        )
    } else if !ed.status_msg.is_empty() {
        format!(
            " {}:{} - {}[{}]  {}",
            ed.cursor_row + 1,
            ed.cursor_col + 1,
            format_commas(char_off),
            format_commas(byte_off),
            ed.status_msg
        )
    } else {
        format!(
            " {}:{} - {}[{}]",
            ed.cursor_row + 1,
            ed.cursor_col + 1,
            format_commas(char_off),
            format_commas(byte_off)
        )
    };

    // Right side: DIFF badge + encoding + bytes/chars + lang
    let mut right_parts: Vec<(String, Style)> = Vec::new();
    if ed.diff_mode {
        let mode_lbl = if ed.effective_diff_sbs(width) {
            "SBS"
        } else {
            "UNI"
        };
        right_parts.push((
            format!(
                "DIFF +{} -{} {} · ",
                ed.diff_result.added, ed.diff_result.deleted, mode_lbl
            ),
            Style::new(COLOR_STATUS_GOLD, bg, CHAR_BOLD),
        ));
    } else if has_diff {
        right_parts.push((
            format!(
                "F6:Diff +{} -{} · ",
                ed.diff_result.added, ed.diff_result.deleted
            ),
            Style::new(COLOR_STATUS_GOLD, bg, CHAR_BOLD),
        ));
    }
    let enc_style = if ed.encoding.is_utf8_default() {
        base_style
    } else {
        Style::new(COLOR_STATUS_GOLD, bg, CHAR_BOLD)
    };
    right_parts.push((ed.encoding.short_name().to_string(), enc_style));
    let total_bytes = ed.raw_bytes.len();
    let total_chars: usize = ed.lines.iter().map(|l| l.chars().count()).sum::<usize>()
        + ed.lines.len().saturating_sub(1);
    right_parts.push((
        format!(
            " · {}B/{}c · {} ",
            format_commas(total_bytes),
            format_commas(total_chars),
            ed.language_label()
        ),
        base_style,
    ));

    let right_w: usize = right_parts.iter().map(|(s, _)| str_display_width(s)).sum();
    let max_left = width.saturating_sub(right_w + 1);
    write_styled_str(buf, 0, y, max_left, &left, base_style);

    let mut rx = width.saturating_sub(right_w);
    for (s, st) in right_parts {
        let w = str_display_width(&s);
        write_styled_str(buf, rx, y, w, &s, st);
        rx += w;
    }
}

/// Draws a proportional vertical scrollbar (`│` track, `█` thumb).
pub fn draw_scrollbar(
    buf: &mut CellBuf,
    x: usize,
    top_y: usize,
    height: usize,
    scroll: usize,
    total_rows: usize,
) {
    if height == 0 {
        return;
    }
    let track_style = Style::new(Color(0x475569), COLOR_GUTTER_BG, 0);
    let thumb_style = Style::new(COLOR_GUTTER_ACTIVE, COLOR_GUTTER_BG, 0);

    let (thumb_start, thumb_len) = if total_rows <= height {
        (0, height)
    } else {
        let len = ((height * height) / total_rows).clamp(1, height);
        let max_scroll = total_rows.saturating_sub(height).max(1);
        let start = (scroll.min(max_scroll) * (height - len)) / max_scroll;
        (start, len)
    };

    for i in 0..height {
        let is_thumb = i >= thumb_start && i < thumb_start + thumb_len;
        buf.set(
            x as i32,
            (top_y + i) as i32,
            Cell {
                grapheme: String::from(if is_thumb { "█" } else { "│" }),
                style: if is_thumb { thumb_style } else { track_style },
            },
        );
    }
}

fn write_styled_str(buf: &mut CellBuf, mut x: usize, y: usize, max_w: usize, s: &str, style: Style) {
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
}

/// 8-color syntax tokenizer returning `(Color, attrs)` per `char` in `line`,
/// matching Go's Chroma token palette (Default, Keyword, String, Number, Comment italic,
/// Func, Type, Operator).
pub fn tokenize_line_colors(line: &str, lang: &str) -> Vec<(Color, u16)> {
    tokenize_line_colors_stateful(line, lang, false).0
}

/// Stateful multi-line syntax tokenizer preserving `/* ... */` block comment state across lines.
pub fn tokenize_line_colors_stateful(
    line: &str,
    lang: &str,
    mut in_block_comment: bool,
) -> (Vec<(Color, u16)>, bool) {
    let chars: Vec<char> = line.chars().collect();
    let mut out = vec![(COLOR_SYN_DEFAULT, 0u16); chars.len()];
    if lang == "Text" || chars.is_empty() {
        return (out, in_block_comment);
    }

    let hash_comments = matches!(lang, "Python" | "Shell" | "TOML" | "YAML");
    let c_block_comments = !hash_comments && lang != "Markdown";
    let mut i = 0usize;
    while i < chars.len() {
        if in_block_comment {
            out[i] = (COLOR_SYN_COMMENT, CHAR_ITALIC);
            if chars[i] == '*' && i + 1 < chars.len() && chars[i + 1] == '/' {
                out[i + 1] = (COLOR_SYN_COMMENT, CHAR_ITALIC);
                i += 2;
                in_block_comment = false;
                continue;
            }
            i += 1;
            continue;
        }
        let ch = chars[i];
        // Block comment start `/*`
        if c_block_comments && ch == '/' && i + 1 < chars.len() && chars[i + 1] == '*' {
            out[i] = (COLOR_SYN_COMMENT, CHAR_ITALIC);
            out[i + 1] = (COLOR_SYN_COMMENT, CHAR_ITALIC);
            i += 2;
            in_block_comment = true;
            continue;
        }
        // Line comments
        if (ch == '/' && i + 1 < chars.len() && chars[i + 1] == '/')
            || (hash_comments && ch == '#')
        {
            for slot in &mut out[i..] {
                *slot = (COLOR_SYN_COMMENT, CHAR_ITALIC);
            }
            break;
        }
        // Strings
        if ch == '"' || ch == '\'' || ch == '`' {
            let quote = ch;
            out[i] = (COLOR_SYN_STRING, 0);
            i += 1;
            while i < chars.len() {
                out[i] = (COLOR_SYN_STRING, 0);
                if chars[i] == '\\' && i + 1 < chars.len() {
                    i += 1;
                    out[i] = (COLOR_SYN_STRING, 0);
                    i += 1;
                    continue;
                }
                if chars[i] == quote {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        // Numbers
        if ch.is_ascii_digit() {
            while i < chars.len()
                && (chars[i].is_ascii_alphanumeric() || chars[i] == '_' || chars[i] == '.')
            {
                out[i] = (COLOR_SYN_NUMBER, 0);
                i += 1;
            }
            continue;
        }
        // Identifiers -> Keyword / Type / Func / Default
        if ch.is_ascii_alphabetic() || ch == '_' {
            let start = i;
            while i < chars.len() && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            let color = if is_keyword(&word, lang) {
                COLOR_SYN_KEYWORD
            } else if is_type_name(&word) {
                COLOR_SYN_TYPE
            } else if i < chars.len() && chars[i] == '(' {
                COLOR_SYN_FUNC
            } else {
                COLOR_SYN_DEFAULT
            };
            for slot in &mut out[start..i] {
                *slot = (color, 0);
            }
            continue;
        }
        // Operators
        if matches!(
            ch,
            '+' | '-' | '*' | '/' | '%' | '=' | '!' | '<' | '>' | '&' | '|' | '^' | '~' | ':' | '?'
        ) {
            out[i] = (COLOR_SYN_OPERATOR, 0);
        }
        i += 1;
    }
    (out, in_block_comment)
}

fn is_keyword(w: &str, lang: &str) -> bool {
    match lang {
        "Rust" => matches!(
            w,
            "fn" | "let"
                | "mut"
                | "pub"
                | "struct"
                | "enum"
                | "impl"
                | "trait"
                | "use"
                | "mod"
                | "if"
                | "else"
                | "match"
                | "for"
                | "while"
                | "loop"
                | "return"
                | "async"
                | "await"
                | "const"
                | "static"
                | "type"
                | "where"
                | "ref"
                | "move"
                | "in"
                | "as"
                | "self"
                | "Self"
                | "true"
                | "false"
                | "break"
                | "continue"
                | "unsafe"
        ),
        "Go" => matches!(
            w,
            "func" | "package" | "import" | "var" | "const" | "type" | "struct" | "interface"
                | "if" | "else" | "for" | "range" | "switch" | "case" | "default" | "return"
                | "defer" | "go" | "chan" | "select" | "map" | "true" | "false" | "nil"
        ),
        "Python" => matches!(
            w,
            "def" | "class" | "import" | "from" | "as" | "if" | "elif" | "else" | "for" | "while"
                | "return" | "yield" | "async" | "await" | "with" | "try" | "except" | "finally"
                | "True" | "False" | "None" | "and" | "or" | "not" | "in" | "is" | "lambda"
        ),
        "JS" | "TS" => matches!(
            w,
            "function" | "const" | "let" | "var" | "class" | "import" | "export" | "from" | "if"
                | "else" | "for" | "while" | "return" | "async" | "await" | "new" | "this"
                | "true" | "false" | "null" | "undefined" | "interface" | "type"
        ),
        "Shell" => matches!(
            w,
            "if" | "then" | "else" | "elif" | "fi" | "for" | "in" | "do" | "done" | "while"
                | "case" | "esac" | "function" | "local" | "export" | "return"
        ),
        _ => matches!(
            w,
            "fn" | "func" | "def" | "if" | "else" | "for" | "while" | "return" | "true" | "false"
        ),
    }
}

fn is_type_name(w: &str) -> bool {
    matches!(
        w,
        "usize"
            | "isize"
            | "u8"
            | "u16"
            | "u32"
            | "u64"
            | "i8"
            | "i16"
            | "i32"
            | "i64"
            | "f32"
            | "f64"
            | "bool"
            | "char"
            | "str"
            | "String"
            | "Vec"
            | "Option"
            | "Result"
            | "Box"
            | "HashMap"
            | "HashSet"
            | "int"
            | "string"
            | "error"
            | "byte"
    ) || (w.len() >= 2 && w.chars().next().is_some_and(|c| c.is_ascii_uppercase()))
}
