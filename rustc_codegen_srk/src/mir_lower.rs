//! Direct monomorphized MIR -> SRK lowering with `ValueFact` propagation.

use rustc_data_structures::fx::FxHashMap;
use rustc_middle::mir::interpret::{AllocId, ConstAllocation, GlobalAlloc, Scalar};
use rustc_middle::mir::{
    BasicBlock, BinOp, Body, CastKind, Const, ConstValue, Local, Operand, Place, ProjectionElem,
    Rvalue, StatementKind, TerminatorKind, UnOp,
};
use rustc_middle::mono::MonoItem;
use rustc_middle::ty::{FloatTy, Instance, IntTy, Ty, TyCtxt, TyKind, TypeVisitableExt, UintTy};

use crate::data_slab::{DataSlabBuilder, FuncTableBuilder};
use crate::wire::{
    CallArgsSpan, InstFlags, LinkFixup, LinkFixupSource, LinkFixupTarget, Opcode, SrkBlock,
    SrkFunc, SrkInst, SrkModule, SrkType, Symbol, SymbolKind, ValueFactFlags,
};

fn ty_to_srk(ty: Ty<'_>) -> SrkType {
    match ty.kind() {
        TyKind::Bool | TyKind::Char => SrkType::I32,
        TyKind::Int(IntTy::I8 | IntTy::I16 | IntTy::I32) => SrkType::I32,
        TyKind::Int(IntTy::I64 | IntTy::Isize | IntTy::I128) => SrkType::I64,
        TyKind::Uint(UintTy::U8 | UintTy::U16 | UintTy::U32) => SrkType::I32,
        TyKind::Uint(UintTy::U64 | UintTy::Usize | UintTy::U128) => SrkType::I64,
        TyKind::Float(FloatTy::F32) => SrkType::F32,
        TyKind::Float(FloatTy::F64) => SrkType::F64,
        TyKind::Ref(..) | TyKind::RawPtr(..) | TyKind::FnPtr(..) => SrkType::RawPtr,
        TyKind::Tuple(elems) if elems.is_empty() => SrkType::Void,
        TyKind::Never => SrkType::Void,
        _ => SrkType::RawPtr,
    }
}

fn attach_type_facts(tcx: TyCtxt<'_>, func: &mut SrkFunc, val_id: u32, ty: Ty<'_>) {
    if val_id == 0 {
        return;
    }
    match ty.kind() {
        TyKind::Bool => {
            func.set_fact_flags(val_id, ValueFactFlags::IS_BOOL | ValueFactFlags::NON_NEGATIVE);
            func.set_fact_range(val_id, 0, 1);
        }
        TyKind::Ref(..) => {
            func.set_fact_flags(val_id, ValueFactFlags::NON_NULL | ValueFactFlags::NOT_GCREF);
        }
        TyKind::Uint(u) => match u {
            UintTy::U8 => {
                func.set_fact_flags(val_id, ValueFactFlags::NON_NEGATIVE);
                func.set_fact_range(val_id, 0, u8::MAX as i64);
            }
            UintTy::U16 => {
                func.set_fact_flags(val_id, ValueFactFlags::NON_NEGATIVE);
                func.set_fact_range(val_id, 0, u16::MAX as i64);
            }
            // Do NOT mark u32/u64/usize/u128 as NON_NEGATIVE: `prove.zig` treats
            // `non_negative` as signed `>= 0` in i64, which is unsound when the MSB is set.
            UintTy::U32 | UintTy::U64 | UintTy::Usize | UintTy::U128 => {}
        },
        TyKind::Int(i) => match i {
            IntTy::I8 => func.set_fact_range(val_id, i8::MIN as i64, i8::MAX as i64),
            IntTy::I16 => func.set_fact_range(val_id, i16::MIN as i64, i16::MAX as i64),
            IntTy::I32 => func.set_fact_range(val_id, i32::MIN as i64, i32::MAX as i64),
            IntTy::I64 | IntTy::Isize | IntTy::I128 => {}
        },
        TyKind::Adt(def, _) => {
            // Check scalar non-nullness without allocating a Debug string.
            let name = tcx.item_name(def.did());
            if matches!(
                name.as_str(),
                "NonNull"
                    | "NonZero"
                    | "NonZeroU8"
                    | "NonZeroU16"
                    | "NonZeroU32"
                    | "NonZeroU64"
                    | "NonZeroUsize"
                    | "NonZeroI8"
                    | "NonZeroI16"
                    | "NonZeroI32"
                    | "NonZeroI64"
                    | "NonZeroIsize"
            ) {
                func.set_fact_flags(val_id, ValueFactFlags::NON_NULL);
            }
        }
        _ => {}
    }
}

fn binop_to_srk(op: BinOp, signed: bool, is_float: bool) -> (Opcode, u8) {
    match op {
        BinOp::Add | BinOp::AddUnchecked => {
            if is_float {
                (Opcode::Fadd, InstFlags::COMMUTATIVE)
            } else {
                (Opcode::Add, InstFlags::COMMUTATIVE)
            }
        }
        BinOp::AddWithOverflow => (Opcode::AddOvf, InstFlags::COMMUTATIVE),
        BinOp::Sub | BinOp::SubUnchecked => {
            if is_float {
                (Opcode::Fsub, 0)
            } else {
                (Opcode::Sub, 0)
            }
        }
        BinOp::SubWithOverflow => (Opcode::SubOvf, 0),
        BinOp::Mul | BinOp::MulUnchecked => {
            if is_float {
                (Opcode::Fmul, InstFlags::COMMUTATIVE)
            } else {
                (Opcode::Mul, InstFlags::COMMUTATIVE)
            }
        }
        BinOp::MulWithOverflow => (Opcode::MulOvf, InstFlags::COMMUTATIVE),
        BinOp::Div => {
            if is_float {
                (Opcode::Fdiv, 0)
            } else if signed {
                (Opcode::Sdiv, InstFlags::CAN_FAULT)
            } else {
                (Opcode::Udiv, InstFlags::CAN_FAULT)
            }
        }
        BinOp::Rem => {
            if signed {
                (Opcode::Srem, InstFlags::CAN_FAULT)
            } else {
                (Opcode::Urem, InstFlags::CAN_FAULT)
            }
        }
        BinOp::BitXor => (Opcode::BitXor, InstFlags::COMMUTATIVE),
        BinOp::BitAnd => (Opcode::BitAnd, InstFlags::COMMUTATIVE),
        BinOp::BitOr => (Opcode::BitOr, InstFlags::COMMUTATIVE),
        BinOp::Shl | BinOp::ShlUnchecked => (Opcode::Shl, 0),
        BinOp::Shr | BinOp::ShrUnchecked => {
            if signed {
                (Opcode::ShrS, 0)
            } else {
                (Opcode::ShrU, 0)
            }
        }
        BinOp::Eq => {
            if is_float {
                (Opcode::FcmpEq, InstFlags::COMMUTATIVE)
            } else {
                (Opcode::IcmpEq, InstFlags::COMMUTATIVE)
            }
        }
        BinOp::Ne => {
            if is_float {
                (Opcode::FcmpNe, InstFlags::COMMUTATIVE)
            } else {
                (Opcode::IcmpNe, InstFlags::COMMUTATIVE)
            }
        }
        BinOp::Lt => {
            if is_float {
                (Opcode::FcmpLt, 0)
            } else if signed {
                (Opcode::IcmpSlt, 0)
            } else {
                (Opcode::IcmpUlt, 0)
            }
        }
        BinOp::Le => {
            if is_float {
                (Opcode::FcmpLe, 0)
            } else if signed {
                (Opcode::IcmpSle, 0)
            } else {
                (Opcode::IcmpUle, 0)
            }
        }
        BinOp::Gt => {
            if is_float {
                (Opcode::FcmpGt, 0)
            } else if signed {
                (Opcode::IcmpSgt, 0)
            } else {
                (Opcode::IcmpUgt, 0)
            }
        }
        BinOp::Ge => {
            if is_float {
                (Opcode::FcmpGe, 0)
            } else if signed {
                (Opcode::IcmpSge, 0)
            } else {
                (Opcode::IcmpUge, 0)
            }
        }
        BinOp::Offset | BinOp::Cmp => {
            unreachable!("BinOp::Offset and BinOp::Cmp are handled separately in lower_rvalue")
        }
    }
}

