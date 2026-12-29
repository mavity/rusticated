//! Canonical `CellBuf`, packed `Style`, `ToANSI`, and soft-wrap classification
//! ported directly from Go `kabibi/ui/terminal/cell.go`.

use crate::ui::terminal::stateful::Terminal;

/// 24-bit RGB color (`0xRRGGBB`).
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct Color(pub u32);

impl Color {
    /// Constructs a 24-bit RGB color from `(r, g, b)`.
    #[inline]
    pub const fn rgb(r: u8, g: u8, b: u8) -> Self {
        Self(((r as u32) << 16) | ((g as u32) << 8) | (b as u32))
    }

    /// Returns `(r, g, b)` components.
    #[inline]
    pub const fn to_rgb(self) -> (u8, u8, u8) {
        (
            ((self.0 >> 16) & 0xFF) as u8,
            ((self.0 >> 8) & 0xFF) as u8,
            (self.0 & 0xFF) as u8,
        )
    }
}

/// Bitmask of character style and buffer-internal attributes.
pub type CharAttributes = u16;

/// Foreground uses terminal default color.
pub const CHAR_RESET_FOREGROUND_DEFAULT: CharAttributes = 1 << 0;
/// Background uses terminal default color.
pub const CHAR_RESET_BACKGROUND_DEFAULT: CharAttributes = 1 << 1;
/// Bold / high-intensity text.
pub const CHAR_BOLD: CharAttributes = 1 << 2;
/// Dim / faint text.
pub const CHAR_DIM: CharAttributes = 1 << 3;
/// Italic text.
pub const CHAR_ITALIC: CharAttributes = 1 << 4;
/// Underlined text.
pub const CHAR_UNDERLINE: CharAttributes = 1 << 5;
/// Blinking text.
pub const CHAR_BLINK: CharAttributes = 1 << 6;
/// Row ends in a soft wrap into the next row.
pub const CHAR_SOFT_WRAP: CharAttributes = 1 << 7;

const FONT_MASK: CharAttributes = CHAR_BOLD | CHAR_DIM | CHAR_ITALIC | CHAR_UNDERLINE | CHAR_BLINK;

/// Packed 64-bit style: `fR(8) fG(8) fB(8) attributes(16) bR(8) bG(8) bB(8)`.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct Style(pub u64);

impl Style {
    /// Creates a new packed `Style`.
    #[inline]
    pub const fn new(fg: Color, bg: Color, attributes: CharAttributes) -> Self {
        Self(
            (((fg.0 & 0xFFFFFF) as u64) << 40)
                | ((attributes as u64) << 24)
                | ((bg.0 & 0xFFFFFF) as u64),
        )
    }

    /// Default terminal style (default foreground and default background, no font attributes).
    #[inline]
    pub const fn reset_default() -> Self {
        Self::new(
            Color(0),
            Color(0),
            CHAR_RESET_FOREGROUND_DEFAULT | CHAR_RESET_BACKGROUND_DEFAULT,
        )
    }

    /// Returns the 24-bit foreground color.
    #[inline]
    pub const fn foreground(self) -> Color {
        Color(((self.0 >> 40) & 0xFFFFFF) as u32)
    }

    /// Returns the 24-bit background color.
    #[inline]
    pub const fn background(self) -> Color {
        Color((self.0 & 0xFFFFFF) as u32)
    }

    /// Returns the attribute bitmask.
    #[inline]
    pub const fn attributes(self) -> CharAttributes {
        ((self.0 >> 24) & 0xFFFF) as u16
    }

    /// Reports whether any bit in `f` is set.
    #[inline]
    pub const fn has_attribute(self, f: CharAttributes) -> bool {
        (self.attributes() & f) != 0
    }

    /// Returns a copy with foreground color replaced.
    #[inline]
    pub const fn with_foreground(self, c: Color) -> Self {
        Self((self.0 & !(0xFFFFFFu64 << 40)) | (((c.0 & 0xFFFFFF) as u64) << 40))
    }

    /// Returns a copy with background color replaced.
    #[inline]
    pub const fn with_background(self, c: Color) -> Self {
        Self((self.0 & !0xFFFFFFu64) | ((c.0 & 0xFFFFFF) as u64))
    }

    /// Returns a copy with attribute bitmask replaced.
    #[inline]
    pub const fn with_attributes(self, attributes: CharAttributes) -> Self {
        Self((self.0 & !(0xFFFFu64 << 24)) | ((attributes as u64) << 24))
    }

