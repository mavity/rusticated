//! Direct monomorphized MIR -> SRK lowering with `ValueFact` propagation.

use rustc_data_structures::fx::FxHashMap;
use rustc_middle::mir::{
    BasicBlock, BinOp, Body, Const, Local, Operand, Place, ProjectionElem, Rvalue, StatementKind,
    TerminatorKind, UnOp,
};
use rustc_middle::mono::MonoItem;
use rustc_middle::ty::{FloatTy, Instance, IntTy, Ty, TyCtxt, TyKind, UintTy};

use crate::data_slab::{DataSlabBuilder, FuncTableBuilder};
use crate::wire::{
    BrTableSpan, CallArgsSpan, InstFlags, Opcode, SrkBlock, SrkFunc, SrkInst, SrkModule, SrkType,
    Symbol, SymbolKind, ValueFactFlags,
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

fn attach_type_facts(func: &mut SrkFunc, val_id: u32, ty: Ty<'_>) {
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
        TyKind::Uint(u) => {
            func.set_fact_flags(val_id, ValueFactFlags::NON_NEGATIVE);
            match u {
                UintTy::U8 => func.set_fact_range(val_id, 0, u8::MAX as i64),
                UintTy::U16 => func.set_fact_range(val_id, 0, u16::MAX as i64),
                UintTy::U32 | UintTy::U64 | UintTy::Usize | UintTy::U128 => {}
            }
        }
        TyKind::Int(i) => match i {
            IntTy::I8 => func.set_fact_range(val_id, i8::MIN as i64, i8::MAX as i64),
            IntTy::I16 => func.set_fact_range(val_id, i16::MIN as i64, i16::MAX as i64),
            IntTy::I32 => func.set_fact_range(val_id, i32::MIN as i64, i32::MAX as i64),
            IntTy::I64 | IntTy::Isize | IntTy::I128 => {}
        },
        TyKind::Adt(def, _) => {
            // Propagate non_null facts for `NonNull<T>` and `NonZero*` wrappers.
            let dbg = format!("{:?}", def.did());
            if dbg.contains("NonNull") || dbg.contains("NonZero") {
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
        BinOp::Offset | BinOp::Cmp => (Opcode::Add, 0),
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

struct FnLowerer<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    body: &'tcx Body<'tcx>,
    func: SrkFunc,
    locals: FxHashMap<Local, u32>,
    fn_ids: &'a FxHashMap<Instance<'tcx>, u32>,
    func_table: &'a mut FuncTableBuilder,
}

impl<'a, 'tcx> FnLowerer<'a, 'tcx> {
    fn emit_const(&mut self, blk_idx: usize, c: &Const<'tcx>, ty: Ty<'tcx>) -> u32 {
        let srk_ty = ty_to_srk(ty);
        if let Some(scalar) = c.try_to_scalar_int() {
            let bits = scalar.to_bits(scalar.size());
            return match srk_ty {
                SrkType::I32 => {
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, bits as u32),
                    );
                    attach_type_facts(&mut self.func, v, ty);
                    v
                }
                SrkType::I64 | SrkType::RawPtr => {
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                    self.func.const_u64.push(bits as u64);
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI64, srk_ty, InstFlags(0), 0, 0, cidx),
                    );
                    attach_type_facts(&mut self.func, v, ty);
                    v
                }
                SrkType::F32 => self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ConstF32, SrkType::F32, InstFlags(0), 0, 0, bits as u32),
                ),
                SrkType::F64 => {
                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                    self.func.const_u64.push(bits as u64);
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstF64, SrkType::F64, InstFlags(0), 0, 0, cidx),
                    )
                }
                _ => 0,
            };
        }
        // Fallback zero constant for unit/zero-sized or symbolic constants.
        match srk_ty {
            SrkType::Void => 0,
            SrkType::I32 => self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 0),
            ),
            SrkType::F32 => self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstF32, SrkType::F32, InstFlags(0), 0, 0, 0),
            ),
            _ => {
                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                self.func.const_u64.push(0);
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ConstI64, srk_ty, InstFlags(0), 0, 0, cidx),
                )
            }
        }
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
            attach_type_facts(&mut self.func, v, base_ty);
            return v;
        }
        // Handle `*ptr` dereference reads via linear-memory loads.
        if place.projection.len() == 1 && matches!(place.projection[0], ProjectionElem::Deref) {
            let addr = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::LocalGet, SrkType::RawPtr, InstFlags(0), 0, 0, local_idx),
            );
            let elem_ty = place.ty(&self.body.local_decls, self.tcx).ty;
            let (lop, lty) = load_op_for_ty(elem_ty);
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), addr, 0, 0),
            );
            attach_type_facts(&mut self.func, v, elem_ty);
            return v;
        }
        let v = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::LocalGet, base_srk, InstFlags(0), 0, 0, local_idx),
        );
        attach_type_facts(&mut self.func, v, base_ty);
        v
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
                let l = self.lower_operand(blk_idx, lhs);
                let r = self.lower_operand(blk_idx, rhs);
                let l_ty = lhs.ty(self.body, self.tcx);
                let (srk_op, flags) = binop_to_srk(*op, is_signed_ty(l_ty), is_float_ty(l_ty));
                let v = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(srk_op, out_ty, InstFlags(flags), l, r, 0),
                );
                attach_type_facts(&mut self.func, v, dest_ty);
                v
            }
            Rvalue::UnaryOp(uop, op) => {
                let src = self.lower_operand(blk_idx, op);
                let v = match uop {
                    UnOp::Not => {
                        let mask = if dest_ty.is_bool() { 1u32 } else { u32::MAX };
                        let c = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, mask),
                        );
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
                    UnOp::PtrMetadata => src,
                };
                attach_type_facts(&mut self.func, v, dest_ty);
                v
            }
            Rvalue::Cast(_, op, target_ty) => {
                let src = self.lower_operand(blk_idx, op);
                let src_ty = op.ty(self.body, self.tcx);
                let src_srk = ty_to_srk(src_ty);
                let dst_srk = ty_to_srk(*target_ty);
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
                    attach_type_facts(&mut self.func, v, *target_ty);
                    v
                } else if matches!((src_srk, dst_srk), (SrkType::I64, SrkType::I32)) {
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Trunc, dst_srk, InstFlags(0), src, 0, 0),
                    );
                    attach_type_facts(&mut self.func, v, *target_ty);
                    v
                } else {
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Bitcast, dst_srk, InstFlags(0), src, 0, 0),
                    )
                }
            }
            Rvalue::Ref(_, _, place) | Rvalue::RawPtr(_, place) => {
                let base = self.locals.get(&place.local).copied().unwrap_or(0);
                attach_type_facts(&mut self.func, base, dest_ty);
                base
            }
            _ => {
                if out_ty == SrkType::Void {
                    0
                } else {
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ConstI32, out_ty, InstFlags(0), 0, 0, 0),
                    )
                }
            }
        }
    }

    fn lower_body(&mut self) {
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
            attach_type_facts(&mut self.func, v, ty);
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

        for (bb, bb_data) in self.body.basic_blocks.iter_enumerated() {
            let blk_idx = bb.index();
            for stmt in &bb_data.statements {
                if let StatementKind::Assign(assign) = &stmt.kind {
                    let (place, rvalue) = &**assign;
                    if place.projection.len() == 1
                        && matches!(place.projection[0], ProjectionElem::Deref)
                    {
                        let elem_ty = place.ty(&self.body.local_decls, self.tcx).ty;
                        let val = self.lower_rvalue(blk_idx, elem_ty, rvalue);
                        if val != 0 {
                            let addr = self.func.emit_inst(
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
                            let sop = store_op_for_ty(elem_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    addr,
                                    val,
                                    0,
                                ),
                            );
                        }
                    } else {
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

        self.func.local_count = u16::try_from(self.body.local_decls.len()).unwrap_or(u16::MAX);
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
                    let start = u32::try_from(self.func.br_targets.len()).unwrap_or(0);
                    let mut count = 0u32;
                    for (_, tgt) in values {
                        self.func.br_targets.push(tgt.index() as u32);
                        count += 1;
                    }
                    let tbl_idx = u32::try_from(self.func.br_tables.len()).unwrap_or(0);
                    self.func.br_tables.push(BrTableSpan {
                        start,
                        count,
                        default_target: otherwise,
                    });
                    self.func.blocks[blk_idx].succ_count = 1;
                    self.func.blocks[blk_idx].succ0 = otherwise + 1;
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::BrTable,
                            SrkType::Void,
                            InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                            cond,
                            0,
                            tbl_idx,
                        ),
                    );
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
                    let (op, target_id) = if let Operand::Constant(c) = callee {
                        if let TyKind::FnDef(def_id, substs) = c.ty().kind() {
                            if let Ok(Some(inst)) = Instance::try_resolve(
                                self.tcx,
                                rustc_middle::ty::TypingEnv::fully_monomorphized(),
                                *def_id,
                                substs,
                            ) {
                                if let Some(&fid) = self.fn_ids.get(&inst) {
                                    (Opcode::Call, fid as u16)
                                } else {
                                    (Opcode::CallIndirect, 0)
                                }
                            } else {
                                (Opcode::CallIndirect, 0)
                            }
                        } else {
                            (Opcode::CallIndirect, 0)
                        }
                    } else {
                        let fn_ptr_val = self.lower_operand(blk_idx, callee);
                        let _ = self.func_table.intern(fn_ptr_val);
                        (Opcode::CallIndirect, 0)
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
                            0,
                            0,
                            span_idx,
                        ),
                    )
                };
                if ret_ty != SrkType::Void {
                    self.locals.insert(destination.local, ret_val);
                    attach_type_facts(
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
                }
            }
            TerminatorKind::Return => {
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
            TerminatorKind::Assert { target, .. } => {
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
            TerminatorKind::Unreachable | TerminatorKind::UnwindResume | TerminatorKind::UnwindTerminate(_) => {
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
            _ => {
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
                        1,
                    ),
                );
            }
        }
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
                    let id = u32::try_from(fn_items.len()).unwrap_or(0);
                    fn_ids.insert(instance, id);
                    fn_items.push((instance, sym, id));
                }
                MonoItem::Static(def_id) => {
                    static_items.push(def_id);
                }
                MonoItem::GlobalAsm(_) => {
                    tcx.dcx().err("global_asm! is not supported by relocation-free SRK backend");
                }
            }
        }
    }

    let mut slab = DataSlabBuilder::new();
    let mut func_table = FuncTableBuilder::new();
    let mut symbols = Vec::new();

    for def_id in static_items {
        let name = tcx.symbol_name(Instance::mono(tcx, def_id)).name.to_owned();
        if let Ok(alloc) = tcx.eval_static_initializer(def_id) {
            let inner = alloc.inner();
            let bytes = inner.inspect_with_uninit_and_ptr_outside_interpreter(0..inner.len());
            let align = u32::try_from(inner.align.bytes()).unwrap_or(8);
            let off = slab.alloc_bytes(bytes, align);
            symbols.push(Symbol {
                kind: SymbolKind::DataDef,
                flags: 0,
                target_idx: off,
                name,
            });
        }
    }

    let mut funcs = Vec::with_capacity(fn_items.len());
    for (instance, sym_name, id) in fn_items {
        let body = tcx.instance_mir(instance.def);
        let ret_ty = ty_to_srk(body.local_decls[Local::from_usize(0)].ty);
        let mut lowerer = FnLowerer {
            tcx,
            body,
            func: SrkFunc::new(id, body.arg_count as u16, ret_ty),
            locals: FxHashMap::default(),
            fn_ids: &fn_ids,
            func_table: &mut func_table,
        };
        lowerer.lower_body();
        funcs.push(lowerer.func);
        symbols.push(Symbol {
            kind: SymbolKind::FnExport,
            flags: 0,
            target_idx: id,
            name: sym_name,
        });
    }

    let (data_slab, data_slab_align) = slab.finish();
    SrkModule {
        flags: crate::wire::FLAG_DATA_SLAB_IN_LINEAR_MEM,
        data_slab_align,
        data_slab,
        func_table: func_table.finish(),
        host_imports: Vec::new(),
        symbols,
        funcs,
    }
}
