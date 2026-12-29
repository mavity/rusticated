//! Pure-Rust strictly-async Git repository & object store (loose objects,
//! `.idx` v2 + `.pack` v2 with `OBJ_OFS_DELTA` / `OBJ_REF_DELTA`, refs, config).

use crate::file_ops::join_path;
use crate::gitcore::oid::Oid;
use miniz_oxide::inflate::decompress_to_vec_zlib;
use std::collections::{HashMap, VecDeque};

const MAX_CACHE_ENTRIES: usize = 2048;
const MAX_CACHE_BYTES: usize = 16 * 1024 * 1024;

/// Git object kind.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum ObjectKind {
    Commit,
    Tree,
    Blob,
    Tag,
}

impl ObjectKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Commit => "commit",
            Self::Tree => "tree",
            Self::Blob => "blob",
            Self::Tag => "tag",
        }
    }

    pub fn from_name(s: &str) -> Option<Self> {
        match s {
            "commit" => Some(Self::Commit),
            "tree" => Some(Self::Tree),
            "blob" => Some(Self::Blob),
            "tag" => Some(Self::Tag),
            _ => None,
        }
    }
}

/// Decoded Git object payload.
#[derive(Clone, Debug)]
pub struct GitObject {
    pub kind: ObjectKind,
    pub data: Vec<u8>,
}

/// Single entry parsed from a Git `tree` object.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TreeEntry {
    pub mode: u32,
    pub name: String,
    pub oid: Oid,
}

impl TreeEntry {
    #[inline]
    pub fn is_dir(&self) -> bool {
        (self.mode & 0o170000) == 0o040000
    }
}

/// Minimal `.git/config` subset needed for status hashing and excludes.
#[derive(Clone, Debug, Default)]
pub struct RepoConfig {
    pub autocrlf: bool,
    pub excludes_file: Option<String>,
}

impl RepoConfig {
    pub fn parse(text: &str) -> Self {
        let mut cfg = Self::default();
        let mut section = String::new();
        for raw in text.lines() {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                section = line[1..line.len() - 1].trim().to_lowercase();
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                let key = k.trim().to_lowercase();
                let val = v.trim();
                if section == "core" {
                    match key.as_str() {
                        "autocrlf" => {
                            cfg.autocrlf = val.eq_ignore_ascii_case("true")
                                || val.eq_ignore_ascii_case("input");
                        }
                        "excludesfile" if !val.is_empty() => {
                            cfg.excludes_file = Some(val.to_string());
                        }
                        _ => {}
                    }
                }
            }
        }
        cfg
    }
}

/// Walks upward from `start_dir` looking for a `.git` directory or `gitdir:` file.
pub async fn find_git_dir(start_dir: &str) -> Option<(String, String)> {
    let mut cur = start_dir.trim_end_matches(['/', '\\']).to_string();
    for _ in 0..32 {
        if cur.is_empty() {
            break;
        }
        let candidate = join_path(&cur, ".git");
        if let Ok(meta) = std::fs::metadata(&candidate).await {
            if meta.is_dir() {
                return Some((cur, candidate));
            }
            if let Ok(text) = std::fs::read_to_string(&candidate).await {
                if let Some(rest) = text.trim().strip_prefix("gitdir:") {
                    let git_dir = join_path(&cur, rest.trim());
                    return Some((cur, git_dir));
                }
            }
        }
        match cur.rfind(['/', '\\']) {
            Some(0) | None => break,
            Some(pos) => {
                if pos == 2 && cur.as_bytes().get(1) == Some(&b':') {
                    break;
                }
                cur.truncate(pos);
            }
        }
    }
    None
}

/// Parses `.git/HEAD` content into a branch name or detached short SHA.
pub fn parse_head_ref(head_contents: &str) -> String {
    let trimmed = head_contents.trim();
    if let Some(ref_path) = trimmed.strip_prefix("ref:") {
        let r = ref_path.trim();
        return r.strip_prefix("refs/heads/").unwrap_or(r).to_string();
    }
    trimmed.chars().take(12).collect()
}

/// Strictly-async read-only Git repository handle.
pub struct Repository {
    pub workdir: String,
    pub git_dir: String,
    pub common_dir: String,
    pub config: RepoConfig,
    packs: Vec<PackRef>,
    cache: HashMap<Oid, GitObject>,
    cache_order: VecDeque<Oid>,
    cache_bytes: usize,
}

