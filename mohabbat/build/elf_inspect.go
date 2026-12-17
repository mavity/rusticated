package build

import (
	"bytes"
	"debug/elf"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"

	"golang.org/x/arch/arm64/arm64asm"
	"golang.org/x/arch/x86/x86asm"
)

var (
	forbiddenFlatSectionRe = regexp.MustCompile(`\.(tdata|tbss|got|plt)\b`)
	tlsSectionRe           = regexp.MustCompile(`\.(tdata|tbss)\b`)
)

func validateFlatELF(elfPath string, cfg ZigFlatConfig) ([]byte, error) {
	f, err := elf.Open(elfPath)
	if err != nil {
		return nil, fmt.Errorf("open ELF %s: %w", elfPath, err)
	}
	defer f.Close()

	if !cfg.IsRuntime {
		if relocSecs := nonEmptyRelocSections(f); len(relocSecs) > 0 {
			return nil, fmt.Errorf("component %s contains relocations in sections: %s", cfg.Name, strings.Join(relocSecs, ", "))
		}
	}

	if bad := forbiddenFlatSections(f); len(bad) > 0 {
		return nil, fmt.Errorf("component %s contains forbidden sections/segments: %s", cfg.Name, strings.Join(bad, ", "))
	}

	undef, err := undefinedSymbols(f)
	if err != nil {
		return nil, fmt.Errorf("inspect symbols on %s: %w", elfPath, err)
	}
	if len(undef) > 0 {
		return nil, fmt.Errorf("component %s has undefined symbols: %s", cfg.Name, strings.Join(undef, ", "))
	}

	if !strings.HasPrefix(cfg.Name, "platform-linux-") {
		code, err := extractSymbolBytes(f, cfg.EntrySymbol)
		if err != nil {
			return nil, fmt.Errorf("locate entry symbol %s in %s: %w", cfg.EntrySymbol, elfPath, err)
		}
		if trap, found, err := findSyscallTrap(f.Machine, code); err != nil {
			return nil, fmt.Errorf("disassemble %s (%s): %w", cfg.Name, cfg.EntrySymbol, err)
		} else if found {
			return nil, fmt.Errorf("component %s contains direct syscall/trap (%s) in %s", cfg.Name, trap, cfg.EntrySymbol)
		}
	}

	payloadSec := f.Section(".payload")
	if payloadSec == nil {
		return nil, fmt.Errorf("component %s missing .payload section in %s", cfg.Name, elfPath)
	}
	payloadBytes, err := payloadSec.Data()
	if err != nil {
		return nil, fmt.Errorf("read .payload section from %s: %w", elfPath, err)
	}
	return payloadBytes, nil
}

func extractRuntimeRwInitAndRelocs(elfPath string) ([]byte, []int32, error) {
	f, err := elf.Open(elfPath)
	if err != nil {
		return nil, nil, fmt.Errorf("open ELF %s: %w", elfPath, err)
	}
	defer f.Close()

	var rwInitBytes []byte
	if rwSec := f.Section(".rwinit"); rwSec != nil && rwSec.Type != elf.SHT_NOBITS {
		rwInitBytes, err = rwSec.Data()
		if err != nil {
			return nil, nil, fmt.Errorf("read .rwinit section from %s: %w", elfPath, err)
		}
	}
	if len(rwInitBytes) > 96*1024 {
		return nil, nil, fmt.Errorf(".rwinit size %d exceeds 96 KiB RW-prefix gate", len(rwInitBytes))
	}

	var offsets []int32
	for _, sec := range f.Sections {
		if sec.Type != elf.SHT_RELA && sec.Type != elf.SHT_REL {
			continue
		}
		if sec.Name != ".rela.rwinit" && sec.Name != ".rel.rwinit" {
			continue
		}
		data, err := sec.Data()
		if err != nil {
			return nil, nil, fmt.Errorf("read %s from %s: %w", sec.Name, elfPath, err)
		}
		r := bytes.NewReader(data)
		for {
			var uoff, info uint64
			if sec.Type == elf.SHT_RELA {
				var entry elf.Rela64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					return nil, nil, fmt.Errorf("parse %s in %s: %w", sec.Name, elfPath, err)
				}
				uoff, info = entry.Off, entry.Info
			} else {
				var entry elf.Rel64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					return nil, nil, fmt.Errorf("parse %s in %s: %w", sec.Name, elfPath, err)
				}
				uoff, info = entry.Off, entry.Info
			}

			rtype := elf.R_TYPE64(info)
			isAbs64 := (f.Machine == elf.EM_X86_64 && elf.R_X86_64(rtype) == elf.R_X86_64_64) ||
				(f.Machine == elf.EM_AARCH64 && elf.R_AARCH64(rtype) == elf.R_AARCH64_ABS64)
			if !isAbs64 {
				continue
			}

			soff := int64(uoff)
			if soff >= 0 || soff < -0x18000 {
				return nil, nil, fmt.Errorf("unexpected .rwinit relocation offset 0x%x", uoff)
			}
			offsets = append(offsets, int32(soff))
		}
	}

	return rwInitBytes, offsets, nil
}

