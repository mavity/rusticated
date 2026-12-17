package editor

import (
	"bytes"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/encoding"
	"golang.org/x/text/encoding/charmap"
	"golang.org/x/text/encoding/japanese"
	"golang.org/x/text/encoding/korean"
	"golang.org/x/text/encoding/simplifiedchinese"
	"golang.org/x/text/encoding/traditionalchinese"
	"golang.org/x/text/encoding/unicode"
)

// EncodingSpec describes a supported text encoding.
type EncodingSpec struct {
	ID        string
	Name      string
	ShortName string
	enc       encoding.Encoding
	bom       []byte
	isUTF8    bool
}

var supportedEncodings = []EncodingSpec{
	{ID: "utf-8", Name: "UTF-8", ShortName: "UTF-8", isUTF8: true},
	{ID: "utf-8-bom", Name: "UTF-8 with BOM", ShortName: "UTF-8 BOM", bom: []byte{0xEF, 0xBB, 0xBF}, isUTF8: true},
	{ID: "utf-16le", Name: "UTF-16 Little Endian", ShortName: "UTF-16LE", enc: unicode.UTF16(unicode.LittleEndian, unicode.UseBOM)},
	{ID: "utf-16be", Name: "UTF-16 Big Endian", ShortName: "UTF-16BE", enc: unicode.UTF16(unicode.BigEndian, unicode.UseBOM)},
	{ID: "windows-1252", Name: "Windows-1252 (Western)", ShortName: "WIN-1252", enc: charmap.Windows1252},
	{ID: "windows-1250", Name: "Windows-1250 (Central European)", ShortName: "WIN-1250", enc: charmap.Windows1250},
	{ID: "windows-1251", Name: "Windows-1251 (Cyrillic)", ShortName: "WIN-1251", enc: charmap.Windows1251},
	{ID: "windows-1253", Name: "Windows-1253 (Greek)", ShortName: "WIN-1253", enc: charmap.Windows1253},
	{ID: "windows-1254", Name: "Windows-1254 (Turkish)", ShortName: "WIN-1254", enc: charmap.Windows1254},
	{ID: "windows-1255", Name: "Windows-1255 (Hebrew)", ShortName: "WIN-1255", enc: charmap.Windows1255},
	{ID: "windows-1256", Name: "Windows-1256 (Arabic)", ShortName: "WIN-1256", enc: charmap.Windows1256},
	{ID: "windows-1257", Name: "Windows-1257 (Baltic)", ShortName: "WIN-1257", enc: charmap.Windows1257},
	{ID: "windows-1258", Name: "Windows-1258 (Vietnamese)", ShortName: "WIN-1258", enc: charmap.Windows1258},
	{ID: "cp437", Name: "IBM CP437 (DOS US)", ShortName: "CP437", enc: charmap.CodePage437},
	{ID: "cp850", Name: "IBM CP850 (DOS Western)", ShortName: "CP850", enc: charmap.CodePage850},
	{ID: "cp852", Name: "IBM CP852 (DOS Central European)", ShortName: "CP852", enc: charmap.CodePage852},
	{ID: "cp855", Name: "IBM CP855 (DOS Cyrillic)", ShortName: "CP855", enc: charmap.CodePage855},
	{ID: "cp866", Name: "IBM CP866 (DOS Russian)", ShortName: "CP866", enc: charmap.CodePage866},
	{ID: "iso-8859-1", Name: "ISO-8859-1 (Latin-1)", ShortName: "LATIN1", enc: charmap.ISO8859_1},
	{ID: "iso-8859-2", Name: "ISO-8859-2 (Latin-2)", ShortName: "LATIN2", enc: charmap.ISO8859_2},
	{ID: "iso-8859-5", Name: "ISO-8859-5 (Cyrillic)", ShortName: "ISO-8859-5", enc: charmap.ISO8859_5},
	{ID: "iso-8859-7", Name: "ISO-8859-7 (Greek)", ShortName: "ISO-8859-7", enc: charmap.ISO8859_7},
	{ID: "iso-8859-9", Name: "ISO-8859-9 (Turkish)", ShortName: "ISO-8859-9", enc: charmap.ISO8859_9},
	{ID: "iso-8859-15", Name: "ISO-8859-15 (Latin-9)", ShortName: "LATIN9", enc: charmap.ISO8859_15},
	{ID: "koi8-r", Name: "KOI8-R (Russian)", ShortName: "KOI8-R", enc: charmap.KOI8R},
	{ID: "koi8-u", Name: "KOI8-U (Ukrainian)", ShortName: "KOI8-U", enc: charmap.KOI8U},
	{ID: "macintosh", Name: "Mac OS Roman", ShortName: "MACROMAN", enc: charmap.Macintosh},
	{ID: "mac-cyrillic", Name: "Mac OS Cyrillic", ShortName: "MACCYR", enc: charmap.MacintoshCyrillic},
	{ID: "shift-jis", Name: "Shift-JIS (Japanese)", ShortName: "SHIFT-JIS", enc: japanese.ShiftJIS},
	{ID: "euc-jp", Name: "EUC-JP (Japanese)", ShortName: "EUC-JP", enc: japanese.EUCJP},
	{ID: "iso-2022-jp", Name: "ISO-2022-JP (Japanese)", ShortName: "ISO-2022-JP", enc: japanese.ISO2022JP},
	{ID: "gbk", Name: "GBK (Simplified Chinese)", ShortName: "GBK", enc: simplifiedchinese.GBK},
	{ID: "gb18030", Name: "GB18030 (Chinese)", ShortName: "GB18030", enc: simplifiedchinese.GB18030},
	{ID: "big5", Name: "Big5 (Traditional Chinese)", ShortName: "BIG5", enc: traditionalchinese.Big5},
	{ID: "euc-kr", Name: "EUC-KR (Korean)", ShortName: "EUC-KR", enc: korean.EUCKR},
}