    /// Returns a copy with `attribute` set.
    #[inline]
    pub const fn add_attribute(self, attribute: CharAttributes) -> Self {
        Self(self.0 | ((attribute as u64) << 24))
    }

    /// Returns a copy with `attribute` cleared.
    #[inline]
    pub const fn remove_attribute(self, attribute: CharAttributes) -> Self {
        Self(self.0 & !((attribute as u64) << 24))
    }
}

/// A single terminal character (full grapheme cluster) and its visual style.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cell {
    /// Grapheme cluster string. Empty `""` marks the trailing half of a double-wide cell.
    pub grapheme: String,
    /// Packed visual style.
    pub style: Style,
}

impl Default for Cell {
    fn default() -> Self {
        Self {
            grapheme: String::new(),
            style: Style(0),
        }
    }
}

/// Returns a rendered blank: a single space with default colors and no attributes.
#[inline]
pub fn blank_cell() -> Cell {
    Cell {
        grapheme: String::from(" "),
        style: Style::reset_default(),
    }
}

/// Reports whether a grapheme carries no drawable content (wide-char continuation).
#[inline]
pub fn no_content(s: &str) -> bool {
    s.is_empty()
}

/// Bounded 2D rectangle.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

/// Hardware cursor position inside a virtual terminal buffer.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct CursorPos {
    pub x: usize,
    pub y: usize,
    pub visible: bool,
}

/// Bounded 2D buffer of styled terminal cells.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CellBuf {
    pub width: usize,
    pub height: usize,
    pub(crate) cells: Vec<Cell>,
}

impl CellBuf {
    /// Allocates a new `w × h` buffer filled with blank cells.
    pub fn new(w: usize, h: usize) -> Self {
        let blank = blank_cell();
        Self {
            width: w,
            height: h,
            cells: vec![blank; w.saturating_mul(h)],
        }
    }

    /// Allocates a new `w × h` buffer filled with spaces carrying `style`.
    pub fn filled(w: usize, h: usize, style: Style) -> Self {
        let c = Cell {
            grapheme: String::from(" "),
            style,
        };
        Self {
            width: w,
            height: h,
            cells: vec![c; w.saturating_mul(h)],
        }
    }

    #[inline]
    fn index(&self, x: i32, y: i32) -> Option<usize> {
        if x < 0 || y < 0 || (x as usize) >= self.width || (y as usize) >= self.height {
            return None;
        }
        Some((y as usize) * self.width + (x as usize))
    }

    /// Returns a clone of the cell at `(x, y)` or a zero cell if out of bounds.
    pub fn get(&self, x: i32, y: i32) -> Cell {
        match self.index(x, y) {
            Some(idx) => self.cells[idx].clone(),
            None => Cell::default(),
        }
    }

    /// Returns a reference to the cell at `(x, y)` if in bounds.
    #[inline]
    pub fn get_ref(&self, x: usize, y: usize) -> Option<&Cell> {
        if x < self.width && y < self.height {
            Some(&self.cells[y * self.width + x])
        } else {
            None
        }
    }

    /// Sets the cell at `(x, y)` if in bounds.
    pub fn set(&mut self, x: i32, y: i32, c: Cell) {
        if let Some(idx) = self.index(x, y) {
            self.cells[idx] = c;
        }
    }

    /// Fills `r` with `c`, clipped to the buffer bounds.
    pub fn fill(&mut self, r: Rect, c: &Cell) {
        if r.w <= 0 || r.h <= 0 {
            return;
        }
        for dy in 0..r.h {
            let y = r.y + dy;
            if y < 0 || (y as usize) >= self.height {
                continue;
            }
            for dx in 0..r.w {
                let x = r.x + dx;
                if x < 0 || (x as usize) >= self.width {
                    continue;
                }
                self.set(x, y, c.clone());
            }
        }
    }

    /// Copies non-continuation cells from `src` into `self` at `(x, y)`.
    pub fn blit(&mut self, src: &CellBuf, x: i32, y: i32) {
        for sy in 0..src.height {
            for sx in 0..src.width {
                let cell = &src.cells[sy * src.width + sx];
                if no_content(&cell.grapheme) {
                    continue;
                }
                self.set(x + sx as i32, y + sy as i32, cell.clone());
            }
        }
    }

