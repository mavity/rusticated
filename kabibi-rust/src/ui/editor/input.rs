//! Full Go keybinding dispatch for text, hex, diff, instant-search, RO unlock,
//! and modal modes ported from Go `kabibi/ui/editor/input.go`.

use crate::ui::editor::encoding::{TextEncoding, decode_bytes};
use crate::ui::editor::modals::EditorModal;
use crate::ui::editor::search::{SearchOptions, find_next_hex, find_prev_hex, parse_jump_target};
use crate::ui::editor::{Editor, EditorOutcome};
use crate::ui::widget::{Event, KeyCode, KeyEvent};

/// Handles a single UI event inside `Editor`, returning `EditorOutcome`.
pub fn handle_editor_event(ed: &mut Editor, ev: &Event) -> EditorOutcome {
    if let Event::Paste(text) = ev {
        if ed.ensure_writable() && !ed.hex_mode && !ed.diff_mode {
            ed.insert_text(text);
        }
        return EditorOutcome::Continue;
    }

    let Event::Key(ke) = ev else {
        return EditorOutcome::Continue;
    };

    // 1. Read-only unlock prompt (`type 'edit' + Enter`)
    if ed.ro_unlock_active {
        return handle_ro_unlock_key(ed, ke);
    }

    // 2. Active modal dialog
    if !matches!(ed.modal, EditorModal::None) {
        return handle_modal_key(ed, ke);
    }

    // 3. Instant status-bar search
    if ed.instant_search_active {
        return handle_instant_search_key(ed, ke);
    }

    // 4. Global editor keybindings (matching Go `kabibi/ui/editor/input.go`)
    match ke.code {
        KeyCode::F(1) => {
            ed.modal = EditorModal::Help;
            return EditorOutcome::Continue;
        }
        KeyCode::F(2) => return EditorOutcome::Save,
        KeyCode::Char('s') if ke.mods.ctrl && !ke.mods.alt => return EditorOutcome::Save,
        KeyCode::F(10) => return request_close(ed),
        KeyCode::Char('q' | 'w') if ke.mods.ctrl && !ke.mods.alt => return request_close(ed),
        KeyCode::Char('x') if ke.mods.alt && !ke.mods.ctrl => return request_close(ed),
        KeyCode::Esc => {
            if ed.selection.is_some() {
                ed.selection = None;
                return EditorOutcome::Continue;
            }
            return request_close(ed);
        }
        KeyCode::F(4) => {
            ed.toggle_hex_mode();
            return EditorOutcome::Continue;
        }
        KeyCode::Char('h') if ke.mods.ctrl && !ke.mods.alt => {
            ed.toggle_hex_mode();
            return EditorOutcome::Continue;
        }
        KeyCode::F(6) => {
            ed.toggle_diff_mode();
            return EditorOutcome::Continue;
        }
        KeyCode::Char('d') if ke.mods.alt && !ke.mods.ctrl => {
            ed.toggle_diff_mode();
            return EditorOutcome::Continue;
        }
        KeyCode::F(8) => {
            ed.open_encoding_modal();
            return EditorOutcome::Continue;
        }
        KeyCode::Char('e') if ke.mods.alt && !ke.mods.ctrl => {
            ed.open_encoding_modal();
            return EditorOutcome::Continue;
        }
        KeyCode::Char('z') if ke.mods.alt && !ke.mods.ctrl => {
            ed.wrap_mode = !ed.wrap_mode;
            ed.status_msg = format!(
                "Word wrap {}",
                if ed.wrap_mode { "ON" } else { "OFF" }
            );
            return EditorOutcome::Continue;
        }
        KeyCode::Char('g') if ke.mods.ctrl && !ke.mods.alt => {
            ed.modal = EditorModal::GoTo { buf: String::new() };
            return EditorOutcome::Continue;
        }
        KeyCode::F(7) if ke.mods.shift || ke.mods.ctrl => {
            ed.open_find_replace_modal(true);
            return EditorOutcome::Continue;
        }
        KeyCode::F(7) => {
            ed.open_find_replace_modal(false);
            return EditorOutcome::Continue;
        }
        KeyCode::Char('f') if ke.mods.ctrl && !ke.mods.alt => {
            ed.open_find_replace_modal(false);
            return EditorOutcome::Continue;
        }
        KeyCode::Char('r') if ke.mods.ctrl && !ke.mods.alt => {
            ed.open_find_replace_modal(true);
            return EditorOutcome::Continue;
        }
        KeyCode::F(3) if ke.mods.shift => {
            if ed.hex_mode {
                if !ed.search_query.is_empty() {
                    if let Some(off) = find_prev_hex(&ed.raw_bytes, &ed.search_query, ed.hex_cursor) {
                        ed.hex_cursor = off;
                        ed.ensure_hex_cursor_visible();
                        ed.status_msg = format!("Found at 0x{off:08X}");
                    } else {
                        ed.status_msg = format!("Not found: {}", ed.search_query);
                    }
                }
            } else {
                ed.find_prev();
            }
            return EditorOutcome::Continue;
        }
        KeyCode::F(3) => {
            if ed.hex_mode {
                if !ed.search_query.is_empty() {
                    if let Some(off) = find_next_hex(&ed.raw_bytes, &ed.search_query, ed.hex_cursor + 1) {
                        ed.hex_cursor = off;
                        ed.ensure_hex_cursor_visible();
                        ed.status_msg = format!("Found at 0x{off:08X}");
                    } else {
                        ed.status_msg = format!("Not found: {}", ed.search_query);
                    }
                }
            } else {
                ed.find_next(false);
            }
            return EditorOutcome::Continue;
        }
        _ => {}
    }

    // 5. Mode-specific dispatch
    if ed.diff_mode {
        handle_diff_key(ed, ke);
    } else if ed.hex_mode {
        handle_hex_key(ed, ke);
    } else {
        handle_text_key(ed, ke);
    }
    EditorOutcome::Continue
}