struct PackRef {
    idx_path: String,
    pack_path: String,
    idx_bytes: Vec<u8>,
    pack_bytes: Option<Vec<u8>>,
}

impl Repository {
    /// Opens the repository containing `start_dir` strictly asynchronously.
    pub async fn discover(start_dir: &str) -> Option<Self> {
        let (workdir, git_dir) = find_git_dir(start_dir).await?;
        let common_dir = match std::fs::read_to_string(&join_path(&git_dir, "commondir")).await {
            Ok(rel) if !rel.trim().is_empty() => join_path(&git_dir, rel.trim()),
            _ => git_dir.clone(),
        };
        let mut config = RepoConfig::default();
        if let Some(home) = std::env::var("HOME")
            .ok()
            .filter(|s| !s.is_empty())
            .or_else(|| std::env::var("USERPROFILE").ok().filter(|s| !s.is_empty()))
        {
            if let Ok(global_text) = std::fs::read_to_string(&join_path(&home, ".gitconfig")).await
            {
                let g = RepoConfig::parse(&global_text);
                if g.autocrlf {
                    config.autocrlf = true;
                }
                if g.excludes_file.is_some() {
                    config.excludes_file = g.excludes_file;
                }
            }
        }
        if let Ok(text) = std::fs::read_to_string(&join_path(&common_dir, "config")).await {
            let local = RepoConfig::parse(&text);
            if local.autocrlf {
                config.autocrlf = true;
            }
            if local.excludes_file.is_some() {
                config.excludes_file = local.excludes_file;
            }
        }
        let packs = discover_packs(&common_dir).await;
        Some(Self {
            workdir,
            git_dir,
            common_dir,
            config,
            packs,
            cache: HashMap::new(),
            cache_order: VecDeque::new(),
            cache_bytes: 0,
        })
    }

    /// Returns the short branch name or detached short SHA for `HEAD`.
    pub async fn head_branch_name(&self) -> String {
        match std::fs::read_to_string(&join_path(&self.git_dir, "HEAD")).await {
            Ok(text) => parse_head_ref(&text),
            Err(_) => String::new(),
        }
    }

    /// Resolves `HEAD` to its commit `Oid` (supports symbolic refs and `packed-refs`).
    pub async fn resolve_head_oid(&self) -> Option<Oid> {
        let head = std::fs::read_to_string(&join_path(&self.git_dir, "HEAD"))
            .await
            .ok()?;
        let trimmed = head.trim();
        if let Some(ref_path) = trimmed.strip_prefix("ref:") {
            self.resolve_ref(ref_path.trim()).await
        } else {
            Oid::from_hex(trimmed)
        }
    }

    /// Resolves a ref like `refs/heads/main` against loose refs and `packed-refs`.
    pub async fn resolve_ref(&self, ref_name: &str) -> Option<Oid> {
        let loose_path = join_path(&self.common_dir, ref_name);
        if let Ok(text) = std::fs::read_to_string(&loose_path).await {
            if let Some(oid) = Oid::from_hex(text.trim()) {
                return Some(oid);
            }
        }
        let packed = std::fs::read_to_string(&join_path(&self.common_dir, "packed-refs"))
            .await
            .ok()?;
        for line in packed.lines() {
            let l = line.trim();
            if l.is_empty() || l.starts_with('#') || l.starts_with('^') {
                continue;
            }
            if let Some((hex, name)) = l.split_once(' ') {
                if name.trim() == ref_name {
                    return Oid::from_hex(hex);
                }
            }
        }
        None
    }

    /// Reads and decodes a Git object by `Oid` (byte-bounded LRU cache, loose, then cached pack v2).
    pub async fn read_object(&mut self, oid: Oid) -> Option<GitObject> {
        if let Some(cached) = self.cache.get(&oid).cloned() {
            return Some(cached);
        }
        if let Some(obj) = self.read_loose_object(oid).await {
            self.cache_insert(oid, obj.clone());
            return Some(obj);
        }
        for i in 0..self.packs.len() {
            if let Some(offset) = idx_v2_find_offset(&self.packs[i].idx_bytes, oid) {
                if self.packs[i].pack_bytes.is_none() {
                    let pack_path = self.packs[i].pack_path.clone();
                    if let Ok(bytes) = std::fs::read(&pack_path).await {
                        self.packs[i].pack_bytes = Some(bytes);
                    }
                }
                if let Some(pack_bytes) = self.packs[i].pack_bytes.as_deref() {
                    if let Some(obj) =
                        read_pack_object_at(pack_bytes, &self.packs[i].idx_bytes, offset, 0)
                    {
                        self.cache_insert(oid, obj.clone());
                        return Some(obj);
                    }
                }
            }
        }
        None
    }

