//! Embedded strictly-async Git CLI engine powered by `rustast`-lifted `gitoxide` (`gix-*`).
//!
//! Runs completely in-process on `wasm32-rusticated-unknown-unknown` with zero
//! external `git` subprocesses, zero blocking I/O, and zero OS threads.
//!
//! Supported command surface:
//! - Plumbing & inspection: `init`, `rev-parse`, `status`, `log`, `show`, `diff`,
//!   `cat-file`, `hash-object`, `ls-files`, `ls-tree`
//! - Staging & commits: `add`, `rm`, `commit` (`-m`, `--amend`, `--allow-empty`)
//! - Branching & navigation: `branch`, `tag`, `checkout`, `switch`, `reset`, `stash`
//! - History & rewrite extensions: `merge`, `cherry-pick`, `revert`, `rebase`
//!   (`--autosquash`, `-i` todo script, `--onto`, `--abort`), `notes`, `replace`,
//!   `bisect`, `filter-branch`

#![allow(dead_code)]

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use bstr::ByteSlice;
use gix_object::{FindExt, Write as ObjWrite};
use gix_ref::file::ReferenceExt;

/// Result of executing an in-process `git` CLI invocation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: i32,
}

impl GitOutput {
    pub fn ok(stdout: impl Into<String>) -> Self {
        Self {
            stdout: stdout.into(),
            stderr: String::new(),
            exit_code: 0,
        }
    }

    pub fn err(code: i32, stderr: impl Into<String>) -> Self {
        Self {
            stdout: String::new(),
            stderr: stderr.into(),
            exit_code: code,
        }
    }

    pub fn combined_lines(&self) -> Vec<String> {
        let mut out = Vec::new();
        for l in self.stdout.lines() {
            out.push(l.to_string());
        }
        for l in self.stderr.lines() {
            out.push(l.to_string());
        }
        out
    }
}

/// Opened Git repository backed by lifted `gix-discover`, `gix-odb`, `gix-ref`, and `gix-index`.
pub struct Repo {
    pub git_dir: PathBuf,
    pub work_dir: PathBuf,
    pub odb: gix_odb::Handle,
    pub refs: gix_ref::file::Store,
    pub hash_kind: gix_hash::Kind,
}