    /// Replaces the destination rectangle with `src` while resolving default
    /// foreground/background channels against each destination cell.
    pub fn blit_with_reset_fallback(&mut self, src: &CellBuf, x: i32, y: i32) {
        if src.width == 0 || src.height == 0 {
            return;
        }
        let left = 0i32.max(x);
        let top = 0i32.max(y);
        let right = (self.width as i32).min(x + src.width as i32);
        let bottom = (self.height as i32).min(y + src.height as i32);
        if left >= right || top >= bottom {
            return;
        }
        clear_overlapping_wide_cells(self, left, top, right, bottom);
        for sy in 0..src.height {
            let dy = y + sy as i32;
            if dy < top || dy >= bottom {
                continue;
            }
            for sx in 0..src.width {
                let dx = x + sx as i32;
                if dx < left || dx >= right {
                    continue;
                }
                let source = &src.cells[sy * src.width + sx];
                let destination = self.get(dx, dy);
                let source_style = source.style;
                let dest_style = destination.style;
                let mut attrs = source_style.attributes();
                let mut fg = source_style.foreground();
                let mut bg = source_style.background();
                if (attrs & CHAR_RESET_FOREGROUND_DEFAULT) != 0 {
                    fg = dest_style.foreground();
                    attrs = (attrs & !CHAR_RESET_FOREGROUND_DEFAULT)
                        | (dest_style.attributes() & CHAR_RESET_FOREGROUND_DEFAULT);
                }
                if (attrs & CHAR_RESET_BACKGROUND_DEFAULT) != 0 {
                    bg = dest_style.background();
                    attrs = (attrs & !CHAR_RESET_BACKGROUND_DEFAULT)
                        | (dest_style.attributes() & CHAR_RESET_BACKGROUND_DEFAULT);
                }
                self.set(
                    dx,
                    dy,
                    Cell {
                        grapheme: source.grapheme.clone(),
                        style: Style::new(fg, bg, attrs),
                    },
                );
            }
        }
    }

    /// Writes a UTF-8 string starting at `(x, y)` with `style`, returning the next column.
    pub fn write_str(&mut self, x: usize, y: usize, text: &str, style: Style) -> usize {
        if y >= self.height {
            return x;
        }
        let mut col = x;
        let mut chars = text.chars().peekable();
        while let Some(ch) = chars.next() {
            if col >= self.width {
                break;
            }
            let mut cluster = String::new();
            cluster.push(ch);
            while let Some(&next) = chars.peek() {
                if is_combining_or_zwj(next) {
                    cluster.push(next);
                    chars.next();
                } else {
                    break;
                }
            }
            let w = grapheme_display_width(&cluster);
            if w == 0 {
                if col > x {
                    let prev_idx = y * self.width + (col - 1);
                    self.cells[prev_idx].grapheme.push_str(&cluster);
                }
                continue;
            }
            if w == 2 && col + 1 >= self.width {
                break;
            }
            self.cells[y * self.width + col] = Cell {
                grapheme: cluster,
                style,
            };
            if w == 2 {
                self.cells[y * self.width + col + 1] = Cell {
                    grapheme: String::new(),
                    style,
                };
            }
            col += w;
        }
        col
    }

    /// Returns the backing cell slice.
    #[inline]
    pub fn cells(&self) -> &[Cell] {
        &self.cells
    }

    /// Returns a mutable reference to the backing cell slice.
    #[inline]
    pub fn cells_mut(&mut self) -> &mut [Cell] {
        &mut self.cells
    }
}

fn clear_overlapping_wide_cells(buf: &mut CellBuf, left: i32, top: i32, right: i32, bottom: i32) {
    for y in top..bottom {
        for x in 0..(buf.width as i32) {
            let cell = buf.get(x, y);
            if cell.grapheme.is_empty() {
                continue;
            }
            let cell_width = grapheme_display_width(&cell.grapheme) as i32;
            if cell_width <= 1 || x >= right || x + cell_width <= left {
                continue;
            }
            let end = (x + cell_width).min(buf.width as i32);
            for col in x..end {
                let mut overlapped = buf.get(col, y);
                overlapped.grapheme = String::from(" ");
                buf.set(col, y, overlapped);
            }
        }
    }
}