    fn cache_insert(&mut self, oid: Oid, obj: GitObject) {
        let obj_bytes = obj.data.len() + 64;
        if let Some(old) = self.cache.remove(&oid) {
            self.cache_bytes = self.cache_bytes.saturating_sub(old.data.len() + 64);
        }
        while (self.cache.len() >= MAX_CACHE_ENTRIES
            || self.cache_bytes + obj_bytes > MAX_CACHE_BYTES)
            && !self.cache_order.is_empty()
        {
            if let Some(evict) = self.cache_order.pop_front() {
                if let Some(old) = self.cache.remove(&evict) {
                    self.cache_bytes = self.cache_bytes.saturating_sub(old.data.len() + 64);
                }
            }
        }
        self.cache_bytes += obj_bytes;
        self.cache.insert(oid, obj);
        self.cache_order.push_back(oid);
    }

    async fn read_loose_object(&self, oid: Oid) -> Option<GitObject> {
        let hex = oid.to_hex();
        let path = join_path(
            &self.common_dir,
            &format!("objects/{}/{}", &hex[..2], &hex[2..]),
        );
        let compressed = std::fs::read(&path).await.ok()?;
        let raw = decompress_to_vec_zlib(&compressed).ok()?;
        let nul = raw.iter().position(|&b| b == 0)?;
        let header = core::str::from_utf8(&raw[..nul]).ok()?;
        let (kind_str, _) = header.split_once(' ')?;
        let kind = ObjectKind::from_name(kind_str)?;
        Some(GitObject {
            kind,
            data: raw[nul + 1..].to_vec(),
        })
    }

    /// Reads the root tree `Oid` for a commit `Oid`.
    pub async fn commit_tree_oid(&mut self, commit_oid: Oid) -> Option<Oid> {
        let obj = self.read_object(commit_oid).await?;
        if obj.kind != ObjectKind::Commit {
            return None;
        }
        let text = core::str::from_utf8(&obj.data).ok()?;
        for line in text.lines() {
            if let Some(rest) = line.strip_prefix("tree ") {
                return Oid::from_hex(rest.trim());
            }
            if line.is_empty() {
                break;
            }
        }
        None
    }

    /// Recursively flattens a tree `Oid` into a map of `repo_rel_path -> (mode, oid)`.
    pub async fn flatten_tree(&mut self, root_tree: Oid) -> HashMap<String, (u32, Oid)> {
        let mut out = HashMap::new();
        let mut stack: Vec<(String, Oid)> = vec![(String::new(), root_tree)];
        while let Some((prefix, tree_oid)) = stack.pop() {
            let Some(obj) = self.read_object(tree_oid).await else {
                continue;
            };
            if obj.kind != ObjectKind::Tree {
                continue;
            }
            for ent in parse_tree(&obj.data) {
                let rel = if prefix.is_empty() {
                    ent.name.clone()
                } else {
                    format!("{prefix}/{}", ent.name)
                };
                if ent.is_dir() {
                    stack.push((rel, ent.oid));
                } else {
                    out.insert(rel, (ent.mode, ent.oid));
                }
            }
        }
        out
    }

    /// Loads `HEAD`'s flattened file map (`rel_path -> (mode, oid)`).
    pub async fn head_files(&mut self) -> HashMap<String, (u32, Oid)> {
        let Some(head_oid) = self.resolve_head_oid().await else {
            return HashMap::new();
        };
        let Some(tree_oid) = self.commit_tree_oid(head_oid).await else {
            return HashMap::new();
        };
        self.flatten_tree(tree_oid).await
    }
}

