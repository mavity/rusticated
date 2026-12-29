//! Encoding registry, BOM & binary heuristic detection, CRLF preservation,
//! and decode/encode helpers ported from Go `kabibi/ui/editor/encoding.go`.

/// Supported text encodings in the editor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextEncoding {
    Utf8,
    Utf8Bom,
    Utf16Le,
    Utf16Be,
    Latin1,
    Windows1252,
    Cp437,
    Ascii,
}

impl TextEncoding {
    pub const ALL: &'static [TextEncoding] = &[
        TextEncoding::Utf8,
        TextEncoding::Utf8Bom,
        TextEncoding::Utf16Le,
        TextEncoding::Utf16Be,
        TextEncoding::Latin1,
        TextEncoding::Windows1252,
        TextEncoding::Cp437,
        TextEncoding::Ascii,
    ];

    pub const fn short_name(self) -> &'static str {
        match self {
            Self::Utf8 => "UTF-8",
            Self::Utf8Bom => "UTF-8 BOM",
            Self::Utf16Le => "UTF-16LE",
            Self::Utf16Be => "UTF-16BE",
            Self::Latin1 => "ISO-8859-1",
            Self::Windows1252 => "Win-1252",
            Self::Cp437 => "CP437",
            Self::Ascii => "ASCII",
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Utf8 => "UTF-8",
            Self::Utf8Bom => "UTF-8 with BOM",
            Self::Utf16Le => "UTF-16 Little Endian",
            Self::Utf16Be => "UTF-16 Big Endian",
            Self::Latin1 => "ISO-8859-1 (Latin-1)",
            Self::Windows1252 => "Windows-1252 (Western)",
            Self::Cp437 => "CP437 (DOS / OEM-US)",
            Self::Ascii => "US-ASCII",
        }
    }

    pub const fn is_utf8_default(self) -> bool {
        matches!(self, Self::Utf8 | Self::Ascii)
    }
}

/// Line ending style detected from a file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LineEnding {
    Lf,
    CrLf,
}

impl LineEnding {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Lf => "\n",
            Self::CrLf => "\r\n",
        }
    }
}

/// Returns `true` if raw bytes look like binary data (NUL byte or >15% control bytes,
/// excluding UTF-16 BOM/alternating NULs). Mirrors Go `looksBinary`.
pub fn looks_binary(raw: &[u8]) -> bool {
    if raw.is_empty() {
        return false;
    }
    if raw.starts_with(&[0xFF, 0xFE]) || raw.starts_with(&[0xFE, 0xFF]) {
        return false;
    }
    if detect_bomless_utf16(raw).is_some() {
        return false;
    }
    let sample_len = raw.len().min(8192);
    let sample = &raw[..sample_len];
    let mut ctrl = 0usize;
    for &b in sample {
        if b == 0 {
            return true;
        }
        if b < 0x20 && !matches!(b, b'\t' | b'\n' | b'\r' | 0x0C) {
            ctrl += 1;
        }
    }
    ctrl * 100 > sample_len * 15
}

fn detect_bomless_utf16(raw: &[u8]) -> Option<TextEncoding> {
    if raw.len() < 4 || raw.len() % 2 != 0 {
        return None;
    }
    let pairs = (raw.len() / 2).min(256);
    let mut even_nul = 0usize;
    let mut odd_nul = 0usize;
    for i in 0..pairs {
        if raw[i * 2] == 0 && raw[i * 2 + 1] != 0 {
            even_nul += 1;
        } else if raw[i * 2] != 0 && raw[i * 2 + 1] == 0 {
            odd_nul += 1;
        }
    }
    if odd_nul * 10 >= pairs * 7 && even_nul == 0 {
        return Some(TextEncoding::Utf16Le);
    }
    if even_nul * 10 >= pairs * 7 && odd_nul == 0 {
        return Some(TextEncoding::Utf16Be);
    }
    None
}

/// Detects the most likely encoding for `raw` bytes.
pub fn detect_encoding(raw: &[u8]) -> TextEncoding {
    if raw.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return TextEncoding::Utf8Bom;
    }
    if raw.starts_with(&[0xFF, 0xFE]) {
        return TextEncoding::Utf16Le;
    }
    if raw.starts_with(&[0xFE, 0xFF]) {
        return TextEncoding::Utf16Be;
    }
    if let Some(enc) = detect_bomless_utf16(raw) {
        return enc;
    }
    if core::str::from_utf8(raw).is_ok() {
        return TextEncoding::Utf8;
    }
    // Box-drawing / DOS heuristic for CP437 vs Windows-1252.
    let mut cp437_box = 0usize;
    for &b in raw.iter().take(4096) {
        if (0xB0..=0xDF).contains(&b) {
            cp437_box += 1;
        }
    }
    if cp437_box >= 4 {
        TextEncoding::Cp437
    } else {
        TextEncoding::Windows1252
    }
}

