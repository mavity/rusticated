package build

import (
	"crypto/sha256"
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

var darwinLibSystemSymbols = []string{
	"_open",
	"_lseek",
	"_read",
	"_close",
	"_unlink",
	"_write",
	"_exit",
	"_dlopen",
	"_dlsym",
	"_sys_icache_invalidate",
	"_pthread_jit_write_protect_np",
	"__NSGetExecutablePath",
	"_mmap",
	"_munmap",
	"_mprotect",
}

func alignUp64(v, align uint64) uint64 {
	return (v + align - 1) & ^(align - 1)
}

func appendULEB128(dst []byte, v uint64) []byte {
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if v != 0 {
			b |= 0x80
		}
		dst = append(dst, b)
		if v == 0 {
			break
		}
	}
	return dst
}

func encodeA64Adrp(rd uint32, pc, target uint64) uint32 {
	pageDiff := int64(target>>12) - int64(pc>>12)
	imm := uint32(pageDiff) & 0x1fffff
	immlo := (imm & 3) << 29
	immhi := ((imm >> 2) & 0x7ffff) << 5
	return 0x90000000 | immlo | immhi | (rd & 31)
}

func encodeA64AddImm(rd, rn, imm12 uint32) uint32 {
	return 0x91000000 | ((imm12 & 0xfff) << 10) | ((rn & 31) << 5) | (rd & 31)
}

func encodeA64LdrUoff64(rt, rn, uoffIdx uint32) uint32 {
	return 0xF9400000 | ((uoffIdx & 0xfff) << 10) | ((rn & 31) << 5) | (rt & 31)
}

func encodeA64B(pc, target uint64) uint32 {
	diff := (int64(target) - int64(pc)) / 4
	return 0x14000000 | (uint32(diff) & 0x03ffffff)
}