fn load_op_for_ty(ty: Ty<'_>) -> (Opcode, SrkType) {
    match ty.kind() {
        TyKind::Bool => (Opcode::LinLoad8U, SrkType::I32),
        TyKind::Int(IntTy::I8) => (Opcode::LinLoad8S, SrkType::I32),
        TyKind::Uint(UintTy::U8) => (Opcode::LinLoad8U, SrkType::I32),
        TyKind::Int(IntTy::I16) => (Opcode::LinLoad16S, SrkType::I32),
        TyKind::Uint(UintTy::U16) => (Opcode::LinLoad16U, SrkType::I32),
        TyKind::Int(IntTy::I32) => (Opcode::LinLoad32S, SrkType::I32),
        TyKind::Uint(UintTy::U32) | TyKind::Char => (Opcode::LinLoad32U, SrkType::I32),
        _ => (Opcode::LinLoad, ty_to_srk(ty)),
    }
}

fn store_op_for_ty(ty: Ty<'_>) -> Opcode {
    match ty.kind() {
        TyKind::Bool | TyKind::Int(IntTy::I8) | TyKind::Uint(UintTy::U8) => Opcode::LinStore8,
        TyKind::Int(IntTy::I16) | TyKind::Uint(UintTy::U16) => Opcode::LinStore16,
        TyKind::Int(IntTy::I32) | TyKind::Uint(UintTy::U32) | TyKind::Char => Opcode::LinStore32,
        _ => Opcode::LinStore,
    }
}

fn is_signed_ty(ty: Ty<'_>) -> bool {
    matches!(ty.kind(), TyKind::Int(_))
}

fn is_float_ty(ty: Ty<'_>) -> bool {
    matches!(ty.kind(), TyKind::Float(_))
}

fn target_pointer_width(tcx: TyCtxt<'_>) -> u8 {
    match tcx.data_layout.pointer_size().bytes() {
        4 => 4,
        8 => 8,
        width => tcx.dcx().fatal(format!(
            "SRK backend does not support {width}-byte pointers"
        )),
    }
}

/// Reserved Hourglass global index holding the linear-memory stack pointer
/// used for address-taken Rust locals and stack-allocated aggregates.
pub const SP_GLOBAL_ID: u32 = 0;

struct FnLowerer<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    instance: Instance<'tcx>,
    body: &'tcx Body<'tcx>,
    func: SrkFunc,
    locals: FxHashMap<Local, u32>,
    stack_slots: FxHashMap<Local, u32>,
    frame_size: u32,
    frame_base_local: Option<u32>,
    trap_block: Option<usize>,
    fn_ids: &'a FxHashMap<Instance<'tcx>, u32>,
    func_table: &'a mut FuncTableBuilder,
    data_slab: &'a mut Vec<u8>,
    data_slab_align: &'a mut u32,
    static_offsets: &'a mut FxHashMap<AllocId, u32>,
    static_symbol_indices: &'a mut FxHashMap<AllocId, u32>,
    symbols: &'a mut Vec<Symbol>,
    link_fixups: &'a mut Vec<LinkFixup>,
}