func defaultUTF8Encoding() EncodingSpec {
	return supportedEncodings[0]
}

func findEncodingByID(id string) (EncodingSpec, bool) {
	lower := strings.ToLower(strings.TrimSpace(id))
	for _, spec := range supportedEncodings {
		if spec.ID == lower || strings.ToLower(spec.ShortName) == lower {
			return spec, true
		}
	}
	return EncodingSpec{}, false
}

func (s EncodingSpec) IsPlainUTF8() bool {
	return s.ID == "" || s.ID == "utf-8"
}

// detectEncoding inspects raw file bytes and returns the best-matching encoding
// plus whether the buffer appears to be binary.
func detectEncoding(raw []byte) (EncodingSpec, bool) {
	if len(raw) == 0 {
		return defaultUTF8Encoding(), false
	}
	if bytes.HasPrefix(raw, []byte{0xEF, 0xBB, 0xBF}) {
		spec, _ := findEncodingByID("utf-8-bom")
		return spec, false
	}
	if bytes.HasPrefix(raw, []byte{0xFF, 0xFE}) {
		spec, _ := findEncodingByID("utf-16le")
		return spec, false
	}
	if bytes.HasPrefix(raw, []byte{0xFE, 0xFF}) {
		spec, _ := findEncodingByID("utf-16be")
		return spec, false
	}

	// Detect BOM-less UTF-16 by checking alternating NUL bytes on a sample.
	sample := raw
	if len(sample) > 4096 {
		sample = sample[:4096]
	}
	if len(sample) >= 4 && len(sample)%2 == 0 {
		evenNul, oddNul := 0, 0
		pairs := len(sample) / 2
		for i := 0; i < len(sample); i += 2 {
			if sample[i] == 0 {
				evenNul++
			}
			if sample[i+1] == 0 {
				oddNul++
			}
		}
		if oddNul*10 >= pairs*6 && evenNul*10 <= pairs {
			spec, _ := findEncodingByID("utf-16le")
			return spec, false
		}
		if evenNul*10 >= pairs*6 && oddNul*10 <= pairs {
			spec, _ := findEncodingByID("utf-16be")
			return spec, false
		}
	}

	if utf8.Valid(raw) {
		return defaultUTF8Encoding(), looksBinary(sample)
	}

	if looksBinary(sample) {
		return defaultUTF8Encoding(), true
	}

	// Check ISO-2022-JP escape markers.
	if bytes.Contains(sample, []byte{0x1B, '$', 'B'}) || bytes.Contains(sample, []byte{0x1B, '$', '@'}) {
		spec, _ := findEncodingByID("iso-2022-jp")
		return spec, false
	}

	// Check Shift-JIS / GBK / Big5 / EUC-KR strict decoding before falling back to 8-bit.
	for _, id := range []string{"shift-jis", "gbk", "big5", "euc-kr"} {
		spec, ok := findEncodingByID(id)
		if !ok || spec.enc == nil {
			continue
		}
		if decoded, err := spec.enc.NewDecoder().Bytes(sample); err == nil && !bytes.ContainsRune(decoded, utf8.RuneError) {
			return spec, false
		}
	}

	// Fall back to Windows-1252 (superset of ISO-8859-1) unless DOS box-drawing bytes dominate.
	boxBytes := 0
	highBytes := 0
	for _, b := range sample {
		if b >= 0x80 {
			highBytes++
			if b >= 0xB0 && b <= 0xDF {
				boxBytes++
			}
		}
	}
	if highBytes > 0 && boxBytes*2 >= highBytes {
		spec, _ := findEncodingByID("cp437")
		return spec, false
	}
	spec, _ := findEncodingByID("windows-1252")
	return spec, false
}

func looksBinary(sample []byte) bool {
	if len(sample) == 0 {
		return false
	}
	ctrl := 0
	for _, b := range sample {
		if b == 0 {
			return true
		}
		if b < 0x20 && b != '\n' && b != '\r' && b != '\t' && b != '\f' && b != 0x1B {
			ctrl++
		}
	}
	return ctrl*100 > len(sample)*15
}

func decodeBytes(raw []byte, spec EncodingSpec) string {
	if spec.ID == "" {
		spec = defaultUTF8Encoding()
	}
	if spec.isUTF8 {
		if len(spec.bom) > 0 && bytes.HasPrefix(raw, spec.bom) {
			return string(raw[len(spec.bom):])
		}
		return string(raw)
	}
	if spec.enc == nil {
		return string(raw)
	}
	decoded, err := spec.enc.NewDecoder().Bytes(raw)
	if err != nil {
		return string(raw)
	}
	return strings.TrimPrefix(string(decoded), "\uFEFF")
}

func encodeText(text string, spec EncodingSpec) ([]byte, error) {
	if spec.ID == "" {
		spec = defaultUTF8Encoding()
	}
	if spec.isUTF8 {
		if len(spec.bom) > 0 {
			out := make([]byte, 0, len(spec.bom)+len(text))
			out = append(out, spec.bom...)
			out = append(out, text...)
			return out, nil
		}
		return []byte(text), nil
	}
	if spec.enc == nil {
		return []byte(text), nil
	}
	return spec.enc.NewEncoder().Bytes([]byte(text))
}
