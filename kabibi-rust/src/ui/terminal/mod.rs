//! Canonical 2D terminal cell buffer and stateful VT/ANSI emulator,
//! ported from Go `kabibi/ui/terminal/`.

pub mod cell;
pub mod stateful;

#[allow(unused_imports)]
pub use cell::{
    CHAR_BLINK, CHAR_BOLD, CHAR_DIM, CHAR_ITALIC, CHAR_RESET_BACKGROUND_DEFAULT,
    CHAR_RESET_FOREGROUND_DEFAULT, CHAR_SOFT_WRAP, CHAR_UNDERLINE, Cell, CellBuf, CharAttributes,
    Color, CursorPos, Rect, Style, ansi256_to_rgb, blank_cell, char_display_width,
    classify_soft_wraps, from_ansi, from_ansi_string, from_ansi_string_with_cursor,
    grapheme_display_width, is_combining_or_zwj, is_soft_wrap, new_sub_buf, no_content,
    str_display_width, swap_buf_cells, to_ansi, trim_trailing_whitespace_rows,
};
pub use stateful::Terminal;
