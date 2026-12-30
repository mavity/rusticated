//! Text & hex search/replace and Go-To jump target parsing,
//! ported from Go `kabibi/ui/editor/search.go`.

use crate::ui::editor::grapheme::char_to_byte;

/// Options controlling text search and replace.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SearchOptions {
    pub case_sensitive: bool,
    pub whole_word: bool,
    pub regex: bool,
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

/// Parses a Go-To input string (`42`, `42:10`, `@120`, `c120`, `c:120`, `0x100`, `b256`, `b:256`, `b0x1A0`).
pub fn parse_jump_target(raw: &str) -> Option<JumpTarget> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Some(hex) = s
        .strip_prefix("b0x")
        .or_else(|| s.strip_prefix("B0x"))
        .or_else(|| s.strip_prefix("b0X"))
        .or_else(|| s.strip_prefix("0x"))
        .or_else(|| s.strip_prefix("0X"))
    {
        return usize::from_str_radix(hex.trim(), 16)
            .ok()
            .map(JumpTarget::ByteOffset);
    }
    if let Some(rest) = s
        .strip_prefix("b:")
        .or_else(|| s.strip_prefix("B:"))
        .or_else(|| s.strip_prefix('b'))
        .or_else(|| s.strip_prefix('B'))
    {
        let r = rest.trim();
        if let Some(hex) = r.strip_prefix("0x").or_else(|| r.strip_prefix("0X")) {
            return usize::from_str_radix(hex, 16)
                .ok()
                .map(JumpTarget::ByteOffset);
        }
        return r.parse::<usize>().ok().map(JumpTarget::ByteOffset);
    }
    if let Some(rest) = s
        .strip_prefix("c:")
        .or_else(|| s.strip_prefix("C:"))
        .or_else(|| s.strip_prefix('@'))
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