/// Returns a new `CellBuf` covering rows `[start_row, start_row + rows)`.
pub fn new_sub_buf(src: &CellBuf, start_row: usize, rows: usize) -> CellBuf {
    let start = start_row.min(src.height);
    let end = start.saturating_add(rows).min(src.height);
    let actual_rows = end - start;
    CellBuf {
        width: src.width,
        height: actual_rows,
        cells: src.cells[start * src.width..end * src.width].to_vec(),
    }
}

/// Exchanges the backing arrays of two `CellBuf`s in O(1).
pub fn swap_buf_cells(a: &mut CellBuf, b: &mut CellBuf) {
    core::mem::swap(&mut a.cells, &mut b.cells);
}

/// Standard 16-color ANSI palette mapped to canonical RGB values.
pub const ANSI16_RGB: [Color; 16] = [
    Color(0x000000),
    Color(0x800000),
    Color(0x008000),
    Color(0x808000),
    Color(0x000080),
    Color(0x800080),
    Color(0x008080),
    Color(0xc0c0c0),
    Color(0x808080),
    Color(0xff0000),
    Color(0x00ff00),
    Color(0xffff00),
    Color(0x0000ff),
    Color(0xff00ff),
    Color(0x00ffff),
    Color(0xffffff),
];

/// Canonical RGB value for a 256-color palette index.
pub fn ansi256_to_rgb(idx: u8) -> Color {
    if idx < 16 {
        return ANSI16_RGB[idx as usize];
    }
    if idx >= 232 {
        let v = 8u32 + ((idx - 232) as u32) * 10;
        return Color((v << 16) | (v << 8) | v);
    }
    let i = (idx - 16) as usize;
    let conv = |c: usize| -> u32 {
        if c == 0 { 0 } else { (55 + c * 40) as u32 }
    };
    let r = conv(i / 36);
    let g = conv((i / 6) % 6);
    let b = conv(i % 6);
    Color((r << 16) | (g << 8) | b)
}

fn color_to_ansi16(rgb: Color) -> i32 {
    for (i, &c) in ANSI16_RGB.iter().enumerate() {
        if rgb == c {
            return i as i32;
        }
    }
    -1
}

fn rgb_to_256(r: u8, g: u8, b: u8) -> u8 {
    if r == g && g == b {
        if r < 8 {
            return 16;
        }
        if r > 248 {
            return 231;
        }
        return (232 + (((r - 8) as f32) / 247.0 * 23.0) as i32) as u8;
    }
    let r_idx = ((r as f32) / 255.0 * 5.0) as i32;
    let g_idx = ((g as f32) / 255.0 * 5.0) as i32;
    let b_idx = ((b as f32) / 255.0 * 5.0) as i32;
    (16 + (36 * r_idx) + (6 * g_idx) + b_idx) as u8
}

struct SgrBuf {
    b: [u8; 192],
    n: usize,
}

impl SgrBuf {
    fn new() -> Self {
        Self {
            b: [0u8; 192],
            n: 0,
        }
    }

    fn push_str(&mut self, s: &str) {
        let bytes = s.as_bytes();
        let len = bytes.len().min(self.b.len().saturating_sub(self.n));
        self.b[self.n..self.n + len].copy_from_slice(&bytes[..len]);
        self.n += len;
    }

    fn push_byte(&mut self, c: u8) {
        if self.n < self.b.len() {
            self.b[self.n] = c;
            self.n += 1;
        }
    }

    fn push_num(&mut self, v: i32) {
        if v < 10 {
            self.push_byte(b'0' + v as u8);
        } else if v < 100 {
            self.push_byte(b'0' + (v / 10) as u8);
            self.push_byte(b'0' + (v % 10) as u8);
        } else {
            self.push_byte(b'0' + (v / 100) as u8);
            self.push_byte(b'0' + ((v / 10) % 10) as u8);
            self.push_byte(b'0' + (v % 10) as u8);
        }
    }

    fn as_str(&self) -> &str {
        core::str::from_utf8(&self.b[..self.n]).unwrap_or("")
    }
}