fn request_close(ed: &mut Editor) -> EditorOutcome {
    if ed.dirty {
        ed.modal = EditorModal::ConfirmQuit;
        EditorOutcome::Continue
    } else {
        EditorOutcome::Close
    }
}

fn handle_ro_unlock_key(ed: &mut Editor, ke: &KeyEvent) -> EditorOutcome {
    match ke.code {
        KeyCode::Esc => {
            ed.ro_unlock_active = false;
            ed.ro_unlock_buf.clear();
        }
        KeyCode::Enter => {
            if ed.ro_unlock_buf.trim().eq_ignore_ascii_case("edit") {
                ed.read_only = false;
                ed.hex_read_only = false;
                ed.ro_unlock_active = false;
                ed.ro_unlock_buf.clear();
                ed.status_msg = String::from("Unlocked for editing");
            } else {
                ed.ro_unlock_active = false;
                ed.ro_unlock_buf.clear();
                ed.status_msg = String::from("Still read-only");
            }
        }
        KeyCode::Backspace => {
            ed.ro_unlock_buf.pop();
        }
        KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
            ed.ro_unlock_buf.push(c);
        }
        _ => {}
    }
    EditorOutcome::Continue
}

fn handle_instant_search_key(ed: &mut Editor, ke: &KeyEvent) -> EditorOutcome {
    match ke.code {
        KeyCode::Esc => {
            ed.instant_search_active = false;
            ed.cursor_row = ed.instant_search_origin.0;
            ed.cursor_col = ed.instant_search_origin.1;
            ed.search_matches.clear();
        }
        KeyCode::Enter => {
            ed.instant_search_active = false;
        }
        KeyCode::F(3) | KeyCode::Down => {
            ed.find_next(false);
        }
        KeyCode::Up => {
            ed.find_prev();
        }
        KeyCode::Backspace => {
            ed.search_query.pop();
            ed.refresh_search_matches();
            ed.find_next(true);
        }
        KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
            ed.search_query.push(c);
            ed.refresh_search_matches();
            ed.find_next(true);
        }
        _ => {}
    }
    EditorOutcome::Continue
}

