//! Canonical 2D visual grid (`CellBuf`), soft-wrap boundary classification,
//! and minimal single-pass ANSI serializer (`to_ansi`).

/// Packed style flags stored inside [`Style`].
pub const STYLE_BOLD: u16 = 1 << 0;
/// Dim/faint intensity flag.
pub const STYLE_DIM: u16 = 1 << 1;
/// Italic style flag.
pub const STYLE_ITALIC: u16 = 1 << 2;
/// Underline style flag.
pub const STYLE_UNDERLINE: u16 = 1 << 3;
/// Blink style flag.
pub const STYLE_BLINK: u16 = 1 << 4;
/// Marks the trailing half of a double-wide character.
pub const STYLE_WIDE_CONTINUATION: u16 = 1 << 5;
/// Marks a row-end cell that soft-wraps into the next row.
pub const STYLE_SOFT_WRAP: u16 = 1 << 6;
/// Explicitly reset foreground to terminal default (`\x1b[39m`).
pub const STYLE_RESET_FG_DEFAULT: u16 = 1 << 7;
/// Explicitly reset background to terminal default (`\x1b[49m`).
pub const STYLE_RESET_BG_DEFAULT: u16 = 1 << 8;

/// RGB color or terminal default.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Color {
    /// Terminal default color.
    #[default]
    Default,
    /// 24-bit RGB color.
    Rgb(u8, u8, u8),
}

/// Visual attributes for a single terminal cell.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Style {
    /// Foreground color.
    pub fg: Color,
    /// Background color.
    pub bg: Color,
    /// Bitflags (`STYLE_*`).
    pub flags: u16,
}

impl Style {
    /// Returns a style with RGB foreground color.
    pub const fn fg_rgb(mut self, r: u8, g: u8, b: u8) -> Self {
        self.fg = Color::Rgb(r, g, b);
        self.flags &= !STYLE_RESET_FG_DEFAULT;
        self
    }

    /// Returns a style with RGB background color.
    pub const fn bg_rgb(mut self, r: u8, g: u8, b: u8) -> Self {
        self.bg = Color::Rgb(r, g, b);
        self.flags &= !STYLE_RESET_BG_DEFAULT;
        self
    }

    /// Returns `true` if the style represents a double-wide continuation cell.
    pub const fn is_wide_continuation(self) -> bool {
        (self.flags & STYLE_WIDE_CONTINUATION) != 0
    }

    /// Returns `true` if this row-end cell is classified as soft-wrapping.
    pub const fn is_soft_wrap(self) -> bool {
        (self.flags & STYLE_SOFT_WRAP) != 0
    }

    /// Compares visible style attributes (ignoring `STYLE_SOFT_WRAP`).
    pub const fn same_sgr(self, other: Self) -> bool {
        let mask = !STYLE_SOFT_WRAP;
        (self.flags & mask) == (other.flags & mask)
            && color_eq(self.fg, other.fg)
            && color_eq(self.bg, other.bg)
    }
}

const fn color_eq(a: Color, b: Color) -> bool {
    match (a, b) {
        (Color::Default, Color::Default) => true,
        (Color::Rgb(r1, g1, b1), Color::Rgb(r2, g2, b2)) => r1 == r2 && g1 == g2 && b1 == b2,
        _ => false,
    }
}

/// A single cell in a [`CellBuf`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cell {
    /// Unicode scalar value (`'\0'` for empty/continuation cells).
    pub ch: char,
    /// Visual style attributes.
    pub style: Style,
}

impl Default for Cell {
    fn default() -> Self {
        Self {
            ch: ' ',
            style: Style::default(),
        }
    }
}

/// Bounded flat 2D visual grid (`width * height` cells).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CellBuf {
    /// Width in terminal columns.
    pub width: usize,
    /// Height in terminal rows.
    pub height: usize,
    /// Row-major cell buffer (`y * width + x`).
    pub cells: Vec<Cell>,
}

