//! Stateful virtual terminal emulator ported from Go `kabibi/ui/terminal/stateful.go`.
//!
//! Interprets ANSI/VT escape sequences (SGR 16/256/truecolor, cursor motion,
//! erase, DEC private modes `?25`/`?1049`, LNM, OSC, combining marks/VS15/VS16,
//! wide glyphs, and scrollback) into a `CellBuf` + `CursorPos`.

use crate::ui::terminal::cell::{
    ANSI16_RGB, CHAR_BLINK, CHAR_BOLD, CHAR_DIM, CHAR_ITALIC, CHAR_RESET_BACKGROUND_DEFAULT,
    CHAR_RESET_FOREGROUND_DEFAULT, CHAR_UNDERLINE, Cell, CellBuf, Color, CursorPos, Style,
    ansi256_to_rgb, blank_cell, char_display_width, classify_soft_wraps, grapheme_display_width,
    is_combining_or_zwj,
};

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum ParseState {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEsc,
    StringSeq,
    StringEsc,
}

/// Stateful virtual terminal matching Go `kabibi/ui/terminal.Terminal`.
#[derive(Clone, Debug)]
pub struct Terminal {
    width: usize,
    height: usize,
    grid: Vec<Cell>,
    touched: Vec<bool>,
    scrollback: Vec<Vec<Cell>>,
    alt_grid: Vec<Cell>,
    saved_main_grid: Vec<Cell>,
    saved_main_cursor: (usize, usize),
    cursor_x: usize,
    cursor_y: usize,
    saved_cursor: (usize, usize),
    scroll_top: usize,
    scroll_bottom: usize,
    pending_wrap: bool,
    cursor_visible: bool,
    alternate: bool,
    lnm_mode: bool,
    reverse_video: bool,
    style: Style,
    retained_height: usize,
    parse_state: ParseState,
    csi_buf: Vec<u8>,
    utf8_buf: [u8; 4],
    utf8_len: usize,
    utf8_expected: usize,
}

impl Terminal {
    /// Creates a stateful terminal with LNM enabled.
    pub fn new(width: usize, height: usize) -> Self {
        let w = width.max(1);
        let h = height.max(1);
        let blank = blank_cell();
        Self {
            width: w,
            height: h,
            grid: vec![blank.clone(); w * h],
            touched: vec![false; h],
            scrollback: Vec::new(),
            alt_grid: vec![blank.clone(); w * h],
            saved_main_grid: vec![blank; w * h],
            saved_main_cursor: (0, 0),
            cursor_x: 0,
            cursor_y: 0,
            saved_cursor: (0, 0),
            scroll_top: 0,
            scroll_bottom: h - 1,
            pending_wrap: false,
            cursor_visible: true,
            alternate: false,
            lnm_mode: true,
            reverse_video: false,
            style: Style::reset_default(),
            retained_height: 0,
            parse_state: ParseState::Ground,
            csi_buf: Vec::with_capacity(32),
            utf8_buf: [0; 4],
            utf8_len: 0,
            utf8_expected: 0,
        }
    }

