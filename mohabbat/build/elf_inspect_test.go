package build

import (
	"bytes"
	"debug/elf"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type synthSection struct {
	name  string
	typ   elf.SectionType
	flags elf.SectionFlag
	addr  uint64
	link  uint32
	info  uint32
	ent   uint64
	data  []byte
}

type synthSym struct {
	name  string
	shndx uint16
	value uint64
	size  uint64
}

func writeSynthELF64(t *testing.T, machine elf.Machine, progs []elf.Prog64, sections []synthSection, syms []synthSym) string {
	t.Helper()

	var shstr bytes.Buffer
	shstr.WriteByte(0)
	addShStr := func(s string) uint32 {
		off := uint32(shstr.Len())
		shstr.WriteString(s)
		shstr.WriteByte(0)
		return off
	}

	var strtab bytes.Buffer
	strtab.WriteByte(0)
	addStr := func(s string) uint32 {
		off := uint32(strtab.Len())
		strtab.WriteString(s)
		strtab.WriteByte(0)
		return off
	}

	allSecs := make([]synthSection, 0, len(sections)+3)
	allSecs = append(allSecs, sections...)

	if len(syms) > 0 {
		var symBuf bytes.Buffer
		_ = binary.Write(&symBuf, binary.LittleEndian, elf.Sym64{})
		for _, s := range syms {
			_ = binary.Write(&symBuf, binary.LittleEndian, elf.Sym64{
				Name:  addStr(s.name),
				Info:  elf.ST_INFO(elf.STB_GLOBAL, elf.STT_FUNC),
				Shndx: s.shndx,
				Value: s.value,
				Size:  s.size,
			})
		}
		strIdx := uint32(len(allSecs) + 2) // +1 for null section, +1 for .symtab itself
		allSecs = append(allSecs,
			synthSection{name: ".symtab", typ: elf.SHT_SYMTAB, link: strIdx, info: 1, ent: 24, data: symBuf.Bytes()},
			synthSection{name: ".strtab", typ: elf.SHT_STRTAB, data: strtab.Bytes()},
		)
	}

	shstrIdx := uint16(len(allSecs) + 1)
	nameOffs := make([]uint32, len(allSecs)+1)
	for i, s := range allSecs {
		nameOffs[i] = addShStr(s.name)
	}
	nameOffs[len(allSecs)] = addShStr(".shstrtab")
	allSecs = append(allSecs, synthSection{name: ".shstrtab", typ: elf.SHT_STRTAB, data: shstr.Bytes()})

	ehdrSize := uint64(64)
	phdrSize := uint64(56)
	phoff := uint64(0)
	dataStart := ehdrSize
	if len(progs) > 0 {
		phoff = ehdrSize
		dataStart += uint64(len(progs)) * phdrSize
	}

	var dataBuf bytes.Buffer
	secOffs := make([]uint64, len(allSecs))
	for i, s := range allSecs {
		secOffs[i] = dataStart + uint64(dataBuf.Len())
		if s.typ != elf.SHT_NOBITS {
			dataBuf.Write(s.data)
		}
	}

	shoff := dataStart + uint64(dataBuf.Len())

	var out bytes.Buffer
	hdr := elf.Header64{
		Ident: [elf.EI_NIDENT]byte{
			0x7f, 'E', 'L', 'F',
			byte(elf.ELFCLASS64),
			byte(elf.ELFDATA2LSB),
			byte(elf.EV_CURRENT),
		},
		Type:      uint16(elf.ET_EXEC),
		Machine:   uint16(machine),
		Version:   uint32(elf.EV_CURRENT),
		Phoff:     phoff,
		Shoff:     shoff,
		Ehsize:    uint16(ehdrSize),
		Phentsize: uint16(phdrSize),
		Phnum:     uint16(len(progs)),
		Shentsize: 64,
		Shnum:     uint16(len(allSecs) + 1),
		Shstrndx:  shstrIdx,
	}
	_ = binary.Write(&out, binary.LittleEndian, hdr)
	for _, p := range progs {
		_ = binary.Write(&out, binary.LittleEndian, p)
	}
	out.Write(dataBuf.Bytes())

	// Null section header
	_ = binary.Write(&out, binary.LittleEndian, elf.Section64{})
	for i, s := range allSecs {
		_ = binary.Write(&out, binary.LittleEndian, elf.Section64{
			Name:    nameOffs[i],
			Type:    uint32(s.typ),
			Flags:   uint64(s.flags),
			Addr:    s.addr,
			Off:     secOffs[i],
			Size:    uint64(len(s.data)),
			Link:    s.link,
			Info:    s.info,
			Entsize: s.ent,
		})
	}

	path := filepath.Join(t.TempDir(), "test.elf")
	if err := os.WriteFile(path, out.Bytes(), 0o644); err != nil {
		t.Fatalf("write synthetic ELF: %v", err)
	}
	return path
}

func TestFindSyscallTrap(t *testing.T) {
	tests := []struct {
		name    string
		machine elf.Machine
		code    []byte
		want    bool
	}{
		{"x86_64 clean", elf.EM_X86_64, []byte{0x90, 0xb8, 0x01, 0x00, 0x00, 0x00, 0xc3}, false},
		{"x86_64 int 0x03 allowed", elf.EM_X86_64, []byte{0xcd, 0x03, 0xc3}, false},
		{"x86_64 syscall", elf.EM_X86_64, []byte{0x90, 0x0f, 0x05, 0xc3}, true},
		{"x86_64 sysenter", elf.EM_X86_64, []byte{0x0f, 0x34, 0xc3}, true},
		{"x86_64 int 0x80", elf.EM_X86_64, []byte{0xcd, 0x80, 0xc3}, true},
		{"aarch64 clean", elf.EM_AARCH64, []byte{0x1f, 0x20, 0x03, 0xd5, 0xc0, 0x03, 0x5f, 0xd6}, false},
		{"aarch64 svc #0", elf.EM_AARCH64, []byte{0x01, 0x00, 0x00, 0xd4, 0xc0, 0x03, 0x5f, 0xd6}, true},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, found, err := findSyscallTrap(tc.machine, tc.code)
			if err != nil {
				t.Fatalf("findSyscallTrap error: %v", err)
			}
			if found != tc.want {
				t.Fatalf("findSyscallTrap = %v, want %v", found, tc.want)
			}
		})
	}
}

