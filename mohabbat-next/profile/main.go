package main

import (
	"bufio"
	"bytes"
	"debug/elf"
	"debug/pe"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

type ProfileMap struct {
	Arch        string      `json:"arch"`
	ExitCode    int         `json:"exit_code"`
	SampleCount int         `json:"sample_count"`
	Timings     TimingsInfo `json:"timings"`
	Pal         Region      `json:"pal"`
	Runtime     Region      `json:"runtime"`
	JitCode     Region      `json:"jit_code"`
	JitFuncs    []JitFunc   `json:"jit_funcs"`
	Modules     []ModInfo   `json:"modules"`
}

type TimingsInfo struct {
	HostDecompressUs uint64 `json:"host_decompress_us"`
	FirstEntryUs     uint64 `json:"first_entry_us"`
	TotalEntryUs     uint64 `json:"total_entry_us"`
	MaxTickUs        uint64 `json:"max_tick_us"`
	SlowTicks5ms     uint64 `json:"slow_ticks_5ms"`
	TickCount        uint64 `json:"tick_count"`
	TotalWallUs      uint64 `json:"total_wall_us"`
}

type Region struct {
	Base uint64 `json:"base"`
	Size uint64 `json:"size"`
}

type JitFunc struct {
	Idx  uint32 `json:"idx"`
	Addr uint64 `json:"addr"`
}

type ModInfo struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Base uint64 `json:"base"`
	Size uint64 `json:"size"`
}

type Sample struct {
	TimestampUs   uint64
	CpuDelta100ns uint32
	Phase         uint32
	TickCount     uint64
	IPs           []uint64
}

type symEntry struct {
	addr uint64
	size uint64
	name string
}

type elfTable struct {
	syms []symEntry
}

func loadElfSymbols(path string) *elfTable {
	f, err := elf.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	syms, err := f.Symbols()
	if err != nil {
		return nil
	}
	out := make([]symEntry, 0, len(syms))
	for _, s := range syms {
		if s.Name == "" || s.Value == 0 && s.Size == 0 {
			continue
		}
		if elf.ST_TYPE(s.Info) != elf.STT_FUNC && elf.ST_TYPE(s.Info) != elf.STT_NOTYPE {
			continue
		}
		out = append(out, symEntry{addr: s.Value, size: s.Size, name: s.Name})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].addr != out[j].addr {
			return out[i].addr < out[j].addr
		}
		return out[i].size > out[j].size
	})
	return &elfTable{syms: out}
}

func (t *elfTable) lookup(off uint64) string {
	if t == nil || len(t.syms) == 0 {
		return ""
	}
	idx := sort.Search(len(t.syms), func(i int) bool { return t.syms[i].addr > off }) - 1
	if idx < 0 {
		return ""
	}
	s := t.syms[idx]
	if s.size > 0 && off >= s.addr+s.size {
		return fmt.Sprintf("%s+0x%x", s.name, off-s.addr)
	}
	return s.name
}

type peTable struct {
	exports []symEntry
}

func loadPEExports(path string) *peTable {
	f, err := pe.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	opt, ok := f.OptionalHeader.(*pe.OptionalHeader64)
	if !ok || opt.NumberOfRvaAndSizes == 0 {
		return nil
	}
	expDir := opt.DataDirectory[0]
	if expDir.VirtualAddress == 0 || expDir.Size < 40 {
		return nil
	}
	rvaToBytes := func(rva uint32) []byte {
		for _, sec := range f.Sections {
			if rva >= sec.VirtualAddress && rva < sec.VirtualAddress+sec.VirtualSize {
				data, err := sec.Data()
				if err != nil {
					return nil
				}
				off := rva - sec.VirtualAddress
				if int(off) >= len(data) {
					return nil
				}
				return data[off:]
			}
		}
		return nil
	}
	hdr := rvaToBytes(expDir.VirtualAddress)
	if len(hdr) < 40 {
		return nil
	}
	numNames := binary.LittleEndian.Uint32(hdr[24:28])
	addrOfFuncs := binary.LittleEndian.Uint32(hdr[28:32])
	addrOfNames := binary.LittleEndian.Uint32(hdr[32:36])
	addrOfOrds := binary.LittleEndian.Uint32(hdr[36:40])
	if numNames == 0 || numNames > 200000 {
		return nil
	}
	funcsData := rvaToBytes(addrOfFuncs)
	namesData := rvaToBytes(addrOfNames)
	ordsData := rvaToBytes(addrOfOrds)
	if funcsData == nil || namesData == nil || ordsData == nil {
		return nil
	}
	out := make([]symEntry, 0, numNames)
	for i := uint32(0); i < numNames; i++ {
		if int(i*4+4) > len(namesData) || int(i*2+2) > len(ordsData) {
			break
		}
		nameRVA := binary.LittleEndian.Uint32(namesData[i*4 : i*4+4])
		ord := binary.LittleEndian.Uint16(ordsData[i*2 : i*2+2])
		if int(ord)*4+4 > len(funcsData) {
			continue
		}
		fnRVA := binary.LittleEndian.Uint32(funcsData[int(ord)*4 : int(ord)*4+4])
		if fnRVA >= expDir.VirtualAddress && fnRVA < expDir.VirtualAddress+expDir.Size {
			continue // forwarded export
		}
		nb := rvaToBytes(nameRVA)
		if nb == nil {
			continue
		}
		nul := bytes.IndexByte(nb, 0)
		if nul <= 0 {
			continue
		}
		out = append(out, symEntry{addr: uint64(fnRVA), name: string(nb[:nul])})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].addr < out[j].addr })
	return &peTable{exports: out}
}