/// Finds all matches of `query` in `lines` according to `opts` (supports literal, whole-word, and regex).
pub fn find_all_matches(lines: &[String], query: &str, opts: SearchOptions) -> Vec<SearchMatch> {
    if query.is_empty() {
        return Vec::new();
    }
    if opts.regex {
        let mut out = Vec::new();
        for (row, line) in lines.iter().enumerate() {
            let l_chars: Vec<char> = if opts.case_sensitive {
                line.chars().collect()
            } else {
                line.to_lowercase().chars().collect()
            };
            let q_owned = if opts.case_sensitive {
                query.to_string()
            } else {
                query.to_lowercase()
            };
            for (s, e) in regex_find_all_in_chars(&l_chars, &q_owned) {
                if opts.whole_word {
                    let left_ok = s == 0 || !is_word_char(l_chars[s - 1]);
                    let right_ok = e == l_chars.len() || !is_word_char(l_chars[e]);
                    if !left_ok || !right_ok {
                        continue;
                    }
                }
                out.push(SearchMatch {
                    row,
                    start_char: s,
                    end_char: e,
                });
            }
        }
        return out;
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

/// Searches `raw` bytes backward from `start_offset` for a hex pattern or ASCII substring.
pub fn find_prev_hex(raw: &[u8], query: &str, start_offset: usize) -> Option<usize> {
    if raw.is_empty() || query.is_empty() {
        return None;
    }
    let needle = parse_hex_needle(query).unwrap_or_else(|| query.as_bytes().to_vec());
    if needle.is_empty() || needle.len() > raw.len() {
        return None;
    }
    let max_start = raw.len() - needle.len();
    if start_offset > 0 {
        let hi = (start_offset - 1).min(max_start);
        for i in (0..=hi).rev() {
            if raw[i..i + needle.len()] == needle[..] {
                return Some(i);
            }
        }
    }
    for i in (start_offset.min(max_start)..=max_start).rev() {
        if raw[i..i + needle.len()] == needle[..] {
            return Some(i);
        }
    }
    None
}

#[derive(Clone, Debug)]
enum RxAtom {
    Any,
    Lit(char),
    Digit(bool),
    Word(bool),
    Space(bool),
    Class { negate: bool, ranges: Vec<(char, char)> },
}

impl RxAtom {
    fn matches(&self, ch: char) -> bool {
        match self {
            Self::Any => true,
            Self::Lit(c) => ch == *c,
            Self::Digit(neg) => ch.is_ascii_digit() ^ *neg,
            Self::Word(neg) => (ch.is_alphanumeric() || ch == '_') ^ *neg,
            Self::Space(neg) => ch.is_whitespace() ^ *neg,
            Self::Class { negate, ranges } => {
                let hit = ranges.iter().any(|&(a, b)| ch >= a && ch <= b);
                hit ^ *negate
            }
        }
    }
}

#[derive(Clone, Debug)]
struct RxToken {
    atom: RxAtom,
    min: usize,
    max: Option<usize>,
}

fn compile_rx_branch(pat: &str) -> (bool, bool, Vec<RxToken>) {
    let chars: Vec<char> = pat.chars().collect();
    let mut i = 0usize;
    let anchor_start = chars.first() == Some(&'^');
    if anchor_start {
        i += 1;
    }
    let mut end = chars.len();
    let anchor_end = end > i && chars[end - 1] == '$' && (end < 2 || chars[end - 2] != '\\');
    if anchor_end {
        end -= 1;
    }
    let mut tokens = Vec::new();
    while i < end {
        let atom = match chars[i] {
            '.' => {
                i += 1;
                RxAtom::Any
            }
            '\\' if i + 1 < end => {
                let next = chars[i + 1];
                i += 2;
                match next {
                    'd' => RxAtom::Digit(false),
                    'D' => RxAtom::Digit(true),
                    'w' => RxAtom::Word(false),
                    'W' => RxAtom::Word(true),
                    's' => RxAtom::Space(false),
                    'S' => RxAtom::Space(true),
                    't' => RxAtom::Lit('\t'),
                    other => RxAtom::Lit(other),
                }
            }
            '[' => {
                i += 1;
                let negate = i < end && chars[i] == '^';
                if negate {
                    i += 1;
                }
                let mut ranges = Vec::new();
                while i < end && chars[i] != ']' {
                    let a = chars[i];
                    if i + 2 < end && chars[i + 1] == '-' && chars[i + 2] != ']' {
                        ranges.push((a, chars[i + 2]));
                        i += 3;
                    } else {
                        ranges.push((a, a));
                        i += 1;
                    }
                }
                if i < end && chars[i] == ']' {
                    i += 1;
                }
                RxAtom::Class { negate, ranges }
            }
            other => {
                i += 1;
                RxAtom::Lit(other)
            }
        };
        let (min, max) = if i < end {
            match chars[i] {
                '*' => {
                    i += 1;
                    (0, None)
                }
                '+' => {
                    i += 1;
                    (1, None)
                }
                '?' => {
                    i += 1;
                    (0, Some(1))
                }
                _ => (1, Some(1)),
            }
        } else {
            (1, Some(1))
        };
        tokens.push(RxToken { atom, min, max });
    }
    (anchor_start, anchor_end, tokens)
}

fn rx_match_at(
    text: &[char],
    pos: usize,
    tokens: &[RxToken],
    ti: usize,
    anchor_end: bool,
) -> Option<usize> {
    if ti >= tokens.len() {
        return if !anchor_end || pos == text.len() {
            Some(pos)
        } else {
            None
        };
    }
    let tok = &tokens[ti];
    let mut max_rep = 0usize;
    let cap = tok.max.unwrap_or(text.len().saturating_sub(pos));
    while max_rep < cap && pos + max_rep < text.len() && tok.atom.matches(text[pos + max_rep]) {
        max_rep += 1;
    }
    for rep in (tok.min..=max_rep).rev() {
        if let Some(end_pos) = rx_match_at(text, pos + rep, tokens, ti + 1, anchor_end) {
            return Some(end_pos);
        }
    }
    None
}

fn regex_find_all_in_chars(text: &[char], pattern: &str) -> Vec<(usize, usize)> {
    let branches: Vec<(bool, bool, Vec<RxToken>)> =
        pattern.split('|').map(compile_rx_branch).collect();
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos <= text.len() {
        let mut best: Option<usize> = None;
        for (anchor_start, anchor_end, tokens) in &branches {
            if *anchor_start && pos != 0 {
                continue;
            }
            if let Some(end_pos) = rx_match_at(text, pos, tokens, 0, *anchor_end) {
                if end_pos > pos {
                    best = Some(best.map_or(end_pos, |b| b.max(end_pos)));
                }
            }
        }
        if let Some(end_pos) = best {
            out.push((pos, end_pos));
            pos = end_pos;
        } else {
            pos += 1;
        }
    }
    out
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