/// Zero-copy row slice view over a [`CellBuf`].
#[derive(Clone, Copy, Debug)]
pub struct SubBuf<'a> {
    /// Backing cell buffer.
    pub buf: &'a CellBuf,
    /// Starting row index (inclusive).
    pub start_row: usize,
    /// Number of rows included in this view.
    pub row_count: usize,
}

impl CellBuf {
    /// Allocates a blank `width x height` buffer.
    pub fn new(width: usize, height: usize) -> Self {
        Self {
            width,
            height,
            cells: vec![Cell::default(); width.saturating_mul(height)],
        }
    }

    /// Allocates a `width x height` buffer filled with `style`.
    pub fn filled(width: usize, height: usize, style: Style) -> Self {
        Self {
            width,
            height,
            cells: vec![Cell { ch: ' ', style }; width.saturating_mul(height)],
        }
    }

    /// Returns a reference to the cell at `(x, y)` if in bounds.
    pub fn get(&self, x: usize, y: usize) -> Option<&Cell> {
        if x < self.width && y < self.height {
            self.cells.get(y * self.width + x)
        } else {
            None
        }
    }

    /// Sets the cell at `(x, y)` if in bounds.
    pub fn set(&mut self, x: usize, y: usize, cell: Cell) {
        if x < self.width && y < self.height {
            if let Some(slot) = self.cells.get_mut(y * self.width + x) {
                *slot = cell;
            }
        }
    }

    /// Writes `text` starting at `(x, y)` with `style`, clipping at row width.
    /// Marks double-wide characters with a trailing `STYLE_WIDE_CONTINUATION` cell.
    pub fn write_str(&mut self, x: usize, y: usize, text: &str, style: Style) -> usize {
        if y >= self.height || x >= self.width {
            return x;
        }
        let mut col = x;
        for ch in text.chars() {
            if ch == '\n' || ch == '\r' {
                break;
            }
            let w = char_display_width(ch);
            if w == 0 {
                continue;
            }
            if col + w > self.width {
                break;
            }
            self.set(col, y, Cell { ch, style });
            if w == 2 {
                let mut cont_style = style;
                cont_style.flags |= STYLE_WIDE_CONTINUATION;
                self.set(col + 1, y, Cell { ch: '\0', style: cont_style });
            }
            col += w;
        }
        col
    }

    /// Copies `src` into `self` with its top-left corner at `(dst_x, dst_y)`,
    /// clipping cleanly to `self`'s bounds.
    pub fn blit(&mut self, src: &CellBuf, dst_x: usize, dst_y: usize) {
        for sy in 0..src.height {
            let dy = dst_y + sy;
            if dy >= self.height {
                break;
            }
            for sx in 0..src.width {
                let dx = dst_x + sx;
                if dx >= self.width {
                    break;
                }
                if let Some(&cell) = src.get(sx, sy) {
                    self.set(dx, dy, cell);
                }
            }
        }
    }

    /// Fills a rectangular region with spaces using `style`.
    pub fn fill_rect(&mut self, x: usize, y: usize, w: usize, h: usize, style: Style) {
        let end_y = y.saturating_add(h).min(self.height);
        let end_x = x.saturating_add(w).min(self.width);
        let cell = Cell { ch: ' ', style };
        for row in y..end_y {
            for col in x..end_x {
                self.set(col, row, cell);
            }
        }
    }

    /// Returns a zero-copy row slice view `[start_row .. start_row + row_count)`.
    pub fn sub_buf(&self, start_row: usize, row_count: usize) -> SubBuf<'_> {
        let clamped_start = start_row.min(self.height);
        let max_rows = self.height.saturating_sub(clamped_start);
        SubBuf {
            buf: self,
            start_row: clamped_start,
            row_count: row_count.min(max_rows),
        }
    }

    /// Returns `true` if row `a` of `self` equals row `b` of `other`.
    pub fn rows_equal(&self, row: usize, other: &CellBuf, other_row: usize) -> bool {
        if self.width != other.width || row >= self.height || other_row >= other.height {
            return false;
        }
        let s1 = row * self.width;
        let s2 = other_row * other.width;
        self.cells[s1..s1 + self.width] == other.cells[s2..s2 + other.width]
    }
}