func (p *peTable) lookup(rva uint64) string {
	if p == nil || len(p.exports) == 0 {
		return ""
	}
	idx := sort.Search(len(p.exports), func(i int) bool { return p.exports[i].addr > rva }) - 1
	if idx < 0 {
		return ""
	}
	if rva-p.exports[idx].addr > 0x10000 {
		return ""
	}
	return p.exports[idx].name
}

func readULEB(r *bytes.Reader) (uint64, error) {
	var res uint64
	var shift uint
	for {
		b, err := r.ReadByte()
		if err != nil {
			return 0, err
		}
		res |= uint64(b&0x7f) << shift
		if (b & 0x80) == 0 {
			return res, nil
		}
		shift += 7
		if shift > 63 {
			return 0, io.ErrUnexpectedEOF
		}
	}
}

func parseWasmFuncNames(path string) map[uint32]string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) < 8 {
		return nil
	}
	if string(data[:4]) != "\x00asm" {
		return nil
	}
	r := bytes.NewReader(data[8:])
	for r.Len() > 0 {
		secID, err := r.ReadByte()
		if err != nil {
			break
		}
		secLen, err := readULEB(r)
		if err != nil || int64(secLen) > int64(r.Len()) {
			break
		}
		secBytes := make([]byte, secLen)
		if _, err := io.ReadFull(r, secBytes); err != nil {
			break
		}
		if secID != 0 {
			continue
		}
		sr := bytes.NewReader(secBytes)
		nameLen, err := readULEB(sr)
		if err != nil || int64(nameLen) > int64(sr.Len()) {
			continue
		}
		secName := make([]byte, nameLen)
		if _, err := io.ReadFull(sr, secName); err != nil {
			continue
		}
		if string(secName) != "name" {
			continue
		}
		out := make(map[uint32]string)
		for sr.Len() > 0 {
			subID, err := sr.ReadByte()
			if err != nil {
				break
			}
			subLen, err := readULEB(sr)
			if err != nil || int64(subLen) > int64(sr.Len()) {
				break
			}
			subBytes := make([]byte, subLen)
			if _, err := io.ReadFull(sr, subBytes); err != nil {
				break
			}
			if subID != 1 {
				continue
			}
			fr := bytes.NewReader(subBytes)
			count, err := readULEB(fr)
			if err != nil {
				break
			}
			for i := uint64(0); i < count; i++ {
				fidx, err := readULEB(fr)
				if err != nil {
					break
				}
				nlen, err := readULEB(fr)
				if err != nil || int64(nlen) > int64(fr.Len()) {
					break
				}
				nb := make([]byte, nlen)
				if _, err := io.ReadFull(fr, nb); err != nil {
					break
				}
				out[uint32(fidx)] = string(nb)
			}
			return out
		}
	}
	return nil
}