    /// Feeds raw bytes into the emulator.
    pub fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.feed_byte(b);
        }
        self.retain_snapshot_height();
    }

    /// Feeds a UTF-8 string into the emulator.
    pub fn write_str(&mut self, s: &str) {
        self.write(s.as_bytes());
    }

    fn retain_snapshot_height(&mut self) {
        let h = self.calculate_grid_height();
        if h > self.retained_height {
            self.retained_height = h;
        }
    }

    /// Resizes the terminal without replaying prior output.
    pub fn resize(&mut self, width: usize, height: usize) {
        let w = width.max(1);
        let h = height.max(1);
        if w == self.width && h == self.height {
            return;
        }
        self.retain_snapshot_height();
        let mut new_grid = vec![blank_cell(); w * h];
        let copy_h = self.height.min(h);
        let copy_w = self.width.min(w);
        for y in 0..copy_h {
            for x in 0..copy_w {
                new_grid[y * w + x] = self.grid[y * self.width + x].clone();
            }
        }
        self.grid = new_grid;
        let mut new_touched = vec![false; h];
        new_touched[..copy_h].copy_from_slice(&self.touched[..copy_h]);
        self.touched = new_touched;
        self.alt_grid = vec![blank_cell(); w * h];
        self.saved_main_grid = vec![blank_cell(); w * h];
        self.width = w;
        self.height = h;
        self.scroll_top = 0;
        self.scroll_bottom = h - 1;
        self.cursor_x = self.cursor_x.min(w - 1);
        self.cursor_y = self.cursor_y.min(h - 1);
        self.pending_wrap = false;
    }

    /// Starts a fresh frame at `(width, height)`, matching Go `Terminal.Reset`.
    pub fn reset(&mut self, width: usize, height: usize) {
        let w = width.max(1);
        let h = height.max(1);
        self.width = w;
        self.height = h;
        let blank = blank_cell();
        self.grid.clear();
        self.grid.resize(w * h, blank.clone());
        self.touched.clear();
        self.touched.resize(h, false);
        self.scrollback.clear();
        self.alt_grid.clear();
        self.alt_grid.resize(w * h, blank.clone());
        self.saved_main_grid.clear();
        self.saved_main_grid.resize(w * h, blank);
        self.cursor_x = 0;
        self.cursor_y = 0;
        self.saved_cursor = (0, 0);
        self.scroll_top = 0;
        self.scroll_bottom = h - 1;
        self.pending_wrap = false;
        self.cursor_visible = false;
        self.alternate = false;
        self.lnm_mode = true;
        self.reverse_video = false;
        self.style = Style::reset_default();
        self.retained_height = 0;
        self.parse_state = ParseState::Ground;
        self.csi_buf.clear();
        self.utf8_len = 0;
        self.utf8_expected = 0;
    }

    /// Returns current `(width, height)`.
    #[inline]
    pub fn size(&self) -> (usize, usize) {
        (self.width, self.height)
    }

    /// Interprets one widget frame in a clean, fixed-size terminal.
    pub fn render_ansi(&mut self, text: &str, width: usize, height: usize) -> (CellBuf, CursorPos) {
        let (buf, cursor, _) = self.render_ansi_with_extent(text, width, height);
        (buf, cursor)
    }

    /// Interprets one widget frame and also returns the rendered row extent.
    pub fn render_ansi_with_extent(
        &mut self,
        text: &str,
        width: usize,
        height: usize,
    ) -> (CellBuf, CursorPos, usize) {
        self.reset(width, height);
        self.write_str(text);
        let mut extent = self.calculate_grid_height();
        if extent < self.retained_height {
            extent = self.retained_height;
        }
        if extent > self.height {
            extent = self.height;
        }
        let cursor = self.viewport_cursor();
        if cursor.y + 1 > extent {
            extent = cursor.y + 1;
        }
        if extent > self.height {
            extent = self.height;
        }
        (self.viewport_snapshot(), cursor, extent)
    }

    /// Parses a frame with one spare column to prevent right-margin wide-glyph
    /// clipping, then crops back to `width × height`.
    pub fn render_ansi_for_composition(
        &mut self,
        text: &str,
        width: usize,
        height: usize,
    ) -> (CellBuf, CursorPos, usize) {
        if width == 0 {
            return (CellBuf::default(), CursorPos::default(), 0);
        }
        let (frame, mut cursor, mut extent) = self.render_ansi_with_extent(text, width + 1, height);
        if extent > height {
            extent = height;
        }
        let mut cropped = CellBuf::new(width, height);
        for y in 0..height {
            for x in 0..width {
                cropped.set(x as i32, y as i32, frame.get(x as i32, y as i32));
            }
        }
        if cursor.x >= width {
            cursor.x = width - 1;
        }
        (cropped, cursor, extent)
    }

    /// Returns the visible screen excluding scrollback.
    pub fn viewport_snapshot(&self) -> CellBuf {
        CellBuf {
            width: self.width,
            height: self.height,
            cells: self.grid.clone(),
        }
    }

    fn viewport_cursor(&self) -> CursorPos {
        CursorPos {
            x: self.cursor_x,
            y: self.cursor_y,
            visible: self.cursor_visible,
        }
    }

    /// Reports whether the emulator is currently displaying its alternate screen.
    #[inline]
    pub fn is_alt_screen(&self) -> bool {
        self.alternate
    }

    /// Returns the number of lines currently retained in scrollback.
    #[inline]
    pub fn scrollback_len(&self) -> usize {
        self.scrollback.len()
    }

    /// Returns the full terminal contents (scrollback + touched viewport) and cursor.
    pub fn snapshot(&self) -> (CellBuf, CursorPos) {
        let mut height = self.calculate_grid_height();
        if height < self.retained_height {
            height = self.retained_height;
        }
        let cur = CursorPos {
            x: self.cursor_x,
            y: self.scrollback.len() + self.cursor_y,
            visible: self.cursor_visible,
        };
        if height == 0 {
            return (CellBuf::new(self.width, 0), cur);
        }
        let mut buf = CellBuf::new(self.width, height);
        let sb_len = self.scrollback.len();
        for y in 0..height {
            let base = y * self.width;
            if y < sb_len {
                let row = &self.scrollback[y];
                for x in 0..self.width {
                    buf.cells[base + x] = row.get(x).cloned().unwrap_or_else(blank_cell);
                }
            } else {
                let vy = y - sb_len;
                if vy < self.height {
                    for x in 0..self.width {
                        buf.cells[base + x] = self.grid[vy * self.width + x].clone();
                    }
                }
            }
        }
        classify_soft_wraps(&mut buf);
        (buf, cur)
    }

    fn calculate_grid_height(&self) -> usize {
        if !self.scrollback.is_empty() {
            return self.scrollback.len() + self.height;
        }
        for y in (0..self.height).rev() {
            if self.touched[y] {
                return y + 1;
            }
        }
        0
    }

    fn feed_byte(&mut self, b: u8) {
        match self.parse_state {
            ParseState::Ground => self.feed_ground(b),
            ParseState::Escape => self.feed_escape(b),
            ParseState::Csi => self.feed_csi(b),
            ParseState::Osc => {
                if b == 0x07 {
                    self.parse_state = ParseState::Ground;
                } else if b == 0x1B {
                    self.parse_state = ParseState::OscEsc;
                }
            }
            ParseState::OscEsc => {
                self.parse_state = ParseState::Ground;
            }
            ParseState::StringSeq => {
                if b == 0x07 {
                    self.parse_state = ParseState::Ground;
                } else if b == 0x1B {
                    self.parse_state = ParseState::StringEsc;
                }
            }
            ParseState::StringEsc => {
                self.parse_state = ParseState::Ground;
            }
        }
    }

    fn feed_ground(&mut self, b: u8) {
        if self.utf8_expected > 0 {
            if (b & 0xC0) == 0x80 {
                self.utf8_buf[self.utf8_len] = b;
                self.utf8_len += 1;
                if self.utf8_len == self.utf8_expected {
                    let len = self.utf8_len;
                    self.utf8_len = 0;
                    self.utf8_expected = 0;
                    if let Ok(s) = core::str::from_utf8(&self.utf8_buf[..len]) {
                        if let Some(ch) = s.chars().next() {
                            self.put_char(ch);
                        }
                    }
                }
                return;
            }
            // Invalid continuation: reset UTF-8 decoder and process `b` normally.
            self.utf8_len = 0;
            self.utf8_expected = 0;
        }

        match b {
            0x1B => {
                self.parse_state = ParseState::Escape;
            }
            0x18 | 0x1A => {
                // CAN / SUB: cancel sequence
                self.parse_state = ParseState::Ground;
            }
            b'\r' => {
                self.cursor_x = 0;
                self.pending_wrap = false;
            }
            b'\n' => {
                if self.lnm_mode {
                    self.cursor_x = 0;
                }
                self.line_feed();
            }
            0x08 => {
                self.pending_wrap = false;
                if self.cursor_x > 0 {
                    self.cursor_x -= 1;
                }
            }
            b'\t' => {
                self.pending_wrap = false;
                let next_tab = ((self.cursor_x / 8) + 1) * 8;
                self.cursor_x = next_tab.min(self.width - 1);
            }
            0x00..=0x1F | 0x7F => {}
            0x20..=0x7E => {
                self.put_char(b as char);
            }
            0xC2..=0xDF => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 2;
            }
            0xE0..=0xEF => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 3;
            }
            0xF0..=0xF4 => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 4;
            }
            _ => {}
        }
    }

    fn feed_escape(&mut self, b: u8) {
        match b {
            b'[' => {
                self.csi_buf.clear();
                self.parse_state = ParseState::Csi;
            }
            b']' => {
                self.parse_state = ParseState::Osc;
            }
            b'P' | b'_' | b'^' | b'X' => {
                // DCS / APC / PM / SOS string sequences: consume until ST (`ESC \`) or BEL.
                self.parse_state = ParseState::StringSeq;
            }
            b'7' => {
                self.saved_cursor = (self.cursor_x, self.cursor_y);
                self.parse_state = ParseState::Ground;
            }
            b'8' => {
                self.cursor_x = self.saved_cursor.0.min(self.width - 1);
                self.cursor_y = self.saved_cursor.1.min(self.height - 1);
                self.pending_wrap = false;
                self.parse_state = ParseState::Ground;
            }
            b'c' => {
                let (w, h) = (self.width, self.height);
                self.reset(w, h);
                self.cursor_visible = true;
            }
            b'M' => {
                // Reverse index (respects scroll region)
                if self.cursor_y == self.scroll_top {
                    self.scroll_region_down(self.scroll_top, self.scroll_bottom, 1);
                } else if self.cursor_y > 0 {
                    self.cursor_y -= 1;
                }
                self.pending_wrap = false;
                self.parse_state = ParseState::Ground;
            }
            _ => {
                self.parse_state = ParseState::Ground;
            }
        }
    }

    fn feed_csi(&mut self, b: u8) {
        if (0x40..=0x7E).contains(&b) {
            self.dispatch_csi(b);
            self.parse_state = ParseState::Ground;
        } else if self.csi_buf.len() < 64 {
            self.csi_buf.push(b);
        }
    }

    fn dispatch_csi(&mut self, final_byte: u8) {
        let params_owned = String::from_utf8_lossy(&self.csi_buf).into_owned();
        let is_private = params_owned.starts_with('?');
        let body = if is_private {
            &params_owned[1..]
        } else {
            params_owned.as_str()
        };

        let mut nums: Vec<usize> = Vec::new();
        if !body.is_empty() {
            for part in body.split(';') {
                nums.push(part.parse::<usize>().unwrap_or(0));
            }
        }
        let p0 = nums.first().copied().unwrap_or(0);
        let p1 = nums.get(1).copied().unwrap_or(0);

        match (is_private, final_byte) {
            (false, b'm') => self.apply_sgr_raw(body),
            (false, b'r') => {
                // DECSTBM: set top and bottom scroll margins (1-indexed, inclusive)
                let top = if p0 == 0 { 0 } else { (p0 - 1).min(self.height - 1) };
                let bot = if p1 == 0 {
                    self.height - 1
                } else {
                    (p1 - 1).min(self.height - 1)
                };
                if top < bot {
                    self.scroll_top = top;
                    self.scroll_bottom = bot;
                } else {
                    self.scroll_top = 0;
                    self.scroll_bottom = self.height - 1;
                }
                self.cursor_x = 0;
                self.cursor_y = 0;
                self.pending_wrap = false;
            }
            (false, b'S') => {
                // SU: scroll up `n` lines within scroll region
                let n = p0.max(1);
                self.scroll_region_up(self.scroll_top, self.scroll_bottom, n, false);
            }
            (false, b'T') => {
                // SD: scroll down `n` lines within scroll region
                let n = p0.max(1);
                self.scroll_region_down(self.scroll_top, self.scroll_bottom, n);
            }
            (false, b'L') => {
                // IL: insert `n` blank lines at cursor within scroll region
                if self.cursor_y >= self.scroll_top && self.cursor_y <= self.scroll_bottom {
                    let n = p0.max(1);
                    self.scroll_region_down(self.cursor_y, self.scroll_bottom, n);
                }
            }
            (false, b'M') => {
                // DL: delete `n` lines at cursor within scroll region
                if self.cursor_y >= self.scroll_top && self.cursor_y <= self.scroll_bottom {
                    let n = p0.max(1);
                    self.scroll_region_up(self.cursor_y, self.scroll_bottom, n, false);
                }
            }
            (false, b'@') => {
                // ICH: insert `n` blank chars at cursor on current row
                let n = p0.max(1).min(self.width.saturating_sub(self.cursor_x));
                let row = self.cursor_y * self.width;
                let blank = Cell {
                    grapheme: String::from(" "),
                    style: self.effective_style(),
                };
                self.touched[self.cursor_y] = true;
                for x in (self.cursor_x + n..self.width).rev() {
                    self.grid[row + x] = self.grid[row + x - n].clone();
                }
                for x in self.cursor_x..(self.cursor_x + n).min(self.width) {
                    self.grid[row + x] = blank.clone();
                }
                self.pending_wrap = false;
            }
            (false, b'P') => {
                // DCH: delete `n` chars at cursor on current row
                let n = p0.max(1).min(self.width.saturating_sub(self.cursor_x));
                let row = self.cursor_y * self.width;
                let blank = Cell {
                    grapheme: String::from(" "),
                    style: self.effective_style(),
                };
                self.touched[self.cursor_y] = true;
                for x in self.cursor_x..self.width.saturating_sub(n) {
                    self.grid[row + x] = self.grid[row + x + n].clone();
                }
                for x in self.width.saturating_sub(n)..self.width {
                    self.grid[row + x] = blank.clone();
                }
                self.pending_wrap = false;
            }
            (false, b'A') => {
                let n = p0.max(1);
                self.cursor_y = self.cursor_y.saturating_sub(n);
                self.pending_wrap = false;
            }
            (false, b'B') => {
                let n = p0.max(1);
                self.cursor_y = (self.cursor_y + n).min(self.height - 1);
                self.pending_wrap = false;
            }
            (false, b'C') => {
                let n = p0.max(1);
                self.cursor_x = (self.cursor_x + n).min(self.width - 1);
                self.pending_wrap = false;
            }
            (false, b'D') => {
                let n = p0.max(1);
                self.cursor_x = self.cursor_x.saturating_sub(n);
                self.pending_wrap = false;
            }
            (false, b'E') => {
                let n = p0.max(1);
                self.cursor_y = (self.cursor_y + n).min(self.height - 1);
                self.cursor_x = 0;
                self.pending_wrap = false;
            }
            (false, b'F') => {
                let n = p0.max(1);
                self.cursor_y = self.cursor_y.saturating_sub(n);
                self.cursor_x = 0;
                self.pending_wrap = false;
            }
            (false, b'G') => {
                let col = p0.max(1).saturating_sub(1);
                self.cursor_x = col.min(self.width - 1);
                self.pending_wrap = false;
            }
            (false, b'd') => {
                let row = p0.max(1).saturating_sub(1);
                self.cursor_y = row.min(self.height - 1);
                self.pending_wrap = false;
            }
            (false, b'H' | b'f') => {
                let row = p0.max(1).saturating_sub(1);
                let col = p1.max(1).saturating_sub(1);
                self.cursor_y = row.min(self.height - 1);
                self.cursor_x = col.min(self.width - 1);
                self.pending_wrap = false;
            }
            (false, b'K') => {
                let blank = Cell {
                    grapheme: String::from(" "),
                    style: self.style,
                };
                let y = self.cursor_y;
                self.touched[y] = true;
                match p0 {
                    0 => {
                        for x in self.cursor_x..self.width {
                            self.grid[y * self.width + x] = blank.clone();
                        }
                    }
                    1 => {
                        for x in 0..=self.cursor_x.min(self.width - 1) {
                            self.grid[y * self.width + x] = blank.clone();
                        }
                    }
                    2 => {
                        for x in 0..self.width {
                            self.grid[y * self.width + x] = blank.clone();
                        }
                    }
                    _ => {}
                }
            }
            (false, b'J') => {
                let blank = Cell {
                    grapheme: String::from(" "),
                    style: self.style,
                };
                match p0 {
                    0 => {
                        for x in self.cursor_x..self.width {
                            self.grid[self.cursor_y * self.width + x] = blank.clone();
                        }
                        for y in (self.cursor_y + 1)..self.height {
                            for x in 0..self.width {
                                self.grid[y * self.width + x] = blank.clone();
                            }
                        }
                    }
                    1 => {
                        for y in 0..self.cursor_y {
                            for x in 0..self.width {
                                self.grid[y * self.width + x] = blank.clone();
                            }
                        }
                        for x in 0..=self.cursor_x.min(self.width - 1) {
                            self.grid[self.cursor_y * self.width + x] = blank.clone();
                        }
                    }
                    2 | 3 => {
                        for c in &mut self.grid {
                            *c = blank.clone();
                        }
                        if p0 == 3 {
                            self.scrollback.clear();
                        }
                    }
                    _ => {}
                }
            }
            (false, b's') => {
                self.saved_cursor = (self.cursor_x, self.cursor_y);
            }
            (false, b'u') => {
                self.cursor_x = self.saved_cursor.0.min(self.width - 1);
                self.cursor_y = self.saved_cursor.1.min(self.height - 1);
                self.pending_wrap = false;
            }
            (false, b'h') => {
                if nums.contains(&20) {
                    self.lnm_mode = true;
                }
            }
            (false, b'l') => {
                if nums.contains(&20) {
                    self.lnm_mode = false;
                }
            }
            (true, b'h') => {
                for &code in &nums {
                    match code {
                        25 => self.cursor_visible = true,
                        47 | 1047 | 1049 => {
                            if !self.alternate {
                                self.saved_main_grid = self.grid.clone();
                                self.saved_main_cursor = (self.cursor_x, self.cursor_y);
                                self.grid = vec![blank_cell(); self.width * self.height];
                                self.cursor_x = 0;
                                self.cursor_y = 0;
                                self.pending_wrap = false;
                                self.alternate = true;
                            }
                        }
                        _ => {}
                    }
                }
            }
            (true, b'l') => {
                for &code in &nums {
                    match code {
                        25 => self.cursor_visible = false,
                        47 | 1047 | 1049 => {
                            if self.alternate {
                                self.grid = self.saved_main_grid.clone();
                                self.cursor_x = self.saved_main_cursor.0.min(self.width - 1);
                                self.cursor_y = self.saved_main_cursor.1.min(self.height - 1);
                                self.pending_wrap = false;
                                self.alternate = false;
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }

    fn effective_style(&self) -> Style {
        if !self.reverse_video {
            return self.style;
        }
        let fg_default = self.style.has_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
        let bg_default = self.style.has_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
        let fg = if fg_default {
            Color::rgb(229, 229, 229)
        } else {
            self.style.foreground()
        };
        let bg = if bg_default {
            Color::rgb(0, 0, 0)
        } else {
            self.style.background()
        };
        self.style
            .with_foreground(bg)
            .with_background(fg)
            .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT)
            .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT)
    }

    fn apply_sgr_raw(&mut self, body: &str) {
        if body.is_empty() {
            self.style = Style::reset_default();
            self.reverse_video = false;
            return;
        }
        let parts: Vec<&str> = body.split(';').collect();
        let mut i = 0usize;
        while i < parts.len() {
            let part = parts[i];
            if part.contains(':') {
                let subs: Vec<Option<usize>> = part
                    .split(':')
                    .map(|s| if s.is_empty() { None } else { s.parse::<usize>().ok() })
                    .collect();
                match subs.first().copied().flatten() {
                    Some(4) => {
                        if subs.get(1).copied().flatten() == Some(0) {
                            self.style = self.style.remove_attribute(CHAR_UNDERLINE);
                        } else {
                            self.style = self.style.add_attribute(CHAR_UNDERLINE);
                        }
                    }
                    Some(code @ (38 | 48)) => {
                        let is_fg = code == 38;
                        let mode = subs.get(1).copied().flatten();
                        let color = match mode {
                            Some(5) => subs
                                .get(2)
                                .copied()
                                .flatten()
                                .map(|n| ansi256_to_rgb(n as u8)),
                            Some(2) => {
                                // Supports both `38:2:r:g:b` (5 parts) and ITU T.416 `38:2::r:g:b` (6 parts).
                                if subs.len() >= 6 {
                                    match (
                                        subs[3],
                                        subs[4],
                                        subs[5],
                                    ) {
                                        (Some(r), Some(g), Some(b)) => {
                                            Some(Color::rgb(r as u8, g as u8, b as u8))
                                        }
                                        _ => None,
                                    }
                                } else if subs.len() >= 5 {
                                    match (subs[2], subs[3], subs[4]) {
                                        (Some(r), Some(g), Some(b)) => {
                                            Some(Color::rgb(r as u8, g as u8, b as u8))
                                        }
                                        _ => None,
                                    }
                                } else {
                                    None
                                }
                            }
                            _ => None,
                        };
                        if let Some(c) = color {
                            if is_fg {
                                self.style = self
                                    .style
                                    .with_foreground(c)
                                    .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                            } else {
                                self.style = self
                                    .style
                                    .with_background(c)
                                    .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                            }
                        }
                    }
                    _ => {}
                }
                i += 1;
                continue;
            }
            let n = part.parse::<usize>().unwrap_or(0);
            match n {
                0 => {
                    self.style = Style::reset_default();
                    self.reverse_video = false;
                }
                1 => self.style = self.style.add_attribute(CHAR_BOLD),
                2 => self.style = self.style.add_attribute(CHAR_DIM),
                3 => self.style = self.style.add_attribute(CHAR_ITALIC),
                4 => self.style = self.style.add_attribute(CHAR_UNDERLINE),
                5 | 6 => self.style = self.style.add_attribute(CHAR_BLINK),
                7 => self.reverse_video = true,
                22 => {
                    self.style = self
                        .style
                        .remove_attribute(CHAR_BOLD)
                        .remove_attribute(CHAR_DIM);
                }
                23 => self.style = self.style.remove_attribute(CHAR_ITALIC),
                24 => self.style = self.style.remove_attribute(CHAR_UNDERLINE),
                25 => self.style = self.style.remove_attribute(CHAR_BLINK),
                27 => self.reverse_video = false,
                30..=37 => {
                    let c = ANSI16_RGB[n - 30];
                    self.style = self
                        .style
                        .with_foreground(c)
                        .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                }
                38 => {
                    let p1 = parts.get(i + 1).and_then(|s| s.parse::<usize>().ok());
                    if p1 == Some(5) {
                        if let Some(idx) = parts.get(i + 2).and_then(|s| s.parse::<usize>().ok()) {
                            let c = ansi256_to_rgb(idx as u8);
                            self.style = self
                                .style
                                .with_foreground(c)
                                .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                            i += 2;
                        }
                    } else if p1 == Some(2) && i + 4 < parts.len() {
                        let r = parts[i + 2].parse::<u8>().unwrap_or(0);
                        let g = parts[i + 3].parse::<u8>().unwrap_or(0);
                        let b = parts[i + 4].parse::<u8>().unwrap_or(0);
                        self.style = self
                            .style
                            .with_foreground(Color::rgb(r, g, b))
                            .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                        i += 4;
                    }
                }
                39 => {
                    self.style = self
                        .style
                        .with_foreground(Color(0))
                        .add_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                }
                40..=47 => {
                    let c = ANSI16_RGB[n - 40];
                    self.style = self
                        .style
                        .with_background(c)
                        .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                }
                48 => {
                    let p1 = parts.get(i + 1).and_then(|s| s.parse::<usize>().ok());
                    if p1 == Some(5) {
                        if let Some(idx) = parts.get(i + 2).and_then(|s| s.parse::<usize>().ok()) {
                            let c = ansi256_to_rgb(idx as u8);
                            self.style = self
                                .style
                                .with_background(c)
                                .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                            i += 2;
                        }
                    } else if p1 == Some(2) && i + 4 < parts.len() {
                        let r = parts[i + 2].parse::<u8>().unwrap_or(0);
                        let g = parts[i + 3].parse::<u8>().unwrap_or(0);
                        let b = parts[i + 4].parse::<u8>().unwrap_or(0);
                        self.style = self
                            .style
                            .with_background(Color::rgb(r, g, b))
                            .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                        i += 4;
                    }
                }
                49 => {
                    self.style = self
                        .style
                        .with_background(Color(0))
                        .add_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                }
                90..=97 => {
                    let c = ANSI16_RGB[8 + (n - 90)];
                    self.style = self
                        .style
                        .with_foreground(c)
                        .remove_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
                }
                100..=107 => {
                    let c = ANSI16_RGB[8 + (n - 100)];
                    self.style = self
                        .style
                        .with_background(c)
                        .remove_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
                }
                _ => {}
            }
            i += 1;
        }
    }

    fn scroll_region_up(&mut self, top: usize, bottom: usize, n: usize, push_scrollback: bool) {
        if top > bottom || bottom >= self.height {
            return;
        }
        let region_h = bottom - top + 1;
        let shift = n.min(region_h);
        if push_scrollback && top == 0 && bottom + 1 == self.height && !self.alternate {
            for r in 0..shift {
                let start = r * self.width;
                self.scrollback
                    .push(self.grid[start..start + self.width].to_vec());
            }
        }
        if shift < region_h {
            for y in top..=(bottom - shift) {
                let dst = y * self.width;
                let src = (y + shift) * self.width;
                for x in 0..self.width {
                    self.grid[dst + x] = self.grid[src + x].clone();
                }
                self.touched[y] = true;
            }
        }
        for y in (bottom + 1 - shift)..=bottom {
            let dst = y * self.width;
            for x in 0..self.width {
                self.grid[dst + x] = blank_cell();
            }
            self.touched[y] = true;
        }
    }

    fn scroll_region_down(&mut self, top: usize, bottom: usize, n: usize) {
        if top > bottom || bottom >= self.height {
            return;
        }
        let region_h = bottom - top + 1;
        let shift = n.min(region_h);
        if shift < region_h {
            for y in (top + shift..=bottom).rev() {
                let dst = y * self.width;
                let src = (y - shift) * self.width;
                for x in 0..self.width {
                    self.grid[dst + x] = self.grid[src + x].clone();
                }
                self.touched[y] = true;
            }
        }
        for y in top..(top + shift) {
            let dst = y * self.width;
            for x in 0..self.width {
                self.grid[dst + x] = blank_cell();
            }
            self.touched[y] = true;
        }
    }

    fn line_feed(&mut self) {
        self.pending_wrap = false;
        self.touched[self.cursor_y] = true;
        if self.cursor_y == self.scroll_bottom {
            self.scroll_region_up(self.scroll_top, self.scroll_bottom, 1, true);
        } else if self.cursor_y + 1 < self.height {
            self.cursor_y += 1;
            self.touched[self.cursor_y] = true;
        }
    }

    fn put_char(&mut self, ch: char) {
        if is_combining_or_zwj(ch) {
            // Attach combining mark or variation selector to the preceding cell.
            let target_x = if self.pending_wrap {
                self.width.saturating_sub(1)
            } else if self.cursor_x > 0 {
                self.cursor_x - 1
            } else {
                return;
            };
            let idx = self.cursor_y * self.width + target_x;
            // If target_x is a wide continuation, walk back 1 column to its base cell.
            let base_x = if self.grid[idx].grapheme.is_empty() && target_x > 0 {
                target_x - 1
            } else {
                target_x
            };
            let base_idx = self.cursor_y * self.width + base_x;
            let old_w = grapheme_display_width(&self.grid[base_idx].grapheme);
            self.grid[base_idx].grapheme.push(ch);
            let new_w = grapheme_display_width(&self.grid[base_idx].grapheme);
            // Handle VS15 shrinking a width-2 glyph (like `🐚` + U+FE0E -> width 1).
            if old_w == 2 && new_w == 1 && base_x + 1 < self.width {
                self.grid[base_idx + 1] = blank_cell();
                if !self.pending_wrap && self.cursor_x == base_x + 2 {
                    self.cursor_x = base_x + 1;
                }
            }
            return;
        }

        let w = char_display_width(ch);
        if w == 0 {
            return;
        }

        if self.pending_wrap {
            self.cursor_x = 0;
            self.line_feed();
        }
        if w == 2 && self.cursor_x + 1 >= self.width && self.width >= 2 {
            self.cursor_x = 0;
            self.line_feed();
        }

        let idx = self.cursor_y * self.width + self.cursor_x;
        let eff = self.effective_style();
        self.touched[self.cursor_y] = true;
        self.grid[idx] = Cell {
            grapheme: ch.to_string(),
            style: eff,
        };
        if w == 2 && self.cursor_x + 1 < self.width {
            self.grid[idx + 1] = Cell {
                grapheme: String::new(),
                style: eff,
            };
        }

        if self.cursor_x + w >= self.width {
            self.cursor_x = self.width - 1;
            self.pending_wrap = true;
        } else {
            self.cursor_x += w;
        }
    }
}