/// Conservative display-width calculation (no external unicode-width crate required).
pub fn char_display_width(ch: char) -> usize {
    let cp = ch as u32;
    if cp == 0 || cp < 0x20 || (0x7f..0xa0).contains(&cp) {
        return 0;
    }
    if (0x1100..=0x115f).contains(&cp)
        || (0x2e80..=0xa4cf).contains(&cp)
        || (0xac00..=0xd7a3).contains(&cp)
        || (0xf900..=0xfaff).contains(&cp)
        || (0xfe10..=0xfe6f).contains(&cp)
        || (0xff00..=0xff60).contains(&cp)
        || (0xffe0..=0xffe6).contains(&cp)
        || (0x1f300..=0x1faff).contains(&cp)
        || (0x20000..=0x3fffd).contains(&cp)
    {
        return 2;
    }
    1
}

/// Evaluates soft-wrap classification across adjacent rows in `buf`, setting or
/// clearing `STYLE_SOFT_WRAP` on cell `y * width + (width - 1)`.
pub fn classify_soft_wraps(buf: &mut CellBuf) {
    if buf.width < 2 || buf.height < 2 {
        return;
    }
    let w = buf.width;
    for y in 0..(buf.height - 1) {
        let e0 = buf.cells[y * w + (w - 1)].ch;
        let e1 = buf.cells[y * w + (w - 2)].ch;
        let s0 = buf.cells[(y + 1) * w].ch;
        let s1 = buf.cells[(y + 1) * w + 1].ch;
        let s2 = if w >= 3 {
            buf.cells[(y + 1) * w + 2].ch
        } else {
            ' '
        };

        let is_decimal_wrap = e0 == '.' && e1.is_ascii_digit() && s0.is_ascii_digit();
        let soft = !is_hard_break(buf, y + 1, e0, e1, s0, s1, s2)
            && (is_decimal_wrap
                || (is_text_char(e0) && is_text_char(s0))
                || (is_text_char(e1) && is_inline_space(e0) && is_text_char(s0))
                || (is_text_char(e0) && is_inline_space(s0) && is_text_char(s1)));

        let cell = &mut buf.cells[y * w + (w - 1)];
        if soft {
            cell.style.flags |= STYLE_SOFT_WRAP;
        } else {
            cell.style.flags &= !STYLE_SOFT_WRAP;
        }
    }
    if let Some(last) = buf.cells.get_mut((buf.height - 1) * w + (w - 1)) {
        last.style.flags &= !STYLE_SOFT_WRAP;
    }
}

fn is_hard_break(
    buf: &CellBuf,
    next_row: usize,
    e0: char,
    e1: char,
    s0: char,
    s1: char,
    s2: char,
) -> bool {
    // 1. Box Drawing / Block Elements on boundary cells.
    if is_box_or_block(e0) || is_box_or_block(s0) {
        return true;
    }
    // 2. Bullet-list prefix on next row.
    if matches!(s0, '-' | '*' | '•' | '+' | '–' | '—') && is_inline_space(s1) && !is_inline_space(s2) {
        return true;
    }
    // 3. Divider line (>= 3 repeated divider symbols).
    if matches!(s0, '*' | '-' | '=' | '_' | '~') && s1 == s0 && s2 == s0 {
        return true;
    }
    // 4. Multi-space indentation or completely blank next row.
    if is_inline_space(s0) && is_inline_space(s1) {
        return true;
    }
    let start = next_row * buf.width;
    let next_blank = buf.cells[start..start + buf.width]
        .iter()
        .all(|c| is_inline_space(c.ch));
    if next_blank {
        return true;
    }
    // 5. Sentence-ending `.` unless flanked by digits (e.g. `3.` -> `1415`).
    if e0 == '.' && !(e1.is_ascii_digit() && s0.is_ascii_digit()) {
        return true;
    }
    false
}

