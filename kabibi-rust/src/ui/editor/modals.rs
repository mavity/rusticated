//! Editor modal overlays ported from Go `kabibi/ui/editor/modals.go`:
//! Unsaved Changes, Find & Replace, Keyboard Shortcuts (F1), Go To (Ctrl+G), and Encoding (F8/Alt+E).

use crate::ui::dialog::apply_dialog_shadow;
use crate::ui::editor::encoding::TextEncoding;
use crate::ui::terminal::{CHAR_BOLD, Cell, CellBuf, Color, Rect, Style, char_display_width};
use crate::ui::widget::Theme;

pub const COLOR_MODAL_BG: Color = Color(0x1E293B);
pub const COLOR_MODAL_BORDER: Color = Color(0xFFD700);
pub const COLOR_MODAL_TEXT: Color = Color(0xF1F5F9);
pub const COLOR_MODAL_MUTED: Color = Color(0x94A3B8);
pub const COLOR_MODAL_TITLE_FG: Color = Color(0x111827);
pub const COLOR_MODAL_INPUT_BG: Color = Color(0x0F172A);
pub const COLOR_MODAL_SEL_BG: Color = Color(0x254E70);

/// Active modal overlay inside `Editor`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EditorModal {
    None,
    ConfirmQuit,
    FindReplace {
        replace_mode: bool,
        focus_field: usize, // 0 = find, 1 = replace
        find_buf: String,
        replace_buf: String,
        case_sensitive: bool,
        whole_word: bool,
    },
    GoTo {
        buf: String,
    },
    Help,
    Encoding {
        selected: usize,
        save_as: bool,
    },
}

/// Renders the active `EditorModal` centered over `buf` with Go's feathered drop shadow.
pub fn render_editor_modal(buf: &mut CellBuf, modal: &EditorModal, width: usize, height: usize) {
    match modal {
        EditorModal::None => {}
        EditorModal::ConfirmQuit => {
            draw_modal_box(
                buf,
                width,
                height,
                46,
                7,
                "Unsaved Changes",
                &[
                    "Save changes before closing?",
                    "",
                    "  [Y / F2] Save   [N] Discard   [Esc] Cancel",
                ],
            );
        }
        EditorModal::FindReplace {
            replace_mode,
            focus_field,
            find_buf,
            replace_buf,
            case_sensitive,
            whole_word,
        } => {
            let title = if *replace_mode {
                "Find & Replace"
            } else {
                "Find"
            };
            let cs = if *case_sensitive { "x" } else { " " };
            let ww = if *whole_word { "x" } else { " " };
            let f_mark = if *focus_field == 0 { "▸" } else { " " };
            let r_mark = if *focus_field == 1 { "▸" } else { " " };
            let mut lines = vec![format!("{f_mark} Find:    {find_buf}")];
            if *replace_mode {
                lines.push(format!("{r_mark} Replace: {replace_buf}"));
            }
            lines.push(format!("  [{cs}] Alt+C Case   [{ww}] Alt+W Whole word"));
            if *replace_mode {
                lines.push(String::from(
                    "  [Enter] Replace All  [Alt+R] One  [Tab] Field  [Esc] Close",
                ));
            } else {
                lines.push(String::from(
                    "  [Enter] Find Next  [Shift+F3] Prev  [Ctrl+R] Replace  [Esc] Close",
                ));
            }
            let refs: Vec<&str> = lines.iter().map(|s| s.as_str()).collect();
            draw_modal_box(buf, width, height, 66, lines.len() + 4, title, &refs);
        }
        EditorModal::GoTo { buf: input } => {
            let l1 = format!("▸ Target: {input}");
            let lines = [
                l1.as_str(),
                "  Formats: line | line:col | @char | 0xhex | b<byte>",
                "  [Enter] Jump   [Esc] Cancel",
            ];
            draw_modal_box(buf, width, height, 58, 7, "Go To", &lines);
        }
        EditorModal::Help => {
            let lines = [
                "  F2 / Ctrl+S     Save          Esc / F10 / Ctrl+Q  Close",
                "  F4 / Ctrl+H     Hex mode      F6 / Alt+D          Diff mode",
                "  Alt+S           Diff UNI/SBS  Alt+N / Alt+P       Next/Prev hunk",
                "  F7 / Ctrl+F     Find          Ctrl+R / Shift+F7   Replace",
                "  F3 / Shift+F3   Next / Prev   Ctrl+G              Go To",
                "  F8 / Alt+E      Encoding      Alt+Z               Word wrap",
                "  Shift+Arrows    Select        Ctrl+A / C / X / V  All/Copy/Cut/Paste",
                "  Ctrl+Left/Right Word move     Ctrl+U / K          Kill line",
                "",
                "                  [Esc / F1 / Enter] Close",
            ];
            draw_modal_box(buf, width, height, 72, lines.len() + 4, "Keyboard Shortcuts (F1)", &lines);
        }
        EditorModal::Encoding { selected, save_as } => {
            let mode_str = if *save_as { "Save As" } else { "Reopen As" };
            let title = format!("Encoding ({mode_str})");
            let mut lines = Vec::new();
            for (i, enc) in TextEncoding::ALL.iter().enumerate() {
                let mark = if i == *selected { "▸ " } else { "  " };
                lines.push(format!("{mark}{:<10}  {}", enc.short_name(), enc.display_name()));
            }
            lines.push(String::new());
            lines.push(String::from(
                "  [Up/Down] Select  [Tab] Toggle Reopen/Save  [Enter] Apply  [Esc] Cancel",
            ));
            let refs: Vec<&str> = lines.iter().map(|s| s.as_str()).collect();
            draw_modal_box(buf, width, height, 68, lines.len() + 4, &title, &refs);
        }
    }
}

