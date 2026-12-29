use crate::ui;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditorPrompt {
    None,
    Find(String),
    ConfirmQuit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditorOutcome {
    Continue,
    Close,
}

pub struct Editor {
    pub path: String,
    pub lines: Vec<String>,
    pub cursor_row: usize,
    pub cursor_col: usize, // char index within lines[cursor_row]
    pub scroll_y: usize,
    pub dirty: bool,
    pub status: String,
    pub prompt: EditorPrompt,
    pub last_search: String,
    pub standalone: bool,
}

impl Editor {
    pub async fn open(path: String, standalone: bool) -> Self {
        let (lines, status) = match std::fs::read_to_string(&path).await {
            Ok(content) => {
                let mut ls: Vec<String> = content
                    .split('\n')
                    .map(|l| l.strip_suffix('\r').unwrap_or(l).to_string())
                    .collect();
                if ls.is_empty() {
                    ls.push(String::new());
                }
                (ls, format!("Opened {}", path))
            }
            Err(_) => (vec![String::new()], format!("New file {}", path)),
        };

        Self {
            path,
            lines,
            cursor_row: 0,
            cursor_col: 0,
            scroll_y: 0,
            dirty: false,
            status,
            prompt: EditorPrompt::None,
            last_search: String::new(),
            standalone,
        }
    }

    pub async fn save(&mut self) -> bool {
        let content = self.lines.join("\n");
        match std::fs::write(&self.path, content.as_bytes()).await {
            Ok(()) => {
                self.dirty = false;
                self.status = format!("Saved {} ({} lines)", self.path, self.lines.len());
                true
            }
            Err(e) => {
                self.status = format!("Save failed: {:?}", e);
                false
            }
        }
    }

    pub async fn handle_input(&mut self, bytes: &[u8], viewport_height: usize) -> EditorOutcome {
        if bytes.is_empty() {
            return EditorOutcome::Continue;
        }

        match self.prompt.clone() {
            EditorPrompt::ConfirmQuit => {
                match bytes[0] {
                    b'y' | b'Y' => {
                        if self.save().await {
                            return EditorOutcome::Close;
                        }
                        self.prompt = EditorPrompt::None;
                    }
                    b'n' | b'N' => return EditorOutcome::Close,
                    b'c' | b'C' | 0x1b => {
                        self.prompt = EditorPrompt::None;
                        self.status = String::from("Cancelled");
                    }
                    _ => {}
                }
                return EditorOutcome::Continue;
            }
            EditorPrompt::Find(mut query) => {
                match bytes {
                    b"\x1b" => {
                        self.prompt = EditorPrompt::None;
                    }
                    b"\r" | b"\n" => {
                        self.last_search = query.clone();
                        self.prompt = EditorPrompt::None;
                        self.find_next(&query);
                    }
                    b"\x08" | b"\x7f" => {
                        query.pop();
                        self.prompt = EditorPrompt::Find(query);
                    }
                    _ => {
                        for &b in bytes {
                            if b.is_ascii_graphic() || b == b' ' {
                                query.push(b as char);
                            }
                        }
                        self.prompt = EditorPrompt::Find(query);
                    }
                }
                self.ensure_cursor_visible(viewport_height);
                return EditorOutcome::Continue;
            }
            EditorPrompt::None => {}
        }

        match bytes {
            b"\x11" | b"\x1b" | b"\x03" => {
                // Ctrl+Q / Esc / Ctrl+C
                if self.dirty {
                    self.prompt = EditorPrompt::ConfirmQuit;
                } else {
                    return EditorOutcome::Close;
                }
            }
            b"\x13" => {
                // Ctrl+S
                let _ = self.save().await;
            }
            b"\x06" => {
                // Ctrl+F
                self.prompt = EditorPrompt::Find(self.last_search.clone());
            }
            b"\x07" => {
                // Ctrl+G: repeat last search
                if !self.last_search.is_empty() {
                    let q = self.last_search.clone();
                    self.find_next(&q);
                }
            }
            b"\x1b[A" => {
                self.cursor_row = self.cursor_row.saturating_sub(1);
                self.clamp_col();
            }
            b"\x1b[B" => {
                if self.cursor_row + 1 < self.lines.len() {
                    self.cursor_row += 1;
                    self.clamp_col();
                }
            }
            b"\x1b[D" => {
                if self.cursor_col > 0 {
                    self.cursor_col -= 1;
                } else if self.cursor_row > 0 {
                    self.cursor_row -= 1;
                    self.cursor_col = self.lines[self.cursor_row].chars().count();
                }
            }
            b"\x1b[C" => {
                let len = self.lines[self.cursor_row].chars().count();
                if self.cursor_col < len {
                    self.cursor_col += 1;
                } else if self.cursor_row + 1 < self.lines.len() {
                    self.cursor_row += 1;
                    self.cursor_col = 0;
                }
            }
            b"\x1b[H" | b"\x1b[1~" | b"\x01" => {
                self.cursor_col = 0;
            }
            b"\x1b[F" | b"\x1b[4~" | b"\x05" => {
                self.cursor_col = self.lines[self.cursor_row].chars().count();
            }
            b"\x1b[5~" => {
                let step = viewport_height.max(1);
                self.cursor_row = self.cursor_row.saturating_sub(step);
                self.clamp_col();
            }
            b"\x1b[6~" => {
                let step = viewport_height.max(1);
                self.cursor_row = (self.cursor_row + step).min(self.lines.len().saturating_sub(1));
                self.clamp_col();
            }
            b"\x08" | b"\x7f" => {
                self.backspace();
            }
            b"\x1b[3~" => {
                self.delete_char();
            }
            b"\r" | b"\n" => {
                self.insert_newline();
            }
            b"\t" => {
                for _ in 0..4 {
                    self.insert_char(' ');
                }
            }
            _ => {
                for &b in bytes {
                    if b.is_ascii_graphic() || b == b' ' {
                        self.insert_char(b as char);
                    }
                }
            }
        }

        self.ensure_cursor_visible(viewport_height);
        EditorOutcome::Continue
    }

    fn clamp_col(&mut self) {
        let len = self.lines[self.cursor_row].chars().count();
        self.cursor_col = self.cursor_col.min(len);
    }

    fn byte_idx_at_col(line: &str, col: usize) -> usize {
        line.char_indices()
            .nth(col)
            .map(|(i, _)| i)
            .unwrap_or(line.len())
    }

    fn insert_char(&mut self, ch: char) {
        let line = &mut self.lines[self.cursor_row];
        let idx = Self::byte_idx_at_col(line, self.cursor_col);
        line.insert(idx, ch);
        self.cursor_col += 1;
        self.dirty = true;
    }

    fn insert_newline(&mut self) {
        let line = &mut self.lines[self.cursor_row];
        let idx = Self::byte_idx_at_col(line, self.cursor_col);
        let tail = line.split_off(idx);
        self.cursor_row += 1;
        self.lines.insert(self.cursor_row, tail);
        self.cursor_col = 0;
        self.dirty = true;
    }

    fn backspace(&mut self) {
        if self.cursor_col > 0 {
            let line = &mut self.lines[self.cursor_row];
            let idx = Self::byte_idx_at_col(line, self.cursor_col - 1);
            line.remove(idx);
            self.cursor_col -= 1;
            self.dirty = true;
        } else if self.cursor_row > 0 {
            let current = self.lines.remove(self.cursor_row);
            self.cursor_row -= 1;
            let prev = &mut self.lines[self.cursor_row];
            self.cursor_col = prev.chars().count();
            prev.push_str(&current);
            self.dirty = true;
        }
    }

    fn delete_char(&mut self) {
        let line_len = self.lines[self.cursor_row].chars().count();
        if self.cursor_col < line_len {
            let line = &mut self.lines[self.cursor_row];
            let idx = Self::byte_idx_at_col(line, self.cursor_col);
            line.remove(idx);
            self.dirty = true;
        } else if self.cursor_row + 1 < self.lines.len() {
            let next = self.lines.remove(self.cursor_row + 1);
            self.lines[self.cursor_row].push_str(&next);
            self.dirty = true;
        }
    }

    fn find_next(&mut self, query: &str) {
        if query.is_empty() {
            return;
        }
        let total = self.lines.len();
        for offset in 0..total {
            let row = (self.cursor_row + offset) % total;
            let line = &self.lines[row];
            let search_start_byte = if offset == 0 {
                Self::byte_idx_at_col(line, self.cursor_col.saturating_add(1))
            } else {
                0
            };
            if search_start_byte <= line.len() {
                if let Some(found) = line[search_start_byte..].find(query) {
                    let abs_byte = search_start_byte + found;
                    self.cursor_row = row;
                    self.cursor_col = line[..abs_byte].chars().count();
                    self.status = format!("Found '{}' at {}:{}", query, row + 1, self.cursor_col + 1);
                    return;
                }
            }
        }
        self.status = format!("Not found: '{}'", query);
    }

    fn ensure_cursor_visible(&mut self, viewport_height: usize) {
        let vh = viewport_height.max(1);
        if self.cursor_row < self.scroll_y {
            self.scroll_y = self.cursor_row;
        } else if self.cursor_row >= self.scroll_y + vh {
            self.scroll_y = self.cursor_row + 1 - vh;
        }
    }

    pub fn render_cellbuf(&self, width: usize, height: usize) -> (ui::CellBuf, ui::CursorPos) {
        let mut buf = ui::CellBuf::filled(
            width,
            height,
            ui::Style {
                fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
                bg: ui::Color::Rgb(0x00, 0x00, 0x00),
                flags: 0,
            },
        );
        if height < 2 || width < 4 {
            return (buf, ui::CursorPos::default());
        }

        let header_style = ui::Style {
            fg: ui::Color::Rgb(0xff, 0xff, 0xff),
            bg: ui::Color::Rgb(0x00, 0x44, 0xaa),
            flags: ui::cellbuf::STYLE_BOLD,
        };
        let dirty_mark = if self.dirty { " *" } else { "" };
        let header = format!(
            " EDIT: {}{}  |  Ln {}, Col {} ",
            self.path,
            dirty_mark,
            self.cursor_row + 1,
            self.cursor_col + 1
        );
        buf.fill_rect(0, 0, width, 1, header_style);
        buf.write_str(0, 0, &header, header_style);

        let body_h = height.saturating_sub(2);
        let body_style = ui::Style {
            fg: ui::Color::Rgb(0xff, 0xff, 0xff),
            bg: ui::Color::Rgb(0x00, 0x00, 0x00),
            flags: 0,
        };
        let gutter_style = ui::Style {
            fg: ui::Color::Rgb(0x8a, 0x95, 0xa5),
            bg: ui::Color::Rgb(0x00, 0x00, 0x00),
            flags: 0,
        };
        let gutter_width = 7usize; // "1234 │ "
        for row_offset in 0..body_h {
            let y = 1 + row_offset;
            let line_idx = self.scroll_y + row_offset;
            if line_idx < self.lines.len() {
                let gutter = format!("{:>4} │ ", line_idx + 1);
                buf.write_str(0, y, &gutter, gutter_style);
                buf.write_str(gutter_width, y, &self.lines[line_idx], body_style);
            } else {
                buf.write_str(0, y, "     │ ~", gutter_style);
            }
        }

        let footer_style = ui::Style {
            fg: ui::Color::Rgb(0xff, 0xd7, 0x00),
            bg: ui::Color::Rgb(0x2a, 0x2f, 0x36),
            flags: 0,
        };
        let footer = match &self.prompt {
            EditorPrompt::None => format!(
                " ^S Save  ^F Find  ^G Next  ^Q/Esc Quit  |  {}",
                self.status
            ),
            EditorPrompt::Find(q) => format!(" Find: {}  (Enter to search, Esc to cancel)", q),
            EditorPrompt::ConfirmQuit => {
                String::from(" Unsaved changes! Save before closing? [Y]es / [N]o / [C]ancel ")
            }
        };
        buf.fill_rect(0, height - 1, width, 1, footer_style);
        buf.write_str(0, height - 1, &footer, footer_style);

        if matches!(self.prompt, EditorPrompt::ConfirmQuit) && width >= 44 && height >= 7 {
            let pw = 42usize;
            let ph = 5usize;
            let px = (width.saturating_sub(pw)) / 2;
            let py = (height.saturating_sub(ph)) / 2;
            let modal_style = ui::Style {
                fg: ui::Color::Rgb(0xff, 0xd7, 0x00),
                bg: ui::Color::Rgb(0x1a, 0x1f, 0x26),
                flags: 0,
            };
            buf.fill_rect(px, py, pw, ph, modal_style);
            let title = "─ Unsaved Changes ";
            let top = format!("┌{}{}┐", title, "─".repeat(pw.saturating_sub(2 + title.chars().count())));
            let bot = format!("└{}┘", "─".repeat(pw.saturating_sub(2)));
            buf.write_str(px, py, &top, modal_style);
            for ry in 1..ph - 1 {
                buf.write_str(px, py + ry, "│", modal_style);
                buf.write_str(px + pw - 1, py + ry, "│", modal_style);
            }
            buf.write_str(px, py + ph - 1, &bot, modal_style);
            buf.write_str(px + 2, py + 1, "Save changes before closing?", modal_style);
            buf.write_str(px + 2, py + 2, "[Y]es   [N]o   [C]ancel", modal_style);
        }

        let cursor_y = (1 + self.cursor_row.saturating_sub(self.scroll_y)).min(height - 2);
        let cursor_x = (gutter_width + self.cursor_col).min(width.saturating_sub(1));
        let cursor = match &self.prompt {
            EditorPrompt::None => ui::CursorPos {
                x: cursor_x,
                y: cursor_y,
                visible: true,
            },
            EditorPrompt::Find(q) => ui::CursorPos {
                x: (" Find: ".len() + q.chars().count()).min(width.saturating_sub(1)),
                y: height - 1,
                visible: true,
            },
            EditorPrompt::ConfirmQuit => ui::CursorPos {
                x: 0,
                y: 0,
                visible: false,
            },
        };
        (buf, cursor)
    }
}