/// Parses a Git binary tree object payload into `TreeEntry` items.
pub fn parse_tree(data: &[u8]) -> Vec<TreeEntry> {
    let mut entries = Vec::new();
    let mut off = 0usize;
    while off < data.len() {
        let Some(sp) = data[off..].iter().position(|&b| b == b' ') else {
            break;
        };
        let mode_str = core::str::from_utf8(&data[off..off + sp]).unwrap_or("0");
        let mode = u32::from_str_radix(mode_str, 8).unwrap_or(0);
        off += sp + 1;
        let Some(nul) = data[off..].iter().position(|&b| b == 0) else {
            break;
        };
        let name = String::from_utf8_lossy(&data[off..off + nul]).into_owned();
        off += nul + 1;
        if off + 20 > data.len() {
            break;
        }
        let mut oid_bytes = [0u8; 20];
        oid_bytes.copy_from_slice(&data[off..off + 20]);
        off += 20;
        entries.push(TreeEntry {
            mode,
            name,
            oid: Oid(oid_bytes),
        });
    }
    entries
}

async fn discover_packs(common_dir: &str) -> Vec<PackRef> {
    let pack_dir = join_path(common_dir, "objects/pack");
    let Ok(rd) = std::fs::read_dir(&pack_dir).await else {
        return Vec::new();
    };
    let mut packs = Vec::new();
    for ent in rd.flatten() {
        let name = ent.file_name().to_string();
        if let Some(stem) = name.strip_suffix(".idx") {
            let idx_path = join_path(&pack_dir, &name);
            let pack_path = join_path(&pack_dir, &format!("{stem}.pack"));
            if let Ok(idx_bytes) = std::fs::read(&idx_path).await {
                if idx_bytes.len() >= 1032 && &idx_bytes[0..4] == b"\xfftOc" {
                    packs.push(PackRef {
                        idx_path,
                        pack_path,
                        idx_bytes,
                        pack_bytes: None,
                    });
                }
            }
        }
    }
    let _ = packs.iter().map(|p| &p.idx_path).count();
    packs
}

/// Binary-searches a Git pack index v2 (`.idx`) for `oid` and returns its pack byte offset.
fn idx_v2_find_offset(idx: &[u8], oid: Oid) -> Option<u64> {
    if idx.len() < 8 + 256 * 4 || &idx[0..4] != b"\xfftOc" {
        return None;
    }
    let ver = read_u32_be(idx, 4)?;
    if ver != 2 {
        return None;
    }
    let fanout_off = 8usize;
    let first = oid.0[0] as usize;
    let start = if first == 0 {
        0
    } else {
        read_u32_be(idx, fanout_off + (first - 1) * 4)? as usize
    };
    let end = read_u32_be(idx, fanout_off + first * 4)? as usize;
    let total = read_u32_be(idx, fanout_off + 255 * 4)? as usize;

    let oid_table = fanout_off + 256 * 4;
    let crc_table = oid_table + total * 20;
    let off32_table = crc_table + total * 4;
    let off64_table = off32_table + total * 4;

    let mut lo = start;
    let mut hi = end;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let entry_off = oid_table + mid * 20;
        let slice = idx.get(entry_off..entry_off + 20)?;
        match slice.cmp(&oid.0) {
            core::cmp::Ordering::Equal => {
                let raw_off = read_u32_be(idx, off32_table + mid * 4)?;
                if (raw_off & 0x8000_0000) == 0 {
                    return Some(raw_off as u64);
                }
                let idx64 = (raw_off & 0x7FFF_FFFF) as usize;
                let s64 = idx.get(off64_table + idx64 * 8..off64_table + (idx64 + 1) * 8)?;
                return Some(u64::from_be_bytes([
                    s64[0], s64[1], s64[2], s64[3], s64[4], s64[5], s64[6], s64[7],
                ]));
            }
            core::cmp::Ordering::Less => lo = mid + 1,
            core::cmp::Ordering::Greater => hi = mid,
        }
    }
    None
}

