//go:build wasip1

package syscall

import "unsafe"

//go:wasmimport env process_exit
func rusticated_process_exit(code int32, reqPtr unsafe.Pointer) int32

// ProcExit terminates the guest with exit code.
func ProcExit(code int32) {
	_ = rusticated_process_exit(code, nil)
}

type ReloadRequest struct {
	PalPtr     uint32
	PalLen     uint32
	RuntimePtr uint32
	RuntimeLen uint32
	WasmPtr    uint32
	WasmLen    uint32
	KwemuPtr   uint32
	KwemuLen   uint32
	StatePtr   uint32
	StateLen   uint32
}

// ProcessReload requests an in-process PAL->PAL reload with already-decompressed
// component slices and an opaque parked-state blob. On success it returns nil
// and the guest should yield immediately so the runtime unwinds cleanly to PAL.
func ProcessReload(pal, rt, wasm, kwemu, state []byte) error {
	var req ReloadRequest
	if len(pal) > 0 {
		req.PalPtr = uint32(uintptr(unsafe.Pointer(&pal[0])))
		req.PalLen = uint32(len(pal))
	}
	if len(rt) > 0 {
		req.RuntimePtr = uint32(uintptr(unsafe.Pointer(&rt[0])))
		req.RuntimeLen = uint32(len(rt))
	}
	if len(wasm) > 0 {
		req.WasmPtr = uint32(uintptr(unsafe.Pointer(&wasm[0])))
		req.WasmLen = uint32(len(wasm))
	}
	if len(kwemu) > 0 {
		req.KwemuPtr = uint32(uintptr(unsafe.Pointer(&kwemu[0])))
		req.KwemuLen = uint32(len(kwemu))
	}
	if len(state) > 0 {
		req.StatePtr = uint32(uintptr(unsafe.Pointer(&state[0])))
		req.StateLen = uint32(len(state))
	}
	rc := rusticated_process_exit(0, unsafe.Pointer(&req))
	if rc != 0 {
		return errnoErr(Errno(rc))
	}
	return nil
}

//go:wasmimport env process_spawn
func rusticated_process_spawn(overlapped unsafe.Pointer, cfgPtr *byte, cfgLen uint32)

//go:wasmimport env process_pipe
func rusticated_process_pipe(overlapped unsafe.Pointer)

//go:wasmimport env process_wait
func rusticated_process_wait(overlapped unsafe.Pointer, handle uint64)

//go:wasmimport env get_platform_info
func rusticated_get_platform_info(ptr unsafe.Pointer, maxLen uint32) uint32

//go:wasmimport env system_info_wait
func rusticated_system_info_wait(overlapped unsafe.Pointer)

const (
	PlatformInfoBaseSize                   = 1264
	PlatformInfoSize                       = 1328
	PlatformInfoSystemContextVersionOffset = 936
	PlatformInfoLocaleOffset               = 940
	PlatformInfoTimeZoneOffset             = 1004
	PlatformInfoKeyboardLayoutIDOffset     = 1068
	PlatformInfoAppearanceOffset           = 1196
	PlatformInfoPowerSourceOffset          = 1228
	PlatformInfoHostnameOffset             = 1264
	PlatformInfoKeyboardLayoutIDSize       = 128

	PlatformFlagInProcessReload uint32 = 1 << 0
	PlatformFlagReloaded        uint32 = 1 << 1

	MemorySlotCount = 16

	MemKindNone         uint8 = 0
	MemKindSystemTotal  uint8 = 1
	MemKindSystemAvail  uint8 = 2
	MemKindGPUDiscrete  uint8 = 3
	MemKindGPUShared    uint8 = 4
	MemKindNPUDedicated uint8 = 5
	MemKindNPUShared    uint8 = 6
	MemKindSwapTotal    uint8 = 7
)

type MemorySlot struct {
	Kind  uint8
	Flags uint8
	_     [6]byte
	Bytes uint64
}

