//! Little-endian binary wire format (`SRKW` v1) matching
//! `mohabbat/hourglass/srk/wire.zig` byte-for-byte.

/// Four-byte file magic identifying an SRK wire module.
pub const MAGIC: [u8; 4] = *b"SRKW";

/// Wire format version number.
pub const VERSION: u16 = 1;

/// Module flag indicating the data slab lives at offset 0 of linear memory.
pub const FLAG_DATA_SLAB_IN_LINEAR_MEM: u16 = 1 << 0;

/// Closed optional type lattice matching `mohabbat/hourglass/srk/types.zig`.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SrkType {
    Void = 0,
    I32 = 1,
    I64 = 2,
    F32 = 3,
    F64 = 4,
    V128 = 5,
    RawPtr = 6,
    GcRef = 7,
    DynVal = 8,
}

impl SrkType {
    fn from_u8(v: u8) -> Result<Self, WireError> {
        match v {
            0 => Ok(Self::Void),
            1 => Ok(Self::I32),
            2 => Ok(Self::I64),
            3 => Ok(Self::F32),
            4 => Ok(Self::F64),
            5 => Ok(Self::V128),
            6 => Ok(Self::RawPtr),
            7 => Ok(Self::GcRef),
            8 => Ok(Self::DynVal),
            _ => Err(WireError::InvalidType(v)),
        }
    }
}

/// Opcode discriminant matching `mohabbat/hourglass/srk/opcode.zig`.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Opcode {
    Nop = 0,
    ConstI32 = 1,
    ConstI64 = 2,
    ConstF32 = 3,
    ConstF64 = 4,
    ConstV128 = 5,
    ConstDyn = 6,
    ConstGcNull = 7,
    FuncAddr = 8,
    BlockParam = 9,
    LocalGet = 10,
    LocalSet = 11,
    GlobalGet = 12,
    GlobalSet = 13,

    Add = 16,
    Sub = 17,
    Mul = 18,
    Sdiv = 19,
    Udiv = 20,
    Srem = 21,
    Urem = 22,
    BitAnd = 23,
    BitOr = 24,
    BitXor = 25,
    Shl = 26,
    ShrS = 27,
    ShrU = 28,
    Rotl = 29,
    Rotr = 30,
    Clz = 31,
    Ctz = 32,
    Popcnt = 33,
    Bswap = 34,
    AddOvf = 35,
    SubOvf = 36,
    MulOvf = 37,

    Fadd = 48,
    Fsub = 49,
    Fmul = 50,
    Fdiv = 51,
    Fsqrt = 52,
    Fmin = 53,
    Fmax = 54,
    Fneg = 55,
    Fabs = 56,
    Fceil = 57,
    Ffloor = 58,
    Fnearest = 59,
    Ftrunc = 60,
    Fcopysign = 61,

    IcmpEq = 64,
    IcmpNe = 65,
    IcmpSlt = 66,
    IcmpSle = 67,
    IcmpSgt = 68,
    IcmpSge = 69,
    IcmpUlt = 70,
    IcmpUle = 71,
    IcmpUgt = 72,
    IcmpUge = 73,
    FcmpEq = 74,
    FcmpNe = 75,
    FcmpLt = 76,
    FcmpLe = 77,
    FcmpGt = 78,
    FcmpGe = 79,
    Select = 80,
    Sext = 81,
    Zext = 82,
    Trunc = 83,
    Bitcast = 84,
    FcvtFromSint = 85,
    FcvtFromUint = 86,
    FcvtToSint = 87,
    FcvtToUint = 88,
    Fpromote = 89,
    Fdemote = 90,
    Extend8S = 91,
    Extend16S = 92,
    Extend32S = 93,
    FcvtToSintSat = 94,
    FcvtToUintSat = 95,

    LinLoad = 160,
    LinStore = 161,
    LinMemorySize = 162,
    LinMemoryGrow = 163,
    LinMemoryCopy = 164,
    LinMemoryFill = 165,
    LinAtomicRmw = 166,
    LinAtomicCmpxchg = 167,
    LinLoad8S = 171,
    LinLoad8U = 172,
    LinLoad16S = 173,
    LinLoad16U = 174,
    LinLoad32S = 175,
    LinLoad32U = 176,
    LinStore8 = 177,
    LinStore16 = 178,
    LinStore32 = 179,

    Br = 192,
    BrIf = 193,
    BrTable = 194,
    Call = 195,
    CallIndirect = 196,
    TailCall = 197,
    Ret = 198,
    Trap = 199,
    SafepointPoll = 200,
    CallHost = 201,
}

/// Bit-packed `InstFlags` byte matching `mohabbat/hourglass/srk/opcode.zig`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct InstFlags(pub u8);