impl<'a, 'tcx> FnLowerer<'a, 'tcx> {
    fn collect_stack_slots(&mut self) {
        let mut needed: Vec<Local> = Vec::new();
        for bb_data in self.body.basic_blocks.iter() {
            for stmt in &bb_data.statements {
                if let StatementKind::Assign(assign) = &stmt.kind {
                    let (place, rvalue) = &**assign;
                    match rvalue {
                        Rvalue::Ref(_, _, src) | Rvalue::RawPtr(_, src) => {
                            if !matches!(src.projection.first(), Some(ProjectionElem::Deref))
                                && !needed.contains(&src.local)
                            {
                                needed.push(src.local);
                            }
                        }
                        Rvalue::Aggregate(_, _) => {
                            if place.projection.is_empty() && !needed.contains(&place.local) {
                                needed.push(place.local);
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        let mut offset: u32 = 0;
        for local in needed {
            let ty = self.monomorphize(self.body.local_decls[local].ty);
            let layout_env =
                rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(ty);
            let (sz, align) = self
                .tcx
                .layout_of(layout_env)
                .map(|l| (l.size.bytes() as u32, (l.align.bytes() as u32).max(1)))
                .unwrap_or((8, 8));
            let rem = offset % align;
            if rem != 0 {
                offset = offset.saturating_add(align - rem);
            }
            self.stack_slots.insert(local, offset);
            offset = offset.saturating_add(sz.max(1));
        }
        if offset > 0 {
            let rem = offset % 16;
            if rem != 0 {
                offset = offset.saturating_add(16 - rem);
            }
            self.frame_size = offset;
            // Reserve a synthetic local slot after all MIR locals to cache `frame_base`.
            self.frame_base_local = Some(self.body.local_decls.len() as u32);
        }
    }

    fn emit_stack_slot_addr(&mut self, blk_idx: usize, slot_off: u32) -> u32 {
        let fp_local = self.frame_base_local.expect("frame_base_local set");
        let base = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::LocalGet, SrkType::RawPtr, InstFlags(0), 0, 0, fp_local),
        );
        if slot_off == 0 {
            return base;
        }
        let base_i64 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), base, 0, 0),
        );
        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
        self.func.const_u64.push(slot_off as u64);
        let off_v = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
        );
        let sum = self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::Add,
                SrkType::I64,
                InstFlags(InstFlags::COMMUTATIVE),
                base_i64,
                off_v,
                0,
            ),
        );
        self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Bitcast, SrkType::RawPtr, InstFlags(0), sum, 0, 0),
        )
    }

    fn emit_aggregate_stores(
        &mut self,
        blk_idx: usize,
        base_addr: u32,
        base_off: u32,
        dest_ty: Ty<'tcx>,
        operands: &rustc_index::IndexVec<rustc_abi::FieldIdx, Operand<'tcx>>,
    ) {
        let mono_dest = self.monomorphize(dest_ty);
        let layout_env =
            rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(mono_dest);
        let layout = self.tcx.layout_of(layout_env).ok();
        for (fi, op) in operands.iter_enumerated() {
            let val = self.lower_operand(blk_idx, op);
            if val == 0 {
                continue;
            }
            let f_ty = self.monomorphize(op.ty(self.body, self.tcx));
            let f_off = layout
                .as_ref()
                .and_then(|l| {
                    if fi.as_usize() < l.fields.count() {
                        Some(l.fields.offset(fi.as_usize()).bytes() as u32)
                    } else {
                        None
                    }
                })
                .unwrap_or((fi.as_usize() as u32) * 8);
            let sop = store_op_for_ty(f_ty);
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    sop,
                    SrkType::Void,
                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                    base_addr,
                    val,
                    base_off.saturating_add(f_off),
                ),
            );
        }
    }

    fn monomorphize<T>(&self, value: T) -> T
    where
        T: rustc_middle::ty::TypeFoldable<TyCtxt<'tcx>> + Copy,
    {
        self.instance.instantiate_mir_and_normalize_erasing_regions(
            self.tcx,
            rustc_middle::ty::TypingEnv::fully_monomorphized(),
            rustc_middle::ty::EarlyBinder::bind(value),
        )
    }
    fn ensure_trap_block(&mut self) -> usize {
        if let Some(idx) = self.trap_block {
            return idx;
        }
        let idx = self.func.blocks.len();
        self.func.blocks.push(SrkBlock::default());
        self.func.emit_inst(
            idx,
            SrkInst::new(
                Opcode::Trap,
                SrkType::Void,
                InstFlags(
                    InstFlags::IS_TERMINATOR | InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                ),
                0,
                0,
                0,
            ),
        );
        self.trap_block = Some(idx);
        idx
    }

    fn emit_const(&mut self, blk_idx: usize, c: &Const<'tcx>, ty: Ty<'tcx>) -> u32 {
        let mono_ty = self.monomorphize(ty);
        let srk_ty = ty_to_srk(mono_ty);
        let evaluated;
        let c = match c {
            Const::Unevaluated(uv, u_ty) => {
                let mono_uv = self.monomorphize(*uv);
                let mono_u_ty = self.monomorphize(*u_ty);
                match self.tcx.const_eval_resolve(
                    rustc_middle::ty::TypingEnv::fully_monomorphized(),
                    mono_uv,
                    rustc_span::DUMMY_SP,
                ) {
                    Ok(val) => {
                        evaluated = Const::Val(val, mono_u_ty);
                        &evaluated
                    }
                    _ => c,
                }
            }
            _ => c,
        };
        if let Some(scalar) = c.try_to_scalar_int() {
            let bits = scalar.to_bits(scalar.size());
            if matches!(mono_ty.kind(), TyKind::Int(IntTy::I128) | TyKind::Uint(UintTy::U128)) {
                self.tcx
                    .dcx()
                    .fatal(format!("SRK backend does not yet support 128-bit constant of type {mono_ty}"));
            }
            return match srk_ty {
                SrkType::I32 => {
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::ConstI32,
                            SrkType::I32,
                            InstFlags(0),
                            0,
                            0,
                            bits as u32,
                        ),
                    );
                    attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
                    v
                }
                SrkType::I64 | SrkType::RawPtr => {
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                    self.func.const_u64.push(bits as u64);
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI64, srk_ty, InstFlags(0), 0, 0, cidx),
                    );
                    attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
                    v
                }
                SrkType::F32 => self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::ConstF32,
                        SrkType::F32,
                        InstFlags(0),
                        0,
                        0,
                        bits as u32,
                    ),
                ),
                SrkType::F64 => {
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                    self.func.const_u64.push(bits as u64);
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstF64, SrkType::F64, InstFlags(0), 0, 0, cidx),
                    )
                }
                SrkType::Void => 0,
                other => self
                    .tcx
                    .dcx()
                    .fatal(format!("SRK backend cannot emit scalar constant of type {other:?}")),
            };
        }

        // Handle pointer constants (`GlobalAlloc`: statics, promoted allocations, function items).
        if let Const::Val(ConstValue::Scalar(Scalar::Ptr(ptr, _)), _) = c {
            let (prov, byte_offset) = ptr.into_raw_parts();
            let target_id = prov.alloc_id();
            let resolved = resolve_alloc_id(
                self.tcx,
                target_id,
                self.fn_ids,
                self.func_table,
                self.static_offsets,
                self.data_slab,
                self.data_slab_align,
                self.static_symbol_indices,
                self.symbols,
                self.link_fixups,
            );
            match resolved {
                Some(ResolvedAlloc::FuncSlot(slot)) => {
                    return self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::FuncAddr, SrkType::RawPtr, InstFlags(0), 0, 0, slot),
                    );
                }
                Some(data @ (ResolvedAlloc::DataOffset(_) | ResolvedAlloc::DataSymbol(_))) => {
                    let (target, target_idx) = match data {
                        ResolvedAlloc::DataOffset(offset) => (LinkFixupTarget::SlabOffset, offset),
                        ResolvedAlloc::DataSymbol(symbol_idx) => {
                            (LinkFixupTarget::DataSymbol, symbol_idx)
                        }
                        ResolvedAlloc::FuncSlot(_) => unreachable!(),
                    };
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                        self.tcx
                            .dcx()
                            .fatal("SRK function constant pool exceeds u32")
                    });
                    self.func.const_u64.push(0);
                    let addend = i64::try_from(byte_offset.bytes()).unwrap_or_else(|_| {
                        self.tcx
                            .dcx()
                            .fatal("SRK pointer constant addend exceeds i64")
                    });
                    self.link_fixups.push(LinkFixup {
                        source: LinkFixupSource::FunctionConstU64,
                        width: 8,
                        target,
                        source_func_id: self.func.id,
                        source_idx: cidx,
                        target_idx,
                        addend,
                    });
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI64, srk_ty, InstFlags(0), 0, 0, cidx),
                    );
                    attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
                    return v;
                }
                None => {
                    self.tcx.dcx().fatal(format!(
                        "SRK backend failed to resolve pointer constant alloc {target_id:?} of type {mono_ty}"
                    ));
                }
            }
        }

        // Allow zero-sized types (unit `()`, `FnDef` values, marker ZSTs).
        if srk_ty == SrkType::Void || matches!(mono_ty.kind(), TyKind::FnDef(..)) {
            return 0;
        }
        if let Ok(layout) = self
            .tcx
            .layout_of(rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(mono_ty))
        {
            if layout.size.bytes() == 0 {
                return 0;
            }
        }

        self.tcx
            .dcx()
            .fatal(format!("SRK backend does not yet support constant {c:?} of type {mono_ty}"));
    }

    /// Resolves a `Place` rooted at `ProjectionElem::Deref` into
    /// `(addr_val, byte_offset, leaf_ty)` by walking `Field` and `Index`
    /// projections using `tcx.layout_of`.
    fn resolve_deref_place_addr(
        &mut self,
        blk_idx: usize,
        place: &Place<'tcx>,
    ) -> Option<(u32, u32, Ty<'tcx>)> {
        if !matches!(place.projection.first(), Some(ProjectionElem::Deref)) {
            return None;
        }
        let mut cur_ty = self.monomorphize(self.body.local_decls[place.local].ty);
        cur_ty = cur_ty.builtin_deref(true)?;
        let mut addr = self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::LocalGet,
                SrkType::RawPtr,
                InstFlags(0),
                0,
                0,
                place.local.index() as u32,
            ),
        );
        let mut const_off: u32 = 0;

        for proj in place.projection.iter().skip(1) {
            match proj {
                ProjectionElem::Field(field_idx, field_ty) => {
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(cur_ty);
                    let layout = self.tcx.layout_of(layout_env).ok()?;
                    let foff = layout.fields.offset(field_idx.as_usize()).bytes();
                    const_off = const_off.checked_add(u32::try_from(foff).ok()?)?;
                    cur_ty = self.monomorphize(field_ty);
                }
                ProjectionElem::Index(idx_local) => {
                    let elem_ty = match cur_ty.kind() {
                        TyKind::Array(t, _) | TyKind::Slice(t) => *t,
                        _ => return None,
                    };
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(elem_ty);
                    let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes() as u64;
                    let idx_val = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::LocalGet,
                            SrkType::I64,
                            InstFlags(0),
                            0,
                            0,
                            idx_local.index() as u32,
                        ),
                    );
                    let byte_delta = if elem_stride == 1 {
                        idx_val
                    } else {
                        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                        self.func.const_u64.push(elem_stride);
                        let stride_val = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                        );
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                Opcode::Mul,
                                SrkType::I64,
                                InstFlags(InstFlags::COMMUTATIVE),
                                idx_val,
                                stride_val,
                                0,
                            ),
                        )
                    };
                    let addr_i64 = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), addr, 0, 0),
                    );
                    let sum_i64 = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::Add,
                            SrkType::I64,
                            InstFlags(InstFlags::COMMUTATIVE),
                            addr_i64,
                            byte_delta,
                            0,
                        ),
                    );
                    addr = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, SrkType::RawPtr, InstFlags(0), sum_i64, 0, 0),
                    );
                    cur_ty = elem_ty;
                }
                ProjectionElem::ConstantIndex {
                    offset,
                    min_length: _,
                    from_end: false,
                } => {
                    let elem_ty = match cur_ty.kind() {
                        TyKind::Array(t, _) | TyKind::Slice(t) => *t,
                        _ => return None,
                    };
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(elem_ty);
                    let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes();
                    let delta = u32::try_from(offset.checked_mul(elem_stride)?).ok()?;
                    const_off = const_off.checked_add(delta)?;
                    cur_ty = elem_ty;
                }
                _ => return None,
            }
        }
        Some((addr, const_off, cur_ty))
    }

    fn lower_place_read(&mut self, blk_idx: usize, place: &Place<'tcx>) -> u32 {
        let local_idx = place.local.index() as u32;
        let base_ty = self.body.local_decls[place.local].ty;
        let base_srk = ty_to_srk(base_ty);
        if place.projection.is_empty() {
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::LocalGet, base_srk, InstFlags(0), 0, 0, local_idx),
            );
            attach_type_facts(self.tcx, &mut self.func, v, base_ty);
            return v;
        }
        if let Some((addr, const_off, elem_ty)) = self.resolve_deref_place_addr(blk_idx, place) {
            let (lop, lty) = load_op_for_ty(elem_ty);
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), addr, 0, const_off),
            );
            attach_type_facts(self.tcx, &mut self.func, v, elem_ty);
            return v;
        }
        self.tcx.dcx().fatal(format!(
            "SRK backend does not yet support reading projected place {place:?}"
        ));
    }

    fn lower_operand(&mut self, blk_idx: usize, op: &Operand<'tcx>) -> u32 {
        match op {
            Operand::Copy(place) | Operand::Move(place) => self.lower_place_read(blk_idx, place),
            Operand::Constant(c) => self.emit_const(blk_idx, &c.const_, c.ty()),
            Operand::RuntimeChecks(_) => self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 1),
            ),
        }
    }

    fn lower_rvalue(&mut self, blk_idx: usize, dest_ty: Ty<'tcx>, rv: &Rvalue<'tcx>) -> u32 {
        let out_ty = ty_to_srk(dest_ty);
        match rv {
            Rvalue::Use(op, _) => self.lower_operand(blk_idx, op),
            Rvalue::BinaryOp(op, operands) => {
                let (lhs, rhs) = &**operands;
                let mut l = self.lower_operand(blk_idx, lhs);
                let mut r = self.lower_operand(blk_idx, rhs);
                let l_ty = self.monomorphize(lhs.ty(self.body, self.tcx));
                let r_ty = self.monomorphize(rhs.ty(self.body, self.tcx));
                if *op == BinOp::Offset {
                    let pointee_ty = l_ty.builtin_deref(true).unwrap_or_else(|| {
                        self.tcx
                            .dcx()
                            .fatal(format!("SRK backend BinOp::Offset on non-pointer type {l_ty}"))
                    });
                    let layout_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                        .as_query_input(pointee_ty);
                    let stride = self
                        .tcx
                        .layout_of(layout_env)
                        .map(|lay| lay.size.bytes())
                        .unwrap_or_else(|_| {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend failed to compute layout for BinOp::Offset pointee {pointee_ty}"
                            ))
                        });
                    let l_i64 = if ty_to_srk(l_ty) == SrkType::I64 {
                        l
                    } else {
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), l, 0, 0),
                        )
                    };
                    let r_i64 = match ty_to_srk(r_ty) {
                        SrkType::I64 => r,
                        SrkType::I32 => self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                if is_signed_ty(r_ty) {
                                    Opcode::Sext
                                } else {
                                    Opcode::Zext
                                },
                                SrkType::I64,
                                InstFlags(0),
                                r,
                                0,
                                0,
                            ),
                        ),
                        _ => self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), r, 0, 0),
                        ),
                    };
                    let byte_delta = if stride == 1 {
                        r_i64
                    } else {
                        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                        self.func.const_u64.push(stride);
                        let stride_v = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                        );
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                Opcode::Mul,
                                SrkType::I64,
                                InstFlags(InstFlags::COMMUTATIVE),
                                r_i64,
                                stride_v,
                                0,
                            ),
                        )
                    };
                    let sum = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::Add,
                            SrkType::I64,
                            InstFlags(InstFlags::COMMUTATIVE),
                            l_i64,
                            byte_delta,
                            0,
                        ),
                    );
                    let res = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, out_ty, InstFlags(0), sum, 0, 0),
                    );
                    attach_type_facts(self.tcx, &mut self.func, res, dest_ty);
                    return res;
                }
                if matches!(
                    op,
                    BinOp::Cmp
                        | BinOp::AddWithOverflow
                        | BinOp::SubWithOverflow
                        | BinOp::MulWithOverflow
                ) {
                    self.tcx
                        .dcx()
                        .fatal(format!("SRK backend does not yet support binary op {op:?}"));
                }
                let (srk_op, flags) = binop_to_srk(*op, is_signed_ty(l_ty), is_float_ty(l_ty));
                let is_int_arith = matches!(
                    srk_op,
                    Opcode::Add
                        | Opcode::Sub
                        | Opcode::Mul
                        | Opcode::Sdiv
                        | Opcode::Udiv
                        | Opcode::BitAnd
                        | Opcode::BitOr
                        | Opcode::BitXor
                );
                let mut inst_ty = out_ty;
                if is_int_arith {
                    let l_srk = ty_to_srk(l_ty);
                    let r_srk = ty_to_srk(r_ty);
                    let arith_ty = if matches!(l_srk, SrkType::I64 | SrkType::RawPtr)
                        || matches!(r_srk, SrkType::I64 | SrkType::RawPtr)
                        || matches!(out_ty, SrkType::I64 | SrkType::RawPtr)
                    {
                        SrkType::I64
                    } else {
                        SrkType::I32
                    };
                    if l_srk != arith_ty {
                        let cop = if l_srk == SrkType::I32 && arith_ty == SrkType::I64 {
                            if is_signed_ty(l_ty) { Opcode::Sext } else { Opcode::Zext }
                        } else if l_srk == SrkType::I64 && arith_ty == SrkType::I32 {
                            Opcode::Trunc
                        } else {
                            Opcode::Bitcast
                        };
                        l = self.func.emit_inst(blk_idx, SrkInst::new(cop, arith_ty, InstFlags(0), l, 0, 0));
                    }
                    if r_srk != arith_ty {
                        let cop = if r_srk == SrkType::I32 && arith_ty == SrkType::I64 {
                            if is_signed_ty(r_ty) { Opcode::Sext } else { Opcode::Zext }
                        } else if r_srk == SrkType::I64 && arith_ty == SrkType::I32 {
                            Opcode::Trunc
                        } else {
                            Opcode::Bitcast
                        };
                        r = self.func.emit_inst(blk_idx, SrkInst::new(cop, arith_ty, InstFlags(0), r, 0, 0));
                    }
                    inst_ty = arith_ty;
                }
                let mut v = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(srk_op, inst_ty, InstFlags(flags), l, r, 0),
                );
                if inst_ty != out_ty {
                    v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, out_ty, InstFlags(0), v, 0, 0),
                    );
                }
                attach_type_facts(self.tcx, &mut self.func, v, dest_ty);
                v
            }
            Rvalue::UnaryOp(uop, op) => {
                let src = self.lower_operand(blk_idx, op);
                let v = match uop {
                    UnOp::Not => {
                        let c = if out_ty == SrkType::I64 {
                            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                            self.func.const_u64.push(u64::MAX);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                            )
                        } else {
                            let mask = if dest_ty.is_bool() { 1u32 } else { u32::MAX };
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::ConstI32, out_ty, InstFlags(0), 0, 0, mask),
                            )
                        };
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::BitXor, out_ty, InstFlags(InstFlags::COMMUTATIVE), src, c, 0),
                        )
                    }
                    UnOp::Neg => {
                        if is_float_ty(dest_ty) {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Fneg, out_ty, InstFlags(0), src, 0, 0),
                            )
                        } else {
                            let z = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::ConstI32, out_ty, InstFlags(0), 0, 0, 0),
                            );
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Sub, out_ty, InstFlags(0), z, src, 0),
                            )
                        }
                    }
                    UnOp::PtrMetadata => {
                        self.tcx
                            .dcx()
                            .fatal("SRK backend does not yet support UnOp::PtrMetadata (fat pointers)");
                    }
                };
                attach_type_facts(self.tcx, &mut self.func, v, dest_ty);
                v
            }
            Rvalue::Cast(cast_kind, op, target_ty) => {
                let src = self.lower_operand(blk_idx, op);
                let src_ty = self.monomorphize(op.ty(self.body, self.tcx));
                let mono_target = self.monomorphize(*target_ty);
                let src_srk = ty_to_srk(src_ty);
                let dst_srk = ty_to_srk(mono_target);
                match cast_kind {
                    CastKind::IntToFloat => {
                        let cop = if is_signed_ty(src_ty) {
                            Opcode::FcvtFromSint
                        } else {
                            Opcode::FcvtFromUint
                        };
                        let v = self
                            .func
                            .emit_inst(blk_idx, SrkInst::new(cop, dst_srk, InstFlags(0), src, 0, 0));
                        v
                    }
                    CastKind::FloatToInt => {
                        let cop = if is_signed_ty(mono_target) {
                            Opcode::FcvtToSintSat
                        } else {
                            Opcode::FcvtToUintSat
                        };
                        let v = self
                            .func
                            .emit_inst(blk_idx, SrkInst::new(cop, dst_srk, InstFlags(0), src, 0, 0));
                        attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                        v
                    }
                    CastKind::FloatToFloat => {
                        if src_srk == dst_srk {
                            src
                        } else if src_srk == SrkType::F32 && dst_srk == SrkType::F64 {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Fpromote, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        } else {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Fdemote, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        }
                    }
                    CastKind::IntToInt
                    | CastKind::PtrToPtr
                    | CastKind::PointerExposeProvenance
                    | CastKind::PointerWithExposedProvenance
                    | CastKind::Transmute
                    | CastKind::FnPtrToPtr => {
                        if src_srk == dst_srk {
                            src
                        } else if matches!((src_srk, dst_srk), (SrkType::I32, SrkType::I64)) {
                            let cast_op = if is_signed_ty(src_ty) {
                                Opcode::Sext
                            } else {
                                Opcode::Zext
                            };
                            let v = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(cast_op, dst_srk, InstFlags(0), src, 0, 0),
                            );
                            attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                            v
                        } else if matches!((src_srk, dst_srk), (SrkType::I64, SrkType::I32)) {
                            let v = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Trunc, dst_srk, InstFlags(0), src, 0, 0),
                            );
                            attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                            v
                        } else {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Bitcast, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        }
                    }
                    other => {
                        self.tcx.dcx().fatal(format!(
                            "SRK backend does not yet support cast {other:?} from {src_ty} to {mono_target}"
                        ));
                    }
                }
            }
            Rvalue::Ref(_, _, place) | Rvalue::RawPtr(_, place) => {
                if let Some((addr, const_off, _)) = self.resolve_deref_place_addr(blk_idx, place) {
                    let base = if const_off == 0 {
                        addr
                    } else {
                        let a_i64 = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), addr, 0, 0),
                        );
                        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                        self.func.const_u64.push(const_off as u64);
                        let o_val = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                        );
                        let sum = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                Opcode::Add,
                                SrkType::I64,
                                InstFlags(InstFlags::COMMUTATIVE),
                                a_i64,
                                o_val,
                                0,
                            ),
                        );
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::Bitcast, SrkType::RawPtr, InstFlags(0), sum, 0, 0),
                        )
                    };
                    attach_type_facts(self.tcx, &mut self.func, base, dest_ty);
                    base
                } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                    let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                    attach_type_facts(self.tcx, &mut self.func, addr, dest_ty);
                    addr
                } else {
                    let base = self.locals.get(&place.local).copied().unwrap_or(0);
                    attach_type_facts(self.tcx, &mut self.func, base, dest_ty);
                    base
                }
            }
            Rvalue::Discriminant(place) => {
                let v = if let Some((addr, const_off, elem_ty)) =
                    self.resolve_deref_place_addr(blk_idx, place)
                {
                    let (lop, lty) = load_op_for_ty(elem_ty);
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), addr, 0, const_off),
                    )
                } else {
                    let local_idx = place.local.index() as u32;
                    let base_ty = self.body.local_decls[place.local].ty;
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::LocalGet, ty_to_srk(base_ty), InstFlags(0), 0, 0, local_idx),
                    )
                };
                if self.func.insts.last().map(|i| i.ty) != Some(out_ty) && out_ty != SrkType::Void {
                    let cast_op = match out_ty {
                        SrkType::I32 => Opcode::Trunc,
                        SrkType::I64 => Opcode::Zext,
                        _ => Opcode::Bitcast,
                    };
                    self.func
                        .emit_inst(blk_idx, SrkInst::new(cast_op, out_ty, InstFlags(0), v, 0, 0))
                } else {
                    v
                }
            }
            _ => {
                self.tcx.dcx().fatal(format!(
                    "SRK backend does not yet support rvalue {rv:?} of type {dest_ty}"
                ));
            }
        }
    }

    fn lower_body(&mut self) {
        self.collect_stack_slots();
        let num_blocks = self.body.basic_blocks.len();
        self.func.blocks.resize(num_blocks, SrkBlock::default());

        // Emit entry block parameters for function arguments (MIR locals 1..=arg_count)
        // and store each into its corresponding local slot so multi-block CFG merges
        // stay sound (promoted to SSA by Hourglass `ssa_promote.zig`).
        let arg_count = self.body.arg_count;
        let mut arg_vals = Vec::with_capacity(arg_count);
        for arg_idx in 0..arg_count {
            let local = Local::from_usize(arg_idx + 1);
            let ty = self.body.local_decls[local].ty;
            let srk_ty = ty_to_srk(ty);
            let v = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::BlockParam, srk_ty, InstFlags(0), 0, 0, arg_idx as u32),
            );
            if arg_idx == 0 {
                self.func.blocks[0].param_start = v - 1;
            }
            self.func.blocks[0].param_count += 1;
            self.locals.insert(local, v);
            attach_type_facts(self.tcx, &mut self.func, v, ty);
            arg_vals.push((local, v));
        }
        for (local, v) in arg_vals {
            self.func.emit_inst(
                0,
                SrkInst::new(
                    Opcode::LocalSet,
                    SrkType::Void,
                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                    v,
                    0,
                    local.index() as u32,
                ),
            );
        }

        // Reserve linear-memory stack frame when address-taken locals or aggregates exist.
        if let Some(fp_local) = self.frame_base_local {
            let cur_sp = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::GlobalGet, SrkType::I64, InstFlags(0), 0, 0, SP_GLOBAL_ID),
            );
            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
            self.func.const_u64.push(self.frame_size as u64);
            let fsz_v = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
            );
            let new_sp = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), cur_sp, fsz_v, 0),
            );
            self.func.emit_inst(
                0,
                SrkInst::new(
                    Opcode::GlobalSet,
                    SrkType::Void,
                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                    new_sp,
                    0,
                    SP_GLOBAL_ID,
                ),
            );
            let fp_ptr = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::Bitcast, SrkType::RawPtr, InstFlags(0), new_sp, 0, 0),
            );
            self.func.emit_inst(
                0,
                SrkInst::new(
                    Opcode::LocalSet,
                    SrkType::Void,
                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                    fp_ptr,
                    0,
                    fp_local,
                ),
            );
        }

        for (bb, bb_data) in self.body.basic_blocks.iter_enumerated() {
            let blk_idx = bb.index();
            for stmt in &bb_data.statements {
                match &stmt.kind {
                    StatementKind::SetDiscriminant { place, variant_index } => {
                        let place_ty =
                            self.monomorphize(place.ty(&self.body.local_decls, self.tcx).ty);
                        let discr_u64: u64 = place_ty
                            .discriminant_for_variant(self.tcx, *variant_index)
                            .map(|d| d.val as u64)
                            .unwrap_or(variant_index.as_u32() as u64);
                        let c = if discr_u64 <= u32::MAX as u64 {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::ConstI32,
                                    SrkType::I32,
                                    InstFlags(0),
                                    0,
                                    0,
                                    discr_u64 as u32,
                                ),
                            )
                        } else {
                            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                            self.func.const_u64.push(discr_u64);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::ConstI64,
                                    SrkType::I64,
                                    InstFlags(0),
                                    0,
                                    0,
                                    cidx,
                                ),
                            )
                        };
                        if let Some((addr, const_off, elem_ty)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            let sop = store_op_for_ty(elem_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    addr,
                                    c,
                                    const_off,
                                ),
                            );
                        } else {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LocalSet,
                                    SrkType::Void,
                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                    c,
                                    0,
                                    place.local.index() as u32,
                                ),
                            );
                        }
                    }
                    StatementKind::Assign(assign) => {
                    let (place, rvalue) = &**assign;
                    if let Rvalue::Aggregate(_, operands) = rvalue {
                        let dest_ty = self.body.local_decls[place.local].ty;
                        if let Some((addr, const_off, elem_ty)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            self.emit_aggregate_stores(blk_idx, addr, const_off, elem_ty, operands);
                            continue;
                        }
                        if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                            self.emit_aggregate_stores(blk_idx, addr, 0, dest_ty, operands);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LocalSet,
                                    SrkType::Void,
                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                    addr,
                                    0,
                                    place.local.index() as u32,
                                ),
                            );
                            continue;
                        }
                    }
                    if let Some((addr, const_off, elem_ty)) =
                        self.resolve_deref_place_addr(blk_idx, place)
                    {
                        let val = self.lower_rvalue(blk_idx, elem_ty, rvalue);
                        if val != 0 {
                            let sop = store_op_for_ty(elem_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    addr,
                                    val,
                                    const_off,
                                ),
                            );
                        }
                    } else {
                        if !place.projection.is_empty() {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend does not yet support assigning to projected place {place:?}"
                            ));
                        }
                        let dest_ty = self.body.local_decls[place.local].ty;
                        let v = self.lower_rvalue(blk_idx, dest_ty, rvalue);
                        if v != 0 {
                            self.locals.insert(place.local, v);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LocalSet,
                                    SrkType::Void,
                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                    v,
                                    0,
                                    place.local.index() as u32,
                                ),
                            );
                        }
                    }
                    }
                    _ => {}
                }
            }

            if let Some(term) = &bb_data.terminator {
                self.lower_terminator(blk_idx, bb, &term.kind);
            } else if self.func.blocks[blk_idx].inst_count == 0 {
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::Trap,
                        SrkType::Void,
                        InstFlags(
                            InstFlags::IS_TERMINATOR
                                | InstFlags::CAN_FAULT
                                | InstFlags::HAS_SIDE_EFFECT,
                        ),
                        0,
                        0,
                        0,
                    ),
                );
            }
        }

        let extra = usize::from(self.frame_base_local.is_some());
        self.func.local_count =
            u16::try_from(self.body.local_decls.len() + extra).unwrap_or(u16::MAX);
        self.func.sort_facts();
    }

    fn lower_terminator(&mut self, blk_idx: usize, _bb: BasicBlock, kind: &TerminatorKind<'tcx>) {
        match kind {
            TerminatorKind::Goto { target } => {
                let t = target.index() as u32;
                self.func.blocks[blk_idx].succ_count = 1;
                self.func.blocks[blk_idx].succ0 = t + 1;
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::Br,
                        SrkType::Void,
                        InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                        0,
                        0,
                        t,
                    ),
                );
            }
            TerminatorKind::SwitchInt { discr, targets } => {
                let cond = self.lower_operand(blk_idx, discr);
                let discr_ty = self.monomorphize(discr.ty(self.body, self.tcx));
                let discr_srk = ty_to_srk(discr_ty);
                let otherwise = targets.otherwise().index() as u32;
                let values: Vec<_> = targets.iter().collect();
                if values.len() == 1 && (values[0].0 == 0 || values[0].0 == 1) {
                    let (true_t, false_t) = if values[0].0 == 0 {
                        (otherwise, values[0].1.index() as u32)
                    } else {
                        (values[0].1.index() as u32, otherwise)
                    };
                    self.func.blocks[blk_idx].succ_count = 2;
                    self.func.blocks[blk_idx].succ0 = true_t + 1;
                    self.func.blocks[blk_idx].succ1 = false_t + 1;
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::BrIf,
                            SrkType::Void,
                            InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                            cond,
                            0,
                            true_t,
                        ),
                    );
                } else {
                    // Sound comparison chain for sparse, signed, non-zero-based, or wide switches.
                    let mut cur_blk = blk_idx;
                    for (idx, (val, tgt)) in values.iter().enumerate() {
                        let case_target = tgt.index() as u32;
                        let is_last = idx + 1 == values.len();
                        let next_blk = if is_last {
                            otherwise as usize
                        } else {
                            let nb = self.func.blocks.len();
                            self.func.blocks.push(SrkBlock::default());
                            nb
                        };
                        let case_const = if discr_srk == SrkType::I64 {
                            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                            self.func.const_u64.push(*val as u64);
                            self.func.emit_inst(
                                cur_blk,
                                SrkInst::new(
                                    Opcode::ConstI64,
                                    SrkType::I64,
                                    InstFlags(0),
                                    0,
                                    0,
                                    cidx,
                                ),
                            )
                        } else {
                            self.func.emit_inst(
                                cur_blk,
                                SrkInst::new(
                                    Opcode::ConstI32,
                                    SrkType::I32,
                                    InstFlags(0),
                                    0,
                                    0,
                                    *val as u32,
                                ),
                            )
                        };
                        let cmp = self.func.emit_inst(
                            cur_blk,
                            SrkInst::new(
                                Opcode::IcmpEq,
                                SrkType::I32,
                                InstFlags(InstFlags::COMMUTATIVE),
                                cond,
                                case_const,
                                0,
                            ),
                        );
                        self.func.blocks[cur_blk].succ_count = 2;
                        self.func.blocks[cur_blk].succ0 = case_target + 1;
                        self.func.blocks[cur_blk].succ1 = (next_blk as u32) + 1;
                        self.func.emit_inst(
                            cur_blk,
                            SrkInst::new(
                                Opcode::BrIf,
                                SrkType::Void,
                                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                                cmp,
                                0,
                                case_target,
                            ),
                        );
                        cur_blk = next_blk;
                    }
                    if values.is_empty() {
                        self.func.blocks[blk_idx].succ_count = 1;
                        self.func.blocks[blk_idx].succ0 = otherwise + 1;
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                Opcode::Br,
                                SrkType::Void,
                                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                                0,
                                0,
                                otherwise,
                            ),
                        );
                    }
                }
            }
            TerminatorKind::Call {
                func: callee,
                args,
                destination,
                target,
                ..
            } => {
                let arg_start = u32::try_from(self.func.arg_pool.len()).unwrap_or(0);
                let mut lowered_args = Vec::with_capacity(args.len());
                for arg in args {
                    let av = self.lower_operand(blk_idx, &arg.node);
                    lowered_args.push(av);
                    self.func.arg_pool.push(av);
                }
                let ret_ty = ty_to_srk(self.body.local_decls[destination.local].ty);

                let intrinsic_op: Option<Opcode> = if let Operand::Constant(c) = callee {
                    if let TyKind::FnDef(def_id, _) = c.ty().kind() {
                        let name = self.tcx.item_name(*def_id);
                        match name.as_str() {
                            "cttz" | "cttz_nonzero" => Some(Opcode::Ctz),
                            "ctlz" | "ctlz_nonzero" => Some(Opcode::Clz),
                            "ctpop" => Some(Opcode::Popcnt),
                            "bswap" => Some(Opcode::Bswap),
                            "transmute" => Some(Opcode::Bitcast),
                            "copy_nonoverlapping" | "copy" => Some(Opcode::LinMemoryCopy),
                            "write_bytes" => Some(Opcode::LinMemoryFill),
                            _ => None,
                        }
                    } else {
                        None
                    }
                } else {
                    None
                };

                let ret_val = if let Some(iop) = intrinsic_op {
                    // Roll back unused arg_pool entries for inline intrinsic ops.
                    self.func.arg_pool.truncate(arg_start as usize);
                    let a0 = lowered_args.first().copied().unwrap_or(0);
                    let a1 = lowered_args.get(1).copied().unwrap_or(0);
                    let aux = if matches!(iop, Opcode::LinMemoryCopy | Opcode::LinMemoryFill) {
                        lowered_args.get(2).copied().unwrap_or(0)
                    } else {
                        0
                    };
                    let flags = if matches!(iop, Opcode::LinMemoryCopy | Opcode::LinMemoryFill) {
                        InstFlags::HAS_SIDE_EFFECT
                    } else {
                        0
                    };
                    self.func
                        .emit_inst(blk_idx, SrkInst::new(iop, ret_ty, InstFlags(flags), a0, a1, aux))
                } else {
                    let (op, target_id, indirect_callee) = if let Operand::Constant(c) = callee {
                        let callee_ty = self.monomorphize(c.ty());
                        if let TyKind::FnDef(def_id, substs) = callee_ty.kind() {
                            if substs.has_param() {
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend encountered unmonomorphized call to {def_id:?}"
                                ));
                            }
                            let resolved = Instance::try_resolve(
                                self.tcx,
                                rustc_middle::ty::TypingEnv::fully_monomorphized(),
                                *def_id,
                                substs,
                            );
                            match resolved {
                                Ok(Some(inst)) => {
                                    if let Some(&fid) = self.fn_ids.get(&inst) {
                                        (Opcode::Call, fid as u16, 0)
                                    } else {
                                        self.tcx.dcx().fatal(format!(
                                            "SRK backend could not find lowered callee {inst:?} (cross-crate/import calls not yet supported)"
                                        ));
                                    }
                                }
                                _ => {
                                    self.tcx.dcx().fatal(format!(
                                        "SRK backend failed to resolve call target {def_id:?}"
                                    ));
                                }
                            }
                        } else {
                            let fn_ptr_val = self.lower_operand(blk_idx, callee);
                            (Opcode::CallIndirect, 0, fn_ptr_val)
                        }
                    } else {
                        let fn_ptr_val = self.lower_operand(blk_idx, callee);
                        (Opcode::CallIndirect, 0, fn_ptr_val)
                    };

                    let span_idx = u32::try_from(self.func.call_spans.len()).unwrap_or(0);
                    self.func.call_spans.push(CallArgsSpan {
                        start: arg_start,
                        count: u16::try_from(args.len()).unwrap_or(u16::MAX),
                        target_id,
                    });
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            op,
                            ret_ty,
                            InstFlags(InstFlags::IS_SAFEPOINT | InstFlags::HAS_SIDE_EFFECT),
                            indirect_callee,
                            0,
                            span_idx,
                        ),
                    )
                };
                if ret_ty != SrkType::Void {
                    self.locals.insert(destination.local, ret_val);
                    attach_type_facts(
                        self.tcx,
                        &mut self.func,
                        ret_val,
                        self.body.local_decls[destination.local].ty,
                    );
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::LocalSet,
                            SrkType::Void,
                            InstFlags(InstFlags::HAS_SIDE_EFFECT),
                            ret_val,
                            0,
                            destination.local.index() as u32,
                        ),
                    );
                }
                if let Some(next_bb) = target {
                    let t = next_bb.index() as u32;
                    self.func.blocks[blk_idx].succ_count = 1;
                    self.func.blocks[blk_idx].succ0 = t + 1;
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::Br,
                            SrkType::Void,
                            InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                            0,
                            0,
                            t,
                        ),
                    );
                } else {
                    // Diverging call (`-> !`): terminate block explicitly with `trap`.
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::Trap,
                            SrkType::Void,
                            InstFlags(
                                InstFlags::IS_TERMINATOR
                                    | InstFlags::CAN_FAULT
                                    | InstFlags::HAS_SIDE_EFFECT,
                            ),
                            0,
                            0,
                            0,
                        ),
                    );
                }
            }
            TerminatorKind::Return => {
                if let Some(fp_local) = self.frame_base_local {
                    let fp_ptr = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::LocalGet, SrkType::RawPtr, InstFlags(0), 0, 0, fp_local),
                    );
                    let fp_i64 = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), fp_ptr, 0, 0),
                    );
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                    self.func.const_u64.push(self.frame_size as u64);
                    let fsz_v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                    );
                    let restored_sp = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::Add,
                            SrkType::I64,
                            InstFlags(InstFlags::COMMUTATIVE),
                            fp_i64,
                            fsz_v,
                            0,
                        ),
                    );
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::GlobalSet,
                            SrkType::Void,
                            InstFlags(InstFlags::HAS_SIDE_EFFECT),
                            restored_sp,
                            0,
                            SP_GLOBAL_ID,
                        ),
                    );
                }
                let ret_ty = ty_to_srk(self.body.local_decls[Local::from_usize(0)].ty);
                let ret_val = if ret_ty == SrkType::Void {
                    0
                } else {
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::LocalGet, ret_ty, InstFlags(0), 0, 0, 0),
                    )
                };
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::Ret,
                        SrkType::Void,
                        InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                        ret_val,
                        0,
                        0,
                    ),
                );
            }
            TerminatorKind::Assert {
                cond,
                expected,
                target,
                ..
            } => {
                let cond_val = self.lower_operand(blk_idx, cond);
                let trap_idx = self.ensure_trap_block() as u32;
                let ok_idx = target.index() as u32;
                let (true_t, false_t) = if *expected {
                    (ok_idx, trap_idx)
                } else {
                    (trap_idx, ok_idx)
                };
                self.func.blocks[blk_idx].succ_count = 2;
                self.func.blocks[blk_idx].succ0 = true_t + 1;
                self.func.blocks[blk_idx].succ1 = false_t + 1;
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::BrIf,
                        SrkType::Void,
                        InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                        cond_val,
                        0,
                        true_t,
                    ),
                );
            }
            TerminatorKind::Unreachable
            | TerminatorKind::UnwindResume
            | TerminatorKind::UnwindTerminate(_) => {
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::Trap,
                        SrkType::Void,
                        InstFlags(
                            InstFlags::IS_TERMINATOR
                                | InstFlags::CAN_FAULT
                                | InstFlags::HAS_SIDE_EFFECT,
                        ),
                        0,
                        0,
                        0,
                    ),
                );
            }
            other => {
                self.tcx
                    .dcx()
                    .fatal(format!("SRK backend does not yet support terminator {other:?}"));
            }
        }
    }
}