/// Decodes raw bytes using `enc`, returning `(lines, line_ending)`.
pub fn decode_bytes(raw: &[u8], enc: TextEncoding) -> (Vec<String>, LineEnding) {
    let text = match enc {
        TextEncoding::Utf8 | TextEncoding::Ascii => String::from_utf8_lossy(raw).into_owned(),
        TextEncoding::Utf8Bom => {
            let body = raw.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(raw);
            String::from_utf8_lossy(body).into_owned()
        }
        TextEncoding::Utf16Le => {
            let body = raw.strip_prefix(&[0xFF, 0xFE]).unwrap_or(raw);
            let units: Vec<u16> = body
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect();
            String::from_utf16_lossy(&units)
        }
        TextEncoding::Utf16Be => {
            let body = raw.strip_prefix(&[0xFE, 0xFF]).unwrap_or(raw);
            let units: Vec<u16> = body
                .chunks_exact(2)
                .map(|c| u16::from_be_bytes([c[0], c[1]]))
                .collect();
            String::from_utf16_lossy(&units)
        }
        TextEncoding::Latin1 => raw.iter().map(|&b| b as char).collect(),
        TextEncoding::Windows1252 => raw.iter().map(|&b| win1252_to_char(b)).collect(),
        TextEncoding::Cp437 => raw.iter().map(|&b| cp437_to_char(b)).collect(),
    };

    let line_ending = if text.contains("\r\n") {
        LineEnding::CrLf
    } else {
        LineEnding::Lf
    };

    let mut lines: Vec<String> = text
        .split('\n')
        .map(|l| l.strip_suffix('\r').unwrap_or(l).to_string())
        .collect();
    if lines.is_empty() {
        lines.push(String::new());
    }
    (lines, line_ending)
}

/// Encodes `lines` with `line_ending` into raw bytes using `enc`.
pub fn encode_lines(lines: &[String], line_ending: LineEnding, enc: TextEncoding) -> Vec<u8> {
    let joined = lines.join(line_ending.as_str());
    match enc {
        TextEncoding::Utf8 | TextEncoding::Ascii => joined.into_bytes(),
        TextEncoding::Utf8Bom => {
            let mut out = Vec::with_capacity(joined.len() + 3);
            out.extend_from_slice(&[0xEF, 0xBB, 0xBF]);
            out.extend_from_slice(joined.as_bytes());
            out
        }
        TextEncoding::Utf16Le => {
            let mut out = Vec::with_capacity(joined.len() * 2 + 2);
            out.extend_from_slice(&[0xFF, 0xFE]);
            for u in joined.encode_utf16() {
                out.extend_from_slice(&u.to_le_bytes());
            }
            out
        }
        TextEncoding::Utf16Be => {
            let mut out = Vec::with_capacity(joined.len() * 2 + 2);
            out.extend_from_slice(&[0xFE, 0xFF]);
            for u in joined.encode_utf16() {
                out.extend_from_slice(&u.to_be_bytes());
            }
            out
        }
        TextEncoding::Latin1 => joined
            .chars()
            .map(|c| if (c as u32) <= 0xFF { c as u8 } else { b'?' })
            .collect(),
        TextEncoding::Windows1252 => joined.chars().map(char_to_win1252).collect(),
        TextEncoding::Cp437 => joined.chars().map(char_to_cp437).collect(),
    }
}

const WIN1252_80_9F: [char; 32] = [
    '€', '\u{0081}', '‚', 'ƒ', '„', '…', '†', '‡', 'ˆ', '‰', 'Š', '‹', 'Œ', '\u{008D}', 'Ž',
    '\u{008F}', '\u{0090}', '‘', '’', '“', '”', '•', '–', '—', '˜', '™', 'š', '›', 'œ', '\u{009D}',
    'ž', 'Ÿ',
];

fn win1252_to_char(b: u8) -> char {
    if (0x80..=0x9F).contains(&b) {
        WIN1252_80_9F[(b - 0x80) as usize]
    } else {
        b as char
    }
}

fn char_to_win1252(c: char) -> u8 {
    if let Some(pos) = WIN1252_80_9F.iter().position(|&x| x == c) {
        return 0x80 + pos as u8;
    }
    if (c as u32) <= 0xFF {
        c as u8
    } else {
        b'?'
    }
}

const CP437_HIGH: [char; 128] = [
    'Ç', 'ü', 'é', 'â', 'ä', 'à', 'å', 'ç', 'ê', 'ë', 'è', 'ï', 'î', 'ì', 'Ä', 'Å', 'É', 'æ', 'Æ',
    'ô', 'ö', 'ò', 'û', 'ù', 'ÿ', 'Ö', 'Ü', '¢', '£', '¥', '₧', 'ƒ', 'á', 'í', 'ó', 'ú', 'ñ', 'Ñ',
    'ª', 'º', '¿', '⌐', '¬', '½', '¼', '¡', '«', '»', '░', '▒', '▓', '│', '┤', '╡', '╢', '╖', '╕',
    '╣', '║', '╗', '╝', '╜', '╛', '┐', '└', '┴', '┬', '├', '─', '┼', '╞', '╟', '╚', '╔', '╩', '╦',
    '╠', '═', '╬', '╧', '╨', '╤', '╥', '╙', '╘', '╒', '╓', '╫', '╪', '┘', '┌', '█', '▄', '▌', '▐',
    '▀', 'α', 'ß', 'Γ', 'π', 'Σ', 'σ', 'µ', 'τ', 'Φ', 'Θ', 'Ω', 'δ', '∞', 'φ', 'ε', '∩', '≡', '±',
    '≥', '≤', '⌠', '⌡', '÷', '≈', '°', '∙', '·', '√', 'ⁿ', '²', '■', '\u{00A0}',
];

fn cp437_to_char(b: u8) -> char {
    if b < 0x80 {
        b as char
    } else {
        CP437_HIGH[(b - 0x80) as usize]
    }
}

fn char_to_cp437(c: char) -> u8 {
    if (c as u32) < 0x80 {
        return c as u8;
    }
    if let Some(pos) = CP437_HIGH.iter().position(|&x| x == c) {
        return 0x80 + pos as u8;
    }
    b'?'
}
