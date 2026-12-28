//! `rustc_codegen_ssa::traits::CodegenBackend` implementation for SRK.

use std::any::Any;
use std::fs;
use std::path::PathBuf;

use rustc_codegen_ssa::traits::CodegenBackend;
use rustc_codegen_ssa::{CompiledModule, CompiledModules, CrateInfo, ModuleKind};
use rustc_data_structures::fx::FxIndexMap;
use rustc_metadata::EncodedMetadata;
use rustc_middle::dep_graph::{WorkProduct, WorkProductId};
use rustc_middle::ty::TyCtxt;
use rustc_session::Session;
use rustc_session::config::{OutputFilenames, OutputType};

pub struct SrkCodegenBackend;

struct OngoingSrkCodegen {
    crate_name: String,
    encoded_srkw: Vec<u8>,
}

impl CodegenBackend for SrkCodegenBackend {
    fn name(&self) -> &'static str {
        "srk"
    }

    fn target_cpu(&self, sess: &Session) -> String {
        sess.target.cpu.to_string()
    }

    fn codegen_crate<'tcx>(&self, tcx: TyCtxt<'tcx>) -> Box<dyn Any> {
        let crate_name = tcx.crate_name(rustc_hir::def_id::LOCAL_CRATE).to_string();
        let module = crate::mir_lower::lower_crate(tcx);
        let encoded_srkw = crate::wire::encode(&module).expect("encode SRK module");

        Box::new(OngoingSrkCodegen {
            crate_name,
            encoded_srkw,
        })
    }

    fn join_codegen(
        &self,
        ongoing_codegen: Box<dyn Any>,
        sess: &Session,
        outputs: &OutputFilenames,
        _crate_info: &CrateInfo,
    ) -> (CompiledModules, FxIndexMap<WorkProductId, WorkProduct>) {
        let ongoing = *ongoing_codegen
            .downcast::<OngoingSrkCodegen>()
            .expect("expected OngoingSrkCodegen");

        let obj_path: PathBuf = outputs.temp_path_for_cgu(OutputType::Object, &ongoing.crate_name);
        if let Some(parent) = obj_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(&obj_path, &ongoing.encoded_srkw).unwrap_or_else(|e| {
            sess.dcx()
                .fatal(format!("failed to write SRK artifact {}: {e}", obj_path.display()));
        });

        let module = CompiledModule {
            name: ongoing.crate_name,
            kind: ModuleKind::Regular,
            object: Some(obj_path),
            dwarf_object: None,
            bytecode: None,
            assembly: None,
            llvm_ir: None,
            links_from_incr_cache: Vec::new(),
            global_asm_object: None,
        };

        let results = CompiledModules {
            modules: vec![module],
            allocator_module: None,
        };

        (results, FxIndexMap::default())
    }

    fn link(
        &self,
        sess: &Session,
        compiled_modules: CompiledModules,
        _crate_info: CrateInfo,
        _metadata: EncodedMetadata,
        outputs: &OutputFilenames,
    ) {
        let mut loaded = Vec::new();
        for cm in &compiled_modules.modules {
            let Some(obj_path) = cm.object.as_ref() else {
                continue;
            };
            let bytes = fs::read(obj_path).unwrap_or_else(|e| {
                sess.dcx().fatal(format!(
                    "failed to read SRK object {}: {e}",
                    obj_path.display()
                ));
            });
            let module = crate::wire::decode(&bytes).unwrap_or_else(|e| {
                sess.dcx().fatal(format!(
                    "failed to decode SRK object {}: {e:?}",
                    obj_path.display()
                ));
            });
            loaded.push(module);
        }
        if loaded.is_empty() {
            sess.dcx().fatal("SRK link received no compiled modules");
        }

        let merged = if loaded.len() == 1 {
            loaded.remove(0)
        } else {
            crate::wire::merge_modules(&loaded)
        };
        let stripped = crate::wire::dead_strip_unreachable(&merged);
        let encoded = crate::wire::encode(&stripped).unwrap_or_else(|e| {
            sess.dcx()
                .fatal(format!("failed to encode merged SRK module: {e:?}"));
        });

        let out_path = outputs.path(OutputType::Exe).as_path().to_path_buf();
        if let Some(parent) = out_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(&out_path, &encoded).unwrap_or_else(|e| {
            sess.dcx().fatal(format!(
                "failed to write linked SRK output {}: {e}",
                out_path.display()
            ));
        });
    }
}
