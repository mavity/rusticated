//! Full-screen Git Commit Metadata Editor overlay ported from Go
//! `kabibi/ui/filemanager/git_commit_editor.go`, backed by lifted async `gix-*`
//! and real composed `TextInput` widgets with live hardware cursor and selection.

use std::collections::{HashMap, HashSet, VecDeque};
use std::rc::Rc;

use gix_fs::AsyncIterator;
use gix_object::{FindExt, Write, WriteTo};

use crate::ui::git_navigator::{GitNavCommit, GitRefKind};
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, Terminal, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};
use crate::ui::widgets::{TextInput, TextInputStyles};

const COLOR_CE_BG: Color = Color(0x000078);
const COLOR_CE_HEADER_BG: Color = Color(0xFFD700);
const COLOR_CE_HEADER_FG: Color = Color(0x000080);
const COLOR_CE_LABEL: Color = Color(0x94A3B8);
const COLOR_CE_TEXT: Color = Color(0xE6EDF7);
const COLOR_CE_FIELD_BG: Color = Color(0x00004E);
const COLOR_CE_FOCUS_BG: Color = Color(0x005F87);
const COLOR_CE_HEAD_BG: Color = Color(0x16A34A);
const COLOR_CE_AMBER_BG: Color = Color(0xD97706);
const COLOR_CE_WARN_BG: Color = Color(0xB91C1C);
const COLOR_CE_WARN_FG: Color = Color(0xFFFFFF);
const COLOR_CE_STATUS_BG: Color = Color(0x3A3A3A);
const COLOR_CE_ADDED: Color = Color(0x4ADE80);
const COLOR_CE_MODIFIED: Color = Color(0xFACC15);
const COLOR_CE_DELETED: Color = Color(0xF87171);

/// Focusable logical slots in `GitCommitEditor`.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum CommitField {
    Refs,
    Message,
    AuthorName,
    AuthorEmail,
    AuthorTime,
    SyncToggle,
    CommitterName,
    CommitterEmail,
    CommitterTime,
    ChangedFiles,
}

/// Outcome returned by `GitCommitEditor::handle_ui_event`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CommitEditorOutcome {
    Continue,
    Close,
    SaveRewrite,
    SaveAndClose,
    OpenFileDiff {
        repo_dir: String,
        commit_oid: String,
        parent_oid: Option<String>,
        file_path: String,
    },
}

fn commit_input_styles() -> TextInputStyles {
    TextInputStyles {
        text: Style::new(COLOR_CE_TEXT, COLOR_CE_FIELD_BG, 0),
        focused: Style::new(Color(0xFFFFFF), COLOR_CE_FOCUS_BG, 0),
        selected: Style::new(Color(0x000040), Color(0xFFD700), 0),
        overflow: Style::new(Color(0xFFD700), COLOR_CE_FIELD_BG, CHAR_BOLD),
        background: Style::new(COLOR_CE_TEXT, COLOR_CE_FIELD_BG, 0),
    }
}

fn make_commit_input(initial: &str, multiline: bool) -> TextInput {
    let mut ti = TextInput::new(initial);
    ti.styles = commit_input_styles();
    ti.allow_newlines = multiline;
    ti.max_lines = if multiline { 4 } else { 1 };
    ti
}

/// Full-screen commit metadata & ref editor overlay using real `TextInput` widgets.
pub struct GitCommitEditor {
    pub repo_dir: String,
    pub commit_oid: String,
    pub short_oid: String,
    pub parent_oid: Option<String>,
    pub parents: Vec<String>,
    pub is_head: bool,
    pub rewrites_count: usize,

    pub message_input: TextInput,
    pub author_name_input: TextInput,
    pub author_email_input: TextInput,
    pub author_time_input: TextInput,
    pub sync_committer: bool,
    pub committer_name_input: TextInput,
    pub committer_email_input: TextInput,
    pub committer_time_input: TextInput,

    orig_message: String,
    orig_author_name: String,
    orig_author_email: String,
    orig_author_time: String,
    orig_committer_name: String,
    orig_committer_email: String,
    orig_committer_time: String,

    pub branch_chips: Vec<String>,
    pub tag_chips: Vec<String>,
    pub added_branches: Vec<String>,
    pub removed_branches: Vec<String>,
    pub added_tags: Vec<String>,
    pub removed_tags: Vec<String>,
    pub chip_idx: usize,
    /// Inline `TextInput` when adding a new branch (`false`) or tag (`true`).
    pub add_ref_input: Option<(bool, TextInput)>,

    pub changed_files: Vec<(char, String)>,
    pub focus_field: CommitField,
    pub selected_file_idx: usize,
    pub dirty: bool,
    pub confirm_close: bool,
    pub status_msg: String,
    child_vt: Terminal,
}

