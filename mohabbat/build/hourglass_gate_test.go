package build

import (
	"bytes"
	"debug/elf"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func assertNoAbsoluteRelocs(t *testing.T, preElfPath string) {
	t.Helper()
	f, err := elf.Open(preElfPath)
	if err != nil {
		t.Fatalf("open %s: %v", preElfPath, err)
	}
	defer f.Close()

	syms, _ := f.Symbols()
	symName := func(symIdx uint32) string {
		if symIdx == 0 || int(symIdx) > len(syms) {
			return "<none>"
		}
		return syms[symIdx-1].Name
	}
	payloadData, _ := f.Section(".payload").Data()
	snippetAt := func(addr uint64) string {
		if int(addr) >= len(payloadData) {
			return "<oob>"
		}
		end := int(addr) + 32
		if end > len(payloadData) {
			end = len(payloadData)
		}
		return string(payloadData[addr:end])
	}
	nearestSym := func(addr uint64) string {
		best := "<unknown>"
		var bestVal uint64
		for _, s := range syms {
			if s.Name != "" && s.Value <= addr && s.Value >= bestVal {
				bestVal = s.Value
				best = s.Name
			}
		}
		return best
	}

	for _, sec := range f.Sections {
		if sec.Name == ".rwinit" || sec.Name == ".data" || sec.Name == ".bss" {
			t.Fatalf("%s unexpectedly contains mutable/relocatable section %s", preElfPath, sec.Name)
		}
		if sec.Type != elf.SHT_RELA && sec.Type != elf.SHT_REL {
			continue
		}
		if strings.HasPrefix(sec.Name, ".rela.debug_") || strings.HasPrefix(sec.Name, ".rel.debug_") {
			continue
		}
		data, err := sec.Data()
		if err != nil {
			t.Fatalf("read %s from %s: %v", sec.Name, preElfPath, err)
		}
		r := bytes.NewReader(data)
		for {
			var off, info uint64
			var addend int64
			if sec.Type == elf.SHT_RELA {
				var entry elf.Rela64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					t.Fatalf("parse %s: %v", sec.Name, err)
				}
				off, info, addend = entry.Off, entry.Info, entry.Addend
			} else {
				var entry elf.Rel64
				if err := binary.Read(r, f.ByteOrder, &entry); err != nil {
					if errors.Is(err, io.EOF) {
						break
					}
					t.Fatalf("parse %s: %v", sec.Name, err)
				}
				off, info = entry.Off, entry.Info
			}
			rtype := uint32(info & 0xffffffff)
			sym := uint32(info >> 32)
			switch f.Machine {
			case elf.EM_X86_64:
				switch elf.R_X86_64(rtype) {
				case elf.R_X86_64_64, elf.R_X86_64_32, elf.R_X86_64_32S, elf.R_X86_64_RELATIVE:
					t.Errorf("%s contains forbidden absolute x86_64 relocation %s at 0x%x (near=%s, sym=%s, addend=0x%x -> %s %q) in %s", preElfPath, elf.R_X86_64(rtype), off, nearestSym(off), symName(sym), addend, nearestSym(uint64(addend)), snippetAt(uint64(addend)), sec.Name)
				}
			case elf.EM_AARCH64:
				switch elf.R_AARCH64(rtype) {
				case elf.R_AARCH64_ABS64, elf.R_AARCH64_ABS32, elf.R_AARCH64_RELATIVE:
					t.Errorf("%s contains forbidden absolute aarch64 relocation %s at 0x%x (near=%s, sym=%s, addend=0x%x -> %s %q) in %s", preElfPath, elf.R_AARCH64(rtype), off, nearestSym(off), symName(sym), addend, nearestSym(uint64(addend)), snippetAt(uint64(addend)), sec.Name)
				}
			}
		}
	}
}

