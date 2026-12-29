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

fn flat_pic_override(sess: &Session) -> Option<Option<crate::aot::AotTarget>> {
    for arg in sess
        .opts
        .cg
        .llvm_args
        .iter()
        .chain(sess.opts.cg.link_args.iter())
    {
        if arg == "--emit-flat-pic" {
            return Some(None);
        }
        if let Some(spec) = arg.strip_prefix("--emit-flat-pic=") {
            let target = match spec {
                "aarch64" => crate::aot::AotTarget::FlatPicAarch64,
                "x86_64-sysv" | "x86_64-linux" | "x86_64-darwin" => {
                    crate::aot::AotTarget::FlatPicX86_64 {
                        host_abi: crate::aot::HostAbi::SysV64,
                    }
                }
                "x86_64-win64" | "x86_64-windows" => crate::aot::AotTarget::FlatPicX86_64 {
                    host_abi: crate::aot::HostAbi::Win64,
                },
                other => sess.dcx().fatal(format!(
                    "unknown --emit-flat-pic target `{other}` (expected aarch64, x86_64-sysv, or x86_64-win64)"
                )),
            };
            return Some(Some(target));
        }
    }
    None
}

fn is_host_native_pic_session(sess: &Session) -> bool {
    flat_pic_override(sess).is_some()
}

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

