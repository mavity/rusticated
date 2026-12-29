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

	wasmPath := filepath.Join(prefix, "hourglass", "ddlj.wasm")
	wasmBytes, err := os.ReadFile(wasmPath)
	if err != nil {
		t.Fatalf("read %s: %v", wasmPath, err)
	}
	if len(wasmBytes) < 8 || !bytes.Equal(wasmBytes[:8], []byte{0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00}) {
		t.Fatalf("%s is not a valid WebAssembly module", wasmPath)
	}
	t.Logf("ddlj.wasm: verified valid wasm module (%d bytes)", len(wasmBytes))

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
const makeEnv=(argsStr,onOut)=>{
  let mem,readOff=0,exitCode=-1;
  const done=(ov,err,ext)=>{const v=new DataView(mem.buffer);v.setUint32(ov+4,err,true);v.setBigUint64(ov+8,0n,true);v.setBigUint64(ov+16,BigInt(ext),true);v.setUint32(ov,1,true);};
  const env=new Proxy({
    get_args:(p,cap)=>{const s=Buffer.from(argsStr);if(p&&cap>=s.length)new Uint8Array(mem.buffer,p>>>0,s.length).set(s);return BigInt(s.length);},
    get_env:()=>0n,
    get_cwd:()=>0n,
    path_open:(ov)=>{readOff=0;done(ov>>>0,0,77);},
    read:(ov,h,p,n)=>{if(h!==77n){done(ov>>>0,9,0);return;}const c=Math.min(elf.length-readOff,n>>>0);if(c>0){new Uint8Array(mem.buffer,p>>>0,c).set(elf.subarray(readOff,readOff+c));readOff+=c;}done(ov>>>0,0,c);},
    write:(ov,h,p,n)=>{if(h===1n)onOut(Buffer.from(new Uint8Array(mem.buffer,p>>>0,n>>>0)).toString('utf8'));done(ov>>>0,0,n>>>0);},
    handle_close:()=>{},
    process_exit:(code)=>{exitCode=code;return 0;},
    get_time:()=>1000000000n,
    get_random:()=>{},
  },{get:(t,k)=>k in t?t[k]:()=>0});
  return {env,setMem:m=>{mem=m;},getExit:()=>exitCode};
};
// 1. ARM64 ELF64 + shared DDLJ WASM JIT (factorial, JS/TS sumTo, ARM64 loop)
let armOut='';
const h1=makeEnv('ddlj.wasm\0/bin/hi\0',s=>{armOut+=s;});
const {instance:hg}=await WebAssembly.instantiate(bytes,{env:h1.env});
const mem=hg.exports.memory; h1.setMem(mem);
if(hg.exports.hourglass_wasm_selfcheck()!==1234)throw new Error('selfcheck');
const n=hg.exports.hourglass_wasm_emit_factorial();if(n<=0)throw new Error('emit '+n);
const b=new Uint8Array(mem.buffer,hg.exports.hourglass_wasm_emit_ptr()>>>0,n).slice();
if(!WebAssembly.validate(b))throw new Error('invalid');
const {instance:d}=await WebAssembly.instantiate(b,{});
if(d.exports.f(7)!==5040)throw new Error('f(7)');
const jn=hg.exports.ddlj_wasm_emit_js();if(jn<=0)throw new Error('emit js '+jn);
const jb=new Uint8Array(mem.buffer,hg.exports.hourglass_wasm_emit_ptr()>>>0,jn).slice();
if(!WebAssembly.validate(jb))throw new Error('invalid js wasm');
const {instance:dj}=await WebAssembly.instantiate(jb,{});
if(dj.exports.f(10)!==55)throw new Error('js sumTo(10)='+dj.exports.f(10));
const rc=hg.exports.run();
if(rc!==42||h1.getExit()!==42||armOut!=='hi')throw new Error('arm64 wasm run failed: rc='+rc+' exit='+h1.getExit()+' out='+JSON.stringify(armOut));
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
aj.exports.f(cp,0);
const sum=gdv.getBigUint64(gp+0,true);
if(sum!==500000500000n)throw new Error('arm64 jit sum='+sum);
// 2. Node.js parity suite inside the EXACT SAME ddlj.wasm module!
let nodeOut='';
const nodeCode=[
"const assert=require('node:assert');",
"const fs=require('node:fs');",
"const path=require('node:path');",
"const util=require('node:util');",
"const events=require('node:events');",
"const crypto=require('node:crypto');",
"const net=require('node:net');",
"assert.throws(()=>fs.readFileSync('/definitely-missing-file'),{code:'ENOENT'});",
"assert.throws(()=>require('/definitely-missing-mod.js'),{code:'MODULE_NOT_FOUND'});",
"const b=Buffer.alloc(14);",
"b.writeUInt32LE(0x12345678,0);b.writeInt16BE(-1234,4);b.writeDoubleBE(3.5,6);",
"assert.strictEqual(b.readUInt32LE(0),0x12345678);",
"assert.strictEqual(b.readInt16BE(4),-1234);",
"assert.strictEqual(b.readDoubleBE(6),3.5);",
"assert.strictEqual(Buffer.from('hello world').indexOf('world'),6);",
"assert.strictEqual(Buffer.from('hello world').includes('hello'),true);",
"const ee=new events.EventEmitter();",
"assert.throws(()=>ee.emit('error',new Error('boom')));",
"const ord=[];",
"ee.on('x',()=>ord.push('second'));",
"ee.prependListener('x',()=>ord.push('first'));",
"ee.emit('x');",
"assert.deepStrictEqual(ord,['first','second']);",
"assert.deepStrictEqual(ee.eventNames(),['x']);",
"assert.strictEqual(path.posix.relative('/a/b/c','/a/d/e'),'../../d/e');",
"assert.strictEqual(path.win32.sep,'\\\\');",
"assert.strictEqual(path.win32.join('C:','foo','bar'),'C:\\\\foo\\\\bar');",
"assert.strictEqual(util.format('%s=%d %% %j','n',7,{a:1}),'n=7 % {\"a\":1}');",
"assert.strictEqual(util.isDeepStrictEqual({a:1,b:[2,3]},{b:[2,3],a:1}),true);",
"assert.strictEqual(util.inspect(Promise.resolve(42)),'Promise { 42 }');",
"assert.strictEqual(crypto.createHash('sha256').update('abc').digest('hex').slice(0,8),'ba7816bf');",
"assert.strictEqual(crypto.createHash('md5').update('abc').digest('hex'),'900150983cd24fb0d6963f7d28e17f72');",
"assert.strictEqual(crypto.createHmac('sha256','key').update('msg').digest('hex').length,64);",
"assert.strictEqual(crypto.pbkdf2Sync('pass','salt',10,16,'sha256').length,16);",
"const key=crypto.randomBytes(32);const iv=crypto.randomBytes(12);",
"const cip=crypto.createCipheriv('aes-256-gcm',key,iv);cip.setAAD(Buffer.from('aad'));",
"const ct=Buffer.concat([cip.update('secret-msg'),cip.final()]);const tag=cip.getAuthTag();",
"const dec=crypto.createDecipheriv('aes-256-gcm',key,iv);dec.setAAD(Buffer.from('aad'));dec.setAuthTag(tag);",
"const pt=Buffer.concat([dec.update(ct),dec.final()]);",
"assert.strictEqual(pt.toString(),'secret-msg');",
"assert.strictEqual(crypto.timingSafeEqual(Buffer.from('ab'),Buffer.from('ab')),true);",
"assert.strictEqual(crypto.randomUUID().length,36);",
"assert.strictEqual(net.isIP('127.0.0.1'),4);assert.strictEqual(net.isIP('::1'),6);assert.strictEqual(net.isIP('bad'),0);",
"const q=[];",
"const unrefT=setTimeout(()=>{},60000);unrefT.unref();assert.strictEqual(unrefT.hasRef(),false);",
"setImmediate(()=>{q.push('immediate');console.log('PARITY_OK:'+q.join(','));});",
"Promise.resolve(1).then(()=>q.push('microtask'));",
"process.nextTick(()=>q.push('nextTick'));",
"q.push('sync');",
].join('\n');
const h2=makeEnv('ddlj.wasm\0node\0-e\0'+nodeCode+'\0',s=>{nodeOut+=s;});
// Override path_open & path_stat on h2 to return ENOENT (44) for missing files!
const origEnv2=h2.env;
let mem2;
const done2=(ov,err,ext)=>{const v=new DataView(mem2.buffer);v.setUint32(ov+4,err,true);v.setBigUint64(ov+8,0n,true);v.setBigUint64(ov+16,BigInt(ext),true);v.setUint32(ov,1,true);};
let nodeErr='';
const env2=new Proxy({
  path_open:(ov)=>done2(ov>>>0,44,0),
  path_stat:(ov)=>done2(ov>>>0,44,0),
  write:(ov,h,p,n)=>{const s=Buffer.from(new Uint8Array(mem2.buffer,p>>>0,n>>>0)).toString('utf8');if(h===1n)nodeOut+=s;else if(h===2n)nodeErr+=s;done2(ov>>>0,0,n>>>0);},
  get_random:(p,n)=>{const a=new Uint8Array(mem2.buffer,p>>>0,n>>>0);for(let i=0;i<a.length;i++)a[i]=(i*37+13)&255;},
  timer_set:()=>{},
},{get:(t,k)=>k in t?t[k]:origEnv2[k]});
const {instance:hg2}=await WebAssembly.instantiate(bytes,{env:env2});
mem2=hg2.exports.memory; h2.setMem(mem2);
const nrc=hg2.exports.run();
if(nrc!==0||h2.getExit()!==0||nodeOut!=='PARITY_OK:sync,nextTick,microtask,immediate\n')throw new Error('node parity wasm run failed: rc='+nrc+' exit='+h2.getExit()+' out='+JSON.stringify(nodeOut)+' err='+JSON.stringify(nodeErr));
// 5. Verify resumable Bash (sh -c) inside ddlj.wasm with multi-tick async VFS
let bashOut='';
const h3=makeEnv('ddlj.wasm\0/bin/sh\0-c\0if [ -f /hello.txt ]; then cat /hello.txt; fi\0',s=>{bashOut+=s;});
let mem3;
const done3=(ov,err,ext)=>{const v=new DataView(mem3.buffer);v.setUint32(ov+4,err,true);v.setBigUint64(ov+8,0n,true);v.setBigUint64(ov+16,BigInt(ext),true);v.setUint32(ov,1,true);};
const deferred3=[];
let bashReadOff=0;
const helloBytes=Buffer.from('WASM_BASH_OK\n');
const origEnv3=h3.env;
const env3=new Proxy({
  path_stat:(ov,p,n,fl,outp,outl)=>{const nm=Buffer.from(new Uint8Array(mem3.buffer,p>>>0,n>>>0)).toString('utf8');deferred3.push(()=>{if(nm==='/hello.txt'){const v=new DataView(mem3.buffer);v.setUint32(outp>>>0,1,true);v.setBigUint64((outp>>>0)+16,BigInt(helloBytes.length),true);done3(ov>>>0,0,0);}else done3(ov>>>0,44,0);});},
  path_open:(ov,p,n)=>{const nm=Buffer.from(new Uint8Array(mem3.buffer,p>>>0,n>>>0)).toString('utf8');deferred3.push(()=>{if(nm==='/hello.txt'){bashReadOff=0;done3(ov>>>0,0,77);}else done3(ov>>>0,44,0);});},
  read:(ov,h,p,n)=>{deferred3.push(()=>{if(h===77n){const rem=helloBytes.length-bashReadOff;const k=Math.min(rem,n>>>0);if(k>0){new Uint8Array(mem3.buffer,p>>>0,k).set(helloBytes.subarray(bashReadOff,bashReadOff+k));bashReadOff+=k;}done3(ov>>>0,0,k);}else done3(ov>>>0,8,0);});},
  handle_close:()=>{},
  write:(ov,h,p,n)=>{const s=Buffer.from(new Uint8Array(mem3.buffer,p>>>0,n>>>0)).toString('utf8');if(h===1n)bashOut+=s;done3(ov>>>0,0,n>>>0);},
},{get:(t,k)=>k in t?t[k]:origEnv3[k]});
const {instance:hg3}=await WebAssembly.instantiate(bytes,{env:env3});
mem3=hg3.exports.memory; h3.setMem(mem3);
let brc=-1, bt=0;
while(brc===-1&&bt<32){brc=hg3.exports.run();if(brc===-1&&deferred3.length>0)deferred3.shift()();bt++;}
if(brc!==0||bashOut!=='WASM_BASH_OK\n')throw new Error('bash wasm run failed: rc='+brc+' out='+JSON.stringify(bashOut));
console.log('DDLJ_UNIFIED_OK arm64=hi/42 js_jit=55 node='+nodeOut.trim()+' bash='+bashOut.trim());
})().catch(e=>{console.error(e);process.exit(1);});`
		ncmd := exec.Command(nodePath, "-e", script, wasmPath)
		if out, err := ncmd.CombinedOutput(); err != nil {
			t.Fatalf("node V8 ddlj.wasm verification failed: %v\n%s", err, string(out))
		}
		t.Logf("ddlj.wasm: verified V8 dynamic f(7)==5040, TS->WASM JIT sumTo(10)==55, AArch64 ELF64 run() stdout='hi' exit=42, AArch64->WASM JIT 1M loop, Node.js run(), and resumable Bash run() in one module")
	}
}