func extractPayloadAbs64Relocs(elfPath string) ([]uint32, error) {
	f, err := elf.Open(elfPath)
	if err != nil {
		return nil, fmt.Errorf("open ELF %s: %w", elfPath, err)
	}
	defer f.Close()

	var offsets []uint32
	for _, sec := range f.Sections {
		if sec.Type != elf.SHT_RELA && sec.Type != elf.SHT_REL {
			continue
		}
		if sec.Name != ".rela.payload" && sec.Name != ".rel.payload" {
			continue
		}
		data, err := sec.Data()
		if err != nil {
			return nil, fmt.Errorf("read %s from %s: %w", sec.Name, elfPath, err)
		}
		r := bytes.NewReader(data)
		for {
			var uoff, info uint64
			if sec.Type == elf.SHT_RELA {
				var entry elf.Rela64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					return nil, fmt.Errorf("parse %s in %s: %w", sec.Name, elfPath, err)
				}
				uoff, info = entry.Off, entry.Info
			} else {
				var entry elf.Rel64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					return nil, fmt.Errorf("parse %s in %s: %w", sec.Name, elfPath, err)
				}
				uoff, info = entry.Off, entry.Info
			}

			rtype := elf.R_TYPE64(info)
			isAbs64 := (f.Machine == elf.EM_X86_64 && elf.R_X86_64(rtype) == elf.R_X86_64_64) ||
				(f.Machine == elf.EM_AARCH64 && elf.R_AARCH64(rtype) == elf.R_AARCH64_ABS64)
			if !isAbs64 {
				continue
			}
			offsets = append(offsets, uint32(uoff))
		}
	}
	return offsets, nil
}

func validateBrotRunnerELF(elfPath, name string) error {
	f, err := elf.Open(elfPath)
	if err != nil {
		return fmt.Errorf("open ELF %s: %w", elfPath, err)
	}
	defer f.Close()

	for _, p := range f.Progs {
		if p.Type == elf.PT_TLS {
			return fmt.Errorf("brot runner %s contains PT_TLS segment (breaks ARM64 Bionic)", name)
		}
	}
	for _, sec := range f.Sections {
		if sec.Flags&elf.SHF_TLS != 0 || tlsSectionRe.MatchString(sec.Name) {
			return fmt.Errorf("brot runner %s contains TLS section %s (breaks ARM64 Bionic)", name, sec.Name)
		}
	}
	if relocSecs := nonEmptyRelocSections(f); len(relocSecs) > 0 {
		return fmt.Errorf("brot runner %s contains relocations in sections: %s", name, strings.Join(relocSecs, ", "))
	}
	return nil
}

func nonEmptyRelocSections(f *elf.File) []string {
	var out []string
	for _, sec := range f.Sections {
		if (sec.Type == elf.SHT_RELA || sec.Type == elf.SHT_REL) && sec.Size > 0 {
			out = append(out, sec.Name)
		}
	}
	return out
}

