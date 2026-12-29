//! Text & hex search/replace and Go-To jump target parsing,
//! ported from Go `kabibi/ui/editor/search.go`.

use crate::ui::editor::grapheme::char_to_byte;

/// Options controlling text search and replace.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SearchOptions {
    pub case_sensitive: bool,
    pub whole_word: bool,
}

/// A single match span `(row, char_start, char_end)` in `lines`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SearchMatch {
    pub row: usize,
    pub start_char: usize,
    pub end_char: usize,
}

/// Parsed Go-To target (`line`, `line:col`, `@char` / `c<n>`, `0xhex` / `b<n>`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JumpTarget {
    LineCol { line: usize, col: Option<usize> },
    CharOffset(usize),
    ByteOffset(usize),
}

/// Parses a Go-To input string (`42`, `42:10`, `@120`, `c120`, `0x100`, `b256`).
pub fn parse_jump_target(raw: &str) -> Option<JumpTarget> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        return usize::from_str_radix(hex.trim(), 16)
            .ok()
            .map(JumpTarget::ByteOffset);
    }
    if let Some(rest) = s.strip_prefix('b').or_else(|| s.strip_prefix('B')) {
        return rest.trim().parse::<usize>().ok().map(JumpTarget::ByteOffset);
    }
    if let Some(rest) = s
        .strip_prefix('@')
        .or_else(|| s.strip_prefix('c'))
        .or_else(|| s.strip_prefix('C'))
    {
        return rest.trim().parse::<usize>().ok().map(JumpTarget::CharOffset);
    }
    if let Some((l, c)) = s.split_once(':') {
        let line = l.trim().parse::<usize>().ok()?;
        let col = c.trim().parse::<usize>().ok();
        return Some(JumpTarget::LineCol { line, col });
    }
    let line = s.parse::<usize>().ok()?;
    Some(JumpTarget::LineCol { line, col: None })
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// Finds all matches of `query` in `lines` according to `opts`.
pub fn find_all_matches(lines: &[String], query: &str, opts: SearchOptions) -> Vec<SearchMatch> {
    if query.is_empty() {
        return Vec::new();
    }
    let q_chars: Vec<char> = if opts.case_sensitive {
        query.chars().collect()
    } else {
        query.to_lowercase().chars().collect()
    };
    let qlen = q_chars.len();
    if qlen == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    for (row, line) in lines.iter().enumerate() {
        let l_chars: Vec<char> = if opts.case_sensitive {
            line.chars().collect()
        } else {
            line.to_lowercase().chars().collect()
        };
        if l_chars.len() < qlen {
            continue;
        }
        let mut i = 0usize;
        while i + qlen <= l_chars.len() {
            if l_chars[i..i + qlen] == q_chars[..] {
                let word_ok = if opts.whole_word {
                    let left_ok = i == 0 || !is_word_char(l_chars[i - 1]);
                    let right_ok = i + qlen == l_chars.len() || !is_word_char(l_chars[i + qlen]);
                    left_ok && right_ok
                } else {
                    true
                };
                if word_ok {
                    out.push(SearchMatch {
                        row,
                        start_char: i,
                        end_char: i + qlen,
                    });
                    i += qlen;
                    continue;
                }
            }
            i += 1;
        }
    }
    out
}

/// Finds the next match strictly after `(cur_row, cur_col)` (or at `cur_col` if `inclusive`),
/// wrapping around the document.
pub fn find_next_match(
    matches: &[SearchMatch],
    cur_row: usize,
    cur_col: usize,
    inclusive: bool,
) -> Option<SearchMatch> {
    if matches.is_empty() {
        return None;
    }
    for &m in matches {
        if m.row > cur_row
            || (m.row == cur_row && if inclusive { m.start_char >= cur_col } else { m.start_char > cur_col })
        {
            return Some(m);
        }
    }
    Some(matches[0])
}

/// Finds the previous match strictly before `(cur_row, cur_col)`, wrapping to the end.
pub fn find_prev_match(
    matches: &[SearchMatch],
    cur_row: usize,
    cur_col: usize,
) -> Option<SearchMatch> {
    if matches.is_empty() {
        return None;
    }
    for &m in matches.iter().rev() {
        if m.row < cur_row || (m.row == cur_row && m.start_char < cur_col) {
            return Some(m);
        }
    }
    matches.last().copied()
}

/// Searches `raw` bytes for a hex pattern (`0xDEADBEEF` or `DE AD BE EF`) or ASCII substring.
pub fn find_next_hex(raw: &[u8], query: &str, start_offset: usize) -> Option<usize> {
    if raw.is_empty() || query.is_empty() {
        return None;
    }
    let needle = parse_hex_needle(query).unwrap_or_else(|| query.as_bytes().to_vec());
    if needle.is_empty() || needle.len() > raw.len() {
        return None;
    }
    let start = start_offset.min(raw.len());
    for i in start..=raw.len() - needle.len() {
        if raw[i..i + needle.len()] == needle[..] {
            return Some(i);
        }
    }
    for i in 0..start.min(raw.len() - needle.len() + 1) {
        if raw[i..i + needle.len()] == needle[..] {
            return Some(i);
        }
    }
    None
}

fn parse_hex_needle(q: &str) -> Option<Vec<u8>> {
    let trimmed = q.trim();
    let hex_body = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))?;
    let clean: String = hex_body.chars().filter(|c| !c.is_whitespace()).collect();
    if clean.is_empty() || clean.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(clean.len() / 2);
    for i in (0..clean.len()).step_by(2) {
        out.push(u8::from_str_radix(&clean[i..i + 2], 16).ok()?);
    }
    Some(out)
}

/// Replaces all matches of `query` with `replacement` in `lines`, returning replacement count.
pub fn replace_all_in_lines(
    lines: &mut [String],
    query: &str,
    replacement: &str,
    opts: SearchOptions,
) -> usize {
    let matches = find_all_matches(lines, query, opts);
    if matches.is_empty() {
        return 0;
    }
    let count = matches.len();
    // Apply back-to-front so char indices remain valid.
    for m in matches.into_iter().rev() {
        if let Some(line) = lines.get_mut(m.row) {
            let b0 = char_to_byte(line, m.start_char);
            let b1 = char_to_byte(line, m.end_char);
            line.replace_range(b0..b1, replacement);
        }
    }
    count
}

/// Computes a comfortable scroll top placing `target_row` ~1/4 down the viewport (mirrors Go).
pub fn scroll_top_with_find_margin(target_row: usize, body_h: usize, cur_scroll: usize) -> usize {
    if body_h == 0 {
        return 0;
    }
    if target_row >= cur_scroll && target_row < cur_scroll + body_h {
        return cur_scroll;
    }
    target_row.saturating_sub(body_h / 4)
}
