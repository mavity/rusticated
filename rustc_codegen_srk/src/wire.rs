//! Little-endian binary wire format (`SRKW` v3) matching
//! `mohabbat/hourglass/srk/wire.zig` byte-for-byte.

/// Four-byte file magic identifying an SRK wire module.
pub const MAGIC: [u8; 4] = *b"SRKW";

/// Wire format version number.
pub const VERSION: u16 = 4;
const V3_VERSION: u16 = 3;
const PREVIOUS_VERSION: u16 = 2;
const LEGACY_VERSION: u16 = 1;

/// Sentinel indicating no explicit entry function is set in the module header.
pub const NO_ENTRY: u32 = u32::MAX;

/// Module flag indicating the data slab lives at offset 0 of linear memory.
pub const FLAG_DATA_SLAB_IN_LINEAR_MEM: u16 = 1 << 0;

/// Module flag indicating an unboxed, host-native flat-PIC module (PAL / bare-metal).
pub const FLAG_HOST_NATIVE_PIC: u16 = 1 << 1;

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

    HostLoad = 208,
    HostLoad8S = 209,
    HostLoad8U = 210,
    HostLoad16S = 211,
    HostLoad16U = 212,
    HostLoad32S = 213,
    HostLoad32U = 214,
    HostStore = 215,
    HostStore8 = 216,
    HostStore16 = 217,
    HostStore32 = 218,
    HostAtomicRmw = 219,
    HostAtomicCmpxchg = 220,
    BlobOrigin = 221,
    BlobDataAddr = 222,
    HostSyscall = 223,
    HostBarrier = 224,
    HostStackAddr = 225,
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

/// Symbol flag indicating weak / linkonce-ODR deduplication during module merge.
pub const SYM_FLAG_WEAK: u8 = 1 << 0;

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

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LinkFixupSource {
    DataSlab = 0,
    FunctionConstU64 = 1,
}

