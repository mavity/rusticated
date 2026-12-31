package build

import (
	"encoding/binary"
	"fmt"
	"os"
)

// wrapFlatPicELF64 wraps a relocation-free flat-PIC blob emitted by
// `rustc_codegen_srk --emit-flat-pic={aarch64,x86_64-sysv}` into a minimal
// static-PIE ELF64 executable with zero PT_TLS and zero relocation sections.
func wrapFlatPicELF64(flatBin []byte, arch string) ([]byte, error) {
	if len(flatBin) == 0 {
		return nil, fmt.Errorf("flat-PIC brot binary is empty")
	}
	var eMachine uint16
	var stub [16]byte
	switch arch {
	case "aarch64":
		eMachine = 183 // EM_AARCH64
		// mov x0, sp (0x910003E0)
		// and sp, x0, #0xfffffffffffffff0 (0x927CEC1F)
		// b +8 -> offset +0x10 (0x14000002)
		// nop (0xD503201F)
		binary.LittleEndian.PutUint32(stub[0:4], 0x910003E0)
		binary.LittleEndian.PutUint32(stub[4:8], 0x927CEC1F)
		binary.LittleEndian.PutUint32(stub[8:12], 0x14000002)
		binary.LittleEndian.PutUint32(stub[12:16], 0xD503201F)
	case "x86_64":
		eMachine = 62 // EM_X86_64
		// mov rdi, rsp (48 89 E7)
		// and rsp, -16 (48 83 E4 F0)
		// jmp +4 -> offset +0x10 (E9 04 00 00 00)
		// nop; nop; nop; nop (90 90 90 90)
		copy(stub[:], []byte{
			0x48, 0x89, 0xE7,
			0x48, 0x83, 0xE4, 0xF0,
			0xE9, 0x04, 0x00, 0x00, 0x00,
			0x90, 0x90, 0x90, 0x90,
		})
	default:
		return nil, fmt.Errorf("unsupported Linux ELF64 arch: %s", arch)
	}

	const pageSize = 0x1000
	segSize := uint64(len(stub) + len(flatBin))
	out := make([]byte, pageSize+len(stub)+len(flatBin))

	// ELF64 header (64 bytes)
	copy(out[0:4], "\x7fELF")
	out[4] = 2 // ELFCLASS64
	out[5] = 1 // ELFDATA2LSB
	out[6] = 1 // EV_CURRENT
	binary.LittleEndian.PutUint16(out[16:18], 3)        // ET_DYN (PIE)
	binary.LittleEndian.PutUint16(out[18:20], eMachine) // EM_AARCH64 / EM_X86_64
	binary.LittleEndian.PutUint32(out[20:24], 1)        // EV_CURRENT
	binary.LittleEndian.PutUint64(out[24:32], pageSize) // e_entry
	binary.LittleEndian.PutUint64(out[32:40], 64)       // e_phoff
	binary.LittleEndian.PutUint16(out[52:54], 64)       // e_ehsize
	binary.LittleEndian.PutUint16(out[54:56], 56)       // e_phentsize
	binary.LittleEndian.PutUint16(out[56:58], 2)        // e_phnum

	// Program header 0: PT_LOAD (PF_R | PF_X)
	ph0 := out[64:120]
	binary.LittleEndian.PutUint32(ph0[0:4], 1)           // PT_LOAD
	binary.LittleEndian.PutUint32(ph0[4:8], 5)           // PF_R | PF_X
	binary.LittleEndian.PutUint64(ph0[8:16], pageSize)   // p_offset
	binary.LittleEndian.PutUint64(ph0[16:24], pageSize)  // p_vaddr
	binary.LittleEndian.PutUint64(ph0[24:32], pageSize)  // p_paddr
	binary.LittleEndian.PutUint64(ph0[32:40], segSize)   // p_filesz
	binary.LittleEndian.PutUint64(ph0[40:48], segSize)   // p_memsz
	binary.LittleEndian.PutUint64(ph0[48:56], pageSize)  // p_align

	// Program header 1: PT_GNU_STACK (PF_R | PF_W)
	ph1 := out[120:176]
	binary.LittleEndian.PutUint32(ph1[0:4], 0x6474e551) // PT_GNU_STACK
	binary.LittleEndian.PutUint32(ph1[4:8], 6)          // PF_R | PF_W
	binary.LittleEndian.PutUint64(ph1[48:56], 16)       // p_align

	copy(out[pageSize:pageSize+len(stub)], stub[:])
	copy(out[pageSize+len(stub):], flatBin)
	return out, nil
}

func packRustBrotLinux(flatBinPath, outPath, arch string) error {
	flatBytes, err := os.ReadFile(flatBinPath)
	if err != nil {
		return fmt.Errorf("read rust brot flat-PIC %s: %w", flatBinPath, err)
	}
	elfBytes, err := wrapFlatPicELF64(flatBytes, arch)
	if err != nil {
		return fmt.Errorf("wrap rust brot ELF64 (%s): %w", arch, err)
	}
	if err := writeFileIfChanged(outPath, elfBytes, 0o755); err != nil {
		return fmt.Errorf("write rust brot ELF64 %s: %w", outPath, err)
	}
	return validateBrotRunnerELF(outPath, "rust-brot-"+arch)
}