fn collect_attr_codes(old_attrs: CharAttributes, new_attrs: CharAttributes, out: &mut [i32; 9]) -> usize {
    let old_f = old_attrs & FONT_MASK;
    let new_f = new_attrs & FONT_MASK;
    let removed = old_f & !new_f;
    let mut added = new_f & !old_f;

    let mut n = 0usize;
    if (removed & (CHAR_BOLD | CHAR_DIM)) != 0 {
        out[n] = 22;
        n += 1;
        if (new_f & CHAR_BOLD) != 0 {
            added |= CHAR_BOLD;
        }
        if (new_f & CHAR_DIM) != 0 {
            added |= CHAR_DIM;
        }
    }
    if (removed & CHAR_ITALIC) != 0 {
        out[n] = 23;
        n += 1;
    }
    if (removed & CHAR_UNDERLINE) != 0 {
        out[n] = 24;
        n += 1;
    }
    if (removed & CHAR_BLINK) != 0 {
        out[n] = 25;
        n += 1;
    }
    if (added & CHAR_BOLD) != 0 {
        out[n] = 1;
        n += 1;
    }
    if (added & CHAR_DIM) != 0 {
        out[n] = 2;
        n += 1;
    }
    if (added & CHAR_ITALIC) != 0 {
        out[n] = 3;
        n += 1;
    }
    if (added & CHAR_UNDERLINE) != 0 {
        out[n] = 4;
        n += 1;
    }
    if (added & CHAR_BLINK) != 0 {
        out[n] = 5;
        n += 1;
    }
    n
}

fn write_attr_delta(p: &mut SgrBuf, old_attrs: CharAttributes, new_attrs: CharAttributes) {
    let mut codes = [0i32; 9];
    let n = collect_attr_codes(old_attrs, new_attrs, &mut codes);
    if n == 0 {
        return;
    }
    p.push_str("\x1b[");
    for (i, &code) in codes.iter().take(n).enumerate() {
        if i > 0 {
            p.push_byte(b';');
        }
        p.push_num(code);
    }
    p.push_byte(b'm');
}

fn write_ext_prefix(p: &mut SgrBuf, off: i32, ext256: bool) {
    if off == 0 {
        p.push_str("38;");
    } else {
        p.push_str("48;");
    }
    if ext256 {
        p.push_str("5;");
    } else {
        p.push_str("2;");
    }
}

fn write_color_delta(
    p: &mut SgrBuf,
    off: i32,
    old_def: bool,
    old_rgb: Color,
    new_def: bool,
    new_rgb: Color,
) {
    let new_rgb = Color(new_rgb.0 & 0xFFFFFF);
    let old_rgb = Color(old_rgb.0 & 0xFFFFFF);

    if new_def {
        if !old_def {
            p.push_str("\x1b[");
            p.push_num(39 + off);
            p.push_byte(b'm');
        }
        return;
    }
    if !old_def && new_rgb == old_rgb {
        return;
    }

    let idx = color_to_ansi16(new_rgb);
    if idx >= 0 {
        p.push_str("\x1b[");
        if idx < 8 {
            p.push_num(30 + off + idx);
        } else {
            p.push_num(90 + off + idx - 8);
        }
        p.push_byte(b'm');
        return;
    }

    let (r, g, b) = new_rgb.to_rgb();
    let n = rgb_to_256(r, g, b);

    if ansi256_to_rgb(n) == new_rgb {
        p.push_str("\x1b[");
        write_ext_prefix(p, off, true);
        p.push_num(n as i32);
        p.push_byte(b'm');
        return;
    }

    let need_256 = if old_def {
        true
    } else {
        let (or, og, ob) = old_rgb.to_rgb();
        rgb_to_256(or, og, ob) != n
    };
    if need_256 {
        p.push_str("\x1b[");
        write_ext_prefix(p, off, true);
        p.push_num(n as i32);
        p.push_byte(b'm');
    }
    p.push_str("\x1b[");
    write_ext_prefix(p, off, false);
    p.push_num(r as i32);
    p.push_byte(b';');
    p.push_num(g as i32);
    p.push_byte(b';');
    p.push_num(b as i32);
    p.push_byte(b'm');
}