impl InstFlags {
    pub const COMMUTATIVE: u8 = 1 << 0;
    pub const CAN_FAULT: u8 = 1 << 1;
    pub const IS_SAFEPOINT: u8 = 1 << 2;
    pub const HAS_SIDE_EFFECT: u8 = 1 << 3;
    pub const IS_TERMINATOR: u8 = 1 << 4;
    pub const HAS_EDGE_ARGS: u8 = 1 << 5;
}

/// Bit-packed `ValueFactFlags` byte matching `mohabbat/hourglass/srk/func.zig`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ValueFactFlags(pub u8);

impl ValueFactFlags {
    pub const IS_BOOL: u8 = 1 << 0;
    pub const NON_NEGATIVE: u8 = 1 << 1;
    pub const NON_NULL: u8 = 1 << 2;
    pub const NOT_GCREF: u8 = 1 << 3;
    pub const HAS_RANGE: u8 = 1 << 4;
}

/// Fixed 16-byte flat SSA instruction.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SrkInst {
    pub op: u16,
    pub ty: SrkType,
    pub flags: InstFlags,
    pub arg0: u32,
    pub arg1: u32,
    pub aux: u32,
}

const _: () = assert!(core::mem::size_of::<SrkInst>() == 16);

impl SrkInst {
    pub fn new(op: Opcode, ty: SrkType, flags: InstFlags, arg0: u32, arg1: u32, aux: u32) -> Self {
        Self {
            op: op as u16,
            ty,
            flags,
            arg0,
            arg1,
            aux,
        }
    }
}

/// Basic block descriptor (24 bytes on wire).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct SrkBlock {
    pub first_inst: u32,
    pub inst_count: u32,
    pub param_start: u32,
    pub param_count: u16,
    pub succ_count: u16,
    pub succ0: u32,
    pub succ1: u32,
}

const _: () = assert!(core::mem::size_of::<SrkBlock>() == 24);

/// Call argument span (8 bytes on wire).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CallArgsSpan {
    pub start: u32,
    pub count: u16,
    pub target_id: u16,
}

const _: () = assert!(core::mem::size_of::<CallArgsSpan>() == 8);

/// Branch edge argument span (8 bytes on wire).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct EdgeArgsSpan {
    pub start: u32,
    pub count: u16,
    pub target_block: u16,
}

const _: () = assert!(core::mem::size_of::<EdgeArgsSpan>() == 8);

/// Branch table span (12 bytes on wire).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct BrTableSpan {
    pub start: u32,
    pub count: u32,
    pub default_target: u32,
}

const _: () = assert!(core::mem::size_of::<BrTableSpan>() == 12);

/// Optimizer value invariant entry (24 bytes on wire).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ValueFact {
    pub val_id: u32,
    pub flags: ValueFactFlags,
    pub min_i64: i64,
    pub max_i64: i64,
}

impl Default for ValueFact {
    fn default() -> Self {
        Self {
            val_id: 0,
            flags: ValueFactFlags::default(),
            min_i64: i64::MIN,
            max_i64: i64::MAX,
        }
    }
}

/// Symbol entry kind matching `wire.zig`.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SymbolKind {
    FnDef = 0,
    DataDef = 1,
    FnExport = 2,
    DataExport = 3,
    FnImport = 4,
    DataImport = 5,
}