fn draw_modal_box(
    buf: &mut CellBuf,
    width: usize,
    height: usize,
    desired_w: usize,
    desired_h: usize,
    title: &str,
    lines: &[&str],
) {
    if width < 8 || height < 5 {
        return;
    }
    let mw = desired_w.min(width.saturating_sub(2)).max(12);
    let mh = desired_h.min(height.saturating_sub(2)).max(5);
    let mx = (width.saturating_sub(mw)) / 2;
    let my = (height.saturating_sub(mh)) / 2;

    let rect = Rect {
        x: mx as i32,
        y: my as i32,
        w: mw as i32,
        h: mh as i32,
    };
    apply_dialog_shadow(buf, rect, Theme::default());

    let bg_style = Style::new(COLOR_MODAL_TEXT, COLOR_MODAL_BG, 0);
    let border_style = Style::new(COLOR_MODAL_BORDER, COLOR_MODAL_BG, 0);
    let title_style = Style::new(COLOR_MODAL_TITLE_FG, COLOR_MODAL_BORDER, CHAR_BOLD);

    for dy in 0..mh {
        for dx in 0..mw {
            let ch = if dy == 0 && dx == 0 {
                "╭"
            } else if dy == 0 && dx == mw - 1 {
                "╮"
            } else if dy == mh - 1 && dx == 0 {
                "╰"
            } else if dy == mh - 1 && dx == mw - 1 {
                "╯"
            } else if dy == 0 || dy == mh - 1 {
                "─"
            } else if dx == 0 || dx == mw - 1 {
                "│"
            } else {
                " "
            };
            let st = if dy == 0 || dy == mh - 1 || dx == 0 || dx == mw - 1 {
                border_style
            } else {
                bg_style
            };
            buf.set(
                (mx + dx) as i32,
                (my + dy) as i32,
                Cell {
                    grapheme: ch.to_string(),
                    style: st,
                },
            );
        }
    }

    // Centered bold title on top border
    let t_str = format!(" {title} ");
    let t_w = t_str.chars().count();
    let tx = mx + (mw.saturating_sub(t_w)) / 2;
    for (i, ch) in t_str.chars().enumerate() {
        if tx + i < mx + mw - 1 {
            buf.set(
                (tx + i) as i32,
                my as i32,
                Cell {
                    grapheme: ch.to_string(),
                    style: title_style,
                },
            );
        }
    }

    // Body lines
    let inner_w = mw.saturating_sub(4);
    for (li, line) in lines.iter().enumerate() {
        let y = my + 2 + li;
        if y >= my + mh - 1 {
            break;
        }
        let is_active = line.starts_with('▸');
        let line_style = if is_active {
            Style::new(COLOR_MODAL_TEXT, COLOR_MODAL_SEL_BG, CHAR_BOLD)
        } else if line.trim_start().starts_with('[') {
            Style::new(COLOR_MODAL_MUTED, COLOR_MODAL_BG, 0)
        } else {
            bg_style
        };
        if is_active {
            for dx in 0..inner_w {
                buf.set(
                    (mx + 2 + dx) as i32,
                    y as i32,
                    Cell {
                        grapheme: String::from(" "),
                        style: line_style,
                    },
                );
            }
        }
        let mut col = 0usize;
        for ch in line.chars() {
            let cw = char_display_width(ch).max(1);
            if col + cw > inner_w {
                break;
            }
            buf.set(
                (mx + 2 + col) as i32,
                y as i32,
                Cell {
                    grapheme: ch.to_string(),
                    style: line_style,
                },
            );
            col += cw;
        }
    }
}