fn emit_style_delta(sb: &mut String, old_style: Style, new_style: Style) {
    let old_attrs = old_style.attributes();
    let new_attrs = new_style.attributes();

    let old_fg_def = old_style.has_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
    let old_bg_def = old_style.has_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
    let new_fg_def = new_style.has_attribute(CHAR_RESET_FOREGROUND_DEFAULT);
    let new_bg_def = new_style.has_attribute(CHAR_RESET_BACKGROUND_DEFAULT);
    let old_fg = old_style.foreground();
    let old_bg = old_style.background();
    let new_fg = new_style.foreground();
    let new_bg = new_style.background();

    let mut inc = SgrBuf::new();
    write_attr_delta(&mut inc, old_attrs, new_attrs);
    write_color_delta(&mut inc, 0, old_fg_def, old_fg, new_fg_def, new_fg);
    write_color_delta(&mut inc, 10, old_bg_def, old_bg, new_bg_def, new_bg);

    let mut rst = SgrBuf::new();
    rst.push_str("\x1b[0m");
    write_attr_delta(&mut rst, 0, new_attrs);
    write_color_delta(&mut rst, 0, true, Color(0), new_fg_def, new_fg);
    write_color_delta(&mut rst, 10, true, Color(0), new_bg_def, new_bg);

    if rst.n < inc.n {
        sb.push_str(rst.as_str());
    } else {
        sb.push_str(inc.as_str());
    }
}

fn is_space_character(cell: &Cell) -> bool {
    let g = cell.grapheme.as_bytes();
    match g.len() {
        1 => g[0] == b' ',
        2 => g[0] == 0xC2 && g[1] == 0xA0,
        3 => {
            if g[0] != 0xE2 {
                return false;
            }
            if g[1] == 0x80 && (0x80..=0x8A).contains(&g[2]) {
                return true;
            }
            g[1] == 0x81 && g[2] == 0x9F
        }
        _ => false,
    }
}

/// Emits a minimal ANSI byte stream reproducing `buf`'s visual state, matching
/// Go `kabibi/ui/terminal/cell.go::ToANSI` byte-for-byte.
pub fn to_ansi(buf: &CellBuf) -> String {
    let mut sb = String::with_capacity((buf.width * buf.height) / 2);
    let mut active_style = Style::reset_default();

    for y in 0..buf.height {
        let mut pending_spaces = 0usize;
        for x in 0..buf.width {
            let cell = &buf.cells[y * buf.width + x];
            if no_content(&cell.grapheme) {
                pending_spaces = 0;
                continue;
            }
            let style_changed = cell.style != active_style;
            if style_changed {
                if pending_spaces > 0 {
                    for _ in 0..pending_spaces {
                        sb.push(' ');
                    }
                    pending_spaces = 0;
                }
                emit_style_delta(&mut sb, active_style, cell.style);
                active_style = cell.style;
                if is_space_character(cell) {
                    pending_spaces = 1;
                    continue;
                }
            } else if is_space_character(cell) {
                pending_spaces += 1;
                continue;
            } else if pending_spaces > 0 {
                for _ in 0..pending_spaces {
                    sb.push(' ');
                }
                pending_spaces = 0;
            }

            sb.push_str(&cell.grapheme);
        }

        if buf.height > 0 && buf.width > 0 {
            let last_cell = &buf.cells[y * buf.width + buf.width - 1];
            let has_soft_wrap = last_cell.style.has_attribute(CHAR_SOFT_WRAP);
            if has_soft_wrap {
                for _ in 0..pending_spaces {
                    sb.push(' ');
                }
            } else if y == buf.height - 1 {
                if pending_spaces > 0 {
                    sb.push_str("\x1b[K");
                }
            } else if pending_spaces > 0 {
                sb.push_str("\x1b[K\r\n");
            } else {
                sb.push_str("\r\n");
            }
        }
    }

    sb
}

/// Renders raw ANSI-decorated text into an exact-fit `CellBuf` and cursor position.
pub fn from_ansi_string_with_cursor(s: &str, width: usize) -> (CellBuf, CursorPos) {
    let mut term = Terminal::new(width, 24);
    term.write_str(s);
    term.snapshot()
}

/// Renders raw ANSI-decorated text into an exact-fit `CellBuf`.
pub fn from_ansi_string(s: &str, width: usize) -> CellBuf {
    from_ansi_string_with_cursor(s, width).0
}

/// Renders ANSI-decorated text lines into an exact-fit `CellBuf`.
pub fn from_ansi(lines: &[&str], width: usize) -> CellBuf {
    if lines.is_empty() {
        return CellBuf::new(width, 0);
    }
    let mut term = Terminal::new(width, 24);
    for (i, line) in lines.iter().enumerate() {
        term.write_str(line);
        if i + 1 < lines.len() {
            term.write_str("\r\n");
        }
    }
    term.snapshot().0
}