func TestValidateFlatELF(t *testing.T) {
	cleanCode := []byte{0x90, 0xc3}
	syscallCode := []byte{0x0f, 0x05, 0xc3}

	t.Run("clean flat slice extracts .payload", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{{name: ".payload", typ: elf.SHT_PROGBITS, flags: elf.SHF_ALLOC | elf.SHF_EXECINSTR, data: cleanCode}},
			[]synthSym{{name: "entry", shndx: 1, value: 0, size: uint64(len(cleanCode))}},
		)
		got, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-windows-x86_64", EntrySymbol: "entry"})
		if err != nil {
			t.Fatalf("validateFlatELF unexpected error: %v", err)
		}
		if !bytes.Equal(got, cleanCode) {
			t.Fatalf("payload mismatch: got %x, want %x", got, cleanCode)
		}
	})

	t.Run("rejects relocations on non-runtime but allows on runtime", func(t *testing.T) {
		var rela bytes.Buffer
		_ = binary.Write(&rela, binary.LittleEndian, elf.Rela64{Off: 0, Info: elf.R_INFO(0, uint32(elf.R_X86_64_64))})
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{
				{name: ".payload", typ: elf.SHT_PROGBITS, data: cleanCode},
				{name: ".rela.payload", typ: elf.SHT_RELA, ent: 24, data: rela.Bytes()},
			},
			[]synthSym{{name: "entry", shndx: 1, value: 0, size: uint64(len(cleanCode))}},
		)
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-windows-x86_64", EntrySymbol: "entry"}); err == nil {
			t.Fatal("expected relocation rejection on non-runtime")
		}
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "runtime-x86_64", EntrySymbol: "entry", IsRuntime: true}); err != nil {
			t.Fatalf("expected runtime to allow relocations, got: %v", err)
		}
	})

	t.Run("rejects forbidden section", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{
				{name: ".payload", typ: elf.SHT_PROGBITS, data: cleanCode},
				{name: ".got", typ: elf.SHT_PROGBITS, data: []byte{0}},
			},
			[]synthSym{{name: "entry", shndx: 1, value: 0, size: uint64(len(cleanCode))}},
		)
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-windows-x86_64", EntrySymbol: "entry"}); err == nil || !strings.Contains(err.Error(), "forbidden") {
			t.Fatalf("expected forbidden section error, got: %v", err)
		}
	})

	t.Run("rejects undefined symbol", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{{name: ".payload", typ: elf.SHT_PROGBITS, data: cleanCode}},
			[]synthSym{
				{name: "entry", shndx: 1, value: 0, size: uint64(len(cleanCode))},
				{name: "missing_fn", shndx: uint16(elf.SHN_UNDEF)},
			},
		)
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-windows-x86_64", EntrySymbol: "entry"}); err == nil || !strings.Contains(err.Error(), "missing_fn") {
			t.Fatalf("expected undefined symbol error, got: %v", err)
		}
	})

	t.Run("rejects syscall on non-linux and allows on linux", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{{name: ".payload", typ: elf.SHT_PROGBITS, data: syscallCode}},
			[]synthSym{{name: "entry", shndx: 1, value: 0, size: uint64(len(syscallCode))}},
		)
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-windows-x86_64", EntrySymbol: "entry"}); err == nil || !strings.Contains(err.Error(), "syscall") {
			t.Fatalf("expected syscall error on windows PAL, got: %v", err)
		}
		if _, err := validateFlatELF(elfPath, ZigFlatConfig{Name: "platform-linux-x86_64", EntrySymbol: "entry"}); err != nil {
			t.Fatalf("expected linux PAL to allow syscall, got: %v", err)
		}
	})
}