func readSamples(path string) ([]Sample, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	br := bufio.NewReaderSize(f, 1<<20)
	var hdr [16]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil {
		return nil, err
	}
	if string(hdr[:4]) != "MHPR" {
		return nil, fmt.Errorf("invalid sample header magic: %q", string(hdr[:4]))
	}
	count := binary.LittleEndian.Uint32(hdr[8:12])
	samples := make([]Sample, 0, count)
	var rec [28]byte
	for i := uint32(0); i < count; i++ {
		if _, err := io.ReadFull(br, rec[:]); err != nil {
			break
		}
		depth := binary.LittleEndian.Uint32(rec[24:28])
		if depth > 128 {
			break
		}
		ips := make([]uint64, depth)
		if err := binary.Read(br, binary.LittleEndian, ips); err != nil {
			break
		}
		samples = append(samples, Sample{
			TimestampUs:   binary.LittleEndian.Uint64(rec[0:8]),
			CpuDelta100ns: binary.LittleEndian.Uint32(rec[8:12]),
			Phase:         binary.LittleEndian.Uint32(rec[12:16]),
			TickCount:     binary.LittleEndian.Uint64(rec[16:24]),
			IPs:           ips,
		})
	}
	return samples, nil
}

type Symbolizer struct {
	pm         *ProfileMap
	palSyms    *elfTable
	rtSyms     *elfTable
	rtLines    map[uint64]string
	wasmNames  map[uint32]string
	peCache    map[string]*peTable
	jitSorted  []JitFunc
	frameCache map[uint64]resolvedFrame
}

type resolvedFrame struct {
	name   string
	region string
}

func newSymbolizer(pm *ProfileMap, palElf, rtElf, wasmPath string) *Symbolizer {
	jitSorted := append([]JitFunc(nil), pm.JitFuncs...)
	sort.Slice(jitSorted, func(i, j int) bool { return jitSorted[i].Addr < jitSorted[j].Addr })
	return &Symbolizer{
		pm:         pm,
		palSyms:    loadElfSymbols(palElf),
		rtSyms:     loadElfSymbols(rtElf),
		rtLines:    make(map[uint64]string),
		wasmNames:  parseWasmFuncNames(wasmPath),
		peCache:    make(map[string]*peTable),
		jitSorted:  jitSorted,
		frameCache: make(map[uint64]resolvedFrame),
	}
}

func (s *Symbolizer) enrichRuntimeLines(rtElf string, samples []Sample) {
	if s.pm.Runtime.Base == 0 || s.pm.Runtime.Size == 0 {
		return
	}
	addr2line, err := exec.LookPath("llvm-addr2line")
	if err != nil {
		return
	}
	if _, err := os.Stat(rtElf); err != nil {
		return
	}
	uniq := make(map[uint64]struct{})
	for _, sm := range samples {
		for _, ip := range sm.IPs {
			if ip >= s.pm.Runtime.Base && ip < s.pm.Runtime.Base+s.pm.Runtime.Size {
				uniq[ip-s.pm.Runtime.Base] = struct{}{}
			}
		}
	}
	if len(uniq) == 0 {
		return
	}
	offs := make([]uint64, 0, len(uniq))
	for off := range uniq {
		offs = append(offs, off)
	}
	sort.Slice(offs, func(i, j int) bool { return offs[i] < offs[j] })
	var stdinBuf bytes.Buffer
	for _, off := range offs {
		fmt.Fprintf(&stdinBuf, "0x%x\n", off)
	}
	cmd := exec.Command(addr2line, "-f", "-C", "-e", rtElf)
	cmd.Stdin = &stdinBuf
	out, err := cmd.Output()
	if err != nil {
		return
	}
	lines := strings.Split(strings.TrimRight(string(out), "\r\n"), "\n")
	for i, off := range offs {
		if i*2+1 >= len(lines) {
			break
		}
		fn := strings.TrimSpace(lines[i*2])
		loc := strings.TrimSpace(lines[i*2+1])
		if fn != "" && fn != "??" {
			if loc != "" && loc != "??:0" && loc != "??:?" {
				loc = filepath.Base(loc)
				s.rtLines[off] = fmt.Sprintf("runtime:%s (%s)", fn, loc)
			} else {
				s.rtLines[off] = "runtime:" + fn
			}
		}
	}
}