func buildDarwinStub(arch string, stubVM, dataVM uint64) ([128]byte, error) {
	var stub [128]byte
	const (
		allocOff = 0x20
		freeOff  = 0x50
		flatOff  = 0x80
		mmapSlot = 12 // 12 * 8 = 96
		munmSlot = 13 // 13 * 8 = 104
	)
	switch arch {
	case "aarch64":
		// Entry: x0=argc, x1=argv -> x2=&imports, b flatBin
		binary.LittleEndian.PutUint32(stub[0x00:0x04], encodeA64Adrp(2, stubVM+0x00, dataVM))
		binary.LittleEndian.PutUint32(stub[0x04:0x08], encodeA64AddImm(2, 2, uint32(dataVM&0xfff)))
		binary.LittleEndian.PutUint32(stub[0x08:0x0c], encodeA64B(stubVM+0x08, stubVM+flatOff))

		// alloc_jit(x0=size) -> mmap(NULL, (size+4095)&~4095, 7, 0x1802, -1, 0)
		a := stub[allocOff:]
		binary.LittleEndian.PutUint32(a[0x00:0x04], encodeA64AddImm(1, 0, 4095))       // add x1, x0, #4095
		binary.LittleEndian.PutUint32(a[0x04:0x08], 0x9274CC21)                      // and x1, x1, #~0xfff
		binary.LittleEndian.PutUint32(a[0x08:0x0c], 0xD2800000)                      // mov x0, #0
		binary.LittleEndian.PutUint32(a[0x0c:0x10], 0xD28000E2)                      // mov x2, #7 (PROT_R|W|X)
		binary.LittleEndian.PutUint32(a[0x10:0x14], 0xD2830043)                      // mov x3, #0x1802 (MAP_PRIVATE|ANON|JIT)
		binary.LittleEndian.PutUint32(a[0x14:0x18], 0x92800004)                      // mov x4, #-1
		binary.LittleEndian.PutUint32(a[0x18:0x1c], 0xD2800005)                      // mov x5, #0
		binary.LittleEndian.PutUint32(a[0x1c:0x20], encodeA64Adrp(16, stubVM+allocOff+0x1c, dataVM))
		binary.LittleEndian.PutUint32(a[0x20:0x24], encodeA64LdrUoff64(16, 16, mmapSlot))
		binary.LittleEndian.PutUint32(a[0x24:0x28], 0xD61F0200)                      // br x16

		// free_jit(x0=ptr, x1=size) -> if ptr!=0 munmap(ptr, (size+4095)&~4095)
		f := stub[freeOff:]
		binary.LittleEndian.PutUint32(f[0x00:0x04], 0xB40000C0)                      // cbz x0, +24 -> ret
		binary.LittleEndian.PutUint32(f[0x04:0x08], encodeA64AddImm(1, 1, 4095))       // add x1, x1, #4095
		binary.LittleEndian.PutUint32(f[0x08:0x0c], 0x9274CC21)                      // and x1, x1, #~0xfff
		binary.LittleEndian.PutUint32(f[0x0c:0x10], encodeA64Adrp(16, stubVM+freeOff+0x0c, dataVM))
		binary.LittleEndian.PutUint32(f[0x10:0x14], encodeA64LdrUoff64(16, 16, munmSlot))
		binary.LittleEndian.PutUint32(f[0x14:0x18], 0xD61F0200)                      // br x16
		binary.LittleEndian.PutUint32(f[0x18:0x1c], 0xD65F03C0)                      // ret

	case "x86_64":
		// Entry: rdi=argc, rsi=argv -> rdx=&imports, jmp flatBin
		disp := int32(int64(dataVM) - int64(stubVM+7))
		copy(stub[0x00:0x03], []byte{0x48, 0x8D, 0x15}) // lea rdx, [rip+disp32]
		binary.LittleEndian.PutUint32(stub[0x03:0x07], uint32(disp))
		stub[0x07] = 0xE9 // jmp rel32 flatOff
		binary.LittleEndian.PutUint32(stub[0x08:0x0c], uint32(flatOff-0x0c))

		// alloc_jit(rdi=size) -> mmap(0, (size+4095)&~4095, 7, 0x1802, -1, 0)
		a := stub[allocOff:]
		copy(a[0x00:0x03], []byte{0x48, 0x89, 0xFE})             // mov rsi, rdi
		copy(a[0x03:0x0a], []byte{0x48, 0x81, 0xC6, 0xFF, 0x0F, 0x00, 0x00}) // add rsi, 4095
		copy(a[0x0a:0x11], []byte{0x48, 0x81, 0xE6, 0x00, 0xF0, 0xFF, 0xFF}) // and rsi, -4096
		copy(a[0x11:0x13], []byte{0x31, 0xFF})                   // xor edi, edi
		copy(a[0x13:0x18], []byte{0xBA, 0x07, 0x00, 0x00, 0x00}) // mov edx, 7
		copy(a[0x18:0x1e], []byte{0x41, 0xB9, 0x00, 0x00, 0x00, 0x00}) // mov r9d, 0
		copy(a[0x1e:0x23], []byte{0xB9, 0x02, 0x18, 0x00, 0x00}) // mov ecx, 0x1802
		copy(a[0x23:0x29], []byte{0x41, 0xB8, 0xFF, 0xFF, 0xFF, 0xFF}) // mov r8d, -1
		// jmp qword ptr [rip + disp] -> dataVM + mmapSlot*8
		mDisp := int32(int64(dataVM+mmapSlot*8) - int64(stubVM+allocOff+0x29+6))
		copy(a[0x29:0x2b], []byte{0xFF, 0x25})
		binary.LittleEndian.PutUint32(a[0x2b:0x2f], uint32(mDisp))

		// free_jit(rdi=ptr, rsi=size) -> if ptr!=0 munmap(ptr, (size+4095)&~4095)
		f := stub[freeOff:]
		copy(f[0x00:0x03], []byte{0x48, 0x85, 0xFF})             // test rdi, rdi
		copy(f[0x03:0x05], []byte{0x74, 0x14})                   // je +20 -> ret (0x19)
		copy(f[0x05:0x0c], []byte{0x48, 0x81, 0xC6, 0xFF, 0x0F, 0x00, 0x00}) // add rsi, 4095
		copy(f[0x0c:0x13], []byte{0x48, 0x81, 0xE6, 0x00, 0xF0, 0xFF, 0xFF}) // and rsi, -4096
		uDisp := int32(int64(dataVM+munmSlot*8) - int64(stubVM+freeOff+0x13+6))
		copy(f[0x13:0x15], []byte{0xFF, 0x25})
		binary.LittleEndian.PutUint32(f[0x15:0x19], uint32(uDisp))
		f[0x19] = 0xC3 // ret

	default:
		return stub, fmt.Errorf("unsupported Darwin Mach-O64 arch: %s", arch)
	}
	return stub, nil
}