enum ResolvedAlloc {
    DataOffset(u32),
    DataSymbol(u32),
    FuncSlot(u32),
}

fn resolve_alloc_id<'tcx>(
    tcx: TyCtxt<'tcx>,
    target_id: AllocId,
    fn_ids: &FxHashMap<Instance<'tcx>, u32>,
    func_table: &mut FuncTableBuilder,
    static_offsets: &mut FxHashMap<AllocId, u32>,
    data_slab: &mut Vec<u8>,
    data_slab_align: &mut u32,
    static_symbol_indices: &mut FxHashMap<AllocId, u32>,
    symbols: &mut Vec<Symbol>,
    link_fixups: &mut Vec<LinkFixup>,
) -> Option<ResolvedAlloc> {
    if let Some(&symbol_idx) = static_symbol_indices.get(&target_id) {
        return Some(ResolvedAlloc::DataSymbol(symbol_idx));
    }
    if let Some(&target_off) = static_offsets.get(&target_id) {
        return Some(ResolvedAlloc::DataOffset(target_off));
    }
    let global = tcx.try_get_global_alloc(target_id)?;
    match global {
        GlobalAlloc::Function { instance, .. } => fn_ids
            .get(&instance)
            .map(|&fid| ResolvedAlloc::FuncSlot(func_table.intern(fid))),
        GlobalAlloc::Static(did) => {
            let sid = tcx.reserve_and_set_static_alloc(did);
            if let Some(&symbol_idx) = static_symbol_indices.get(&sid) {
                return Some(ResolvedAlloc::DataSymbol(symbol_idx));
            }
            if let Some(&offset) = static_offsets.get(&sid) {
                return Some(ResolvedAlloc::DataOffset(offset));
            }
            let name = tcx.symbol_name(Instance::mono(tcx, did)).name.to_owned();
            let symbol_idx = if let Some(index) = symbols
                .iter()
                .position(|symbol| symbol.kind == SymbolKind::DataImport && symbol.name == name)
            {
                u32::try_from(index).ok()?
            } else {
                let index = u32::try_from(symbols.len()).ok()?;
                symbols.push(Symbol {
                    kind: SymbolKind::DataImport,
                    flags: 0,
                    target_idx: 0,
                    name,
                });
                index
            };
            static_symbol_indices.insert(sid, symbol_idx);
            Some(ResolvedAlloc::DataSymbol(symbol_idx))
        }
        GlobalAlloc::Memory(mem) => {
            let mb = mem.inner();
            let b = mb.inspect_with_uninit_and_ptr_outside_interpreter(0..mb.len());
            let align_u32 = u32::try_from(mb.align.bytes())
                .unwrap_or_else(|_| tcx.dcx().fatal("SRK allocation alignment exceeds u32"));
            if align_u32 > *data_slab_align {
                *data_slab_align = align_u32;
            }
            let align = align_u32 as usize;
            let rem = data_slab.len() % align;
            if rem != 0 {
                data_slab.resize(data_slab.len() + (align - rem), 0);
            }
            let off = u32::try_from(data_slab.len())
                .unwrap_or_else(|_| tcx.dcx().fatal("SRK data slab exceeds u32"));
            data_slab.extend_from_slice(b);
            // Insert before recursing to avoid cycles on self-referential allocations.
            static_offsets.insert(target_id, off);
            for (ptr_off, prov) in mb.provenance().ptrs().iter() {
                let width = target_pointer_width(tcx);
                let relative_pos = usize::try_from(ptr_off.bytes())
                    .unwrap_or_else(|_| tcx.dcx().fatal("SRK pointer offset exceeds usize"));
                let relative_end = relative_pos
                    .checked_add(usize::from(width))
                    .unwrap_or_else(|| tcx.dcx().fatal("SRK pointer range overflows usize"));
                if relative_end > mb.len() {
                    tcx.dcx()
                        .fatal("SRK pointer initializer extends past its allocation");
                }
                let byte_pos = (off as usize) + relative_pos;
                let end = byte_pos.checked_add(usize::from(width)).unwrap_or_else(|| {
                    tcx.dcx()
                        .fatal("SRK pointer initializer range overflows usize")
                });
                if end > data_slab.len() {
                    tcx.dcx()
                        .fatal("SRK pointer initializer extends past its allocation");
                }
                let target_id = prov.alloc_id();
                let res = resolve_alloc_id(
                    tcx,
                    target_id,
                    fn_ids,
                    func_table,
                    static_offsets,
                    data_slab,
                    data_slab_align,
                    static_symbol_indices,
                    symbols,
                    link_fixups,
                )
                .unwrap_or_else(|| {
                    tcx.dcx().fatal(format!(
                        "SRK could not resolve pointer target {target_id:?}"
                    ))
                });
                let (target, target_idx) = match res {
                    ResolvedAlloc::DataOffset(offset) => (LinkFixupTarget::SlabOffset, offset),
                    ResolvedAlloc::DataSymbol(symbol_idx) => {
                        (LinkFixupTarget::DataSymbol, symbol_idx)
                    }
                    ResolvedAlloc::FuncSlot(slot) => (LinkFixupTarget::FuncTableSlot, slot),
                };
                let existing = match width {
                    4 => u64::from(u32::from_le_bytes(
                        data_slab[byte_pos..end].try_into().unwrap(),
                    )),
                    8 => u64::from_le_bytes(data_slab[byte_pos..end].try_into().unwrap()),
                    _ => unreachable!("target_pointer_width only returns supported widths"),
                };
                let addend = i64::try_from(existing).unwrap_or_else(|_| {
                    tcx.dcx()
                        .fatal("SRK pointer initializer addend exceeds i64")
                });
                data_slab[byte_pos..end].fill(0);
                link_fixups.push(LinkFixup {
                    source: LinkFixupSource::DataSlab,
                    width,
                    target,
                    source_func_id: 0,
                    source_idx: u32::try_from(byte_pos).unwrap_or_else(|_| {
                        tcx.dcx().fatal("SRK data slab source offset exceeds u32")
                    }),
                    target_idx,
                    addend,
                });
            }
            Some(ResolvedAlloc::DataOffset(off))
        }
        _ => None,
    }
}

