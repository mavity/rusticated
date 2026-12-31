//! Direct monomorphized MIR -> SRK lowering with `ValueFact` propagation.

use rustc_abi::{TagEncoding, Variants};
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
    CallArgsSpan, HostImport, InstFlags, LinkFixup, LinkFixupSource, LinkFixupTarget, Opcode,
    SrkBlock, SrkFunc, SrkInst, SrkModule, SrkType, Symbol, SymbolKind, ValueFactFlags,
};

/// Canonical 46-entry `"env"` host import table matching
/// `mohabbat/hourglass/host/wasm_env_adapter.zig` (`EnvImportId`).
const ENV_IMPORT_NAMES: &[&str] = &[
    "host_panic",
    "rusticated_debug",
    "process_exit",
    "get_time",
    "get_random",
    "get_args",
    "get_env",
    "get_cwd",
    "set_cwd",
    "get_platform_info",
    "timer_set",
    "cancel",
    "read",
    "write",
    "seek",
    "handle_truncate",
    "handle_close",
    "path_open",
    "dir_read",
    "path_stat",
    "path_link",
    "path_symlink",
    "path_readlink",
    "path_chmod",
    "path_set_times",
    "path_remove",
    "path_mkdir",
    "path_rename",
    "net_open",
    "net_accept",
    "net_lookup",
    "net_cert_verify",
    "process_spawn",
    "process_pipe",
    "process_wait",
    "process_signal",
    "signal_wait",
    "tty_set_mode",
    "tty_get_size",
    "tty_set_size",
    "fd_isatty",
    "system_info_wait",
    "watch_read",
    "mount_open",
    "mount_read",
    "mount_reply",
];

fn lookup_env_import_id(name: &str) -> Option<u16> {
    ENV_IMPORT_NAMES
        .iter()
        .position(|&candidate| candidate == name)
        .map(|idx| idx as u16)
}

fn is_128_ty(ty: Ty<'_>) -> bool {
    matches!(
        ty.kind(),
        TyKind::Int(IntTy::I128) | TyKind::Uint(UintTy::U128)
    )
}

fn is_scalar_slot_ty<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> bool {
    match ty.kind() {
        TyKind::Bool | TyKind::Char | TyKind::Int(_) | TyKind::Uint(_) | TyKind::Float(_) | TyKind::FnPtr(..) => {
            !matches!(ty.kind(), TyKind::Int(IntTy::I128) | TyKind::Uint(UintTy::U128))
        }
        TyKind::Ref(..) | TyKind::RawPtr(..) => {
            tcx.layout_of(rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(ty))
                .map(|l| l.size.bytes() <= 8)
                .unwrap_or(false)
        }
        _ => false,
    }
}

fn uses_sret<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> bool {
    if ty_to_srk(ty) == SrkType::Void || is_scalar_slot_ty(tcx, ty) {
        return false;
    }
    tcx.layout_of(rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(ty))
        .map(|l| !l.is_zst())
        .unwrap_or(true)
}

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

fn load_op_for_scalar_bytes(bytes: u64, signed: bool) -> (Opcode, SrkType) {
    match bytes {
        1 => (
            if signed {
                Opcode::LinLoad8S
            } else {
                Opcode::LinLoad8U
            },
            SrkType::I32,
        ),
        2 => (
            if signed {
                Opcode::LinLoad16S
            } else {
                Opcode::LinLoad16U
            },
            SrkType::I32,
        ),
        4 => (
            if signed {
                Opcode::LinLoad32S
            } else {
                Opcode::LinLoad32U
            },
            SrkType::I32,
        ),
        _ => (Opcode::LinLoad, SrkType::I64),
    }
}

fn store_op_for_scalar_bytes(bytes: u64) -> Opcode {
    match bytes {
        1 => Opcode::LinStore8,
        2 => Opcode::LinStore16,
        4 => Opcode::LinStore32,
        _ => Opcode::LinStore,
    }
}

fn unwrap_pointer_pointee<'tcx>(tcx: TyCtxt<'tcx>, mut ty: Ty<'tcx>) -> Option<Ty<'tcx>> {
    for _ in 0..8 {
        if let Some(p) = ty.builtin_deref(true) {
            return Some(p);
        }
        match ty.kind() {
            TyKind::Pat(inner, _) => {
                ty = *inner;
            }
            TyKind::Adt(def, args) if def.is_struct() => {
                let mut next = None;
                for field in &def.non_enum_variant().fields {
                    let fty = tcx.instantiate_and_normalize_erasing_regions(
                        args,
                        rustc_middle::ty::TypingEnv::fully_monomorphized(),
                        tcx.type_of(field.did),
                    );
                    let is_phantom = matches!(
                        fty.kind(),
                        TyKind::Adt(fdef, _) if tcx.is_lang_item(fdef.did(), rustc_hir::lang_items::LangItem::PhantomData)
                    );
                    let is_zst = is_phantom
                        || matches!(fty.kind(), TyKind::Tuple(t) if t.is_empty())
                        || tcx
                            .layout_of(
                                rustc_middle::ty::TypingEnv::fully_monomorphized()
                                    .as_query_input(fty),
                            )
                            .is_ok_and(|l| l.is_zst());
                    if !is_zst {
                        if next.is_some() {
                            return None;
                        }
                        next = Some(fty);
                    }
                }
                ty = next?;
            }
            _ => return None,
        }
    }
    None
}