impl GitCommitEditor {
    pub fn from_commit(
        repo_dir: String,
        commit: &GitNavCommit,
        is_head: bool,
        rewrites_count: usize,
    ) -> Self {
        let mut message = commit.subject.clone();
        if !commit.body.is_empty() {
            message.push_str("\n\n");
            message.push_str(&commit.body);
        }
        let mut branch_chips = Vec::new();
        let mut tag_chips = Vec::new();
        for r in &commit.refs {
            match r.kind {
                GitRefKind::Branch => branch_chips.push(r.name.clone()),
                GitRefKind::Tag => tag_chips.push(r.name.clone()),
                GitRefKind::Head => {}
            }
        }
        let mut changed_files = Vec::new();
        for p in &commit.added {
            changed_files.push(('A', p.clone()));
        }
        for p in &commit.updated {
            changed_files.push(('M', p.clone()));
        }
        for p in &commit.deleted {
            changed_files.push(('D', p.clone()));
        }
        let sync_committer = commit.author_name == commit.committer_name
            && commit.author_email == commit.committer_email
            && commit.author_time == commit.committer_time;

        Self {
            repo_dir,
            commit_oid: commit.oid_hex.clone(),
            short_oid: commit.short_oid.clone(),
            parent_oid: commit.parents.first().cloned(),
            parents: commit.parents.clone(),
            is_head,
            rewrites_count,
            message_input: make_commit_input(&message, true),
            author_name_input: make_commit_input(&commit.author_name, false),
            author_email_input: make_commit_input(&commit.author_email, false),
            author_time_input: make_commit_input(&commit.author_time, false),
            sync_committer,
            committer_name_input: make_commit_input(&commit.committer_name, false),
            committer_email_input: make_commit_input(&commit.committer_email, false),
            committer_time_input: make_commit_input(&commit.committer_time, false),
            orig_message: message,
            orig_author_name: commit.author_name.clone(),
            orig_author_email: commit.author_email.clone(),
            orig_author_time: commit.author_time.clone(),
            orig_committer_name: commit.committer_name.clone(),
            orig_committer_email: commit.committer_email.clone(),
            orig_committer_time: commit.committer_time.clone(),
            branch_chips,
            tag_chips,
            added_branches: Vec::new(),
            removed_branches: Vec::new(),
            added_tags: Vec::new(),
            removed_tags: Vec::new(),
            chip_idx: 0,
            add_ref_input: None,
            changed_files,
            focus_field: CommitField::Message,
            selected_file_idx: 0,
            dirty: false,
            confirm_close: false,
            status_msg: String::new(),
            child_vt: Terminal::new(80, 8),
        }
    }

    fn visible_fields(&self) -> Vec<CommitField> {
        let mut fields = vec![
            CommitField::Refs,
            CommitField::Message,
            CommitField::AuthorName,
            CommitField::AuthorEmail,
            CommitField::AuthorTime,
            CommitField::SyncToggle,
        ];
        if !self.sync_committer {
            fields.push(CommitField::CommitterName);
            fields.push(CommitField::CommitterEmail);
            fields.push(CommitField::CommitterTime);
        }
        fields.push(CommitField::ChangedFiles);
        fields
    }

    fn step_focus(&mut self, delta: isize) {
        let fields = self.visible_fields();
        let cur = fields
            .iter()
            .position(|&f| f == self.focus_field)
            .unwrap_or(0) as isize;
        let next = (cur + delta).rem_euclid(fields.len() as isize) as usize;
        self.focus_field = fields[next];
    }

    fn recompute_dirty(&mut self) {
        let eff_cn = if self.sync_committer {
            self.author_name_input.value()
        } else {
            self.committer_name_input.value()
        };
        let eff_ce = if self.sync_committer {
            self.author_email_input.value()
        } else {
            self.committer_email_input.value()
        };
        let eff_ct = if self.sync_committer {
            self.author_time_input.value()
        } else {
            self.committer_time_input.value()
        };
        self.dirty = self.message_input.value() != self.orig_message
            || self.author_name_input.value() != self.orig_author_name
            || self.author_email_input.value() != self.orig_author_email
            || self.author_time_input.value() != self.orig_author_time
            || eff_cn != self.orig_committer_name
            || eff_ce != self.orig_committer_email
            || eff_ct != self.orig_committer_time
            || !self.added_branches.is_empty()
            || !self.removed_branches.is_empty()
            || !self.added_tags.is_empty()
            || !self.removed_tags.is_empty();
    }

    fn total_chips(&self) -> usize {
        self.branch_chips.len() + self.tag_chips.len() + 2
    }