/// Decodes one object from a Git packfile v2 at `offset` (handles `OFS_DELTA` and `REF_DELTA`).
fn read_pack_object_at(pack: &[u8], idx: &[u8], offset: u64, depth: usize) -> Option<GitObject> {
    if depth > 16 {
        return None;
    }
    let mut pos = offset as usize;
    let first = *pack.get(pos)?;
    pos += 1;
    let obj_type = (first >> 4) & 0x7;
    let mut _size = (first & 0x0F) as usize;
    let mut shift = 4;
    let mut b = first;
    while (b & 0x80) != 0 {
        b = *pack.get(pos)?;
        pos += 1;
        _size |= ((b & 0x7F) as usize) << shift;
        shift += 7;
    }

    match obj_type {
        1 => Some(GitObject {
            kind: ObjectKind::Commit,
            data: decompress_to_vec_zlib(&pack[pos..]).ok()?,
        }),
        2 => Some(GitObject {
            kind: ObjectKind::Tree,
            data: decompress_to_vec_zlib(&pack[pos..]).ok()?,
        }),
        3 => Some(GitObject {
            kind: ObjectKind::Blob,
            data: decompress_to_vec_zlib(&pack[pos..]).ok()?,
        }),
        4 => Some(GitObject {
            kind: ObjectKind::Tag,
            data: decompress_to_vec_zlib(&pack[pos..]).ok()?,
        }),
        6 => {
            // OBJ_OFS_DELTA
            let mut db = *pack.get(pos)?;
            pos += 1;
            let mut rel_off = (db & 0x7F) as u64;
            while (db & 0x80) != 0 {
                db = *pack.get(pos)?;
                pos += 1;
                rel_off = ((rel_off + 1) << 7) | ((db & 0x7F) as u64);
            }
            let base_off = offset.checked_sub(rel_off)?;
            let base = read_pack_object_at(pack, idx, base_off, depth + 1)?;
            let delta = decompress_to_vec_zlib(&pack[pos..]).ok()?;
            let patched = apply_pack_delta(&base.data, &delta)?;
            Some(GitObject {
                kind: base.kind,
                data: patched,
            })
        }
        7 => {
            // OBJ_REF_DELTA
            let base_slice = pack.get(pos..pos + 20)?;
            let mut base_bytes = [0u8; 20];
            base_bytes.copy_from_slice(base_slice);
            pos += 20;
            let base_off = idx_v2_find_offset(idx, Oid(base_bytes))?;
            let base = read_pack_object_at(pack, idx, base_off, depth + 1)?;
            let delta = decompress_to_vec_zlib(&pack[pos..]).ok()?;
            let patched = apply_pack_delta(&base.data, &delta)?;
            Some(GitObject {
                kind: base.kind,
                data: patched,
            })
        }
        _ => None,
    }
}

fn apply_pack_delta(base: &[u8], delta: &[u8]) -> Option<Vec<u8>> {
    let (_src_len, mut pos) = read_delta_varint(delta, 0)?;
    let (dst_len, next) = read_delta_varint(delta, pos)?;
    pos = next;
    let mut out = Vec::with_capacity(dst_len);

    while pos < delta.len() {
        let cmd = delta[pos];
        pos += 1;
        if (cmd & 0x80) != 0 {
            let mut cp_off = 0usize;
            let mut cp_len = 0usize;
            if (cmd & 0x01) != 0 {
                cp_off |= *delta.get(pos)? as usize;
                pos += 1;
            }
            if (cmd & 0x02) != 0 {
                cp_off |= (*delta.get(pos)? as usize) << 8;
                pos += 1;
            }
            if (cmd & 0x04) != 0 {
                cp_off |= (*delta.get(pos)? as usize) << 16;
                pos += 1;
            }
            if (cmd & 0x08) != 0 {
                cp_off |= (*delta.get(pos)? as usize) << 24;
                pos += 1;
            }
            if (cmd & 0x10) != 0 {
                cp_len |= *delta.get(pos)? as usize;
                pos += 1;
            }
            if (cmd & 0x20) != 0 {
                cp_len |= (*delta.get(pos)? as usize) << 8;
                pos += 1;
            }
            if (cmd & 0x40) != 0 {
                cp_len |= (*delta.get(pos)? as usize) << 16;
                pos += 1;
            }
            if cp_len == 0 {
                cp_len = 0x10000;
            }
            let slice = base.get(cp_off..cp_off.checked_add(cp_len)?)?;
            out.extend_from_slice(slice);
        } else if cmd != 0 {
            let n = cmd as usize;
            let slice = delta.get(pos..pos.checked_add(n)?)?;
            out.extend_from_slice(slice);
            pos += n;
        } else {
            return None;
        }
    }
    Some(out)
}

fn read_delta_varint(data: &[u8], mut pos: usize) -> Option<(usize, usize)> {
    let mut val = 0usize;
    let mut shift = 0;
    loop {
        let b = *data.get(pos)?;
        pos += 1;
        val |= ((b & 0x7F) as usize) << shift;
        if (b & 0x80) == 0 {
            return Some((val, pos));
        }
        shift += 7;
    }
}

#[inline]
fn read_u32_be(data: &[u8], off: usize) -> Option<u32> {
    let s = data.get(off..off + 4)?;
    Some(u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
}