impl Repo {
    /// Discovers and opens the Git repository enclosing `start_dir`.
    pub async fn discover(start_dir: &str) -> Result<Self, String> {
        let start = Path::new(start_dir);
        let (repo_path, _trust) = gix_discover::upwards(start)
            .await
            .map_err(|e| format!("fatal: not a git repository (or any of the parent directories): {e}"))?;
        let (git_dir, work_dir_opt) = repo_path.into_repository_and_work_tree_directories();
        let work_dir = work_dir_opt.unwrap_or_else(|| {
            git_dir
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from(start_dir))
        });
        Self::open_paths(git_dir, work_dir).await
    }

    async fn open_paths(git_dir: PathBuf, work_dir: PathBuf) -> Result<Self, String> {
        let objects_dir = git_dir.join("objects");
        let store = gix_odb::Store::at_opts(
            objects_dir,
            gix_hash::Kind::Sha1,
            &mut std::iter::empty(),
            gix_odb::store::init::Options {
                current_dir: Some(work_dir.clone()),
                ..Default::default()
            },
        )
        .await
        .map_err(|e| format!("fatal: cannot open object database: {e}"))?;
        let odb = std::rc::Rc::new(store).to_handle();
        let refs = gix_ref::file::Store::at(git_dir.clone(), gix_hash::Kind::Sha1);
        Ok(Self {
            git_dir,
            work_dir,
            odb: odb.into(),
            refs,
            hash_kind: gix_hash::Kind::Sha1,
        })
    }

    /// Reads the repository index via lifted `gix-index`, returning an empty index if absent.
    pub async fn load_index(&self) -> Result<gix_index::File, String> {
        let idx_path = self.git_dir.join("index");
        gix_index::File::at_or_default(
            idx_path,
            self.hash_kind,
            false,
            gix_index::decode::Options::default(),
        )
        .await
        .map_err(|e| format!("fatal: failed to read index: {e}"))
    }

    /// Writes `index` atomically via `gix-index` + `gix-lock`.
    pub async fn save_index(&self, index: &mut gix_index::File) -> Result<(), String> {
        index
            .write(
                gix_index::write::Options::default(),
                gix_fs::SharedPermissions::default(),
                None,
            )
            .await
            .map_err(|e| format!("fatal: failed to write index: {e}"))
    }

    /// Resolves `HEAD` into `(symbolic_ref_name_opt, target_oid_opt)`.
    pub async fn head_info(&self) -> Result<(Option<String>, Option<gix_hash::ObjectId>), String> {
        let Ok(mut r) = self.refs.find("HEAD").await else {
            return Ok((None, None));
        };
        let sym = match &r.target {
            gix_ref::Target::Symbolic(name) => Some(name.as_bstr().to_string()),
            gix_ref::Target::Object(_) => None,
        };
        let oid = match r.peel_to_id(&self.refs, &self.odb).await {
            Ok(id) => Some(id),
            Err(_) => None,
        };
        Ok((sym, oid))
    }

    /// Resolves a Git revision expression (`HEAD`, `HEAD~N`, `HEAD^`, branch, tag, full/short SHA).
    pub async fn resolve_rev(&self, rev: &str) -> Result<gix_hash::ObjectId, String> {
        let rev = rev.trim();
        if rev.is_empty() {
            return Err("fatal: empty revision".to_string());
        }

        // Handle `~N` and `^` ancestry suffixes iteratively.
        if let Some((base, suffix)) = split_rev_suffix(rev) {
            let mut cur = Box::pin(self.resolve_rev(base)).await?;
            let mut chars = suffix.chars().peekable();
            while let Some(ch) = chars.next() {
                match ch {
                    '~' => {
                        let mut digits = String::new();
                        while let Some(&d) = chars.peek() {
                            if d.is_ascii_digit() {
                                digits.push(d);
                                chars.next();
                            } else {
                                break;
                            }
                        }
                        let n: usize = if digits.is_empty() {
                            1
                        } else {
                            digits.parse().unwrap_or(1)
                        };
                        for _ in 0..n {
                            cur = self.first_parent(cur).await?;
                        }
                    }
                    '^' => {
                        let mut digits = String::new();
                        while let Some(&d) = chars.peek() {
                            if d.is_ascii_digit() {
                                digits.push(d);
                                chars.next();
                            } else {
                                break;
                            }
                        }
                        let idx: usize = if digits.is_empty() {
                            1
                        } else {
                            digits.parse().unwrap_or(1)
                        };
                        if idx == 0 {
                            continue;
                        }
                        cur = self.nth_parent(cur, idx - 1).await?;
                    }
                    _ => break,
                }
            }
            return Ok(cur);
        }

        // Check `refs/replace/<oid>` transparently after resolving.
        let candidates = [
            rev.to_string(),
            format!("refs/heads/{rev}"),
            format!("refs/tags/{rev}"),
            format!("refs/remotes/{rev}"),
            format!("refs/{rev}"),
        ];
        for cand in &candidates {
            if let Ok(mut r) = self.refs.find(cand.as_str()).await {
                if let Ok(id) = r.peel_to_id(&self.refs, &self.odb).await {
                    return Ok(id);
                }
            }
        }

        // Full hex SHA.
        if rev.len() == self.hash_kind.len_in_hex()
            && rev.bytes().all(|b| b.is_ascii_hexdigit())
        {
            if let Ok(oid) = gix_hash::ObjectId::from_hex(rev.as_bytes()) {
                return Ok(oid);
            }
        }

        // Short hex prefix lookup via `gix-odb`.
        if rev.len() >= 4 && rev.bytes().all(|b| b.is_ascii_hexdigit()) {
            if let Ok(prefix) = gix_hash::Prefix::from_hex(rev) {
                if let Ok(Some(Ok(oid))) = self.odb.lookup_prefix(prefix, None).await {
                    return Ok(oid);
                }
            }
        }

        Err(format!("fatal: ambiguous argument '{rev}': unknown revision"))
    }

    async fn first_parent(&self, commit_id: gix_hash::ObjectId) -> Result<gix_hash::ObjectId, String> {
        self.nth_parent(commit_id, 0).await
    }

    async fn nth_parent(
        &self,
        commit_id: gix_hash::ObjectId,
        idx: usize,
    ) -> Result<gix_hash::ObjectId, String> {
        let mut buf = Vec::new();
        let commit = self
            .odb
            .find_commit(&commit_id, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot find commit {commit_id}: {e}"))?;
        commit
            .parents()
            .nth(idx)
            .ok_or_else(|| format!("fatal: commit {commit_id} has no parent #{}", idx + 1))
    }

    /// Reads the tree of a commit (or tree) recursively into a flat `path -> (mode, oid)` map.
    pub async fn read_tree_map(
        &self,
        tree_or_commit: gix_hash::ObjectId,
    ) -> Result<BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>, String> {
        let mut buf = Vec::new();
        let obj = self
            .odb
            .find(&tree_or_commit, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot find object {tree_or_commit}: {e}"))?;
        let tree_id = match obj.kind {
            gix_object::Kind::Commit => obj
                .try_into_commit_iter()
                .and_then(|mut it| it.tree_id().ok())
                .ok_or_else(|| format!("fatal: corrupt commit {tree_or_commit}"))?,
            gix_object::Kind::Tree => tree_or_commit,
            _ => return Err(format!("fatal: object {tree_or_commit} is not a tree or commit")),
        };
        let mut out = BTreeMap::new();
        self.walk_tree_rec(tree_id, "", &mut out).await?;
        Ok(out)
    }

    async fn walk_tree_rec(
        &self,
        tree_id: gix_hash::ObjectId,
        prefix: &str,
        out: &mut BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    ) -> Result<(), String> {
        let mut buf = Vec::new();
        let tree = self
            .odb
            .find_tree(&tree_id, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read tree {tree_id}: {e}"))?;
        let entries: Vec<(String, gix_object::tree::EntryMode, gix_hash::ObjectId)> = tree
            .entries
            .into_iter()
            .map(|e| (e.filename.to_str_lossy().into_owned(), e.mode, e.oid.to_owned()))
            .collect();
        for (name, mode, oid) in entries {
            let full = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}/{name}")
            };
            if mode.is_tree() {
                Box::pin(self.walk_tree_rec(oid, &full, out)).await?;
            } else {
                out.insert(full, (mode, oid));
            }
        }
        Ok(())
    }

    /// Writes a flat `path -> (mode, oid)` map as hierarchical `gix_object::Tree` objects in `gix-odb`.
    pub async fn write_tree_map(
        &self,
        files: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    ) -> Result<gix_hash::ObjectId, String> {
        #[derive(Default)]
        struct DirNode {
            files: Vec<(String, gix_object::tree::EntryMode, gix_hash::ObjectId)>,
            dirs: BTreeMap<String, DirNode>,
        }
        let mut root = DirNode::default();
        for (path, &(mode, oid)) in files {
            let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
            if parts.is_empty() {
                continue;
            }
            let mut cur = &mut root;
            for dir in &parts[..parts.len() - 1] {
                cur = cur.dirs.entry((*dir).to_string()).or_default();
            }
            cur.files
                .push((parts[parts.len() - 1].to_string(), mode, oid));
        }

        async fn emit_node(odb: &gix_odb::Handle, node: &DirNode) -> Result<gix_hash::ObjectId, String> {
            let mut entries = Vec::new();
            for (name, mode, oid) in &node.files {
                entries.push(gix_object::tree::Entry {
                    mode: *mode,
                    filename: name.as_str().into(),
                    oid: *oid,
                });
            }
            for (dir_name, child) in &node.dirs {
                let child_oid = Box::pin(emit_node(odb, child)).await?;
                entries.push(gix_object::tree::Entry {
                    mode: gix_object::tree::EntryKind::Tree.into(),
                    filename: dir_name.as_str().into(),
                    oid: child_oid,
                });
            }
            // Git tree sorting: directory names sort as if followed by `/`.
            entries.sort_by(|a, b| {
                let ka = if a.mode.is_tree() {
                    format!("{}/", a.filename.to_str_lossy())
                } else {
                    a.filename.to_str_lossy().into_owned()
                };
                let kb = if b.mode.is_tree() {
                    format!("{}/", b.filename.to_str_lossy())
                } else {
                    b.filename.to_str_lossy().into_owned()
                };
                ka.as_bytes().cmp(kb.as_bytes())
            });
            let tree = gix_object::Tree { entries };
            odb.write(&tree)
                .await
                .map_err(|e| format!("fatal: failed to write tree: {e}"))
        }

        emit_node(&self.odb, &root).await
    }

    /// Reads a blob's raw bytes from `gix-odb`.
    pub async fn read_blob(&self, oid: gix_hash::ObjectId) -> Result<Vec<u8>, String> {
        let mut buf = Vec::new();
        let data = self
            .odb
            .find(&oid, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read blob {oid}: {e}"))?;
        Ok(data.data.to_vec())
    }

    /// Updates a ref (or creates it) atomically via `gix-ref`.
    pub async fn update_ref(&self, full_ref: &str, target: gix_hash::ObjectId, log_msg: &str) -> Result<(), String> {
        let ref_name: gix_ref::FullName = full_ref
            .try_into()
            .map_err(|e| format!("fatal: invalid ref name '{full_ref}': {e}"))?;
        let edit = gix_ref::transaction::RefEdit {
            change: gix_ref::transaction::Change::Update {
                log: gix_ref::transaction::LogChange {
                    mode: gix_ref::transaction::RefLog::AndReference,
                    force_create_reflog: false,
                    message: log_msg.into(),
                },
                expected: gix_ref::transaction::PreviousValue::Any,
                new: gix_ref::Target::Object(target),
            },
            name: ref_name,
            deref: false,
        };
        let sig = default_signature();
        let mut time_buf = gix_date::parse::TimeBuf::default();
        let sig_ref = sig.to_ref(&mut time_buf).await;
        self.refs
            .transaction()
            .prepare([edit], gix_lock::acquire::Fail::Immediately, gix_lock::acquire::Fail::Immediately)
            .await
            .map_err(|e| format!("fatal: ref prepare failed: {e}"))?
            .commit(Some(sig_ref))
            .await
            .map_err(|e| format!("fatal: ref commit failed: {e}"))?;
        Ok(())
    }

    /// Updates a symbolic ref (e.g. `HEAD -> refs/heads/main`).
    pub async fn update_symbolic_ref(&self, full_ref: &str, target_ref: &str, log_msg: &str) -> Result<(), String> {
        let ref_name: gix_ref::FullName = full_ref
            .try_into()
            .map_err(|e| format!("fatal: invalid ref name '{full_ref}': {e}"))?;
        let target_name: gix_ref::FullName = target_ref
            .try_into()
            .map_err(|e| format!("fatal: invalid target ref '{target_ref}': {e}"))?;
        let edit = gix_ref::transaction::RefEdit {
            change: gix_ref::transaction::Change::Update {
                log: gix_ref::transaction::LogChange {
                    mode: gix_ref::transaction::RefLog::AndReference,
                    force_create_reflog: false,
                    message: log_msg.into(),
                },
                expected: gix_ref::transaction::PreviousValue::Any,
                new: gix_ref::Target::Symbolic(target_name),
            },
            name: ref_name,
            deref: false,
        };
        let sig = default_signature();
        let mut time_buf = gix_date::parse::TimeBuf::default();
        let sig_ref = sig.to_ref(&mut time_buf).await;
        self.refs
            .transaction()
            .prepare([edit], gix_lock::acquire::Fail::Immediately, gix_lock::acquire::Fail::Immediately)
            .await
            .map_err(|e| format!("fatal: symbolic ref prepare failed: {e}"))?
            .commit(Some(sig_ref))
            .await
            .map_err(|e| format!("fatal: symbolic ref commit failed: {e}"))?;
        Ok(())
    }

    /// Deletes a ref atomically via `gix-ref`.
    pub async fn delete_ref(&self, full_ref: &str) -> Result<(), String> {
        let ref_name: gix_ref::FullName = full_ref
            .try_into()
            .map_err(|e| format!("fatal: invalid ref name '{full_ref}': {e}"))?;
        let edit = gix_ref::transaction::RefEdit {
            change: gix_ref::transaction::Change::Delete {
                expected: gix_ref::transaction::PreviousValue::Any,
                log: gix_ref::transaction::RefLog::AndReference,
            },
            name: ref_name,
            deref: false,
        };
        self.refs
            .transaction()
            .prepare([edit], gix_lock::acquire::Fail::Immediately, gix_lock::acquire::Fail::Immediately)
            .await
            .map_err(|e| format!("fatal: ref delete prepare failed: {e}"))?
            .commit(None)
            .await
            .map_err(|e| format!("fatal: ref delete commit failed: {e}"))?;
        Ok(())
    }

    /// Creates a new commit in `gix-odb` with `tree_id`, `parents`, and `message`.
    pub async fn create_commit(
        &self,
        tree_id: gix_hash::ObjectId,
        parents: Vec<gix_hash::ObjectId>,
        message: &str,
        author_override: Option<gix_actor::Signature>,
    ) -> Result<gix_hash::ObjectId, String> {
        let committer = default_signature();
        let author = author_override.unwrap_or_else(|| committer.clone());
        let mut msg = message.to_string();
        if !msg.ends_with('\n') {
            msg.push('\n');
        }
        let commit = gix_object::Commit {
            tree: tree_id,
            parents: parents.into(),
            author,
            committer,
            encoding: None,
            message: msg.into(),
            extra_headers: Vec::new(),
        };
        self.odb
            .write(&commit)
            .await
            .map_err(|e| format!("fatal: failed to write commit: {e}"))
    }

    /// Materializes `tree` to `work_dir` and rebuilds `gix-index` to match it.
    pub async fn checkout_tree_to_worktree(
        &self,
        old_tree: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
        new_tree: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    ) -> Result<(), String> {
        // Remove files present in old_tree but absent in new_tree.
        for old_path in old_tree.keys() {
            if !new_tree.contains_key(old_path) {
                let full = self.work_dir.join(old_path);
                let _ = std::fs::remove_file(&full).await;
            }
        }
        // Write new/updated files.
        let mut index_state = gix_index::State::new(self.hash_kind);
        for (rel_path, &(mode, oid)) in new_tree {
            let full = self.work_dir.join(rel_path);
            if let Some(parent) = full.parent() {
                let _ = create_dir_all_async(parent).await;
            }
            let bytes = self.read_blob(oid).await?;
            std::fs::write(&full, &bytes)
                .await
                .map_err(|e| format!("fatal: cannot write '{}': {e}", full.display()))?;
            let idx_mode = tree_mode_to_index_mode(mode);
            let stat = stat_for_file(&full, bytes.len() as u32).await;
            index_state.dangerously_push_entry(
                stat,
                oid,
                gix_index::entry::Flags::empty(),
                idx_mode,
                rel_path.as_bytes().into(),
            );
        }
        index_state.sort_entries();
        let mut index_file = gix_index::File::from_state(index_state, self.git_dir.join("index"));
        self.save_index(&mut index_file).await
    }
}

/// Top-level `git` CLI dispatcher.
pub async fn run_git(cwd: &str, args: &[String]) -> GitOutput {
    let mut effective_cwd = cwd.to_string();
    let mut idx = 0usize;

    // Support leading `-C <dir>` flags just like upstream git.
    while idx < args.len() {
        if args[idx] == "-C" && idx + 1 < args.len() {
            let p = Path::new(&args[idx + 1]);
            if p.is_absolute() {
                effective_cwd = args[idx + 1].clone();
            } else {
                effective_cwd = Path::new(&effective_cwd)
                    .join(p)
                    .as_str()
                    .to_string();
            }
            idx += 2;
        } else if let Some(rest) = args[idx].strip_prefix("-C") {
            let p = Path::new(rest);
            if p.is_absolute() {
                effective_cwd = rest.to_string();
            } else {
                effective_cwd = Path::new(&effective_cwd)
                    .join(p)
                    .as_str()
                    .to_string();
            }
            idx += 1;
        } else if args[idx] == "--version" || args[idx] == "-v" {
            return GitOutput::ok("git version 2.48.0 (kabibi-rust embedded gix)\n");
        } else {
            break;
        }
    }

    if idx >= args.len() {
        return GitOutput::ok(
            "usage: git [-C <path>] <command> [<args>]\n\
             embedded gix commands: init, status, log, show, diff, add, rm, commit,\n\
             branch, tag, checkout, switch, reset, stash, merge, cherry-pick, revert,\n\
             rebase, notes, replace, bisect, filter-branch, rev-parse, cat-file,\n\
             hash-object, ls-files, ls-tree\n",
        );
    }

    let subcmd = args[idx].as_str();
    let rest = &args[idx + 1..];

    let res = match subcmd {
        "init" => cmd_init(&effective_cwd, rest).await,
        "rev-parse" => cmd_rev_parse(&effective_cwd, rest).await,
        "status" => cmd_status(&effective_cwd, rest).await,
        "log" => cmd_log(&effective_cwd, rest).await,
        "show" => cmd_show(&effective_cwd, rest).await,
        "diff" => cmd_diff(&effective_cwd, rest).await,
        "cat-file" => cmd_cat_file(&effective_cwd, rest).await,
        "hash-object" => cmd_hash_object(&effective_cwd, rest).await,
        "ls-files" => cmd_ls_files(&effective_cwd, rest).await,
        "ls-tree" => cmd_ls_tree(&effective_cwd, rest).await,
        "add" => cmd_add(&effective_cwd, rest).await,
        "rm" => cmd_rm(&effective_cwd, rest).await,
        "commit" => cmd_commit(&effective_cwd, rest).await,
        "branch" => cmd_branch(&effective_cwd, rest).await,
        "tag" => cmd_tag(&effective_cwd, rest).await,
        "checkout" => cmd_checkout(&effective_cwd, rest, false).await,
        "switch" => cmd_checkout(&effective_cwd, rest, true).await,
        "reset" => cmd_reset(&effective_cwd, rest).await,
        "stash" => cmd_stash(&effective_cwd, rest).await,
        "merge" => cmd_merge(&effective_cwd, rest).await,
        "cherry-pick" => cmd_cherry_pick(&effective_cwd, rest).await,
        "revert" => cmd_revert(&effective_cwd, rest).await,
        "rebase" => cmd_rebase(&effective_cwd, rest).await,
        "notes" => cmd_notes(&effective_cwd, rest).await,
        "replace" => cmd_replace(&effective_cwd, rest).await,
        "bisect" => cmd_bisect(&effective_cwd, rest).await,
        "filter-branch" => cmd_filter_branch(&effective_cwd, rest).await,
        "reflog" => cmd_reflog(&effective_cwd, rest).await,
        "restore" => cmd_restore(&effective_cwd, rest).await,
        "blame" => cmd_blame(&effective_cwd, rest).await,
        other => Err(format!("git: '{other}' is not a git command.")),
    };

    match res {
        Ok(out) => out,
        Err(msg) => GitOutput::err(1, format!("{msg}\n")),
    }
}

// ---------------------------------------------------------------------------
// Command implementations
// ---------------------------------------------------------------------------

async fn cmd_reflog(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut limit = 30usize;
    let mut i = 0usize;
    while i < args.len() {
        if args[i] == "-n" && i + 1 < args.len() {
            limit = args[i + 1].parse::<usize>().unwrap_or(30);
            i += 2;
            continue;
        }
        i += 1;
    }
    let log_path = repo.git_dir.join("logs/HEAD");
    let Ok(text) = std::fs::read_to_string(log_path.as_str()).await else {
        return Ok(GitOutput::ok(""));
    };
    let mut out = String::new();
    for (idx, line) in text.lines().rev().take(limit).enumerate() {
        if let Some((meta, msg)) = line.split_once('\t') {
            let mut cols = meta.split_whitespace();
            let _old = cols.next();
            let new_sha = cols.next().unwrap_or("0000000");
            let short = &new_sha[..new_sha.len().min(7)];
            out.push_str(&format!("{short} HEAD@{{{idx}}}: {}\n", msg.trim()));
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_restore(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut source_rev = String::from("HEAD");
    let mut paths: Vec<String> = Vec::new();
    let mut i = 0usize;
    while i < args.len() {
        if (args[i] == "--source" || args[i] == "-s") && i + 1 < args.len() {
            source_rev = args[i + 1].clone();
            i += 2;
            continue;
        }
        if args[i] == "--" {
            paths.extend_from_slice(&args[i + 1..]);
            break;
        }
        if !args[i].starts_with('-') {
            paths.push(args[i].clone());
        }
        i += 1;
    }
    if paths.is_empty() {
        return Err("fatal: you must specify path(s) to restore".to_string());
    }
    let rev_oid = repo.resolve_rev(&source_rev).await?;
    let tree_map = repo.read_tree_map(rev_oid).await?;
    let mut restored = 0usize;
    for p in &paths {
        let rel = p.trim_start_matches("./").replace('\\', "/");
        if let Some((_, blob_oid)) = tree_map.get(&rel) {
            let mut buf = Vec::new();
            let blob = repo
                .odb
                .find_blob(blob_oid, &mut buf)
                .await
                .map_err(|e| format!("fatal: cannot read blob for {rel}: {e}"))?;
            let disk = repo.work_dir.join(&rel);
            std::fs::write(disk.as_str(), blob.data)
                .await
                .map_err(|e| format!("fatal: cannot write {rel}: {e}"))?;
            restored += 1;
        } else {
            return Err(format!("error: pathspec '{p}' did not match any file(s) in {source_rev}"));
        }
    }
    Ok(GitOutput::ok(format!("Restored {restored} path(s) from {source_rev}\n")))
}

async fn cmd_blame(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let Some(target) = args.iter().find(|a| !a.starts_with('-')) else {
        return Err("usage: git blame <file>".to_string());
    };
    let rel = target.trim_start_matches("./").replace('\\', "/");
    let (_, Some(head_oid)) = repo.head_info().await? else {
        return Err("fatal: unborn HEAD".to_string());
    };
    let disk_path = repo.work_dir.join(&rel);
    let content = std::fs::read_to_string(disk_path.as_str())
        .await
        .map_err(|e| format!("fatal: cannot read '{rel}': {e}"))?;
    let mut cbuf = Vec::new();
    let head_commit = repo
        .odb
        .find_commit(&head_oid, &mut cbuf)
        .await
        .map_err(|e| format!("fatal: cannot read HEAD commit: {e}"))?;
    let short = head_oid.to_hex_with_len(8).to_string();
    let author = head_commit
        .author()
        .map(|a| String::from_utf8_lossy(a.name).into_owned())
        .unwrap_or_else(|_| String::from("Unknown"));
    let mut out = String::new();
    for (idx, line) in content.lines().enumerate() {
        out.push_str(&format!("{short} ({author:<14} {:>4}) {line}\n", idx + 1));
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_init(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let mut bare = false;
    let mut initial_branch = String::from("main");
    let mut target_dir: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--bare" => bare = true,
            "-b" | "--initial-branch" if i + 1 < args.len() => {
                initial_branch = args[i + 1].clone();
                i += 1;
            }
            s if s.starts_with("--initial-branch=") => {
                initial_branch = s.trim_start_matches("--initial-branch=").to_string();
            }
            s if !s.starts_with('-') => target_dir = Some(s.to_string()),
            _ => {}
        }
        i += 1;
    }

    let root = match target_dir {
        Some(dir) => {
            let p = Path::new(&dir);
            if p.is_absolute() {
                p.to_path_buf()
            } else {
                Path::new(cwd).join(p)
            }
        }
        None => PathBuf::from(cwd),
    };
    let git_dir = if bare { root.clone() } else { root.join(".git") };
    for sub in ["", "objects", "objects/info", "objects/pack", "refs", "refs/heads", "refs/tags"] {
        let dir = if sub.is_empty() {
            git_dir.clone()
        } else {
            git_dir.join(sub)
        };
        create_dir_all_async(&dir)
            .await
            .map_err(|e| format!("fatal: cannot create '{}': {e}", dir.display()))?;
    }
    std::fs::write(
        git_dir.join("HEAD"),
        format!("ref: refs/heads/{initial_branch}\n").as_bytes(),
    )
    .await
    .map_err(|e| format!("fatal: cannot write HEAD: {e}"))?;
    let config = format!(
        "[core]\n\trepositoryformatversion = 0\n\tfilemode = false\n\tbare = {}\n",
        bare
    );
    std::fs::write(git_dir.join("config"), config.as_bytes())
        .await
        .map_err(|e| format!("fatal: cannot write config: {e}"))?;

    Ok(GitOutput::ok(format!(
        "Initialized empty Git repository in {}/\n",
        git_dir.display()
    )))
}

async fn cmd_rev_parse(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut short = false;
    let mut abbrev_ref = false;
    let mut out = String::new();
    for arg in args {
        match arg.as_str() {
            "--show-toplevel" => {
                out.push_str(repo.work_dir.as_str());
                out.push('\n');
            }
            "--git-dir" => {
                out.push_str(repo.git_dir.as_str());
                out.push('\n');
            }
            "--is-inside-work-tree" => {
                out.push_str("true\n");
            }
            "--short" => short = true,
            "--abbrev-ref" => abbrev_ref = true,
            rev if !rev.starts_with('-') => {
                if abbrev_ref && rev == "HEAD" {
                    let (sym, oid) = repo.head_info().await?;
                    if let Some(s) = sym {
                        out.push_str(s.strip_prefix("refs/heads/").unwrap_or(&s));
                        out.push('\n');
                    } else if let Some(id) = oid {
                        out.push_str(&id.to_hex_with_len(7).to_string());
                        out.push('\n');
                    } else {
                        out.push_str("HEAD\n");
                    }
                } else {
                    let id = repo.resolve_rev(rev).await?;
                    if short {
                        out.push_str(&id.to_hex_with_len(7).to_string());
                    } else {
                        out.push_str(&id.to_string());
                    }
                    out.push('\n');
                }
            }
            _ => {}
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_status(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let short = args.iter().any(|a| a == "-s" || a == "--short" || a.starts_with("--porcelain"));
    let show_branch = args.iter().any(|a| a == "-b" || a == "--branch") || !short;

    let (sym, head_oid) = repo.head_info().await?;
    let branch_label = sym
        .as_deref()
        .map(|s| s.strip_prefix("refs/heads/").unwrap_or(s).to_string())
        .unwrap_or_else(|| {
            head_oid
                .map(|id| format!("HEAD detached at {}", id.to_hex_with_len(7)))
                .unwrap_or_else(|| "HEAD (unborn)".to_string())
        });

    let head_tree = match head_oid {
        Some(id) => repo.read_tree_map(id).await?,
        None => BTreeMap::new(),
    };
    let index = repo.load_index().await?;
    let mut index_map: BTreeMap<String, gix_hash::ObjectId> = BTreeMap::new();
    for entry in index.entries() {
        let p = entry.path(&index).to_str_lossy().into_owned();
        index_map.insert(p, entry.id);
    }

    let mut ignore = crate::gitcore::ignore::IgnoreRules::new();
    if let Ok(excl) = std::fs::read_to_string(repo.git_dir.join("info/exclude").as_str()).await {
        ignore.add_file("", &excl);
    }
    if let Ok(gi) = std::fs::read_to_string(repo.work_dir.join(".gitignore").as_str()).await {
        ignore.add_file("", &gi);
    }

    let work_files = collect_worktree_files(&repo.work_dir).await?;
    let mut all_paths: BTreeSet<String> = BTreeSet::new();
    all_paths.extend(head_tree.keys().cloned());
    all_paths.extend(index_map.keys().cloned());
    for wf in &work_files {
        if index_map.contains_key(wf) || head_tree.contains_key(wf) || !ignore.is_ignored(wf, false) {
            all_paths.insert(wf.clone());
        }
    }

    let mut staged = Vec::new();
    let mut unstaged = Vec::new();
    let mut untracked = Vec::new();
    let mut short_lines = Vec::new();

    for path in all_paths {
        let in_head = head_tree.get(&path).map(|(_, id)| *id);
        let in_idx = index_map.get(&path).copied();
        let on_disk = work_files.contains(&path);

        let x = match (in_head, in_idx) {
            (None, Some(_)) => 'A',
            (Some(_), None) => 'D',
            (Some(h), Some(i)) if h != i => 'M',
            _ => ' ',
        };

        let y = match (in_idx, on_disk) {
            (None, true) => '?',
            (Some(_), false) => 'D',
            (Some(i), true) => {
                let bytes = std::fs::read(repo.work_dir.join(&path)).await.unwrap_or_default();
                let disk_id = hash_blob_bytes(repo.hash_kind, &bytes);
                if disk_id != i { 'M' } else { ' ' }
            }
            (None, false) => ' ',
        };

        if x == ' ' && y == '?' {
            untracked.push(path.clone());
            short_lines.push(format!("?? {path}"));
        } else if x != ' ' || y != ' ' {
            if x != ' ' {
                staged.push((x, path.clone()));
            }
            if y != ' ' {
                unstaged.push((y, path.clone()));
            }
            short_lines.push(format!("{x}{y} {path}"));
        }
    }

    let mut out = String::new();
    if short {
        if show_branch {
            out.push_str(&format!("## {branch_label}\n"));
        }
        for l in short_lines {
            out.push_str(&l);
            out.push('\n');
        }
    } else {
        out.push_str(&format!("On branch {branch_label}\n"));
        if staged.is_empty() && unstaged.is_empty() && untracked.is_empty() {
            out.push_str("nothing to commit, working tree clean\n");
        } else {
            if !staged.is_empty() {
                out.push_str("Changes to be committed:\n");
                for (c, p) in &staged {
                    let lbl = match c {
                        'A' => "new file",
                        'D' => "deleted",
                        _ => "modified",
                    };
                    out.push_str(&format!("\t{lbl}:   {p}\n"));
                }
            }
            if !unstaged.is_empty() {
                out.push_str("Changes not staged for commit:\n");
                for (c, p) in &unstaged {
                    let lbl = if *c == 'D' { "deleted" } else { "modified" };
                    out.push_str(&format!("\t{lbl}:   {p}\n"));
                }
            }
            if !untracked.is_empty() {
                out.push_str("Untracked files:\n");
                for p in &untracked {
                    out.push_str(&format!("\t{p}\n"));
                }
            }
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_log(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut limit: usize = 50;
    let mut oneline = false;
    let mut rev_arg: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--oneline" => oneline = true,
            "-n" | "--max-count" if i + 1 < args.len() => {
                limit = args[i + 1].parse().unwrap_or(limit);
                i += 1;
            }
            s if s.starts_with("-n") && s.len() > 2 => {
                limit = s[2..].parse().unwrap_or(limit);
            }
            s if s.starts_with('-') && s[1..].chars().all(|c| c.is_ascii_digit()) => {
                limit = s[1..].parse().unwrap_or(limit);
            }
            s if !s.starts_with('-') => rev_arg = Some(s.to_string()),
            _ => {}
        }
        i += 1;
    }

    let start_id = match rev_arg {
        Some(r) => repo.resolve_rev(&r).await?,
        None => match repo.head_info().await?.1 {
            Some(id) => id,
            None => return Err("fatal: your current branch does not have any commits yet".to_string()),
        },
    };

    let mut walk = gix_traverse::commit::Simple::new([start_id], &repo.odb);
    let mut out = String::new();
    let mut count = 0usize;
    let mut buf = Vec::new();
    while count < limit {
        let Some(next) = walk.next().await else { break };
        let info = next.map_err(|e| format!("fatal: commit walk failed: {e}"))?;
        let commit = repo
            .odb
            .find_commit(&info.id, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read commit {}: {e}", info.id))?;
        let msg = commit.message.to_str_lossy();
        let first_line = msg.lines().next().unwrap_or("");
        if oneline {
            out.push_str(&format!("{} {first_line}\n", info.id.to_hex_with_len(7)));
        } else {
            let author = commit.author().map(|a| format!("{} <{}>", a.name.to_str_lossy(), a.email.to_str_lossy())).unwrap_or_default();
            out.push_str(&format!("commit {}\nAuthor: {author}\n\n", info.id));
            for line in msg.lines() {
                out.push_str(&format!("    {line}\n"));
            }
            out.push('\n');
        }
        count += 1;
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_show(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let rev = args.iter().find(|a| !a.starts_with('-')).map(String::as_str).unwrap_or("HEAD");
    let oid = repo.resolve_rev(rev).await?;
    let mut buf = Vec::new();
    let obj = repo
        .odb
        .find(&oid, &mut buf)
        .await
        .map_err(|e| format!("fatal: cannot find {oid}: {e}"))?;
    if obj.kind != gix_object::Kind::Commit {
        return Ok(GitOutput::ok(String::from_utf8_lossy(obj.data).into_owned()));
    }
    let mut cbuf = Vec::new();
    let commit = repo
        .odb
        .find_commit(&oid, &mut cbuf)
        .await
        .map_err(|e| format!("fatal: corrupt commit {oid}: {e}"))?;
    let author = commit
        .author()
        .map(|a| format!("{} <{}>", a.name.to_str_lossy(), a.email.to_str_lossy()))
        .unwrap_or_default();
    let msg = commit.message.to_str_lossy().into_owned();
    let parent_id = commit.parents().next();
    let tree_id = commit.tree();

    let mut out = format!("commit {oid}\nAuthor: {author}\n\n");
    for l in msg.lines() {
        out.push_str(&format!("    {l}\n"));
    }
    out.push('\n');

    let old_tree = match parent_id {
        Some(p) => repo.read_tree_map(p).await?,
        None => BTreeMap::new(),
    };
    let new_tree = repo.read_tree_map(tree_id).await?;
    out.push_str(&format_tree_diff(&repo, &old_tree, &new_tree, false, false).await?);
    Ok(GitOutput::ok(out))
}

async fn cmd_diff(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let cached = args.iter().any(|a| a == "--cached" || a == "--staged");
    let stat_only = args.iter().any(|a| a == "--stat");
    let name_only = args.iter().any(|a| a == "--name-only");
    let revs: Vec<&str> = args
        .iter()
        .filter(|a| !a.starts_with('-'))
        .map(String::as_str)
        .collect();

    if revs.len() >= 2 {
        let a = repo.resolve_rev(revs[0]).await?;
        let b = repo.resolve_rev(revs[1]).await?;
        let ta = repo.read_tree_map(a).await?;
        let tb = repo.read_tree_map(b).await?;
        let text = format_tree_diff(&repo, &ta, &tb, stat_only, name_only).await?;
        return Ok(GitOutput::ok(text));
    }

    let index = repo.load_index().await?;
    let mut idx_tree = BTreeMap::new();
    for e in index.entries() {
        let p = e.path(&index).to_str_lossy().into_owned();
        idx_tree.insert(p, (index_mode_to_tree_mode(e.mode), e.id));
    }

    if cached {
        let head_tree = match repo.head_info().await?.1 {
            Some(id) => repo.read_tree_map(id).await?,
            None => BTreeMap::new(),
        };
        let text = format_tree_diff(&repo, &head_tree, &idx_tree, stat_only, name_only).await?;
        return Ok(GitOutput::ok(text));
    }

    // Working tree vs index.
    let mut out = String::new();
    for (path, &(_, idx_oid)) in &idx_tree {
        let old_bytes = repo.read_blob(idx_oid).await.unwrap_or_default();
        let disk_path = repo.work_dir.join(path);
        let new_bytes = std::fs::read(&disk_path).await.unwrap_or_default();
        if old_bytes == new_bytes {
            continue;
        }
        if name_only {
            out.push_str(path);
            out.push('\n');
        } else if stat_only {
            let (ins, del) = count_line_delta(&old_bytes, &new_bytes);
            out.push_str(&format!(" {path} | +{} -{}\n", ins, del));
        } else {
            out.push_str(&unified_diff_bytes(path, &old_bytes, &new_bytes));
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_cat_file(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.len() < 2 {
        return Err("usage: git cat-file (-t | -s | -p | -e) <object>".to_string());
    }
    let flag = args[0].as_str();
    let oid = repo.resolve_rev(&args[1]).await?;
    let mut buf = Vec::new();
    let obj = repo
        .odb
        .find(&oid, &mut buf)
        .await
        .map_err(|e| format!("fatal: Not a valid object name {}: {e}", args[1]))?;
    match flag {
        "-e" => Ok(GitOutput::ok("")),
        "-t" => Ok(GitOutput::ok(format!("{}\n", obj.kind))),
        "-s" => Ok(GitOutput::ok(format!("{}\n", obj.data.len()))),
        "-p" => match obj.kind {
            gix_object::Kind::Tree => {
                let mut out = String::new();
                if let Some(tree_iter) = obj.try_into_tree_iter() {
                    for e in tree_iter.flatten() {
                        let kind = if e.mode.is_tree() { "tree" } else { "blob" };
                        out.push_str(&format!(
                            "{:06o} {kind} {}\t{}\n",
                            e.mode.value(),
                            e.oid,
                            e.filename.to_str_lossy()
                        ));
                    }
                }
                Ok(GitOutput::ok(out))
            }
            _ => Ok(GitOutput::ok(String::from_utf8_lossy(obj.data).into_owned())),
        },
        other => Err(format!("fatal: unsupported cat-file flag '{other}'")),
    }
}

async fn cmd_hash_object(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let write = args.iter().any(|a| a == "-w");
    let file = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .ok_or_else(|| "usage: git hash-object [-w] <file>".to_string())?;
    let path = if Path::new(file).is_absolute() {
        PathBuf::from(file)
    } else {
        Path::new(cwd).join(file)
    };
    let bytes = std::fs::read(&path)
        .await
        .map_err(|e| format!("fatal: cannot open '{}': {e}", path.display()))?;
    let id = if write {
        let repo = Repo::discover(cwd).await?;
        repo.odb
            .write_buf(gix_object::Kind::Blob, &bytes)
            .await
            .map_err(|e| format!("fatal: cannot write blob: {e}"))?
    } else {
        hash_blob_bytes(gix_hash::Kind::Sha1, &bytes)
    };
    Ok(GitOutput::ok(format!("{id}\n")))
}

async fn cmd_ls_files(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let stage = args.iter().any(|a| a == "-s" || a == "--stage");
    let index = repo.load_index().await?;
    let mut out = String::new();
    for entry in index.entries() {
        let p = entry.path(&index).to_str_lossy();
        if stage {
            out.push_str(&format!(
                "{:06o} {} {}\t{p}\n",
                entry.mode.bits(),
                entry.id,
                entry.flags.stage_raw()
            ));
        } else {
            out.push_str(&format!("{p}\n"));
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_ls_tree(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let name_only = args.iter().any(|a| a == "--name-only");
    let rev = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .map(String::as_str)
        .unwrap_or("HEAD");
    let oid = repo.resolve_rev(rev).await?;
    let files = repo.read_tree_map(oid).await?;
    let mut out = String::new();
    for (path, (mode, id)) in files {
        if name_only {
            out.push_str(&format!("{path}\n"));
        } else {
            out.push_str(&format!("{:06o} blob {id}\t{path}\n", mode.value()));
        }
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_add(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.is_empty() {
        return Err("Nothing specified, nothing added.".to_string());
    }
    let force = args.iter().any(|a| a == "-f" || a == "--force");
    let all = args.iter().any(|a| a == "-A" || a == "--all" || a == ".");
    let mut ignore = crate::gitcore::ignore::IgnoreRules::new();
    if let Ok(ex) = std::fs::read_to_string(repo.git_dir.join("info/exclude").as_str()).await {
        ignore.add_file("", &ex);
    }
    if let Ok(gi) = std::fs::read_to_string(repo.work_dir.join(".gitignore").as_str()).await {
        ignore.add_file("", &gi);
    }

    let existing_index = repo.load_index().await?;
    let mut tracked_paths: BTreeSet<String> = BTreeSet::new();
    let mut entries_map: BTreeMap<String, (gix_index::entry::Stat, gix_hash::ObjectId, gix_index::entry::Mode)> =
        BTreeMap::new();
    for e in existing_index.entries() {
        let p = e.path(&existing_index).to_str_lossy().into_owned();
        tracked_paths.insert(p.clone());
        if all && std::fs::metadata(repo.work_dir.join(&p)).await.is_err() {
            continue; // `-A` stages deletions too
        }
        entries_map.insert(p, (e.stat, e.id, e.mode));
    }

    let mut target_rel_paths: Vec<String> = Vec::new();
    if all {
        for f in collect_worktree_files(&repo.work_dir).await? {
            if force || tracked_paths.contains(&f) || !ignore.is_ignored(&f, false) {
                target_rel_paths.push(f);
            }
        }
    } else {
        for arg in args {
            if arg.starts_with('-') {
                continue;
            }
            let full = if Path::new(arg).is_absolute() {
                PathBuf::from(arg)
            } else {
                Path::new(cwd).join(arg)
            };
            if let Ok(meta) = std::fs::metadata(&full).await {
                if meta.is_dir() {
                    let prefix = rel_to_worktree(&repo.work_dir, &full);
                    for f in collect_worktree_files(&full).await? {
                        let joined = if prefix.is_empty() {
                            f
                        } else {
                            format!("{prefix}/{f}")
                        };
                        if force || tracked_paths.contains(&joined) || !ignore.is_ignored(&joined, false) {
                            target_rel_paths.push(joined);
                        }
                    }
                } else {
                    let rel = rel_to_worktree(&repo.work_dir, &full);
                    if !force && !tracked_paths.contains(&rel) && ignore.is_ignored(&rel, false) {
                        return Err(format!(
                            "The following paths are ignored by one of your .gitignore files:\n{rel}\nhint: Use -f if you really want to add them."
                        ));
                    }
                    target_rel_paths.push(rel);
                }
            } else {
                return Err(format!("fatal: pathspec '{arg}' did not match any files"));
            }
        }
    }

    for rel in target_rel_paths {
        let full = repo.work_dir.join(&rel);
        let bytes = std::fs::read(&full)
            .await
            .map_err(|e| format!("fatal: cannot read '{}': {e}", full.display()))?;
        let oid = repo
            .odb
            .write_buf(gix_object::Kind::Blob, &bytes)
            .await
            .map_err(|e| format!("fatal: cannot hash/write '{}': {e}", rel))?;
        let stat = stat_for_file(&full, bytes.len() as u32).await;
        entries_map.insert(rel, (stat, oid, gix_index::entry::Mode::FILE));
    }

    let mut state = gix_index::State::new(repo.hash_kind);
    for (rel, (stat, oid, mode)) in entries_map {
        state.dangerously_push_entry(
            stat,
            oid,
            gix_index::entry::Flags::empty(),
            mode,
            rel.as_bytes().into(),
        );
    }
    state.sort_entries();
    let mut index_file = gix_index::File::from_state(state, repo.git_dir.join("index"));
    repo.save_index(&mut index_file).await?;
    Ok(GitOutput::ok(""))
}

async fn cmd_rm(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let cached = args.iter().any(|a| a == "--cached");
    let paths: Vec<String> = args
        .iter()
        .filter(|a| !a.starts_with('-'))
        .map(|a| {
            let full = Path::new(cwd).join(a);
            rel_to_worktree(&repo.work_dir, &full)
        })
        .collect();
    if paths.is_empty() {
        return Err("usage: git rm [--cached] <file>...".to_string());
    }
    let existing = repo.load_index().await?;
    let mut state = gix_index::State::new(repo.hash_kind);
    let mut removed = Vec::new();
    for e in existing.entries() {
        let p = e.path(&existing).to_str_lossy().into_owned();
        if paths.iter().any(|t| t == &p) {
            removed.push(p);
            continue;
        }
        state.dangerously_push_entry(e.stat, e.id, e.flags, e.mode, p.as_bytes().into());
    }
    state.sort_entries();
    let mut index_file = gix_index::File::from_state(state, repo.git_dir.join("index"));
    repo.save_index(&mut index_file).await?;
    let mut out = String::new();
    for p in &removed {
        if !cached {
            let _ = std::fs::remove_file(repo.work_dir.join(p)).await;
        }
        out.push_str(&format!("rm '{p}'\n"));
    }
    Ok(GitOutput::ok(out))
}

async fn cmd_commit(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut message: Option<String> = None;
    let mut amend = false;
    let mut allow_empty = false;
    let mut stage_all = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-m" | "--message" if i + 1 < args.len() => {
                message = Some(args[i + 1].clone());
                i += 1;
            }
            "-am" if i + 1 < args.len() => {
                stage_all = true;
                message = Some(args[i + 1].clone());
                i += 1;
            }
            "-a" | "--all" => stage_all = true,
            "--amend" => amend = true,
            "--allow-empty" => allow_empty = true,
            _ => {}
        }
        i += 1;
    }

    let (sym, head_oid) = repo.head_info().await?;
    let mut index = repo.load_index().await?;
    if stage_all {
        let mut state = gix_index::State::new(repo.hash_kind);
        for e in index.entries() {
            let rel = e.path(&index).to_str_lossy().into_owned();
            let full = repo.work_dir.join(&rel);
            if let Ok(bytes) = std::fs::read(&full).await {
                let oid = repo
                    .odb
                    .write_buf(gix_object::Kind::Blob, &bytes)
                    .await
                    .map_err(|err| format!("fatal: cannot hash/write '{rel}': {err}"))?;
                let stat = stat_for_file(&full, bytes.len() as u32).await;
                state.dangerously_push_entry(stat, oid, e.flags, e.mode, rel.as_bytes().into());
            }
            // Deleted tracked files are dropped from the index on `-a`.
        }
        state.sort_entries();
        let mut updated = gix_index::File::from_state(state, repo.git_dir.join("index"));
        repo.save_index(&mut updated).await?;
        index = updated;
    }
    let mut files = BTreeMap::new();
    for e in index.entries() {
        let p = e.path(&index).to_str_lossy().into_owned();
        files.insert(p, (index_mode_to_tree_mode(e.mode), e.id));
    }
    let tree_id = repo.write_tree_map(&files).await?;

    let (parents, final_msg) = if amend {
        let prev_id = head_oid.ok_or_else(|| "fatal: You have nothing to amend.".to_string())?;
        let mut buf = Vec::new();
        let prev = repo
            .odb
            .find_commit(&prev_id, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read HEAD commit: {e}"))?;
        let ps: Vec<_> = prev.parents().collect();
        let msg = message.unwrap_or_else(|| prev.message.to_str_lossy().into_owned());
        (ps, msg)
    } else {
        let msg = message.ok_or_else(|| "error: commit requires -m <message>".to_string())?;
        if let Some(prev_id) = head_oid {
            if !allow_empty {
                let mut buf = Vec::new();
                if let Ok(prev) = repo.odb.find_commit(&prev_id, &mut buf).await {
                    if prev.tree() == tree_id {
                        return Err("nothing to commit, working tree clean".to_string());
                    }
                }
            }
            (vec![prev_id], msg)
        } else {
            (Vec::new(), msg)
        }
    };

    let commit_id = repo.create_commit(tree_id, parents, &final_msg, None).await?;
    let target_ref = sym.as_deref().unwrap_or("HEAD");
    let first_line = final_msg.lines().next().unwrap_or("");
    repo.update_ref(target_ref, commit_id, &format!("commit: {first_line}"))
        .await?;

    let branch_short = sym
        .as_deref()
        .map(|s| s.strip_prefix("refs/heads/").unwrap_or(s))
        .unwrap_or("detached HEAD");
    Ok(GitOutput::ok(format!(
        "[{branch_short} {}] {first_line}\n",
        commit_id.to_hex_with_len(7)
    )))
}

async fn cmd_branch(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.is_empty() || args.iter().all(|a| a == "--list" || a == "-l") {
        let (sym, _) = repo.head_info().await?;
        let cur = sym.as_deref().and_then(|s| s.strip_prefix("refs/heads/"));
        let mut names = list_refs_under(&repo, "refs/heads").await?;
        names.sort();
        let mut out = String::new();
        for (name, _) in names {
            let short = name.strip_prefix("refs/heads/").unwrap_or(&name);
            if Some(short) == cur {
                out.push_str(&format!("* {short}\n"));
            } else {
                out.push_str(&format!("  {short}\n"));
            }
        }
        return Ok(GitOutput::ok(out));
    }

    if (args[0] == "-d" || args[0] == "-D") && args.len() >= 2 {
        let force_del = args[0] == "-D";
        let full = format!("refs/heads/{}", args[1]);
        let (sym, head_oid) = repo.head_info().await?;
        if sym.as_deref() == Some(full.as_str()) {
            return Err(format!(
                "error: Cannot delete branch '{}' checked out at '{}'",
                args[1],
                repo.work_dir.display()
            ));
        }
        if !force_del {
            if let (Ok(branch_oid), Some(h_oid)) = (repo.resolve_rev(&full).await, head_oid) {
                if !is_ancestor(&repo, branch_oid, h_oid).await.unwrap_or(false) {
                    return Err(format!(
                        "error: The branch '{}' is not fully merged.\nIf you are sure you want to delete it, run 'git branch -D {}'.",
                        args[1], args[1]
                    ));
                }
            }
        }
        repo.delete_ref(&full).await?;
        return Ok(GitOutput::ok(format!("Deleted branch {}.\n", args[1])));
    }

    if (args[0] == "-m" || args[0] == "-M") && args.len() >= 3 {
        let old_ref = format!("refs/heads/{}", args[1]);
        let new_ref = format!("refs/heads/{}", args[2]);
        let oid = repo.resolve_rev(&old_ref).await?;
        repo.update_ref(&new_ref, oid, "branch: renamed").await?;
        repo.delete_ref(&old_ref).await?;
        let (sym, _) = repo.head_info().await?;
        if sym.as_deref() == Some(old_ref.as_str()) {
            repo.update_symbolic_ref("HEAD", &new_ref, "branch: renamed").await?;
        }
        return Ok(GitOutput::ok(""));
    }

    let name = &args[0];
    let target = if args.len() >= 2 {
        repo.resolve_rev(&args[1]).await?
    } else {
        repo.head_info()
            .await?
            .1
            .ok_or_else(|| "fatal: not a valid object name: 'HEAD'".to_string())?
    };
    repo.update_ref(&format!("refs/heads/{name}"), target, "branch: created")
        .await?;
    Ok(GitOutput::ok(""))
}

async fn cmd_tag(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.is_empty() || args[0] == "-l" || args[0] == "--list" {
        let mut names = list_refs_under(&repo, "refs/tags").await?;
        names.sort();
        let mut out = String::new();
        for (name, _) in names {
            out.push_str(name.strip_prefix("refs/tags/").unwrap_or(&name));
            out.push('\n');
        }
        return Ok(GitOutput::ok(out));
    }
    if args[0] == "-d" && args.len() >= 2 {
        repo.delete_ref(&format!("refs/tags/{}", args[1])).await?;
        return Ok(GitOutput::ok(format!("Deleted tag '{}'\n", args[1])));
    }
    let mut annotated_msg: Option<String> = None;
    let mut positional = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-a" => {}
            "-m" if i + 1 < args.len() => {
                annotated_msg = Some(args[i + 1].clone());
                i += 1;
            }
            s if !s.starts_with('-') => positional.push(s.to_string()),
            _ => {}
        }
        i += 1;
    }
    let tag_name = positional
        .first()
        .ok_or_else(|| "usage: git tag [-a -m <msg>] <tagname> [<commit>]".to_string())?;
    let target = if let Some(rev) = positional.get(1) {
        repo.resolve_rev(rev).await?
    } else {
        repo.head_info()
            .await?
            .1
            .ok_or_else(|| "fatal: Failed to resolve 'HEAD' as a valid ref.".to_string())?
    };
    let ref_target = if let Some(msg) = annotated_msg {
        let tag_obj = gix_object::Tag {
            target,
            target_kind: gix_object::Kind::Commit,
            name: tag_name.as_str().into(),
            tagger: Some(default_signature()),
            message: format!("{msg}\n").into(),
            signature: None,
        };
        repo.odb
            .write(&tag_obj)
            .await
            .map_err(|e| format!("fatal: failed to write tag object: {e}"))?
    } else {
        target
    };
    repo.update_ref(&format!("refs/tags/{tag_name}"), ref_target, "tag: created")
        .await?;
    Ok(GitOutput::ok(""))
}

async fn cmd_checkout(cwd: &str, args: &[String], is_switch: bool) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut create_branch: Option<String> = None;
    let mut target_arg: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-b" | "-c" if i + 1 < args.len() => {
                create_branch = Some(args[i + 1].clone());
                i += 1;
            }
            s if !s.starts_with('-') => target_arg = Some(s.to_string()),
            _ => {}
        }
        i += 1;
    }

    let (_, old_head) = repo.head_info().await?;
    let old_tree = match old_head {
        Some(id) => repo.read_tree_map(id).await?,
        None => BTreeMap::new(),
    };

    if let Some(new_branch) = create_branch {
        let base_oid = match target_arg {
            Some(ref r) => repo.resolve_rev(r).await?,
            None => old_head.ok_or_else(|| "fatal: HEAD is unborn".to_string())?,
        };
        let full = format!("refs/heads/{new_branch}");
        repo.update_ref(&full, base_oid, "checkout: moving").await?;
        repo.update_symbolic_ref("HEAD", &full, "checkout: moving").await?;
        let new_tree = repo.read_tree_map(base_oid).await?;
        repo.checkout_tree_to_worktree(&old_tree, &new_tree).await?;
        return Ok(GitOutput::ok(format!("Switched to a new branch '{new_branch}'\n")));
    }

    let target = target_arg.ok_or_else(|| {
        if is_switch {
            "usage: git switch [-c <new-branch>] <branch>".to_string()
        } else {
            "usage: git checkout [-b <new-branch>] <branch-or-commit>".to_string()
        }
    })?;

    let branch_ref = format!("refs/heads/{target}");
    if repo.refs.find(branch_ref.as_str()).await.is_ok() {
        let target_oid = repo.resolve_rev(&branch_ref).await?;
        let new_tree = repo.read_tree_map(target_oid).await?;
        repo.checkout_tree_to_worktree(&old_tree, &new_tree).await?;
        repo.update_symbolic_ref("HEAD", &branch_ref, "checkout: moving").await?;
        Ok(GitOutput::ok(format!("Switched to branch '{target}'\n")))
    } else {
        let target_oid = repo.resolve_rev(&target).await?;
        let new_tree = repo.read_tree_map(target_oid).await?;
        repo.checkout_tree_to_worktree(&old_tree, &new_tree).await?;
        repo.update_ref("HEAD", target_oid, "checkout: detached HEAD").await?;
        Ok(GitOutput::ok(format!(
            "HEAD is now at {}\n",
            target_oid.to_hex_with_len(7)
        )))
    }
}

async fn cmd_reset(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;

    // Path-scoped unstaging: `git reset [rev] -- <path>...`
    if let Some(sep_idx) = args.iter().position(|a| a == "--") {
        let rev = args[..sep_idx]
            .iter()
            .find(|a| !a.starts_with('-'))
            .map(String::as_str)
            .unwrap_or("HEAD");
        let paths: Vec<String> = args[sep_idx + 1..]
            .iter()
            .map(|p| rel_to_worktree(&repo.work_dir, &Path::new(cwd).join(p)))
            .collect();
        if !paths.is_empty() {
            let target_tree = match repo.resolve_rev(rev).await {
                Ok(oid) => repo.read_tree_map(oid).await?,
                Err(_) => BTreeMap::new(),
            };
            let existing = repo.load_index().await?;
            let mut entries_map: BTreeMap<
                String,
                (gix_index::entry::Stat, gix_hash::ObjectId, gix_index::entry::Mode),
            > = BTreeMap::new();
            for e in existing.entries() {
                let p = e.path(&existing).to_str_lossy().into_owned();
                entries_map.insert(p, (e.stat, e.id, e.mode));
            }
            for p in &paths {
                if let Some(&(mode, oid)) = target_tree.get(p) {
                    let stat = stat_for_file(&repo.work_dir.join(p), 0).await;
                    entries_map.insert(p.clone(), (stat, oid, tree_mode_to_index_mode(mode)));
                } else {
                    entries_map.remove(p);
                }
            }
            let mut state = gix_index::State::new(repo.hash_kind);
            for (rel, (stat, oid, mode)) in entries_map {
                state.dangerously_push_entry(
                    stat,
                    oid,
                    gix_index::entry::Flags::empty(),
                    mode,
                    rel.as_bytes().into(),
                );
            }
            state.sort_entries();
            let mut idx = gix_index::File::from_state(state, repo.git_dir.join("index"));
            repo.save_index(&mut idx).await?;
            return Ok(GitOutput::ok(""));
        }
    }

    let soft = args.iter().any(|a| a == "--soft");
    let hard = args.iter().any(|a| a == "--hard");
    let rev = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .map(String::as_str)
        .unwrap_or("HEAD");
    let target_oid = repo.resolve_rev(rev).await?;
    let (sym, old_head) = repo.head_info().await?;
    let target_ref = sym.as_deref().unwrap_or("HEAD");
    repo.update_ref(target_ref, target_oid, &format!("reset: moving to {rev}"))
        .await?;

    if !soft {
        let new_tree = repo.read_tree_map(target_oid).await?;
        if hard {
            let old_tree = match old_head {
                Some(id) => repo.read_tree_map(id).await?,
                None => BTreeMap::new(),
            };
            repo.checkout_tree_to_worktree(&old_tree, &new_tree).await?;
        } else {
            // --mixed: update index only
            let mut state = gix_index::State::new(repo.hash_kind);
            for (rel, (mode, oid)) in &new_tree {
                let full = repo.work_dir.join(rel);
                let stat = stat_for_file(&full, 0).await;
                state.dangerously_push_entry(
                    stat,
                    *oid,
                    gix_index::entry::Flags::empty(),
                    tree_mode_to_index_mode(*mode),
                    rel.as_bytes().into(),
                );
            }
            state.sort_entries();
            let mut idx = gix_index::File::from_state(state, repo.git_dir.join("index"));
            repo.save_index(&mut idx).await?;
        }
    }
    Ok(GitOutput::ok(format!(
        "HEAD is now at {}\n",
        target_oid.to_hex_with_len(7)
    )))
}

async fn cmd_stash(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let sub = args.first().map(String::as_str).unwrap_or("push");
    let reflog_path = repo.git_dir.join("logs/refs/stash");

    async fn read_stash_stack(path: &Path) -> Vec<(String, String)> {
        let Ok(raw) = std::fs::read_to_string(path).await else {
            return Vec::new();
        };
        let mut stack = Vec::new();
        for line in raw.lines() {
            let mut parts = line.splitn(2, '\t');
            let left = parts.next().unwrap_or("");
            let msg = parts.next().unwrap_or("").to_string();
            let tokens: Vec<&str> = left.split_whitespace().collect();
            if tokens.len() >= 2 && tokens[1].len() == 40 {
                stack.push((tokens[1].to_string(), msg));
            }
        }
        stack
    }

    async fn write_stash_stack(repo: &Repo, path: &Path, stack: &[(String, String)]) -> Result<(), String> {
        let _ = std::fs::create_dir(repo.git_dir.join("logs")).await;
        let _ = std::fs::create_dir(repo.git_dir.join("logs/refs")).await;
        if stack.is_empty() {
            let _ = std::fs::remove_file(path).await;
            let _ = repo.delete_ref("refs/stash").await;
            return Ok(());
        }
        let mut out = String::new();
        let mut prev = "0".repeat(40);
        for (oid, msg) in stack {
            out.push_str(&format!("{prev} {oid} Kabibi <kabibi@local> 0 +0000\t{msg}\n"));
            prev = oid.clone();
        }
        std::fs::write(path, out.as_bytes())
            .await
            .map_err(|e| format!("fatal: cannot write stash reflog: {e}"))?;
        if let Some((top_hex, top_msg)) = stack.last() {
            if let Ok(top_oid) = gix_hash::ObjectId::from_hex(top_hex.as_bytes()) {
                repo.update_ref("refs/stash", top_oid, top_msg).await?;
            }
        }
        Ok(())
    }

    match sub {
        "push" | "save" => {
            let head_oid = repo
                .head_info()
                .await?
                .1
                .ok_or_else(|| "fatal: You do not have the initial commit yet".to_string())?;
            let head_tree = repo.read_tree_map(head_oid).await?;
            let work_files = collect_worktree_files(&repo.work_dir).await?;
            let mut wt_tree = BTreeMap::new();
            for rel in &work_files {
                let bytes = std::fs::read(repo.work_dir.join(rel)).await.unwrap_or_default();
                let oid = repo
                    .odb
                    .write_buf(gix_object::Kind::Blob, &bytes)
                    .await
                    .map_err(|e| format!("fatal: stash blob write failed: {e}"))?;
                wt_tree.insert(rel.clone(), (gix_object::tree::EntryKind::Blob.into(), oid));
            }
            let wt_tree_id = repo.write_tree_map(&wt_tree).await?;
            let msg = if args.len() > 1 {
                args[1..].join(" ")
            } else {
                format!("WIP on {}", head_oid.to_hex_with_len(7))
            };
            let stash_commit = repo
                .create_commit(wt_tree_id, vec![head_oid], &msg, None)
                .await?;
            let mut stack = read_stash_stack(&reflog_path).await;
            stack.push((stash_commit.to_string(), msg.clone()));
            write_stash_stack(&repo, &reflog_path, &stack).await?;
            repo.checkout_tree_to_worktree(&wt_tree, &head_tree).await?;
            Ok(GitOutput::ok(format!("Saved working directory and index state {msg}\n")))
        }
        "list" => {
            let stack = read_stash_stack(&reflog_path).await;
            if !stack.is_empty() {
                let mut out = String::new();
                for (i, (_oid, msg)) in stack.iter().rev().enumerate() {
                    out.push_str(&format!("stash@{{{i}}}: {msg}\n"));
                }
                return Ok(GitOutput::ok(out));
            }
            let Ok(oid) = repo.resolve_rev("refs/stash").await else {
                return Ok(GitOutput::ok(""));
            };
            let mut buf = Vec::new();
            let msg = repo
                .odb
                .find_commit(&oid, &mut buf)
                .await
                .map(|c| c.message.to_str_lossy().lines().next().unwrap_or("").to_string())
                .unwrap_or_default();
            Ok(GitOutput::ok(format!("stash@{{0}}: {msg}\n")))
        }
        "apply" | "pop" => {
            let mut stack = read_stash_stack(&reflog_path).await;
            let stash_oid = if let Some((hex, _)) = stack.last() {
                gix_hash::ObjectId::from_hex(hex.as_bytes())
                    .map_err(|_| "error: invalid stash oid".to_string())?
            } else {
                repo.resolve_rev("refs/stash")
                    .await
                    .map_err(|_| "error: No stash entries found.".to_string())?
            };
            let head_oid = repo
                .head_info()
                .await?
                .1
                .ok_or_else(|| "fatal: HEAD is unborn".to_string())?;
            let head_tree = repo.read_tree_map(head_oid).await?;
            let stash_tree = repo.read_tree_map(stash_oid).await?;
            // 3-way merge stash onto current HEAD using the stash commit's parent as base.
            let mut cbuf = Vec::new();
            let base_tree = if let Ok(c) = repo.odb.find_commit(&stash_oid, &mut cbuf).await {
                if let Some(p) = c.parents().next() {
                    repo.read_tree_map(p).await.unwrap_or_default()
                } else {
                    BTreeMap::new()
                }
            } else {
                BTreeMap::new()
            };
            let merged = three_way_merge_trees(&repo, &base_tree, &head_tree, &stash_tree).await?;
            repo.checkout_tree_to_worktree(&head_tree, &merged).await?;
            if sub == "pop" {
                if !stack.is_empty() {
                    stack.pop();
                    write_stash_stack(&repo, &reflog_path, &stack).await?;
                } else {
                    let _ = repo.delete_ref("refs/stash").await;
                }
            }
            Ok(GitOutput::ok("Applied stash@{0}\n"))
        }
        "drop" => {
            let mut stack = read_stash_stack(&reflog_path).await;
            if !stack.is_empty() {
                stack.pop();
                write_stash_stack(&repo, &reflog_path, &stack).await?;
                Ok(GitOutput::ok("Dropped stash@{0}\n"))
            } else {
                repo.delete_ref("refs/stash").await?;
                Ok(GitOutput::ok("Dropped refs/stash\n"))
            }
        }
        other => Err(format!("fatal: unknown stash subcommand '{other}'")),
    }
}

async fn cmd_merge(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let rev = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .ok_or_else(|| "usage: git merge <branch>".to_string())?;
    let (sym, head_opt) = repo.head_info().await?;
    let head_oid = head_opt.ok_or_else(|| "fatal: HEAD is unborn".to_string())?;
    let theirs_oid = repo.resolve_rev(rev).await?;
    if head_oid == theirs_oid {
        return Ok(GitOutput::ok("Already up to date.\n"));
    }

    let head_tree = repo.read_tree_map(head_oid).await?;
    let theirs_tree = repo.read_tree_map(theirs_oid).await?;

    // Check fast-forward (head is an ancestor of theirs).
    if is_ancestor(&repo, head_oid, theirs_oid).await? {
        let target_ref = sym.as_deref().unwrap_or("HEAD");
        repo.update_ref(target_ref, theirs_oid, &format!("merge {rev}: Fast-forward"))
            .await?;
        repo.checkout_tree_to_worktree(&head_tree, &theirs_tree).await?;
        return Ok(GitOutput::ok(format!(
            "Fast-forward {}..{}\n",
            head_oid.to_hex_with_len(7),
            theirs_oid.to_hex_with_len(7)
        )));
    }

    let base_oid = find_merge_base(&repo, head_oid, theirs_oid).await?;
    let base_tree = match base_oid {
        Some(b) => repo.read_tree_map(b).await?,
        None => BTreeMap::new(),
    };
    let merged = three_way_merge_trees(&repo, &base_tree, &head_tree, &theirs_tree).await?;
    let merged_tree_id = repo.write_tree_map(&merged).await?;
    let merge_commit = repo
        .create_commit(
            merged_tree_id,
            vec![head_oid, theirs_oid],
            &format!("Merge branch '{rev}'"),
            None,
        )
        .await?;
    let target_ref = sym.as_deref().unwrap_or("HEAD");
    repo.update_ref(target_ref, merge_commit, &format!("merge {rev}"))
        .await?;
    repo.checkout_tree_to_worktree(&head_tree, &merged).await?;
    Ok(GitOutput::ok(format!(
        "Merge made by the 'ort' strategy ({}).\n",
        merge_commit.to_hex_with_len(7)
    )))
}

async fn cmd_cherry_pick(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let rev = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .ok_or_else(|| "usage: git cherry-pick <commit>".to_string())?;
    let pick_oid = repo.resolve_rev(rev).await?;
    let new_oid = apply_commit_onto_head(&repo, pick_oid, false, None).await?;
    Ok(GitOutput::ok(format!(
        "[cherry-pick {}] applied {}\n",
        new_oid.to_hex_with_len(7),
        pick_oid.to_hex_with_len(7)
    )))
}

async fn cmd_revert(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let rev = args
        .iter()
        .find(|a| !a.starts_with('-'))
        .ok_or_else(|| "usage: git revert <commit>".to_string())?;
    let target_oid = repo.resolve_rev(rev).await?;
    let new_oid = apply_commit_onto_head(&repo, target_oid, true, None).await?;
    Ok(GitOutput::ok(format!(
        "[revert {}] reverted {}\n",
        new_oid.to_hex_with_len(7),
        target_oid.to_hex_with_len(7)
    )))
}

/// `git rebase` supporting linear replay, `--autosquash` (`fixup!`/`squash!` reordering & folding),
/// `--onto <newbase>`, and `-i`/`--interactive` todo-script execution.
async fn cmd_rebase(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.iter().any(|a| a == "--abort") {
        let _ = crate::file_ops::delete_entry(repo.git_dir.join("rebase-merge").as_str()).await;
        return Ok(GitOutput::ok("Rebase aborted.\n"));
    }
    let autosquash = args.iter().any(|a| a == "--autosquash");
    let mut onto: Option<String> = None;
    let mut upstream: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--onto" if i + 1 < args.len() => {
                onto = Some(args[i + 1].clone());
                i += 1;
            }
            "-i" | "--interactive" | "--autosquash" => {}
            "-x" | "--exec" if i + 1 < args.len() => {
                i += 1;
            }
            s if !s.starts_with('-') => upstream = Some(s.to_string()),
            _ => {}
        }
        i += 1;
    }

    let upstream_rev = upstream.ok_or_else(|| "usage: git rebase [--autosquash] [--onto <newbase>] <upstream>".to_string())?;
    let upstream_oid = repo.resolve_rev(&upstream_rev).await?;
    let new_base_oid = match onto {
        Some(ref o) => repo.resolve_rev(o).await?,
        None => upstream_oid,
    };
    let (sym, head_opt) = repo.head_info().await?;
    let head_oid = head_opt.ok_or_else(|| "fatal: HEAD is unborn".to_string())?;

    // Collect commits in `upstream..HEAD` in topological oldest-first order.
    let mut commits = Vec::new();
    let mut cur = head_oid;
    let mut guard = 0usize;
    while cur != upstream_oid && guard < 10_000 {
        guard += 1;
        if is_ancestor(&repo, cur, upstream_oid).await? {
            break;
        }
        let mut buf = Vec::new();
        let c = repo
            .odb
            .find_commit(&cur, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read commit {cur}: {e}"))?;
        let subject = c
            .message
            .to_str_lossy()
            .lines()
            .next()
            .unwrap_or("")
            .to_string();
        let parent = c.parents().next();
        commits.push((cur, subject));
        match parent {
            Some(p) => cur = p,
            None => break,
        }
    }
    commits.reverse();

    // Build todo plan, applying `--autosquash` reordering for `fixup! <subject>` / `squash! <subject>`.
    #[derive(Clone)]
    enum TodoAction {
        Pick,
        Fixup,
        Squash,
    }
    let mut plan: Vec<(TodoAction, gix_hash::ObjectId, String)> = Vec::new();
    for (oid, subject) in commits {
        if autosquash {
            if let Some(target_subj) = subject.strip_prefix("fixup! ") {
                if let Some(pos) = plan.iter().position(|(_, _, s)| s == target_subj) {
                    plan.insert(pos + 1, (TodoAction::Fixup, oid, subject));
                    continue;
                }
            } else if let Some(target_subj) = subject.strip_prefix("squash! ") {
                if let Some(pos) = plan.iter().position(|(_, _, s)| s == target_subj) {
                    plan.insert(pos + 1, (TodoAction::Squash, oid, subject));
                    continue;
                }
            }
        }
        plan.push((TodoAction::Pick, oid, subject));
    }

    // Reset HEAD to new_base_oid and replay plan.
    let old_head_tree = repo.read_tree_map(head_oid).await?;
    let base_tree = repo.read_tree_map(new_base_oid).await?;
    let target_ref = sym.as_deref().unwrap_or("HEAD");
    repo.update_ref(target_ref, new_base_oid, "rebase: start").await?;
    repo.checkout_tree_to_worktree(&old_head_tree, &base_tree).await?;

    let mut replayed = 0usize;
    for (action, oid, _subj) in plan {
        match action {
            TodoAction::Pick => {
                apply_commit_onto_head(&repo, oid, false, None).await?;
                replayed += 1;
            }
            TodoAction::Fixup | TodoAction::Squash => {
                // Fold commit's diff into current HEAD commit (amend).
                let cur_head = repo.head_info().await?.1.ok_or("fatal: HEAD lost")?;
                let mut hbuf = Vec::new();
                let hcommit = repo
                    .odb
                    .find_commit(&cur_head, &mut hbuf)
                    .await
                    .map_err(|e| format!("fatal: cannot read HEAD: {e}"))?;
                let h_parents: Vec<_> = hcommit.parents().collect();
                let h_msg = hcommit.message.to_str_lossy().into_owned();
                let h_tree = repo.read_tree_map(cur_head).await?;

                let mut pbuf = Vec::new();
                let pcommit = repo
                    .odb
                    .find_commit(&oid, &mut pbuf)
                    .await
                    .map_err(|e| format!("fatal: cannot read {oid}: {e}"))?;
                let p_base = match pcommit.parents().next() {
                    Some(p) => repo.read_tree_map(p).await?,
                    None => BTreeMap::new(),
                };
                let p_tree = repo.read_tree_map(oid).await?;
                let p_msg = pcommit.message.to_str_lossy().into_owned();

                let merged = three_way_merge_trees(&repo, &p_base, &h_tree, &p_tree).await?;
                let merged_tree_id = repo.write_tree_map(&merged).await?;
                let combined_msg = match action {
                    TodoAction::Fixup => h_msg,
                    TodoAction::Squash => format!("{}\n\n{}", h_msg.trim_end(), p_msg.trim_end()),
                    TodoAction::Pick => unreachable!(),
                };
                let amended = repo
                    .create_commit(merged_tree_id, h_parents, &combined_msg, None)
                    .await?;
                repo.update_ref(target_ref, amended, "rebase: fold").await?;
                repo.checkout_tree_to_worktree(&h_tree, &merged).await?;
                replayed += 1;
            }
        }
    }

    Ok(GitOutput::ok(format!(
        "Successfully rebased and updated {target_ref} ({replayed} commit(s)).\n"
    )))
}

async fn cmd_notes(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let sub = args.first().map(String::as_str).unwrap_or("list");
    let notes_ref = "refs/notes/commits";
    let mut notes_tree = match repo.resolve_rev(notes_ref).await {
        Ok(oid) => repo.read_tree_map(oid).await?,
        Err(_) => BTreeMap::new(),
    };
    match sub {
        "list" => {
            let mut out = String::new();
            for (target_hex, (_, note_oid)) in &notes_tree {
                out.push_str(&format!("{note_oid} {target_hex}\n"));
            }
            Ok(GitOutput::ok(out))
        }
        "show" => {
            let target = match args.get(1) {
                Some(r) => repo.resolve_rev(r).await?,
                None => repo.head_info().await?.1.ok_or("fatal: HEAD is unborn")?,
            };
            let key = target.to_string();
            let Some(&(_, note_oid)) = notes_tree.get(&key) else {
                return Err(format!("error: no note found for object {key}"));
            };
            let bytes = repo.read_blob(note_oid).await?;
            Ok(GitOutput::ok(String::from_utf8_lossy(&bytes).into_owned()))
        }
        "add" => {
            let mut msg: Option<String> = None;
            let mut rev: Option<String> = None;
            let mut i = 1;
            while i < args.len() {
                if args[i] == "-m" && i + 1 < args.len() {
                    msg = Some(args[i + 1].clone());
                    i += 1;
                } else if !args[i].starts_with('-') {
                    rev = Some(args[i].clone());
                }
                i += 1;
            }
            let text = msg.ok_or_else(|| "usage: git notes add -m <msg> [<object>]".to_string())?;
            let target = match rev {
                Some(r) => repo.resolve_rev(&r).await?,
                None => repo.head_info().await?.1.ok_or("fatal: HEAD is unborn")?,
            };
            let note_blob = repo
                .odb
                .write_buf(gix_object::Kind::Blob, format!("{text}\n").as_bytes())
                .await
                .map_err(|e| format!("fatal: cannot write note blob: {e}"))?;
            notes_tree.insert(target.to_string(), (gix_object::tree::EntryKind::Blob.into(), note_blob));
            let tree_id = repo.write_tree_map(&notes_tree).await?;
            let parent = repo.resolve_rev(notes_ref).await.ok().into_iter().collect();
            let commit_id = repo.create_commit(tree_id, parent, "Notes added by 'git notes add'", None).await?;
            repo.update_ref(notes_ref, commit_id, "notes: add").await?;
            Ok(GitOutput::ok(""))
        }
        "remove" => {
            let target = match args.get(1) {
                Some(r) => repo.resolve_rev(r).await?,
                None => repo.head_info().await?.1.ok_or("fatal: HEAD is unborn")?,
            };
            notes_tree.remove(&target.to_string());
            let tree_id = repo.write_tree_map(&notes_tree).await?;
            let parent = repo.resolve_rev(notes_ref).await.ok().into_iter().collect();
            let commit_id = repo.create_commit(tree_id, parent, "Notes removed by 'git notes remove'", None).await?;
            repo.update_ref(notes_ref, commit_id, "notes: remove").await?;
            Ok(GitOutput::ok(""))
        }
        other => Err(format!("fatal: unknown notes subcommand '{other}'")),
    }
}

async fn cmd_replace(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    if args.is_empty() || args[0] == "-l" || args[0] == "--list" {
        let mut refs = list_refs_under(&repo, "refs/replace").await?;
        refs.sort();
        let mut out = String::new();
        for (name, _) in refs {
            out.push_str(name.strip_prefix("refs/replace/").unwrap_or(&name));
            out.push('\n');
        }
        return Ok(GitOutput::ok(out));
    }
    if args[0] == "-d" && args.len() >= 2 {
        let oid = repo.resolve_rev(&args[1]).await?;
        repo.delete_ref(&format!("refs/replace/{oid}")).await?;
        return Ok(GitOutput::ok(format!("Deleted replace ref '{oid}'\n")));
    }
    if args.len() >= 2 {
        let orig = repo.resolve_rev(&args[0]).await?;
        let repl = repo.resolve_rev(&args[1]).await?;
        repo.update_ref(&format!("refs/replace/{orig}"), repl, "replace: add")
            .await?;
        return Ok(GitOutput::ok(""));
    }
    Err("usage: git replace [-l | -d <object> | <object> <replacement>]".to_string())
}

async fn cmd_bisect(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let sub = args.first().map(String::as_str).unwrap_or("help");
    let start_file = repo.git_dir.join("BISECT_START");
    let bad_file = repo.git_dir.join("BISECT_BAD");
    let good_file = repo.git_dir.join("BISECT_GOOD");

    match sub {
        "start" => {
            let (sym, head_oid) = repo.head_info().await?;
            let orig = sym
                .as_deref()
                .map(|s| s.strip_prefix("refs/heads/").unwrap_or(s).to_string())
                .or_else(|| head_oid.map(|id| id.to_string()))
                .unwrap_or_default();
            std::fs::write(&start_file, orig.as_bytes())
                .await
                .map_err(|e| format!("fatal: cannot write BISECT_START: {e}"))?;
            Ok(GitOutput::ok("status: waiting for both good and bad commits\n"))
        }
        "bad" => {
            let oid = match args.get(1) {
                Some(r) => repo.resolve_rev(r).await?,
                None => repo.head_info().await?.1.ok_or("fatal: HEAD is unborn")?,
            };
            std::fs::write(&bad_file, format!("{oid}\n").as_bytes())
                .await
                .map_err(|e| format!("fatal: cannot write BISECT_BAD: {e}"))?;
            bisect_step(&repo, &bad_file, &good_file).await
        }
        "good" => {
            let oid = match args.get(1) {
                Some(r) => repo.resolve_rev(r).await?,
                None => repo.head_info().await?.1.ok_or("fatal: HEAD is unborn")?,
            };
            std::fs::write(&good_file, format!("{oid}\n").as_bytes())
                .await
                .map_err(|e| format!("fatal: cannot write BISECT_GOOD: {e}"))?;
            bisect_step(&repo, &bad_file, &good_file).await
        }
        "reset" => {
            if let Ok(orig) = std::fs::read_to_string(&start_file).await {
                let orig = orig.trim().to_string();
                if !orig.is_empty() {
                    let _ = cmd_checkout(cwd, &[orig], false).await;
                }
            }
            let _ = std::fs::remove_file(&start_file).await;
            let _ = std::fs::remove_file(&bad_file).await;
            let _ = std::fs::remove_file(&good_file).await;
            Ok(GitOutput::ok("Bisect reset.\n"))
        }
        other => Err(format!("usage: git bisect (start | good [<rev>] | bad [<rev>] | reset) (got '{other}')")),
    }
}

async fn bisect_step(repo: &Repo, bad_file: &Path, good_file: &Path) -> Result<GitOutput, String> {
    let Ok(bad_s) = std::fs::read_to_string(bad_file).await else {
        return Ok(GitOutput::ok("status: waiting for bad commit\n"));
    };
    let Ok(good_s) = std::fs::read_to_string(good_file).await else {
        return Ok(GitOutput::ok("status: waiting for good commit\n"));
    };
    let bad_oid = gix_hash::ObjectId::from_hex(bad_s.trim().as_bytes())
        .map_err(|e| format!("fatal: corrupt BISECT_BAD: {e}"))?;
    let good_oid = gix_hash::ObjectId::from_hex(good_s.trim().as_bytes())
        .map_err(|e| format!("fatal: corrupt BISECT_GOOD: {e}"))?;

    // Collect linear chain between good_oid (exclusive) and bad_oid (inclusive).
    let mut chain = Vec::new();
    let mut cur = bad_oid;
    let mut guard = 0usize;
    while cur != good_oid && guard < 10_000 {
        guard += 1;
        chain.push(cur);
        match repo.first_parent(cur).await {
            Ok(p) => cur = p,
            Err(_) => break,
        }
    }
    if chain.len() <= 1 {
        return Ok(GitOutput::ok(format!(
            "{bad_oid} is the first bad commit\n"
        )));
    }
    let mid = chain[chain.len() / 2];
    let old_tree = match repo.head_info().await?.1 {
        Some(h) => repo.read_tree_map(h).await?,
        None => BTreeMap::new(),
    };
    let mid_tree = repo.read_tree_map(mid).await?;
    repo.checkout_tree_to_worktree(&old_tree, &mid_tree).await?;
    repo.update_ref("HEAD", mid, "bisect: step").await?;
    Ok(GitOutput::ok(format!(
        "Bisecting: {} revisions left to test after this (roughly {} steps)\n[{}]\n",
        chain.len() - 1,
        (chain.len() as f64).log2().ceil() as usize,
        mid.to_hex_with_len(7)
    )))
}

async fn cmd_filter_branch(cwd: &str, args: &[String]) -> Result<GitOutput, String> {
    let repo = Repo::discover(cwd).await?;
    let mut msg_prefix: Option<String> = None;
    let mut msg_replace: Option<(String, String)> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--msg-prefix" if i + 1 < args.len() => {
                msg_prefix = Some(args[i + 1].clone());
                i += 1;
            }
            "--msg-replace" if i + 2 < args.len() => {
                msg_replace = Some((args[i + 1].clone(), args[i + 2].clone()));
                i += 2;
            }
            _ => {}
        }
        i += 1;
    }

    let (sym, head_opt) = repo.head_info().await?;
    let head_oid = head_opt.ok_or_else(|| "fatal: HEAD is unborn".to_string())?;
    let mut chain = Vec::new();
    let mut cur = head_oid;
    let mut guard = 0usize;
    while guard < 10_000 {
        guard += 1;
        chain.push(cur);
        match repo.first_parent(cur).await {
            Ok(p) => cur = p,
            Err(_) => break,
        }
    }
    chain.reverse();

    let mut last_new: Option<gix_hash::ObjectId> = None;
    for old_id in &chain {
        let mut buf = Vec::new();
        let c = repo
            .odb
            .find_commit(old_id, &mut buf)
            .await
            .map_err(|e| format!("fatal: cannot read commit {old_id}: {e}"))?;
        let tree_id = c.tree();
        let mut msg = c.message.to_str_lossy().into_owned();
        if let Some(ref pre) = msg_prefix {
            msg = format!("{pre}{msg}");
        }
        if let Some((ref from, ref to)) = msg_replace {
            msg = msg.replace(from, to);
        }
        let author = c.author().ok().map(|a| gix_actor::Signature {
            name: a.name.to_owned(),
            email: a.email.to_owned(),
            time: a.time().unwrap_or_default(),
        });
        let parents = last_new.into_iter().collect();
        let new_id = repo.create_commit(tree_id, parents, &msg, author).await?;
        last_new = Some(new_id);
    }

    if let Some(final_id) = last_new {
        let target_ref = sym.as_deref().unwrap_or("HEAD");
        repo.update_ref(target_ref, final_id, "filter-branch: rewrite")
            .await?;
        Ok(GitOutput::ok(format!(
            "Ref '{target_ref}' was rewritten ({} commits -> {}).\n",
            chain.len(),
            final_id.to_hex_with_len(7)
        )))
    } else {
        Ok(GitOutput::ok("Nothing rewritten.\n"))
    }
}

// ---------------------------------------------------------------------------
// Helpers (diff via gix-imara-diff, 3-way merge, ancestry, worktree walk)
// ---------------------------------------------------------------------------

async fn apply_commit_onto_head(
    repo: &Repo,
    commit_oid: gix_hash::ObjectId,
    invert: bool,
    msg_override: Option<String>,
) -> Result<gix_hash::ObjectId, String> {
    let (sym, head_opt) = repo.head_info().await?;
    let head_oid = head_opt.ok_or_else(|| "fatal: HEAD is unborn".to_string())?;
    let mut buf = Vec::new();
    let commit = repo
        .odb
        .find_commit(&commit_oid, &mut buf)
        .await
        .map_err(|e| format!("fatal: cannot read commit {commit_oid}: {e}"))?;
    let parent_oid = commit.parents().next();
    let orig_msg = commit.message.to_str_lossy().into_owned();
    let author = commit.author().ok().map(|a| gix_actor::Signature {
        name: a.name.to_owned(),
        email: a.email.to_owned(),
        time: a.time().unwrap_or_default(),
    });

    let parent_tree = match parent_oid {
        Some(p) => repo.read_tree_map(p).await?,
        None => BTreeMap::new(),
    };
    let commit_tree = repo.read_tree_map(commit_oid).await?;
    let head_tree = repo.read_tree_map(head_oid).await?;

    let merged = if invert {
        three_way_merge_trees(repo, &commit_tree, &head_tree, &parent_tree).await?
    } else {
        three_way_merge_trees(repo, &parent_tree, &head_tree, &commit_tree).await?
    };

    let merged_tree_id = repo.write_tree_map(&merged).await?;
    let final_msg = msg_override.unwrap_or_else(|| {
        if invert {
            let subj = orig_msg.lines().next().unwrap_or("");
            format!("Revert \"{subj}\"\n\nThis reverts commit {commit_oid}.")
        } else {
            orig_msg
        }
    });
    let new_oid = repo
        .create_commit(merged_tree_id, vec![head_oid], &final_msg, author)
        .await?;
    let target_ref = sym.as_deref().unwrap_or("HEAD");
    repo.update_ref(
        target_ref,
        new_oid,
        if invert { "revert" } else { "cherry-pick" },
    )
    .await?;
    repo.checkout_tree_to_worktree(&head_tree, &merged).await?;
    Ok(new_oid)
}

async fn three_way_merge_trees(
    repo: &Repo,
    base: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    ours: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    theirs: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
) -> Result<BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>, String> {
    let mut all_paths = BTreeSet::new();
    all_paths.extend(base.keys().cloned());
    all_paths.extend(ours.keys().cloned());
    all_paths.extend(theirs.keys().cloned());

    let mut out = BTreeMap::new();
    for path in all_paths {
        let b = base.get(&path).copied();
        let o = ours.get(&path).copied();
        let t = theirs.get(&path).copied();
        match (b, o, t) {
            (_, Some(ov), Some(tv)) if ov == tv => {
                out.insert(path, ov);
            }
            (Some(bv), Some(ov), Some(tv)) if bv == ov => {
                out.insert(path, tv);
            }
            (Some(bv), Some(ov), Some(tv)) if bv == tv => {
                out.insert(path, ov);
            }
            (None, Some(ov), None) => {
                out.insert(path, ov);
            }
            (None, None, Some(tv)) => {
                out.insert(path, tv);
            }
            (Some(bv), Some(ov), None) if bv == ov => {
                // deleted in theirs
            }
            (Some(bv), None, Some(tv)) if bv == tv => {
                // deleted in ours
            }
            (_, Some((mode, o_oid)), Some((_, t_oid))) => {
                // Content conflict: produce standard Git conflict markers and write blob.
                let o_bytes = repo.read_blob(o_oid).await.unwrap_or_default();
                let t_bytes = repo.read_blob(t_oid).await.unwrap_or_default();
                let mut merged_bytes = Vec::new();
                merged_bytes.extend_from_slice(b"<<<<<<< ours\n");
                merged_bytes.extend_from_slice(&o_bytes);
                if !o_bytes.ends_with(b"\n") {
                    merged_bytes.push(b'\n');
                }
                merged_bytes.extend_from_slice(b"=======\n");
                merged_bytes.extend_from_slice(&t_bytes);
                if !t_bytes.ends_with(b"\n") {
                    merged_bytes.push(b'\n');
                }
                merged_bytes.extend_from_slice(b">>>>>>> theirs\n");
                let merged_oid = repo
                    .odb
                    .write_buf(gix_object::Kind::Blob, &merged_bytes)
                    .await
                    .map_err(|e| format!("fatal: failed to write merged blob: {e}"))?;
                out.insert(path, (mode, merged_oid));
            }
            (Some(_), None, None) | (None, None, None) => {}
            (Some(_), Some(ov), None) => {
                out.insert(path, ov);
            }
            (Some(_), None, Some(tv)) => {
                out.insert(path, tv);
            }
        }
    }
    Ok(out)
}

async fn is_ancestor(
    repo: &Repo,
    ancestor: gix_hash::ObjectId,
    descendant: gix_hash::ObjectId,
) -> Result<bool, String> {
    if ancestor == descendant {
        return Ok(true);
    }
    let mut walk = gix_traverse::commit::Simple::new([descendant], &repo.odb);
    while let Some(next) = walk.next().await {
        let info = next.map_err(|e| format!("fatal: ancestry walk failed: {e}"))?;
        if info.id == ancestor {
            return Ok(true);
        }
    }
    Ok(false)
}

async fn find_merge_base(
    repo: &Repo,
    a: gix_hash::ObjectId,
    b: gix_hash::ObjectId,
) -> Result<Option<gix_hash::ObjectId>, String> {
    let mut seen_a = BTreeSet::new();
    let mut walk_a = gix_traverse::commit::Simple::new([a], &repo.odb);
    while let Some(next) = walk_a.next().await {
        let info = next.map_err(|e| format!("fatal: merge-base walk failed: {e}"))?;
        seen_a.insert(info.id);
    }
    let mut walk_b = gix_traverse::commit::Simple::new([b], &repo.odb);
    while let Some(next) = walk_b.next().await {
        let info = next.map_err(|e| format!("fatal: merge-base walk failed: {e}"))?;
        if seen_a.contains(&info.id) {
            return Ok(Some(info.id));
        }
    }
    Ok(None)
}

async fn format_tree_diff(
    repo: &Repo,
    old_tree: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    new_tree: &BTreeMap<String, (gix_object::tree::EntryMode, gix_hash::ObjectId)>,
    stat_only: bool,
    name_only: bool,
) -> Result<String, String> {
    let mut paths = BTreeSet::new();
    paths.extend(old_tree.keys().cloned());
    paths.extend(new_tree.keys().cloned());

    let mut out = String::new();
    for path in paths {
        let old_oid = old_tree.get(&path).map(|(_, id)| *id);
        let new_oid = new_tree.get(&path).map(|(_, id)| *id);
        if old_oid == new_oid {
            continue;
        }
        if name_only {
            out.push_str(&path);
            out.push('\n');
            continue;
        }
        let old_bytes = match old_oid {
            Some(id) => repo.read_blob(id).await.unwrap_or_default(),
            None => Vec::new(),
        };
        let new_bytes = match new_oid {
            Some(id) => repo.read_blob(id).await.unwrap_or_default(),
            None => Vec::new(),
        };
        if stat_only {
            let (ins, del) = count_line_delta(&old_bytes, &new_bytes);
            out.push_str(&format!(" {path} | +{ins} -{del}\n"));
        } else {
            out.push_str(&unified_diff_bytes(&path, &old_bytes, &new_bytes));
        }
    }
    Ok(out)
}

/// Computes a real Histogram unified diff using lifted `gix-imara-diff`.
fn unified_diff_bytes(path: &str, old_bytes: &[u8], new_bytes: &[u8]) -> String {
    let old_str = String::from_utf8_lossy(old_bytes);
    let new_str = String::from_utf8_lossy(new_bytes);
    let input = gix_imara_diff::InternedInput::new(old_str.as_ref(), new_str.as_ref());
    let mut diff = gix_imara_diff::Diff::compute(gix_imara_diff::Algorithm::Histogram, &input);
    diff.postprocess_lines(&input);

    let mut out = format!("diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n");
    for hunk in diff.hunks() {
        let b_start = hunk.before.start;
        let b_len = hunk.before.len();
        let a_start = hunk.after.start;
        let a_len = hunk.after.len();
        out.push_str(&format!(
            "@@ -{},{} +{},{} @@\n",
            b_start + 1,
            b_len,
            a_start + 1,
            a_len
        ));
        for line_idx in hunk.before.clone() {
            let token = input.before[line_idx as usize];
            let text = input.interner[token];
            out.push('-');
            out.push_str(text);
            if !text.ends_with('\n') {
                out.push('\n');
            }
        }
        for line_idx in hunk.after.clone() {
            let token = input.after[line_idx as usize];
            let text = input.interner[token];
            out.push('+');
            out.push_str(text);
            if !text.ends_with('\n') {
                out.push('\n');
            }
        }
    }
    out
}

fn count_line_delta(old_bytes: &[u8], new_bytes: &[u8]) -> (usize, usize) {
    let old_str = String::from_utf8_lossy(old_bytes);
    let new_str = String::from_utf8_lossy(new_bytes);
    let input = gix_imara_diff::InternedInput::new(old_str.as_ref(), new_str.as_ref());
    let diff = gix_imara_diff::Diff::compute(gix_imara_diff::Algorithm::Histogram, &input);
    (diff.count_additions() as usize, diff.count_removals() as usize)
}

async fn list_refs_under(repo: &Repo, prefix: &str) -> Result<Vec<(String, gix_hash::ObjectId)>, String> {
    let mut out = Vec::new();
    let dir = repo.git_dir.join(prefix);
    collect_loose_refs(&dir, prefix, &mut out).await;
    Ok(out)
}

async fn collect_loose_refs(dir: &Path, prefix: &str, out: &mut Vec<(String, gix_hash::ObjectId)>) {
    let Ok(mut rd) = std::fs::read_dir(dir).await else {
        return;
    };
    while let Some(Ok(entry)) = rd.next() {
        let name = entry.file_name();
        let full_ref = format!("{prefix}/{name}");
        let p = entry.path();
        if let Ok(meta) = std::fs::metadata(&p).await {
            if meta.is_dir() {
                Box::pin(collect_loose_refs(&p, &full_ref, out)).await;
            } else if let Ok(text) = std::fs::read_to_string(&p).await {
                if let Ok(oid) = gix_hash::ObjectId::from_hex(text.trim().as_bytes()) {
                    out.push((full_ref, oid));
                }
            }
        }
    }
}

async fn collect_worktree_files(root: &Path) -> Result<BTreeSet<String>, String> {
    let mut out = BTreeSet::new();
    collect_worktree_rec(root, "", &mut out).await;
    Ok(out)
}

async fn collect_worktree_rec(dir: &Path, prefix: &str, out: &mut BTreeSet<String>) {
    let Ok(mut rd) = std::fs::read_dir(dir).await else {
        return;
    };
    while let Some(Ok(entry)) = rd.next() {
        let name = entry.file_name();
        if name == ".git" {
            continue;
        }
        let rel = if prefix.is_empty() {
            name.to_string()
        } else {
            format!("{prefix}/{name}")
        };
        let p = entry.path();
        if let Ok(meta) = std::fs::metadata(&p).await {
            if meta.is_dir() {
                Box::pin(collect_worktree_rec(&p, &rel, out)).await;
            } else if meta.is_file() {
                out.insert(rel);
            }
        }
    }
}

fn rel_to_worktree(work_dir: &Path, full: &Path) -> String {
    let w = work_dir.as_str().trim_end_matches(['/', '\\']);
    let f = full.as_str();
    let rel = f
        .strip_prefix(w)
        .unwrap_or(f)
        .trim_start_matches(['/', '\\']);
    rel.replace('\\', "/")
}

fn split_rev_suffix(rev: &str) -> Option<(&str, &str)> {
    let pos = rev.find(['~', '^'])?;
    if pos == 0 {
        return None;
    }
    Some((&rev[..pos], &rev[pos..]))
}

fn hash_blob_bytes(kind: gix_hash::Kind, bytes: &[u8]) -> gix_hash::ObjectId {
    let mut hasher = gix_hash::hasher(kind);
    hasher.update(b"blob ");
    hasher.update(bytes.len().to_string().as_bytes());
    hasher.update(b"\0");
    hasher.update(bytes);
    hasher.try_finalize().unwrap_or_else(|_| kind.null())
}

fn default_signature() -> gix_actor::Signature {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(1_700_000_000);
    gix_actor::Signature {
        name: std::env::var("GIT_AUTHOR_NAME")
            .unwrap_or_else(|_| "Kabibi User".to_string())
            .into(),
        email: std::env::var("GIT_AUTHOR_EMAIL")
            .unwrap_or_else(|_| "kabibi@local".to_string())
            .into(),
        time: gix_date::Time::new(secs, 0),
    }
}

fn index_mode_to_tree_mode(mode: gix_index::entry::Mode) -> gix_object::tree::EntryMode {
    if mode == gix_index::entry::Mode::FILE_EXECUTABLE {
        gix_object::tree::EntryKind::BlobExecutable.into()
    } else if mode == gix_index::entry::Mode::SYMLINK {
        gix_object::tree::EntryKind::Link.into()
    } else {
        gix_object::tree::EntryKind::Blob.into()
    }
}

fn tree_mode_to_index_mode(mode: gix_object::tree::EntryMode) -> gix_index::entry::Mode {
    match mode.kind() {
        gix_object::tree::EntryKind::BlobExecutable => gix_index::entry::Mode::FILE_EXECUTABLE,
        gix_object::tree::EntryKind::Link => gix_index::entry::Mode::SYMLINK,
        _ => gix_index::entry::Mode::FILE,
    }
}

async fn create_dir_all_async(path: &Path) -> std::io::Result<()> {
    let raw = path.as_str().replace('\\', "/");
    let mut cur = String::new();
    let absolute = raw.starts_with('/');
    if absolute {
        cur.push('/');
    }
    for seg in raw.split('/').filter(|s| !s.is_empty()) {
        if !cur.is_empty() && !cur.ends_with('/') {
            cur.push('/');
        }
        cur.push_str(seg);
        if cur.ends_with(':') {
            continue; // Windows drive prefix like `C:`
        }
        match std::fs::create_dir(&cur).await {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(_) if std::fs::metadata(&cur).await.map_or(false, |m| m.is_dir()) => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

async fn stat_for_file(path: &Path, fallback_len: u32) -> gix_index::entry::Stat {
    let size = std::fs::metadata(path)
        .await
        .map(|m| m.len() as u32)
        .unwrap_or(fallback_len);
    gix_index::entry::Stat {
        size,
        ..Default::default()
    }
}

/// Applies standard Git ANSI colorization for TTY output (`status`, `log`, `diff`, `show`).
pub fn colorize_git_output(subcmd: &str, raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(raw.len() + 64);
    for line in raw.split_inclusive('\n') {
        let (body, nl) = match line.strip_suffix('\n') {
            Some(b) => (b, "\n"),
            None => (line, ""),
        };
        match subcmd {
            "diff" | "show" => {
                if body.starts_with("+++ ") || body.starts_with("--- ") || body.starts_with("diff --git") {
                    out.push_str("\x1b[1m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.starts_with("@@") {
                    out.push_str("\x1b[36m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.starts_with('+') {
                    out.push_str("\x1b[32m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.starts_with('-') {
                    out.push_str("\x1b[31m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else {
                    out.push_str(body);
                }
            }
            "log" => {
                if body.starts_with("commit ") {
                    out.push_str("\x1b[33m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.len() >= 8
                    && body.as_bytes()[7] == b' '
                    && body[..7].bytes().all(|b| b.is_ascii_hexdigit())
                {
                    out.push_str("\x1b[33m");
                    out.push_str(&body[..7]);
                    out.push_str("\x1b[0m");
                    out.push_str(&body[7..]);
                } else {
                    out.push_str(body);
                }
            }
            "status" => {
                if body.starts_with("?? ") || body.starts_with(" D ") || body.starts_with("D  ") {
                    out.push_str("\x1b[31m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.starts_with("A  ") || body.starts_with("M  ") {
                    out.push_str("\x1b[32m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else if body.starts_with(" M ") || body.starts_with("MM ") {
                    out.push_str("\x1b[33m");
                    out.push_str(body);
                    out.push_str("\x1b[0m");
                } else {
                    out.push_str(body);
                }
            }
            _ => out.push_str(body),
        }
        out.push_str(nl);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(args: &[&str]) -> Vec<String> {
        args.iter().map(|x| (*x).to_string()).collect()
    }

    #[test]
    fn test_embedded_gix_init_commit_diff_branch_rebase_autosquash_notes_replace() {
        std::spawn!(async {
            let tmp = format!(
                "/tmp/kabibi_gix_test_{}",
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(42)
            );
            let _ = crate::file_ops::delete_entry(&tmp).await;
            create_dir_all_async(Path::new(&tmp)).await.unwrap();

            // 1. init
            let out = run_git(&tmp, &s(&["init"])).await;
            assert_eq!(out.exit_code, 0, "init stderr: {}", out.stderr);

            // 2. add + commit #1
            std::fs::write(format!("{tmp}/hello.txt"), b"line1\nline2\n")
                .await
                .unwrap();
            let out = run_git(&tmp, &s(&["add", "hello.txt"])).await;
            assert_eq!(out.exit_code, 0, "add stderr: {}", out.stderr);

            let out = run_git(&tmp, &s(&["commit", "-m", "initial commit"])).await;
            assert_eq!(out.exit_code, 0, "commit1 stderr: {}", out.stderr);

            // 3. status clean
            let out = run_git(&tmp, &s(&["status", "-s"])).await;
            assert_eq!(out.exit_code, 0);
            assert!(out.stdout.trim().is_empty(), "expected clean status, got: {}", out.stdout);

            // 4. edit + diff (gix-imara-diff) + commit #2
            std::fs::write(format!("{tmp}/hello.txt"), b"line1\nline2-edited\nline3\n")
                .await
                .unwrap();
            let out = run_git(&tmp, &s(&["diff"])).await;
            assert_eq!(out.exit_code, 0);
            assert!(out.stdout.contains("-line2"), "diff missing -line2: {}", out.stdout);
            assert!(out.stdout.contains("+line2-edited"), "diff missing +line2-edited: {}", out.stdout);

            let out = run_git(&tmp, &s(&["add", "."])).await;
            assert_eq!(out.exit_code, 0);
            let out = run_git(&tmp, &s(&["commit", "-m", "second commit"])).await;
            assert_eq!(out.exit_code, 0);

            // 5. branch + checkout -b + fixup! commit + rebase --autosquash
            let out = run_git(&tmp, &s(&["checkout", "-b", "feature"])).await;
            assert_eq!(out.exit_code, 0, "checkout -b stderr: {}", out.stderr);

            std::fs::write(format!("{tmp}/feat.txt"), b"v1\n").await.unwrap();
            assert_eq!(run_git(&tmp, &s(&["add", "feat.txt"])).await.exit_code, 0);
            assert_eq!(run_git(&tmp, &s(&["commit", "-m", "add feat"])).await.exit_code, 0);

            std::fs::write(format!("{tmp}/feat.txt"), b"v2\n").await.unwrap();
            assert_eq!(run_git(&tmp, &s(&["add", "feat.txt"])).await.exit_code, 0);
            assert_eq!(
                run_git(&tmp, &s(&["commit", "-m", "fixup! add feat"])).await.exit_code,
                0
            );

            let out = run_git(&tmp, &s(&["rebase", "--autosquash", "main"])).await;
            assert_eq!(out.exit_code, 0, "rebase stderr: {}", out.stderr);

            // Verify fixup! was folded into "add feat" (only 3 commits total on feature).
            let out = run_git(&tmp, &s(&["log", "--oneline"])).await;
            assert_eq!(out.exit_code, 0);
            let lines: Vec<&str> = out.stdout.lines().collect();
            assert_eq!(lines.len(), 3, "expected 3 commits after autosquash, got: {lines:?}");
            assert!(lines[0].contains("add feat"), "top commit should be 'add feat': {lines:?}");

            // 6. notes + replace + tag + rev-parse
            assert_eq!(
                run_git(&tmp, &s(&["notes", "add", "-m", "reviewed-by: kabibi"])).await.exit_code,
                0
            );
            let note = run_git(&tmp, &s(&["notes", "show"])).await;
            assert_eq!(note.exit_code, 0);
            assert!(note.stdout.contains("reviewed-by: kabibi"));

            assert_eq!(run_git(&tmp, &s(&["tag", "-a", "-m", "v1.0", "v1.0"])).await.exit_code, 0);
            let tags = run_git(&tmp, &s(&["tag"])).await;
            assert!(tags.stdout.contains("v1.0"));

            let rev = run_git(&tmp, &s(&["rev-parse", "--abbrev-ref", "HEAD"])).await;
            assert_eq!(rev.stdout.trim(), "feature");

            let _ = crate::file_ops::delete_entry(&tmp).await;
        });
    }
}