impl LinkFixupSource {
    fn from_u8(v: u8) -> Result<Self, WireError> {
        match v {
            0 => Ok(Self::DataSlab),
            1 => Ok(Self::FunctionConstU64),
            _ => Err(WireError::InvalidFixupSource(v)),
        }
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkFixupTarget {
    SlabOffset = 0,
    DataSymbol = 1,
    FuncTableSlot = 2,
}

impl LinkFixupTarget {
    fn from_u8(v: u8) -> Result<Self, WireError> {
        match v {
            0 => Ok(Self::SlabOffset),
            1 => Ok(Self::DataSymbol),
            2 => Ok(Self::FuncTableSlot),
            _ => Err(WireError::InvalidFixupTarget(v)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkFixup {
    pub source: LinkFixupSource,
    pub source_func_id: u32,
    pub source_idx: u32,
    pub width: u8,
    pub target: LinkFixupTarget,
    /// Slab-relative offset, a symbol index, or a function-table slot.
    pub target_idx: u32,
    pub addend: i64,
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
    pub entry_func_id: u32,
    pub data_slab_base_offset: u32,
    pub data_slab: Vec<u8>,
    pub func_table: Vec<u32>,
    pub host_imports: Vec<HostImport>,
    pub symbols: Vec<Symbol>,
    pub link_fixups: Vec<LinkFixup>,
    pub funcs: Vec<SrkFunc>,
}

impl Default for SrkModule {
    fn default() -> Self {
        Self {
            flags: FLAG_DATA_SLAB_IN_LINEAR_MEM,
            data_slab_align: 8,
            entry_func_id: NO_ENTRY,
            data_slab_base_offset: 0,
            data_slab: Vec::new(),
            func_table: Vec::new(),
            host_imports: Vec::new(),
            symbols: Vec::new(),
            link_fixups: Vec::new(),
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
    InvalidFixupSource(u8),
    InvalidFixupTarget(u8),
    InvalidSlabFixup,
    UnresolvedSymbol {
        kind: SymbolKind,
        name: String,
    },
    DuplicateExport {
        kind: SymbolKind,
        name: String,
    },
    InvalidFuncTableIndex {
        slot: usize,
        fn_idx: u32,
        func_count: u32,
    },
    InvalidFunctionReference(u32),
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
    let fixup_count =
        u32::try_from(module.link_fixups.len()).map_err(|_| WireError::CountOverflow)?;

    if module.data_slab_align == 0 || !module.data_slab_align.is_power_of_two() {
        return Err(WireError::BadAlignment(module.data_slab_align));
    }
    validate_link_fixups(module)?;

    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&module.flags.to_le_bytes());
    out.extend_from_slice(&func_count.to_le_bytes());
    out.extend_from_slice(&func_table_len.to_le_bytes());
    out.extend_from_slice(&data_slab_len.to_le_bytes());
    out.extend_from_slice(&module.data_slab_align.to_le_bytes());
    out.extend_from_slice(&symbol_count.to_le_bytes());
    out.extend_from_slice(&host_import_count.to_le_bytes());
    out.extend_from_slice(&fixup_count.to_le_bytes());
    out.extend_from_slice(&module.entry_func_id.to_le_bytes());
    out.extend_from_slice(&module.data_slab_base_offset.to_le_bytes());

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

    for fixup in &module.link_fixups {
        out.push(fixup.source as u8);
        out.push(fixup.width);
        out.push(fixup.target as u8);
        out.push(0);
        out.extend_from_slice(&fixup.source_func_id.to_le_bytes());
        out.extend_from_slice(&fixup.source_idx.to_le_bytes());
        out.extend_from_slice(&fixup.target_idx.to_le_bytes());
        out.extend_from_slice(&fixup.addend.to_le_bytes());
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
    if version != VERSION
        && version != V3_VERSION
        && version != PREVIOUS_VERSION
        && version != LEGACY_VERSION
    {
        return Err(WireError::UnsupportedVersion(version));
    }
    let flags = r.read_u16()?;
    let func_count = r.read_u32()?;
    let func_table_len = r.read_u32()?;
    let data_slab_len = r.read_u32()?;
    let data_slab_align = r.read_u32()?;
    let symbol_count = r.read_u32()?;
    let host_import_count = r.read_u32()?;
    let fixup_count = if version >= PREVIOUS_VERSION {
        r.read_u32()?
    } else {
        0
    };
    let (entry_func_id, data_slab_base_offset) = if version >= VERSION {
        (r.read_u32()?, r.read_u32()?)
    } else {
        (NO_ENTRY, 0)
    };

    if data_slab_align == 0 || !data_slab_align.is_power_of_two() {
        return Err(WireError::BadAlignment(data_slab_align));
    }

    let data_slab = r.take(data_slab_len as usize)?.to_vec();

    let mut func_table = Vec::with_capacity(func_table_len as usize);
    for _ in 0..func_table_len {
        let fn_idx = r.read_u32()?;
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

    let mut link_fixups = Vec::with_capacity(fixup_count as usize);
    for _ in 0..fixup_count {
        let fixup = if version >= V3_VERSION {
            let source = LinkFixupSource::from_u8(r.read_u8()?)?;
            let width = r.read_u8()?;
            let target = LinkFixupTarget::from_u8(r.read_u8()?)?;
            let _reserved = r.read_u8()?;
            LinkFixup {
                source,
                width,
                target,
                source_func_id: r.read_u32()?,
                source_idx: r.read_u32()?,
                target_idx: r.read_u32()?,
                addend: r.read_i64()?,
            }
        } else {
            let source_idx = r.read_u32()?;
            let width = r.read_u8()?;
            let target_raw = r.read_u8()?;
            if target_raw > LinkFixupTarget::DataSymbol as u8 {
                return Err(WireError::InvalidFixupTarget(target_raw));
            }
            let target = LinkFixupTarget::from_u8(target_raw)?;
            let _reserved = r.take(2)?;
            let target_idx = r.read_u32()?;
            let s = r.take(4)?;
            let addend = i32::from_le_bytes([s[0], s[1], s[2], s[3]]);
            LinkFixup {
                source: LinkFixupSource::DataSlab,
                source_func_id: 0,
                source_idx,
                width,
                target,
                target_idx,
                addend: addend as i64,
            }
        };
        link_fixups.push(fixup);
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

    let is_function_ref = |id: u32| {
        funcs.iter().any(|f| f.id == id)
            || symbols
                .iter()
                .any(|sym| sym.kind == SymbolKind::FnImport && sym.target_idx == id)
    };
    for (slot, &fn_idx) in func_table.iter().enumerate() {
        if !is_function_ref(fn_idx) {
            return Err(WireError::InvalidFuncTableIndex {
                slot,
                fn_idx,
                func_count,
            });
        }
    }
    for func in &funcs {
        for inst in &func.insts {
            if inst.op == Opcode::FuncAddr as u16 && inst.aux as usize >= func_table.len() {
                return Err(WireError::InvalidFuncTableIndex {
                    slot: inst.aux as usize,
                    fn_idx: u32::MAX,
                    func_count,
                });
            }
            if inst.op == Opcode::Call as u16 {
                let Some(span) = func.call_spans.get(inst.aux as usize) else {
                    return Err(WireError::InvalidFunctionReference(inst.aux));
                };
                if !is_function_ref(span.target_id as u32) {
                    return Err(WireError::InvalidFunctionReference(span.target_id as u32));
                }
            }
        }
    }

    if r.pos != bytes.len() {
        return Err(WireError::TrailingBytes(bytes.len() - r.pos));
    }

    let module = SrkModule {
        flags,
        data_slab_align,
        entry_func_id,
        data_slab_base_offset,
        data_slab,
        func_table,
        host_imports,
        symbols,
        link_fixups,
        funcs,
    };
    validate_link_fixups(&module)?;
    Ok(module)
}

fn validate_link_fixups(module: &SrkModule) -> Result<(), WireError> {
    let mut sources = std::collections::HashSet::new();
    let mut slab_source_ranges = Vec::new();
    for fixup in &module.link_fixups {
        let valid_source = match fixup.source {
            LinkFixupSource::DataSlab => {
                if fixup.source_func_id != 0 || !matches!(fixup.width, 4 | 8) {
                    false
                } else {
                    let end = (fixup.source_idx as usize)
                        .checked_add(fixup.width as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    if slab_source_ranges.iter().any(|&(start, prior_end)| {
                        (fixup.source_idx as usize) < prior_end && start < end
                    }) {
                        return Err(WireError::InvalidSlabFixup);
                    }
                    slab_source_ranges.push((fixup.source_idx as usize, end));
                    end <= module.data_slab.len()
                }
            }
            LinkFixupSource::FunctionConstU64 => {
                let Some(func) = module.funcs.iter().find(|f| f.id == fixup.source_func_id) else {
                    return Err(WireError::InvalidSlabFixup);
                };
                fixup.width == 8 && (fixup.source_idx as usize) < func.const_u64.len()
            }
        };
        if !valid_source || !sources.insert((fixup.source, fixup.source_func_id, fixup.source_idx))
        {
            return Err(WireError::InvalidSlabFixup);
        }

        match fixup.target {
            LinkFixupTarget::SlabOffset => {
                let resolved = (fixup.target_idx as i64)
                    .checked_add(fixup.addend)
                    .filter(|value| *value >= 0 && *value <= module.data_slab.len() as i64);
                if fixup.target_idx as usize > module.data_slab.len() || resolved.is_none() {
                    return Err(WireError::InvalidSlabFixup);
                }
            }
            LinkFixupTarget::DataSymbol => {
                let Some(symbol) = module.symbols.get(fixup.target_idx as usize) else {
                    return Err(WireError::InvalidSlabFixup);
                };
                if !matches!(
                    symbol.kind,
                    SymbolKind::DataDef | SymbolKind::DataExport | SymbolKind::DataImport
                ) {
                    return Err(WireError::InvalidSlabFixup);
                }
                if matches!(symbol.kind, SymbolKind::DataDef | SymbolKind::DataExport) {
                    let resolved = (symbol.target_idx as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= 0 && *value <= module.data_slab.len() as i64);
                    if symbol.target_idx as usize > module.data_slab.len() || resolved.is_none() {
                        return Err(WireError::InvalidSlabFixup);
                    }
                }
            }
            LinkFixupTarget::FuncTableSlot => {
                let resolved = (fixup.target_idx as i64)
                    .checked_add(fixup.addend)
                    .filter(|value| *value >= 0 && *value < module.func_table.len() as i64);
                if fixup.target_idx as usize >= module.func_table.len() || resolved.is_none() {
                    return Err(WireError::InvalidSlabFixup);
                }
            }
        }
    }
    Ok(())
}

fn canonical_link_name(name: &str) -> &str {
    if name.starts_with("_RNvCs") {
        if let Some(idx) = name.find("_7___rustc") {
            return &name[idx..];
        }
    }
    name
}

/// Merges multiple `SrkModule`s into a single relocation-free module by
/// concatenating data slabs, rebasing `func_table` indices, `func.id`s,
/// `call_spans.target_id`s, and symbol targets.
pub fn merge_modules(modules: &[SrkModule]) -> Result<SrkModule, WireError> {
    use std::collections::HashMap;

    let mut fn_bases = Vec::with_capacity(modules.len());
    let mut func_table_bases = Vec::with_capacity(modules.len());
    let mut data_bases = Vec::with_capacity(modules.len());
    let mut total_funcs = 0u32;
    let mut total_func_table = 0u32;
    let mut data_len = 0usize;
    let mut max_align = 8u32;

    for module in modules {
        validate_link_fixups(module)?;
        if module.data_slab_align == 0 || !module.data_slab_align.is_power_of_two() {
            return Err(WireError::BadAlignment(module.data_slab_align));
        }
        max_align = max_align.max(module.data_slab_align);
        let alignment = module.data_slab_align as usize;
        let padding = (alignment - data_len % alignment) % alignment;
        data_len = data_len
            .checked_add(padding)
            .ok_or(WireError::CountOverflow)?;
        data_bases.push(u32::try_from(data_len).map_err(|_| WireError::CountOverflow)?);
        data_len = data_len
            .checked_add(module.data_slab.len())
            .ok_or(WireError::CountOverflow)?;
        u32::try_from(data_len).map_err(|_| WireError::CountOverflow)?;

        fn_bases.push(total_funcs);
        total_funcs = total_funcs
            .checked_add(u32::try_from(module.funcs.len()).map_err(|_| WireError::CountOverflow)?)
            .ok_or(WireError::CountOverflow)?;
        func_table_bases.push(total_func_table);
        total_func_table = total_func_table
            .checked_add(
                u32::try_from(module.func_table.len()).map_err(|_| WireError::CountOverflow)?,
            )
            .ok_or(WireError::CountOverflow)?;
    }

    let mut fn_exports = HashMap::<String, (u32, bool)>::new();
    let mut data_exports = HashMap::<String, (u32, u32, u32)>::new();
    for (module_idx, module) in modules.iter().enumerate() {
        for symbol in &module.symbols {
            match symbol.kind {
                SymbolKind::FnExport => {
                    let local_idx = module
                        .funcs
                        .iter()
                        .position(|func| func.id == symbol.target_idx)
                        .ok_or(WireError::InvalidFunctionReference(symbol.target_idx))?;
                    let target = fn_bases[module_idx]
                        .checked_add(
                            u32::try_from(local_idx).map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    let key = canonical_link_name(&symbol.name).to_owned();
                    let is_weak = (symbol.flags & SYM_FLAG_WEAK) != 0;
                    if let Some(&(prev_target, prev_weak)) = fn_exports.get(&key) {
                        if !prev_weak && !is_weak {
                            return Err(WireError::DuplicateExport {
                                kind: SymbolKind::FnExport,
                                name: symbol.name.clone(),
                            });
                        }
                        if prev_weak && !is_weak {
                            fn_exports.insert(key, (target, false));
                        } else {
                            let _ = prev_target;
                        }
                    } else {
                        fn_exports.insert(key, (target, is_weak));
                    }
                }
                SymbolKind::DataExport => {
                    if symbol.target_idx as usize > module.data_slab.len() {
                        return Err(WireError::InvalidSlabFixup);
                    }
                    let target = data_bases[module_idx]
                        .checked_add(symbol.target_idx)
                        .ok_or(WireError::CountOverflow)?;
                    let end = data_bases[module_idx]
                        .checked_add(
                            u32::try_from(module.data_slab.len())
                                .map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    if data_exports
                        .insert(symbol.name.clone(), (target, data_bases[module_idx], end))
                        .is_some()
                    {
                        return Err(WireError::DuplicateExport {
                            kind: SymbolKind::DataExport,
                            name: symbol.name.clone(),
                        });
                    }
                }
                _ => {}
            }
        }
    }

    let mut merged = SrkModule::default();
    merged.flags = modules.iter().fold(0, |flags, module| flags | module.flags);
    merged.data_slab_align = max_align;
    merged.data_slab.reserve(data_len);
    for (module_idx, module) in modules.iter().enumerate() {
        let data_base = data_bases[module_idx];
        let fn_base = fn_bases[module_idx];
        let func_table_base = func_table_bases[module_idx];
        let mut fn_map = HashMap::<u32, u32>::new();
        for (local_idx, function) in module.funcs.iter().enumerate() {
            let local_idx = u32::try_from(local_idx).map_err(|_| WireError::CountOverflow)?;
            if fn_map
                .insert(
                    function.id,
                    fn_base
                        .checked_add(local_idx)
                        .ok_or(WireError::CountOverflow)?,
                )
                .is_some()
            {
                return Err(WireError::InvalidFunctionReference(function.id));
            }
        }
        for symbol in &module.symbols {
            if symbol.kind == SymbolKind::FnImport {
                let (target, _) =
                    *fn_exports
                        .get(canonical_link_name(&symbol.name))
                        .ok_or_else(|| WireError::UnresolvedSymbol {
                            kind: SymbolKind::FnImport,
                            name: symbol.name.clone(),
                        })?;
                if fn_map.contains_key(&symbol.target_idx) {
                    return Err(WireError::InvalidFunctionReference(symbol.target_idx));
                }
                fn_map.insert(symbol.target_idx, target);
            }
        }

        for &fn_idx in &module.func_table {
            let target = fn_map
                .get(&fn_idx)
                .copied()
                .ok_or(WireError::InvalidFunctionReference(fn_idx))?;
            merged.func_table.push(target);
        }

        for imp in &module.host_imports {
            if !merged
                .host_imports
                .iter()
                .any(|e| e.host_id == imp.host_id && e.name == imp.name)
            {
                merged.host_imports.push(imp.clone());
            }
        }

        for f in &module.funcs {
            let mut rebased = f.clone();
            let new_id = fn_map
                .get(&f.id)
                .copied()
                .ok_or(WireError::InvalidFunctionReference(f.id))?;
            rebased.id = new_id;
            let mut non_direct_call_spans = std::collections::HashSet::new();
            for inst in &mut rebased.insts {
                if inst.op == Opcode::CallHost as u16
                    || inst.op == Opcode::CallIndirect as u16
                    || inst.op == Opcode::HostSyscall as u16
                {
                    non_direct_call_spans.insert(inst.aux as usize);
                } else if inst.op == Opcode::FuncAddr as u16 {
                    if inst.aux as usize >= module.func_table.len() {
                        return Err(WireError::InvalidSlabFixup);
                    }
                    inst.aux = func_table_base
                        .checked_add(inst.aux)
                        .ok_or(WireError::CountOverflow)?;
                }
            }
            for (span_idx, sp) in rebased.call_spans.iter_mut().enumerate() {
                if non_direct_call_spans.contains(&span_idx) {
                    continue;
                }
                let target = fn_map
                    .get(&(sp.target_id as u32))
                    .copied()
                    .ok_or(WireError::InvalidFunctionReference(sp.target_id as u32))?;
                sp.target_id = u16::try_from(target).map_err(|_| WireError::CountOverflow)?;
            }
            merged.funcs.push(rebased);
        }

        if merged.entry_func_id == NO_ENTRY && module.entry_func_id != NO_ENTRY {
            if let Some(&mapped_entry) = fn_map.get(&module.entry_func_id) {
                merged.entry_func_id = mapped_entry;
            }
        }

        for sym in &module.symbols {
            let target_idx = match sym.kind {
                SymbolKind::FnDef | SymbolKind::FnExport => fn_map
                    .get(&sym.target_idx)
                    .copied()
                    .ok_or(WireError::InvalidFunctionReference(sym.target_idx))?,
                SymbolKind::DataDef | SymbolKind::DataExport => sym
                    .target_idx
                    .checked_add(data_base)
                    .ok_or(WireError::CountOverflow)?,
                SymbolKind::FnImport => continue,
                SymbolKind::DataImport => {
                    if !data_exports.contains_key(&sym.name) {
                        return Err(WireError::UnresolvedSymbol {
                            kind: SymbolKind::DataImport,
                            name: sym.name.clone(),
                        });
                    }
                    continue;
                }
            };
            merged.symbols.push(Symbol {
                kind: sym.kind,
                flags: sym.flags,
                target_idx,
                name: sym.name.clone(),
            });
        }

        merged.data_slab.resize(data_base as usize, 0);
        merged.data_slab.extend_from_slice(&module.data_slab);
    }

    for (module_idx, module) in modules.iter().enumerate() {
        let data_base = data_bases[module_idx];
        let func_table_base = func_table_bases[module_idx];
        let fn_base = fn_bases[module_idx];
        for fixup in &module.link_fixups {
            let resolved = match fixup.target {
                LinkFixupTarget::SlabOffset => {
                    let local = (fixup.target_idx as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= 0 && *value <= module.data_slab.len() as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    (data_base as i64)
                        .checked_add(local)
                        .ok_or(WireError::CountOverflow)? as u64
                }
                LinkFixupTarget::DataSymbol => {
                    let symbol = module
                        .symbols
                        .get(fixup.target_idx as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    let (target, owner_start, owner_end) = match symbol.kind {
                        SymbolKind::DataDef | SymbolKind::DataExport => {
                            let target = data_base
                                .checked_add(symbol.target_idx)
                                .ok_or(WireError::CountOverflow)?;
                            let end = data_base
                                .checked_add(
                                    u32::try_from(module.data_slab.len())
                                        .map_err(|_| WireError::CountOverflow)?,
                                )
                                .ok_or(WireError::CountOverflow)?;
                            (target, data_base, end)
                        }
                        SymbolKind::DataImport => {
                            *data_exports.get(&symbol.name).ok_or_else(|| {
                                WireError::UnresolvedSymbol {
                                    kind: SymbolKind::DataImport,
                                    name: symbol.name.clone(),
                                }
                            })?
                        }
                        _ => return Err(WireError::InvalidSlabFixup),
                    };
                    let adjusted = (target as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= owner_start as i64 && *value <= owner_end as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    adjusted as u64
                }
                LinkFixupTarget::FuncTableSlot => {
                    let local = (fixup.target_idx as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= 0 && *value < module.func_table.len() as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    u64::from(
                        func_table_base
                            .checked_add(local as u32)
                            .ok_or(WireError::CountOverflow)?,
                    )
                }
            };

            match fixup.source {
                LinkFixupSource::DataSlab => {
                    let source = (data_base as usize)
                        .checked_add(fixup.source_idx as usize)
                        .ok_or(WireError::CountOverflow)?;
                    match fixup.width {
                        4 => {
                            let value =
                                u32::try_from(resolved).map_err(|_| WireError::InvalidSlabFixup)?;
                            merged.data_slab[source..source + 4]
                                .copy_from_slice(&value.to_le_bytes());
                        }
                        8 => merged.data_slab[source..source + 8]
                            .copy_from_slice(&resolved.to_le_bytes()),
                        _ => return Err(WireError::InvalidSlabFixup),
                    }
                }
                LinkFixupSource::FunctionConstU64 => {
                    let global_id = fn_base
                        .checked_add(
                            u32::try_from(
                                module
                                    .funcs
                                    .iter()
                                    .position(|func| func.id == fixup.source_func_id)
                                    .ok_or(WireError::InvalidSlabFixup)?,
                            )
                            .map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    let func = merged
                        .funcs
                        .get_mut(global_id as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    let value = func
                        .const_u64
                        .get_mut(fixup.source_idx as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    *value = resolved;
                    if (merged.flags & FLAG_HOST_NATIVE_PIC) != 0
                        && matches!(
                            fixup.target,
                            LinkFixupTarget::SlabOffset | LinkFixupTarget::DataSymbol
                        )
                    {
                        let slab_off =
                            u32::try_from(resolved).map_err(|_| WireError::InvalidSlabFixup)?;
                        for inst in &mut func.insts {
                            if inst.op == Opcode::ConstI64 as u16 && inst.aux == fixup.source_idx {
                                inst.op = Opcode::BlobDataAddr as u16;
                                inst.ty = SrkType::RawPtr;
                                inst.aux = slab_off;
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(merged)
}

/// Links dependency `.rlib` modules (`deps`) with the root crate module (`root`),
/// garbage-collecting unreachable functions from upstream libraries (such as
/// `core::ffi::CStr::from_ptr -> strlen`) before strictly rejecting any
/// unresolved import that remains reachable from `root`'s exports or entry.
pub fn link_modules(deps: &[SrkModule], root: &SrkModule) -> Result<SrkModule, WireError> {
    use std::collections::{HashMap, HashSet, VecDeque};

    let mut modules: Vec<&SrkModule> = Vec::with_capacity(deps.len() + 1);
    modules.extend(deps.iter());
    modules.push(root);
    let root_idx = deps.len();

    let mut fn_bases = Vec::with_capacity(modules.len());
    let mut func_table_bases = Vec::with_capacity(modules.len());
    let mut data_bases = Vec::with_capacity(modules.len());
    let mut total_funcs = 0u32;
    let mut total_func_table = 0u32;
    let mut data_len = 0usize;
    let mut max_align = 8u32;

    for module in &modules {
        validate_link_fixups(module)?;
        if module.data_slab_align == 0 || !module.data_slab_align.is_power_of_two() {
            return Err(WireError::BadAlignment(module.data_slab_align));
        }
        max_align = max_align.max(module.data_slab_align);
        let alignment = module.data_slab_align as usize;
        let padding = (alignment - data_len % alignment) % alignment;
        data_len = data_len
            .checked_add(padding)
            .ok_or(WireError::CountOverflow)?;
        data_bases.push(u32::try_from(data_len).map_err(|_| WireError::CountOverflow)?);
        data_len = data_len
            .checked_add(module.data_slab.len())
            .ok_or(WireError::CountOverflow)?;
        u32::try_from(data_len).map_err(|_| WireError::CountOverflow)?;

        fn_bases.push(total_funcs);
        total_funcs = total_funcs
            .checked_add(u32::try_from(module.funcs.len()).map_err(|_| WireError::CountOverflow)?)
            .ok_or(WireError::CountOverflow)?;
        func_table_bases.push(total_func_table);
        total_func_table = total_func_table
            .checked_add(
                u32::try_from(module.func_table.len()).map_err(|_| WireError::CountOverflow)?,
            )
            .ok_or(WireError::CountOverflow)?;
    }

    let mut fn_exports = HashMap::<String, (u32, bool)>::new();
    let mut data_exports = HashMap::<String, (u32, u32, u32)>::new();
    for (module_idx, module) in modules.iter().enumerate() {
        for symbol in &module.symbols {
            match symbol.kind {
                SymbolKind::FnExport => {
                    let local_idx = module
                        .funcs
                        .iter()
                        .position(|func| func.id == symbol.target_idx)
                        .ok_or(WireError::InvalidFunctionReference(symbol.target_idx))?;
                    let target = fn_bases[module_idx]
                        .checked_add(
                            u32::try_from(local_idx).map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    let key = canonical_link_name(&symbol.name).to_owned();
                    let is_weak = (symbol.flags & SYM_FLAG_WEAK) != 0;
                    if let Some(&(_, prev_weak)) = fn_exports.get(&key) {
                        if !prev_weak && !is_weak {
                            return Err(WireError::DuplicateExport {
                                kind: SymbolKind::FnExport,
                                name: symbol.name.clone(),
                            });
                        }
                        if prev_weak && !is_weak {
                            fn_exports.insert(key, (target, false));
                        }
                    } else {
                        fn_exports.insert(key, (target, is_weak));
                    }
                }
                SymbolKind::DataExport => {
                    if symbol.target_idx as usize > module.data_slab.len() {
                        return Err(WireError::InvalidSlabFixup);
                    }
                    let target = data_bases[module_idx]
                        .checked_add(symbol.target_idx)
                        .ok_or(WireError::CountOverflow)?;
                    let end = data_bases[module_idx]
                        .checked_add(
                            u32::try_from(module.data_slab.len())
                                .map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    if data_exports
                        .insert(symbol.name.clone(), (target, data_bases[module_idx], end))
                        .is_some()
                    {
                        return Err(WireError::DuplicateExport {
                            kind: SymbolKind::DataExport,
                            name: symbol.name.clone(),
                        });
                    }
                }
                _ => {}
            }
        }
    }

    let mut next_unresolved_fn_id = total_funcs;
    let mut unresolved_fn_names = HashMap::<u32, String>::new();
    let mut merged = SrkModule::default();
    merged.flags = modules.iter().fold(0, |flags, module| flags | module.flags);
    merged.data_slab_align = max_align;
    merged.data_slab.reserve(data_len);

    let mut root_export_fn_ids = Vec::<u32>::new();
    let mut root_func_table_range = (0usize, 0usize);

    for (module_idx, module) in modules.iter().enumerate() {
        let data_base = data_bases[module_idx];
        let fn_base = fn_bases[module_idx];
        let func_table_base = func_table_bases[module_idx];
        let mut fn_map = HashMap::<u32, u32>::new();
        for (local_idx, function) in module.funcs.iter().enumerate() {
            let local_idx = u32::try_from(local_idx).map_err(|_| WireError::CountOverflow)?;
            fn_map.insert(
                function.id,
                fn_base
                    .checked_add(local_idx)
                    .ok_or(WireError::CountOverflow)?,
            );
        }
        for symbol in &module.symbols {
            if symbol.kind == SymbolKind::FnImport {
                let target = if let Some(&(t, _)) = fn_exports.get(canonical_link_name(&symbol.name))
                {
                    t
                } else {
                    let uid = next_unresolved_fn_id;
                    next_unresolved_fn_id = uid.checked_add(1).ok_or(WireError::CountOverflow)?;
                    unresolved_fn_names.insert(uid, symbol.name.clone());
                    uid
                };
                fn_map.insert(symbol.target_idx, target);
            }
        }

        let ft_start = merged.func_table.len();
        for &fn_idx in &module.func_table {
            let target = fn_map
                .get(&fn_idx)
                .copied()
                .ok_or(WireError::InvalidFunctionReference(fn_idx))?;
            merged.func_table.push(target);
        }
        if module_idx == root_idx {
            root_func_table_range = (ft_start, merged.func_table.len());
        }

        for imp in &module.host_imports {
            if !merged
                .host_imports
                .iter()
                .any(|e| e.host_id == imp.host_id && e.name == imp.name)
            {
                merged.host_imports.push(imp.clone());
            }
        }

        for f in &module.funcs {
            let mut rebased = f.clone();
            let new_id = fn_map
                .get(&f.id)
                .copied()
                .ok_or(WireError::InvalidFunctionReference(f.id))?;
            rebased.id = new_id;
            let mut non_direct_call_spans = HashSet::new();
            for inst in &mut rebased.insts {
                if inst.op == Opcode::CallHost as u16
                    || inst.op == Opcode::CallIndirect as u16
                    || inst.op == Opcode::HostSyscall as u16
                {
                    non_direct_call_spans.insert(inst.aux as usize);
                } else if inst.op == Opcode::FuncAddr as u16 {
                    if inst.aux as usize >= module.func_table.len() {
                        return Err(WireError::InvalidSlabFixup);
                    }
                    inst.aux = func_table_base
                        .checked_add(inst.aux)
                        .ok_or(WireError::CountOverflow)?;
                }
            }
            for (span_idx, sp) in rebased.call_spans.iter_mut().enumerate() {
                if non_direct_call_spans.contains(&span_idx) {
                    continue;
                }
                let target = fn_map
                    .get(&(sp.target_id as u32))
                    .copied()
                    .ok_or(WireError::InvalidFunctionReference(sp.target_id as u32))?;
                sp.target_id = u16::try_from(target).map_err(|_| WireError::CountOverflow)?;
            }
            merged.funcs.push(rebased);
        }

        if module_idx == root_idx && module.entry_func_id != NO_ENTRY {
            if let Some(&mapped_entry) = fn_map.get(&module.entry_func_id) {
                merged.entry_func_id = mapped_entry;
            }
        }

        for sym in &module.symbols {
            let target_idx = match sym.kind {
                SymbolKind::FnDef | SymbolKind::FnExport => {
                    let mapped = fn_map
                        .get(&sym.target_idx)
                        .copied()
                        .ok_or(WireError::InvalidFunctionReference(sym.target_idx))?;
                    if module_idx == root_idx && sym.kind == SymbolKind::FnExport {
                        root_export_fn_ids.push(mapped);
                    }
                    mapped
                }
                SymbolKind::DataDef | SymbolKind::DataExport => sym
                    .target_idx
                    .checked_add(data_base)
                    .ok_or(WireError::CountOverflow)?,
                SymbolKind::FnImport | SymbolKind::DataImport => continue,
            };
            merged.symbols.push(Symbol {
                kind: if module_idx == root_idx {
                    sym.kind
                } else if sym.kind == SymbolKind::FnExport {
                    SymbolKind::FnDef
                } else {
                    sym.kind
                },
                flags: sym.flags,
                target_idx,
                name: sym.name.clone(),
            });
        }

        merged.data_slab.resize(data_base as usize, 0);
        merged.data_slab.extend_from_slice(&module.data_slab);
    }

    // Apply all data-slab and function-constant fixups across modules.
    for (module_idx, module) in modules.iter().enumerate() {
        let data_base = data_bases[module_idx];
        let func_table_base = func_table_bases[module_idx];
        let fn_base = fn_bases[module_idx];
        for fixup in &module.link_fixups {
            let resolved = match fixup.target {
                LinkFixupTarget::SlabOffset => {
                    let local = (fixup.target_idx as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= 0 && *value <= module.data_slab.len() as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    (data_base as i64)
                        .checked_add(local)
                        .ok_or(WireError::CountOverflow)? as u64
                }
                LinkFixupTarget::DataSymbol => {
                    let symbol = module
                        .symbols
                        .get(fixup.target_idx as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    let (target, owner_start, owner_end) = match symbol.kind {
                        SymbolKind::DataDef | SymbolKind::DataExport => {
                            let target = data_base
                                .checked_add(symbol.target_idx)
                                .ok_or(WireError::CountOverflow)?;
                            let end = data_base
                                .checked_add(
                                    u32::try_from(module.data_slab.len())
                                        .map_err(|_| WireError::CountOverflow)?,
                                )
                                .ok_or(WireError::CountOverflow)?;
                            (target, data_base, end)
                        }
                        SymbolKind::DataImport => {
                            *data_exports.get(&symbol.name).ok_or_else(|| {
                                WireError::UnresolvedSymbol {
                                    kind: SymbolKind::DataImport,
                                    name: symbol.name.clone(),
                                }
                            })?
                        }
                        _ => return Err(WireError::InvalidSlabFixup),
                    };
                    let adjusted = (target as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= owner_start as i64 && *value <= owner_end as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    adjusted as u64
                }
                LinkFixupTarget::FuncTableSlot => {
                    let local = (fixup.target_idx as i64)
                        .checked_add(fixup.addend)
                        .filter(|value| *value >= 0 && *value < module.func_table.len() as i64)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    u64::from(
                        func_table_base
                            .checked_add(local as u32)
                            .ok_or(WireError::CountOverflow)?,
                    )
                }
            };
            match fixup.source {
                LinkFixupSource::DataSlab => {
                    let source = (data_base as usize)
                        .checked_add(fixup.source_idx as usize)
                        .ok_or(WireError::CountOverflow)?;
                    match fixup.width {
                        4 => {
                            let value =
                                u32::try_from(resolved).map_err(|_| WireError::InvalidSlabFixup)?;
                            merged.data_slab[source..source + 4]
                                .copy_from_slice(&value.to_le_bytes());
                        }
                        8 => merged.data_slab[source..source + 8]
                            .copy_from_slice(&resolved.to_le_bytes()),
                        _ => return Err(WireError::InvalidSlabFixup),
                    }
                }
                LinkFixupSource::FunctionConstU64 => {
                    let global_id = fn_base
                        .checked_add(
                            u32::try_from(
                                module
                                    .funcs
                                    .iter()
                                    .position(|func| func.id == fixup.source_func_id)
                                    .ok_or(WireError::InvalidSlabFixup)?,
                            )
                            .map_err(|_| WireError::CountOverflow)?,
                        )
                        .ok_or(WireError::CountOverflow)?;
                    let func = merged
                        .funcs
                        .get_mut(global_id as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    let value = func
                        .const_u64
                        .get_mut(fixup.source_idx as usize)
                        .ok_or(WireError::InvalidSlabFixup)?;
                    *value = resolved;
                    if (merged.flags & FLAG_HOST_NATIVE_PIC) != 0
                        && matches!(
                            fixup.target,
                            LinkFixupTarget::SlabOffset | LinkFixupTarget::DataSymbol
                        )
                    {
                        let slab_off =
                            u32::try_from(resolved).map_err(|_| WireError::InvalidSlabFixup)?;
                        for inst in &mut func.insts {
                            if inst.op == Opcode::ConstI64 as u16 && inst.aux == fixup.source_idx {
                                inst.op = Opcode::BlobDataAddr as u16;
                                inst.ty = SrkType::RawPtr;
                                inst.aux = slab_off;
                            }
                        }
                    }
                }
            }
        }
    }

    // Reachability GC starting from root crate exports, entry, and root func_table slots.
    let mut reachable = vec![false; merged.funcs.len()];
    let mut queue = VecDeque::new();
    for &fid in &root_export_fn_ids {
        if (fid as usize) < reachable.len() && !reachable[fid as usize] {
            reachable[fid as usize] = true;
            queue.push_back(fid as usize);
        }
    }
    if merged.entry_func_id != NO_ENTRY
        && (merged.entry_func_id as usize) < reachable.len()
        && !reachable[merged.entry_func_id as usize]
    {
        reachable[merged.entry_func_id as usize] = true;
        queue.push_back(merged.entry_func_id as usize);
    }
    for &ft_fn in &merged.func_table[root_func_table_range.0..root_func_table_range.1] {
        if (ft_fn as usize) < reachable.len() && !reachable[ft_fn as usize] {
            reachable[ft_fn as usize] = true;
            queue.push_back(ft_fn as usize);
        }
    }

    while let Some(cur) = queue.pop_front() {
        let f = &merged.funcs[cur];
        for inst in &f.insts {
            if inst.op == Opcode::Call as u16 {
                if let Some(sp) = f.call_spans.get(inst.aux as usize) {
                    let tid = sp.target_id as u32;
                    if let Some(missing_name) = unresolved_fn_names.get(&tid) {
                        return Err(WireError::UnresolvedSymbol {
                            kind: SymbolKind::FnImport,
                            name: missing_name.clone(),
                        });
                    }
                    if (tid as usize) < reachable.len() && !reachable[tid as usize] {
                        reachable[tid as usize] = true;
                        queue.push_back(tid as usize);
                    }
                }
            } else if inst.op == Opcode::FuncAddr as u16 {
                if let Some(&tid) = merged.func_table.get(inst.aux as usize) {
                    if let Some(missing_name) = unresolved_fn_names.get(&tid) {
                        return Err(WireError::UnresolvedSymbol {
                            kind: SymbolKind::FnImport,
                            name: missing_name.clone(),
                        });
                    }
                    if (tid as usize) < reachable.len() && !reachable[tid as usize] {
                        reachable[tid as usize] = true;
                        queue.push_back(tid as usize);
                    }
                }
            }
        }
    }

    // Compact reachable functions and remap all references; unreachable func_table slots point to 0.
    let mut remap = HashMap::<u32, u32>::new();
    let mut new_funcs = Vec::new();
    for (old_idx, f) in merged.funcs.into_iter().enumerate() {
        if reachable[old_idx] {
            let new_id = u32::try_from(new_funcs.len()).map_err(|_| WireError::CountOverflow)?;
            remap.insert(f.id, new_id);
            let mut copy = f;
            copy.id = new_id;
            new_funcs.push(copy);
        }
    }
    for f in &mut new_funcs {
        let mut non_direct = HashSet::new();
        for inst in &f.insts {
            if inst.op == Opcode::CallHost as u16
                || inst.op == Opcode::CallIndirect as u16
                || inst.op == Opcode::HostSyscall as u16
            {
                non_direct.insert(inst.aux as usize);
            }
        }
        for (idx, sp) in f.call_spans.iter_mut().enumerate() {
            if non_direct.contains(&idx) {
                continue;
            }
            if let Some(&new_id) = remap.get(&(sp.target_id as u32)) {
                sp.target_id = u16::try_from(new_id).map_err(|_| WireError::CountOverflow)?;
            }
        }
    }
    let fallback_fn = if new_funcs.is_empty() { 0 } else { 0 };
    let new_func_table: Vec<u32> = merged
        .func_table
        .into_iter()
        .map(|old| remap.get(&old).copied().unwrap_or(fallback_fn))
        .collect();
    let new_symbols: Vec<Symbol> = merged
        .symbols
        .into_iter()
        .filter_map(|mut sym| match sym.kind {
            SymbolKind::FnDef | SymbolKind::FnExport => {
                let &new_id = remap.get(&sym.target_idx)?;
                sym.target_idx = new_id;
                Some(sym)
            }
            _ => Some(sym),
        })
        .collect();
    let entry_func_id = if merged.entry_func_id != NO_ENTRY {
        remap.get(&merged.entry_func_id).copied().unwrap_or(NO_ENTRY)
    } else {
        NO_ENTRY
    };

    Ok(SrkModule {
        flags: merged.flags,
        data_slab_align: merged.data_slab_align,
        entry_func_id,
        data_slab_base_offset: merged.data_slab_base_offset,
        data_slab: merged.data_slab,
        func_table: new_func_table,
        host_imports: merged.host_imports,
        symbols: new_symbols,
        link_fixups: Vec::new(),
        funcs: new_funcs,
    })
}

/// Removes `FnDef` functions that are not reachable from any `FnExport` symbol
/// or `func_table` entry, remapping `func.id`, `call_spans.target_id`,
/// `func_table`, and `symbols`.
pub fn dead_strip_unreachable(module: &SrkModule) -> Result<SrkModule, WireError> {
    use std::collections::{HashMap, VecDeque};

    let func_indices: HashMap<u32, usize> = module
        .funcs
        .iter()
        .enumerate()
        .map(|(index, func)| (func.id, index))
        .collect();
    let mut reachable = vec![false; module.funcs.len()];
    let mut queue = VecDeque::new();

    for sym in &module.symbols {
        if sym.kind == SymbolKind::FnExport {
            if let Some(&idx) = func_indices.get(&sym.target_idx) {
                if !reachable[idx] {
                    reachable[idx] = true;
                    queue.push_back(idx);
                }
            }
        }
    }
    for &ft_idx in &module.func_table {
        if let Some(&idx) = func_indices.get(&ft_idx) {
            if !reachable[idx] {
                reachable[idx] = true;
                queue.push_back(idx);
            }
        }
    }

    while let Some(cur) = queue.pop_front() {
        let f = &module.funcs[cur];
        for inst in &f.insts {
            if inst.op == Opcode::Call as u16 {
                if let Some(sp) = f.call_spans.get(inst.aux as usize) {
                    if let Some(&callee) = func_indices.get(&(sp.target_id as u32)) {
                        if !reachable[callee] {
                            reachable[callee] = true;
                            queue.push_back(callee);
                        }
                    }
                }
            }
        }
    }

    let mut remap = HashMap::<u32, u32>::new();
    let mut new_funcs = Vec::with_capacity(module.funcs.len());
    for (old_idx, f) in module.funcs.iter().enumerate() {
        if reachable[old_idx] {
            let new_idx = u32::try_from(new_funcs.len()).map_err(|_| WireError::CountOverflow)?;
            remap.insert(f.id, new_idx);
            let mut copy = f.clone();
            copy.id = new_idx;
            new_funcs.push(copy);
        }
    }
    // Keep table slots stable because data-slab vtables may reference them.
    for f in &mut new_funcs {
        for inst in &mut f.insts {
            if inst.op == Opcode::Call as u16 {
                if let Some(sp) = f.call_spans.get_mut(inst.aux as usize) {
                    if let Some(&new_id) = remap.get(&(sp.target_id as u32)) {
                        sp.target_id =
                            u16::try_from(new_id).map_err(|_| WireError::CountOverflow)?;
                    }
                }
            }
        }
    }

    let new_func_table: Vec<u32> = module
        .func_table
        .iter()
        .map(|&old| remap.get(&old).copied().unwrap_or(old))
        .collect();

    let mut symbol_remap = vec![u32::MAX; module.symbols.len()];
    let mut new_symbols = Vec::new();
    for (old_idx, sym) in module.symbols.iter().enumerate() {
        let mapped = match sym.kind {
            SymbolKind::FnDef | SymbolKind::FnExport => {
                let Some(&r) = remap.get(&sym.target_idx) else {
                    continue;
                };
                Some(Symbol {
                    kind: sym.kind,
                    flags: sym.flags,
                    target_idx: r,
                    name: sym.name.clone(),
                })
            }
            _ => Some(sym.clone()),
        };
        if let Some(symbol) = mapped {
            symbol_remap[old_idx] =
                u32::try_from(new_symbols.len()).map_err(|_| WireError::CountOverflow)?;
            new_symbols.push(symbol);
        }
    }

    let entry_func_id = if module.entry_func_id != NO_ENTRY {
        remap.get(&module.entry_func_id).copied().unwrap_or(NO_ENTRY)
    } else {
        NO_ENTRY
    };

    let mut new_fixups = Vec::new();
    for fixup in &module.link_fixups {
        let mut fixup = fixup.clone();
        if fixup.source == LinkFixupSource::FunctionConstU64 {
            let Some(&new_id) = remap.get(&fixup.source_func_id) else {
                continue;
            };
            fixup.source_func_id = new_id;
        }
        if fixup.target == LinkFixupTarget::DataSymbol {
            let Some(&new_symbol) = symbol_remap.get(fixup.target_idx as usize) else {
                continue;
            };
            if new_symbol == u32::MAX {
                continue;
            }
            fixup.target_idx = new_symbol;
        }
        new_fixups.push(fixup);
    }

    Ok(SrkModule {
        flags: module.flags,
        data_slab_align: module.data_slab_align,
        entry_func_id,
        data_slab_base_offset: module.data_slab_base_offset,
        data_slab: module.data_slab.clone(),
        func_table: new_func_table,
        host_imports: module.host_imports.clone(),
        symbols: new_symbols,
        link_fixups: new_fixups,
        funcs: new_funcs,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shared_v3_fixture() -> Vec<u8> {
        include_str!("../../mohabbat/hourglass/srk/wire_v3_fixture.hex")
            .split_whitespace()
            .map(|byte| u8::from_str_radix(byte, 16).expect("fixture hex byte"))
            .collect()
    }

    #[test]
    fn round_trips_srkw_module() {
        let mut module = SrkModule::default();
        module.data_slab = b"hello\0\0\0".to_vec();
        module.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 8,
            target: LinkFixupTarget::SlabOffset,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 0,
            addend: 2,
        });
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
        let p0 = f.emit_inst(
            0,
            SrkInst::new(Opcode::BlockParam, SrkType::I32, InstFlags(0), 0, 0, 0),
        );
        let one = f.emit_inst(
            0,
            SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 1),
        );
        let sum = f.emit_inst(
            0,
            SrkInst::new(
                Opcode::Add,
                SrkType::I32,
                InstFlags(InstFlags::COMMUTATIVE),
                p0,
                one,
                0,
            ),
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
        let mut bad = [0u8; 44];
        bad[0..4].copy_from_slice(&MAGIC);
        bad[4..6].copy_from_slice(&VERSION.to_le_bytes());
        bad[20..24].copy_from_slice(&3u32.to_le_bytes());
        assert_eq!(decode(&bad), Err(WireError::BadAlignment(3)));
    }

    #[test]
    fn decodes_v2_fixups_with_the_shared_golden_layout() {
        let mut module = SrkModule::default();
        module.data_slab = vec![0; 8];
        let legacy = [
            b'S', b'R', b'K', b'W', 2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 8, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 3, 0,
            0, 0, 0, 0, 0, 0,
        ];
        let decoded = decode(&legacy).expect("decode v2");
        assert_eq!(decoded.data_slab, module.data_slab);
        assert_eq!(
            decoded.link_fixups,
            vec![LinkFixup {
                source: LinkFixupSource::DataSlab,
                width: 8,
                target: LinkFixupTarget::SlabOffset,
                source_func_id: 0,
                source_idx: 0,
                target_idx: 3,
                addend: 0,
            }]
        );
    }

    #[test]
    fn encodes_and_decodes_the_shared_v3_fixture() {
        let mut module = SrkModule::default();
        module.data_slab = vec![0; 8];
        module.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 8,
            target: LinkFixupTarget::SlabOffset,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 3,
            addend: 0,
        });
        let fixture = shared_v3_fixture();
        assert_eq!(decode(&fixture).expect("decode legacy v3 fixture"), module);
        let v4 = encode(&module).expect("encode v4");
        assert_eq!(decode(&v4).expect("decode v4"), module);
    }

    #[test]
    fn decodes_function_table_entries_imported_from_another_module() {
        let mut module = SrkModule::default();
        module.func_table.push(7);
        module.symbols.push(Symbol {
            kind: SymbolKind::FnImport,
            flags: 0,
            target_idx: 7,
            name: "imported".to_owned(),
        });
        let encoded = encode(&module).expect("encode");
        let decoded = decode(&encoded).expect("decode");
        assert_eq!(decoded.func_table, vec![7]);
    }

    #[test]
    fn decodes_legacy_v1_empty_module() {
        let legacy = [
            b'S', b'R', b'K', b'W', 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0,
        ];
        let decoded = decode(&legacy).expect("decode legacy");
        assert!(decoded.link_fixups.is_empty());
        assert!(decoded.funcs.is_empty());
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
    fn resolves_imports_and_applies_link_fixups_during_merge() {
        let prefix = SrkModule {
            data_slab: b"HEAD".to_vec(),
            ..SrkModule::default()
        };
        let mut provider = SrkModule {
            data_slab: b"DATA".to_vec(),
            ..SrkModule::default()
        };
        provider.funcs.push(SrkFunc::new(0, 0, SrkType::Void));
        provider.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 0,
            name: "shared_fn".to_owned(),
        });
        provider.symbols.push(Symbol {
            kind: SymbolKind::DataExport,
            flags: 0,
            target_idx: 0,
            name: "shared_data".to_owned(),
        });

        let mut client = SrkModule {
            data_slab: vec![0; 8],
            ..SrkModule::default()
        };
        let mut client_fn = SrkFunc::new(0, 0, SrkType::Void);
        client_fn.const_u64.push(0);
        client_fn.call_spans.push(CallArgsSpan {
            start: 0,
            count: 0,
            target_id: 1,
        });
        client.funcs.push(client_fn);
        client.func_table.push(1);
        client.symbols.push(Symbol {
            kind: SymbolKind::FnImport,
            flags: 0,
            target_idx: 1,
            name: "shared_fn".to_owned(),
        });
        client.symbols.push(Symbol {
            kind: SymbolKind::DataImport,
            flags: 0,
            target_idx: 0,
            name: "shared_data".to_owned(),
        });
        client.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 8,
            target: LinkFixupTarget::DataSymbol,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 1,
            addend: 1,
        });
        client.link_fixups.push(LinkFixup {
            source: LinkFixupSource::FunctionConstU64,
            width: 8,
            target: LinkFixupTarget::DataSymbol,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 1,
            addend: 2,
        });

        let linked = merge_modules(&[prefix, provider, client]).expect("merge");
        assert_eq!(linked.funcs.len(), 2);
        assert_eq!(linked.func_table, vec![0]);
        assert_eq!(linked.funcs[1].call_spans[0].target_id, 0);
        assert_eq!(linked.funcs[1].const_u64, vec![10]);
        assert!(linked.link_fixups.is_empty());
        assert_eq!(
            u64::from_le_bytes(linked.data_slab[16..24].try_into().unwrap()),
            9
        );
        assert!(linked.symbols.iter().all(|symbol| {
            symbol.kind != SymbolKind::FnImport && symbol.kind != SymbolKind::DataImport
        }));
    }

    #[test]
    fn merge_rebases_func_addr_and_function_constant_table_fixups() {
        let mut provider = SrkModule::default();
        provider.func_table.push(0);
        provider.funcs.push(SrkFunc::new(0, 0, SrkType::Void));
        provider.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 0,
            name: "imported".to_owned(),
        });

        let mut client = SrkModule::default();
        client.data_slab = vec![0; 4];
        client.func_table.push(9);
        let mut function = SrkFunc::new(0, 0, SrkType::I64);
        function.blocks.push(SrkBlock::default());
        function.const_u64.push(0);
        function.emit_inst(
            0,
            SrkInst::new(Opcode::FuncAddr, SrkType::RawPtr, InstFlags(0), 0, 0, 0),
        );
        client.funcs.push(function);
        client.symbols.push(Symbol {
            kind: SymbolKind::FnImport,
            flags: 0,
            target_idx: 9,
            name: "imported".to_owned(),
        });
        client.link_fixups.push(LinkFixup {
            source: LinkFixupSource::FunctionConstU64,
            width: 8,
            target: LinkFixupTarget::FuncTableSlot,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 0,
            addend: 0,
        });
        client.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 4,
            target: LinkFixupTarget::FuncTableSlot,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 0,
            addend: 0,
        });

        let linked = merge_modules(&[provider, client]).expect("merge");
        assert_eq!(linked.func_table, vec![0, 0]);
        assert_eq!(linked.funcs[1].insts[0].aux, 1);
        assert_eq!(linked.funcs[1].const_u64, vec![1]);
        assert_eq!(
            u32::from_le_bytes(linked.data_slab[..4].try_into().unwrap()),
            1
        );
        assert!(linked.link_fixups.is_empty());
        assert!(
            linked
                .symbols
                .iter()
                .all(|symbol| symbol.kind != SymbolKind::FnImport)
        );
    }

    #[test]
    fn merging_one_module_applies_and_strips_its_fixups() {
        let mut module = SrkModule::default();
        module.data_slab = vec![0; 8];
        module.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 8,
            target: LinkFixupTarget::SlabOffset,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 3,
            addend: 1,
        });

        let linked = merge_modules(&[module]).expect("single-module merge");
        assert_eq!(
            u64::from_le_bytes(linked.data_slab[..8].try_into().unwrap()),
            4
        );
        assert!(linked.link_fixups.is_empty());
    }

    #[test]
    fn rejects_unresolved_imports_and_malformed_fixups() {
        let mut unresolved = SrkModule::default();
        unresolved.symbols.push(Symbol {
            kind: SymbolKind::FnImport,
            flags: 0,
            target_idx: 0,
            name: "missing".to_owned(),
        });
        assert!(matches!(
            merge_modules(&[unresolved]),
            Err(WireError::UnresolvedSymbol { .. })
        ));

        let mut malformed = SrkModule::default();
        malformed.data_slab = vec![0; 4];
        malformed.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 8,
            target: LinkFixupTarget::SlabOffset,
            source_func_id: 0,
            source_idx: 0,
            target_idx: 0,
            addend: 0,
        });
        assert_eq!(encode(&malformed), Err(WireError::InvalidSlabFixup));

        let mut overlapping = SrkModule::default();
        overlapping.data_slab = vec![0; 8];
        overlapping.link_fixups.extend([
            LinkFixup {
                source: LinkFixupSource::DataSlab,
                width: 8,
                target: LinkFixupTarget::SlabOffset,
                source_func_id: 0,
                source_idx: 0,
                target_idx: 0,
                addend: 0,
            },
            LinkFixup {
                source: LinkFixupSource::DataSlab,
                width: 4,
                target: LinkFixupTarget::SlabOffset,
                source_func_id: 0,
                source_idx: 4,
                target_idx: 0,
                addend: 0,
            },
        ]);
        assert_eq!(encode(&overlapping), Err(WireError::InvalidSlabFixup));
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
            SrkInst::new(
                Opcode::Call,
                SrkType::Void,
                InstFlags(InstFlags::IS_SAFEPOINT),
                0,
                0,
                0,
            ),
        );
        m.funcs.push(entry);
        m.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 2,
            name: "entry".to_owned(),
        });

        let stripped = dead_strip_unreachable(&m).expect("dead strip");
        assert_eq!(stripped.funcs.len(), 2);
        assert!(stripped.symbols.iter().all(|s| s.name != "dead"));
        let entry_sym = stripped.symbols.iter().find(|s| s.name == "entry").unwrap();
        let helper_sym = stripped
            .symbols
            .iter()
            .find(|s| s.name == "live_helper")
            .unwrap();
        assert_eq!(
            stripped.funcs[entry_sym.target_idx as usize].call_spans[0].target_id,
            helper_sym.target_idx as u16
        );
    }

    #[test]
    fn dead_strip_remaps_sparse_function_ids_and_fixup_symbol_indices() {
        let mut module = SrkModule::default();
        module.data_slab = vec![0; 8];
        module.funcs.push(SrkFunc::new(10, 0, SrkType::Void));
        module.funcs.push(SrkFunc::new(20, 0, SrkType::Void));
        let mut entry = SrkFunc::new(50, 0, SrkType::Void);
        entry.blocks.push(SrkBlock::default());
        entry.const_u64.push(0);
        entry.call_spans.push(CallArgsSpan {
            start: 0,
            count: 0,
            target_id: 20,
        });
        entry.emit_inst(
            0,
            SrkInst::new(Opcode::Call, SrkType::Void, InstFlags(0), 0, 0, 0),
        );
        module.funcs.push(entry);
        module.func_table.push(20);
        module.symbols.push(Symbol {
            kind: SymbolKind::FnDef,
            flags: 0,
            target_idx: 10,
            name: "dead".to_owned(),
        });
        module.symbols.push(Symbol {
            kind: SymbolKind::DataDef,
            flags: 0,
            target_idx: 0,
            name: "data".to_owned(),
        });
        module.symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: 50,
            name: "entry".to_owned(),
        });
        module.link_fixups.push(LinkFixup {
            source: LinkFixupSource::FunctionConstU64,
            width: 8,
            target: LinkFixupTarget::DataSymbol,
            source_func_id: 50,
            source_idx: 0,
            target_idx: 1,
            addend: 0,
        });

        let stripped = dead_strip_unreachable(&module).expect("dead strip");
        assert_eq!(stripped.funcs.len(), 2);
        assert_eq!(stripped.funcs[0].id, 0);
        assert_eq!(stripped.funcs[1].id, 1);
        assert_eq!(stripped.funcs[1].call_spans[0].target_id, 0);
        assert_eq!(stripped.func_table, vec![0]);
        assert_eq!(stripped.link_fixups[0].source_func_id, 1);
        assert_eq!(stripped.link_fixups[0].target_idx, 0);
        assert!(stripped.symbols.iter().all(|symbol| symbol.name != "dead"));
    }
}