fn safe_field_offset(layout: &rustc_abi::Layout<'_>, field_idx: usize) -> Option<u64> {
    if matches!(layout.fields, rustc_abi::FieldsShape::Primitive) {
        return if field_idx == 0 { Some(0) } else { None };
    }
    if field_idx < layout.fields.count() {
        Some(layout.fields.offset(field_idx).bytes())
    } else {
        None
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
    host_native_pic: bool,
    native_frame_inst: Option<usize>,
    func: SrkFunc,
    locals: FxHashMap<Local, u32>,
    stack_slots: FxHashMap<Local, u32>,
    frame_size: u32,
    frame_base_local: Option<u32>,
    sret_local: Option<u32>,
    next_temp_local: u32,
    trap_block: Option<usize>,
    fn_ids: &'a FxHashMap<Instance<'tcx>, u32>,
    fn_import_ids: &'a mut FxHashMap<String, u32>,
    next_fn_id: &'a mut u32,
    host_imports: &'a mut Vec<HostImport>,
    func_table: &'a mut FuncTableBuilder,
    vtable_offsets: &'a mut FxHashMap<(Ty<'tcx>, Ty<'tcx>), u32>,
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
        fn mark_needed(needed: &mut Vec<Local>, local: Local) {
            if !needed.contains(&local) {
                needed.push(local);
            }
        }
        let mono_ret_ty = self.monomorphize(self.body.local_decls[Local::from_usize(0)].ty);
        let needs_sret = uses_sret(self.tcx, mono_ret_ty);
        if needs_sret {
            mark_needed(&mut needed, Local::from_usize(0));
        }
        // Copy non-scalar by-value arguments into the callee frame to prevent aliasing caller slots.
        for arg_idx in 0..self.body.arg_count {
            let local = Local::from_usize(arg_idx + 1);
            let arg_ty = self.monomorphize(self.body.local_decls[local].ty);
            if !is_scalar_slot_ty(self.tcx, arg_ty)
                && self
                    .tcx
                    .layout_of(
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(arg_ty),
                    )
                    .is_ok_and(|l| !l.is_zst())
            {
                mark_needed(&mut needed, local);
            }
        }
        fn mark_if_projected(needed: &mut Vec<Local>, p: &Place<'_>) {
            if !p.projection.is_empty()
                && !matches!(p.projection.first(), Some(ProjectionElem::Deref))
            {
                mark_needed(needed, p.local);
            }
        }
        fn mark_op(needed: &mut Vec<Local>, op: &Operand<'_>) {
            if let Operand::Copy(p) | Operand::Move(p) = op {
                mark_if_projected(needed, p);
            }
        }
        for bb_data in self.body.basic_blocks.iter() {
            for stmt in &bb_data.statements {
                match &stmt.kind {
                    StatementKind::Assign(assign) => {
                        let (place, rvalue) = &**assign;
                        mark_if_projected(&mut needed, place);
                        match rvalue {
                            Rvalue::Use(op, _) | Rvalue::UnaryOp(_, op) | Rvalue::Cast(_, op, _) => {
                                mark_op(&mut needed, op);
                            }
                            Rvalue::BinaryOp(_, ops) => {
                                mark_op(&mut needed, &ops.0);
                                mark_op(&mut needed, &ops.1);
                            }
                            Rvalue::Aggregate(_, ops) => {
                                for op in ops {
                                    mark_op(&mut needed, op);
                                }
                            }
                            Rvalue::Repeat(op, _) => mark_op(&mut needed, op),
                            Rvalue::Ref(_, _, src) | Rvalue::RawPtr(_, src) => {
                                if !matches!(src.projection.first(), Some(ProjectionElem::Deref)) {
                                    mark_needed(&mut needed, src.local);
                                }
                            }
                            Rvalue::Discriminant(src) | Rvalue::CopyForDeref(src) => {
                                mark_if_projected(&mut needed, src);
                            }
                            _ => {}
                        }
                        match rvalue {
                            Rvalue::Aggregate(_, _) | Rvalue::Repeat(_, _) => {
                                if place.projection.is_empty() {
                                    mark_needed(&mut needed, place.local);
                                }
                            }
                            Rvalue::Cast(
                                CastKind::PointerCoercion(
                                    rustc_middle::ty::adjustment::PointerCoercion::Unsize,
                                    _,
                                ),
                                _,
                                _,
                            ) => {
                                if place.projection.is_empty() {
                                    mark_needed(&mut needed, place.local);
                                }
                            }
                            Rvalue::Cast(CastKind::Transmute, op, target_ty) => {
                                if place.projection.is_empty() {
                                    let s_ty = self.monomorphize(op.ty(self.body, self.tcx));
                                    let t_ty = self.monomorphize(*target_ty);
                                    if is_scalar_slot_ty(self.tcx, s_ty)
                                        && !is_scalar_slot_ty(self.tcx, t_ty)
                                    {
                                        mark_needed(&mut needed, place.local);
                                    }
                                }
                            }
                            Rvalue::BinaryOp(op, _)
                                if matches!(
                                    op,
                                    BinOp::AddWithOverflow
                                        | BinOp::SubWithOverflow
                                        | BinOp::MulWithOverflow
                                ) =>
                            {
                                if place.projection.is_empty() {
                                    mark_needed(&mut needed, place.local);
                                }
                            }
                            _ => {
                                if place.projection.is_empty()
                                    && is_128_ty(
                                        self.monomorphize(self.body.local_decls[place.local].ty),
                                    )
                                {
                                    mark_needed(&mut needed, place.local);
                                }
                            }
                        }
                    }
                    StatementKind::SetDiscriminant { place, .. } => {
                        mark_if_projected(&mut needed, place);
                    }
                    StatementKind::Intrinsic(intr) => {
                        if let rustc_middle::mir::NonDivergingIntrinsic::CopyNonOverlapping(cno) =
                            intr.as_ref()
                        {
                            mark_op(&mut needed, &cno.src);
                            mark_op(&mut needed, &cno.dst);
                            mark_op(&mut needed, &cno.count);
                        }
                    }
                    _ => {}
                }
            }
            if let Some(term) = &bb_data.terminator {
                match &term.kind {
                    TerminatorKind::SwitchInt { discr, .. } => mark_op(&mut needed, discr),
                    TerminatorKind::Assert { cond, .. } => mark_op(&mut needed, cond),
                    TerminatorKind::Drop { place, .. } => mark_if_projected(&mut needed, place),
                    TerminatorKind::Call {
                        func: callee,
                        args,
                        destination,
                        ..
                    } => {
                        mark_op(&mut needed, callee);
                        for arg in args {
                            mark_op(&mut needed, &arg.node);
                        }
                        mark_if_projected(&mut needed, destination);
                        if destination.projection.is_empty() {
                            let mut is_env = false;
                            if let Operand::Constant(c) = callee {
                                let callee_ty = self.monomorphize(c.ty());
                                if let TyKind::FnDef(def_id, _) = callee_ty.kind() {
                                    let name = self.tcx.item_name(*def_id);
                                    if self.tcx.is_intrinsic(*def_id, name) {
                                        if name.as_str().starts_with("atomic_cxchg") {
                                            mark_needed(&mut needed, destination.local);
                                        }
                                    } else {
                                        is_env = self.tcx.is_foreign_item(*def_id)
                                            && self
                                                .tcx
                                                .wasm_import_module_map(def_id.krate)
                                                .get(def_id)
                                                .map(|s| s.as_str())
                                                == Some("env");
                                    }
                                }
                            }
                            if !is_env {
                                let dst_ty = self
                                    .monomorphize(self.body.local_decls[destination.local].ty);
                                if uses_sret(self.tcx, dst_ty) {
                                    mark_needed(&mut needed, destination.local);
                                }
                            }
                        }
                    }
                    _ => {}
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
        if needs_sret {
            let sret_slot = self.body.local_decls.len() as u32
                + u32::from(self.frame_base_local.is_some());
            self.sret_local = Some(sret_slot);
        }
        self.next_temp_local = self.body.local_decls.len() as u32
            + u32::from(self.frame_base_local.is_some())
            + u32::from(self.sret_local.is_some());
    }

    fn alloc_temp_local(&mut self) -> u32 {
        let id = self.next_temp_local;
        self.next_temp_local += 1;
        id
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

    fn emit_offset_ptr(&mut self, blk_idx: usize, base: u32, offset: u32) -> u32 {
        if offset == 0 {
            return base;
        }
        let base_i64 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Bitcast, SrkType::I64, InstFlags(0), base, 0, 0),
        );
        let off_v = self.emit_const_srk(blk_idx, SrkType::I64, offset as u64);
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
        kind: &rustc_middle::mir::AggregateKind<'tcx>,
        operands: &rustc_index::IndexVec<rustc_abi::FieldIdx, Operand<'tcx>>,
    ) {
        let mono_dest = self.monomorphize(dest_ty);
        let layout_env =
            rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(mono_dest);
        let layout = self.tcx.layout_of(layout_env).ok();
        let (variant_idx_opt, active_field_opt) = match kind {
            rustc_middle::mir::AggregateKind::Adt(_, vidx, _, _, active_field) => {
                (Some(*vidx), *active_field)
            }
            _ => (None, None),
        };
        for (fi, op) in operands.iter_enumerated() {
            let val = self.lower_operand(blk_idx, op);
            if val == 0 {
                continue;
            }
            let f_ty = self.monomorphize(op.ty(self.body, self.tcx));
            let field_num = active_field_opt
                .map(|af| af.as_usize())
                .unwrap_or(fi.as_usize());
            let f_off = layout
                .as_ref()
                .and_then(|l| {
                    if let Some(vidx) = variant_idx_opt
                        && let Variants::Multiple { variants, .. } = &l.variants
                    {
                        variants
                            .get(vidx)
                            .and_then(|vl| {
                                vl.field_offsets
                                    .get(rustc_abi::FieldIdx::from_usize(field_num))
                            })
                            .map(|s| s.bytes() as u32)
                    } else {
                        safe_field_offset(&l.layout, field_num).map(|b| b as u32)
                    }
                })
                .unwrap_or((field_num as u32) * 8);
            let total_off = base_off.saturating_add(f_off);
            if !is_scalar_slot_ty(self.tcx, f_ty) {
                let f_env =
                    rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(f_ty);
                let f_size = self
                    .tcx
                    .layout_of(f_env)
                    .map(|l| l.size.bytes())
                    .unwrap_or(0);
                if f_size > 0 {
                    let dst = self.emit_offset_ptr(blk_idx, base_addr, total_off);
                    let len_v = self.emit_const_srk(blk_idx, SrkType::I64, f_size);
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::LinMemoryCopy,
                            SrkType::Void,
                            InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                            dst,
                            val,
                            len_v,
                        ),
                    );
                }
                continue;
            }
            let sop = store_op_for_ty(f_ty);
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    sop,
                    SrkType::Void,
                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                    base_addr,
                    val,
                    total_off,
                ),
            );
        }
        if let Some(vidx) = variant_idx_opt
            && let Some(lay) = layout.as_ref()
            && let Variants::Multiple {
                tag,
                tag_encoding,
                tag_field,
                ..
            } = &lay.variants
        {
            let tag_val_opt = match tag_encoding {
                TagEncoding::Direct => Some(
                    mono_dest
                        .discriminant_for_variant(self.tcx, vidx)
                        .map(|d| d.val as u64)
                        .unwrap_or(vidx.as_u32() as u64),
                ),
                TagEncoding::Niche {
                    untagged_variant,
                    niche_variants,
                    niche_start,
                } => {
                    if vidx == *untagged_variant {
                        None
                    } else {
                        let rel = vidx.as_u32().wrapping_sub(niche_variants.start.as_u32());
                        Some(niche_start.wrapping_add(u128::from(rel)) as u64)
                    }
                }
            };
            if let Some(tag_bits) = tag_val_opt {
                let tag_off = lay.fields.offset(tag_field.as_usize()).bytes() as u32;
                let tag_size = tag.size(&self.tcx).bytes();
                let sop = store_op_for_scalar_bytes(tag_size);
                let srk_ty = if tag_size > 4 {
                    SrkType::I64
                } else {
                    SrkType::I32
                };
                let tv = self.emit_const_srk(blk_idx, srk_ty, tag_bits);
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        sop,
                        SrkType::Void,
                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                        base_addr,
                        tv,
                        base_off.saturating_add(tag_off),
                    ),
                );
            }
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
        self.trap_block = Some(idx);
        idx
    }

    fn emit_const(&mut self, blk_idx: usize, c: &Const<'tcx>, ty: Ty<'tcx>) -> u32 {
        let mono_ty = self.monomorphize(ty);
        let mono_c = self.monomorphize(*c);
        let c = &mono_c;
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
            let raw_bits = scalar.to_bits(scalar.size());
            let bits: u128 = match mono_ty.kind() {
                TyKind::Int(IntTy::I8) => (raw_bits as u8 as i8) as i64 as u64 as u128,
                TyKind::Int(IntTy::I16) => (raw_bits as u16 as i16) as i64 as u64 as u128,
                _ => raw_bits,
            };
            if matches!(mono_ty.kind(), TyKind::Int(IntTy::I128) | TyKind::Uint(UintTy::U128))
                || (!is_scalar_slot_ty(self.tcx, mono_ty) && srk_ty == SrkType::RawPtr)
            {
                let sz = usize::try_from(scalar.size().bytes()).unwrap_or(0);
                if sz == 0 || sz > 16 {
                    return 0;
                }
                let align = sz.next_power_of_two().min(16);
                if (align as u32) > *self.data_slab_align {
                    *self.data_slab_align = align as u32;
                }
                let rem = self.data_slab.len() % align;
                if rem != 0 {
                    self.data_slab.resize(self.data_slab.len() + (align - rem), 0);
                }
                let off = u32::try_from(self.data_slab.len())
                    .unwrap_or_else(|_| self.tcx.dcx().fatal("SRK data slab exceeds u32"));
                self.data_slab.extend_from_slice(&raw_bits.to_le_bytes()[..sz]);
                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                    self.tcx
                        .dcx()
                        .fatal("SRK function constant pool exceeds u32")
                });
                self.func.const_u64.push(0);
                self.link_fixups.push(LinkFixup {
                    source: LinkFixupSource::FunctionConstU64,
                    width: 8,
                    target: LinkFixupTarget::SlabOffset,
                    source_func_id: self.func.id,
                    source_idx: cidx,
                    target_idx: off,
                    addend: 0,
                });
                let v = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ConstI64, SrkType::RawPtr, InstFlags(0), 0, 0, cidx),
                );
                attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
                return v;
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

        // Handle fat-pointer slice constants (`&'static str`, `&'static [T]`).
        if let Const::Val(ConstValue::Slice { alloc_id, meta }, _) = c {
            let resolved = resolve_alloc_id(
                self.tcx,
                *alloc_id,
                self.fn_ids,
                self.func_table,
                self.static_offsets,
                self.data_slab,
                self.data_slab_align,
                self.static_symbol_indices,
                self.symbols,
                self.link_fixups,
            );
            let Some(data @ (ResolvedAlloc::DataOffset(_) | ResolvedAlloc::DataSymbol(_))) = resolved else {
                self.tcx.dcx().fatal(format!(
                    "SRK backend failed to resolve slice constant alloc {alloc_id:?} of type {mono_ty}"
                ));
            };
            let (target, target_idx) = match data {
                ResolvedAlloc::DataOffset(offset) => (LinkFixupTarget::SlabOffset, offset),
                ResolvedAlloc::DataSymbol(symbol_idx) => (LinkFixupTarget::DataSymbol, symbol_idx),
                ResolvedAlloc::FuncSlot(_) => unreachable!(),
            };
            if self.host_native_pic {
                // Materialize `(ptr, len)` on the native stack so `data_slab` holds zero absolute pointers.
                let s0 = self.alloc_temp_local();
                let _s1 = self.alloc_temp_local();
                let pair_ptr = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::HostStackAddr,
                        SrkType::RawPtr,
                        InstFlags(0),
                        0,
                        0,
                        s0 * 8,
                    ),
                );
                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                    self.tcx
                        .dcx()
                        .fatal("SRK function constant pool exceeds u32")
                });
                self.func.const_u64.push(0);
                self.link_fixups.push(LinkFixup {
                    source: LinkFixupSource::FunctionConstU64,
                    width: 8,
                    target,
                    source_func_id: self.func.id,
                    source_idx: cidx,
                    target_idx,
                    addend: 0,
                });
                let data_ptr = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ConstI64, SrkType::RawPtr, InstFlags(0), 0, 0, cidx),
                );
                let len_v = self.emit_const_srk(blk_idx, SrkType::I64, *meta);
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::HostStore,
                        SrkType::Void,
                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                        pair_ptr,
                        data_ptr,
                        0,
                    ),
                );
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(
                        Opcode::HostStore,
                        SrkType::Void,
                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                        pair_ptr,
                        len_v,
                        8,
                    ),
                );
                attach_type_facts(self.tcx, &mut self.func, pair_ptr, mono_ty);
                return pair_ptr;
            }
            let width = target_pointer_width(self.tcx);
            let align = usize::from(width);
            if u32::from(width) > *self.data_slab_align {
                *self.data_slab_align = u32::from(width);
            }
            let rem = self.data_slab.len() % align;
            if rem != 0 {
                self.data_slab.resize(self.data_slab.len() + (align - rem), 0);
            }
            let pair_off = u32::try_from(self.data_slab.len())
                .unwrap_or_else(|_| self.tcx.dcx().fatal("SRK data slab exceeds u32"));
            self.data_slab.extend(std::iter::repeat_n(0u8, align));
            match width {
                4 => self.data_slab.extend_from_slice(&(*meta as u32).to_le_bytes()),
                8 => self.data_slab.extend_from_slice(&meta.to_le_bytes()),
                _ => unreachable!(),
            }
            self.link_fixups.push(LinkFixup {
                source: LinkFixupSource::DataSlab,
                width,
                target,
                source_func_id: 0,
                source_idx: pair_off,
                target_idx,
                addend: 0,
            });
            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                self.tcx
                    .dcx()
                    .fatal("SRK function constant pool exceeds u32")
            });
            self.func.const_u64.push(0);
            self.link_fixups.push(LinkFixup {
                source: LinkFixupSource::FunctionConstU64,
                width: 8,
                target: LinkFixupTarget::SlabOffset,
                source_func_id: self.func.id,
                source_idx: cidx,
                target_idx: pair_off,
                addend: 0,
            });
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstI64, srk_ty, InstFlags(0), 0, 0, cidx),
            );
            attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
            return v;
        }

        // Handle indirect constants (aggregates/enums stored in promoted allocations).
        if let Const::Val(ConstValue::Indirect { alloc_id, offset }, _) = c {
            if self.host_native_pic
                && matches!(
                    mono_ty.builtin_deref(true).map(|t| t.kind()),
                    Some(TyKind::Slice(_) | TyKind::Str)
                )
            {
                let off_bytes = offset.bytes() as usize;
                if let Some(GlobalAlloc::Memory(alloc)) = self.tcx.try_get_global_alloc(*alloc_id) {
                    let inner = alloc.inner();
                    let ptr_w = target_pointer_width(self.tcx) as usize;
                    if off_bytes + ptr_w * 2 <= inner.len() {
                        let raw_bytes = inner
                            .inspect_with_uninit_and_ptr_outside_interpreter(off_bytes..off_bytes + ptr_w * 2);
                        let ptr_prov = inner.provenance().ptrs().iter().find(|(p_off, _)| p_off.bytes() as usize == off_bytes);
                        if let Some((_, prov)) = ptr_prov {
                            let addend = i64::from_le_bytes(raw_bytes[0..8].try_into().unwrap());
                            let meta = u64::from_le_bytes(raw_bytes[8..16].try_into().unwrap());
                            let data_resolved = resolve_alloc_id(
                                self.tcx,
                                prov.alloc_id(),
                                self.fn_ids,
                                self.func_table,
                                self.static_offsets,
                                self.data_slab,
                                self.data_slab_align,
                                self.static_symbol_indices,
                                self.symbols,
                                self.link_fixups,
                            );
                            if let Some(data @ (ResolvedAlloc::DataOffset(_) | ResolvedAlloc::DataSymbol(_))) = data_resolved {
                                let (target, target_idx) = match data {
                                    ResolvedAlloc::DataOffset(off) => (LinkFixupTarget::SlabOffset, off),
                                    ResolvedAlloc::DataSymbol(symbol_idx) => (LinkFixupTarget::DataSymbol, symbol_idx),
                                    ResolvedAlloc::FuncSlot(_) => unreachable!(),
                                };
                                let s0 = self.alloc_temp_local();
                                let _s1 = self.alloc_temp_local();
                                let pair_ptr = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::HostStackAddr, SrkType::RawPtr, InstFlags(0), 0, 0, s0 * 8),
                                );
                                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                                    self.tcx.dcx().fatal("SRK function constant pool exceeds u32")
                                });
                                self.func.const_u64.push(0);
                                self.link_fixups.push(LinkFixup {
                                    source: LinkFixupSource::FunctionConstU64,
                                    width: 8,
                                    target,
                                    source_func_id: self.func.id,
                                    source_idx: cidx,
                                    target_idx,
                                    addend,
                                });
                                let data_ptr = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::ConstI64, SrkType::RawPtr, InstFlags(0), 0, 0, cidx),
                                );
                                let len_v = self.emit_const_srk(blk_idx, SrkType::I64, meta);
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::HostStore,
                                        SrkType::Void,
                                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                        pair_ptr,
                                        data_ptr,
                                        0,
                                    ),
                                );
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::HostStore,
                                        SrkType::Void,
                                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                        pair_ptr,
                                        len_v,
                                        8,
                                    ),
                                );
                                attach_type_facts(self.tcx, &mut self.func, pair_ptr, mono_ty);
                                return pair_ptr;
                            }
                        }
                    }
                }
            }
            let resolved = resolve_alloc_id(
                self.tcx,
                *alloc_id,
                self.fn_ids,
                self.func_table,
                self.static_offsets,
                self.data_slab,
                self.data_slab_align,
                self.static_symbol_indices,
                self.symbols,
                self.link_fixups,
            );
            let Some(data @ (ResolvedAlloc::DataOffset(_) | ResolvedAlloc::DataSymbol(_))) = resolved else {
                self.tcx.dcx().fatal(format!(
                    "SRK backend failed to resolve indirect constant alloc {alloc_id:?} of type {mono_ty}"
                ));
            };
            let (target, target_idx) = match data {
                ResolvedAlloc::DataOffset(off) => (LinkFixupTarget::SlabOffset, off),
                ResolvedAlloc::DataSymbol(symbol_idx) => (LinkFixupTarget::DataSymbol, symbol_idx),
                ResolvedAlloc::FuncSlot(_) => unreachable!(),
            };
            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                self.tcx
                    .dcx()
                    .fatal("SRK function constant pool exceeds u32")
            });
            self.func.const_u64.push(0);
            let addend = i64::try_from(offset.bytes()).unwrap_or_else(|_| {
                self.tcx
                    .dcx()
                    .fatal("SRK indirect constant offset exceeds i64")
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
                SrkInst::new(Opcode::ConstI64, SrkType::RawPtr, InstFlags(0), 0, 0, cidx),
            );
            attach_type_facts(self.tcx, &mut self.func, v, mono_ty);
            return v;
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

    /// Resolves a `Place` rooted at either `ProjectionElem::Deref` or a
    /// stack-allocated local into `(addr_val, byte_offset, leaf_ty)` by walking
    /// `Field`, `Downcast`, `Index`, and `ConstantIndex` projections using `tcx.layout_of`.
    fn resolve_deref_place_addr(
        &mut self,
        blk_idx: usize,
        place: &Place<'tcx>,
    ) -> Option<(u32, u32, Ty<'tcx>)> {
        let (mut addr, mut cur_ty, skip_first) =
            if matches!(place.projection.first(), Some(ProjectionElem::Deref)) {
                let mut t = self.monomorphize(self.body.local_decls[place.local].ty);
                t = t.builtin_deref(true)?;
                let a = self.func.emit_inst(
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
                (a, t, 1usize)
            } else if !place.projection.is_empty() {
                let &slot_off = self.stack_slots.get(&place.local)?;
                let t = self.monomorphize(self.body.local_decls[place.local].ty);
                let a = self.emit_stack_slot_addr(blk_idx, slot_off);
                (a, t, 0usize)
            } else {
                return None;
            };
        let mut const_off: u32 = 0;
        let mut active_variant: Option<rustc_abi::VariantIdx> = None;

        for proj in place.projection.iter().skip(skip_first) {
            match proj {
                ProjectionElem::Downcast(_, variant_idx) => {
                    active_variant = Some(variant_idx);
                }
                ProjectionElem::Field(field_idx, field_ty) => {
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(cur_ty);
                    let layout = self.tcx.layout_of(layout_env).ok()?;
                    let foff = if let Some(vidx) = active_variant.take() {
                        match &layout.variants {
                            Variants::Multiple { variants, .. } => {
                                let vlay = variants.get(vidx)?;
                                vlay.field_offsets.get(field_idx)?.bytes()
                            }
                            _ => safe_field_offset(&layout.layout, field_idx.as_usize())?,
                        }
                    } else {
                        safe_field_offset(&layout.layout, field_idx.as_usize())?
                    };
                    const_off = const_off.checked_add(u32::try_from(foff).ok()?)?;
                    cur_ty = self.monomorphize(field_ty);
                }
                ProjectionElem::Index(idx_local) => {
                    let elem_ty = match cur_ty.kind() {
                        TyKind::Array(t, _) => *t,
                        TyKind::Slice(t) => {
                            addr = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinLoad,
                                    SrkType::RawPtr,
                                    InstFlags(InstFlags::CAN_FAULT),
                                    addr,
                                    0,
                                    const_off,
                                ),
                            );
                            const_off = 0;
                            *t
                        }
                        _ => return None,
                    };
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(elem_ty);
                    let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes() as u64;
                    let idx_val = self.lower_place_read(blk_idx, &Place::from(idx_local));
                    let byte_delta = self.emit_scale_bytes(blk_idx, idx_val, elem_stride);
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
                    min_length,
                    from_end,
                } => {
                    if let TyKind::Slice(t) = cur_ty.kind() {
                        if from_end {
                            let elem_ty = *t;
                            let layout_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                                .as_query_input(elem_ty);
                            let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes();
                            let ptr_width = target_pointer_width(self.tcx) as u32;
                            let slice_len = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinLoad,
                                    SrkType::I64,
                                    InstFlags(InstFlags::CAN_FAULT),
                                    addr,
                                    0,
                                    const_off + ptr_width,
                                ),
                            );
                            let data_ptr = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinLoad,
                                    SrkType::RawPtr,
                                    InstFlags(InstFlags::CAN_FAULT),
                                    addr,
                                    0,
                                    const_off,
                                ),
                            );
                            const_off = 0;
                            let off_v = self.emit_const_srk(blk_idx, SrkType::I64, offset);
                            let eff_idx = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::Sub,
                                    SrkType::I64,
                                    InstFlags(0),
                                    slice_len,
                                    off_v,
                                    0,
                                ),
                            );
                            let byte_delta = self.emit_scale_bytes(blk_idx, eff_idx, elem_stride);
                            let addr_i64 = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::Bitcast,
                                    SrkType::I64,
                                    InstFlags(0),
                                    data_ptr,
                                    0,
                                    0,
                                ),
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
                                SrkInst::new(
                                    Opcode::Bitcast,
                                    SrkType::RawPtr,
                                    InstFlags(0),
                                    sum_i64,
                                    0,
                                    0,
                                ),
                            );
                            cur_ty = elem_ty;
                            continue;
                        }
                    }
                    let (elem_ty, eff_offset) = match cur_ty.kind() {
                        TyKind::Array(t, len_const) => {
                            let eff = if from_end {
                                let len = len_const
                                    .try_to_target_usize(self.tcx)
                                    .unwrap_or(min_length);
                                len.checked_sub(offset)?
                            } else {
                                offset
                            };
                            (*t, eff)
                        }
                        TyKind::Slice(t) if !from_end => {
                            addr = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinLoad,
                                    SrkType::RawPtr,
                                    InstFlags(InstFlags::CAN_FAULT),
                                    addr,
                                    0,
                                    const_off,
                                ),
                            );
                            const_off = 0;
                            (*t, offset)
                        }
                        _ => return None,
                    };
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(elem_ty);
                    let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes();
                    let delta = u32::try_from(eff_offset.checked_mul(elem_stride)?).ok()?;
                    const_off = const_off.checked_add(delta)?;
                    cur_ty = elem_ty;
                }
                ProjectionElem::Subslice {
                    from,
                    to: _,
                    from_end: _,
                } => {
                    let elem_ty = match cur_ty.kind() {
                        TyKind::Array(t, _) | TyKind::Slice(t) => *t,
                        _ => return None,
                    };
                    let layout_env =
                        rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(elem_ty);
                    let elem_stride = self.tcx.layout_of(layout_env).ok()?.size.bytes();
                    let delta = u32::try_from(from.checked_mul(elem_stride)?).ok()?;
                    const_off = const_off.checked_add(delta)?;
                    cur_ty = Ty::new_slice(self.tcx, elem_ty);
                }
                _ => return None,
            }
        }
        Some((addr, const_off, cur_ty))
    }

    fn emit_vtable(&mut self, src_ty: Ty<'tcx>, dst_ty: Ty<'tcx>) -> u32 {
        use rustc_middle::ty::VtblEntry;
        let src_ty = self.monomorphize(src_ty);
        let dst_ty = self.monomorphize(dst_ty);
        if let Some(&off) = self.vtable_offsets.get(&(src_ty, dst_ty)) {
            return off;
        }
        let TyKind::Dynamic(preds, _) = dst_ty.kind() else {
            self.tcx
                .dcx()
                .fatal(format!("SRK backend expected dyn Trait target, got {dst_ty}"));
        };
        let principal = preds.principal().map(|p| {
            self.tcx.instantiate_bound_regions_with_erased(p).with_self_ty(self.tcx, src_ty)
        });
        let entries: &[VtblEntry<'tcx>] = if let Some(p) = principal {
            self.tcx.vtable_entries(p)
        } else {
            &[
                VtblEntry::MetadataDropInPlace,
                VtblEntry::MetadataSize,
                VtblEntry::MetadataAlign,
            ]
        };
        let width = target_pointer_width(self.tcx);
        let align = usize::from(width);
        if u32::from(width) > *self.data_slab_align {
            *self.data_slab_align = u32::from(width);
        }
        let rem = self.data_slab.len() % align;
        if rem != 0 {
            self.data_slab.resize(self.data_slab.len() + (align - rem), 0);
        }
        let vtable_off = u32::try_from(self.data_slab.len())
            .unwrap_or_else(|_| self.tcx.dcx().fatal("SRK data slab exceeds u32"));
        let total_bytes = entries
            .len()
            .checked_mul(align)
            .unwrap_or_else(|| self.tcx.dcx().fatal("SRK vtable size overflow"));
        self.data_slab.resize(self.data_slab.len() + total_bytes, 0);
        self.vtable_offsets.insert((src_ty, dst_ty), vtable_off);

        let layout = self
            .tcx
            .layout_of(rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(src_ty))
            .unwrap_or_else(|_| {
                self.tcx
                    .dcx()
                    .fatal(format!("SRK backend failed to compute layout for {src_ty}"))
            });

        let write_word = |slab: &mut Vec<u8>, pos: usize, val: u64| match width {
            4 => slab[pos..pos + 4].copy_from_slice(&(val as u32).to_le_bytes()),
            8 => slab[pos..pos + 8].copy_from_slice(&val.to_le_bytes()),
            _ => unreachable!(),
        };

        for (idx, entry) in entries.iter().enumerate() {
            let rel_off = (idx * align) as u32;
            let byte_off = vtable_off + rel_off;
            match entry {
                VtblEntry::MetadataDropInPlace => {
                    let drop_inst = Instance::resolve_drop_glue(self.tcx, src_ty);
                    let fid_opt = if let Some(&id) = self.fn_ids.get(&drop_inst) {
                        Some(id)
                    } else if src_ty.needs_drop(
                        self.tcx,
                        rustc_middle::ty::TypingEnv::fully_monomorphized(),
                    ) && !drop_inst.def_id().is_local()
                        && drop_inst.args.is_empty()
                        && self.tcx.is_reachable_non_generic(drop_inst.def_id())
                    {
                        let sym_name = self.tcx.symbol_name(drop_inst).name.to_owned();
                        Some(self.get_or_insert_fn_import(sym_name))
                    } else {
                        None
                    };
                    if let Some(fid) = fid_opt {
                        let slot = self.func_table.intern(fid);
                        self.link_fixups.push(LinkFixup {
                            source: LinkFixupSource::DataSlab,
                            width,
                            target: LinkFixupTarget::FuncTableSlot,
                            source_func_id: 0,
                            source_idx: byte_off,
                            target_idx: slot,
                            addend: 0,
                        });
                    }
                }
                VtblEntry::MetadataSize => {
                    write_word(self.data_slab, byte_off as usize, layout.size.bytes());
                }
                VtblEntry::MetadataAlign => {
                    write_word(self.data_slab, byte_off as usize, layout.align.bytes());
                }
                VtblEntry::Vacant => {}
                VtblEntry::Method(inst) => {
                    let fid_opt = if let Some(&id) = self.fn_ids.get(inst) {
                        Some(id)
                    } else if !inst.def_id().is_local()
                        && inst.args.is_empty()
                        && self.tcx.is_reachable_non_generic(inst.def_id())
                    {
                        let sym_name = self.tcx.symbol_name(*inst).name.to_owned();
                        Some(self.get_or_insert_fn_import(sym_name))
                    } else {
                        None
                    };
                    if let Some(fid) = fid_opt {
                        let slot = self.func_table.intern(fid);
                        self.link_fixups.push(LinkFixup {
                            source: LinkFixupSource::DataSlab,
                            width,
                            target: LinkFixupTarget::FuncTableSlot,
                            source_func_id: 0,
                            source_idx: byte_off,
                            target_idx: slot,
                            addend: 0,
                        });
                    }
                }
                VtblEntry::TraitVPtr(trait_ref) => {
                    let super_dyn = Ty::new_dynamic(
                        self.tcx,
                        self.tcx.mk_poly_existential_predicates(&[
                            rustc_middle::ty::Binder::dummy(
                                rustc_middle::ty::ExistentialPredicate::Trait(
                                    rustc_middle::ty::ExistentialTraitRef::erase_self_ty(
                                        self.tcx, *trait_ref,
                                    ),
                                ),
                            ),
                        ]),
                        self.tcx.lifetimes.re_erased,
                    );
                    let super_off = self.emit_vtable(src_ty, super_dyn);
                    self.link_fixups.push(LinkFixup {
                        source: LinkFixupSource::DataSlab,
                        width,
                        target: LinkFixupTarget::SlabOffset,
                        source_func_id: 0,
                        source_idx: byte_off,
                        target_idx: super_off,
                        addend: 0,
                    });
                }
            }
        }
        vtable_off
    }

    fn get_or_insert_fn_import(&mut self, sym_name: String) -> u32 {
        if let Some(&id) = self.fn_import_ids.get(&sym_name) {
            return id;
        }
        let id = *self.next_fn_id;
        *self.next_fn_id = id
            .checked_add(1)
            .unwrap_or_else(|| self.tcx.dcx().fatal("SRK function import ID exceeds u32"));
        self.fn_import_ids.insert(sym_name.clone(), id);
        self.symbols.push(Symbol {
            kind: SymbolKind::FnImport,
            flags: 0,
            target_idx: id,
            name: sym_name,
        });
        id
    }

    fn record_host_import(&mut self, host_id: u16, name: &str) {
        if !self
            .host_imports
            .iter()
            .any(|imp| imp.host_id == host_id && imp.name == name)
        {
            self.host_imports.push(HostImport {
                host_id,
                name: name.to_owned(),
            });
        }
    }

    fn emit_const_srk(&mut self, blk_idx: usize, ty: SrkType, val: u64) -> u32 {
        if ty == SrkType::I64 || ty == SrkType::RawPtr {
            let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
            self.func.const_u64.push(val);
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstI64, ty, InstFlags(0), 0, 0, cidx),
            )
        } else {
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ConstI32, ty, InstFlags(0), 0, 0, val as u32),
            )
        }
    }

    fn emit_bitreverse(&mut self, blk_idx: usize, val: u32, ty: SrkType, bits: u64) -> u32 {
        let mut v = match bits {
            8 | 16 => val,
            32 => self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::Bswap, SrkType::I32, InstFlags(0), val, 0, 0),
            ),
            64 => self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::Bswap, SrkType::I64, InstFlags(0), val, 0, 0),
            ),
            _ => val,
        };
        if bits == 16 {
            let sh8 = self.emit_const_srk(blk_idx, ty, 8);
            let hi = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ShrU, ty, InstFlags(0), v, sh8, 0),
            );
            let lo = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::Shl, ty, InstFlags(0), v, sh8, 0),
            );
            let mask16 = self.emit_const_srk(blk_idx, ty, 0xFFFF);
            let or = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::BitOr, ty, InstFlags(InstFlags::COMMUTATIVE), hi, lo, 0),
            );
            v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::BitAnd, ty, InstFlags(InstFlags::COMMUTATIVE), or, mask16, 0),
            );
        }
        let masks: &[(u64, u64)] = if ty == SrkType::I64 {
            &[
                (0x5555_5555_5555_5555, 1),
                (0x3333_3333_3333_3333, 2),
                (0x0F0F_0F0F_0F0F_0F0F, 4),
            ]
        } else {
            &[(0x5555_5555, 1), (0x3333_3333, 2), (0x0F0F_0F0F, 4)]
        };
        for &(mask, shift) in masks {
            let m = self.emit_const_srk(blk_idx, ty, mask);
            let sh = self.emit_const_srk(blk_idx, ty, shift);
            let even = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::BitAnd, ty, InstFlags(InstFlags::COMMUTATIVE), v, m, 0),
            );
            let odd = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::ShrU, ty, InstFlags(0), v, sh, 0),
            );
            let odd_m = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::BitAnd, ty, InstFlags(InstFlags::COMMUTATIVE), odd, m, 0),
            );
            let even_sh = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::Shl, ty, InstFlags(0), even, sh, 0),
            );
            v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    Opcode::BitOr,
                    ty,
                    InstFlags(InstFlags::COMMUTATIVE),
                    even_sh,
                    odd_m,
                    0,
                ),
            );
        }
        if bits == 8 {
            let m8 = self.emit_const_srk(blk_idx, ty, 0xFF);
            v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::BitAnd, ty, InstFlags(InstFlags::COMMUTATIVE), v, m8, 0),
            );
        }
        v
    }

    fn emit_read_discriminant(
        &mut self,
        blk_idx: usize,
        place: &Place<'tcx>,
        out_ty: SrkType,
    ) -> u32 {
        let place_ty = self.monomorphize(place.ty(&self.body.local_decls, self.tcx).ty);
        let layout_env =
            rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(place_ty);
        let layout = match self.tcx.layout_of(layout_env) {
            Ok(l) => l,
            Err(_) => {
                let raw = self.lower_place_read(blk_idx, place);
                return self.emit_cast_to_ty(blk_idx, raw, out_ty);
            }
        };
        let (tag_field, tag_encoding, tag_scalar) = match &layout.variants {
            Variants::Empty => return self.emit_const_srk(blk_idx, out_ty, 0),
            Variants::Single { index } => {
                let discr_val = place_ty
                    .discriminant_for_variant(self.tcx, *index)
                    .map(|d| d.val as u64)
                    .unwrap_or(index.as_u32() as u64);
                return self.emit_const_srk(blk_idx, out_ty, discr_val);
            }
            Variants::Multiple {
                tag,
                tag_encoding,
                tag_field,
                ..
            } => (tag_field.as_usize(), tag_encoding.clone(), tag.clone()),
        };

        let tag_off = layout.fields.offset(tag_field).bytes() as u32;
        let tag_size = tag_scalar.size(&self.tcx).bytes();
        let tag_signed = tag_scalar.is_signed();
        let (lop, lty) = load_op_for_scalar_bytes(tag_size, tag_signed);
        let tag_val = if let Some((addr, base_off, _)) = self.resolve_deref_place_addr(blk_idx, place)
        {
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    lop,
                    lty,
                    InstFlags(InstFlags::CAN_FAULT),
                    addr,
                    0,
                    base_off.saturating_add(tag_off),
                ),
            )
        } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), addr, 0, tag_off),
            )
        } else {
            let p_srk = ty_to_srk(place_ty);
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    Opcode::LocalGet,
                    p_srk,
                    InstFlags(0),
                    0,
                    0,
                    place.local.index() as u32,
                ),
            );
            if p_srk == SrkType::RawPtr {
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), v, 0, tag_off),
                )
            } else {
                self.emit_cast_to_ty(blk_idx, v, lty)
            }
        };

        match tag_encoding {
            TagEncoding::Direct => self.emit_cast_to_ty(blk_idx, tag_val, out_ty),
            TagEncoding::Niche {
                untagged_variant,
                niche_variants,
                niche_start,
            } => {
                let mut cur = self.emit_const_srk(
                    blk_idx,
                    out_ty,
                    place_ty
                        .discriminant_for_variant(self.tcx, untagged_variant)
                        .map(|d| d.val as u64)
                        .unwrap_or(untagged_variant.as_u32() as u64),
                );
                let tag_i = self.emit_cast_to_ty(blk_idx, tag_val, SrkType::I64);
                let start_idx = niche_variants.start.as_u32();
                let end_idx = niche_variants.last.as_u32();
                for vi in start_idx..=end_idx {
                    let vidx = rustc_abi::VariantIdx::from_u32(vi);
                    let expected_tag = niche_start.wrapping_add((vi - start_idx) as u128) as u64;
                    let exp_c = self.emit_const_srk(blk_idx, SrkType::I64, expected_tag);
                    let is_eq = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::IcmpEq,
                            SrkType::I32,
                            InstFlags(InstFlags::COMMUTATIVE),
                            tag_i,
                            exp_c,
                            0,
                        ),
                    );
                    let discr_val = place_ty
                        .discriminant_for_variant(self.tcx, vidx)
                        .map(|d| d.val as u64)
                        .unwrap_or(vi as u64);
                    let d_const = self.emit_const_srk(blk_idx, out_ty, discr_val);
                    cur = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Select, out_ty, InstFlags(0), d_const, cur, is_eq),
                    );
                }
                cur
            }
        }
    }

    fn emit_load_128(&mut self, blk_idx: usize, ptr: u32) -> (u32, u32) {
        let lo = self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::LinLoad,
                SrkType::I64,
                InstFlags(InstFlags::CAN_FAULT),
                ptr,
                0,
                0,
            ),
        );
        let hi = self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::LinLoad,
                SrkType::I64,
                InstFlags(InstFlags::CAN_FAULT),
                ptr,
                0,
                8,
            ),
        );
        (lo, hi)
    }

    fn emit_store_128(&mut self, blk_idx: usize, ptr: u32, lo: u32, hi: u32) {
        self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::LinStore,
                SrkType::Void,
                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                ptr,
                lo,
                0,
            ),
        );
        self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::LinStore,
                SrkType::Void,
                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                ptr,
                hi,
                8,
            ),
        );
    }

    fn emit_mul_u64_wide(&mut self, blk_idx: usize, a: u32, b: u32) -> (u32, u32) {
        // Exact 64x64 -> 128 unsigned multiply using 32-bit schoolbook limbs.
        let mask32 = self.emit_const_srk(blk_idx, SrkType::I64, 0xFFFF_FFFF);
        let c32 = self.emit_const_srk(blk_idx, SrkType::I64, 32);
        let a0 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::BitAnd, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a, mask32, 0),
        );
        let a1 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), a, c32, 0),
        );
        let b0 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::BitAnd, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), b, mask32, 0),
        );
        let b1 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), b, c32, 0),
        );
        let p00 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a0, b0, 0),
        );
        let p01 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a0, b1, 0),
        );
        let p10 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a1, b0, 0),
        );
        let p11 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a1, b1, 0),
        );
        let p00_hi = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), p00, c32, 0),
        );
        let mid1 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), p00_hi, p01, 0),
        );
        let mid1_lo = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::BitAnd, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), mid1, mask32, 0),
        );
        let mid1_hi = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), mid1, c32, 0),
        );
        let mid2 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), mid1_lo, p10, 0),
        );
        let mid2_hi = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), mid2, c32, 0),
        );
        let lo = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), a, b, 0),
        );
        let h1 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), p11, mid1_hi, 0),
        );
        let hi = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), h1, mid2_hi, 0),
        );
        (lo, hi)
    }

    fn emit_i128_cmp(
        &mut self,
        blk_idx: usize,
        op: BinOp,
        l_lo: u32,
        l_hi: u32,
        r_lo: u32,
        r_hi: u32,
        signed: bool,
    ) -> u32 {
        match op {
            BinOp::Eq => {
                let lo_eq = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpEq, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_lo, r_lo, 0),
                );
                let hi_eq = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpEq, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_hi, 0),
                );
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitAnd, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), lo_eq, hi_eq, 0),
                )
            }
            BinOp::Ne => {
                let lo_ne = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_lo, r_lo, 0),
                );
                let hi_ne = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_hi, 0),
                );
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitOr, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), lo_ne, hi_ne, 0),
                )
            }
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                let hi_eq = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpEq, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_hi, 0),
                );
                let (hi_op, lo_op) = match (op, signed) {
                    (BinOp::Lt, true) => (Opcode::IcmpSlt, Opcode::IcmpUlt),
                    (BinOp::Lt, false) => (Opcode::IcmpUlt, Opcode::IcmpUlt),
                    (BinOp::Le, true) => (Opcode::IcmpSlt, Opcode::IcmpUle),
                    (BinOp::Le, false) => (Opcode::IcmpUlt, Opcode::IcmpUle),
                    (BinOp::Gt, true) => (Opcode::IcmpSgt, Opcode::IcmpUgt),
                    (BinOp::Gt, false) => (Opcode::IcmpUgt, Opcode::IcmpUgt),
                    (BinOp::Ge, true) => (Opcode::IcmpSgt, Opcode::IcmpUge),
                    (BinOp::Ge, false) => (Opcode::IcmpUgt, Opcode::IcmpUge),
                    _ => unreachable!(),
                };
                let lo_c = self
                    .func
                    .emit_inst(blk_idx, SrkInst::new(lo_op, SrkType::I32, InstFlags(0), l_lo, r_lo, 0));
                let hi_c = self
                    .func
                    .emit_inst(blk_idx, SrkInst::new(hi_op, SrkType::I32, InstFlags(0), l_hi, r_hi, 0));
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I32, InstFlags(0), lo_c, hi_c, hi_eq),
                )
            }
            BinOp::Cmp => {
                let gt = self.emit_i128_cmp(blk_idx, BinOp::Gt, l_lo, l_hi, r_lo, r_hi, signed);
                let lt = self.emit_i128_cmp(blk_idx, BinOp::Lt, l_lo, l_hi, r_lo, r_hi, signed);
                self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I32, InstFlags(0), gt, lt, 0),
                )
            }
            _ => unreachable!("non-comparison op passed to emit_i128_cmp"),
        }
    }

    fn emit_i128_binop(
        &mut self,
        blk_idx: usize,
        op: BinOp,
        l_lo: u32,
        l_hi: u32,
        r_lo: u32,
        r_hi: u32,
        signed: bool,
    ) -> Option<(u32, u32)> {
        match op {
            BinOp::BitAnd | BinOp::BitOr | BinOp::BitXor => {
                let sop = match op {
                    BinOp::BitAnd => Opcode::BitAnd,
                    BinOp::BitOr => Opcode::BitOr,
                    _ => Opcode::BitXor,
                };
                let lo = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(sop, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_lo, r_lo, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(sop, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_hi, 0),
                );
                Some((lo, hi))
            }
            BinOp::Add | BinOp::AddUnchecked => {
                let lo = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_lo, r_lo, 0),
                );
                let carry_i32 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpUlt, SrkType::I32, InstFlags(0), lo, l_lo, 0),
                );
                let carry = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Zext, SrkType::I64, InstFlags(0), carry_i32, 0, 0),
                );
                let h0 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_hi, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), h0, carry, 0),
                );
                Some((lo, hi))
            }
            BinOp::Sub | BinOp::SubUnchecked => {
                let lo = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), l_lo, r_lo, 0),
                );
                let borrow_i32 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpUlt, SrkType::I32, InstFlags(0), l_lo, r_lo, 0),
                );
                let borrow = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Zext, SrkType::I64, InstFlags(0), borrow_i32, 0, 0),
                );
                let h0 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), l_hi, r_hi, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), h0, borrow, 0),
                );
                Some((lo, hi))
            }
            BinOp::Mul | BinOp::MulUnchecked => {
                let (p_lo, p_hi) = self.emit_mul_u64_wide(blk_idx, l_lo, r_lo);
                let c1 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_lo, r_hi, 0),
                );
                let c2 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Mul, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), l_hi, r_lo, 0),
                );
                let h1 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), p_hi, c1, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Add, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), h1, c2, 0),
                );
                Some((p_lo, hi))
            }
            BinOp::Shl | BinOp::ShlUnchecked => {
                let mask127 = self.emit_const_srk(blk_idx, SrkType::I64, 127);
                let c64 = self.emit_const_srk(blk_idx, SrkType::I64, 64);
                let zero = self.emit_const_srk(blk_idx, SrkType::I64, 0);
                let sh = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitAnd, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), r_lo, mask127, 0),
                );
                let ge64 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpUge, SrkType::I32, InstFlags(0), sh, c64, 0),
                );
                let eq0 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpEq, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), sh, zero, 0),
                );
                let sh_m64 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), sh, c64, 0),
                );
                let inv_sh = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), c64, sh, 0),
                );
                let lo_small = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), l_lo, sh, 0),
                );
                let lo = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), zero, lo_small, ge64),
                );
                let hi_part1 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), l_hi, sh, 0),
                );
                let carry_raw = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), l_lo, inv_sh, 0),
                );
                let carry = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), zero, carry_raw, eq0),
                );
                let hi_small = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), hi_part1, carry, 0),
                );
                let hi_big = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), l_lo, sh_m64, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), hi_big, hi_small, ge64),
                );
                Some((lo, hi))
            }
            BinOp::Shr | BinOp::ShrUnchecked => {
                let mask127 = self.emit_const_srk(blk_idx, SrkType::I64, 127);
                let c64 = self.emit_const_srk(blk_idx, SrkType::I64, 64);
                let c63 = self.emit_const_srk(blk_idx, SrkType::I64, 63);
                let zero = self.emit_const_srk(blk_idx, SrkType::I64, 0);
                let sh = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitAnd, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), r_lo, mask127, 0),
                );
                let ge64 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpUge, SrkType::I32, InstFlags(0), sh, c64, 0),
                );
                let eq0 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::IcmpEq, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), sh, zero, 0),
                );
                let sh_m64 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), sh, c64, 0),
                );
                let inv_sh = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), c64, sh, 0),
                );
                let hi_shr_op = if signed { Opcode::ShrS } else { Opcode::ShrU };
                let hi_fill = if signed {
                    self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::ShrS, SrkType::I64, InstFlags(0), l_hi, c63, 0),
                    )
                } else {
                    zero
                };
                let hi_small = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(hi_shr_op, SrkType::I64, InstFlags(0), l_hi, sh, 0),
                );
                let hi = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), hi_fill, hi_small, ge64),
                );
                let lo_part1 = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), l_lo, sh, 0),
                );
                let carry_raw = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), l_hi, inv_sh, 0),
                );
                let carry = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), zero, carry_raw, eq0),
                );
                let lo_small = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), lo_part1, carry, 0),
                );
                let lo_big = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(hi_shr_op, SrkType::I64, InstFlags(0), l_hi, sh_m64, 0),
                );
                let lo = self.func.emit_inst(
                    blk_idx,
                    SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), lo_big, lo_small, ge64),
                );
                Some((lo, hi))
            }
            _ => None,
        }
    }

    fn emit_u128_divrem(
        &mut self,
        blk_idx: usize,
        n_lo: u32,
        n_hi: u32,
        d_lo: u32,
        d_hi: u32,
    ) -> (usize, u32, u32, u32, u32) {
        // Trap if divisor == 0.
        let zero = self.emit_const_srk(blk_idx, SrkType::I64, 0);
        let d_or = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), d_lo, d_hi, 0),
        );
        let d_nz = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), d_or, zero, 0),
        );
        let trap_blk = self.ensure_trap_block() as u32;

        // Allocate loop state locals: n_lo, n_hi, rem_lo, rem_hi, q_lo, q_hi, d_lo, d_hi, counter.
        let l_nlo = self.alloc_temp_local();
        let l_nhi = self.alloc_temp_local();
        let l_rlo = self.alloc_temp_local();
        let l_rhi = self.alloc_temp_local();
        let l_qlo = self.alloc_temp_local();
        let l_qhi = self.alloc_temp_local();
        let l_dlo = self.alloc_temp_local();
        let l_dhi = self.alloc_temp_local();
        let l_cnt = self.alloc_temp_local();
        let c128 = self.emit_const_srk(blk_idx, SrkType::I32, 128);
        for (slot, val) in [
            (l_nlo, n_lo),
            (l_nhi, n_hi),
            (l_rlo, zero),
            (l_rhi, zero),
            (l_qlo, zero),
            (l_qhi, zero),
            (l_dlo, d_lo),
            (l_dhi, d_hi),
            (l_cnt, c128),
        ] {
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::LocalSet, SrkType::Void, InstFlags(InstFlags::HAS_SIDE_EFFECT), val, 0, slot),
            );
        }

        let loop_blk = self.func.blocks.len();
        self.func.blocks.push(SrkBlock::default());
        let done_blk = self.func.blocks.len();
        self.func.blocks.push(SrkBlock::default());

        self.func.blocks[blk_idx].succ_count = 2;
        self.func.blocks[blk_idx].succ0 = (loop_blk as u32) + 1;
        self.func.blocks[blk_idx].succ1 = trap_blk + 1;
        self.func.emit_inst(
            blk_idx,
            SrkInst::new(
                Opcode::BrIf,
                SrkType::Void,
                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                d_nz,
                0,
                loop_blk as u32,
            ),
        );

        // Loop body: shift top bit of n into rem; if rem >= d, rem -= d and q |= 1.
        let cur_nlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_nlo));
        let cur_nhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_nhi));
        let cur_rlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_rlo));
        let cur_rhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_rhi));
        let cur_qlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_qlo));
        let cur_qhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_qhi));
        let cur_dlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_dlo));
        let cur_dhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_dhi));
        let cur_cnt = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::LocalGet, SrkType::I32, InstFlags(0), 0, 0, l_cnt));

        let c1_64 = self.emit_const_srk(loop_blk, SrkType::I64, 1);
        let c63_64 = self.emit_const_srk(loop_blk, SrkType::I64, 63);
        let c1_32 = self.emit_const_srk(loop_blk, SrkType::I32, 1);
        let c0_32 = self.emit_const_srk(loop_blk, SrkType::I32, 0);

        let top_bit = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), cur_nhi, c63_64, 0));
        let n_carry = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), cur_nlo, c63_64, 0));
        let next_nlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_nlo, c1_64, 0));
        let nhi_sh = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_nhi, c1_64, 0));
        let next_nhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), nhi_sh, n_carry, 0));

        let r_carry = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), cur_rlo, c63_64, 0));
        let rlo_sh = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_rlo, c1_64, 0));
        let cand_rlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), rlo_sh, top_bit, 0));
        let rhi_sh = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_rhi, c1_64, 0));
        let cand_rhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), rhi_sh, r_carry, 0));

        let ge = self.emit_i128_cmp(loop_blk, BinOp::Ge, cand_rlo, cand_rhi, cur_dlo, cur_dhi, false);
        let (sub_rlo, sub_rhi) = self
            .emit_i128_binop(loop_blk, BinOp::Sub, cand_rlo, cand_rhi, cur_dlo, cur_dhi, false)
            .unwrap();
        let next_rlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), sub_rlo, cand_rlo, ge));
        let next_rhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), sub_rhi, cand_rhi, ge));

        let q_carry = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), cur_qlo, c63_64, 0));
        let qlo_sh = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_qlo, c1_64, 0));
        let ge_64 = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Zext, SrkType::I64, InstFlags(0), ge, 0, 0));
        let next_qlo = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), qlo_sh, ge_64, 0));
        let qhi_sh = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Shl, SrkType::I64, InstFlags(0), cur_qhi, c1_64, 0));
        let next_qhi = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::BitOr, SrkType::I64, InstFlags(InstFlags::COMMUTATIVE), qhi_sh, q_carry, 0));

        let next_cnt = self.func.emit_inst(loop_blk, SrkInst::new(Opcode::Sub, SrkType::I32, InstFlags(0), cur_cnt, c1_32, 0));
        for (slot, val) in [
            (l_nlo, next_nlo),
            (l_nhi, next_nhi),
            (l_rlo, next_rlo),
            (l_rhi, next_rhi),
            (l_qlo, next_qlo),
            (l_qhi, next_qhi),
            (l_cnt, next_cnt),
        ] {
            self.func.emit_inst(
                loop_blk,
                SrkInst::new(Opcode::LocalSet, SrkType::Void, InstFlags(InstFlags::HAS_SIDE_EFFECT), val, 0, slot),
            );
        }
        let cont = self.func.emit_inst(
            loop_blk,
            SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), next_cnt, c0_32, 0),
        );
        self.func.blocks[loop_blk].succ_count = 2;
        self.func.blocks[loop_blk].succ0 = (loop_blk as u32) + 1;
        self.func.blocks[loop_blk].succ1 = (done_blk as u32) + 1;
        self.func.emit_inst(
            loop_blk,
            SrkInst::new(
                Opcode::BrIf,
                SrkType::Void,
                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                cont,
                0,
                loop_blk as u32,
            ),
        );

        let out_qlo = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_qlo));
        let out_qhi = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_qhi));
        let out_rlo = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_rlo));
        let out_rhi = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I64, InstFlags(0), 0, 0, l_rhi));
        (done_blk, out_qlo, out_qhi, out_rlo, out_rhi)
    }

    fn emit_i128_divrem(
        &mut self,
        blk_idx: usize,
        is_rem: bool,
        signed: bool,
        n_lo: u32,
        n_hi: u32,
        d_lo: u32,
        d_hi: u32,
    ) -> (usize, u32, u32) {
        if !signed {
            let (done_blk, q_lo, q_hi, r_lo, r_hi) =
                self.emit_u128_divrem(blk_idx, n_lo, n_hi, d_lo, d_hi);
            return if is_rem {
                (done_blk, r_lo, r_hi)
            } else {
                (done_blk, q_lo, q_hi)
            };
        }
        let zero = self.emit_const_srk(blk_idx, SrkType::I64, 0);
        let c63 = self.emit_const_srk(blk_idx, SrkType::I64, 63);
        let n_sign = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), n_hi, c63, 0));
        let d_sign = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::ShrU, SrkType::I64, InstFlags(0), d_hi, c63, 0));
        let n_neg_i32 = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Trunc, SrkType::I32, InstFlags(0), n_sign, 0, 0));
        let d_neg_i32 = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Trunc, SrkType::I32, InstFlags(0), d_sign, 0, 0));
        let q_neg_i32 = self.func.emit_inst(
            blk_idx,
            SrkInst::new(Opcode::BitXor, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), n_neg_i32, d_neg_i32, 0),
        );
        let (neg_nlo, neg_nhi) = self.emit_i128_binop(blk_idx, BinOp::Sub, zero, zero, n_lo, n_hi, true).unwrap();
        let (neg_dlo, neg_dhi) = self.emit_i128_binop(blk_idx, BinOp::Sub, zero, zero, d_lo, d_hi, true).unwrap();
        let abs_nlo = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), neg_nlo, n_lo, n_neg_i32));
        let abs_nhi = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), neg_nhi, n_hi, n_neg_i32));
        let abs_dlo = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), neg_dlo, d_lo, d_neg_i32));
        let abs_dhi = self.func.emit_inst(blk_idx, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), neg_dhi, d_hi, d_neg_i32));

        let l_qneg = self.alloc_temp_local();
        let l_nneg = self.alloc_temp_local();
        self.func.emit_inst(blk_idx, SrkInst::new(Opcode::LocalSet, SrkType::Void, InstFlags(InstFlags::HAS_SIDE_EFFECT), q_neg_i32, 0, l_qneg));
        self.func.emit_inst(blk_idx, SrkInst::new(Opcode::LocalSet, SrkType::Void, InstFlags(InstFlags::HAS_SIDE_EFFECT), n_neg_i32, 0, l_nneg));

        let (done_blk, q_lo, q_hi, r_lo, r_hi) =
            self.emit_u128_divrem(blk_idx, abs_nlo, abs_nhi, abs_dlo, abs_dhi);

        let z_done = self.emit_const_srk(done_blk, SrkType::I64, 0);
        if is_rem {
            let nneg = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I32, InstFlags(0), 0, 0, l_nneg));
            let (nr_lo, nr_hi) = self.emit_i128_binop(done_blk, BinOp::Sub, z_done, z_done, r_lo, r_hi, true).unwrap();
            let res_lo = self.func.emit_inst(done_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), nr_lo, r_lo, nneg));
            let res_hi = self.func.emit_inst(done_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), nr_hi, r_hi, nneg));
            (done_blk, res_lo, res_hi)
        } else {
            let qneg = self.func.emit_inst(done_blk, SrkInst::new(Opcode::LocalGet, SrkType::I32, InstFlags(0), 0, 0, l_qneg));
            let (nq_lo, nq_hi) = self.emit_i128_binop(done_blk, BinOp::Sub, z_done, z_done, q_lo, q_hi, true).unwrap();
            let res_lo = self.func.emit_inst(done_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), nq_lo, q_lo, qneg));
            let res_hi = self.func.emit_inst(done_blk, SrkInst::new(Opcode::Select, SrkType::I64, InstFlags(0), nq_hi, q_hi, qneg));
            (done_blk, res_lo, res_hi)
        }
    }

    fn emit_cast_to_ty(&mut self, blk_idx: usize, val: u32, dst_ty: SrkType) -> u32 {
        if dst_ty == SrkType::Void {
            return val;
        }
        let src_ty = self
            .func
            .insts
            .get((val.saturating_sub(1)) as usize)
            .map(|i| i.ty)
            .unwrap_or(dst_ty);
        if src_ty == dst_ty {
            return val;
        }
        let cop = match (src_ty, dst_ty) {
            (SrkType::I32, SrkType::I64) => Opcode::Zext,
            (SrkType::I64, SrkType::I32) => Opcode::Trunc,
            _ => Opcode::Bitcast,
        };
        self.func
            .emit_inst(blk_idx, SrkInst::new(cop, dst_ty, InstFlags(0), val, 0, 0))
    }

    fn emit_set_discriminant(
        &mut self,
        blk_idx: usize,
        place: &Place<'tcx>,
        variant_index: rustc_abi::VariantIdx,
    ) {
        let place_ty = self.monomorphize(place.ty(&self.body.local_decls, self.tcx).ty);
        let layout_env =
            rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(place_ty);
        let (tag_off, tag_bytes, tag_val_u64) = match self.tcx.layout_of(layout_env) {
            Ok(layout) => match &layout.variants {
                Variants::Single { .. } | Variants::Empty => return,
                Variants::Multiple {
                    tag,
                    tag_encoding,
                    tag_field,
                    ..
                } => {
                    let off = layout.fields.offset(tag_field.as_usize()).bytes() as u32;
                    let sz = tag.size(&self.tcx).bytes();
                    let val = match tag_encoding {
                        TagEncoding::Direct => place_ty
                            .discriminant_for_variant(self.tcx, variant_index)
                            .map(|d| d.val as u64)
                            .unwrap_or(variant_index.as_u32() as u64),
                        TagEncoding::Niche {
                            untagged_variant,
                            niche_variants,
                            niche_start,
                        } => {
                            if variant_index == *untagged_variant {
                                return;
                            }
                            let delta = variant_index
                                .as_u32()
                                .saturating_sub(niche_variants.start.as_u32());
                            niche_start.wrapping_add(delta as u128) as u64
                        }
                    };
                    (off, sz, val)
                }
            },
            Err(_) => {
                let d = place_ty
                    .discriminant_for_variant(self.tcx, variant_index)
                    .map(|d| d.val as u64)
                    .unwrap_or(variant_index.as_u32() as u64);
                (0, 4, d)
            }
        };

        let val_ty = if tag_bytes > 4 {
            SrkType::I64
        } else {
            SrkType::I32
        };
        let c = self.emit_const_srk(blk_idx, val_ty, tag_val_u64);
        let sop = store_op_for_scalar_bytes(tag_bytes);
        if let Some((addr, base_off, _)) = self.resolve_deref_place_addr(blk_idx, place) {
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    sop,
                    SrkType::Void,
                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                    addr,
                    c,
                    base_off.saturating_add(tag_off),
                ),
            );
        } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
            self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    sop,
                    SrkType::Void,
                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                    addr,
                    c,
                    tag_off,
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

    fn emit_scale_bytes(&mut self, blk_idx: usize, count_val: u32, elem_size: u64) -> u32 {
        if elem_size == 1 {
            return count_val;
        }
        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
        self.func.const_u64.push(elem_size);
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
                count_val,
                stride_v,
                0,
            ),
        )
    }

    fn lower_place_read(&mut self, blk_idx: usize, place: &Place<'tcx>) -> u32 {
        let local_idx = place.local.index() as u32;
        let base_ty = self.monomorphize(self.body.local_decls[place.local].ty);
        let base_srk = ty_to_srk(base_ty);
        if place.projection.is_empty() {
            if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                if is_scalar_slot_ty(self.tcx, base_ty) {
                    let (lop, lty) = load_op_for_ty(base_ty);
                    let v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), addr, 0, 0),
                    );
                    attach_type_facts(self.tcx, &mut self.func, v, base_ty);
                    return v;
                }
                attach_type_facts(self.tcx, &mut self.func, addr, base_ty);
                return addr;
            }
            let v = self.func.emit_inst(
                blk_idx,
                SrkInst::new(Opcode::LocalGet, base_srk, InstFlags(0), 0, 0, local_idx),
            );
            attach_type_facts(self.tcx, &mut self.func, v, base_ty);
            return v;
        }
        if let Some((addr, const_off, elem_ty)) = self.resolve_deref_place_addr(blk_idx, place) {
            if !is_scalar_slot_ty(self.tcx, elem_ty) {
                let ptr = self.emit_offset_ptr(blk_idx, addr, const_off);
                attach_type_facts(self.tcx, &mut self.func, ptr, elem_ty);
                return ptr;
            }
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
            Operand::RuntimeChecks(check) => self.func.emit_inst(
                blk_idx,
                SrkInst::new(
                    Opcode::ConstI32,
                    SrkType::I32,
                    InstFlags(0),
                    0,
                    0,
                    u32::from(check.value(self.tcx.sess)),
                ),
            ),
        }
    }

    fn lower_rvalue(&mut self, blk_idx: usize, dest_ty: Ty<'tcx>, rv: &Rvalue<'tcx>) -> u32 {
        let out_ty = ty_to_srk(dest_ty);
        match rv {
            Rvalue::Use(op, _) => self.lower_operand(blk_idx, op),
            Rvalue::CopyForDeref(place) => self.lower_place_read(blk_idx, place),
            Rvalue::BinaryOp(op, operands) => {
                let (lhs, rhs) = &**operands;
                let mut l = self.lower_operand(blk_idx, lhs);
                let mut r = self.lower_operand(blk_idx, rhs);
                let l_ty = self.monomorphize(lhs.ty(self.body, self.tcx));
                let r_ty = self.monomorphize(rhs.ty(self.body, self.tcx));
                if is_128_ty(l_ty)
                    && matches!(
                        op,
                        BinOp::Eq
                            | BinOp::Ne
                            | BinOp::Lt
                            | BinOp::Le
                            | BinOp::Gt
                            | BinOp::Ge
                            | BinOp::Cmp
                    )
                {
                    let (l_lo, l_hi) = self.emit_load_128(blk_idx, l);
                    let (r_lo, r_hi) = self.emit_load_128(blk_idx, r);
                    let res = self.emit_i128_cmp(
                        blk_idx,
                        *op,
                        l_lo,
                        l_hi,
                        r_lo,
                        r_hi,
                        is_signed_ty(l_ty),
                    );
                    attach_type_facts(self.tcx, &mut self.func, res, dest_ty);
                    return res;
                }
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
                if *op == BinOp::Cmp {
                    let is_float = is_float_ty(l_ty);
                    let signed = is_signed_ty(l_ty);
                    let (gt_op, lt_op) = if is_float {
                        (Opcode::FcmpGt, Opcode::FcmpLt)
                    } else if signed {
                        (Opcode::IcmpSgt, Opcode::IcmpSlt)
                    } else {
                        (Opcode::IcmpUgt, Opcode::IcmpUlt)
                    };
                    let gt = self
                        .func
                        .emit_inst(blk_idx, SrkInst::new(gt_op, SrkType::I32, InstFlags(0), l, r, 0));
                    let lt = self
                        .func
                        .emit_inst(blk_idx, SrkInst::new(lt_op, SrkType::I32, InstFlags(0), l, r, 0));
                    let res = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(Opcode::Sub, SrkType::I32, InstFlags(0), gt, lt, 0),
                    );
                    attach_type_facts(self.tcx, &mut self.func, res, dest_ty);
                    return res;
                }
                if matches!(
                    op,
                    BinOp::AddWithOverflow | BinOp::SubWithOverflow | BinOp::MulWithOverflow
                ) {
                    self.tcx.dcx().fatal(format!(
                        "SRK backend encountered {op:?} outside direct stack-slot assignment"
                    ));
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
                            let z = if out_ty == SrkType::I64 {
                                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                                self.func.const_u64.push(0);
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                                )
                            } else {
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::ConstI32, out_ty, InstFlags(0), 0, 0, 0),
                                )
                            };
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Sub, out_ty, InstFlags(0), z, src, 0),
                            )
                        }
                    }
                    UnOp::PtrMetadata => {
                        let ptr_ty = self.monomorphize(op.ty(self.body, self.tcx));
                        let ptr_width = target_pointer_width(self.tcx) as u32;
                        if let Some(pointee) = ptr_ty.builtin_deref(true) {
                            if let TyKind::Array(_, len_const) = pointee.kind() {
                                if let Some(n) = len_const.try_to_target_usize(self.tcx) {
                                    let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                                    self.func.const_u64.push(n);
                                    let v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::ConstI64,
                                            out_ty,
                                            InstFlags(0),
                                            0,
                                            0,
                                            cidx,
                                        ),
                                    );
                                    attach_type_facts(self.tcx, &mut self.func, v, dest_ty);
                                    return v;
                                }
                            }
                        }
                        let (lop, lty) = load_op_for_ty(dest_ty);
                        let v = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                lop,
                                lty,
                                InstFlags(InstFlags::CAN_FAULT),
                                src,
                                0,
                                ptr_width,
                            ),
                        );
                        attach_type_facts(self.tcx, &mut self.func, v, dest_ty);
                        return v;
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
                        if *cast_kind == CastKind::PtrToPtr
                            && !is_scalar_slot_ty(self.tcx, src_ty)
                            && is_scalar_slot_ty(self.tcx, mono_target)
                        {
                            // Thinning a wide/fat pointer (`*const [T]` / `*const str` / `*const dyn Trait`)
                            // to a thin pointer (`*const u8`) loads the data pointer at offset 0.
                            let v = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinLoad,
                                    dst_srk,
                                    InstFlags(InstFlags::CAN_FAULT),
                                    src,
                                    0,
                                    0,
                                ),
                            );
                            attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                            return v;
                        }
                        if *cast_kind == CastKind::Transmute
                            && !is_scalar_slot_ty(self.tcx, src_ty)
                            && is_scalar_slot_ty(self.tcx, mono_target)
                        {
                            let v = match mono_target.kind() {
                                TyKind::Float(FloatTy::F32) => {
                                    let bits = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::LinLoad32U,
                                            SrkType::I32,
                                            InstFlags(InstFlags::CAN_FAULT),
                                            src,
                                            0,
                                            0,
                                        ),
                                    );
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::Bitcast, SrkType::F32, InstFlags(0), bits, 0, 0),
                                    )
                                }
                                TyKind::Float(FloatTy::F64) => {
                                    let bits = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::LinLoad,
                                            SrkType::I64,
                                            InstFlags(InstFlags::CAN_FAULT),
                                            src,
                                            0,
                                            0,
                                        ),
                                    );
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::Bitcast, SrkType::F64, InstFlags(0), bits, 0, 0),
                                    )
                                }
                                _ => {
                                    let (lop, lty) = load_op_for_ty(mono_target);
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(lop, lty, InstFlags(InstFlags::CAN_FAULT), src, 0, 0),
                                    )
                                }
                            };
                            attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                            return v;
                        }
                        if *cast_kind == CastKind::IntToInt
                            && is_128_ty(src_ty)
                            && !is_128_ty(mono_target)
                        {
                            let (lo, _) = self.emit_load_128(blk_idx, src);
                            let v = if dst_srk == SrkType::I32 {
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::Trunc, SrkType::I32, InstFlags(0), lo, 0, 0),
                                )
                            } else {
                                self.emit_cast_to_ty(blk_idx, lo, dst_srk)
                            };
                            attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                            return v;
                        }
                        let mut v = if src_srk == dst_srk {
                            src
                        } else if matches!((src_srk, dst_srk), (SrkType::I32, SrkType::I64)) {
                            let cast_op = if is_signed_ty(src_ty) {
                                Opcode::Sext
                            } else {
                                Opcode::Zext
                            };
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(cast_op, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        } else if matches!((src_srk, dst_srk), (SrkType::I64, SrkType::I32)) {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Trunc, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        } else {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Bitcast, dst_srk, InstFlags(0), src, 0, 0),
                            )
                        };
                        if *cast_kind == CastKind::IntToInt {
                            match mono_target.kind() {
                                TyKind::Uint(UintTy::U8) => {
                                    let mask = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 0xFF),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::BitAnd,
                                            SrkType::I32,
                                            InstFlags(InstFlags::COMMUTATIVE),
                                            v,
                                            mask,
                                            0,
                                        ),
                                    );
                                }
                                TyKind::Uint(UintTy::U16) => {
                                    let mask = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 0xFFFF),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::BitAnd,
                                            SrkType::I32,
                                            InstFlags(InstFlags::COMMUTATIVE),
                                            v,
                                            mask,
                                            0,
                                        ),
                                    );
                                }
                                TyKind::Int(IntTy::I8) => {
                                    let sh = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 24),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::Shl, SrkType::I32, InstFlags(0), v, sh, 0),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ShrS, SrkType::I32, InstFlags(0), v, sh, 0),
                                    );
                                }
                                TyKind::Int(IntTy::I16) => {
                                    let sh = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 16),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::Shl, SrkType::I32, InstFlags(0), v, sh, 0),
                                    );
                                    v = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::ShrS, SrkType::I32, InstFlags(0), v, sh, 0),
                                    );
                                }
                                _ => {}
                            }
                        }
                        attach_type_facts(self.tcx, &mut self.func, v, mono_target);
                        v
                    }
                    CastKind::PointerCoercion(pc, _) => {
                        use rustc_middle::ty::adjustment::PointerCoercion;
                        match pc {
                            PointerCoercion::MutToConstPointer | PointerCoercion::ArrayToPointer => src,
                            PointerCoercion::Unsize => {
                                let src_pointee = src_ty.builtin_deref(true);
                                let dst_pointee = mono_target.builtin_deref(true);
                                if let (Some(sp), Some(dp)) = (src_pointee, dst_pointee) {
                                    if let (TyKind::Array(_, len_const), TyKind::Slice(_)) =
                                        (sp.kind(), dp.kind())
                                    {
                                        if let Some(len) = len_const.try_to_target_usize(self.tcx) {
                                            // Materialize a 2-word `(data_ptr, len)` fat pointer slot in `data_slab`
                                            // or return via `FuncConst` metadata? Wait: caller expects a fat pointer
                                            // stored at a linear address; allocate a 2-word slot in the caller frame
                                            // only if called inside `StatementKind::Assign`, so here record a
                                            // constant-length helper or emit into a temporary `data_slab`? No,
                                            // `src` is dynamic! Emit `src` when `StatementKind::Assign` handles it.
                                            let _ = len;
                                        }
                                    }
                                }
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend does not yet support PointerCoercion::Unsize from {src_ty} to {mono_target} outside stack-slot assignment"
                                ));
                            }
                            PointerCoercion::ReifyFnPointer(_) | PointerCoercion::ClosureFnPointer(_) => {
                                if let TyKind::FnDef(def_id, substs) = src_ty.kind() {
                                    if let Ok(Some(inst)) = Instance::try_resolve(
                                        self.tcx,
                                        rustc_middle::ty::TypingEnv::fully_monomorphized(),
                                        *def_id,
                                        substs,
                                    ) {
                                        let fid = if let Some(&id) = self.fn_ids.get(&inst) {
                                            id
                                        } else {
                                            let sym_name =
                                                self.tcx.symbol_name(inst).name.to_owned();
                                            self.get_or_insert_fn_import(sym_name)
                                        };
                                        let slot = self.func_table.intern(fid);
                                        return self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                Opcode::FuncAddr,
                                                dst_srk,
                                                InstFlags(0),
                                                0,
                                                0,
                                                slot,
                                            ),
                                        );
                                    }
                                }
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend failed to reify fn pointer {src_ty} -> {mono_target}"
                                ));
                            }
                            other => self.tcx.dcx().fatal(format!(
                                "SRK backend does not yet support PointerCoercion::{other:?} from {src_ty} to {mono_target}"
                            )),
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
                    if !place.projection.is_empty() {
                        self.tcx.dcx().fatal(format!(
                            "SRK backend does not yet support taking address of projected stack local {place:?}"
                        ));
                    }
                    let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                    attach_type_facts(self.tcx, &mut self.func, addr, dest_ty);
                    addr
                } else {
                    self.tcx.dcx().fatal(format!(
                        "SRK backend cannot take address of non-stack-allocated place {place:?}"
                    ));
                }
            }
            Rvalue::Discriminant(place) => self.emit_read_discriminant(blk_idx, place, out_ty),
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
        let param_shift: u32 = if self.sret_local.is_some() { 1 } else { 0 };
        let mut arg_vals = Vec::with_capacity(arg_count);
        let sret_val_opt = if self.sret_local.is_some() {
            let sret_val = self.func.emit_inst(
                0,
                SrkInst::new(Opcode::BlockParam, SrkType::RawPtr, InstFlags(0), 0, 0, 0),
            );
            self.func.blocks[0].param_start = sret_val - 1;
            self.func.blocks[0].param_count += 1;
            Some(sret_val)
        } else {
            None
        };
        for arg_idx in 0..arg_count {
            let local = Local::from_usize(arg_idx + 1);
            let ty = self.monomorphize(self.body.local_decls[local].ty);
            let raw_srk_ty = ty_to_srk(ty);
            let srk_ty = if raw_srk_ty == SrkType::Void {
                SrkType::I32
            } else {
                raw_srk_ty
            };
            let v = self.func.emit_inst(
                0,
                SrkInst::new(
                    Opcode::BlockParam,
                    srk_ty,
                    InstFlags(0),
                    0,
                    0,
                    arg_idx as u32 + param_shift,
                ),
            );
            if arg_idx == 0 && param_shift == 0 {
                self.func.blocks[0].param_start = v - 1;
            }
            self.func.blocks[0].param_count += 1;
            self.locals.insert(local, v);
            attach_type_facts(self.tcx, &mut self.func, v, ty);
            arg_vals.push((local, v));
        }
        if let (Some(sret_slot), Some(sret_val)) = (self.sret_local, sret_val_opt) {
            self.func.emit_inst(
                0,
                SrkInst::new(
                    Opcode::LocalSet,
                    SrkType::Void,
                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                    sret_val,
                    0,
                    sret_slot,
                ),
            );
        }
        // Reserve linear-memory stack frame BEFORE storing arguments so address-taken
        // parameter locals (`&arg`) can be written directly into their stack slots.
        if let Some(fp_local) = self.frame_base_local {
            if self.host_native_pic {
                let fp_ptr = self.func.emit_inst(
                    0,
                    SrkInst::new(Opcode::HostStackAddr, SrkType::RawPtr, InstFlags(0), 0, 0, 0),
                );
                self.native_frame_inst = Some((fp_ptr - 1) as usize);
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
            } else {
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
        }

        for (local, v) in arg_vals {
            let mono_ty = self.monomorphize(self.body.local_decls[local].ty);
            if let Some(&slot_off) = self.stack_slots.get(&local) {
                let addr = self.emit_stack_slot_addr(0, slot_off);
                if is_scalar_slot_ty(self.tcx, mono_ty) {
                    let sop = store_op_for_ty(mono_ty);
                    self.func.emit_inst(
                        0,
                        SrkInst::new(
                            sop,
                            SrkType::Void,
                            InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                            addr,
                            v,
                            0,
                        ),
                    );
                    continue;
                } else if let Ok(layout) = self.tcx.layout_of(
                    rustc_middle::ty::TypingEnv::fully_monomorphized().as_query_input(mono_ty),
                ) {
                    let sz = layout.size.bytes();
                    if sz > 0 {
                        let len_v = self.emit_const_srk(0, SrkType::I64, sz);
                        self.func.emit_inst(
                            0,
                            SrkInst::new(
                                Opcode::LinMemoryCopy,
                                SrkType::Void,
                                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                addr,
                                v,
                                len_v,
                            ),
                        );
                    }
                    self.func.emit_inst(
                        0,
                        SrkInst::new(
                            Opcode::LocalSet,
                            SrkType::Void,
                            InstFlags(InstFlags::HAS_SIDE_EFFECT),
                            addr,
                            0,
                            local.index() as u32,
                        ),
                    );
                    continue;
                }
            }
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
            let mut blk_idx = bb.index();
            for stmt in &bb_data.statements {
                match &stmt.kind {
                    StatementKind::SetDiscriminant {
                        place,
                        variant_index,
                    } => {
                        self.emit_set_discriminant(blk_idx, place, *variant_index);
                    }
                    StatementKind::Assign(assign) => {
                    let (place, rvalue) = &**assign;
                    let assign_dst_ty = self.monomorphize(place.ty(&self.body.local_decls, self.tcx).ty);
                    if is_128_ty(assign_dst_ty) {
                        let res_128: Option<(u32, u32)> = match rvalue {
                            Rvalue::BinaryOp(op, operands) => {
                                let (lhs, rhs) = &**operands;
                                let l_ty = self.monomorphize(lhs.ty(self.body, self.tcx));
                                let r_ty = self.monomorphize(rhs.ty(self.body, self.tcx));
                                let l_ptr = self.lower_operand(blk_idx, lhs);
                                let r_val = self.lower_operand(blk_idx, rhs);
                                let (l_lo, l_hi) = self.emit_load_128(blk_idx, l_ptr);
                                let (r_lo, r_hi) = if is_128_ty(r_ty) {
                                    self.emit_load_128(blk_idx, r_val)
                                } else {
                                    let r_i64 = if ty_to_srk(r_ty) == SrkType::I32 {
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                if is_signed_ty(r_ty) {
                                                    Opcode::Sext
                                                } else {
                                                    Opcode::Zext
                                                },
                                                SrkType::I64,
                                                InstFlags(0),
                                                r_val,
                                                0,
                                                0,
                                            ),
                                        )
                                    } else {
                                        self.emit_cast_to_ty(blk_idx, r_val, SrkType::I64)
                                    };
                                    let z = self.emit_const_srk(blk_idx, SrkType::I64, 0);
                                    (r_i64, z)
                                };
                                if matches!(op, BinOp::Div | BinOp::Rem) {
                                    let (next_blk, res_lo, res_hi) = self.emit_i128_divrem(
                                        blk_idx,
                                        *op == BinOp::Rem,
                                        is_signed_ty(l_ty),
                                        l_lo,
                                        l_hi,
                                        r_lo,
                                        r_hi,
                                    );
                                    blk_idx = next_blk;
                                    Some((res_lo, res_hi))
                                } else {
                                    self.emit_i128_binop(
                                        blk_idx,
                                        *op,
                                        l_lo,
                                        l_hi,
                                        r_lo,
                                        r_hi,
                                        is_signed_ty(l_ty),
                                    )
                                }
                            }
                            Rvalue::UnaryOp(UnOp::Not, op) => {
                                let p = self.lower_operand(blk_idx, op);
                                let (lo, hi) = self.emit_load_128(blk_idx, p);
                                let ones = self.emit_const_srk(blk_idx, SrkType::I64, u64::MAX);
                                let nlo = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::BitXor,
                                        SrkType::I64,
                                        InstFlags(InstFlags::COMMUTATIVE),
                                        lo,
                                        ones,
                                        0,
                                    ),
                                );
                                let nhi = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::BitXor,
                                        SrkType::I64,
                                        InstFlags(InstFlags::COMMUTATIVE),
                                        hi,
                                        ones,
                                        0,
                                    ),
                                );
                                Some((nlo, nhi))
                            }
                            Rvalue::UnaryOp(UnOp::Neg, op) => {
                                let p = self.lower_operand(blk_idx, op);
                                let (lo, hi) = self.emit_load_128(blk_idx, p);
                                let z = self.emit_const_srk(blk_idx, SrkType::I64, 0);
                                self.emit_i128_binop(blk_idx, BinOp::Sub, z, z, lo, hi, true)
                            }
                            Rvalue::Cast(CastKind::IntToInt, op, _) => {
                                let s_ty = self.monomorphize(op.ty(self.body, self.tcx));
                                let sv = self.lower_operand(blk_idx, op);
                                if is_128_ty(s_ty) {
                                    Some(self.emit_load_128(blk_idx, sv))
                                } else {
                                    let signed = is_signed_ty(s_ty);
                                    let lo = if ty_to_srk(s_ty) == SrkType::I32 {
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                if signed { Opcode::Sext } else { Opcode::Zext },
                                                SrkType::I64,
                                                InstFlags(0),
                                                sv,
                                                0,
                                                0,
                                            ),
                                        )
                                    } else {
                                        self.emit_cast_to_ty(blk_idx, sv, SrkType::I64)
                                    };
                                    let hi = if signed {
                                        let c63 = self.emit_const_srk(blk_idx, SrkType::I64, 63);
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(Opcode::ShrS, SrkType::I64, InstFlags(0), lo, c63, 0),
                                        )
                                    } else {
                                        self.emit_const_srk(blk_idx, SrkType::I64, 0)
                                    };
                                    Some((lo, hi))
                                }
                            }
                            _ => None,
                        };
                        if let Some((lo, hi)) = res_128 {
                            let dst_addr = if let Some((addr, const_off, _)) =
                                self.resolve_deref_place_addr(blk_idx, place)
                            {
                                self.emit_offset_ptr(blk_idx, addr, const_off)
                            } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                                let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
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
                                addr
                            } else {
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend i128/u128 destination {place:?} has no stack slot"
                                ));
                            };
                            self.emit_store_128(blk_idx, dst_addr, lo, hi);
                            continue;
                        }
                    }
                    if let Rvalue::BinaryOp(op, operands) = rvalue {
                        if matches!(
                            op,
                            BinOp::AddWithOverflow
                                | BinOp::SubWithOverflow
                                | BinOp::MulWithOverflow
                        ) {
                            let (lhs, rhs) = &**operands;
                            let l = self.lower_operand(blk_idx, lhs);
                            let r = self.lower_operand(blk_idx, rhs);
                            let l_ty = self.monomorphize(lhs.ty(self.body, self.tcx));
                            let elem_srk = ty_to_srk(l_ty);
                            let signed = is_signed_ty(l_ty);
                            let (wrap_op, flags) = match op {
                                BinOp::AddWithOverflow => (Opcode::Add, InstFlags::COMMUTATIVE),
                                BinOp::SubWithOverflow => (Opcode::Sub, 0),
                                BinOp::MulWithOverflow => (Opcode::Mul, InstFlags::COMMUTATIVE),
                                _ => unreachable!(),
                            };
                            let res = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(wrap_op, elem_srk, InstFlags(flags), l, r, 0),
                            );
                            let zero = if elem_srk == SrkType::I64 {
                                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                                self.func.const_u64.push(0);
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
                            } else {
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::ConstI32,
                                        elem_srk,
                                        InstFlags(0),
                                        0,
                                        0,
                                        0,
                                    ),
                                )
                            };
                            let ovf = match (op, signed) {
                                (BinOp::AddWithOverflow, false) => self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::IcmpUlt, SrkType::I32, InstFlags(0), res, l, 0),
                                ),
                                (BinOp::AddWithOverflow, true) => {
                                    let x1 = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitXor, elem_srk, InstFlags(InstFlags::COMMUTATIVE), l, res, 0),
                                    );
                                    let x2 = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitXor, elem_srk, InstFlags(InstFlags::COMMUTATIVE), r, res, 0),
                                    );
                                    let both = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitAnd, elem_srk, InstFlags(InstFlags::COMMUTATIVE), x1, x2, 0),
                                    );
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::IcmpSlt, SrkType::I32, InstFlags(0), both, zero, 0),
                                    )
                                }
                                (BinOp::SubWithOverflow, false) => self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::IcmpUlt, SrkType::I32, InstFlags(0), l, r, 0),
                                ),
                                (BinOp::SubWithOverflow, true) => {
                                    let x1 = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitXor, elem_srk, InstFlags(InstFlags::COMMUTATIVE), l, r, 0),
                                    );
                                    let x2 = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitXor, elem_srk, InstFlags(InstFlags::COMMUTATIVE), l, res, 0),
                                    );
                                    let both = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitAnd, elem_srk, InstFlags(InstFlags::COMMUTATIVE), x1, x2, 0),
                                    );
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::IcmpSlt, SrkType::I32, InstFlags(0), both, zero, 0),
                                    )
                                }
                                (BinOp::MulWithOverflow, _) => {
                                    // Exact overflow flag: `l != 0 && (res / l) != r`
                                    let l_nz = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l, zero, 0),
                                    );
                                    let safe_l = if elem_srk == SrkType::I64 {
                                        let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                                        self.func.const_u64.push(1);
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(Opcode::ConstI64, SrkType::I64, InstFlags(0), 0, 0, cidx),
                                        )
                                    } else {
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(Opcode::ConstI32, elem_srk, InstFlags(0), 0, 0, 1),
                                        )
                                    };
                                    let denom = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::Select, elem_srk, InstFlags(0), l, safe_l, l_nz),
                                    );
                                    let div_op = if signed { Opcode::Sdiv } else { Opcode::Udiv };
                                    let q = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(div_op, elem_srk, InstFlags(InstFlags::CAN_FAULT), res, denom, 0),
                                    );
                                    let ne = self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::IcmpNe, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), q, r, 0),
                                    );
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(Opcode::BitAnd, SrkType::I32, InstFlags(InstFlags::COMMUTATIVE), l_nz, ne, 0),
                                    )
                                }
                                _ => unreachable!(),
                            };
                            let dest_ty = self.monomorphize(self.body.local_decls[place.local].ty);
                            let layout_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                                .as_query_input(dest_ty);
                            let (f0_off, f1_off) = self
                                .tcx
                                .layout_of(layout_env)
                                .map(|lay| {
                                    (
                                        lay.fields.offset(0).bytes() as u32,
                                        lay.fields.offset(1).bytes() as u32,
                                    )
                                })
                                .unwrap_or((0, if elem_srk == SrkType::I64 { 8 } else { 4 }));
                            let slot_off = *self
                                .stack_slots
                                .get(&place.local)
                                .expect("stack slot reserved for *WithOverflow");
                            let base = self.emit_stack_slot_addr(blk_idx, slot_off);
                            let sop = store_op_for_ty(l_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    base,
                                    res,
                                    f0_off,
                                ),
                            );
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinStore8,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    base,
                                    ovf,
                                    f1_off,
                                ),
                            );
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LocalSet,
                                    SrkType::Void,
                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                    base,
                                    0,
                                    place.local.index() as u32,
                                ),
                            );
                            continue;
                        }
                    }
                    if let Rvalue::Repeat(op, count_const) = rvalue {
                        let mono_count = self.monomorphize(*count_const);
                        let count = mono_count.try_to_target_usize(self.tcx).unwrap_or_else(|| {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend could not evaluate Rvalue::Repeat count {mono_count:?}"
                            ))
                        });
                        let elem_ty = self.monomorphize(op.ty(self.body, self.tcx));
                        let elem_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                            .as_query_input(elem_ty);
                        let elem_size = self
                            .tcx
                            .layout_of(elem_env)
                            .map(|l| l.size.bytes())
                            .unwrap_or(0);
                        let dst_addr = if let Some((addr, const_off, _)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            self.emit_offset_ptr(blk_idx, addr, const_off)
                        } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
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
                            addr
                        } else {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend Rvalue::Repeat destination {place:?} has no stack slot"
                            ));
                        };
                        let is_const_zero = match op {
                            Operand::Constant(c) => match c.const_ {
                                Const::Val(ConstValue::Scalar(Scalar::Int(si)), _) => {
                                    si.to_bits(si.size()) == 0
                                }
                                Const::Val(ConstValue::ZeroSized, _) => true,
                                _ => false,
                            },
                            _ => false,
                        };
                        let val = self.lower_operand(blk_idx, op);
                        if elem_size == 1 {
                            let len_v = self.emit_const_srk(blk_idx, SrkType::I64, count);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinMemoryFill,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst_addr,
                                    val,
                                    len_v,
                                ),
                            );
                        } else if elem_size > 0 && is_const_zero {
                            let zero_v = self.emit_const_srk(blk_idx, SrkType::I32, 0);
                            let len_v = self.emit_const_srk(
                                blk_idx,
                                SrkType::I64,
                                count.saturating_mul(elem_size),
                            );
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinMemoryFill,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst_addr,
                                    zero_v,
                                    len_v,
                                ),
                            );
                        } else if elem_size > 0 && count <= 64 {
                            let sop = store_op_for_ty(elem_ty);
                            for idx in 0..count {
                                let byte_off = u32::try_from(idx.saturating_mul(elem_size))
                                    .unwrap_or(0);
                                if is_scalar_slot_ty(self.tcx, elem_ty) {
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            sop,
                                            SrkType::Void,
                                            InstFlags(
                                                InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                            ),
                                            dst_addr,
                                            val,
                                            byte_off,
                                        ),
                                    );
                                } else {
                                    let slot_ptr = self.emit_offset_ptr(blk_idx, dst_addr, byte_off);
                                    let len_v =
                                        self.emit_const_srk(blk_idx, SrkType::I64, elem_size);
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::LinMemoryCopy,
                                            SrkType::Void,
                                            InstFlags(
                                                InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                            ),
                                            slot_ptr,
                                            val,
                                            len_v,
                                        ),
                                    );
                                }
                            }
                        } else if elem_size > 0 {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend does not yet support Rvalue::Repeat for large multi-byte array ({count} x {elem_size}B)"
                            ));
                        }
                        continue;
                    }
                    if let Rvalue::Cast(CastKind::Transmute, op, target_ty) = rvalue {
                        let src_ty = self.monomorphize(op.ty(self.body, self.tcx));
                        let mono_target = self.monomorphize(*target_ty);
                        if is_scalar_slot_ty(self.tcx, src_ty)
                            && !is_scalar_slot_ty(self.tcx, mono_target)
                        {
                            let val = self.lower_operand(blk_idx, op);
                            let dst_addr = if let Some((addr, const_off, _)) =
                                self.resolve_deref_place_addr(blk_idx, place)
                            {
                                self.emit_offset_ptr(blk_idx, addr, const_off)
                            } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                                let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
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
                                addr
                            } else {
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend Transmute destination {place:?} has no stack slot"
                                ));
                            };
                            let sop = store_op_for_ty(src_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst_addr,
                                    val,
                                    0,
                                ),
                            );
                            continue;
                        }
                    }
                    if let Rvalue::Cast(
                        CastKind::PointerCoercion(
                            rustc_middle::ty::adjustment::PointerCoercion::Unsize,
                            _,
                        ),
                        op,
                        target_ty,
                    ) = rvalue
                    {
                        let src_ty = self.monomorphize(op.ty(self.body, self.tcx));
                        let mono_target = self.monomorphize(*target_ty);
                        let (Some(src_pointee), Some(dst_pointee)) = (
                            unwrap_pointer_pointee(self.tcx, src_ty),
                            unwrap_pointer_pointee(self.tcx, mono_target),
                        ) else {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend Unsize on non-pointer types {src_ty} -> {mono_target}"
                            ));
                        };
                        let data_ptr = self.lower_operand(blk_idx, op);
                        let (src_tail, dst_tail) = self.tcx.struct_lockstep_tails_for_codegen(
                            src_pointee,
                            dst_pointee,
                            rustc_middle::ty::TypingEnv::fully_monomorphized(),
                        );
                        let meta_val = match (src_tail.kind(), dst_tail.kind()) {
                            (TyKind::Array(_, len_const), TyKind::Slice(_)) => {
                                let len = len_const.try_to_target_usize(self.tcx).unwrap_or_else(|| {
                                    self.tcx.dcx().fatal(format!(
                                        "SRK backend Unsize slice length unevaluated: {len_const:?}"
                                    ))
                                });
                                self.emit_const_srk(blk_idx, SrkType::I64, len)
                            }
                            (_, TyKind::Dynamic(..)) => {
                                let vt_off = self.emit_vtable(src_tail, dst_tail);
                                let cidx =
                                    u32::try_from(self.func.const_u64.len()).unwrap_or_else(|_| {
                                        self.tcx
                                            .dcx()
                                            .fatal("SRK function constant pool exceeds u32")
                                    });
                                self.func.const_u64.push(0);
                                self.link_fixups.push(LinkFixup {
                                    source: LinkFixupSource::FunctionConstU64,
                                    width: 8,
                                    target: LinkFixupTarget::SlabOffset,
                                    source_func_id: self.func.id,
                                    source_idx: cidx,
                                    target_idx: vt_off,
                                    addend: 0,
                                });
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::ConstI64,
                                        SrkType::RawPtr,
                                        InstFlags(0),
                                        0,
                                        0,
                                        cidx,
                                    ),
                                )
                            }
                            _ => self.tcx.dcx().fatal(format!(
                                "SRK backend does not yet support Unsize coercion {src_ty} -> {mono_target}"
                            )),
                        };
                        let ptr_width = target_pointer_width(self.tcx) as u32;
                        let dst_addr = if let Some((addr, const_off, _)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            self.emit_offset_ptr(blk_idx, addr, const_off)
                        } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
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
                            addr
                        } else {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend Unsize fat-pointer destination {place:?} requires a stack slot"
                            ));
                        };
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                store_op_for_scalar_bytes(u64::from(ptr_width)),
                                SrkType::Void,
                                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                dst_addr,
                                data_ptr,
                                0,
                            ),
                        );
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                store_op_for_scalar_bytes(u64::from(ptr_width)),
                                SrkType::Void,
                                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                dst_addr,
                                meta_val,
                                ptr_width,
                            ),
                        );
                        continue;
                    }
                    if let Rvalue::Aggregate(kind, operands) = rvalue {
                        let dest_ty = self.body.local_decls[place.local].ty;
                        if let Some((addr, const_off, elem_ty)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            self.emit_aggregate_stores(
                                blk_idx, addr, const_off, elem_ty, kind, operands,
                            );
                            continue;
                        }
                        if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                            self.emit_aggregate_stores(
                                blk_idx, addr, 0, dest_ty, kind, operands,
                            );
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
                        let mono_elem = self.monomorphize(elem_ty);
                        let val = self.lower_rvalue(blk_idx, mono_elem, rvalue);
                        if val != 0 {
                            if !is_scalar_slot_ty(self.tcx, mono_elem) {
                                let e_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                                    .as_query_input(mono_elem);
                                let e_size = self
                                    .tcx
                                    .layout_of(e_env)
                                    .map(|l| l.size.bytes())
                                    .unwrap_or(0);
                                if e_size > 0 {
                                    let dst = self.emit_offset_ptr(blk_idx, addr, const_off);
                                    let len_v = self.emit_const_srk(blk_idx, SrkType::I64, e_size);
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::LinMemoryCopy,
                                            SrkType::Void,
                                            InstFlags(
                                                InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                            ),
                                            dst,
                                            val,
                                            len_v,
                                        ),
                                    );
                                }
                            } else {
                                let sop = store_op_for_ty(mono_elem);
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        sop,
                                        SrkType::Void,
                                        InstFlags(
                                            InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                        ),
                                        addr,
                                        val,
                                        const_off,
                                    ),
                                );
                            }
                        }
                    } else {
                        if !place.projection.is_empty() {
                            self.tcx.dcx().fatal(format!(
                                "SRK backend does not yet support assigning to projected place {place:?}"
                            ));
                        }
                        let dest_ty = self.monomorphize(self.body.local_decls[place.local].ty);
                        let v = self.lower_rvalue(blk_idx, dest_ty, rvalue);
                        if v != 0 {
                            self.locals.insert(place.local, v);
                            if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                                let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                                if is_scalar_slot_ty(self.tcx, dest_ty) {
                                    let sop = store_op_for_ty(dest_ty);
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            sop,
                                            SrkType::Void,
                                            InstFlags(
                                                InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                            ),
                                            addr,
                                            v,
                                            0,
                                        ),
                                    );
                                    continue;
                                }
                                let d_env = rustc_middle::ty::TypingEnv::fully_monomorphized()
                                    .as_query_input(dest_ty);
                                let d_size = self
                                    .tcx
                                    .layout_of(d_env)
                                    .map(|l| l.size.bytes())
                                    .unwrap_or(0);
                                if d_size > 0 {
                                    let len_v = self.emit_const_srk(blk_idx, SrkType::I64, d_size);
                                    self.func.emit_inst(
                                        blk_idx,
                                        SrkInst::new(
                                            Opcode::LinMemoryCopy,
                                            SrkType::Void,
                                            InstFlags(
                                                InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT,
                                            ),
                                            addr,
                                            v,
                                            len_v,
                                        ),
                                    );
                                }
                                continue;
                            }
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
                    StatementKind::Intrinsic(intr) => {
                        if let rustc_middle::mir::NonDivergingIntrinsic::CopyNonOverlapping(cno) =
                            intr.as_ref()
                        {
                            let src_ty = self.monomorphize(cno.src.ty(self.body, self.tcx));
                            let elem_size = src_ty
                                .builtin_deref(true)
                                .and_then(|t| {
                                    self.tcx
                                        .layout_of(
                                            rustc_middle::ty::TypingEnv::fully_monomorphized()
                                                .as_query_input(t),
                                        )
                                        .ok()
                                        .map(|l| l.size.bytes())
                                })
                                .unwrap_or(1);
                            let src = self.lower_operand(blk_idx, &cno.src);
                            let dst = self.lower_operand(blk_idx, &cno.dst);
                            let count = self.lower_operand(blk_idx, &cno.count);
                            let byte_len = self.emit_scale_bytes(blk_idx, count, elem_size);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinMemoryCopy,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst,
                                    src,
                                    byte_len,
                                ),
                            );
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

        if let Some(trap_idx) = self.trap_block {
            self.func.emit_inst(
                trap_idx,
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

        if self.host_native_pic {
            if let Some(inst_idx) = self.native_frame_inst {
                if !self.next_temp_local.is_multiple_of(2) {
                    self.next_temp_local += 1;
                }
                self.func.insts[inst_idx].aux = self.next_temp_local * 8;
                self.next_temp_local += self.frame_size.div_ceil(8);
            }
            for inst in &mut self.func.insts {
                inst.op = match inst.op {
                    x if x == Opcode::LinLoad as u16 => Opcode::HostLoad as u16,
                    x if x == Opcode::LinLoad8S as u16 => Opcode::HostLoad8S as u16,
                    x if x == Opcode::LinLoad8U as u16 => Opcode::HostLoad8U as u16,
                    x if x == Opcode::LinLoad16S as u16 => Opcode::HostLoad16S as u16,
                    x if x == Opcode::LinLoad16U as u16 => Opcode::HostLoad16U as u16,
                    x if x == Opcode::LinLoad32S as u16 => Opcode::HostLoad32S as u16,
                    x if x == Opcode::LinLoad32U as u16 => Opcode::HostLoad32U as u16,
                    x if x == Opcode::LinStore as u16 => Opcode::HostStore as u16,
                    x if x == Opcode::LinStore8 as u16 => Opcode::HostStore8 as u16,
                    x if x == Opcode::LinStore16 as u16 => Opcode::HostStore16 as u16,
                    x if x == Opcode::LinStore32 as u16 => Opcode::HostStore32 as u16,
                    x if x == Opcode::LinAtomicRmw as u16 => Opcode::HostAtomicRmw as u16,
                    x if x == Opcode::LinAtomicCmpxchg as u16 => Opcode::HostAtomicCmpxchg as u16,
                    other => other,
                };
            }
        }

        self.func.local_count =
            u16::try_from(self.next_temp_local).unwrap_or(u16::MAX);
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
                if values.len() == 1
                    && (values[0].0 == 0 || (values[0].0 == 1 && discr_ty.is_bool()))
                {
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
                            let bits_u32 = match discr_ty.kind() {
                                TyKind::Int(IntTy::I8) => (*val as u8 as i8) as i32 as u32,
                                TyKind::Int(IntTy::I16) => (*val as u16 as i16) as i32 as u32,
                                _ => *val as u32,
                            };
                            self.func.emit_inst(
                                cur_blk,
                                SrkInst::new(
                                    Opcode::ConstI32,
                                    SrkType::I32,
                                    InstFlags(0),
                                    0,
                                    0,
                                    bits_u32,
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
                    let mut av = self.lower_operand(blk_idx, &arg.node);
                    if av == 0 {
                        av = self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(Opcode::ConstI32, SrkType::I32, InstFlags(0), 0, 0, 0),
                        );
                    }
                    lowered_args.push(av);
                    self.func.arg_pool.push(av);
                }
                let ret_ty = ty_to_srk(self.body.local_decls[destination.local].ty);

                let intrinsic_info: Option<(Opcode, Option<Ty<'tcx>>)> =
                    if let Operand::Constant(c) = callee {
                        let callee_ty = self.monomorphize(c.ty());
                        if let TyKind::FnDef(def_id, substs) = callee_ty.kind() {
                            let name = self.tcx.item_name(*def_id);
                            if self.tcx.is_intrinsic(*def_id, name) {
                                let s = name.as_str();
                                match s {
                                    "cttz" | "cttz_nonzero" => Some((Opcode::Ctz, None)),
                                    "ctlz" | "ctlz_nonzero" => {
                                        Some((Opcode::Clz, substs.types().next()))
                                    }
                                    "ctpop" => Some((Opcode::Popcnt, None)),
                                    "bswap" => Some((Opcode::Bswap, None)),
                                    "bitreverse" => Some((Opcode::Rotl, substs.types().next())),
                                    "transmute" => Some((Opcode::Bitcast, None)),
                                    "likely" | "unlikely" | "black_box" | "assume" => {
                                        Some((Opcode::Nop, None))
                                    }
                                    "arith_offset" => {
                                        Some((Opcode::Add, substs.types().next()))
                                    }
                                    "ptr_offset_from" | "ptr_offset_from_unsigned" => {
                                        Some((Opcode::Sub, substs.types().next()))
                                    }
                                    "volatile_load" => Some((Opcode::LinLoad, substs.types().next())),
                                    "volatile_store" => Some((Opcode::LinStore, substs.types().next())),
                                    "copy_nonoverlapping" | "copy" => {
                                        Some((Opcode::LinMemoryCopy, substs.types().next()))
                                    }
                                    "write_bytes" => {
                                        Some((Opcode::LinMemoryFill, substs.types().next()))
                                    }
                                    _ if s.starts_with("atomic_cxchg") => {
                                        Some((Opcode::LinAtomicCmpxchg, substs.types().next()))
                                    }
                                    _ if s.starts_with("atomic_load") => {
                                        Some((Opcode::LinLoad, substs.types().next()))
                                    }
                                    _ if s.starts_with("atomic_store") => {
                                        Some((Opcode::LinStore, substs.types().next()))
                                    }
                                    _ if s.starts_with("atomic_xadd")
                                        || s.starts_with("atomic_xsub")
                                        || s.starts_with("atomic_and")
                                        || s.starts_with("atomic_or")
                                        || s.starts_with("atomic_xor")
                                        || s.starts_with("atomic_xchg") =>
                                    {
                                        Some((Opcode::LinAtomicRmw, substs.types().next()))
                                    }
                                    _ => None,
                                }
                            } else {
                                None
                            }
                        } else {
                            None
                        }
                    } else {
                        None
                    };

                let ret_val = if let Some((iop, elem_ty)) = intrinsic_info {
                    // Roll back unused arg_pool entries for inline intrinsic ops.
                    self.func.arg_pool.truncate(arg_start as usize);
                    let elem_size = elem_ty
                        .and_then(|t| {
                            self.tcx
                                .layout_of(
                                    rustc_middle::ty::TypingEnv::fully_monomorphized()
                                        .as_query_input(t),
                                )
                                .ok()
                                .map(|l| l.size.bytes())
                        })
                        .unwrap_or(1);
                    match iop {
                        Opcode::LinMemoryCopy => {
                            // Rust `copy_nonoverlapping(src, dst, count)` -> SRK `LinMemoryCopy(dst, src, byte_len)`.
                            let src = lowered_args.first().copied().unwrap_or(0);
                            let dst = lowered_args.get(1).copied().unwrap_or(0);
                            let count = lowered_args.get(2).copied().unwrap_or(0);
                            let byte_len = self.emit_scale_bytes(blk_idx, count, elem_size);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinMemoryCopy,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst,
                                    src,
                                    byte_len,
                                ),
                            )
                        }
                        Opcode::LinMemoryFill => {
                            // Rust `write_bytes(dst, val, count)` -> SRK `LinMemoryFill(dst, val, byte_len)`.
                            let dst = lowered_args.first().copied().unwrap_or(0);
                            let val = lowered_args.get(1).copied().unwrap_or(0);
                            let count = lowered_args.get(2).copied().unwrap_or(0);
                            let byte_len = self.emit_scale_bytes(blk_idx, count, elem_size);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinMemoryFill,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    dst,
                                    val,
                                    byte_len,
                                ),
                            )
                        }
                        Opcode::Nop => lowered_args.first().copied().unwrap_or(0),
                        Opcode::LinLoad => {
                            let ptr = lowered_args.first().copied().unwrap_or(0);
                            let (lop, lty) = elem_ty
                                .map(load_op_for_ty)
                                .unwrap_or((Opcode::LinLoad, ret_ty));
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    lop,
                                    lty,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    ptr,
                                    0,
                                    0,
                                ),
                            )
                        }
                        Opcode::LinStore => {
                            let ptr = lowered_args.first().copied().unwrap_or(0);
                            let val = lowered_args.get(1).copied().unwrap_or(0);
                            let sop = elem_ty.map(store_op_for_ty).unwrap_or(Opcode::LinStore);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    ptr,
                                    val,
                                    0,
                                ),
                            )
                        }
                        Opcode::Clz => {
                            let mut a0 = lowered_args.first().copied().unwrap_or(0);
                            if elem_size == 1 || elem_size == 2 {
                                let mask = if elem_size == 1 { 0xFF } else { 0xFFFF };
                                let mask_v = self.emit_const_srk(blk_idx, SrkType::I32, mask);
                                a0 = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::BitAnd,
                                        SrkType::I32,
                                        InstFlags(InstFlags::COMMUTATIVE),
                                        a0,
                                        mask_v,
                                        0,
                                    ),
                                );
                                let raw = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::Clz, SrkType::I32, InstFlags(0), a0, 0, 0),
                                );
                                let bias = if elem_size == 1 { 24 } else { 16 };
                                let bias_v = self.emit_const_srk(blk_idx, SrkType::I32, bias);
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(Opcode::Sub, SrkType::I32, InstFlags(0), raw, bias_v, 0),
                                )
                            } else {
                                self.func
                                    .emit_inst(blk_idx, SrkInst::new(Opcode::Clz, ret_ty, InstFlags(0), a0, 0, 0))
                            }
                        }
                        Opcode::Rotl => {
                            // Lowered sentinel for `core::intrinsics::bitreverse::<T>`.
                            let val = lowered_args.first().copied().unwrap_or(0);
                            let bits = elem_size.saturating_mul(8);
                            self.emit_bitreverse(blk_idx, val, ret_ty, bits)
                        }
                        Opcode::Add => {
                            // Lowered sentinel for `core::intrinsics::arith_offset::<T>`.
                            let ptr = lowered_args.first().copied().unwrap_or(0);
                            let count = lowered_args.get(1).copied().unwrap_or(0);
                            let ptr_i64 = self.emit_cast_to_ty(blk_idx, ptr, SrkType::I64);
                            let cnt_i64 = self.emit_cast_to_ty(blk_idx, count, SrkType::I64);
                            let delta = self.emit_scale_bytes(blk_idx, cnt_i64, elem_size);
                            let sum = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::Add,
                                    SrkType::I64,
                                    InstFlags(InstFlags::COMMUTATIVE),
                                    ptr_i64,
                                    delta,
                                    0,
                                ),
                            );
                            self.emit_cast_to_ty(blk_idx, sum, ret_ty)
                        }
                        Opcode::Sub => {
                            // Lowered sentinel for `ptr_offset_from` / `ptr_offset_from_unsigned`.
                            let is_unsigned = if let Operand::Constant(c) = callee {
                                if let TyKind::FnDef(did, _) = self.monomorphize(c.ty()).kind() {
                                    self.tcx.item_name(*did).as_str().ends_with("unsigned")
                                } else {
                                    false
                                }
                            } else {
                                false
                            };
                            let a = lowered_args.first().copied().unwrap_or(0);
                            let b = lowered_args.get(1).copied().unwrap_or(0);
                            let a_i64 = self.emit_cast_to_ty(blk_idx, a, SrkType::I64);
                            let b_i64 = self.emit_cast_to_ty(blk_idx, b, SrkType::I64);
                            let diff = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(Opcode::Sub, SrkType::I64, InstFlags(0), a_i64, b_i64, 0),
                            );
                            let q = if elem_size <= 1 {
                                diff
                            } else {
                                let stride = self.emit_const_srk(blk_idx, SrkType::I64, elem_size);
                                let div_op = if is_unsigned {
                                    Opcode::Udiv
                                } else {
                                    Opcode::Sdiv
                                };
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        div_op,
                                        SrkType::I64,
                                        InstFlags(InstFlags::CAN_FAULT),
                                        diff,
                                        stride,
                                        0,
                                    ),
                                )
                            };
                            self.emit_cast_to_ty(blk_idx, q, ret_ty)
                        }
                        Opcode::LinAtomicCmpxchg => {
                            let ptr = lowered_args.first().copied().unwrap_or(0);
                            let expected = lowered_args.get(1).copied().unwrap_or(0);
                            let desired = lowered_args.get(2).copied().unwrap_or(0);
                            let val_srk = elem_ty.map(ty_to_srk).unwrap_or(SrkType::I32);
                            let old = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinAtomicCmpxchg,
                                    val_srk,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    ptr,
                                    expected,
                                    desired,
                                ),
                            );
                            let ok = self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::IcmpEq,
                                    SrkType::I32,
                                    InstFlags(InstFlags::COMMUTATIVE),
                                    old,
                                    expected,
                                    0,
                                ),
                            );
                            let dst_ty =
                                self.monomorphize(self.body.local_decls[destination.local].ty);
                            if let Some(&slot_off) = self.stack_slots.get(&destination.local) {
                                let layout_env =
                                    rustc_middle::ty::TypingEnv::fully_monomorphized()
                                        .as_query_input(dst_ty);
                                let (f0_off, f1_off) = self
                                    .tcx
                                    .layout_of(layout_env)
                                    .map(|lay| {
                                        (
                                            lay.fields.offset(0).bytes() as u32,
                                            lay.fields.offset(1).bytes() as u32,
                                        )
                                    })
                                    .unwrap_or((0, if val_srk == SrkType::I64 { 8 } else { 4 }));
                                let base = self.emit_stack_slot_addr(blk_idx, slot_off);
                                let sop = elem_ty.map(store_op_for_ty).unwrap_or(Opcode::LinStore);
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        sop,
                                        SrkType::Void,
                                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                        base,
                                        old,
                                        f0_off,
                                    ),
                                );
                                self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::LinStore8,
                                        SrkType::Void,
                                        InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                        base,
                                        ok,
                                        f1_off,
                                    ),
                                );
                                base
                            } else {
                                old
                            }
                        }
                        Opcode::LinAtomicRmw => {
                            let ptr = lowered_args.first().copied().unwrap_or(0);
                            let val = lowered_args.get(1).copied().unwrap_or(0);
                            let rmw_op: u32 = if let Operand::Constant(c) = callee {
                                if let TyKind::FnDef(did, _) = self.monomorphize(c.ty()).kind() {
                                    let s = self.tcx.item_name(*did);
                                    let s = s.as_str();
                                    if s.starts_with("atomic_xsub") {
                                        1
                                    } else if s.starts_with("atomic_and") {
                                        2
                                    } else if s.starts_with("atomic_or") {
                                        3
                                    } else if s.starts_with("atomic_xor") {
                                        4
                                    } else if s.starts_with("atomic_xchg") {
                                        5
                                    } else {
                                        0
                                    }
                                } else {
                                    0
                                }
                            } else {
                                0
                            };
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LinAtomicRmw,
                                    ret_ty,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    ptr,
                                    val,
                                    rmw_op,
                                ),
                            )
                        }
                        _ => {
                            let a0 = lowered_args.first().copied().unwrap_or(0);
                            let a1 = lowered_args.get(1).copied().unwrap_or(0);
                            self.func
                                .emit_inst(blk_idx, SrkInst::new(iop, ret_ty, InstFlags(0), a0, a1, 0))
                        }
                    }
                } else {
                    let (op, target_id, indirect_callee) = if let Operand::Constant(c) = callee {
                        let callee_ty = self.monomorphize(c.ty());
                        if let TyKind::FnDef(def_id, substs) = callee_ty.kind() {
                            if substs.has_param() {
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend encountered unmonomorphized call to {def_id:?}"
                                ));
                            }
                            if self.tcx.is_foreign_item(*def_id) {
                                let sym_name = self
                                    .tcx
                                    .symbol_name(Instance::mono(self.tcx, *def_id))
                                    .name
                                    .to_owned();
                                let item_name = self.tcx.item_name(*def_id).to_string();
                                if self.host_native_pic
                                    && matches!(
                                        item_name.as_str(),
                                        "__srk_blob_origin"
                                            | "__srk_dmb"
                                            | "__srk_isb"
                                            | "__srk_icache_invalidate"
                                            | "__srk_host_syscall0"
                                            | "__srk_host_syscall1"
                                            | "__srk_host_syscall2"
                                            | "__srk_host_syscall3"
                                            | "__srk_host_syscall4"
                                            | "__srk_host_syscall5"
                                            | "__srk_host_syscall6"
                                    )
                                {
                                    self.func.arg_pool.truncate(arg_start as usize);
                                    let host_val = match item_name.as_str() {
                                        "__srk_blob_origin" => self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                Opcode::BlobOrigin,
                                                SrkType::RawPtr,
                                                InstFlags(0),
                                                0,
                                                0,
                                                0,
                                            ),
                                        ),
                                        "__srk_dmb" => self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                Opcode::HostBarrier,
                                                SrkType::Void,
                                                InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                                0,
                                                0,
                                                0,
                                            ),
                                        ),
                                        "__srk_isb" => self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                Opcode::HostBarrier,
                                                SrkType::Void,
                                                InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                                0,
                                                0,
                                                1,
                                            ),
                                        ),
                                        "__srk_icache_invalidate" => {
                                            let addr = lowered_args.first().copied().unwrap_or(0);
                                            self.func.emit_inst(
                                                blk_idx,
                                                SrkInst::new(
                                                    Opcode::HostBarrier,
                                                    SrkType::Void,
                                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                                    addr,
                                                    0,
                                                    2,
                                                ),
                                            )
                                        }
                                        _ => {
                                            let nr = lowered_args.first().copied().unwrap_or(0);
                                            let sc_start =
                                                u32::try_from(self.func.arg_pool.len()).unwrap_or(0);
                                            let sc_args = if lowered_args.len() > 1 {
                                                &lowered_args[1..]
                                            } else {
                                                &[]
                                            };
                                            for &av in sc_args {
                                                self.func.arg_pool.push(av);
                                            }
                                            let sc_span_idx =
                                                u32::try_from(self.func.call_spans.len())
                                                    .unwrap_or(0);
                                            self.func.call_spans.push(CallArgsSpan {
                                                start: sc_start,
                                                count: sc_args.len() as u16,
                                                target_id: 0,
                                            });
                                            self.func.emit_inst(
                                                blk_idx,
                                                SrkInst::new(
                                                    Opcode::HostSyscall,
                                                    SrkType::I64,
                                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                                    nr,
                                                    0,
                                                    sc_span_idx,
                                                ),
                                            )
                                        }
                                    };
                                    if ret_ty != SrkType::Void && host_val != 0 {
                                        self.locals.insert(destination.local, host_val);
                                        let dst_ty = self.monomorphize(
                                            self.body.local_decls[destination.local].ty,
                                        );
                                        attach_type_facts(self.tcx, &mut self.func, host_val, dst_ty);
                                        if let Some(&slot_off) =
                                            self.stack_slots.get(&destination.local)
                                        {
                                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                                            let sop = store_op_for_ty(dst_ty);
                                            self.func.emit_inst(
                                                blk_idx,
                                                SrkInst::new(
                                                    sop,
                                                    SrkType::Void,
                                                    InstFlags(
                                                        InstFlags::CAN_FAULT
                                                            | InstFlags::HAS_SIDE_EFFECT,
                                                    ),
                                                    addr,
                                                    host_val,
                                                    0,
                                                ),
                                            );
                                        } else {
                                            self.func.emit_inst(
                                                blk_idx,
                                                SrkInst::new(
                                                    Opcode::LocalSet,
                                                    SrkType::Void,
                                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                                    host_val,
                                                    0,
                                                    destination.local.index() as u32,
                                                ),
                                            );
                                        }
                                    }
                                    if let Some(t) = target {
                                        let t_idx = t.index() as u32;
                                        self.func.blocks[blk_idx].succ_count = 1;
                                        self.func.blocks[blk_idx].succ0 = t_idx + 1;
                                        self.func.emit_inst(
                                            blk_idx,
                                            SrkInst::new(
                                                Opcode::Br,
                                                SrkType::Void,
                                                InstFlags(
                                                    InstFlags::IS_TERMINATOR
                                                        | InstFlags::HAS_SIDE_EFFECT,
                                                ),
                                                0,
                                                0,
                                                t_idx,
                                            ),
                                        );
                                    }
                                    return;
                                }
                                let env_mod = self
                                    .tcx
                                    .wasm_import_module_map(def_id.krate)
                                    .get(def_id)
                                    .map(|s| s.as_str());
                                if env_mod == Some("env") {
                                    let host_id = lookup_env_import_id(&sym_name)
                                        .or_else(|| lookup_env_import_id(&item_name))
                                        .unwrap_or_else(|| {
                                            self.tcx.dcx().fatal(format!(
                                                "SRK backend unknown \"env\" host import `{sym_name}`"
                                            ))
                                        });
                                    let canonical_name = ENV_IMPORT_NAMES[host_id as usize];
                                    self.record_host_import(host_id, canonical_name);
                                    (Opcode::CallHost, host_id, 0)
                                } else {
                                    let fid = self.get_or_insert_fn_import(sym_name);
                                    let tid = u16::try_from(fid).unwrap_or_else(|_| {
                                        self.tcx.dcx().fatal("SRK function import ID exceeds u16")
                                    });
                                    (Opcode::Call, tid, 0)
                                }
                            } else {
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
                                        } else if inst.def_id().is_local()
                                            || !inst.args.is_empty()
                                            || !self.tcx.is_reachable_non_generic(inst.def_id())
                                        {
                                            // Instance omitted by rustc's mono-item collector
                                            // (e.g. a statically-dead RuntimeChecks::UbChecks branch):
                                            // no upstream `.rlib` exports it, so emit a trap.
                                            self.func.arg_pool.truncate(arg_start as usize);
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
                                            return;
                                        } else {
                                            let sym_name =
                                                self.tcx.symbol_name(inst).name.to_owned();
                                            let fid = self.get_or_insert_fn_import(sym_name);
                                            let tid = u16::try_from(fid).unwrap_or_else(|_| {
                                                self.tcx
                                                    .dcx()
                                                    .fatal("SRK function import ID exceeds u16")
                                            });
                                            (Opcode::Call, tid, 0)
                                        }
                                    }
                                    _ => {
                                        self.tcx.dcx().fatal(format!(
                                            "SRK backend failed to resolve call target {def_id:?}"
                                        ));
                                    }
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

                    let dst_ty = self.monomorphize(self.body.local_decls[destination.local].ty);
                    let call_uses_sret = op != Opcode::CallHost && uses_sret(self.tcx, dst_ty);
                    let (final_arg_start, final_arg_count, call_ret_ty, sret_ptr_opt) =
                        if call_uses_sret {
                            let sret_ptr = if let Some((addr, const_off, _)) =
                                self.resolve_deref_place_addr(blk_idx, destination)
                            {
                                self.emit_offset_ptr(blk_idx, addr, const_off)
                            } else if let Some(&slot_off) =
                                self.stack_slots.get(&destination.local)
                            {
                                self.emit_stack_slot_addr(blk_idx, slot_off)
                            } else {
                                self.tcx.dcx().fatal(format!(
                                    "SRK backend sret destination {destination:?} has no stack slot"
                                ));
                            };
                            self.func.arg_pool.truncate(arg_start as usize);
                            let new_start =
                                u32::try_from(self.func.arg_pool.len()).unwrap_or(0);
                            self.func.arg_pool.push(sret_ptr);
                            for &av in &lowered_args {
                                self.func.arg_pool.push(av);
                            }
                            (
                                new_start,
                                u16::try_from(lowered_args.len() + 1).unwrap_or(u16::MAX),
                                SrkType::Void,
                                Some(sret_ptr),
                            )
                        } else {
                            (
                                arg_start,
                                u16::try_from(args.len()).unwrap_or(u16::MAX),
                                ret_ty,
                                None,
                            )
                        };
                    let span_idx = u32::try_from(self.func.call_spans.len()).unwrap_or(0);
                    self.func.call_spans.push(CallArgsSpan {
                        start: final_arg_start,
                        count: final_arg_count,
                        target_id,
                    });
                    let res_v = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            op,
                            call_ret_ty,
                            InstFlags(InstFlags::IS_SAFEPOINT | InstFlags::HAS_SIDE_EFFECT),
                            indirect_callee,
                            0,
                            span_idx,
                        ),
                    );
                    if let Some(sret_ptr) = sret_ptr_opt {
                        if destination.projection.is_empty() {
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::LocalSet,
                                    SrkType::Void,
                                    InstFlags(InstFlags::HAS_SIDE_EFFECT),
                                    sret_ptr,
                                    0,
                                    destination.local.index() as u32,
                                ),
                            );
                        }
                        0
                    } else {
                        res_v
                    }
                };
                if ret_ty != SrkType::Void && ret_val != 0 {
                    self.locals.insert(destination.local, ret_val);
                    let dst_ty = self.monomorphize(self.body.local_decls[destination.local].ty);
                    attach_type_facts(self.tcx, &mut self.func, ret_val, dst_ty);
                    if let Some(&slot_off) = self.stack_slots.get(&destination.local) {
                        if is_scalar_slot_ty(self.tcx, dst_ty) {
                            let addr = self.emit_stack_slot_addr(blk_idx, slot_off);
                            let sop = store_op_for_ty(dst_ty);
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    sop,
                                    SrkType::Void,
                                    InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                    addr,
                                    ret_val,
                                    0,
                                ),
                            );
                        } else {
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
                    } else {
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
                let mono_ret_ty =
                    self.monomorphize(self.body.local_decls[Local::from_usize(0)].ty);
                let ret_ty = ty_to_srk(mono_ret_ty);
                let ret_val = if let Some(sret_slot) = self.sret_local {
                    let sret_ptr = self.func.emit_inst(
                        blk_idx,
                        SrkInst::new(
                            Opcode::LocalGet,
                            SrkType::RawPtr,
                            InstFlags(0),
                            0,
                            0,
                            sret_slot,
                        ),
                    );
                    let src_ptr = if let Some(&slot_off) =
                        self.stack_slots.get(&Local::from_usize(0))
                    {
                        self.emit_stack_slot_addr(blk_idx, slot_off)
                    } else {
                        self.lower_place_read(blk_idx, &Place::from(Local::from_usize(0)))
                    };
                    let ret_size = self
                        .tcx
                        .layout_of(
                            rustc_middle::ty::TypingEnv::fully_monomorphized()
                                .as_query_input(mono_ret_ty),
                        )
                        .map(|l| l.size.bytes())
                        .unwrap_or(0);
                    if ret_size > 0 {
                        let len_v = self.emit_const_srk(blk_idx, SrkType::I64, ret_size);
                        self.func.emit_inst(
                            blk_idx,
                            SrkInst::new(
                                Opcode::LinMemoryCopy,
                                SrkType::Void,
                                InstFlags(InstFlags::CAN_FAULT | InstFlags::HAS_SIDE_EFFECT),
                                sret_ptr,
                                src_ptr,
                                len_v,
                            ),
                        );
                    }
                    0
                } else if ret_ty == SrkType::Void {
                    0
                } else {
                    self.lower_place_read(blk_idx, &Place::from(Local::from_usize(0)))
                };
                if !self.host_native_pic
                    && let Some(fp_local) = self.frame_base_local
                {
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
            TerminatorKind::Drop {
                place,
                target,
                ..
            } => {
                let drop_ty = self.monomorphize(place.ty(&self.body.local_decls, self.tcx).ty);
                if drop_ty.needs_drop(self.tcx, rustc_middle::ty::TypingEnv::fully_monomorphized())
                {
                    let drop_inst = Instance::resolve_drop_glue(self.tcx, drop_ty);
                    if let Some(&fid) = self.fn_ids.get(&drop_inst) {
                        let ptr_val = if let Some((addr, const_off, _)) =
                            self.resolve_deref_place_addr(blk_idx, place)
                        {
                            if const_off == 0 {
                                addr
                            } else {
                                let a_i64 = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::Bitcast,
                                        SrkType::I64,
                                        InstFlags(0),
                                        addr,
                                        0,
                                        0,
                                    ),
                                );
                                let cidx = u32::try_from(self.func.const_u64.len()).unwrap_or(0);
                                self.func.const_u64.push(const_off as u64);
                                let o_val = self.func.emit_inst(
                                    blk_idx,
                                    SrkInst::new(
                                        Opcode::ConstI64,
                                        SrkType::I64,
                                        InstFlags(0),
                                        0,
                                        0,
                                        cidx,
                                    ),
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
                                    SrkInst::new(
                                        Opcode::Bitcast,
                                        SrkType::RawPtr,
                                        InstFlags(0),
                                        sum,
                                        0,
                                        0,
                                    ),
                                )
                            }
                        } else if let Some(&slot_off) = self.stack_slots.get(&place.local) {
                            self.emit_stack_slot_addr(blk_idx, slot_off)
                        } else {
                            0
                        };
                        if ptr_val != 0 {
                            let arg_start = u32::try_from(self.func.arg_pool.len()).unwrap_or(0);
                            self.func.arg_pool.push(ptr_val);
                            let span_idx = u32::try_from(self.func.call_spans.len()).unwrap_or(0);
                            self.func.call_spans.push(CallArgsSpan {
                                start: arg_start,
                                count: 1,
                                target_id: fid as u16,
                            });
                            self.func.emit_inst(
                                blk_idx,
                                SrkInst::new(
                                    Opcode::Call,
                                    SrkType::Void,
                                    InstFlags(InstFlags::IS_SAFEPOINT | InstFlags::HAS_SIDE_EFFECT),
                                    0,
                                    0,
                                    span_idx,
                                ),
                            );
                        }
                    }
                }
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
        GlobalAlloc::Function { instance, .. } => {
            if let Some(&fid) = fn_ids.get(&instance) {
                Some(ResolvedAlloc::FuncSlot(func_table.intern(fid)))
            } else {
                let sym_name = tcx.symbol_name(instance).name.to_owned();
                let fid = if let Some(sym) = symbols
                    .iter()
                    .find(|s| s.kind == SymbolKind::FnImport && s.name == sym_name)
                {
                    sym.target_idx
                } else {
                    let next_id = symbols
                        .iter()
                        .filter(|s| s.kind == SymbolKind::FnExport || s.kind == SymbolKind::FnImport)
                        .map(|s| s.target_idx)
                        .max()
                        .map(|m| m + 1)
                        .unwrap_or(fn_ids.len() as u32);
                    let id = next_id.max(fn_ids.len() as u32);
                    symbols.push(Symbol {
                        kind: SymbolKind::FnImport,
                        flags: 0,
                        target_idx: id,
                        name: sym_name,
                    });
                    id
                };
                Some(ResolvedAlloc::FuncSlot(func_table.intern(fid)))
            }
        }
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
        GlobalAlloc::TypeId { ty } => {
            let s = format!("{ty:?}");
            let mut h1: u64 = 0xcbf29ce484222325;
            let mut h2: u64 = 0x84222325cbf29ce4;
            for b in s.as_bytes() {
                h1 ^= u64::from(*b);
                h1 = h1.wrapping_mul(0x100000001b3);
                h2 = h2.wrapping_mul(0x100000001b3);
                h2 ^= u64::from(*b);
            }
            if 16u32 > *data_slab_align {
                *data_slab_align = 16;
            }
            let rem = data_slab.len() % 16;
            if rem != 0 {
                data_slab.resize(data_slab.len() + (16 - rem), 0);
            }
            let off = u32::try_from(data_slab.len())
                .unwrap_or_else(|_| tcx.dcx().fatal("SRK data slab exceeds u32"));
            data_slab.extend_from_slice(&h1.to_le_bytes());
            data_slab.extend_from_slice(&h2.to_le_bytes());
            static_offsets.insert(target_id, off);
            Some(ResolvedAlloc::DataOffset(off))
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
                if matches!(
                    tcx.try_get_global_alloc(target_id),
                    Some(GlobalAlloc::TypeId { .. })
                ) {
                    // Rust encodes `TypeId` as a 128-bit hash carrying `TypeId` provenance;
                    // the raw bytes in memory are the hash itself, not a pointer offset.
                    continue;
                }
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
                        "SRK could not resolve pointer target {target_id:?}: {:?}",
                        tcx.try_get_global_alloc(target_id)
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
                let addend = match width {
                    4 => i64::from(u32::from_le_bytes(
                        data_slab[byte_pos..end].try_into().unwrap(),
                    ) as i32),
                    8 => u64::from_le_bytes(data_slab[byte_pos..end].try_into().unwrap()) as i64,
                    _ => unreachable!("target_pointer_width only returns supported widths"),
                };
                let _ = existing;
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
    lower_crate_with_options(tcx, false)
}

pub fn lower_crate_with_options<'tcx>(tcx: TyCtxt<'tcx>, host_native_pic: bool) -> SrkModule {
    let partitions = tcx.collect_and_partition_mono_items(());
    let mut fn_ids: FxHashMap<Instance<'tcx>, u32> = FxHashMap::default();
    let mut fn_items: Vec<(Instance<'tcx>, String, u32, u8)> = Vec::new();
    let mut static_items = Vec::new();

    for cgu in partitions.codegen_units {
        for (mono_item, data) in cgu.items() {
            match *mono_item {
                MonoItem::Fn(instance) => {
                    let sym = tcx.symbol_name(instance).name.to_owned();
                    let id = u32::try_from(fn_items.len())
                        .unwrap_or_else(|_| tcx.dcx().fatal("SRK function count exceeds u32"));
                    let sym_flags = if matches!(
                        data.linkage,
                        rustc_hir::attrs::Linkage::External
                    ) {
                        0
                    } else {
                        crate::wire::SYM_FLAG_WEAK
                    };
                    fn_ids.insert(instance, id);
                    fn_items.push((instance, sym, id, sym_flags));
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
    // Reserve a 16-byte null-guard prefix so no static, promoted constant, or
    // `&T` reference ever resolves to linear address 0.
    slab.alloc_bytes(&[0u8; 16], 16);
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
            if matches!(
                tcx.try_get_global_alloc(target_id),
                Some(GlobalAlloc::TypeId { .. })
            ) {
                continue;
            }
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
                    "SRK could not resolve static pointer target {target_id:?}: {:?}",
                    tcx.try_get_global_alloc(target_id)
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
            let addend = match width {
                4 => i64::from(u32::from_le_bytes(
                    data_slab[byte_pos..end].try_into().unwrap(),
                ) as i32),
                8 => u64::from_le_bytes(data_slab[byte_pos..end].try_into().unwrap()) as i64,
                _ => unreachable!("target_pointer_width only returns supported widths"),
            };
            let _ = existing;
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

    let mut fn_import_ids: FxHashMap<String, u32> = FxHashMap::default();
    let mut next_fn_id = u32::try_from(fn_items.len())
        .unwrap_or_else(|_| tcx.dcx().fatal("SRK function count exceeds u32"));
    let mut host_imports: Vec<HostImport> = Vec::new();
    let mut vtable_offsets: FxHashMap<(Ty<'tcx>, Ty<'tcx>), u32> = FxHashMap::default();
    let mut funcs = Vec::with_capacity(fn_items.len());
    for (instance, sym_name, id, sym_flags) in fn_items {
        let body = tcx.instance_mir(instance.def);
        let mono_ret_ty = tcx.instantiate_and_normalize_erasing_regions(
            instance.args,
            rustc_middle::ty::TypingEnv::fully_monomorphized(),
            rustc_middle::ty::EarlyBinder::bind(body.local_decls[Local::from_usize(0)].ty),
        );
        let (param_count, ret_ty) = if uses_sret(tcx, mono_ret_ty) {
            ((body.arg_count + 1) as u16, SrkType::Void)
        } else {
            (body.arg_count as u16, ty_to_srk(mono_ret_ty))
        };
        let lowered_func = {
            let mut lowerer = FnLowerer {
                tcx,
                instance,
                body,
                host_native_pic,
                native_frame_inst: None,
                func: SrkFunc::new(id, param_count, ret_ty),
                locals: FxHashMap::default(),
                stack_slots: FxHashMap::default(),
                frame_size: 0,
                frame_base_local: None,
                sret_local: None,
                next_temp_local: 0,
                trap_block: None,
                fn_ids: &fn_ids,
                fn_import_ids: &mut fn_import_ids,
                next_fn_id: &mut next_fn_id,
                host_imports: &mut host_imports,
                func_table: &mut func_table,
                vtable_offsets: &mut vtable_offsets,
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
            flags: sym_flags,
            target_idx: id,
            name: sym_name,
        });
    }

    // Emit Rust allocator shim exports (`__rust_alloc`, `__rust_dealloc`, `__rust_realloc`,
    // `__rust_alloc_zeroed`, `__rust_alloc_error_handler`, and the no-op marker
    // `___rust_no_alloc_shim_is_unstable_v2`) when this crate supplies an allocator.
    if tcx.allocator_kind(()).is_some() {
        let mappings = [
            ("__rg_alloc", "_7___rustc12___rust_alloc", "__rust_alloc"),
            ("__rg_dealloc", "_7___rustc14___rust_dealloc", "__rust_dealloc"),
            ("__rg_realloc", "_7___rustc14___rust_realloc", "__rust_realloc"),
            ("__rg_alloc_zeroed", "_7___rustc19___rust_alloc_zeroed", "__rust_alloc_zeroed"),
            ("__rg_oom", "_7___rustc26___rust_alloc_error_handler", "__rust_alloc_error_handler"),
        ];
        let mut shim_exports: Vec<Symbol> = Vec::new();
        for sym in &symbols {
            if sym.kind != SymbolKind::FnExport {
                continue;
            }
            for (rg_suffix, v0_alias, plain_alias) in mappings {
                if sym.name.ends_with(rg_suffix) {
                    for alias in [v0_alias, plain_alias] {
                        if !symbols
                            .iter()
                            .chain(shim_exports.iter())
                            .any(|s| s.kind == SymbolKind::FnExport && s.name == alias)
                        {
                            shim_exports.push(Symbol {
                                kind: SymbolKind::FnExport,
                                flags: crate::wire::SYM_FLAG_WEAK,
                                target_idx: sym.target_idx,
                                name: alias.to_owned(),
                            });
                        }
                    }
                }
            }
        }
        let marker_id = next_fn_id;
        next_fn_id += 1;
        let mut marker_fn = SrkFunc::new(marker_id, 0, SrkType::Void);
        marker_fn.blocks.push(SrkBlock::default());
        marker_fn.emit_inst(
            0,
            SrkInst::new(
                Opcode::Ret,
                SrkType::Void,
                InstFlags(InstFlags::IS_TERMINATOR | InstFlags::HAS_SIDE_EFFECT),
                0,
                0,
                0,
            ),
        );
        funcs.push(marker_fn);
        for marker_name in [
            "_7___rustc35___rust_no_alloc_shim_is_unstable_v2",
            "__rust_no_alloc_shim_is_unstable_v2",
        ] {
            shim_exports.push(Symbol {
                kind: SymbolKind::FnExport,
                flags: crate::wire::SYM_FLAG_WEAK,
                target_idx: marker_id,
                name: marker_name.to_owned(),
            });
        }
        if !symbols.iter().chain(shim_exports.iter()).any(|s| {
            s.kind == SymbolKind::FnExport
                && s.name == "_7___rustc26___rust_alloc_error_handler"
        }) {
            let oom_id = next_fn_id;
            let mut oom_fn = SrkFunc::new(oom_id, 2, SrkType::Void);
            oom_fn.blocks.push(SrkBlock::default());
            let p0 = oom_fn.emit_inst(
                0,
                SrkInst::new(Opcode::BlockParam, SrkType::I64, InstFlags(0), 0, 0, 0),
            );
            let _p1 = oom_fn.emit_inst(
                0,
                SrkInst::new(Opcode::BlockParam, SrkType::I64, InstFlags(0), 0, 0, 1),
            );
            oom_fn.blocks[0].param_start = p0 - 1;
            oom_fn.blocks[0].param_count = 2;
            oom_fn.emit_inst(
                0,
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
            funcs.push(oom_fn);
            for oom_name in [
                "_7___rustc26___rust_alloc_error_handler",
                "__rust_alloc_error_handler",
            ] {
                shim_exports.push(Symbol {
                    kind: SymbolKind::FnExport,
                    flags: crate::wire::SYM_FLAG_WEAK,
                    target_idx: oom_id,
                    name: oom_name.to_owned(),
                });
            }
        }
        symbols.extend(shim_exports);
    }

    let entry_func_id = [
        "unix_platform_entry",
        "windows_platform_entry",
        "pal_entry",
        "run",
        "_initialize",
        "_start",
        "main",
    ]
    .iter()
    .find_map(|cand| {
        symbols
            .iter()
            .find(|s| s.kind == SymbolKind::FnExport && s.name == *cand)
            .map(|s| s.target_idx)
    })
    .unwrap_or(crate::wire::NO_ENTRY);

    SrkModule {
        flags: if host_native_pic {
            crate::wire::FLAG_HOST_NATIVE_PIC
        } else {
            crate::wire::FLAG_DATA_SLAB_IN_LINEAR_MEM
        },
        data_slab_align,
        entry_func_id,
        data_slab_base_offset: 0,
        data_slab,
        func_table: func_table.finish(),
        host_imports,
        symbols,
        link_fixups,
        funcs,
    }
}