impl SymbolKind {
    fn from_u8(v: u8) -> Result<Self, WireError> {
        match v {
            0 => Ok(Self::FnDef),
            1 => Ok(Self::DataDef),
            2 => Ok(Self::FnExport),
            3 => Ok(Self::DataExport),
            4 => Ok(Self::FnImport),
            5 => Ok(Self::DataImport),
            _ => Err(WireError::InvalidSymbolKind(v)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostImport {
    pub host_id: u16,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Symbol {
    pub kind: SymbolKind,
    pub flags: u8,
    pub target_idx: u32,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SrkFunc {
    pub id: u32,
    pub param_count: u16,
    pub local_count: u16,
    pub result_type: SrkType,
    pub insts: Vec<SrkInst>,
    pub blocks: Vec<SrkBlock>,
    pub const_u64: Vec<u64>,
    pub const_v128: Vec<[u64; 2]>,
    pub arg_pool: Vec<u32>,
    pub call_spans: Vec<CallArgsSpan>,
    pub edge_spans: Vec<EdgeArgsSpan>,
    pub br_tables: Vec<BrTableSpan>,
    pub br_targets: Vec<u32>,
    pub value_facts: Vec<ValueFact>,
}

impl SrkFunc {
    pub fn new(id: u32, param_count: u16, result_type: SrkType) -> Self {
        Self {
            id,
            param_count,
            local_count: 0,
            result_type,
            insts: Vec::new(),
            blocks: Vec::new(),
            const_u64: Vec::new(),
            const_v128: Vec::new(),
            arg_pool: Vec::new(),
            call_spans: Vec::new(),
            edge_spans: Vec::new(),
            br_tables: Vec::new(),
            br_targets: Vec::new(),
            value_facts: Vec::new(),
        }
    }

    pub fn sort_facts(&mut self) {
        self.value_facts.sort_by_key(|f| f.val_id);
    }

    pub fn emit_inst(&mut self, blk_idx: usize, inst: SrkInst) -> u32 {
        let idx = u32::try_from(self.insts.len()).expect("inst count exceeds u32");
        self.insts.push(inst);
        let blk = &mut self.blocks[blk_idx];
        if blk.inst_count == 0 {
            blk.first_inst = idx;
        }
        blk.inst_count += 1;
        idx + 1 // ValueId is 1-based; 0 is none.
    }

    pub fn set_fact_flags(&mut self, val_id: u32, flags: u8) {
        if val_id == 0 {
            return;
        }
        if let Some(existing) = self.value_facts.iter_mut().find(|f| f.val_id == val_id) {
            existing.flags.0 |= flags;
        } else {
            self.value_facts.push(ValueFact {
                val_id,
                flags: ValueFactFlags(flags),
                min_i64: i64::MIN,
                max_i64: i64::MAX,
            });
        }
    }

    pub fn set_fact_range(&mut self, val_id: u32, min_i64: i64, max_i64: i64) {
        if val_id == 0 || min_i64 > max_i64 {
            return;
        }
        if let Some(existing) = self.value_facts.iter_mut().find(|f| f.val_id == val_id) {
            if (existing.flags.0 & ValueFactFlags::HAS_RANGE) != 0 {
                existing.min_i64 = existing.min_i64.max(min_i64);
                existing.max_i64 = existing.max_i64.min(max_i64);
            } else {
                existing.min_i64 = min_i64;
                existing.max_i64 = max_i64;
                existing.flags.0 |= ValueFactFlags::HAS_RANGE;
            }
        } else {
            self.value_facts.push(ValueFact {
                val_id,
                flags: ValueFactFlags(ValueFactFlags::HAS_RANGE),
                min_i64,
                max_i64,
            });
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SrkModule {
    pub flags: u16,
    pub data_slab_align: u32,
    pub data_slab: Vec<u8>,
    pub func_table: Vec<u32>,
    pub host_imports: Vec<HostImport>,
    pub symbols: Vec<Symbol>,
    pub funcs: Vec<SrkFunc>,
}

impl Default for SrkModule {
    fn default() -> Self {
        Self {
            flags: FLAG_DATA_SLAB_IN_LINEAR_MEM,
            data_slab_align: 8,
            data_slab: Vec::new(),
            func_table: Vec::new(),
            host_imports: Vec::new(),
            symbols: Vec::new(),
            funcs: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireError {
    BadMagic,
    UnsupportedVersion(u16),
    BadAlignment(u32),
    UnexpectedEof,
    TrailingBytes(usize),
    InvalidType(u8),
    InvalidSymbolKind(u8),
    InvalidFuncTableIndex {
        slot: usize,
        fn_idx: u32,
        func_count: u32,
    },
    InvalidUtf8,
    CountOverflow,
}

pub fn encode(module: &SrkModule) -> Result<Vec<u8>, WireError> {
    let mut out = Vec::new();
    let func_count = u32::try_from(module.funcs.len()).map_err(|_| WireError::CountOverflow)?;
    let func_table_len =
        u32::try_from(module.func_table.len()).map_err(|_| WireError::CountOverflow)?;
    let data_slab_len =
        u32::try_from(module.data_slab.len()).map_err(|_| WireError::CountOverflow)?;
    let symbol_count = u32::try_from(module.symbols.len()).map_err(|_| WireError::CountOverflow)?;
    let host_import_count =
        u32::try_from(module.host_imports.len()).map_err(|_| WireError::CountOverflow)?;

    if module.data_slab_align == 0 || !module.data_slab_align.is_power_of_two() {
        return Err(WireError::BadAlignment(module.data_slab_align));
    }

    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&module.flags.to_le_bytes());
    out.extend_from_slice(&func_count.to_le_bytes());
    out.extend_from_slice(&func_table_len.to_le_bytes());
    out.extend_from_slice(&data_slab_len.to_le_bytes());
    out.extend_from_slice(&module.data_slab_align.to_le_bytes());
    out.extend_from_slice(&symbol_count.to_le_bytes());
    out.extend_from_slice(&host_import_count.to_le_bytes());

    out.extend_from_slice(&module.data_slab);

    for &fn_idx in &module.func_table {
        out.extend_from_slice(&fn_idx.to_le_bytes());
    }

    for imp in &module.host_imports {
        let name_len = u16::try_from(imp.name.len()).map_err(|_| WireError::CountOverflow)?;
        out.extend_from_slice(&imp.host_id.to_le_bytes());
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(imp.name.as_bytes());
    }

    for sym in &module.symbols {
        let name_len = u16::try_from(sym.name.len()).map_err(|_| WireError::CountOverflow)?;
        out.push(sym.kind as u8);
        out.push(sym.flags);
        out.extend_from_slice(&name_len.to_le_bytes());
        out.extend_from_slice(&sym.target_idx.to_le_bytes());
        out.extend_from_slice(sym.name.as_bytes());
    }

    for f in &module.funcs {
        let inst_count = u32::try_from(f.insts.len()).map_err(|_| WireError::CountOverflow)?;
        let block_count = u32::try_from(f.blocks.len()).map_err(|_| WireError::CountOverflow)?;
        let const_u64_count =
            u32::try_from(f.const_u64.len()).map_err(|_| WireError::CountOverflow)?;
        let const_v128_count =
            u32::try_from(f.const_v128.len()).map_err(|_| WireError::CountOverflow)?;
        let arg_pool_count =
            u32::try_from(f.arg_pool.len()).map_err(|_| WireError::CountOverflow)?;
        let call_span_count =
            u32::try_from(f.call_spans.len()).map_err(|_| WireError::CountOverflow)?;
        let edge_span_count =
            u32::try_from(f.edge_spans.len()).map_err(|_| WireError::CountOverflow)?;
        let br_table_count =
            u32::try_from(f.br_tables.len()).map_err(|_| WireError::CountOverflow)?;
        let br_target_count =
            u32::try_from(f.br_targets.len()).map_err(|_| WireError::CountOverflow)?;
        let value_fact_count =
            u32::try_from(f.value_facts.len()).map_err(|_| WireError::CountOverflow)?;

        out.extend_from_slice(&f.id.to_le_bytes());
        out.extend_from_slice(&f.param_count.to_le_bytes());
        out.extend_from_slice(&f.local_count.to_le_bytes());
        out.push(f.result_type as u8);
        out.extend_from_slice(&[0u8; 3]);
        out.extend_from_slice(&inst_count.to_le_bytes());
        out.extend_from_slice(&block_count.to_le_bytes());
        out.extend_from_slice(&const_u64_count.to_le_bytes());
        out.extend_from_slice(&const_v128_count.to_le_bytes());
        out.extend_from_slice(&arg_pool_count.to_le_bytes());
        out.extend_from_slice(&call_span_count.to_le_bytes());
        out.extend_from_slice(&edge_span_count.to_le_bytes());
        out.extend_from_slice(&br_table_count.to_le_bytes());
        out.extend_from_slice(&br_target_count.to_le_bytes());
        out.extend_from_slice(&value_fact_count.to_le_bytes());

        for inst in &f.insts {
            out.extend_from_slice(&inst.op.to_le_bytes());
            out.push(inst.ty as u8);
            out.push(inst.flags.0);
            out.extend_from_slice(&inst.arg0.to_le_bytes());
            out.extend_from_slice(&inst.arg1.to_le_bytes());
            out.extend_from_slice(&inst.aux.to_le_bytes());
        }
        for blk in &f.blocks {
            out.extend_from_slice(&blk.first_inst.to_le_bytes());
            out.extend_from_slice(&blk.inst_count.to_le_bytes());
            out.extend_from_slice(&blk.param_start.to_le_bytes());
            out.extend_from_slice(&blk.param_count.to_le_bytes());
            out.extend_from_slice(&blk.succ_count.to_le_bytes());
            out.extend_from_slice(&blk.succ0.to_le_bytes());
            out.extend_from_slice(&blk.succ1.to_le_bytes());
        }
        for &v in &f.const_u64 {
            out.extend_from_slice(&v.to_le_bytes());
        }
        for &[lo, hi] in &f.const_v128 {
            out.extend_from_slice(&lo.to_le_bytes());
            out.extend_from_slice(&hi.to_le_bytes());
        }
        for &v in &f.arg_pool {
            out.extend_from_slice(&v.to_le_bytes());
        }
        for sp in &f.call_spans {
            out.extend_from_slice(&sp.start.to_le_bytes());
            out.extend_from_slice(&sp.count.to_le_bytes());
            out.extend_from_slice(&sp.target_id.to_le_bytes());
        }
        for sp in &f.edge_spans {
            out.extend_from_slice(&sp.start.to_le_bytes());
            out.extend_from_slice(&sp.count.to_le_bytes());
            out.extend_from_slice(&sp.target_block.to_le_bytes());
        }
        for tb in &f.br_tables {
            out.extend_from_slice(&tb.start.to_le_bytes());
            out.extend_from_slice(&tb.count.to_le_bytes());
            out.extend_from_slice(&tb.default_target.to_le_bytes());
        }
        for &t in &f.br_targets {
            out.extend_from_slice(&t.to_le_bytes());
        }
        for vf in &f.value_facts {
            out.extend_from_slice(&vf.val_id.to_le_bytes());
            out.push(vf.flags.0);
            out.extend_from_slice(&[0u8; 3]);
            out.extend_from_slice(&vf.min_i64.to_le_bytes());
            out.extend_from_slice(&vf.max_i64.to_le_bytes());
        }
    }

    Ok(out)
}

struct Reader<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], WireError> {
        let end = self.pos.checked_add(n).ok_or(WireError::UnexpectedEof)?;
        if end > self.bytes.len() {
            return Err(WireError::UnexpectedEof);
        }
        let s = &self.bytes[self.pos..end];
        self.pos = end;
        Ok(s)
    }

    fn read_u8(&mut self) -> Result<u8, WireError> {
        Ok(self.take(1)?[0])
    }

    fn read_u16(&mut self) -> Result<u16, WireError> {
        let s = self.take(2)?;
        Ok(u16::from_le_bytes([s[0], s[1]]))
    }

    fn read_u32(&mut self) -> Result<u32, WireError> {
        let s = self.take(4)?;
        Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
    }

    fn read_u64(&mut self) -> Result<u64, WireError> {
        let s = self.take(8)?;
        Ok(u64::from_le_bytes([
            s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
        ]))
    }

    fn read_i64(&mut self) -> Result<i64, WireError> {
        let s = self.take(8)?;
        Ok(i64::from_le_bytes([
            s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
        ]))
    }

    fn read_string(&mut self, len: usize) -> Result<String, WireError> {
        let s = self.take(len)?;
        std::str::from_utf8(s)
            .map(str::to_owned)
            .map_err(|_| WireError::InvalidUtf8)
    }
}

pub fn decode(bytes: &[u8]) -> Result<SrkModule, WireError> {
    let mut r = Reader { bytes, pos: 0 };
    if r.take(4)? != MAGIC {
        return Err(WireError::BadMagic);
    }
    let version = r.read_u16()?;
    if version != VERSION {
        return Err(WireError::UnsupportedVersion(version));
    }
    let flags = r.read_u16()?;
    let func_count = r.read_u32()?;
    let func_table_len = r.read_u32()?;
    let data_slab_len = r.read_u32()?;
    let data_slab_align = r.read_u32()?;
    let symbol_count = r.read_u32()?;
    let host_import_count = r.read_u32()?;

    if data_slab_align == 0 || !data_slab_align.is_power_of_two() {
        return Err(WireError::BadAlignment(data_slab_align));
    }

    let data_slab = r.take(data_slab_len as usize)?.to_vec();

    let mut func_table = Vec::with_capacity(func_table_len as usize);
    for slot in 0..func_table_len as usize {
        let fn_idx = r.read_u32()?;
        if fn_idx >= func_count {
            return Err(WireError::InvalidFuncTableIndex {
                slot,
                fn_idx,
                func_count,
            });
        }
        func_table.push(fn_idx);
    }

    let mut host_imports = Vec::with_capacity(host_import_count as usize);
    for _ in 0..host_import_count {
        let host_id = r.read_u16()?;
        let name_len = r.read_u16()? as usize;
        let name = r.read_string(name_len)?;
        host_imports.push(HostImport { host_id, name });
    }

    let mut symbols = Vec::with_capacity(symbol_count as usize);
    for _ in 0..symbol_count {
        let kind = SymbolKind::from_u8(r.read_u8()?)?;
        let sym_flags = r.read_u8()?;
        let name_len = r.read_u16()? as usize;
        let target_idx = r.read_u32()?;
        let name = r.read_string(name_len)?;
        symbols.push(Symbol {
            kind,
            flags: sym_flags,
            target_idx,
            name,
        });
    }

    let mut funcs = Vec::with_capacity(func_count as usize);
    for _ in 0..func_count {
        let id = r.read_u32()?;
        let param_count = r.read_u16()?;
        let local_count = r.read_u16()?;
        let result_type = SrkType::from_u8(r.read_u8()?)?;
        let _pad = r.take(3)?;

        let inst_count = r.read_u32()? as usize;
        let block_count = r.read_u32()? as usize;
        let const_u64_count = r.read_u32()? as usize;
        let const_v128_count = r.read_u32()? as usize;
        let arg_pool_count = r.read_u32()? as usize;
        let call_span_count = r.read_u32()? as usize;
        let edge_span_count = r.read_u32()? as usize;
        let br_table_count = r.read_u32()? as usize;
        let br_target_count = r.read_u32()? as usize;
        let value_fact_count = r.read_u32()? as usize;

        let mut f = SrkFunc::new(id, param_count, result_type);
        f.local_count = local_count;

        for _ in 0..inst_count {
            let op = r.read_u16()?;
            let ty = SrkType::from_u8(r.read_u8()?)?;
            let iflags = InstFlags(r.read_u8()?);
            let arg0 = r.read_u32()?;
            let arg1 = r.read_u32()?;
            let aux = r.read_u32()?;
            f.insts.push(SrkInst {
                op,
                ty,
                flags: iflags,
                arg0,
                arg1,
                aux,
            });
        }
        for _ in 0..block_count {
            f.blocks.push(SrkBlock {
                first_inst: r.read_u32()?,
                inst_count: r.read_u32()?,
                param_start: r.read_u32()?,
                param_count: r.read_u16()?,
                succ_count: r.read_u16()?,
                succ0: r.read_u32()?,
                succ1: r.read_u32()?,
            });
        }
        for _ in 0..const_u64_count {
            f.const_u64.push(r.read_u64()?);
        }
        for _ in 0..const_v128_count {
            f.const_v128.push([r.read_u64()?, r.read_u64()?]);
        }
        for _ in 0..arg_pool_count {
            f.arg_pool.push(r.read_u32()?);
        }
        for _ in 0..call_span_count {
            f.call_spans.push(CallArgsSpan {
                start: r.read_u32()?,
                count: r.read_u16()?,
                target_id: r.read_u16()?,
            });
        }
        for _ in 0..edge_span_count {
            f.edge_spans.push(EdgeArgsSpan {
                start: r.read_u32()?,
                count: r.read_u16()?,
                target_block: r.read_u16()?,
            });
        }
        for _ in 0..br_table_count {
            f.br_tables.push(BrTableSpan {
                start: r.read_u32()?,
                count: r.read_u32()?,
                default_target: r.read_u32()?,
            });
        }
        for _ in 0..br_target_count {
            f.br_targets.push(r.read_u32()?);
        }
        for _ in 0..value_fact_count {
            let val_id = r.read_u32()?;
            let fflags = ValueFactFlags(r.read_u8()?);
            let _pad = r.take(3)?;
            let min_i64 = r.read_i64()?;
            let max_i64 = r.read_i64()?;
            f.value_facts.push(ValueFact {
                val_id,
                flags: fflags,
                min_i64,
                max_i64,
            });
        }
        f.sort_facts();
        funcs.push(f);
    }

    if r.pos != bytes.len() {
        return Err(WireError::TrailingBytes(bytes.len() - r.pos));
    }

    Ok(SrkModule {
        flags,
        data_slab_align,
        data_slab,
        func_table,
        host_imports,
        symbols,
        funcs,
    })
}

/// Merges multiple `SrkModule`s into a single relocation-free module by
/// concatenating data slabs, rebasing `func_table` indices, `func.id`s,
/// `call_spans.target_id`s, and symbol targets.
pub fn merge_modules(modules: &[SrkModule]) -> Result<SrkModule, WireError> {
    let mut merged = SrkModule::default();
    let mut max_align = 8u32;

    for m in modules {
        if m.data_slab_align > max_align {
            max_align = m.data_slab_align;
        }
        let align_usize = m.data_slab_align.max(1) as usize;
        let rem = merged.data_slab.len() % align_usize;
        if rem != 0 {
            merged.data_slab.resize(merged.data_slab.len() + (align_usize - rem), 0);
        }
        let data_base = u32::try_from(merged.data_slab.len()).map_err(|_| WireError::CountOverflow)?;
        let fn_base = u32::try_from(merged.funcs.len()).map_err(|_| WireError::CountOverflow)?;
        let fn_base_u16 = u16::try_from(fn_base).map_err(|_| WireError::CountOverflow)?;

        merged.data_slab.extend_from_slice(&m.data_slab);

        for &fn_idx in &m.func_table {
            merged.func_table.push(
                fn_idx.checked_add(fn_base).ok_or(WireError::CountOverflow)?,
            );
        }

        for imp in &m.host_imports {
            if !merged.host_imports.iter().any(|e| e.host_id == imp.host_id && e.name == imp.name) {
                merged.host_imports.push(imp.clone());
            }
        }

        for f in &m.funcs {
            let mut rebased = f.clone();
            rebased.id = rebased.id.checked_add(fn_base).ok_or(WireError::CountOverflow)?;
            for sp in &mut rebased.call_spans {
                sp.target_id = sp
                    .target_id
                    .checked_add(fn_base_u16)
                    .ok_or(WireError::CountOverflow)?;
            }
            merged.funcs.push(rebased);
        }

        for sym in &m.symbols {
            let target_idx = match sym.kind {
                SymbolKind::FnDef | SymbolKind::FnExport | SymbolKind::FnImport => {
                    sym.target_idx.checked_add(fn_base).ok_or(WireError::CountOverflow)?
                }
                SymbolKind::DataDef | SymbolKind::DataExport | SymbolKind::DataImport => {
                    sym.target_idx.checked_add(data_base).ok_or(WireError::CountOverflow)?
                }
            };
            merged.symbols.push(Symbol {
                kind: sym.kind,
                flags: sym.flags,
                target_idx,
                name: sym.name.clone(),
            });
        }
    }

    merged.data_slab_align = max_align;
    Ok(merged)
}

/// Removes `FnDef` functions that are not reachable from any `FnExport` symbol
/// or `func_table` entry, remapping `func.id`, `call_spans.target_id`,
/// `func_table`, and `symbols`.
pub fn dead_strip_unreachable(module: &SrkModule) -> SrkModule {
    use std::collections::VecDeque;

    let n = module.funcs.len();
    let mut reachable = vec![false; n];
    let mut queue = VecDeque::new();

    for sym in &module.symbols {
        if sym.kind == SymbolKind::FnExport {
            let idx = sym.target_idx as usize;
            if idx < n && !reachable[idx] {
                reachable[idx] = true;
                queue.push_back(idx);
            }
        }
    }
    for &ft_idx in &module.func_table {
        let idx = ft_idx as usize;
        if idx < n && !reachable[idx] {
            reachable[idx] = true;
            queue.push_back(idx);
        }
    }

    while let Some(cur) = queue.pop_front() {
        let f = &module.funcs[cur];
        for inst in &f.insts {
            if inst.op == Opcode::Call as u16 {
                if let Some(sp) = f.call_spans.get(inst.aux as usize) {
                    let callee = sp.target_id as usize;
                    if callee < n && !reachable[callee] {
                        reachable[callee] = true;
                        queue.push_back(callee);
                    }
                }
            }
        }
    }

    let mut remap = vec![u32::MAX; n];
    let mut new_funcs = Vec::new();
    for (old_idx, f) in module.funcs.iter().enumerate() {
        if reachable[old_idx] {
            let new_idx = u32::try_from(new_funcs.len()).expect("func count exceeds u32");
            remap[old_idx] = new_idx;
            let mut copy = f.clone();
            copy.id = new_idx;
            new_funcs.push(copy);
        }
    }
    for f in &mut new_funcs {
        for inst in &f.insts {
            if inst.op == Opcode::Call as u16 {
                if let Some(sp) = f.call_spans.get_mut(inst.aux as usize) {
                    let old = sp.target_id as usize;
                    if old < n && remap[old] != u32::MAX {
                        sp.target_id = remap[old] as u16;
                    }
                }
            }
        }
    }

    let new_func_table: Vec<u32> = module
        .func_table
        .iter()
        .filter_map(|&old| {
            let r = *remap.get(old as usize)?;
            (r != u32::MAX).then_some(r)
        })
        .collect();

    let new_symbols: Vec<Symbol> = module
        .symbols
        .iter()
        .filter_map(|sym| match sym.kind {
            SymbolKind::FnDef | SymbolKind::FnExport => {
                let r = *remap.get(sym.target_idx as usize)?;
                (r != u32::MAX).then(|| Symbol {
                    kind: sym.kind,
                    flags: sym.flags,
                    target_idx: r,
                    name: sym.name.clone(),
                })
            }
            _ => Some(sym.clone()),
        })
        .collect();

    SrkModule {
        flags: module.flags,
        data_slab_align: module.data_slab_align,
        data_slab: module.data_slab.clone(),
        func_table: new_func_table,
        host_imports: module.host_imports.clone(),
        symbols: new_symbols,
        funcs: new_funcs,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_srkw_module() {
        let mut module = SrkModule::default();
        module.data_slab = b"hello\0\0\0".to_vec();
        module.func_table.push(0);
        module.host_imports.push(HostImport {
            host_id: 7,
            name: "env.write".to_owned(),
        });
        module.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 0,
            name: "add_one".to_owned(),
        });

        let mut f = SrkFunc::new(0, 1, SrkType::I32);
        f.blocks.push(SrkBlock {
            first_inst: 0,
            inst_count: 4,
            param_start: 0,
            param_count: 1,
            succ_count: 0,
            succ0: 0,
            succ1: 0,
        });
        let p0 = f.emit_inst(0, SrkInst::new(Opcode::BlockParam, SrkType::I32, InstFlags(0), 0, 0, 0));
        let one = f.emit_inst(0, SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 1));
        let sum = f.emit_inst(
            0,
            SrkInst::new(Opcode::Add, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), p0, one, 0),
        );
        f.emit_inst(
            0,
            SrkInst::new(
                Opcode::Ret,
                SrkType::Void,
                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                sum,
                0,
                0,
            ),
        );
        f.set_fact_flags(p0, ValueFactFlags::NON_NEGATIVE);
        f.set_fact_range(p0, 0, 100);
        module.funcs.push(f);

        let encoded = encode(&module).expect("encode");
        assert_eq!(&encoded[0..4], &MAGIC);
        let decoded = decode(&encoded).expect("decode");
        assert_eq!(decoded, module);
    }

    #[test]
    fn rejects_bad_magic_and_alignment() {
        assert_eq!(decode(b"NOPE"), Err(WireError::BadMagic));
        let mut bad = [0u8; 32];
        bad[0..4].copy_from_slice(&MAGIC);
        bad[4..6].copy_from_slice(&VERSION.to_le_bytes());
        bad[20..24].copy_from_slice(&3u32.to_le_bytes());
        assert_eq!(decode(&bad), Err(WireError::BadAlignment(3)));
    }

    #[test]
    fn merges_multiple_modules_with_rebased_offsets() {
        let mut a = SrkModule::default();
        a.data_slab = b"abcd".to_vec();
        a.func_table.push(0);
        a.funcs.push(SrkFunc::new(0, 0, SrkType::Void));
        a.symbols.push(Symbol {
            kind: SymbolKind::DataDef,
            flags: 0,
            target_idx: 0,
            name: "s_a".to_owned(),
        });
        a.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 0,
            name: "f_a".to_owned(),
        });

        let mut b = SrkModule::default();
        b.data_slab_align = 8;
        b.data_slab = b"WXYZ".to_vec();
        b.func_table.push(0);
        let mut fb = SrkFunc::new(0, 0, SrkType::Void);
        fb.call_spans.push(CallArgsSpan {
            start: 0,
            count: 0,
            target_id: 0,
        });
        b.funcs.push(fb);
        b.symbols.push(Symbol {
            kind: SymbolKind::DataDef,
            flags: 0,
            target_idx: 0,
            name: "s_b".to_owned(),
        });
        b.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 0,
            name: "f_b".to_owned(),
        });

        let merged = merge_modules(&[a, b]).expect("merge");
        assert_eq!(merged.funcs.len(), 2);
        assert_eq!(merged.func_table, vec![0, 1]);
        assert_eq!(merged.funcs[1].id, 1);
        assert_eq!(merged.funcs[1].call_spans[0].target_id, 1);
        // "abcd" padded to 8-byte alignment for module b -> "WXYZ" at offset 8
        assert_eq!(&merged.data_slab[0..4], b"abcd");
        assert_eq!(&merged.data_slab[8..12], b"WXYZ");
        let sb = merged.symbols.iter().find(|s| s.name == "s_b").unwrap();
        assert_eq!(sb.target_idx, 8);
        let fb_sym = merged.symbols.iter().find(|s| s.name == "f_b").unwrap();
        assert_eq!(fb_sym.target_idx, 1);
    }

    #[test]
    fn dead_strips_unreachable_fn_defs() {
        let mut m = SrkModule::default();
        // fn 0: dead helper
        m.funcs.push(SrkFunc::new(0, 0, SrkType::Void));
        m.symbols.push(Symbol {
            kind: SymbolKind::FnDef,
            flags: 0,
            target_idx: 0,
            name: "dead".to_owned(),
        });
        // fn 1: live helper called by entry
        m.funcs.push(SrkFunc::new(1, 0, SrkType::Void));
        m.symbols.push(Symbol {
            kind: SymbolKind::FnDef,
            flags: 0,
            target_idx: 1,
            name: "live_helper".to_owned(),
        });
        // fn 2: exported entry calling fn 1
        let mut entry = SrkFunc::new(2, 0, SrkType::Void);
        entry.blocks.push(SrkBlock::default());
        entry.call_spans.push(CallArgsSpan {
            start: 0,
            count: 0,
            target_id: 1,
        });
        entry.emit_inst(
            0,
            SrkInst::new(Opcode::Call, SrkType::Void, InstFlags(InstFlags::IS_SAFEPOINT), 0, 0, 0),
        );
        m.funcs.push(entry);
        m.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 2,
            name: "entry".to_owned(),
        });

        let stripped = dead_strip_unreachable(&m);
        assert_eq!(stripped.funcs.len(), 2);
        assert!(stripped.symbols.iter().all(|s| s.name != "dead"));
        let entry_sym = stripped.symbols.iter().find(|s| s.name == "entry").unwrap();
        let helper_sym = stripped.symbols.iter().find(|s| s.name == "live_helper").unwrap();
        assert_eq!(stripped.funcs[entry_sym.target_idx as usize].call_spans[0].target_id, helper_sym.target_idx as u16);
    }
}
