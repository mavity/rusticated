//! Grapheme cluster segmentation and visual column mapping (with `TAB_WIDTH = 4`),
//! ported from Go `kabibi/ui/editor/grapheme.go`.

use crate::ui::terminal::char_display_width;

pub const TAB_WIDTH: usize = 4;

/// A single grapheme cluster span inside a line of Rust `char`s.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GraphemeSpan {
    pub char_start: usize,
    pub char_end: usize,
    pub text: String,
    pub width: usize,
}

fn is_combining_or_extend(ch: char) -> bool {
    let cp = ch as u32;
    matches!(
        cp,
        0x0300..=0x036F
            | 0x1AB0..=0x1AFF
            | 0x1DC0..=0x1DFF
            | 0x20D0..=0x20FF
            | 0xFE00..=0xFE0F
            | 0xFE20..=0xFE2F
            | 0xE0100..=0xE01EF
            | 0x200D
            | 0x1F3FB..=0x1F3FF
    )
}

/// Splits a line into grapheme spans (handling combining marks, variation selectors,
/// emoji skin tones, and ZWJ sequences).
pub fn split_grapheme_spans(line: &str) -> Vec<GraphemeSpan> {
    let chars: Vec<char> = line.chars().collect();
    let mut spans = Vec::new();
    let mut i = 0usize;
    while i < chars.len() {
        let start = i;
        let mut text = String::new();
        text.push(chars[i]);
        let mut w = if chars[i] == '\t' {
            TAB_WIDTH
        } else {
            char_display_width(chars[i])
        };
        i += 1;
        while i < chars.len() {
            let c = chars[i];
            if c == '\u{200D}' {
                text.push(c);
                i += 1;
                if i < chars.len() {
                    text.push(chars[i]);
                    i += 1;
                }
                continue;
            }
            if is_combining_or_extend(c) {
                text.push(c);
                if c == '\u{FE0F}' && w == 1 {
                    w = 2;
                } else if c == '\u{FE0E}' && w == 2 {
                    w = 1;
                }
                i += 1;
                continue;
            }
            break;
        }
        spans.push(GraphemeSpan {
            char_start: start,
            char_end: i,
            text,
            width: w,
        });
    }
    spans
}

/// Snaps a `char` index onto the start of its enclosing grapheme cluster.
pub fn snap_char_idx_to_grapheme(line: &str, char_idx: usize) -> usize {
    let spans = split_grapheme_spans(line);
    for sp in &spans {
        if char_idx < sp.char_end {
            return sp.char_start;
        }
    }
    line.chars().count()
}

/// Returns the `char` index of the previous grapheme cluster boundary before `char_idx`.
pub fn prev_grapheme_char_idx(line: &str, char_idx: usize) -> usize {
    if char_idx == 0 {
        return 0;
    }
    let spans = split_grapheme_spans(line);
    let mut prev = 0usize;
    for sp in &spans {
        if sp.char_start >= char_idx {
            return prev;
        }
        prev = sp.char_start;
    }
    prev
}

/// Returns the `char` index of the next grapheme cluster boundary after `char_idx`.
pub fn next_grapheme_char_idx(line: &str, char_idx: usize) -> usize {
    let spans = split_grapheme_spans(line);
    for sp in &spans {
        if sp.char_end > char_idx {
            return sp.char_end;
        }
    }
    line.chars().count()
}

/// Computes the visual column (expanding `\t` to next multiple of `TAB_WIDTH`) at `char_idx`.
pub fn visual_col_for_line(line: &str, char_idx: usize) -> usize {
    let mut col = 0usize;
    for sp in split_grapheme_spans(line) {
        if sp.char_start >= char_idx {
            break;
        }
        if sp.text == "\t" {
            col += TAB_WIDTH - (col % TAB_WIDTH);
        } else {
            col += sp.width;
        }
    }
    col
}

/// Maps a target visual column back to the nearest grapheme-aligned `char` index.
pub fn char_idx_for_visual_col(line: &str, target_col: usize) -> usize {
    let mut col = 0usize;
    for sp in split_grapheme_spans(line) {
        let w = if sp.text == "\t" {
            TAB_WIDTH - (col % TAB_WIDTH)
        } else {
            sp.width
        };
        if col + w > target_col {
            return sp.char_start;
        }
        col += w;
    }
    line.chars().count()
}

/// Converts a `char` index into a byte offset inside `line`.
pub fn char_to_byte(line: &str, char_idx: usize) -> usize {
    line.char_indices()
        .nth(char_idx)
        .map(|(b, _)| b)
        .unwrap_or(line.len())
}

/// Formats an integer with ASCII thousands commas (`1,234,567`).
pub fn format_commas(n: usize) -> String {
    let s = n.to_string();
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len() + s.len() / 3);
    for (i, &b) in bytes.iter().enumerate() {
        if i > 0 && (bytes.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(b as char);
    }
    out
}