func forbiddenFlatSections(f *elf.File) []string {
	var out []string
	for _, p := range f.Progs {
		if p.Type == elf.PT_TLS {
			out = append(out, "PT_TLS")
		}
	}
	for _, sec := range f.Sections {
		if sec.Flags&elf.SHF_TLS != 0 || forbiddenFlatSectionRe.MatchString(sec.Name) {
			out = append(out, sec.Name)
		}
	}
	return out
}

func undefinedSymbols(f *elf.File) ([]string, error) {
	var undef []string
	collect := func(syms []elf.Symbol, err error) error {
		if errors.Is(err, elf.ErrNoSymbols) {
			return nil
		}
		if err != nil {
			return err
		}
		for _, s := range syms {
			if s.Section == elf.SHN_UNDEF && s.Name != "" {
				undef = append(undef, s.Name)
			}
		}
		return nil
	}
	if err := collect(f.Symbols()); err != nil {
		return nil, err
	}
	if err := collect(f.DynamicSymbols()); err != nil {
		return nil, err
	}
	return undef, nil
}

func extractSymbolBytes(f *elf.File, symbolName string) ([]byte, error) {
	syms, err := f.Symbols()
	if err != nil {
		return nil, fmt.Errorf("read symbols: %w", err)
	}
	var target *elf.Symbol
	for i := range syms {
		if syms[i].Name == symbolName {
			target = &syms[i]
			break
		}
	}
	if target == nil {
		return nil, fmt.Errorf("symbol %q not found", symbolName)
	}
	if target.Section == elf.SHN_UNDEF || target.Section == elf.SHN_ABS || int(target.Section) >= len(f.Sections) {
		return nil, fmt.Errorf("symbol %q has non-section index %v", symbolName, target.Section)
	}

	sec := f.Sections[target.Section]
	data, err := sec.Data()
	if err != nil {
		return nil, fmt.Errorf("read section %s: %w", sec.Name, err)
	}
	if target.Value < sec.Addr {
		return nil, fmt.Errorf("symbol %q address 0x%x below section %s addr 0x%x", symbolName, target.Value, sec.Name, sec.Addr)
	}
	start := target.Value - sec.Addr
	if start > uint64(len(data)) {
		return nil, fmt.Errorf("symbol %q offset 0x%x exceeds section %s size 0x%x", symbolName, start, sec.Name, len(data))
	}

	var end uint64
	if target.Size > 0 {
		end = start + target.Size
		if end > uint64(len(data)) {
			end = uint64(len(data))
		}
	} else {
		// Hand-written asm labels may have st_size == 0; bound by the next symbol in the same section.
		nextAddr := sec.Addr + uint64(len(data))
		for _, s := range syms {
			if s.Section == target.Section && s.Value > target.Value && s.Value < nextAddr {
				nextAddr = s.Value
			}
		}
		end = nextAddr - sec.Addr
	}
	return data[start:end], nil
}

func findSyscallTrap(machine elf.Machine, code []byte) (string, bool, error) {
	switch machine {
	case elf.EM_X86_64:
		for len(code) > 0 {
			inst, err := x86asm.Decode(code, 64)
			if err != nil {
				code = code[1:]
				continue
			}
			switch inst.Op {
			case x86asm.SYSCALL:
				return "syscall", true, nil
			case x86asm.SYSENTER:
				return "sysenter", true, nil
			case x86asm.INT:
				if len(inst.Args) > 0 {
					if imm, ok := inst.Args[0].(x86asm.Imm); ok && imm == 0x80 {
						return "int 0x80", true, nil
					}
				}
			}
			step := inst.Len
			if step <= 0 {
				step = 1
			}
			code = code[step:]
		}
		return "", false, nil

	case elf.EM_AARCH64:
		for i := 0; i+4 <= len(code); i += 4 {
			inst, err := arm64asm.Decode(code[i : i+4])
			if err != nil {
				continue
			}
			if inst.Op == arm64asm.SVC {
				return "svc", true, nil
			}
		}
		return "", false, nil

	default:
		return "", false, fmt.Errorf("unsupported ELF machine for disassembly: %v", machine)
	}
}
