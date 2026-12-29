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
use rustc_session::config::{CrateType, OutputFilenames, OutputType};

pub struct SrkCodegenBackend;

struct OngoingSrkCodegen {
    crate_name: String,
    encoded_srkw: Vec<u8>,
}

const AR_MAGIC: &[u8; 8] = b"!<arch>\n";

fn push_ar_member(out: &mut Vec<u8>, name: &str, data: &[u8]) {
    let header_name = format!("{name}/");
    let header = format!(
        "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n",
        header_name,
        0,
        0,
        0,
        "100644",
        data.len()
    );
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(data);
    if !data.len().is_multiple_of(2) {
        out.push(b'\n');
    }
}

fn read_ar_member(archive: &[u8], wanted_name: &str) -> Option<Vec<u8>> {
    if archive.len() < 8 || &archive[0..8] != AR_MAGIC {
        return None;
    }
    let mut pos = 8usize;
    while pos + 60 <= archive.len() {
        let name_field = std::str::from_utf8(&archive[pos..pos + 16]).ok()?.trim();
        let name = name_field.trim_end_matches('/');
        let size_field = std::str::from_utf8(&archive[pos + 48..pos + 58]).ok()?.trim();
        let size: usize = size_field.parse().ok()?;
        let data_start = pos + 60;
        let data_end = data_start.checked_add(size)?;
        if data_end > archive.len() {
            return None;
        }
        if name == wanted_name {
            return Some(archive[data_start..data_end].to_vec());
        }
        pos = data_end + (size % 2);
    }
    None
}

fn write_rlib(out_path: &std::path::Path, rmeta: &[u8], srkw: &[u8]) -> std::io::Result<()> {
    let mut ar = Vec::with_capacity(8 + 128 + rmeta.len() + srkw.len());
    ar.extend_from_slice(AR_MAGIC);
    push_ar_member(&mut ar, "lib.rmeta", rmeta);
    push_ar_member(&mut ar, "module.srkw", srkw);
    if let Some(parent) = out_path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    fs::write(out_path, ar)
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
        crate_info: CrateInfo,
        metadata: EncodedMetadata,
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

        for &crate_type in &sess.opts.crate_types {
            match crate_type {
                CrateType::Rlib | CrateType::StaticLib => {
                    let merged = if loaded.len() == 1 {
                        loaded[0].clone()
                    } else {
                        crate::wire::merge_modules(&loaded).unwrap_or_else(|e| {
                            sess.dcx()
                                .fatal(format!("failed to merge SRK rlib modules: {e:?}"));
                        })
                    };
                    let encoded = crate::wire::encode(&merged).unwrap_or_else(|e| {
                        sess.dcx()
                            .fatal(format!("failed to encode SRK rlib module: {e:?}"));
                    });
                    let out_path = rustc_session::output::out_filename(
                        sess,
                        crate_type,
                        outputs,
                        crate_info.local_crate_name,
                    );
                    write_rlib(out_path.as_path(), metadata.stub_or_full(), &encoded)
                        .unwrap_or_else(|e| {
                            sess.dcx().fatal(format!(
                                "failed to write SRK rlib {}: {e}",
                                out_path.as_path().display()
                            ));
                        });
                }
                _ => {
                    let mut all_modules = Vec::new();
                    for &cnum in &crate_info.used_crates {
                        let Some(src) = crate_info.used_crate_source.get(&cnum) else {
                            continue;
                        };
                        if let Some(rlib_path) = &src.rlib {
                            if let Ok(ar_bytes) = fs::read(rlib_path) {
                                if let Some(srkw_bytes) = read_ar_member(&ar_bytes, "module.srkw") {
                                    if let Ok(dep_mod) = crate::wire::decode(&srkw_bytes) {
                                        all_modules.push(dep_mod);
                                    }
                                }
                            }
                        }
                    }
                    all_modules.extend(loaded.iter().cloned());
                    let merged = if all_modules.len() == 1 {
                        all_modules.remove(0)
                    } else {
                        crate::wire::merge_modules(&all_modules).unwrap_or_else(|e| {
                            sess.dcx()
                                .fatal(format!("failed to merge SRK modules: {e:?}"));
                        })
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
        }
    }
}
