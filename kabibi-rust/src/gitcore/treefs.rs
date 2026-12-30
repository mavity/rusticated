//! Read-only virtual filesystem over a Git commit/tree (`TreeFs`),
//! ported from Go `kabibi/gitcore/treefs.go`.

#![allow(dead_code)]

use crate::gitcore::oid::Oid;
use crate::gitcore::store::{ObjectKind, Repository, TreeEntry, parse_tree};

/// Entry returned by [`TreeFs::read_dir`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TreeFsEntry {
    pub name: String,
    pub is_dir: bool,
    pub mode: u32,
    pub oid: Oid,
}

/// Read-only virtual filesystem rooted at a Git tree OID.
pub struct TreeFs<'a> {
    repo: &'a mut Repository,
    root_tree: Oid,
}

impl<'a> TreeFs<'a> {
    /// Opens a `TreeFs` at `commit_or_tree_oid` (automatically peels commits to their root tree).
    pub async fn open(repo: &'a mut Repository, commit_or_tree_oid: Oid) -> Result<Self, String> {
        let obj = repo
            .read_object(commit_or_tree_oid)
            .await
            .ok_or_else(|| format!("object not found: {}", commit_or_tree_oid.to_hex()))?;
        let root_tree = match obj.kind {
            ObjectKind::Tree => commit_or_tree_oid,
            ObjectKind::Commit => {
                let text = String::from_utf8_lossy(&obj.data);
                let tree_hex = text
                    .lines()
                    .find_map(|l| l.strip_prefix("tree "))
                    .ok_or_else(|| String::from("commit missing tree header"))?;
                Oid::from_hex(tree_hex.trim())
                    .ok_or_else(|| String::from("invalid tree OID in commit"))?
            }
            other => return Err(format!("expected commit or tree, got {other:?}")),
        };
        Ok(Self { repo, root_tree })
    }

    async fn resolve_path(&mut self, rel_path: &str) -> Result<Option<TreeEntry>, String> {
        let clean = rel_path.trim_matches('/');
        if clean.is_empty() {
            return Ok(Some(TreeEntry {
                mode: 0o040000,
                name: String::new(),
                oid: self.root_tree,
            }));
        }
        let mut cur_tree = self.root_tree;
        let parts: Vec<&str> = clean.split('/').filter(|p| !p.is_empty()).collect();
        for (i, part) in parts.iter().enumerate() {
            let tree_obj = self
                .repo
                .read_object(cur_tree)
                .await
                .ok_or_else(|| format!("tree not found: {}", cur_tree.to_hex()))?;
            let entries = parse_tree(&tree_obj.data);
            let Some(entry) = entries.into_iter().find(|e| e.name == *part) else {
                return Ok(None);
            };
            if i + 1 == parts.len() {
                return Ok(Some(entry));
            }
            if !entry.is_dir() {
                return Ok(None);
            }
            cur_tree = entry.oid;
        }
        Ok(None)
    }

    /// Lists directory entries at `rel_path` (empty string for root).
    pub async fn read_dir(&mut self, rel_path: &str) -> Result<Vec<TreeFsEntry>, String> {
        let Some(entry) = self.resolve_path(rel_path).await? else {
            return Err(format!("path not found in tree: {rel_path}"));
        };
        if !entry.is_dir() {
            return Err(format!("not a directory in tree: {rel_path}"));
        }
        let tree_obj = self
            .repo
            .read_object(entry.oid)
            .await
            .ok_or_else(|| format!("tree not found: {}", entry.oid.to_hex()))?;
        let entries = parse_tree(&tree_obj.data);
        Ok(entries
            .into_iter()
            .map(|e| TreeFsEntry {
                is_dir: e.is_dir(),
                name: e.name,
                mode: e.mode,
                oid: e.oid,
            })
            .collect())
    }

    /// Reads raw blob bytes at `rel_path`.
    pub async fn read_file(&mut self, rel_path: &str) -> Result<Vec<u8>, String> {
        let Some(entry) = self.resolve_path(rel_path).await? else {
            return Err(format!("file not found in tree: {rel_path}"));
        };
        if entry.is_dir() {
            return Err(format!("is a directory in tree: {rel_path}"));
        }
        let obj = self
            .repo
            .read_object(entry.oid)
            .await
            .ok_or_else(|| format!("blob not found: {}", entry.oid.to_hex()))?;
        Ok(obj.data)
    }
}