type PlatformInfo struct {
	Flags                uint32
	PathSeparator        byte
	PathListSeparator    byte
	OSKind               uint16
	OSVersion            [4]uint16
	OSName               string
	CPUType              uint16
	CPUBitness           uint8
	WasmPlatform         string
	WasmVersion          [4]uint16
	WasmVersionStr       string
	RusticatedName       string
	RusticatedVersion    [4]uint16
	RusticatedVersionStr string
	BuildVersion         string
	BuildTime            string
	BuildPlatform        string
	UserHomeDir          string
	TempDir              string
	MemorySlots          [MemorySlotCount]MemorySlot
	SystemContextVersion uint32
	Locale               string
	TimeZone             string
	KeyboardLayoutID     string
	Appearance           string
	PowerSource          string
	Hostname             string
}

var (
	platformOnce uint32
	platformData *PlatformInfo
)

func GetPlatformInfo() *PlatformInfo {
	// Sync/atomic spin-once-lock (WASM is single-threaded usually, but stay safe)
	for {
		state := atomicLoad(&platformOnce)
		if state == 2 {
			return platformData
		}
		if state == 0 {
			if atomicCompareAndSwap(&platformOnce, 0, 1) {
				// We won the race (if any)
				break
			}
		}
		// Yield/Spin (minimal)
	}

	platformData = readPlatformInfo()
	atomicStore(&platformOnce, 2)
	return platformData
}

// RefreshPlatformInfo replaces the cached snapshot with the host's current
// system information.
func RefreshPlatformInfo() *PlatformInfo {
	atomicStore(&platformOnce, 1)
	platformData = readPlatformInfo()
	atomicStore(&platformOnce, 2)
	return platformData
}

func readPlatformInfo() *PlatformInfo {
	// Fetch raw bytes
	var buf [PlatformInfoSize]byte
	res := rusticated_get_platform_info(unsafe.Pointer(&buf[0]), uint32(len(buf)))
	if res != 0 {
		panic("syscall: rusticated_get_platform_info failed")
	}

	pi := &PlatformInfo{}
	flags := readU32(buf[0:4])
	pi.Flags = flags
	pi.PathSeparator = byte(buf[4])
	pi.PathListSeparator = byte(buf[5])
	pi.OSKind = readU16(buf[6:8])
	pi.OSVersion = [4]uint16{readU16(buf[8:10]), readU16(buf[10:12]), readU16(buf[12:14]), readU16(buf[14:16])}
	pi.CPUType = readU16(buf[16:18])
	pi.CPUBitness = buf[18]
	pi.OSName = stringFromBuf(buf[20:84])
	pi.WasmPlatform = stringFromBuf(buf[84:148])
	pi.WasmVersion = [4]uint16{readU16(buf[148:150]), readU16(buf[150:152]), readU16(buf[152:154]), readU16(buf[154:156])}
	pi.WasmVersionStr = stringFromBuf(buf[156:220])
	pi.RusticatedName = stringFromBuf(buf[220:284])
	pi.RusticatedVersion = [4]uint16{readU16(buf[284:286]), readU16(buf[286:288]), readU16(buf[288:290]), readU16(buf[290:292])}
	pi.RusticatedVersionStr = stringFromBuf(buf[292:356])
	pi.BuildVersion = stringFromBuf(buf[356:420])
	pi.BuildTime = stringFromBuf(buf[420:484])
	pi.BuildPlatform = stringFromBuf(buf[484:548])
	pi.UserHomeDir = stringFromBuf(buf[548:612])
	pi.TempDir = stringFromBuf(buf[612:676])
	for i := range pi.MemorySlots {
		offset := 680 + i*16
		pi.MemorySlots[i] = MemorySlot{
			Kind:  buf[offset],
			Flags: buf[offset+1],
			Bytes: readU64(buf[offset+8 : offset+16]),
		}
	}
	pi.SystemContextVersion = readU32(buf[PlatformInfoSystemContextVersionOffset : PlatformInfoSystemContextVersionOffset+4])
	pi.Locale = stringFromBuf(buf[PlatformInfoLocaleOffset : PlatformInfoLocaleOffset+64])
	pi.TimeZone = stringFromBuf(buf[PlatformInfoTimeZoneOffset : PlatformInfoTimeZoneOffset+64])
	pi.KeyboardLayoutID = stringFromBuf(buf[PlatformInfoKeyboardLayoutIDOffset : PlatformInfoKeyboardLayoutIDOffset+PlatformInfoKeyboardLayoutIDSize])
	pi.Appearance = stringFromBuf(buf[PlatformInfoAppearanceOffset : PlatformInfoAppearanceOffset+32])
	pi.PowerSource = stringFromBuf(buf[PlatformInfoPowerSourceOffset : PlatformInfoPowerSourceOffset+32])
	pi.Hostname = stringFromBuf(buf[PlatformInfoHostnameOffset : PlatformInfoHostnameOffset+64])
	return pi
}

