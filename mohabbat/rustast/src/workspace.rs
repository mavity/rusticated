//! Workspace loading via `ra_ap_load_cargo` (full Cargo workspace semantic graph).

use std::fmt;
use std::path::{Path, PathBuf};

use ra_ap_base_db::SourceDatabase;
use ra_ap_ide_db::RootDatabase;
use ra_ap_load_cargo::{LoadCargoConfig, ProcMacroServerChoice, load_workspace_at};
use ra_ap_project_model::{CargoConfig, RustLibSource};
use ra_ap_vfs::{FileId, Vfs};

/// Options controlling how `rust-analyzer` loads a Cargo workspace.
#[derive(Clone, Debug)]
pub struct LoadOptions {
    /// Whether to discover and load the Rust sysroot (`core`, `alloc`, `std`).
    /// Enabling this resolves standard-library anchors (`std::io::*`, `std::fs::*`).
    /// Disabling it speeds up self-contained unit tests with local anchors.
    pub load_sysroot: bool,
    /// Whether to load proc-macro servers (disabled by default for speed and determinism).
    pub load_proc_macros: bool,
    /// Whether to load out-of-dir build script outputs (`build.rs`).
    pub load_out_dirs_from_check: bool,
}

impl Default for LoadOptions {
    fn default() -> Self {
        Self {
            load_sysroot: true,
            load_proc_macros: false,
            load_out_dirs_from_check: false,
        }
    }
}

/// Loaded `rust-analyzer` workspace database and VFS snapshot.
pub struct WorkspaceSession {
    /// Immutable analysis database for workspace-wide HIR and reference search.
    pub db: RootDatabase,
    /// Virtual file system mapping `FileId`s to filesystem paths.
    pub vfs: Vfs,
    /// Canonical root directory of the loaded workspace.
    pub root: PathBuf,
}

/// Error returned when loading a Cargo workspace fails.
#[derive(Debug)]
pub struct WorkspaceError(pub String);

impl fmt::Display for WorkspaceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for WorkspaceError {}

fn normalize_path(p: &Path) -> PathBuf {
    let canon = std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    #[cfg(windows)]
    {
        let s = canon.to_string_lossy();
        if let Some(stripped) = s.strip_prefix(r"\\?\") {
            return PathBuf::from(stripped);
        }
    }
    canon
}

fn strip_verbatim_prefix(p: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        let s = p.to_string_lossy();
        if let Some(stripped) = s.strip_prefix(r"\\?\") {
            return PathBuf::from(stripped);
        }
    }
    p.to_path_buf()
}

impl WorkspaceSession {
    /// Loads the Cargo workspace at `manifest_or_dir` into a static `RootDatabase`.
    pub fn load(manifest_or_dir: &Path, opts: &LoadOptions) -> Result<Self, WorkspaceError> {
        let abs = normalize_path(manifest_or_dir);
        let root = if abs.is_file() {
            abs.parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| abs.clone())
        } else {
            abs.clone()
        };

        let mut cargo_config = CargoConfig::default();
        cargo_config.sysroot = if opts.load_sysroot {
            Some(RustLibSource::Discover)
        } else {
            None
        };

        let load_config = LoadCargoConfig {
            load_out_dirs_from_check: opts.load_out_dirs_from_check,
            with_proc_macro_server: if opts.load_proc_macros {
                ProcMacroServerChoice::Sysroot
            } else {
                ProcMacroServerChoice::None
            },
            prefill_caches: false,
            num_worker_threads: 1,
            proc_macro_processes: 0,
        };

        let (db, vfs, _proc_macro) =
            load_workspace_at(&abs, &cargo_config, &load_config, &|_| {}).map_err(|e| {
                WorkspaceError(format!("rust-analyzer load_workspace_at failed: {e:#}"))
            })?;

        Ok(Self { db, vfs, root })
    }

    /// Returns the normalized filesystem path for `file_id`, if backed by a real path.
    pub fn file_path(&self, file_id: FileId) -> Option<PathBuf> {
        self.vfs
            .file_path(file_id)
            .as_path()
            .map(|p| strip_verbatim_prefix(Path::new(p.as_str())))
    }

    /// Returns the UTF-8 source text of `file_id` from the database snapshot.
    pub fn file_text(&self, file_id: FileId) -> String {
        self.db.file_text(file_id).text(&self.db).to_string()
    }

    /// Returns `true` if `file_id` resides inside the loaded workspace root.
    pub fn is_workspace_file(&self, file_id: FileId) -> bool {
        let Some(path) = self.vfs.file_path(file_id).as_path() else {
            return false;
        };
        let p = strip_verbatim_prefix(Path::new(path.as_str()));
        p.starts_with(&self.root)
    }
}