/// Trims empty rows from the bottom of `buf`, preserving `cur` if visible.
pub fn trim_trailing_whitespace_rows(buf: CellBuf, cur: CursorPos) -> (CellBuf, CursorPos) {
    if buf.width == 0 || buf.height == 0 {
        return (buf, cur);
    }
    let mut last_content_row: isize = -1;
    for y in (0..buf.height).rev() {
        for x in 0..buf.width {
            let g = &buf.cells[y * buf.width + x].grapheme;
            if !g.is_empty() && g != " " && !is_inline_whitespace(g) {
                last_content_row = y as isize;
                break;
            }
        }
        if last_content_row >= 0 {
            break;
        }
    }

    let mut keep_rows = (last_content_row + 1) as usize;
    if cur.visible && cur.y < buf.height && cur.y >= keep_rows {
        keep_rows = cur.y + 1;
    }
    if keep_rows < 1 {
        keep_rows = 1;
    }
    if keep_rows >= buf.height {
        return (buf, cur);
    }
    let trimmed = new_sub_buf(&buf, 0, keep_rows);
    (trimmed, cur)
}

/// Classifies soft-wrap boundaries across all row pairs of `buf`.
pub fn classify_soft_wraps(buf: &mut CellBuf) {
    if buf.width == 0 || buf.height < 2 {
        return;
    }
    for y in 0..(buf.height - 1) {
        let base = y * buf.width;
        let next_base = (y + 1) * buf.width;
        let e0 = buf.cells[base + buf.width - 1].grapheme.as_str();
        let e1 = if buf.width >= 2 {
            buf.cells[base + buf.width - 2].grapheme.as_str()
        } else {
            " "
        };
        let s0 = non_empty_or_space(&buf.cells[next_base].grapheme);
        let s1 = if buf.width >= 2 {
            non_empty_or_space(&buf.cells[next_base + 1].grapheme)
        } else {
            " "
        };
        let s2 = if buf.width >= 3 {
            non_empty_or_space(&buf.cells[next_base + 2].grapheme)
        } else {
            " "
        };
        let wrapped = is_soft_wrap(e1, e0, s0, s1, s2);
        let last = &mut buf.cells[base + buf.width - 1];
        if wrapped {
            last.style = last.style.add_attribute(CHAR_SOFT_WRAP);
        } else {
            last.style = last.style.remove_attribute(CHAR_SOFT_WRAP);
        }
    }
}

#[inline]
fn non_empty_or_space(s: &str) -> &str {
    if s.is_empty() { " " } else { s }
}

#[inline]
fn is_ascii_digit(g: &str) -> bool {
    g.len() == 1 && g.as_bytes()[0].is_ascii_digit()
}

/// Applies the Go `kabibi` exclusion/inclusion pipeline to decide whether the
/// boundary between row N (`e1`, `e0`) and row N+1 (`s0`, `s1`, `s2`) is a soft wrap.
pub fn is_soft_wrap(e1: &str, e0: &str, s0: &str, s1: &str, s2: &str) -> bool {
    if is_box_drawing(e0) || is_box_drawing(e1) || is_box_drawing(s0) || is_box_drawing(s1) {
        return false;
    }
    if is_bullet_prefix(s0, s1, s2) {
        return false;
    }
    if is_divider_char(s0) && s0 == s1 && s1 == s2 {
        return false;
    }
    if is_inline_whitespace(s0) && is_inline_whitespace(s1) {
        return false;
    }
    if e0 == "." {
        return is_ascii_digit(e1) && is_ascii_digit(s0);
    }
    if is_text_fusion(e0) && is_text_fusion(s0) {
        return true;
    }
    if is_text_fusion(e1) && is_inline_whitespace(e0) && is_text_fusion(s0) {
        return true;
    }
    if is_text_fusion(e0) && is_inline_whitespace(s0) && is_text_fusion(s1) {
        return true;
    }
    false
}

fn is_box_drawing(g: &str) -> bool {
    let b = g.as_bytes();
    if b.len() != 3 || b[0] != 0xE2 {
        return false;
    }
    if (b[1] == 0x94 || b[1] == 0x95) && (0x80..=0xBF).contains(&b[2]) {
        return true;
    }
    b[1] == 0x96 && (0x80..=0x9F).contains(&b[2])
}