// wrapFlatPicMachO64 wraps a relocation-free flat-PIC blob emitted by
// `rustc_codegen_srk --emit-flat-pic={aarch64,x86_64-sysv}` into a Mach-O64
// executable with `LC_MAIN`, `LC_LOAD_DYLIB(/usr/lib/libSystem.B.dylib)`,
// and `LC_DYLD_INFO_ONLY` rebase/bind opcodes populating `DarwinBootImports`.
func wrapFlatPicMachO64(flatBin []byte, arch string) ([]byte, error) {
	if len(flatBin) == 0 {
		return nil, fmt.Errorf("flat-PIC Darwin brot binary is empty")
	}
	var cpuType uint32
	switch arch {
	case "aarch64":
		cpuType = 0x0100000C // CPU_TYPE_ARM64
	case "x86_64":
		cpuType = 0x01000007 // CPU_TYPE_X86_64
	default:
		return nil, fmt.Errorf("unsupported Darwin Mach-O64 arch: %s", arch)
	}

	const (
		pageSize  = uint64(0x4000)
		baseVM    = uint64(0x100000000)
		stubOff   = pageSize
		dataSize  = pageSize
		segIdxTxt = 1
		segIdxDat = 2
	)
	textSize := alignUp64(stubOff+128+uint64(len(flatBin)), pageSize)
	stubVM := baseVM + stubOff
	dataVM := baseVM + textSize
	linkOff := textSize + dataSize
	linkVM := baseVM + linkOff

	stub, err := buildDarwinStub(arch, stubVM, dataVM)
	if err != nil {
		return nil, err
	}

	// Build dyld rebase opcodes for __DATA slots 15 (alloc_jit) and 16 (free_jit).
	var rebaseOps []byte
	rebaseOps = append(rebaseOps, 0x11) // SET_TYPE_IMM(REBASE_TYPE_POINTER=1)
	rebaseOps = append(rebaseOps, 0x20|segIdxDat)
	rebaseOps = appendULEB128(rebaseOps, uint64(len(darwinLibSystemSymbols)*8))
	rebaseOps = append(rebaseOps, 0x52) // DO_REBASE_IMM_TIMES(2)
	rebaseOps = append(rebaseOps, 0x00) // DONE

	// Build dyld bind opcodes for __DATA slots 0..14 from libSystem.B.dylib (ordinal 1).
	var bindOps []byte
	bindOps = append(bindOps, 0x11) // SET_DYLIB_ORDINAL_IMM(1)
	bindOps = append(bindOps, 0x51) // SET_TYPE_IMM(BIND_TYPE_POINTER=1)
	bindOps = append(bindOps, 0x70|segIdxDat)
	bindOps = appendULEB128(bindOps, 0)
	for _, sym := range darwinLibSystemSymbols {
		bindOps = append(bindOps, 0x40) // SET_SYMBOL_TRAILING_FLAGS_IMM(0)
		bindOps = append(bindOps, sym...)
		bindOps = append(bindOps, 0x00)
		bindOps = append(bindOps, 0x90) // DO_BIND
	}
	bindOps = append(bindOps, 0x00) // DONE

	rebaseSize := uint32(len(rebaseOps))
	bindSize := uint32(len(bindOps))
	linkedit := make([]byte, 0, rebaseSize+bindSize+16)
	linkedit = append(linkedit, rebaseOps...)
	linkedit = append(linkedit, bindOps...)
	for len(linkedit)%8 != 0 {
		linkedit = append(linkedit, 0)
	}
	linkFileSize := uint64(len(linkedit))
	linkVMSize := alignUp64(linkFileSize, pageSize)

	// Load commands (all 8-byte aligned).
	const (
		lcSegment64     = 0x19
		lcDyldInfoOnly  = 0x80000022
		lcLoadDylinker  = 0x0e
		lcUUID          = 0x1b
		lcLoadDylib     = 0x0c
		lcMain          = 0x80000028
	)
	putSeg64 := func(buf []byte, name string, vmaddr, vmsize, fileoff, filesize uint64, maxprot, initprot uint32) []byte {
		var c [72]byte
		binary.LittleEndian.PutUint32(c[0:4], lcSegment64)
		binary.LittleEndian.PutUint32(c[4:8], 72)
		copy(c[8:24], name)
		binary.LittleEndian.PutUint64(c[24:32], vmaddr)
		binary.LittleEndian.PutUint64(c[32:40], vmsize)
		binary.LittleEndian.PutUint64(c[40:48], fileoff)
		binary.LittleEndian.PutUint64(c[48:56], filesize)
		binary.LittleEndian.PutUint32(c[56:60], maxprot)
		binary.LittleEndian.PutUint32(c[60:64], initprot)
		return append(buf, c[:]...)
	}

	var cmds []byte
	cmds = putSeg64(cmds, "__PAGEZERO", 0, baseVM, 0, 0, 0, 0)
	cmds = putSeg64(cmds, "__TEXT", baseVM, textSize, 0, textSize, 5, 5)
	cmds = putSeg64(cmds, "__DATA", dataVM, dataSize, textSize, dataSize, 3, 3)
	cmds = putSeg64(cmds, "__LINKEDIT", linkVM, linkVMSize, linkOff, linkFileSize, 1, 1)

	// LC_DYLD_INFO_ONLY (48 bytes)
	var dyldInfo [48]byte
	binary.LittleEndian.PutUint32(dyldInfo[0:4], lcDyldInfoOnly)
	binary.LittleEndian.PutUint32(dyldInfo[4:8], 48)
	binary.LittleEndian.PutUint32(dyldInfo[8:12], uint32(linkOff))
	binary.LittleEndian.PutUint32(dyldInfo[12:16], rebaseSize)
	binary.LittleEndian.PutUint32(dyldInfo[16:20], uint32(linkOff)+rebaseSize)
	binary.LittleEndian.PutUint32(dyldInfo[20:24], bindSize)
	cmds = append(cmds, dyldInfo[:]...)

	// LC_LOAD_DYLINKER ("/usr/lib/dyld")
	dylinkerStr := "/usr/lib/dyld\x00"
	dylinkerSize := alignUp64(uint64(12+len(dylinkerStr)), 8)
	dylinkerCmd := make([]byte, dylinkerSize)
	binary.LittleEndian.PutUint32(dylinkerCmd[0:4], lcLoadDylinker)
	binary.LittleEndian.PutUint32(dylinkerCmd[4:8], uint32(dylinkerSize))
	binary.LittleEndian.PutUint32(dylinkerCmd[8:12], 12)
	copy(dylinkerCmd[12:], dylinkerStr)
	cmds = append(cmds, dylinkerCmd...)

	// LC_UUID (deterministic SHA-256 prefix)
	sum := sha256.Sum256(flatBin)
	var uuidCmd [24]byte
	binary.LittleEndian.PutUint32(uuidCmd[0:4], lcUUID)
	binary.LittleEndian.PutUint32(uuidCmd[4:8], 24)
	copy(uuidCmd[8:24], sum[:16])
	cmds = append(cmds, uuidCmd[:]...)

	// LC_LOAD_DYLIB ("/usr/lib/libSystem.B.dylib")
	dylibStr := "/usr/lib/libSystem.B.dylib\x00"
	dylibSize := alignUp64(uint64(24+len(dylibStr)), 8)
	dylibCmd := make([]byte, dylibSize)
	binary.LittleEndian.PutUint32(dylibCmd[0:4], lcLoadDylib)
	binary.LittleEndian.PutUint32(dylibCmd[4:8], uint32(dylibSize))
	binary.LittleEndian.PutUint32(dylibCmd[8:12], 24)
	binary.LittleEndian.PutUint32(dylibCmd[12:16], 2)
	binary.LittleEndian.PutUint32(dylibCmd[16:20], 0x05470000) // current_version
	binary.LittleEndian.PutUint32(dylibCmd[20:24], 0x00010000) // compat_version
	copy(dylibCmd[24:], dylibStr)
	cmds = append(cmds, dylibCmd...)

	// LC_MAIN (24 bytes)
	var mainCmd [24]byte
	binary.LittleEndian.PutUint32(mainCmd[0:4], lcMain)
	binary.LittleEndian.PutUint32(mainCmd[4:8], 24)
	binary.LittleEndian.PutUint64(mainCmd[8:16], stubOff)
	cmds = append(cmds, mainCmd[:]...)

	if uint64(32+len(cmds)) > stubOff {
		return nil, fmt.Errorf("Mach-O64 load commands exceed stub offset")
	}

	out := make([]byte, linkOff+linkFileSize)
	// mach_header_64 (32 bytes)
	binary.LittleEndian.PutUint32(out[0:4], 0xFEEDFACF)  // MH_MAGIC_64
	binary.LittleEndian.PutUint32(out[4:8], cpuType)     // cputype
	binary.LittleEndian.PutUint32(out[8:12], 0)          // cpusubtype
	binary.LittleEndian.PutUint32(out[12:16], 2)         // MH_EXECUTE
	binary.LittleEndian.PutUint32(out[16:20], 9)         // ncmds
	binary.LittleEndian.PutUint32(out[20:24], uint32(len(cmds)))
	binary.LittleEndian.PutUint32(out[24:28], 0x00200085) // MH_NOUNDEFS|MH_DYLDLINK|MH_TWOLEVEL|MH_PIE
	copy(out[32:], cmds)

	copy(out[stubOff:stubOff+128], stub[:])
	copy(out[stubOff+128:], flatBin)

	// Populate rebased __DATA pointers (alloc_jit, free_jit).
	baseSlots := textSize + uint64(len(darwinLibSystemSymbols)*8)
	binary.LittleEndian.PutUint64(out[baseSlots:baseSlots+8], stubVM+0x20)
	binary.LittleEndian.PutUint64(out[baseSlots+8:baseSlots+16], stubVM+0x50)

	copy(out[linkOff:], linkedit)
	return out, nil
}

func packRustBrotDarwin(flatBinPath, outPath, arch string) error {
	flatBytes, err := os.ReadFile(flatBinPath)
	if err != nil {
		return fmt.Errorf("read rust Darwin brot flat-PIC %s: %w", flatBinPath, err)
	}
	machoBytes, err := wrapFlatPicMachO64(flatBytes, arch)
	if err != nil {
		return fmt.Errorf("wrap rust brot Mach-O64 (%s): %w", arch, err)
	}
	return writeFileIfChanged(outPath, machoBytes, 0o755)
}