fn is_inline_space(ch: char) -> bool {
    ch == ' ' || ch == '\0' || (ch.is_whitespace() && ch != '\r' && ch != '\n')
}

fn is_box_or_block(ch: char) -> bool {
    let cp = ch as u32;
    (0x2500..=0x259f).contains(&cp)
}

fn is_text_char(ch: char) -> bool {
    if is_box_or_block(ch) {
        return false;
    }
    ch.is_alphanumeric()
        || matches!(
            ch,
            ',' | '-' | '–' | '—' | '"' | '\'' | '(' | ')' | '[' | ']' | ':' | ';' | '/' | '\\'
        )
}

/// Serializes a [`SubBuf`] in a single forward pass with deferred `pending_spaces`
/// and minimal delta SGR transitions.
pub fn to_ansi(sub: SubBuf<'_>) -> String {
    let w = sub.buf.width;
    let mut out = String::with_capacity(w * sub.row_count + 32);
    let mut active_style = Style::default();
    let mut has_style = false;

    for row_offset in 0..sub.row_count {
        let y = sub.start_row + row_offset;
        let row_start = y * w;
        let mut pending_spaces = 0usize;

        for x in 0..w {
            let cell = sub.buf.cells[row_start + x];
            if cell.style.is_wide_continuation() {
                continue;
            }
            let is_space = cell.ch == ' ' || cell.ch == '\0';
            if is_space && (!has_style || cell.style.same_sgr(active_style)) {
                pending_spaces += 1;
                continue;
            }

            if pending_spaces > 0 {
                for _ in 0..pending_spaces {
                    out.push(' ');
                }
                pending_spaces = 0;
            }

            if !has_style || !cell.style.same_sgr(active_style) {
                emit_sgr_delta(&mut out, cell.style);
                active_style = cell.style;
                has_style = true;
            }

            out.push(if cell.ch == '\0' { ' ' } else { cell.ch });
        }

        let soft_wrap = w > 0 && sub.buf.cells[row_start + (w - 1)].style.is_soft_wrap();
        if soft_wrap {
            for _ in 0..pending_spaces {
                out.push(' ');
            }
        } else {
            if has_style {
                out.push_str("\x1b[0m");
                active_style = Style::default();
                has_style = false;
            }
            out.push_str("\x1b[K\r\n");
        }
    }

    if has_style {
        out.push_str("\x1b[0m");
    }
    out
}

fn emit_sgr_delta(out: &mut String, style: Style) {
    out.push_str("\x1b[0");
    if (style.flags & STYLE_BOLD) != 0 {
        out.push_str(";1");
    }
    if (style.flags & STYLE_DIM) != 0 {
        out.push_str(";2");
    }
    if (style.flags & STYLE_ITALIC) != 0 {
        out.push_str(";3");
    }
    if (style.flags & STYLE_UNDERLINE) != 0 {
        out.push_str(";4");
    }
    if (style.flags & STYLE_BLINK) != 0 {
        out.push_str(";5");
    }
    if (style.flags & STYLE_RESET_FG_DEFAULT) != 0 {
        out.push_str(";39");
    }
    if (style.flags & STYLE_RESET_BG_DEFAULT) != 0 {
        out.push_str(";49");
    }
    match style.fg {
        Color::Default => {}
        Color::Rgb(r, g, b) => {
            out.push_str(&format!(";38;2;{r};{g};{b}"));
        }
    }
    match style.bg {
        Color::Default => {}
        Color::Rgb(r, g, b) => {
            out.push_str(&format!(";48;2;{r};{g};{b}"));
        }
    }
    out.push('m');
}