func TestHourglassZeroRelocationGate(t *testing.T) {
	if _, err := exec.LookPath("zig"); err != nil {
		t.Skip("zig not available in PATH")
	}

	mohabbatDir := filepath.Clean("..")
	prefix := t.TempDir()
	cmd := exec.Command("zig", "build", "hourglass", "--prefix", prefix)
	cmd.Dir = mohabbatDir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("zig build hourglass failed: %v\n%s", err, string(out))
	}

	for _, tc := range []struct {
		name string
		arch string
	}{
		{name: "hourglass-x86_64", arch: "x86_64"},
		{name: "hourglass-aarch64", arch: "aarch64"},
	} {
		elfPath := filepath.Join(prefix, "hourglass", tc.name+".elf")
		payload, err := validateFlatELF(elfPath, ZigFlatConfig{
			Name:        tc.name,
			Arch:        tc.arch,
			EntrySymbol: "hourglass_entry",
			IsRuntime:   false, // Strict literal zero-relocation gate!
		})
		if err != nil {
			t.Fatalf("validateFlatELF(%s) failed: %v", tc.name, err)
		}
		if len(payload) == 0 {
			t.Fatalf("%s emitted empty .payload", tc.name)
		}
		t.Logf("%s: verified literal 0-relocation .payload (%d bytes)", tc.name, len(payload))

		preElfPath := filepath.Join(prefix, "hourglass", ".pre-"+tc.name+".elf")
		assertNoAbsoluteRelocs(t, preElfPath)
	}

	wasmPath := filepath.Join(prefix, "hourglass", "hourglass-wasm32.wasm")
	wasmBytes, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read %s: %v", wasmPath, err)
	}
	if len(wasmBytes) < 8 || !bytes.Equal(wasmBytes[:8], []byte{0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00}) {
		t.Fatalf("%s is not a valid WebAssembly module", wasmPath)
	}
	t.Logf("hourglass-wasm32.wasm: verified valid wasm module (%d bytes)", len(wasmBytes))

	if nodePath, err := exec.LookPath("node"); err == nil {
		script := `const fs=require('fs');(async()=>{
const bytes=fs.readFileSync(process.argv[1]);
const elf=new Uint8Array(256);
elf[0]=0x7f;elf[1]=0x45;elf[2]=0x4c;elf[3]=0x46;elf[4]=2;elf[5]=1;elf[6]=1;
const dv=new DataView(elf.buffer);
dv.setUint16(16,2,true);dv.setUint16(18,183,true);dv.setUint32(20,1,true);
dv.setBigUint64(24,0x400080n,true);dv.setBigUint64(32,64n,true);
dv.setUint16(52,64,true);dv.setUint16(54,56,true);dv.setUint16(56,1,true);
dv.setUint32(64,1,true);dv.setUint32(68,5,true);dv.setBigUint64(72,0n,true);
dv.setBigUint64(80,0x400000n,true);dv.setBigUint64(88,0x400000n,true);
dv.setBigUint64(96,256n,true);dv.setBigUint64(104,256n,true);dv.setBigUint64(112,4096n,true);
[0xD2800020,0x100000E1,0xD2800042,0xD2800808,0xD4000001,0xD2800540,0xD2800BC8,0xD4000001].forEach((w,i)=>dv.setUint32(0x80+i*4,w,true));
elf[0xA0]=0x68;elf[0xA1]=0x69;
let mem,readOff=0,stdout='',exitCode=-1;
const done=(ov,err,ext)=>{const v=new DataView(mem.buffer);v.setUint32(ov+4,err,true);v.setBigUint64(ov+8,0n,true);v.setBigUint64(ov+16,BigInt(ext),true);v.setUint32(ov,1,true);};
const env=new Proxy({
  get_args:(p,cap)=>{const s=Buffer.from('kwemu.wasm\0/bin/hi\0');if(p&&cap>=s.length)new Uint8Array(mem.buffer,p>>>0,s.length).set(s);return BigInt(s.length);},
  get_env:()=>0n,
  path_open:(ov)=>{readOff=0;done(ov>>>0,0,77);},
  read:(ov,h,p,n)=>{if(h!==77n){done(ov>>>0,9,0);return;}const c=Math.min(elf.length-readOff,n>>>0);if(c>0){new Uint8Array(mem.buffer,p>>>0,c).set(elf.subarray(readOff,readOff+c));readOff+=c;}done(ov>>>0,0,c);},
  write:(ov,h,p,n)=>{if(h===1n)stdout+=Buffer.from(new Uint8Array(mem.buffer,p>>>0,n>>>0)).toString('utf8');done(ov>>>0,0,n>>>0);},
  handle_close:()=>{},
  process_exit:(code)=>{exitCode=code;return 0;},
  get_time:()=>0n,
  get_random:()=>{},
},{get:(t,k)=>k in t?t[k]:()=>0});
const {instance:hg}=await WebAssembly.instantiate(bytes,{env});
mem=hg.exports.memory;
if(hg.exports.hourglass_wasm_selfcheck()!==1234)throw new Error('selfcheck');
const n=hg.exports.hourglass_wasm_emit_factorial();if(n<=0)throw new Error('emit '+n);
const b=new Uint8Array(mem.buffer,hg.exports.hourglass_wasm_emit_ptr()>>>0,n).slice();
if(!WebAssembly.validate(b))throw new Error('invalid');
const {instance:d}=await WebAssembly.instantiate(b,{});
if(d.exports.f(7)!==5040)throw new Error('f(7)');
const rc=hg.exports.run();
if(rc!==42||exitCode!==42||stdout!=='hi')throw new Error('arm64 wasm run failed: rc='+rc+' exit='+exitCode+' out='+JSON.stringify(stdout));
const an=hg.exports.hourglass_wasm_emit_arm64_loop();
if(an<=0)throw new Error('arm64 jit emit '+an);
const ab=new Uint8Array(mem.buffer,hg.exports.hourglass_wasm_emit_ptr()>>>0,an).slice();
if(!WebAssembly.validate(ab))throw new Error('invalid arm64 jit wasm');
const {instance:aj}=await WebAssembly.instantiate(ab,{env:{memory:mem}});
const gp=hg.exports.hourglass_wasm_arm64_globals_ptr()>>>0;
const cp=hg.exports.hourglass_wasm_arm64_ctx_ptr()>>>0;
const gdv=new DataView(mem.buffer);
gdv.setBigUint64(gp+0,0n,true);
gdv.setBigUint64(gp+8,1000000n,true);
const jt0=Date.now();
aj.exports.f(cp,0);
const jdt=Date.now()-jt0;
const sum=gdv.getBigUint64(gp+0,true);
if(sum!==500000500000n)throw new Error('arm64 jit sum='+sum);
console.log('ARM64_WASM_JIT_OK 1M_iters sum='+sum+' ms='+jdt+' wasm_bytes='+an);
})().catch(e=>{console.error(e);process.exit(1);});`
		ncmd := exec.Command(nodePath, "-e", script, wasmPath)
		if out, err := ncmd.CombinedOutput(); err != nil {
			t.Fatalf("node V8 hourglass-wasm32 verification failed: %v\n%s", err, string(out))
		}
		t.Logf("hourglass-wasm32.wasm: V8 dynamic f(7)==5040, AArch64 ELF64 run() stdout='hi' exit=42, and AArch64->WASM JIT 1M loop verified")
	}
}