    pub fn handle_ui_event(&mut self, ev: &Event) -> CommitEditorOutcome {
        // Inline `[+ branch]` / `[+ tag]` TextInput modal takes priority when open.
        if let Some((is_tag, mut inp)) = self.add_ref_input.take() {
            if let Event::Key(ke) = ev {
                match ke.code {
                    KeyCode::Esc => {
                        return CommitEditorOutcome::Continue;
                    }
                    KeyCode::Enter => {
                        let name = inp.value().trim().to_string();
                        if !name.is_empty() {
                            if is_tag {
                                if !self.tag_chips.contains(&name) {
                                    self.tag_chips.push(name.clone());
                                    self.added_tags.push(name);
                                }
                            } else if !self.branch_chips.contains(&name) {
                                self.branch_chips.push(name.clone());
                                self.added_branches.push(name);
                            }
                            self.recompute_dirty();
                        }
                        return CommitEditorOutcome::Continue;
                    }
                    _ => {}
                }
            }
            inp.handle_event(ev);
            self.add_ref_input = Some((is_tag, inp));
            return CommitEditorOutcome::Continue;
        }

        if let Event::Key(ke) = ev {
            if self.confirm_close {
                match ke.code {
                    KeyCode::Char('y' | 'Y') | KeyCode::F(2) => {
                        self.confirm_close = false;
                        return CommitEditorOutcome::SaveAndClose;
                    }
                    KeyCode::Char('n' | 'N') => return CommitEditorOutcome::Close,
                    KeyCode::Char('c' | 'C') | KeyCode::Esc => {
                        self.confirm_close = false;
                    }
                    _ => {}
                }
                return CommitEditorOutcome::Continue;
            }

            match ke.code {
                KeyCode::F(2) => return CommitEditorOutcome::SaveRewrite,
                KeyCode::Char('s') if ke.mods.ctrl && !ke.mods.alt => {
                    return CommitEditorOutcome::SaveRewrite;
                }
                KeyCode::Esc | KeyCode::F(10) => {
                    if self.dirty {
                        self.confirm_close = true;
                        return CommitEditorOutcome::Continue;
                    }
                    return CommitEditorOutcome::Close;
                }
                KeyCode::Char('q') if ke.mods.ctrl && !ke.mods.alt => {
                    if self.dirty {
                        self.confirm_close = true;
                        return CommitEditorOutcome::Continue;
                    }
                    return CommitEditorOutcome::Close;
                }
                KeyCode::Tab => {
                    self.step_focus(1);
                    return CommitEditorOutcome::Continue;
                }
                KeyCode::BackTab => {
                    self.step_focus(-1);
                    return CommitEditorOutcome::Continue;
                }
                _ => {}
            }
        }

        match self.focus_field {
            CommitField::Refs => {
                if let Event::Key(ke) = ev {
                    let total = self.total_chips();
                    match ke.code {
                        KeyCode::Left => {
                            self.chip_idx = self.chip_idx.saturating_sub(1);
                        }
                        KeyCode::Right => {
                            if self.chip_idx + 1 < total {
                                self.chip_idx += 1;
                            }
                        }
                        KeyCode::Backspace | KeyCode::Delete => {
                            let blen = self.branch_chips.len();
                            let tlen = self.tag_chips.len();
                            if self.chip_idx < blen {
                                let removed = self.branch_chips.remove(self.chip_idx);
                                if let Some(pos) =
                                    self.added_branches.iter().position(|x| x == &removed)
                                {
                                    self.added_branches.remove(pos);
                                } else {
                                    self.removed_branches.push(removed);
                                }
                                self.chip_idx = self.chip_idx.min(self.total_chips().saturating_sub(1));
                                self.recompute_dirty();
                            } else if self.chip_idx < blen + tlen {
                                let removed = self.tag_chips.remove(self.chip_idx - blen);
                                if let Some(pos) =
                                    self.added_tags.iter().position(|x| x == &removed)
                                {
                                    self.added_tags.remove(pos);
                                } else {
                                    self.removed_tags.push(removed);
                                }
                                self.chip_idx = self.chip_idx.min(self.total_chips().saturating_sub(1));
                                self.recompute_dirty();
                            }
                        }
                        KeyCode::Enter | KeyCode::Char(' ') => {
                            let blen = self.branch_chips.len();
                            let tlen = self.tag_chips.len();
                            if self.chip_idx == blen + tlen {
                                let mut ti = make_commit_input("", false);
                                ti.placeholder = String::from("new branch name");
                                self.add_ref_input = Some((false, ti));
                            } else if self.chip_idx == blen + tlen + 1 {
                                let mut ti = make_commit_input("", false);
                                ti.placeholder = String::from("new tag name");
                                self.add_ref_input = Some((true, ti));
                            }
                        }
                        _ => {}
                    }
                }
            }
            CommitField::Message => {
                self.message_input.handle_event(ev);
                self.recompute_dirty();
            }
            CommitField::AuthorName => {
                self.author_name_input.handle_event(ev);
                if self.sync_committer {
                    let v = self.author_name_input.value();
                    self.committer_name_input.set_value(&v);
                }
                self.recompute_dirty();
            }
            CommitField::AuthorEmail => {
                self.author_email_input.handle_event(ev);
                if self.sync_committer {
                    let v = self.author_email_input.value();
                    self.committer_email_input.set_value(&v);
                }
                self.recompute_dirty();
            }
            CommitField::AuthorTime => {
                self.author_time_input.handle_event(ev);
                if self.sync_committer {
                    let v = self.author_time_input.value();
                    self.committer_time_input.set_value(&v);
                }
                self.recompute_dirty();
            }
            CommitField::SyncToggle => {
                if let Event::Key(ke) = ev {
                    if matches!(ke.code, KeyCode::Char(' ') | KeyCode::Enter) {
                        self.sync_committer = !self.sync_committer;
                        if self.sync_committer {
                            let an = self.author_name_input.value();
                            let ae = self.author_email_input.value();
                            let at = self.author_time_input.value();
                            self.committer_name_input.set_value(&an);
                            self.committer_email_input.set_value(&ae);
                            self.committer_time_input.set_value(&at);
                        }
                        self.recompute_dirty();
                    }
                }
            }
            CommitField::CommitterName => {
                self.committer_name_input.handle_event(ev);
                self.recompute_dirty();
            }
            CommitField::CommitterEmail => {
                self.committer_email_input.handle_event(ev);
                self.recompute_dirty();
            }
            CommitField::CommitterTime => {
                self.committer_time_input.handle_event(ev);
                self.recompute_dirty();
            }
            CommitField::ChangedFiles => {
                if let Event::Key(ke) = ev {
                    match ke.code {
                        KeyCode::Up => {
                            self.selected_file_idx = self.selected_file_idx.saturating_sub(1);
                        }
                        KeyCode::Down => {
                            if !self.changed_files.is_empty() {
                                self.selected_file_idx =
                                    (self.selected_file_idx + 1).min(self.changed_files.len() - 1);
                            }
                        }
                        KeyCode::Enter => {
                            if let Some((_, path)) = self.changed_files.get(self.selected_file_idx)
                            {
                                return CommitEditorOutcome::OpenFileDiff {
                                    repo_dir: self.repo_dir.clone(),
                                    commit_oid: self.commit_oid.clone(),
                                    parent_oid: self.parent_oid.clone(),
                                    file_path: path.clone(),
                                };
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        CommitEditorOutcome::Continue
    }

    /// Rewrites the target commit in `gix-odb`, topologically rewrites ALL descendant commits
    /// across all local branches (`refs/heads/*`) and detached `HEAD`, and applies any queued
    /// branch/tag additions or deletions strictly asynchronously.
    pub async fn save_rewrite(&mut self) -> Result<String, String> {
        self.recompute_dirty();
        if !self.dirty {
            self.status_msg = String::from("No changes to save");
            return Ok(self.commit_oid.clone());
        }

        let (git_path, _) = gix_discover::upwards(std::path::Path::new(&self.repo_dir))
            .await
            .map_err(|e| format!("open repo: {e}"))?;
        let (git_dir, _) = git_path.into_repository_and_work_tree_directories();
        let store = gix_odb::Store::at_opts(
            git_dir.join("objects"),
            gix_hash::Kind::Sha1,
            &mut std::iter::empty(),
            gix_odb::store::init::Options {
                current_dir: Some(std::path::PathBuf::from(&self.repo_dir)),
                ..Default::default()
            },
        )
        .await
        .map_err(|e| format!("open odb: {e}"))?;
        let odb: gix_odb::Handle = Rc::new(store).to_handle().into();
        let target_oid = gix_hash::ObjectId::from_hex(self.commit_oid.as_bytes())
            .map_err(|e| format!("invalid oid: {e}"))?;

        let mut buf = Vec::new();
        let orig = odb
            .find_commit(&target_oid, &mut buf)
            .await
            .map_err(|e| format!("find commit: {e}"))?;

        let orig_auth_time = orig
            .author()
            .ok()
            .and_then(|a| a.time().ok())
            .unwrap_or_else(gix_date::Time::now_utc);
        let orig_comm_time = orig
            .committer()
            .ok()
            .and_then(|c| c.time().ok())
            .unwrap_or(orig_auth_time);

        let parsed_auth_time =
            parse_git_time_or(&self.author_time_input.value(), orig_auth_time);
        let parsed_comm_time =
            parse_git_time_or(&self.committer_time_input.value(), orig_comm_time);

        let author = gix_actor::Signature {
            name: bstr::BString::from(self.author_name_input.value().as_bytes()),
            email: bstr::BString::from(self.author_email_input.value().as_bytes()),
            time: parsed_auth_time,
        };
        let committer = if self.sync_committer {
            author.clone()
        } else {
            gix_actor::Signature {
                name: bstr::BString::from(self.committer_name_input.value().as_bytes()),
                email: bstr::BString::from(self.committer_email_input.value().as_bytes()),
                time: parsed_comm_time,
            }
        };

        let msg_val = self.message_input.value();
        let owned = gix_object::Commit {
            tree: orig.tree(),
            parents: orig.parents().collect(),
            author,
            committer,
            encoding: orig.encoding.map(|e| e.to_owned()),
            message: bstr::BString::from(msg_val.as_bytes()),
            extra_headers: orig
                .extra_headers
                .iter()
                .map(|(k, v)| ((*k).to_owned(), v.as_ref().to_owned()))
                .collect(),
        };

        let mut payload = Vec::new();
        owned
            .write_to(&mut payload)
            .await
            .map_err(|e| format!("encode commit: {e}"))?;
        let new_target_oid = odb
            .write_buf(gix_object::Kind::Commit, &payload)
            .await
            .map_err(|e| format!("write commit: {e}"))?;

        let refs = gix_ref::file::Store::at(git_dir.clone(), gix_hash::Kind::Sha1);
        let mut oid_map: HashMap<gix_hash::ObjectId, gix_hash::ObjectId> = HashMap::new();
        oid_map.insert(target_oid, new_target_oid);

        // Collect all local branch refs (`refs/heads/*`) + detached HEAD.
        let mut branch_tips: Vec<(gix_ref::FullName, gix_hash::ObjectId)> = Vec::new();
        if let Ok(platform) = refs.iter() {
            if let Ok(mut iter) = platform.all().await {
                while let Some(Ok(r)) = iter.next().await {
                    if r.name.as_bstr().starts_with(b"refs/heads/") {
                        if let gix_ref::Target::Object(id) = r.target {
                            branch_tips.push((r.name, id));
                        }
                    }
                }
            }
        }
        let mut detached_head_tip: Option<gix_hash::ObjectId> = None;
        if let Ok(head_ref) = refs.find("HEAD").await {
            if let gix_ref::Target::Object(id) = head_ref.target {
                detached_head_tip = Some(id);
            }
        }

        // BFS backwards from all tips to discover commits and identify all descendants of `target_oid`.
        let mut parents_of: HashMap<gix_hash::ObjectId, Vec<gix_hash::ObjectId>> = HashMap::new();
        let mut queue: VecDeque<gix_hash::ObjectId> = VecDeque::new();
        for (_, tip) in &branch_tips {
            if !parents_of.contains_key(tip) {
                queue.push_back(*tip);
            }
        }
        if let Some(tip) = detached_head_tip {
            if !parents_of.contains_key(&tip) {
                queue.push_back(tip);
            }
        }
        let mut visited: HashSet<gix_hash::ObjectId> = HashSet::new();
        while let Some(cur) = queue.pop_front() {
            if !visited.insert(cur) {
                continue;
            }
            let mut cbuf = Vec::new();
            let Ok(c) = odb.find_commit(&cur, &mut cbuf).await else {
                continue;
            };
            let ps: Vec<gix_hash::ObjectId> = c.parents().collect();
            for &p in &ps {
                if !visited.contains(&p) {
                    queue.push_back(p);
                }
            }
            parents_of.insert(cur, ps);
        }

        // Memoized check: does `oid` descend from `target_oid`?
        let mut is_descendant: HashMap<gix_hash::ObjectId, bool> = HashMap::new();
        is_descendant.insert(target_oid, true);
        fn check_desc(
            oid: gix_hash::ObjectId,
            parents_of: &HashMap<gix_hash::ObjectId, Vec<gix_hash::ObjectId>>,
            memo: &mut HashMap<gix_hash::ObjectId, bool>,
        ) -> bool {
            if let Some(&v) = memo.get(&oid) {
                return v;
            }
            let mut res = false;
            if let Some(ps) = parents_of.get(&oid) {
                for &p in ps {
                    if check_desc(p, parents_of, memo) {
                        res = true;
                        break;
                    }
                }
            }
            memo.insert(oid, res);
            res
        }
        let all_nodes: Vec<gix_hash::ObjectId> = parents_of.keys().copied().collect();
        for node in &all_nodes {
            check_desc(*node, &parents_of, &mut is_descendant);
        }

        // Topological sort of strict descendants (parents before children).
        let descendants: HashSet<gix_hash::ObjectId> = is_descendant
            .iter()
            .filter(|&(&id, &yes)| yes && id != target_oid)
            .map(|(&id, _)| id)
            .collect();
        let mut topo: Vec<gix_hash::ObjectId> = Vec::with_capacity(descendants.len());
        let mut done: HashSet<gix_hash::ObjectId> = HashSet::new();
        done.insert(target_oid);
        let mut remaining: Vec<gix_hash::ObjectId> = descendants.iter().copied().collect();
        while !remaining.is_empty() {
            let before = remaining.len();
            let mut next_rem = Vec::new();
            for id in remaining {
                let ready = parents_of
                    .get(&id)
                    .map(|ps| {
                        ps.iter()
                            .all(|p| !descendants.contains(p) || done.contains(p))
                    })
                    .unwrap_or(true);
                if ready {
                    done.insert(id);
                    topo.push(id);
                } else {
                    next_rem.push(id);
                }
            }
            if next_rem.len() == before {
                break;
            }
            remaining = next_rem;
        }

        // Rewrite each descendant commit in topological order.
        let mut rewritten_total = 1usize;
        for old_id in topo {
            let mut cbuf = Vec::new();
            let Ok(c) = odb.find_commit(&old_id, &mut cbuf).await else {
                continue;
            };
            let a_sig = c.author().map_err(|e| format!("author: {e}"))?;
            let c_sig = c.committer().map_err(|e| format!("committer: {e}"))?;
            let a_time = a_sig.time().unwrap_or_else(|_| gix_date::Time::now_utc());
            let c_time = c_sig.time().unwrap_or(a_time);
            let rewritten = gix_object::Commit {
                tree: c.tree(),
                parents: c
                    .parents()
                    .map(|p| oid_map.get(&p).copied().unwrap_or(p))
                    .collect(),
                author: gix_actor::Signature {
                    name: a_sig.name.to_owned(),
                    email: a_sig.email.to_owned(),
                    time: a_time,
                },
                committer: gix_actor::Signature {
                    name: c_sig.name.to_owned(),
                    email: c_sig.email.to_owned(),
                    time: c_time,
                },
                encoding: c.encoding.map(|e| e.to_owned()),
                message: c.message.to_owned(),
                extra_headers: c
                    .extra_headers
                    .iter()
                    .map(|(k, v)| ((*k).to_owned(), v.as_ref().to_owned()))
                    .collect(),
            };
            let mut pbuf = Vec::new();
            rewritten
                .write_to(&mut pbuf)
                .await
                .map_err(|e| format!("encode descendant: {e}"))?;
            let new_id = odb
                .write_buf(gix_object::Kind::Commit, &pbuf)
                .await
                .map_err(|e| format!("write descendant: {e}"))?;
            oid_map.insert(old_id, new_id);
            rewritten_total += 1;
        }

        // Build atomic ref transaction for all affected local branches, detached HEAD, and chip CRUD.
        let mut ref_edits: Vec<gix_ref::transaction::RefEdit> = Vec::new();
        for (name, old_tip) in branch_tips {
            if let Some(&new_tip) = oid_map.get(&old_tip) {
                if new_tip != old_tip {
                    ref_edits.push(gix_ref::transaction::RefEdit {
                        change: gix_ref::transaction::Change::Update {
                            log: gix_ref::transaction::LogChange::default(),
                            expected: gix_ref::transaction::PreviousValue::Any,
                            new: gix_ref::Target::Object(new_tip),
                        },
                        name,
                        deref: false,
                    });
                }
            }
        }
        if let Some(old_tip) = detached_head_tip {
            if let Some(&new_tip) = oid_map.get(&old_tip) {
                if new_tip != old_tip {
                    if let Ok(head_name) = gix_ref::FullName::try_from("HEAD") {
                        ref_edits.push(gix_ref::transaction::RefEdit {
                            change: gix_ref::transaction::Change::Update {
                                log: gix_ref::transaction::LogChange::default(),
                                expected: gix_ref::transaction::PreviousValue::Any,
                                new: gix_ref::Target::Object(new_tip),
                            },
                            name: head_name,
                            deref: false,
                        });
                    }
                }
            }
        }
        for b in &self.added_branches {
            if let Ok(name) = gix_ref::FullName::try_from(format!("refs/heads/{b}")) {
                ref_edits.push(gix_ref::transaction::RefEdit {
                    change: gix_ref::transaction::Change::Update {
                        log: gix_ref::transaction::LogChange::default(),
                        expected: gix_ref::transaction::PreviousValue::Any,
                        new: gix_ref::Target::Object(new_target_oid),
                    },
                    name,
                    deref: false,
                });
            }
        }
        for b in &self.removed_branches {
            if let Ok(name) = gix_ref::FullName::try_from(format!("refs/heads/{b}")) {
                ref_edits.push(gix_ref::transaction::RefEdit {
                    change: gix_ref::transaction::Change::Delete {
                        expected: gix_ref::transaction::PreviousValue::Any,
                        log: gix_ref::transaction::RefLog::AndReference,
                    },
                    name,
                    deref: false,
                });
            }
        }
        for t in &self.added_tags {
            if let Ok(name) = gix_ref::FullName::try_from(format!("refs/tags/{t}")) {
                ref_edits.push(gix_ref::transaction::RefEdit {
                    change: gix_ref::transaction::Change::Update {
                        log: gix_ref::transaction::LogChange::default(),
                        expected: gix_ref::transaction::PreviousValue::Any,
                        new: gix_ref::Target::Object(new_target_oid),
                    },
                    name,
                    deref: false,
                });
            }
        }
        for t in &self.removed_tags {
            if let Ok(name) = gix_ref::FullName::try_from(format!("refs/tags/{t}")) {
                ref_edits.push(gix_ref::transaction::RefEdit {
                    change: gix_ref::transaction::Change::Delete {
                        expected: gix_ref::transaction::PreviousValue::Any,
                        log: gix_ref::transaction::RefLog::AndReference,
                    },
                    name,
                    deref: false,
                });
            }
        }

        if !ref_edits.is_empty() {
            refs.transaction()
                .prepare(
                    ref_edits,
                    gix_lock::acquire::Fail::Immediately,
                    gix_lock::acquire::Fail::Immediately,
                )
                .await
                .map_err(|e| format!("prepare ref update: {e}"))?
                .commit(None)
                .await
                .map_err(|e| format!("commit ref update: {e}"))?;
        }

        self.commit_oid = new_target_oid.to_string();
        self.short_oid = self.commit_oid[..self.commit_oid.len().min(7)].to_string();
        self.orig_message = msg_val;
        self.orig_author_name = self.author_name_input.value();
        self.orig_author_email = self.author_email_input.value();
        self.orig_author_time = self.author_time_input.value();
        self.orig_committer_name = self.committer_name_input.value();
        self.orig_committer_email = self.committer_email_input.value();
        self.orig_committer_time = self.committer_time_input.value();
        self.added_branches.clear();
        self.removed_branches.clear();
        self.added_tags.clear();
        self.removed_tags.clear();
        self.dirty = false;
        self.status_msg = format!(
            "Rewrote {} commit{} -> {}",
            rewritten_total,
            if rewritten_total == 1 { "" } else { "s" },
            self.short_oid
        );
        Ok(self.commit_oid.clone())
    }

    fn composite_input(
        vt: &mut Terminal,
        buf: &mut CellBuf,
        input: &mut TextInput,
        x: usize,
        y: usize,
        w: usize,
        h: usize,
        focused: bool,
        ctx: &RenderContext,
        out_cursor: &mut CursorPos,
    ) {
        if w == 0 || h == 0 || y >= buf.height || x >= buf.width {
            return;
        }
        let child_ctx = RenderContext {
            focused,
            host: ctx.host.clone(),
            theme: ctx.theme,
        };
        let ansi = input.render(
            Rect {
                x: 0,
                y: 0,
                w: w as i32,
                h: h as i32,
            },
            &child_ctx,
        );
        let (cbuf, ccur) = vt.render_ansi(&ansi, w, h);
        for ry in 0..h.min(cbuf.height) {
            if y + ry >= buf.height {
                break;
            }
            for rx in 0..w.min(cbuf.width) {
                if x + rx >= buf.width {
                    break;
                }
                buf.set((x + rx) as i32, (y + ry) as i32, cbuf.get(rx as i32, ry as i32));
            }
        }
        if focused && ccur.visible {
            *out_cursor = CursorPos {
                x: (x + ccur.x).min(buf.width.saturating_sub(1)),
                y: (y + ccur.y).min(buf.height.saturating_sub(1)),
                visible: true,
            };
        }
    }

    pub fn render_cellbuf_with_cursor(
        &mut self,
        width: usize,
        height: usize,
        ctx: &RenderContext,
    ) -> (CellBuf, CursorPos) {
        let mut buf = CellBuf::new(width, height);
        let mut cursor = CursorPos::default();
        if width == 0 || height == 0 {
            return (buf, cursor);
        }
        let bg = Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0);
        for y in 0..height {
            for x in 0..width {
                buf.set(
                    x as i32,
                    y as i32,
                    Cell {
                        grapheme: String::from(" "),
                        style: bg,
                    },
                );
            }
        }

        // Row 0: Header bar with impact badge (green HEAD / amber descendants)
        let hdr = Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD);
        for x in 0..width {
            buf.set(
                x as i32,
                0,
                Cell {
                    grapheme: String::from(" "),
                    style: hdr,
                },
            );
        }
        let dirty = if self.dirty { " *" } else { "" };
        write_s(
            &mut buf,
            1,
            0,
            width.saturating_sub(2),
            &format!("Commit Editor — {}{dirty}", self.short_oid),
            hdr,
        );
        let (badge, badge_bg) = if self.is_head {
            (String::from(" HEAD "), COLOR_CE_HEAD_BG)
        } else {
            (
                format!(" rewrites {} commits ", self.rewrites_count.max(1)),
                COLOR_CE_AMBER_BG,
            )
        };
        let bw = badge.chars().count();
        let bx = width.saturating_sub(bw + 1);
        write_s(
            &mut buf,
            bx,
            0,
            bw,
            &badge,
            Style::new(COLOR_CE_WARN_FG, badge_bg, CHAR_BOLD),
        );

        let mut y = 1usize;
        let lbl = Style::new(COLOR_CE_LABEL, COLOR_CE_BG, 0);

        // Hash & Parents header row
        if y + 1 < height {
            let parents_str = if self.parents.is_empty() {
                String::from("(root)")
            } else {
                self.parents
                    .iter()
                    .map(|p| &p[..p.len().min(7)])
                    .collect::<Vec<_>>()
                    .join(" ")
            };
            write_s(
                &mut buf,
                2,
                y,
                width.saturating_sub(4),
                &format!("Hash: {}   Parents: {}", self.commit_oid, parents_str),
                lbl,
            );
            y += 1;
        }

        // Interactive Refs chips bar (or inline add-ref TextInput)
        if y + 1 < height {
            write_s(&mut buf, 2, y, 6, "Refs:", lbl);
            if let Some((is_tag, ref mut inp)) = self.add_ref_input {
                let prompt = if is_tag { "+tag: " } else { "+branch: " };
                write_s(
                    &mut buf,
                    8,
                    y,
                    prompt.len(),
                    prompt,
                    Style::new(Color(0xFFD700), COLOR_CE_BG, CHAR_BOLD),
                );
                let fx = 8 + prompt.len();
                let fw = width.saturating_sub(fx + 2);
                Self::composite_input(
                    &mut self.child_vt,
                    &mut buf,
                    inp,
                    fx,
                    y,
                    fw,
                    1,
                    true,
                    ctx,
                    &mut cursor,
                );
            } else {
                let mut cx = 8usize;
                let mut idx = 0usize;
                let refs_focused = self.focus_field == CommitField::Refs;
                for b in &self.branch_chips {
                    let chip = format!(" {b} ");
                    let st = if refs_focused && self.chip_idx == idx {
                        Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
                    } else {
                        Style::new(Color(0x000040), COLOR_CE_ADDED, CHAR_BOLD)
                    };
                    let cw = chip.chars().count();
                    if cx + cw < width.saturating_sub(2) {
                        write_s(&mut buf, cx, y, cw, &chip, st);
                        cx += cw + 1;
                    }
                    idx += 1;
                }
                for t in &self.tag_chips {
                    let chip = format!(" {t} ");
                    let st = if refs_focused && self.chip_idx == idx {
                        Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
                    } else {
                        Style::new(Color(0x000040), Color(0xFFD700), CHAR_BOLD)
                    };
                    let cw = chip.chars().count();
                    if cx + cw < width.saturating_sub(2) {
                        write_s(&mut buf, cx, y, cw, &chip, st);
                        cx += cw + 1;
                    }
                    idx += 1;
                }
                for btn in ["[+ branch]", "[+ tag]"] {
                    let st = if refs_focused && self.chip_idx == idx {
                        Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
                    } else {
                        Style::new(Color(0x94A3B8), COLOR_CE_FIELD_BG, 0)
                    };
                    let cw = btn.chars().count();
                    if cx + cw < width.saturating_sub(2) {
                        write_s(&mut buf, cx, y, cw, btn, st);
                        cx += cw + 1;
                    }
                    idx += 1;
                }
            }
            y += 2;
        }

        // Field: Commit Message (real multiline TextInput)
        if y + 4 < height {
            write_s(&mut buf, 2, y, width.saturating_sub(4), "Commit Message:", lbl);
            y += 1;
            let fw = width.saturating_sub(4);
            let msg_h = 3usize.min(height.saturating_sub(y + 2));
            let focused = self.add_ref_input.is_none() && self.focus_field == CommitField::Message;
            Self::composite_input(
                &mut self.child_vt,
                &mut buf,
                &mut self.message_input,
                2,
                y,
                fw,
                msg_h,
                focused,
                ctx,
                &mut cursor,
            );
            y += msg_h + 1;
        }

        // Author fields (real TextInputs)
        let fx = 20usize;
        let fw = width.saturating_sub(fx + 2);
        if y + 1 < height {
            write_s(&mut buf, 2, y, 18, "Author Name:    ", lbl);
            let focused =
                self.add_ref_input.is_none() && self.focus_field == CommitField::AuthorName;
            Self::composite_input(
                &mut self.child_vt,
                &mut buf,
                &mut self.author_name_input,
                fx,
                y,
                fw,
                1,
                focused,
                ctx,
                &mut cursor,
            );
            y += 1;
        }
        if y + 1 < height {
            write_s(&mut buf, 2, y, 18, "Author Email:   ", lbl);
            let focused =
                self.add_ref_input.is_none() && self.focus_field == CommitField::AuthorEmail;
            Self::composite_input(
                &mut self.child_vt,
                &mut buf,
                &mut self.author_email_input,
                fx,
                y,
                fw,
                1,
                focused,
                ctx,
                &mut cursor,
            );
            y += 1;
        }
        if y + 1 < height {
            write_s(&mut buf, 2, y, 18, "Author Time:    ", lbl);
            let focused =
                self.add_ref_input.is_none() && self.focus_field == CommitField::AuthorTime;
            Self::composite_input(
                &mut self.child_vt,
                &mut buf,
                &mut self.author_time_input,
                fx,
                y,
                fw,
                1,
                focused,
                ctx,
                &mut cursor,
            );
            y += 1;
        }

        // Sync toggle
        if y + 1 < height {
            let mark = if self.sync_committer { "x" } else { " " };
            let cb_st = if self.focus_field == CommitField::SyncToggle {
                Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
            } else {
                Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0)
            };
            write_s(
                &mut buf,
                2,
                y,
                width.saturating_sub(4),
                &format!("[{mark}] Keep Committer synced with Author"),
                cb_st,
            );
            y += 1;
        }

        // Committer fields — hidden when synced with Author (matching Go)
        if !self.sync_committer {
            if y + 1 < height {
                write_s(&mut buf, 2, y, 18, "Committer Name: ", lbl);
                let focused =
                    self.add_ref_input.is_none() && self.focus_field == CommitField::CommitterName;
                Self::composite_input(
                    &mut self.child_vt,
                    &mut buf,
                    &mut self.committer_name_input,
                    fx,
                    y,
                    fw,
                    1,
                    focused,
                    ctx,
                    &mut cursor,
                );
                y += 1;
            }
            if y + 1 < height {
                write_s(&mut buf, 2, y, 18, "Committer Email:", lbl);
                let focused =
                    self.add_ref_input.is_none() && self.focus_field == CommitField::CommitterEmail;
                Self::composite_input(
                    &mut self.child_vt,
                    &mut buf,
                    &mut self.committer_email_input,
                    fx,
                    y,
                    fw,
                    1,
                    focused,
                    ctx,
                    &mut cursor,
                );
                y += 1;
            }
            if y + 1 < height {
                write_s(&mut buf, 2, y, 18, "Committer Time: ", lbl);
                let focused =
                    self.add_ref_input.is_none() && self.focus_field == CommitField::CommitterTime;
                Self::composite_input(
                    &mut self.child_vt,
                    &mut buf,
                    &mut self.committer_time_input,
                    fx,
                    y,
                    fw,
                    1,
                    focused,
                    ctx,
                    &mut cursor,
                );
                y += 1;
            }
        }
        y += 1;

        // Changed Files list with colored `✚`/`◈`/`✕`
        if y + 1 < height {
            let hdr_txt = format!("Changed Files ({}) [Enter: Diff]:", self.changed_files.len());
            write_s(&mut buf, 2, y, width.saturating_sub(4), &hdr_txt, lbl);
            y += 1;
            for (idx, (kind, path)) in self.changed_files.iter().enumerate() {
                if y >= height.saturating_sub(1) {
                    break;
                }
                let is_sel =
                    self.focus_field == CommitField::ChangedFiles && idx == self.selected_file_idx;
                let (glyph, g_fg) = match kind {
                    'A' => ('✚', COLOR_CE_ADDED),
                    'D' => ('✕', COLOR_CE_DELETED),
                    _ => ('◈', COLOR_CE_MODIFIED),
                };
                if is_sel {
                    let st = Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD);
                    for x in 2..width.saturating_sub(2) {
                        buf.set(
                            x as i32,
                            y as i32,
                            Cell {
                                grapheme: String::from(" "),
                                style: st,
                            },
                        );
                    }
                    write_s(&mut buf, 3, y, width.saturating_sub(6), &format!("{glyph} {path}"), st);
                } else {
                    write_s(
                        &mut buf,
                        3,
                        y,
                        2,
                        &glyph.to_string(),
                        Style::new(g_fg, COLOR_CE_BG, CHAR_BOLD),
                    );
                    write_s(
                        &mut buf,
                        5,
                        y,
                        width.saturating_sub(7),
                        path,
                        Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0),
                    );
                }
                y += 1;
            }
        }

        // Bottom status bar
        if height >= 2 {
            let sy = height - 1;
            let st_bg = if self.confirm_close {
                COLOR_CE_WARN_BG
            } else {
                COLOR_CE_STATUS_BG
            };
            let st = Style::new(
                Color(0xFFFFFF),
                st_bg,
                if self.confirm_close { CHAR_BOLD } else { 0 },
            );
            for x in 0..width {
                buf.set(
                    x as i32,
                    sy as i32,
                    Cell {
                        grapheme: String::from(" "),
                        style: st,
                    },
                );
            }
            let text = if self.confirm_close {
                String::from(" Save changes before closing? [Y/F2] Save  [N] Discard  [Esc/C] Cancel ")
            } else if !self.status_msg.is_empty() {
                format!(
                    " {}   |  F2/Ctrl+S: Save  Tab: Next field  Esc: Close",
                    self.status_msg
                )
            } else {
                String::from(" F2 / Ctrl+S: Save & Rewrite   Tab: Next Field   Esc: Close ")
            };
            write_s(&mut buf, 0, sy, width, &text, st);
        }

        (buf, cursor)
    }

    pub fn render_cellbuf(&mut self, width: usize, height: usize) -> CellBuf {
        let ctx = RenderContext::default();
        self.render_cellbuf_with_cursor(width, height, &ctx).0
    }
}

fn parse_git_time_or(raw: &str, fallback: gix_date::Time) -> gix_date::Time {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return fallback;
    }
    if let Ok(t) = gix_date::parse(trimmed, None) {
        return t;
    }
    if let Ok(secs) = trimmed.parse::<i64>() {
        return gix_date::Time::new(secs, fallback.offset);
    }
    fallback
}

fn write_s(buf: &mut CellBuf, mut x: usize, y: usize, max_w: usize, s: &str, style: Style) {
    let end = x + max_w;
    for ch in s.chars() {
        let cw = char_display_width(ch).max(1);
        if x + cw > end {
            break;
        }
        buf.set(
            x as i32,
            y as i32,
            Cell {
                grapheme: ch.to_string(),
                style,
            },
        );
        x += cw;
    }
}

impl Widget for GitCommitEditor {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: if c.max_w > 0 { c.max_w } else { 80 },
            h: if c.max_h > 0 { c.max_h } else { 24 },
        }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let (buf, cursor) =
            self.render_cellbuf_with_cursor(r.w.max(1) as usize, r.h.max(1) as usize, ctx);
        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        let _ = self.handle_ui_event(ev);
        true
    }
}
