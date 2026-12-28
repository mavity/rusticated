use ratatui::layout::{Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::widgets::{Block, Borders, Clear, Paragraph};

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

    pub fn draw(&self, f: &mut ratatui::Frame, area: Rect) {
        if area.height < 2 || area.width < 4 {
            return;
        }

        let chunks = Layout::default()
            .direction(Direction::Vertical)
            .constraints([
                Constraint::Length(1),
                Constraint::Min(1),
                Constraint::Length(1),
            ])
            .split(area);

        let dirty_mark = if self.dirty { " *" } else { "" };
        let header = format!(
            " EDIT: {}{}  |  Ln {}, Col {} ",
            self.path,
            dirty_mark,
            self.cursor_row + 1,
            self.cursor_col + 1
        );
        f.render_widget(
            Paragraph::new(header).style(
                Style::default()
                    .bg(Color::Blue)
                    .fg(Color::White)
                    .add_modifier(Modifier::BOLD),
            ),
            chunks[0],
        );

        let body_area = chunks[1];
        let vh = body_area.height as usize;
        let gutter_width = 5usize;
        let mut rendered = Vec::with_capacity(vh);
        for row_offset in 0..vh {
            let line_idx = self.scroll_y + row_offset;
            if line_idx < self.lines.len() {
                let text = &self.lines[line_idx];
                if line_idx == self.cursor_row {
                    let b_idx = Self::byte_idx_at_col(text, self.cursor_col);
                    let before = &text[..b_idx];
                    let after = &text[b_idx..];
                    rendered.push(format!("{:>4} │ {}▏{}", line_idx + 1, before, after));
                } else {
                    rendered.push(format!("{:>4} │ {}", line_idx + 1, text));
                }
            } else {
                rendered.push(format!("{:>width$} │ ~", "", width = gutter_width - 1));
            }
        }
        f.render_widget(
            Paragraph::new(rendered.join("\n"))
                .style(Style::default().bg(Color::Black).fg(Color::White)),
            body_area,
        );

        let footer = match &self.prompt {
            EditorPrompt::None => format!(
                " ^S Save  ^F Find  ^G Next  ^Q/Esc Quit  |  {}",
                self.status
            ),
            EditorPrompt::Find(q) => format!(" Find: {}▏  (Enter to search, Esc to cancel)", q),
            EditorPrompt::ConfirmQuit => {
                String::from(" Unsaved changes! Save before closing? [Y]es / [N]o / [C]ancel ")
            }
        };
        f.render_widget(
            Paragraph::new(footer).style(Style::default().bg(Color::DarkGray).fg(Color::Yellow)),
            chunks[2],
        );

        if matches!(self.prompt, EditorPrompt::ConfirmQuit) && area.width >= 44 && area.height >= 7 {
            let popup = Rect {
                x: area.x + (area.width.saturating_sub(42)) / 2,
                y: area.y + (area.height.saturating_sub(5)) / 2,
                width: 42,
                height: 5,
            };
            f.render_widget(Clear, popup);
            let modal = Paragraph::new("Save changes before closing?\n[Y]es   [N]o   [C]ancel")
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .title(" Unsaved Changes ")
                        .style(Style::default().bg(Color::DarkGray).fg(Color::White)),
                )
                .style(Style::default().bg(Color::DarkGray).fg(Color::Yellow));
            f.render_widget(modal, popup);
        }
    }
}