fn read_ar_member(archive: &[u8], wanted_name: &str) -> Result<Option<Vec<u8>>, String> {
    if archive.len() < 8 || &archive[0..8] != AR_MAGIC {
        return Err("invalid ar archive header".to_owned());
    }
    let mut pos = 8usize;
    while pos < archive.len() {
        let header_end = pos
            .checked_add(60)
            .ok_or_else(|| "ar header offset overflow".to_owned())?;
        if header_end > archive.len() {
            return Err("truncated ar member header".to_owned());
        }
        if &archive[pos + 58..header_end] != b"`\n" {
            return Err("invalid ar member header terminator".to_owned());
        }
        let name_field = std::str::from_utf8(&archive[pos..pos + 16])
            .map_err(|e| format!("invalid ar member name: {e}"))?
            .trim();
        let name = name_field.trim_end_matches('/');
        let size_field = std::str::from_utf8(&archive[pos + 48..pos + 58])
            .map_err(|e| format!("invalid ar member size: {e}"))?
            .trim();
        let size: usize = size_field
            .parse()
            .map_err(|e| format!("invalid ar member size: {e}"))?;
        let data_start = header_end;
        let data_end = data_start
            .checked_add(size)
            .ok_or_else(|| "ar member size overflow".to_owned())?;
        if data_end > archive.len() {
            return Err("truncated ar member data".to_owned());
        }
        let next_pos = data_end
            .checked_add(size % 2)
            .ok_or_else(|| "ar member padding overflow".to_owned())?;
        if next_pos > archive.len() {
            return Err("missing ar member padding".to_owned());
        }
        if size % 2 != 0 && archive[data_end] != b'\n' {
            return Err("invalid ar member padding".to_owned());
        }
        if name == wanted_name {
            return Ok(Some(archive[data_start..data_end].to_vec()));
        }
        pos = next_pos;
    }
    Ok(None)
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
        let host_native_pic = is_host_native_pic_session(tcx.sess);
        let module = crate::mir_lower::lower_crate_with_options(tcx, host_native_pic);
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
            sess.dcx().fatal(format!(
                "failed to write SRK artifact {}: {e}",
                obj_path.display()
            ));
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
                            let ar_bytes = fs::read(rlib_path).unwrap_or_else(|e| {
                                sess.dcx().fatal(format!(
                                    "failed to read dependency archive {}: {e}",
                                    rlib_path.display()
                                ));
                            });
                            let srkw_bytes = read_ar_member(&ar_bytes, "module.srkw")
                                .unwrap_or_else(|e| {
                                    sess.dcx().fatal(format!(
                                        "failed to read dependency archive {}: {e}",
                                        rlib_path.display()
                                    ));
                                });
                            if let Some(srkw_bytes) = srkw_bytes {
                                let dep_mod =
                                    crate::wire::decode(&srkw_bytes).unwrap_or_else(|e| {
                                        sess.dcx().fatal(format!(
                                            "failed to decode SRK module in {}: {e:?}",
                                            rlib_path.display()
                                        ));
                                    });
                                all_modules.push(dep_mod);
                            }
                        }
                    }
                    let root_mod = if loaded.len() == 1 {
                        loaded[0].clone()
                    } else {
                        crate::wire::merge_modules(&loaded).unwrap_or_else(|e| {
                            sess.dcx()
                                .fatal(format!("failed to merge local SRK CGUs: {e:?}"));
                        })
                    };
                    let stripped =
                        crate::wire::link_modules(&all_modules, &root_mod).unwrap_or_else(|e| {
                            sess.dcx()
                                .fatal(format!("failed to link SRK modules: {e:?}"));
                        });
                    let encoded_srkw = crate::wire::encode(&stripped).unwrap_or_else(|e| {
                        sess.dcx()
                            .fatal(format!("failed to encode merged SRK module: {e:?}"));
                    });
                    let flat_override = flat_pic_override(sess);
                    let is_flat_pic = (stripped.flags & crate::wire::FLAG_HOST_NATIVE_PIC) != 0
                        || flat_override.is_some();
                    let aot_target = if let Some(Some(explicit)) = flat_override {
                        explicit
                    } else {
                        match sess.target.arch {
                            rustc_target::spec::Arch::Wasm32 => crate::aot::AotTarget::Wasm32,
                            rustc_target::spec::Arch::AArch64 => {
                                if is_flat_pic {
                                    crate::aot::AotTarget::FlatPicAarch64
                                } else {
                                    crate::aot::AotTarget::Aarch64
                                }
                            }
                            rustc_target::spec::Arch::X86_64 => {
                                let host_abi = if sess.target.os == rustc_target::spec::Os::Windows {
                                    crate::aot::HostAbi::Win64
                                } else {
                                    crate::aot::HostAbi::SysV64
                                };
                                if is_flat_pic {
                                    crate::aot::AotTarget::FlatPicX86_64 { host_abi }
                                } else {
                                    crate::aot::AotTarget::X86_64 { host_abi }
                                }
                            }
                            ref other => sess.dcx().fatal(format!(
                                "SRK AOT backend supports wasm32, aarch64, and x86_64 (got `{other:?}`)"
                            )),
                        }
                    };
                    let artifact = crate::aot::compile_srkw_to_target(&encoded_srkw, aot_target)
                        .unwrap_or_else(|code| {
                            sess.dcx().fatal(format!(
                                "SRK AOT compilation failed for target {aot_target:?} (VmError code {code})"
                            ));
                        });
                    let out_path = rustc_session::output::out_filename(
                        sess,
                        crate_type,
                        outputs,
                        crate_info.local_crate_name,
                    );
                    let out_path = out_path.as_path().to_path_buf();
                    if let Some(parent) = out_path.parent() {
                        let _ = fs::create_dir_all(parent);
                    }
                    fs::write(&out_path, &artifact).unwrap_or_else(|e| {
                        sess.dcx().fatal(format!(
                            "failed to write linked SRK AOT output {}: {e}",
                            out_path.display()
                        ));
                    });
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_srkw_member_and_ignores_archives_without_one() {
        let mut archive = Vec::from(AR_MAGIC.as_slice());
        push_ar_member(&mut archive, "lib.rmeta", b"metadata");
        push_ar_member(&mut archive, "module.srkw", b"srkw bytes");

        assert_eq!(
            read_ar_member(&archive, "module.srkw").expect("valid archive"),
            Some(b"srkw bytes".to_vec())
        );
        assert_eq!(
            read_ar_member(&archive, "other.srkw").expect("valid archive"),
            None
        );
    }

    #[test]
    fn rejects_malformed_archive_members() {
        let mut archive = Vec::from(AR_MAGIC.as_slice());
        archive.extend_from_slice(b"truncated");
        assert!(read_ar_member(&archive, "module.srkw").is_err());
        assert!(read_ar_member(b"not an archive", "module.srkw").is_err());

        let mut archive = Vec::from(AR_MAGIC.as_slice());
        push_ar_member(&mut archive, "module.srkw", b"x");
        *archive.last_mut().expect("odd-size archive padding") = b'!';
        assert!(read_ar_member(&archive, "module.srkw").is_err());
    }
}