func (s *Symbolizer) resolve(ip uint64) resolvedFrame {
	if rf, ok := s.frameCache[ip]; ok {
		return rf
	}
	var rf resolvedFrame
	switch {
	case s.pm.Pal.Base != 0 && ip >= s.pm.Pal.Base && ip < s.pm.Pal.Base+s.pm.Pal.Size:
		off := ip - s.pm.Pal.Base
		name := s.palSyms.lookup(off)
		if name == "" {
			name = fmt.Sprintf("pal+0x%x", off)
		} else {
			name = "pal:" + name
		}
		rf = resolvedFrame{name: name, region: "PAL"}

	case s.pm.Runtime.Base != 0 && ip >= s.pm.Runtime.Base && ip < s.pm.Runtime.Base+s.pm.Runtime.Size:
		off := ip - s.pm.Runtime.Base
		if line, ok := s.rtLines[off]; ok {
			rf = resolvedFrame{name: line, region: "Runtime"}
		} else {
			name := s.rtSyms.lookup(off)
			if name == "" {
				name = fmt.Sprintf("runtime+0x%x", off)
			} else {
				name = "runtime:" + name
			}
			rf = resolvedFrame{name: name, region: "Runtime"}
		}

	case s.pm.JitCode.Base != 0 && ip >= s.pm.JitCode.Base && ip < s.pm.JitCode.Base+s.pm.JitCode.Size:
		idx := sort.Search(len(s.jitSorted), func(i int) bool { return s.jitSorted[i].Addr > ip }) - 1
		if idx >= 0 {
			jf := s.jitSorted[idx]
			if wn, ok := s.wasmNames[jf.Idx]; ok {
				rf = resolvedFrame{name: "wasm:" + wn, region: "JIT-Guest"}
			} else {
				rf = resolvedFrame{name: fmt.Sprintf("wasm:func[%d]", jf.Idx), region: "JIT-Guest"}
			}
		} else {
			rf = resolvedFrame{name: fmt.Sprintf("jit+0x%x", ip-s.pm.JitCode.Base), region: "JIT-Guest"}
		}

	default:
		found := false
		for _, m := range s.pm.Modules {
			if ip >= m.Base && ip < m.Base+m.Size {
				rva := ip - m.Base
				pt, ok := s.peCache[m.Path]
				if !ok {
					pt = loadPEExports(m.Path)
					s.peCache[m.Path] = pt
				}
				fn := pt.lookup(rva)
				if fn != "" {
					rf = resolvedFrame{name: fmt.Sprintf("%s!%s", m.Name, fn), region: "Win32/OS"}
				} else {
					rf = resolvedFrame{name: fmt.Sprintf("%s+0x%x", m.Name, rva), region: "Win32/OS"}
				}
				found = true
				break
			}
		}
		if !found {
			rf = resolvedFrame{name: fmt.Sprintf("0x%x", ip), region: "Unknown"}
		}
	}
	s.frameCache[ip] = rf
	return rf
}

func isIdleLeaf(name string) bool {
	return strings.Contains(name, "RemoveIoCompletion") ||
		strings.Contains(name, "GetQueuedCompletionStatus") ||
		strings.Contains(name, "NtWaitForSingleObject") ||
		strings.Contains(name, "ZwWaitForSingleObject") ||
		strings.Contains(name, "NtDelayExecution") ||
		strings.Contains(name, "ZwDelayExecution")
}

type kv struct {
	name  string
	count int
}

func sortedCounts(m map[string]int) []kv {
	out := make([]kv, 0, len(m))
	for k, v := range m {
		out = append(out, kv{name: k, count: v})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].count != out[j].count {
			return out[i].count > out[j].count
		}
		return out[i].name < out[j].name
	})
	return out
}