fn handle_modal_key(ed: &mut Editor, ke: &KeyEvent) -> EditorOutcome {
    let modal = ed.modal.clone();
    match modal {
        EditorModal::None => {}
        EditorModal::ConfirmQuit => match ke.code {
            KeyCode::Char('y' | 'Y') | KeyCode::F(2) => {
                ed.modal = EditorModal::None;
                return EditorOutcome::SaveAndClose;
            }
            KeyCode::Char('n' | 'N') => {
                ed.modal = EditorModal::None;
                return EditorOutcome::Close;
            }
            KeyCode::Char('c' | 'C') | KeyCode::Esc => {
                ed.modal = EditorModal::None;
            }
            _ => {}
        },
        EditorModal::Help => match ke.code {
            KeyCode::Esc | KeyCode::F(1) | KeyCode::Enter | KeyCode::Char('q') => {
                ed.modal = EditorModal::None;
            }
            _ => {}
        },
        EditorModal::GoTo { mut buf } => match ke.code {
            KeyCode::Esc => ed.modal = EditorModal::None,
            KeyCode::Enter => {
                ed.modal = EditorModal::None;
                if let Some(target) = parse_jump_target(&buf) {
                    ed.jump_to(target);
                } else {
                    ed.status_msg = format!("Invalid Go-To target: {buf}");
                }
            }
            KeyCode::Backspace => {
                buf.pop();
                ed.modal = EditorModal::GoTo { buf };
            }
            KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
                buf.push(c);
                ed.modal = EditorModal::GoTo { buf };
            }
            _ => {}
        },
        EditorModal::Encoding {
            mut selected,
            mut save_as,
        } => match ke.code {
            KeyCode::Esc => ed.modal = EditorModal::None,
            KeyCode::Up => {
                selected = selected.saturating_sub(1);
                ed.modal = EditorModal::Encoding { selected, save_as };
            }
            KeyCode::Down => {
                selected = (selected + 1).min(TextEncoding::ALL.len() - 1);
                ed.modal = EditorModal::Encoding { selected, save_as };
            }
            KeyCode::Tab => {
                save_as = !save_as;
                ed.modal = EditorModal::Encoding { selected, save_as };
            }
            KeyCode::Enter => {
                let enc = TextEncoding::ALL[selected];
                ed.modal = EditorModal::None;
                if save_as {
                    ed.encoding = enc;
                    ed.dirty = true;
                    ed.sync_raw_bytes_from_lines();
                    ed.status_msg = format!("Encoding set to {} (save to apply)", enc.short_name());
                } else {
                    ed.encoding = enc;
                    let (lines, le) = decode_bytes(&ed.raw_bytes, enc);
                    ed.lines = lines;
                    ed.line_ending = le;
                    ed.cursor_row = 0;
                    ed.cursor_col = 0;
                    ed.scroll_row = 0;
                    ed.recompute_diff();
                    ed.status_msg = format!("Reopened as {}", enc.short_name());
                }
            }
            _ => {}
        },
        EditorModal::FindReplace {
            mut replace_mode,
            mut focus_field,
            mut find_buf,
            mut replace_buf,
            mut case_sensitive,
            mut whole_word,
        } => match ke.code {
            KeyCode::Esc => ed.modal = EditorModal::None,
            KeyCode::F(7) | KeyCode::Char('f') if ke.mods.ctrl || ke.code == KeyCode::F(7) => {
                // Switch to instant status-bar search (matches Go `modals.go`)
                ed.modal = EditorModal::None;
                ed.search_query = find_buf;
                ed.search_opts = SearchOptions {
                    case_sensitive,
                    whole_word,
                    regex: ed.search_opts.regex,
                };
                ed.instant_search_origin = (ed.cursor_row, ed.cursor_col);
                ed.instant_search_active = true;
                ed.refresh_search_matches();
            }
            KeyCode::Char('r') if ke.mods.ctrl => {
                replace_mode = true;
                focus_field = 1;
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Char('c') if ke.mods.alt => {
                case_sensitive = !case_sensitive;
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Char('w') if ke.mods.alt => {
                whole_word = !whole_word;
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Char('x') if ke.mods.alt => {
                ed.search_opts.regex = !ed.search_opts.regex;
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Tab | KeyCode::BackTab | KeyCode::Up | KeyCode::Down if replace_mode => {
                focus_field = if focus_field == 0 { 1 } else { 0 };
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Char('r') if ke.mods.alt && replace_mode => {
                ed.search_query = find_buf.clone();
                ed.search_opts = SearchOptions {
                    case_sensitive,
                    whole_word,
                    regex: ed.search_opts.regex,
                };
                ed.modal = EditorModal::None;
                if ed.ensure_writable() {
                    ed.replace_current(&replace_buf);
                }
            }
            KeyCode::Enter => {
                ed.search_query = find_buf.clone();
                ed.search_opts = SearchOptions {
                    case_sensitive,
                    whole_word,
                    regex: ed.search_opts.regex,
                };
                ed.modal = EditorModal::None;
                if replace_mode {
                    if ed.ensure_writable() {
                        ed.replace_all(&replace_buf);
                    }
                } else if ed.hex_mode {
                    if let Some(off) = find_next_hex(&ed.raw_bytes, &find_buf, ed.hex_cursor + 1) {
                        ed.hex_cursor = off;
                        ed.ensure_hex_cursor_visible();
                        ed.status_msg = format!("Found at 0x{off:08X}");
                    } else {
                        ed.status_msg = format!("Not found: {find_buf}");
                    }
                } else {
                    ed.refresh_search_matches();
                    ed.find_next(true);
                }
            }
            KeyCode::Backspace => {
                if focus_field == 0 || !replace_mode {
                    find_buf.pop();
                } else {
                    replace_buf.pop();
                }
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
                if focus_field == 0 || !replace_mode {
                    find_buf.push(c);
                } else {
                    replace_buf.push(c);
                }
                ed.modal = EditorModal::FindReplace {
                    replace_mode,
                    focus_field,
                    find_buf,
                    replace_buf,
                    case_sensitive,
                    whole_word,
                };
            }
            _ => {}
        },
    }
    EditorOutcome::Continue
}

fn handle_diff_key(ed: &mut Editor, ke: &KeyEvent) {
    let page = ed.last_height.saturating_sub(4).max(1);
    let max_rows = if ed.effective_diff_sbs(ed.last_width) {
        ed.diff_result.sbs.len()
    } else {
        ed.diff_result.unified.len()
    };
    let max_scroll = max_rows.saturating_sub(page);

    match ke.code {
        KeyCode::Char('s') if ke.mods.alt => {
            let cur = ed.effective_diff_sbs(ed.last_width);
            ed.diff_sbs_override = Some(!cur);
            ed.diff_scroll_row = 0;
        }
        KeyCode::Char('n') | KeyCode::Down if ke.mods.alt => {
            ed.jump_diff_hunk(true);
        }
        KeyCode::Char('p') | KeyCode::Up if ke.mods.alt => {
            ed.jump_diff_hunk(false);
        }
        KeyCode::Up => ed.diff_scroll_row = ed.diff_scroll_row.saturating_sub(1),
        KeyCode::Down => ed.diff_scroll_row = (ed.diff_scroll_row + 1).min(max_scroll),
        KeyCode::PageUp => ed.diff_scroll_row = ed.diff_scroll_row.saturating_sub(page),
        KeyCode::PageDown => ed.diff_scroll_row = (ed.diff_scroll_row + page).min(max_scroll),
        KeyCode::Home => ed.diff_scroll_row = 0,
        KeyCode::End => ed.diff_scroll_row = max_scroll,
        _ => {}
    }
}

fn handle_hex_key(ed: &mut Editor, ke: &KeyEvent) {
    let bpr = ed.last_hex_bpr.max(8);
    let len = ed.raw_bytes.len();
    let max_idx = len.saturating_sub(1);
    let page = ed.last_height.saturating_sub(3).max(1) * bpr;

    if ke.mods.ctrl && !ke.mods.alt {
        match ke.code {
            KeyCode::Char('a') => {
                if len > 0 {
                    ed.hex_sel = Some((0, max_idx));
                }
                return;
            }
            KeyCode::Char('c') => {
                ed.copy_hex_selection();
                return;
            }
            _ => {}
        }
    }

    let prev = ed.hex_cursor;
    let moved = match ke.code {
        KeyCode::Tab => {
            ed.hex_ascii_focus = !ed.hex_ascii_focus;
            ed.hex_nibble_high = true;
            return;
        }
        KeyCode::Left => {
            if !ed.hex_ascii_focus && !ke.mods.shift && !ed.hex_nibble_high {
                ed.hex_nibble_high = true;
                return;
            }
            if ed.hex_cursor > 0 {
                ed.hex_cursor -= 1;
                if !ed.hex_ascii_focus && !ke.mods.shift {
                    ed.hex_nibble_high = false;
                    ed.hex_sel = None;
                    ed.ensure_hex_cursor_visible();
                    return;
                }
            }
            true
        }
        KeyCode::Right => {
            if !ed.hex_ascii_focus && !ke.mods.shift && ed.hex_nibble_high {
                ed.hex_nibble_high = false;
                return;
            }
            if len > 0 {
                ed.hex_cursor = (ed.hex_cursor + 1).min(max_idx);
            }
            true
        }
        KeyCode::Backspace => {
            if !ed.hex_ascii_focus && !ed.hex_nibble_high {
                ed.hex_nibble_high = true;
            } else if ed.hex_cursor > 0 {
                ed.hex_cursor -= 1;
                ed.hex_nibble_high = ed.hex_ascii_focus;
            }
            ed.hex_sel = None;
            ed.ensure_hex_cursor_visible();
            return;
        }
        KeyCode::Up => {
            ed.hex_cursor = ed.hex_cursor.saturating_sub(bpr);
            true
        }
        KeyCode::Down => {
            if len > 0 {
                ed.hex_cursor = (ed.hex_cursor + bpr).min(max_idx);
            }
            true
        }
        KeyCode::Home => {
            if ke.mods.ctrl {
                ed.hex_cursor = 0;
            } else {
                ed.hex_cursor -= ed.hex_cursor % bpr;
            }
            true
        }
        KeyCode::End => {
            if len > 0 {
                if ke.mods.ctrl {
                    ed.hex_cursor = max_idx;
                } else {
                    ed.hex_cursor = (ed.hex_cursor - (ed.hex_cursor % bpr) + bpr - 1).min(max_idx);
                }
            }
            true
        }
        KeyCode::PageUp => {
            ed.hex_cursor = ed.hex_cursor.saturating_sub(page);
            true
        }
        KeyCode::PageDown => {
            if len > 0 {
                ed.hex_cursor = (ed.hex_cursor + page).min(max_idx);
            }
            true
        }
        KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
            if ed.ensure_writable() && ed.hex_cursor < ed.raw_bytes.len() {
                if ed.hex_ascii_focus {
                    if (0x20..=0x7E).contains(&(c as u32)) {
                        ed.raw_bytes[ed.hex_cursor] = c as u8;
                        ed.dirty = true;
                        ed.sync_lines_from_raw_bytes();
                        if ed.hex_cursor + 1 < ed.raw_bytes.len() {
                            ed.hex_cursor += 1;
                        }
                    }
                } else if let Some(nib) = c.to_digit(16) {
                    let b = ed.raw_bytes[ed.hex_cursor];
                    if ed.hex_nibble_high {
                        ed.raw_bytes[ed.hex_cursor] = ((nib as u8) << 4) | (b & 0x0F);
                        ed.hex_nibble_high = false;
                    } else {
                        ed.raw_bytes[ed.hex_cursor] = (b & 0xF0) | (nib as u8);
                        ed.hex_nibble_high = true;
                        if ed.hex_cursor + 1 < ed.raw_bytes.len() {
                            ed.hex_cursor += 1;
                        }
                    }
                    ed.dirty = true;
                    ed.sync_lines_from_raw_bytes();
                }
            }
            false
        }
        _ => false,
    };

    if moved {
        ed.hex_nibble_high = true;
        if ke.mods.shift {
            let anchor = ed.hex_sel.map(|(a, _)| a).unwrap_or(prev);
            ed.hex_sel = Some((anchor, ed.hex_cursor));
        } else {
            ed.hex_sel = None;
        }
        ed.ensure_hex_cursor_visible();
    }
}

fn handle_text_key(ed: &mut Editor, ke: &KeyEvent) {
    let shift = ke.mods.shift;
    let ctrl = ke.mods.ctrl;
    let alt = ke.mods.alt;

    // Clipboard, undo/redo & line-kill shortcuts
    if ctrl && !alt {
        match ke.code {
            KeyCode::Char('z') if shift => {
                if ed.ensure_writable() {
                    ed.redo();
                }
                return;
            }
            KeyCode::Char('z') => {
                if ed.ensure_writable() {
                    ed.undo();
                }
                return;
            }
            KeyCode::Char('y') => {
                if ed.ensure_writable() {
                    ed.redo();
                }
                return;
            }
            KeyCode::Char('a') => {
                let last_row = ed.lines.len().saturating_sub(1);
                let last_col = ed.lines[last_row].chars().count();
                ed.selection = Some(((0, 0), (last_row, last_col)));
                ed.cursor_row = last_row;
                ed.cursor_col = last_col;
                return;
            }
            KeyCode::Char('c') => {
                ed.copy_selection();
                return;
            }
            KeyCode::Char('x') => {
                if ed.ensure_writable() {
                    ed.cut_selection();
                }
                return;
            }
            KeyCode::Char('v') => {
                if ed.ensure_writable() {
                    let clip = ed.clipboard.clone();
                    if !clip.is_empty() {
                        ed.insert_text(&clip);
                    }
                }
                return;
            }
            KeyCode::Char('u') => {
                if ed.ensure_writable() {
                    ed.kill_to_line_start();
                }
                return;
            }
            KeyCode::Char('k') => {
                if ed.ensure_writable() {
                    ed.kill_to_line_end();
                }
                return;
            }
            KeyCode::Char('e') => {
                ed.move_to_line_end(shift);
                return;
            }
            _ => {}
        }
    }

    if alt && !ctrl {
        match ke.code {
            KeyCode::Char('b') => {
                ed.move_word_left(shift);
                return;
            }
            KeyCode::Char('f') => {
                ed.move_word_right(shift);
                return;
            }
            KeyCode::Char('d') => {
                if ed.ensure_writable() {
                    ed.delete_word_forward();
                }
                return;
            }
            _ => {}
        }
    }

    match ke.code {
        KeyCode::Left => {
            if ctrl || alt {
                ed.move_word_left(shift);
            } else {
                ed.move_left(shift);
            }
        }
        KeyCode::Right => {
            if ctrl || alt {
                ed.move_word_right(shift);
            } else {
                ed.move_right(shift);
            }
        }
        KeyCode::Up => ed.move_up(shift),
        KeyCode::Down => ed.move_down(shift),
        KeyCode::Home => {
            if ctrl {
                ed.move_to_doc_start(shift);
            } else {
                ed.move_to_line_start(shift);
            }
        }
        KeyCode::End => {
            if ctrl {
                ed.move_to_doc_end(shift);
            } else {
                ed.move_to_line_end(shift);
            }
        }
        KeyCode::PageUp => {
            let page = ed.last_height.saturating_sub(3).max(1);
            ed.move_vertical(-(page as isize), shift);
        }
        KeyCode::PageDown => {
            let page = ed.last_height.saturating_sub(3).max(1);
            ed.move_vertical(page as isize, shift);
        }
        KeyCode::Enter => {
            if ed.ensure_writable() {
                ed.insert_newline();
            }
        }
        KeyCode::Tab => {
            if ed.ensure_writable() {
                ed.insert_text("\t");
            }
        }
        KeyCode::Backspace => {
            if ed.ensure_writable() {
                if ctrl || alt {
                    ed.delete_word_backward();
                } else {
                    ed.backspace();
                }
            }
        }
        KeyCode::Delete => {
            if ed.ensure_writable() {
                if ctrl || alt {
                    ed.delete_word_forward();
                } else {
                    ed.delete_forward();
                }
            }
        }
        KeyCode::Char(c) if !ctrl && !alt => {
            if ed.ensure_writable() {
                let mut s = String::new();
                s.push(c);
                ed.insert_text(&s);
            }
        }
        _ => {}
    }
}
