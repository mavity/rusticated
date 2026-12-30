//! Pure-Rust strictly-async embedded Git engine mirroring `kabibi/gitcore/`.
//!
//! Uses only `miniz_oxide` (zlib) and `sha1` (`no_std` + `alloc`), with zero
//! blocking I/O, zero threads, zero `mmap`, and zero external `git` subprocesses.

pub mod dir_status;
pub mod ignore;
pub mod index;
pub mod oid;
pub mod remote;
pub mod store;
pub mod treefs;

#[allow(unused_imports)]
pub use dir_status::{RepoBadgeInfo, dir_change_status, repo_badge_info};
#[allow(unused_imports)]
pub use ignore::IgnoreRules;
#[allow(unused_imports)]
pub use index::{Index, IndexEntry};
#[allow(unused_imports)]
pub use oid::Oid;
#[allow(unused_imports)]
pub use store::{GitObject, ObjectKind, Repository, TreeEntry, find_git_dir, parse_head_ref};