func printSummary(title string, samples []Sample, sym *Symbolizer, topN int, filterIdle bool) {
	fmt.Printf("\n================ %s ================\n", title)
	total := len(samples)
	if total == 0 {
		fmt.Println("No samples captured.")
		return
	}
	idleCount := 0
	activeCount := 0
	regionCounts := make(map[string]int)
	selfCounts := make(map[string]int)
	inclCounts := make(map[string]int)

	for _, sm := range samples {
		if len(sm.IPs) == 0 {
			continue
		}
		leaf := sym.resolve(sm.IPs[0])
		if filterIdle && isIdleLeaf(leaf.name) && sm.CpuDelta100ns == 0 {
			idleCount++
			continue
		}
		activeCount++
		regionCounts[leaf.region]++
		selfCounts[leaf.name]++
		seen := make(map[string]struct{}, len(sm.IPs))
		for _, ip := range sm.IPs {
			f := sym.resolve(ip)
			if _, ok := seen[f.name]; !ok {
				seen[f.name] = struct{}{}
				inclCounts[f.name]++
			}
		}
	}

	if filterIdle {
		fmt.Printf("Total samples: %d  |  Active: %d (%.1f%%)  |  Idle/IOCP wait: %d (%.1f%%)\n",
			total, activeCount, 100*float64(activeCount)/float64(total),
			idleCount, 100*float64(idleCount)/float64(total))
	} else {
		fmt.Printf("Total samples: %d\n", activeCount)
	}
	if activeCount == 0 {
		return
	}

	fmt.Println("\nRegion breakdown (leaf IP):")
	for _, rc := range sortedCounts(regionCounts) {
		fmt.Printf("  %-12s %6d  (%5.1f%%)\n", rc.name, rc.count, 100*float64(rc.count)/float64(activeCount))
	}

	fmt.Printf("\nTop %d Self-Time (Leaf) Functions:\n", topN)
	selfSorted := sortedCounts(selfCounts)
	for i := 0; i < len(selfSorted) && i < topN; i++ {
		fmt.Printf("  %6d (%5.1f%%)  %s\n",
			selfSorted[i].count, 100*float64(selfSorted[i].count)/float64(activeCount), selfSorted[i].name)
	}

	fmt.Printf("\nTop %d Inclusive-Time (Stack) Functions:\n", topN)
	inclSorted := sortedCounts(inclCounts)
	for i := 0; i < len(inclSorted) && i < topN; i++ {
		fmt.Printf("  %6d (%5.1f%%)  %s\n",
			inclSorted[i].count, 100*float64(inclSorted[i].count)/float64(activeCount), inclSorted[i].name)
	}
}