// ReadReloadState reads any trailing parked-state payload appended past
// PlatformInfoSize when PlatformFlagReloaded is set.
func ReadReloadState() ([]byte, bool) {
	pi := GetPlatformInfo()
	if pi == nil || pi.Flags&PlatformFlagReloaded == 0 {
		return nil, false
	}
	const maxStateBytes = 4 * 1024 * 1024
	buf := make([]byte, PlatformInfoSize+maxStateBytes)
	res := rusticated_get_platform_info(unsafe.Pointer(&buf[0]), uint32(len(buf)))
	if res != 0 {
		return nil, false
	}
	tail := buf[PlatformInfoSize:]
	// Trim trailing zero padding since the PAL buffer starts zero-initialized.
	end := len(tail)
	for end > 0 && tail[end-1] == 0 {
		end--
	}
	if end == 0 {
		return nil, true
	}
	out := make([]byte, end)
	copy(out, tail[:end])
	return out, true
}

// PlatformInfoWait is a one-shot wait for a host system-information change.
type PlatformInfoWait struct {
	ctx overlappedContext
}

// BeginPlatformInfoWait arms an asynchronous wait for system-information
// changes. Call it before reading the initial or refreshed snapshot.
func BeginPlatformInfoWait() *PlatformInfoWait {
	wait := &PlatformInfoWait{}
	rusticated_system_info_wait(unsafe.Pointer(&wait.ctx.o))
	return wait
}

// Wait blocks the current goroutine until the host reports a system-info
// change or an operation error.
func (w *PlatformInfoWait) Wait() error {
	if w == nil {
		return errnoErr(EINVAL)
	}
	awaitOverlapped(&w.ctx)
	if w.ctx.o.hostError != 0 {
		return errnoErr(Errno(w.ctx.o.hostError))
	}
	return nil
}

// Cancel cancels a pending system-information wait.
func (w *PlatformInfoWait) Cancel() {
	if w != nil {
		cancelOverlapped(&w.ctx)
	}
}

// Helpers since we don't have binary.LittleEndian in low-level runtime/syscall overlays sometimes
func readU32(b []byte) uint32 {
	return uint32(b[0]) | uint32(b[1])<<8 | uint32(b[2])<<16 | uint32(b[3])<<24
}
func readU16(b []byte) uint16 {
	return uint16(b[0]) | uint16(b[1])<<8
}
func readU64(b []byte) uint64 {
	return uint64(b[0]) | uint64(b[1])<<8 | uint64(b[2])<<16 | uint64(b[3])<<24 |
		uint64(b[4])<<32 | uint64(b[5])<<40 | uint64(b[6])<<48 | uint64(b[7])<<56
}
func stringFromBuf(b []byte) string {
	n := 0
	for n < len(b) && b[n] != 0 {
		n++
	}
	return string(b[:n])
}

//go:linkname atomicLoad internal/runtime/atomic.Load
func atomicLoad(ptr *uint32) uint32

//go:linkname atomicStore internal/runtime/atomic.Store
func atomicStore(ptr *uint32, val uint32)

//go:linkname atomicCompareAndSwap internal/runtime/atomic.Cas
func atomicCompareAndSwap(ptr *uint32, old, new uint32) bool