func TestExtractRuntimeRwInitAndRelocs(t *testing.T) {
	rwBytes := []byte{1, 2, 3, 4, 5, 6, 7, 8}

	for _, tc := range []struct {
		name    string
		machine elf.Machine
		absType uint32
		ignType uint32
		offset  int64
	}{
		{"x86_64", elf.EM_X86_64, uint32(elf.R_X86_64_64), uint32(elf.R_X86_64_PC32), -0x17f00},
		{"aarch64", elf.EM_AARCH64, uint32(elf.R_AARCH64_ABS64), uint32(elf.R_AARCH64_CALL26), -0x18000},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var rela bytes.Buffer
			_ = binary.Write(&rela, binary.LittleEndian, elf.Rela64{Off: uint64(tc.offset), Info: elf.R_INFO(0, tc.absType)})
			_ = binary.Write(&rela, binary.LittleEndian, elf.Rela64{Off: 0x100, Info: elf.R_INFO(0, tc.ignType)})

			rwAddr := int64(-0x18000)
			elfPath := writeSynthELF64(t, tc.machine, nil, []synthSection{
				{name: ".rwinit", typ: elf.SHT_PROGBITS, addr: uint64(rwAddr), data: rwBytes},
				{name: ".rela.rwinit", typ: elf.SHT_RELA, ent: 24, data: rela.Bytes()},
			}, nil)

			gotBytes, gotOffs, err := extractRuntimeRwInitAndRelocs(elfPath)
			if err != nil {
				t.Fatalf("extractRuntimeRwInitAndRelocs error: %v", err)
			}
			if !bytes.Equal(gotBytes, rwBytes) {
				t.Fatalf("rwinit bytes mismatch: got %x, want %x", gotBytes, rwBytes)
			}
			if len(gotOffs) != 1 || gotOffs[0] != int32(tc.offset) {
				t.Fatalf("offsets = %v, want [%d]", gotOffs, tc.offset)
			}
		})
	}

	t.Run("rejects out-of-range offset", func(t *testing.T) {
		var rela bytes.Buffer
		_ = binary.Write(&rela, binary.LittleEndian, elf.Rela64{Off: 0x10, Info: elf.R_INFO(0, uint32(elf.R_X86_64_64))})
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil, []synthSection{
			{name: ".rwinit", typ: elf.SHT_PROGBITS, data: rwBytes},
			{name: ".rela.rwinit", typ: elf.SHT_RELA, ent: 24, data: rela.Bytes()},
		}, nil)
		if _, _, err := extractRuntimeRwInitAndRelocs(elfPath); err == nil {
			t.Fatal("expected out-of-range offset error")
		}
	})
}

func TestValidateBrotRunnerELF(t *testing.T) {
	t.Run("clean brot ELF passes", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_X86_64, []elf.Prog64{{Type: uint32(elf.PT_LOAD)}},
			[]synthSection{{name: ".text", typ: elf.SHT_PROGBITS, data: []byte{0xc3}}}, nil)
		if err := validateBrotRunnerELF(elfPath, "brot-linux-x86_64"); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	t.Run("rejects PT_TLS", func(t *testing.T) {
		elfPath := writeSynthELF64(t, elf.EM_AARCH64, []elf.Prog64{{Type: uint32(elf.PT_TLS)}},
			[]synthSection{{name: ".text", typ: elf.SHT_PROGBITS, data: []byte{0xc0, 0x03, 0x5f, 0xd6}}}, nil)
		if err := validateBrotRunnerELF(elfPath, "brot-android-aarch64"); err == nil || !strings.Contains(err.Error(), "PT_TLS") {
			t.Fatalf("expected PT_TLS error, got: %v", err)
		}
	})

	t.Run("rejects relocations", func(t *testing.T) {
		var rela bytes.Buffer
		_ = binary.Write(&rela, binary.LittleEndian, elf.Rela64{Off: 0, Info: elf.R_INFO(0, uint32(elf.R_X86_64_RELATIVE))})
		elfPath := writeSynthELF64(t, elf.EM_X86_64, nil,
			[]synthSection{{name: ".rela.dyn", typ: elf.SHT_RELA, ent: 24, data: rela.Bytes()}}, nil)
		if err := validateBrotRunnerELF(elfPath, "brot-linux-x86_64"); err == nil || !strings.Contains(err.Error(), "relocations") {
			t.Fatalf("expected relocation error, got: %v", err)
		}
	})
}
