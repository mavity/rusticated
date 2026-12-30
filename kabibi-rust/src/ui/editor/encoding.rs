//! Encoding registry, BOM & binary heuristic detection, CRLF preservation,
//! and decode/encode helpers ported from Go `kabibi/ui/editor/encoding.go`.

/// Supported text encodings in the editor (full Go `kabibi/ui/editor/encoding.go` registry).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextEncoding {
    Utf8,
    Utf8Bom,
    Utf16Le,
    Utf16Be,
    Latin1,
    Iso8859_2,
    Iso8859_5,
    Iso8859_15,
    Windows1250,
    Windows1251,
    Windows1252,
    Koi8R,
    Cp437,
    MacRoman,
    Ascii,
}

impl TextEncoding {
    pub const ALL: &'static [TextEncoding] = &[
        TextEncoding::Utf8,
        TextEncoding::Utf8Bom,
        TextEncoding::Utf16Le,
        TextEncoding::Utf16Be,
        TextEncoding::Latin1,
        TextEncoding::Iso8859_2,
        TextEncoding::Iso8859_5,
        TextEncoding::Iso8859_15,
        TextEncoding::Windows1250,
        TextEncoding::Windows1251,
        TextEncoding::Windows1252,
        TextEncoding::Koi8R,
        TextEncoding::Cp437,
        TextEncoding::MacRoman,
        TextEncoding::Ascii,
    ];

    pub const fn short_name(self) -> &'static str {
        match self {
            Self::Utf8 => "UTF-8",
            Self::Utf8Bom => "UTF-8 BOM",
            Self::Utf16Le => "UTF-16LE",
            Self::Utf16Be => "UTF-16BE",
            Self::Latin1 => "ISO-8859-1",
            Self::Iso8859_2 => "ISO-8859-2",
            Self::Iso8859_5 => "ISO-8859-5",
            Self::Iso8859_15 => "ISO-8859-15",
            Self::Windows1250 => "Win-1250",
            Self::Windows1251 => "Win-1251",
            Self::Windows1252 => "Win-1252",
            Self::Koi8R => "KOI8-R",
            Self::Cp437 => "CP437",
            Self::MacRoman => "MacRoman",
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
            Self::Iso8859_2 => "ISO-8859-2 (Central European)",
            Self::Iso8859_5 => "ISO-8859-5 (Cyrillic)",
            Self::Iso8859_15 => "ISO-8859-15 (Latin-9 / Euro)",
            Self::Windows1250 => "Windows-1250 (Central European)",
            Self::Windows1251 => "Windows-1251 (Cyrillic)",
            Self::Windows1252 => "Windows-1252 (Western)",
            Self::Koi8R => "KOI8-R (Russian)",
            Self::Cp437 => "CP437 (DOS / OEM-US)",
            Self::MacRoman => "Macintosh Roman",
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
        TextEncoding::Iso8859_2 => raw.iter().map(|&b| decode_table_80(b, &ISO8859_2_HIGH)).collect(),
        TextEncoding::Iso8859_5 => raw.iter().map(|&b| decode_iso8859_5(b)).collect(),
        TextEncoding::Iso8859_15 => raw.iter().map(|&b| decode_iso8859_15(b)).collect(),
        TextEncoding::Windows1250 => raw.iter().map(|&b| decode_table_80(b, &WIN1250_HIGH)).collect(),
        TextEncoding::Windows1251 => raw.iter().map(|&b| decode_table_80(b, &WIN1251_HIGH)).collect(),
        TextEncoding::Windows1252 => raw.iter().map(|&b| win1252_to_char(b)).collect(),
        TextEncoding::Koi8R => raw.iter().map(|&b| decode_table_80(b, &KOI8R_HIGH)).collect(),
        TextEncoding::Cp437 => raw.iter().map(|&b| cp437_to_char(b)).collect(),
        TextEncoding::MacRoman => raw.iter().map(|&b| decode_table_80(b, &MACROMAN_HIGH)).collect(),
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
        TextEncoding::Iso8859_2 => joined.chars().map(|c| encode_table_80(c, &ISO8859_2_HIGH)).collect(),
        TextEncoding::Iso8859_5 => joined.chars().map(encode_iso8859_5).collect(),
        TextEncoding::Iso8859_15 => joined.chars().map(encode_iso8859_15).collect(),
        TextEncoding::Windows1250 => joined.chars().map(|c| encode_table_80(c, &WIN1250_HIGH)).collect(),
        TextEncoding::Windows1251 => joined.chars().map(|c| encode_table_80(c, &WIN1251_HIGH)).collect(),
        TextEncoding::Windows1252 => joined.chars().map(char_to_win1252).collect(),
        TextEncoding::Koi8R => joined.chars().map(|c| encode_table_80(c, &KOI8R_HIGH)).collect(),
        TextEncoding::Cp437 => joined.chars().map(char_to_cp437).collect(),
        TextEncoding::MacRoman => joined.chars().map(|c| encode_table_80(c, &MACROMAN_HIGH)).collect(),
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

fn decode_table_80(b: u8, table: &[char; 128]) -> char {
    if b < 0x80 {
        b as char
    } else {
        table[(b - 0x80) as usize]
    }
}

fn encode_table_80(c: char, table: &[char; 128]) -> u8 {
    if (c as u32) < 0x80 {
        return c as u8;
    }
    if let Some(pos) = table.iter().position(|&x| x == c) {
        return 0x80 + pos as u8;
    }
    b'?'
}

fn decode_iso8859_15(b: u8) -> char {
    match b {
        0xA4 => '€',
        0xA6 => 'Š',
        0xA8 => 'š',
        0xB4 => 'Ž',
        0xB8 => 'ž',
        0xBC => 'Œ',
        0xBD => 'œ',
        0xBE => 'Ÿ',
        _ => b as char,
    }
}

fn encode_iso8859_15(c: char) -> u8 {
    match c {
        '€' => 0xA4,
        'Š' => 0xA6,
        'š' => 0xA8,
        'Ž' => 0xB4,
        'ž' => 0xB8,
        'Œ' => 0xBC,
        'œ' => 0xBD,
        'Ÿ' => 0xBE,
        _ if (c as u32) <= 0xFF => c as u8,
        _ => b'?',
    }
}

fn decode_iso8859_5(b: u8) -> char {
    match b {
        0x00..=0xA0 => b as char,
        0xAD => '\u{00AD}',
        0xF0 => '№',
        0xFD => '§',
        _ => char::from_u32(0x0400 + (b as u32 - 0xA0)).unwrap_or('\u{FFFD}'),
    }
}

fn encode_iso8859_5(c: char) -> u8 {
    match c {
        '\u{0000}'..='\u{00A0}' => c as u8,
        '\u{00AD}' => 0xAD,
        '№' => 0xF0,
        '§' => 0xFD,
        _ => {
            let u = c as u32;
            if (0x0401..=0x045F).contains(&u) {
                (u - 0x0400 + 0xA0) as u8
            } else {
                b'?'
            }
        }
    }
}

const ISO8859_2_HIGH: [char; 128] = [
    '\u{0080}', '\u{0081}', '\u{0082}', '\u{0083}', '\u{0084}', '\u{0085}', '\u{0086}', '\u{0087}',
    '\u{0088}', '\u{0089}', '\u{008A}', '\u{008B}', '\u{008C}', '\u{008D}', '\u{008E}', '\u{008F}',
    '\u{0090}', '\u{0091}', '\u{0092}', '\u{0093}', '\u{0094}', '\u{0095}', '\u{0096}', '\u{0097}',
    '\u{0098}', '\u{0099}', '\u{009A}', '\u{009B}', '\u{009C}', '\u{009D}', '\u{009E}', '\u{009F}',
    '\u{00A0}', 'Ą', '˘', 'Ł', '¤', 'Ľ', 'Ś', '§', '¨', 'Š', 'Ş', 'Ť', 'Ź', '\u{00AD}', 'Ž', 'Ż',
    '°', 'ą', '˛', 'ł', '´', 'ľ', 'ś', 'ˇ', '¸', 'š', 'ş', 'ť', 'ź', '˝', 'ž', 'ż',
    'Ŕ', 'Á', 'Â', 'Ă', 'Ä', 'Ĺ', 'Ć', 'Ç', 'Č', 'É', 'Ę', 'Ë', 'Ě', 'Í', 'Î', 'Ď',
    'Đ', 'Ń', 'Ň', 'Ó', 'Ô', 'Ő', 'Ö', '×', 'Ř', 'Ů', 'Ú', 'Ű', 'Ü', 'Ý', 'Ţ', 'ß',
    'ŕ', 'á', 'â', 'ă', 'ä', 'ĺ', 'ć', 'ç', 'č', 'é', 'ę', 'ë', 'ě', 'í', 'î', 'ď',
    'đ', 'ń', 'ň', 'ó', 'ô', 'ő', 'ö', '÷', 'ř', 'ů', 'ú', 'ű', 'ü', 'ý', 'ţ', '˙',
];

const WIN1250_HIGH: [char; 128] = [
    '€', '\u{0081}', '‚', '\u{0083}', '„', '…', '†', '‡', '\u{0088}', '‰', 'Š', '‹', 'Ś', 'Ť', 'Ž', 'Ź',
    '\u{0090}', '‘', '’', '“', '”', '•', '–', '—', '\u{0098}', '™', 'š', '›', 'ś', 'ť', 'ž', 'ź',
    '\u{00A0}', 'ˇ', '˘', 'Ł', '¤', 'Ą', '¦', '§', '¨', '©', 'Ş', '«', '¬', '\u{00AD}', '®', 'Ż',
    '°', '±', '˛', 'ł', '´', 'µ', '¶', '·', '¸', 'ą', 'ş', '»', 'Ľ', '˝', 'ľ', 'ż',
    'Ŕ', 'Á', 'Â', 'Ă', 'Ä', 'Ĺ', 'Ć', 'Ç', 'Č', 'É', 'Ę', 'Ë', 'Ě', 'Í', 'Î', 'Ď',
    'Đ', 'Ń', 'Ň', 'Ó', 'Ô', 'Ő', 'Ö', '×', 'Ř', 'Ů', 'Ú', 'Ű', 'Ü', 'Ý', 'Ţ', 'ß',
    'ŕ', 'á', 'â', 'ă', 'ä', 'ĺ', 'ć', 'ç', 'č', 'é', 'ę', 'ë', 'ě', 'í', 'î', 'ď',
    'đ', 'ń', 'ň', 'ó', 'ô', 'ő', 'ö', '÷', 'ř', 'ů', 'ú', 'ű', 'ü', 'ý', 'ţ', '˙',
];

const WIN1251_HIGH: [char; 128] = [
    'Ђ', 'Ѓ', '‚', 'ѓ', '„', '…', '†', '‡', '€', '‰', 'Љ', '‹', 'Њ', 'Ќ', 'Ћ', 'Џ',
    'ђ', '‘', '’', '“', '”', '•', '–', '—', '\u{0098}', '™', 'љ', '›', 'њ', 'ќ', 'ћ', 'џ',
    '\u{00A0}', 'Ў', 'ў', 'Ј', '¤', 'Ґ', '¦', '§', 'Ё', '©', 'Є', '«', '¬', '\u{00AD}', '®', 'Ї',
    '°', '±', 'І', 'і', 'ґ', 'µ', '¶', '·', 'ё', '№', 'є', '»', 'ј', 'Ѕ', 'ѕ', 'ї',
    'А', 'Б', 'В', 'Г', 'Д', 'Е', 'Ж', 'З', 'И', 'Й', 'К', 'Л', 'М', 'Н', 'О', 'П',
    'Р', 'С', 'Т', 'У', 'Ф', 'Х', 'Ц', 'Ч', 'Ш', 'Щ', 'Ъ', 'Ы', 'Ь', 'Э', 'Ю', 'Я',
    'а', 'б', 'в', 'г', 'д', 'е', 'ж', 'з', 'и', 'й', 'к', 'л', 'м', 'н', 'о', 'п',
    'р', 'с', 'т', 'у', 'ф', 'х', 'ц', 'ч', 'ш', 'щ', 'ъ', 'ы', 'ь', 'э', 'ю', 'я',
];

const KOI8R_HIGH: [char; 128] = [
    '─', '│', '┌', '┐', '└', '┘', '├', '┤', '┬', '┴', '┼', '▀', '▄', '█', '▌', '▐',
    '░', '▒', '▓', '⌠', '■', '∙', '√', '≈', '≤', '≥', '\u{00A0}', '⌡', '°', '²', '·', '÷',
    '═', '║', '╒', 'ё', '╓', '╔', '╕', '╖', '╗', '╘', '╙', '╚', '╛', '╜', '╝', '╞',
    '╟', '╠', '╡', 'Ё', '╢', '╣', '╤', '╥', '╦', '╧', '╨', '╩', '╪', '╫', '╬', '©',
    'ю', 'а', 'б', 'ц', 'д', 'е', 'ф', 'г', 'х', 'и', 'й', 'к', 'л', 'м', 'н', 'о',
    'п', 'я', 'р', 'с', 'т', 'у', 'ж', 'в', 'ь', 'ы', 'з', 'ш', 'э', 'щ', 'ч', 'ъ',
    'Ю', 'А', 'Б', 'Ц', 'Д', 'Е', 'Ф', 'Г', 'Х', 'И', 'Й', 'К', 'Л', 'М', 'Н', 'О',
    'П', 'Я', 'Р', 'С', 'Т', 'У', 'Ж', 'В', 'Ь', 'Ы', 'З', 'Ш', 'Э', 'Щ', 'Ч', 'Ъ',
];

const MACROMAN_HIGH: [char; 128] = [
    'Ä', 'Å', 'Ç', 'É', 'Ñ', 'Ö', 'Ü', 'á', 'à', 'â', 'ä', 'ã', 'å', 'ç', 'é', 'è',
    'ê', 'ë', 'í', 'ì', 'î', 'ï', 'ñ', 'ó', 'ò', 'ô', 'ö', 'õ', 'ú', 'ù', 'û', 'ü',
    '†', '°', '¢', '£', '§', '•', '¶', 'ß', '®', '©', '™', '´', '¨', '≠', 'Æ', 'Ø',
    '∞', '±', '≤', '≥', '¥', 'µ', '∂', '∑', '∏', 'π', '∫', 'ª', 'º', 'Ω', 'æ', 'ø',
    '¿', '¡', '¬', '√', 'ƒ', '≈', '∆', '«', '»', '…', '\u{00A0}', 'À', 'Ã', 'Õ', 'Œ', 'œ',
    '–', '—', '“', '”', '‘', '’', '÷', '◊', 'ÿ', 'Ÿ', '⁄', '€', '‹', '›', 'ﬁ', 'ﬂ',
    '‡', '·', '‚', '„', '‰', 'Â', 'Ê', 'Á', 'Ë', 'È', 'Í', 'Î', 'Ï', 'Ì', 'Ó', 'Ô',
    '\u{F8FF}', 'Ò', 'Ú', 'Û', 'Ù', 'ı', 'ˆ', '˜', '¯', '˘', '˙', '˚', '¸', '˝', '˛', 'ˇ',
];
