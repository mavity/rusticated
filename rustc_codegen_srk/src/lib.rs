//! Custom `rustc` codegen backend (`rustc_codegen_srk`) targeting Mohabbat's
//! SSA Resume kernel (SRK).

#![feature(rustc_private)]

extern crate rustc_abi;
extern crate rustc_codegen_ssa;
extern crate rustc_data_structures;
extern crate rustc_driver;
extern crate rustc_errors;
extern crate rustc_hir;
extern crate rustc_index;
extern crate rustc_metadata;
extern crate rustc_middle;
extern crate rustc_session;
extern crate rustc_span;
extern crate rustc_target;

pub mod aot;
pub mod backend;
pub mod data_slab;
pub mod mir_lower;
pub mod wire;

#[cfg(test)]
mod srkw_static_fixups;

/// Entry point loaded by `rustc -Z codegen-backend=<path-to-dylib>`.
#[unsafe(no_mangle)]
pub fn __rustc_codegen_backend() -> Box<dyn rustc_codegen_ssa::traits::CodegenBackend> {
    Box::new(backend::SrkCodegenBackend)
}