func writeSpeedscope(path, name string, samples []Sample, sym *Symbolizer, filterIdle bool) error {
	type ssFrame struct {
		Name string `json:"name"`
	}
	type ssProfile struct {
		Type       string  `json:"type"`
		Name       string  `json:"name"`
		Unit       string  `json:"unit"`
		StartValue int     `json:"startValue"`
		EndValue   int     `json:"endValue"`
		Samples    [][]int `json:"samples"`
		Weights    []int   `json:"weights"`
	}
	type ssFile struct {
		Schema   string `json:"$schema"`
		Shared   struct {
			Frames []ssFrame `json:"frames"`
		} `json:"shared"`
		Profiles []ssProfile `json:"profiles"`
	}

	frameID := make(map[string]int)
	var frames []ssFrame
	getID := func(fn string) int {
		if id, ok := frameID[fn]; ok {
			return id
		}
		id := len(frames)
		frameID[fn] = id
		frames = append(frames, ssFrame{Name: fn})
		return id
	}

	var stacks [][]int
	var weights []int
	for _, sm := range samples {
		if len(sm.IPs) == 0 {
			continue
		}
		leaf := sym.resolve(sm.IPs[0])
		if filterIdle && isIdleLeaf(leaf.name) && sm.CpuDelta100ns == 0 {
			continue
		}
		st := make([]int, len(sm.IPs))
		for i := range sm.IPs {
			f := sym.resolve(sm.IPs[len(sm.IPs)-1-i]) // bottom-to-top
			st[i] = getID(f.name)
		}
		stacks = append(stacks, st)
		weights = append(weights, 1)
	}

	var out ssFile
	out.Schema = "https://www.speedscope.app/file-format-schema.json"
	out.Shared.Frames = frames
	out.Profiles = []ssProfile{{
		Type:       "sampled",
		Name:       name,
		Unit:       "none",
		StartValue: 0,
		EndValue:   len(weights),
		Samples:    stacks,
		Weights:    weights,
	}}
	data, err := json.Marshal(out)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func main() {
	dirFlag := flag.String("dir", "", "Profile directory containing profile.map.json and profile.samples.bin")
	palElf := flag.String("pal-elf", "", "Path to PAL ELF (defaults to mohabbat-next/.build/components/platform-windows-<arch>.elf)")
	rtElf := flag.String("runtime-elf", "", "Path to Runtime ELF (defaults to mohabbat-next/.build/components/runtime-<arch>.elf)")
	wasmPath := flag.String("wasm", "", "Path to guest .wasm for name-section function names")
	topN := flag.Int("top", 25, "Number of top functions to display")
	speedscope := flag.Bool("speedscope", true, "Write startup.speedscope.json and interactive.speedscope.json")
	flag.Parse()

	dir := *dirFlag
	if dir == "" && flag.NArg() > 0 {
		dir = flag.Arg(0)
	}
	if dir == "" {
		fmt.Fprintln(os.Stderr, "Usage: go run ./mohabbat-next/profile -dir <profile-dir>")
		os.Exit(2)
	}

	mapBytes, err := os.ReadFile(filepath.Join(dir, "profile.map.json"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "read profile.map.json: %v\n", err)
		os.Exit(1)
	}
	mapBytes = bytes.TrimPrefix(mapBytes, []byte{0xEF, 0xBB, 0xBF})
	var pm ProfileMap
	if err := json.Unmarshal(mapBytes, &pm); err != nil {
		fmt.Fprintf(os.Stderr, "parse profile.map.json: %v\n", err)
		os.Exit(1)
	}

	arch := pm.Arch
	if arch == "" {
		arch = "x86_64"
	}
	palElfPath := *palElf
	if palElfPath == "" {
		palElfPath = filepath.Join("mohabbat-next", ".build", "components", "platform-windows-"+arch+".elf")
	}
	rtElfPath := *rtElf
	if rtElfPath == "" {
		rtElfPath = filepath.Join("mohabbat-next", ".build", "components", "runtime-"+arch+".elf")
	}
	wasmFile := *wasmPath
	if wasmFile == "" {
		cand := filepath.Join("mohabbat-next", ".build", "components", "kabibi.wasm")
		if _, err := os.Stat(cand); err == nil {
			wasmFile = cand
		} else {
			wasmFile = "kabibi.wasm"
		}
	}

	samples, err := readSamples(filepath.Join(dir, "profile.samples.bin"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "read profile.samples.bin: %v\n", err)
		os.Exit(1)
	}

	sym := newSymbolizer(&pm, palElfPath, rtElfPath, wasmFile)
	sym.enrichRuntimeLines(rtElfPath, samples)

	fmt.Printf("Profile dir: %s  |  Samples: %d  |  Exit code: %d\n", dir, len(samples), pm.ExitCode)
	fmt.Printf("Timings: host_decompress=%.2f ms  |  first_entry(compile+inst+boot)=%.2f ms  |  interactive_entry_total=%.2f ms  |  ticks=%d  |  max_tick=%.2f ms  |  slow_ticks(>=5ms)=%d\n",
		float64(pm.Timings.HostDecompressUs)/1000.0,
		float64(pm.Timings.FirstEntryUs)/1000.0,
		float64(pm.Timings.TotalEntryUs)/1000.0,
		pm.Timings.TickCount,
		float64(pm.Timings.MaxTickUs)/1000.0,
		pm.Timings.SlowTicks5ms)
	fmt.Printf("JIT functions mapped: %d  |  Wasm name-section entries: %d\n", len(pm.JitFuncs), len(sym.wasmNames))

	var startup, interactive []Sample
	phaseCounts := make(map[uint32]int)
	for _, sm := range samples {
		phaseCounts[sm.Phase]++
		if sm.Phase <= 3 {
			startup = append(startup, sm)
		} else {
			interactive = append(interactive, sm)
		}
	}
	fmt.Printf("Phase sample counts: host_init=%d  compile=%d  instantiate=%d  first_tick=%d  interactive=%d\n",
		phaseCounts[0], phaseCounts[1], phaseCounts[2], phaseCounts[3], phaseCounts[4])

	printSummary("STARTUP (Phases 0-3: host_init + compile + instantiate + first_tick)", startup, sym, *topN, false)
	printSummary("INTERACTIVE (Phase 4: typing & bash commands, active CPU)", interactive, sym, *topN, true)

	if *speedscope {
		if err := writeSpeedscope(filepath.Join(dir, "startup.speedscope.json"), "kabibi-startup", startup, sym, false); err != nil {
			fmt.Fprintf(os.Stderr, "write startup.speedscope.json: %v\n", err)
		}
		if err := writeSpeedscope(filepath.Join(dir, "interactive.speedscope.json"), "kabibi-interactive", interactive, sym, true); err != nil {
			fmt.Fprintf(os.Stderr, "write interactive.speedscope.json: %v\n", err)
		}
		fmt.Printf("\nWrote Speedscope flamegraphs to:\n  %s\n  %s\n",
			filepath.Join(dir, "startup.speedscope.json"),
			filepath.Join(dir, "interactive.speedscope.json"))
	}
}