pub fn lower_crate<'tcx>(tcx: TyCtxt<'tcx>) -> SrkModule {
    let partitions = tcx.collect_and_partition_mono_items(());
    let mut fn_ids: FxHashMap<Instance<'tcx>, u32> = FxHashMap::default();
    let mut fn_items: Vec<(Instance<'tcx>, String, u32)> = Vec::new();
    let mut static_items = Vec::new();

    for cgu in partitions.codegen_units {
        for (mono_item, _data) in cgu.items() {
            match *mono_item {
                MonoItem::Fn(instance) => {
                    let sym = tcx.symbol_name(instance).name.to_owned();
                    let id = u32::try_from(fn_items.len())
                        .unwrap_or_else(|_| tcx.dcx().fatal("SRK function count exceeds u32"));
                    fn_ids.insert(instance, id);
                    fn_items.push((instance, sym, id));
                }
                MonoItem::Static(def_id) => {
                    static_items.push(def_id);
                }
                MonoItem::GlobalAsm(_) => {
                    tcx.dcx()
                        .err("global_asm! is not supported by relocation-free SRK backend");
                }
            }
        }
    }

    let mut slab = DataSlabBuilder::new();
    let mut func_table = FuncTableBuilder::new();
    let mut symbols = Vec::new();
    let mut static_offsets: FxHashMap<AllocId, u32> = FxHashMap::default();
    let mut static_symbol_indices: FxHashMap<AllocId, u32> = FxHashMap::default();
    let mut static_allocs: Vec<(AllocId, u32, ConstAllocation<'tcx>)> = Vec::new();

    // Pass 1: reserve aligned slab space for every static initializer and record AllocId -> offset.
    for def_id in static_items {
        let name = tcx.symbol_name(Instance::mono(tcx, def_id)).name.to_owned();
        let alloc = tcx.eval_static_initializer(def_id).unwrap_or_else(|_| {
            tcx.dcx()
                .fatal(format!("SRK failed to evaluate static initializer {name}"))
        });
        let inner = alloc.inner();
        let bytes = inner.inspect_with_uninit_and_ptr_outside_interpreter(0..inner.len());
        let align = u32::try_from(inner.align.bytes())
            .unwrap_or_else(|_| tcx.dcx().fatal("SRK static alignment exceeds u32"));
        let off = slab.alloc_bytes(bytes, align);
        let alloc_id = tcx.reserve_and_set_static_alloc(def_id);
        static_offsets.insert(alloc_id, off);
        static_allocs.push((alloc_id, off, alloc));
        let symbol_idx = u32::try_from(symbols.len())
            .unwrap_or_else(|_| tcx.dcx().fatal("SRK symbol count exceeds u32"));
        static_symbol_indices.insert(alloc_id, symbol_idx);
        symbols.push(Symbol {
            kind: SymbolKind::DataExport,
            flags: 0,
            target_idx: off,
            name,
        });
    }

    let (mut data_slab, mut data_slab_align, mut link_fixups) = slab.finish();

    // Pass 2: record static-to-static / static-to-fn references as link fixups.
    for (_alloc_id, base_off, alloc) in &static_allocs {
        let inner = alloc.inner();
        for (ptr_off, prov) in inner.provenance().ptrs().iter() {
            let width = target_pointer_width(tcx);
            let relative_pos = usize::try_from(ptr_off.bytes())
                .unwrap_or_else(|_| tcx.dcx().fatal("SRK static pointer offset exceeds usize"));
            let relative_end = relative_pos
                .checked_add(usize::from(width))
                .unwrap_or_else(|| tcx.dcx().fatal("SRK static pointer range overflows usize"));
            if relative_end > inner.len() {
                tcx.dcx()
                    .fatal("SRK static pointer extends past its allocation");
            }
            let byte_pos = (*base_off as usize) + relative_pos;
            let end = byte_pos
                .checked_add(usize::from(width))
                .unwrap_or_else(|| tcx.dcx().fatal("SRK static pointer range overflows usize"));
            if end > data_slab.len() {
                tcx.dcx()
                    .fatal("SRK static pointer extends past its allocation");
            }
            let target_id = prov.alloc_id();
            let resolved = resolve_alloc_id(
                tcx,
                target_id,
                &fn_ids,
                &mut func_table,
                &mut static_offsets,
                &mut data_slab,
                &mut data_slab_align,
                &mut static_symbol_indices,
                &mut symbols,
                &mut link_fixups,
            )
            .unwrap_or_else(|| {
                tcx.dcx().fatal(format!(
                    "SRK could not resolve static pointer target {target_id:?}"
                ))
            });
            let (target, target_idx) = match resolved {
                ResolvedAlloc::DataOffset(offset) => (LinkFixupTarget::SlabOffset, offset),
                ResolvedAlloc::DataSymbol(symbol_idx) => (LinkFixupTarget::DataSymbol, symbol_idx),
                ResolvedAlloc::FuncSlot(slot) => (LinkFixupTarget::FuncTableSlot, slot),
            };
            let existing = match width {
                4 => u64::from(u32::from_le_bytes(
                    data_slab[byte_pos..end].try_into().unwrap(),
                )),
                8 => u64::from_le_bytes(data_slab[byte_pos..end].try_into().unwrap()),
                _ => unreachable!("target_pointer_width only returns supported widths"),
            };
            let addend = i64::try_from(existing).unwrap_or_else(|_| {
                tcx.dcx()
                    .fatal("SRK static pointer initializer addend exceeds i64")
            });
            data_slab[byte_pos..end].fill(0);
            link_fixups.push(LinkFixup {
                source: LinkFixupSource::DataSlab,
                width,
                target,
                source_func_id: 0,
                source_idx: u32::try_from(byte_pos)
                    .unwrap_or_else(|_| tcx.dcx().fatal("SRK data slab source offset exceeds u32")),
                target_idx,
                addend,
            });
        }
    }

    let mut funcs = Vec::with_capacity(fn_items.len());
    for (instance, sym_name, id) in fn_items {
        let body = tcx.instance_mir(instance.def);
        let ret_ty = ty_to_srk(body.local_decls[Local::from_usize(0)].ty);
        let lowered_func = {
            let mut lowerer = FnLowerer {
                tcx,
                instance,
                body,
                func: SrkFunc::new(id, body.arg_count as u16, ret_ty),
                locals: FxHashMap::default(),
                stack_slots: FxHashMap::default(),
                frame_size: 0,
                frame_base_local: None,
                trap_block: None,
                fn_ids: &fn_ids,
                func_table: &mut func_table,
                data_slab: &mut data_slab,
                data_slab_align: &mut data_slab_align,
                static_offsets: &mut static_offsets,
                static_symbol_indices: &mut static_symbol_indices,
                symbols: &mut symbols,
                link_fixups: &mut link_fixups,
            };
            lowerer.lower_body();
            lowerer.func
        };
        funcs.push(lowered_func);
        symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: id,
            name: sym_name,
        });
    }

    SrkModule {
        flags: crate::wire::FLAG_DATA_SLAB_IN_LINEAR_MEM,
        data_slab_align,
        data_slab,
        func_table: func_table.finish(),
        host_imports: Vec::new(),
        symbols,
        link_fixups,
        funcs,
    }
}