pub(crate) fn is_inline_whitespace(g: &str) -> bool {
    if g.is_empty() || g == " " {
        return true;
    }
    let b = g.as_bytes();
    match b.len() {
        1 => b[0] == b'\t',
        2 => b[0] == 0xC2 && b[1] == 0xA0,
        3 => {
            if b[0] != 0xE2 {
                return false;
            }
            if b[1] == 0x80 && ((0x80..=0x8A).contains(&b[2]) || b[2] == 0xAF) {
                return true;
            }
            b[1] == 0x81 && b[2] == 0x9F
        }
        _ => false,
    }
}

fn is_text_fusion(g: &str) -> bool {
    let b = g.as_bytes();
    if b.is_empty() {
        return false;
    }
    if b[0] < 0x80 {
        return b[0].is_ascii_alphanumeric()
            || matches!(
                b[0],
                b',' | b'-' | b'"' | b'\'' | b'(' | b')' | b'[' | b']' | b':' | b';' | b'/' | b'\\'
            );
    }
    let Some(ch) = g.chars().next() else {
        return false;
    };
    if ch.is_alphabetic() || ch.is_numeric() {
        return true;
    }
    matches!(
        ch,
        '\u{2013}' | '\u{2014}' | '\u{201C}' | '\u{201D}' | '\u{2018}' | '\u{2019}'
    )
}

fn is_bullet_prefix(s0: &str, s1: &str, s2: &str) -> bool {
    let bullet = matches!(s0, "-" | "*" | "+" | "\u{2022}" | "\u{2013}" | "\u{2014}");
    bullet && is_inline_whitespace(s1) && !is_inline_whitespace(s2)
}

fn is_divider_char(g: &str) -> bool {
    g.len() == 1 && matches!(g.as_bytes()[0], b'-' | b'*' | b'=' | b'~' | b'_' | b'#')
}

/// Reports whether `ch` attaches to the preceding base character in a grapheme cluster
/// (combining marks, variation selectors, ZWJ).
#[inline]
pub fn is_combining_or_zwj(ch: char) -> bool {
    let u = ch as u32;
    matches!(
        u,
        0x0300..=0x036F
            | 0x1AB0..=0x1AFF
            | 0x1DC0..=0x1DFF
            | 0x20D0..=0x20FF
            | 0xFE00..=0xFE0F
            | 0xFE20..=0xFE2F
            | 0x200D
    )
}

/// Display width of a single scalar character (`0`, `1`, or `2`).
pub fn char_display_width(ch: char) -> usize {
    if ch.is_ascii() {
        if (ch as u32) < 0x20 || ch == '\x7f' {
            return 0;
        }
        return 1;
    }
    if is_combining_or_zwj(ch) {
        return 0;
    }
    let u = ch as u32;
    // East Asian Wide / Fullwidth + common emoji presentation blocks.
    if matches!(
        u,
        0x1100..=0x115F
            | 0x2329..=0x232A
            | 0x2E80..=0x303E
            | 0x3040..=0xA4CF
            | 0xAC00..=0xD7A3
            | 0xF900..=0xFAFF
            | 0xFE10..=0xFE19
            | 0xFE30..=0xFE6F
            | 0xFF00..=0xFF60
            | 0xFFE0..=0xFFE6
            | 0x1F300..=0x1FAFF
            | 0x20000..=0x3FFFD
    ) {
        return 2;
    }
    1
}

/// Display width of a grapheme cluster, honoring VS15 (`\u{FE0E}` text presentation = 1)
/// and VS16 (`\u{FE0F}` emoji presentation = 2).
pub fn grapheme_display_width(g: &str) -> usize {
    let mut chars = g.chars();
    let Some(base) = chars.next() else {
        return 0;
    };
    let mut w = char_display_width(base);
    for c in chars {
        if c == '\u{FE0E}' {
            w = 1;
        } else if c == '\u{FE0F}' {
            w = 2;
        }
    }
    w
}

/// Total display width of `s` across grapheme clusters.
pub fn str_display_width(s: &str) -> usize {
    let mut total = 0usize;
    let mut chars = s.chars().peekable();
    while let Some(ch) = chars.next() {
        let mut cluster = String::new();
        cluster.push(ch);
        while let Some(&next) = chars.peek() {
            if is_combining_or_zwj(next) {
                cluster.push(next);
                chars.next();
            } else {
                break;
            }
        }
        total += grapheme_display_width(&cluster);
    }
    total
}
