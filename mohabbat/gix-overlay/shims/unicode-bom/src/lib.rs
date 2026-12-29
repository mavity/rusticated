//! Rusticated WASM shim for `unicode-bom 2.0.3` (pure slice BOM detection, zero blocking I/O).

use core::fmt;

#[derive(Debug, Default, PartialEq, Eq, Clone, Copy, Hash)]
pub enum Bom {
    #[default]
    Null,
    Bocu1,
    Gb18030,
    Scsu,
    UtfEbcdic,
    Utf1,
    Utf7,
    Utf8,
    Utf16Be,
    Utf16Le,
    Utf32Be,
    Utf32Le,
}

impl Bom {
    pub fn len(&self) -> usize {
        match self {
            Bom::Null => 0,
            Bom::Utf16Be | Bom::Utf16Le => 2,
            Bom::Bocu1 | Bom::Scsu | Bom::Utf1 | Bom::Utf7 | Bom::Utf8 => 3,
            Bom::Gb18030 | Bom::UtfEbcdic | Bom::Utf32Be | Bom::Utf32Le => 4,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

impl fmt::Display for Bom {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Bom::Null => "Null",
            Bom::Bocu1 => "BOCU-1",
            Bom::Gb18030 => "GB-18030",
            Bom::Scsu => "SCSU",
            Bom::UtfEbcdic => "UTF-EBCDIC",
            Bom::Utf1 => "UTF-1",
            Bom::Utf7 => "UTF-7",
            Bom::Utf8 => "UTF-8",
            Bom::Utf16Be => "UTF-16 (BE)",
            Bom::Utf16Le => "UTF-16 (LE)",
            Bom::Utf32Be => "UTF-32 (BE)",
            Bom::Utf32Le => "UTF-32 (LE)",
        })
    }
}

impl From<&[u8]> for Bom {
    fn from(b: &[u8]) -> Self {
        match b {
            [0xEF, 0xBB, 0xBF, ..] => Bom::Utf8,
            [0x00, 0x00, 0xFE, 0xFF, ..] => Bom::Utf32Be,
            [0xFF, 0xFE, 0x00, 0x00, ..] => Bom::Utf32Le,
            [0xFE, 0xFF, ..] => Bom::Utf16Be,
            [0xFF, 0xFE, ..] => Bom::Utf16Le,
            [0x2B, 0x2F, 0x76, ..] => Bom::Utf7,
            [0xF7, 0x64, 0x4C, ..] => Bom::Utf1,
            [0xDD, 0x73, 0x66, 0x73, ..] => Bom::UtfEbcdic,
            [0x0E, 0xFE, 0xFF, ..] => Bom::Scsu,
            [0xFB, 0xEE, 0x28, ..] => Bom::Bocu1,
            [0x84, 0x31, 0x95, 0x33, ..] => Bom::Gb18030,
            _ => Bom::Null,
        }
    }
}
