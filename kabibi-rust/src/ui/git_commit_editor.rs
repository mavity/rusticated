//! Full-screen Git Commit Metadata Editor overlay ported from Go
//! `kabibi/ui/filemanager/git_commit_editor.go`, backed by lifted async `gix-*`.

use std::rc::Rc;

use gix_object::{FindExt, Write, WriteTo};

use crate::ui::git_navigator::{GitNavCommit, GitRefKind};
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};

const COLOR_CE_BG: Color = Color(0x000078);
const COLOR_CE_HEADER_BG: Color = Color(0xFFD700);
const COLOR_CE_HEADER_FG: Color = Color(0x000080);
const COLOR_CE_LABEL: Color = Color(0x94A3B8);
const COLOR_CE_TEXT: Color = Color(0xE6EDF7);
const COLOR_CE_FIELD_BG: Color = Color(0x00004E);
const COLOR_CE_FOCUS_BG: Color = Color(0x254E70);
const COLOR_CE_WARN_BG: Color = Color(0xB91C1C);
const COLOR_CE_WARN_FG: Color = Color(0xFFFFFF);
const COLOR_CE_STATUS_BG: Color = Color(0x3A3A3A);

/// Outcome returned by `GitCommitEditor::handle_ui_event`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CommitEditorOutcome {
    Continue,
    Close,
    SaveRewrite,
    OpenFileDiff {
        repo_dir: String,
        commit_oid: String,
        parent_oid: Option<String>,
        file_path: String,
    },
}

/// Full-screen commit metadata & ref editor overlay.
pub struct GitCommitEditor {
    pub repo_dir: String,
    pub commit_oid: String,
    pub short_oid: String,
    pub parent_oid: Option<String>,
    pub is_head: bool,
    pub rewrites_count: usize,

    pub message: String,
    pub author_name: String,
    pub author_email: String,
    pub author_time: String,
    pub sync_committer: bool,
    pub committer_name: String,
    pub committer_email: String,
    pub committer_time: String,

    pub branch_chips: Vec<String>,
    pub tag_chips: Vec<String>,
    pub changed_files: Vec<(char, String)>,

    /// Focus fields: 0=Message, 1=AuthorName, 2=AuthorEmail, 3=SyncToggle,
    /// 4=CommitterName, 5=CommitterEmail, 6=ChangedFiles
    pub focus_field: usize,
    pub selected_file_idx: usize,
    pub dirty: bool,
    pub confirm_close: bool,
    pub status_msg: String,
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
        Self {
            repo_dir,
            commit_oid: commit.oid_hex.clone(),
            short_oid: commit.short_oid.clone(),
            parent_oid: commit.parents.first().cloned(),
            is_head,
            rewrites_count,
            message,
            author_name: commit.author_name.clone(),
            author_email: commit.author_email.clone(),
            author_time: commit.author_time.clone(),
            sync_committer: true,
            committer_name: commit.committer_name.clone(),
            committer_email: commit.committer_email.clone(),
            committer_time: commit.committer_time.clone(),
            branch_chips,
            tag_chips,
            changed_files,
            focus_field: 0,
            selected_file_idx: 0,
            dirty: false,
            confirm_close: false,
            status_msg: String::new(),
        }
    }

    pub fn handle_ui_event(&mut self, ev: &Event) -> CommitEditorOutcome {
        let Event::Key(ke) = ev else {
            return CommitEditorOutcome::Continue;
        };

        if self.confirm_close {
            match ke.code {
                KeyCode::Char('y' | 'Y') => return CommitEditorOutcome::Close,
                KeyCode::Char('n' | 'N') | KeyCode::Esc => {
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
            KeyCode::Char('w' | 'q') if ke.mods.ctrl && !ke.mods.alt => {
                if self.dirty {
                    self.confirm_close = true;
                    return CommitEditorOutcome::Continue;
                }
                return CommitEditorOutcome::Close;
            }
            KeyCode::Tab => {
                self.focus_field = (self.focus_field + 1) % 7;
                return CommitEditorOutcome::Continue;
            }
            KeyCode::BackTab => {
                self.focus_field = (self.focus_field + 6) % 7;
                return CommitEditorOutcome::Continue;
            }
            _ => {}
        }

        match self.focus_field {
            0 => edit_string_field(&mut self.message, ke, true, &mut self.dirty),
            1 => {
                edit_string_field(&mut self.author_name, ke, false, &mut self.dirty);
                if self.sync_committer {
                    self.committer_name = self.author_name.clone();
                }
            }
            2 => {
                edit_string_field(&mut self.author_email, ke, false, &mut self.dirty);
                if self.sync_committer {
                    self.committer_email = self.author_email.clone();
                }
            }
            3 => {
                if matches!(ke.code, KeyCode::Char(' ') | KeyCode::Enter) {
                    self.sync_committer = !self.sync_committer;
                    if self.sync_committer {
                        self.committer_name = self.author_name.clone();
                        self.committer_email = self.author_email.clone();
                    }
                    self.dirty = true;
                }
            }
            4 => edit_string_field(&mut self.committer_name, ke, false, &mut self.dirty),
            5 => edit_string_field(&mut self.committer_email, ke, false, &mut self.dirty),
            6 => match ke.code {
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
                    if let Some((_, path)) = self.changed_files.get(self.selected_file_idx) {
                        return CommitEditorOutcome::OpenFileDiff {
                            repo_dir: self.repo_dir.clone(),
                            commit_oid: self.commit_oid.clone(),
                            parent_oid: self.parent_oid.clone(),
                            file_path: path.clone(),
                        };
                    }
                }
                _ => {}
            },
            _ => {}
        }
        CommitEditorOutcome::Continue
    }

    /// Rewrites the commit object in `gix-odb` and updates `HEAD` (when editing HEAD)
    /// strictly asynchronously.
    pub async fn save_rewrite(&mut self) -> Result<String, String> {
        let (git_path, _) = gix_discover::upwards(std::path::Path::new(&self.repo_dir))
            .await
            .map_err(|e| format!("open repo: {e}"))?;
        let git_dir = git_path.as_ref().to_path_buf();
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
        let oid = gix_hash::ObjectId::from_hex(self.commit_oid.as_bytes())
            .map_err(|e| format!("invalid oid: {e}"))?;
        let mut buf = Vec::new();
        let orig = odb
            .find_commit(&oid, &mut buf)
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
        let author = gix_actor::Signature {
            name: bstr::BString::from(self.author_name.as_bytes()),
            email: bstr::BString::from(self.author_email.as_bytes()),
            time: orig_auth_time,
        };
        let committer = if self.sync_committer {
            author.clone()
        } else {
            gix_actor::Signature {
                name: bstr::BString::from(self.committer_name.as_bytes()),
                email: bstr::BString::from(self.committer_email.as_bytes()),
                time: orig_comm_time,
            }
        };
        let owned = gix_object::Commit {
            tree: orig.tree(),
            parents: orig.parents().collect(),
            author,
            committer,
            encoding: orig.encoding.map(|e| e.to_owned()),
            message: bstr::BString::from(self.message.as_bytes()),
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
        let new_oid = odb
            .write_buf(gix_object::Kind::Commit, &payload)
            .await
            .map_err(|e| format!("write commit: {e}"))?;

        // Update HEAD branch ref if editing HEAD
        if self.is_head {
            let refs = gix_ref::file::Store::at(git_dir, gix_hash::Kind::Sha1);
            if let Ok(head_ref) = refs.find("HEAD").await {
                let target_ref_name = match head_ref.target {
                    gix_ref::Target::Symbolic(name) => name,
                    gix_ref::Target::Object(_) => gix_ref::FullName::try_from("HEAD")
                        .map_err(|e| format!("ref name: {e}"))?,
                };
                let edit = gix_ref::transaction::RefEdit {
                    change: gix_ref::transaction::Change::Update {
                        log: gix_ref::transaction::LogChange::default(),
                        expected: gix_ref::transaction::PreviousValue::Any,
                        new: gix_ref::Target::Object(new_oid),
                    },
                    name: target_ref_name,
                    deref: false,
                };
                refs.transaction()
                    .prepare(
                        std::iter::once(edit),
                        gix_lock::acquire::Fail::Immediately,
                        gix_lock::acquire::Fail::Immediately,
                    )
                    .await
                    .map_err(|e| format!("prepare ref update: {e}"))?
                    .commit(None)
                    .await
                    .map_err(|e| format!("commit ref update: {e}"))?;
            }
        }

        self.commit_oid = new_oid.to_string();
        self.short_oid = self.commit_oid[..self.commit_oid.len().min(7)].to_string();
        self.dirty = false;
        self.status_msg = format!("Rewrote commit -> {}", self.short_oid);
        Ok(self.commit_oid.clone())
    }

    pub fn render_cellbuf(&self, width: usize, height: usize) -> CellBuf {
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return buf;
        }
        let bg = Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0);
        for y in 0..height {
            for x in 0..width {
                buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: bg });
            }
        }

        // Row 0: Header bar with rewrite impact badge
        let hdr = Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD);
        for x in 0..width {
            buf.set(x as i32, 0, Cell { grapheme: String::from(" "), style: hdr });
        }
        let dirty = if self.dirty { " *" } else { "" };
        write_s(&mut buf, 1, 0, width.saturating_sub(2), &format!("Commit Editor — {}{dirty}", self.short_oid), hdr);
        let badge = if self.is_head {
            String::from(" HEAD ")
        } else {
            format!(" rewrites {} commits ", self.rewrites_count.max(1))
        };
        let bw = badge.chars().count();
        let bx = width.saturating_sub(bw + 1);
        let b_st = Style::new(COLOR_CE_WARN_FG, COLOR_CE_WARN_BG, CHAR_BOLD);
        write_s(&mut buf, bx, 0, bw, &badge, b_st);

        let mut y = 2usize;
        let lbl = Style::new(COLOR_CE_LABEL, COLOR_CE_BG, 0);

        // Chips bar
        if y + 1 < height {
            let mut chips_line = String::from("Refs: ");
            for b in &self.branch_chips {
                chips_line.push_str(&format!("[branch:{b}] "));
            }
            for t in &self.tag_chips {
                chips_line.push_str(&format!("[tag:{t}] "));
            }
            if self.branch_chips.is_empty() && self.tag_chips.is_empty() {
                chips_line.push_str("(none)");
            }
            write_s(&mut buf, 2, y, width.saturating_sub(4), &chips_line, Style::new(Color(0xFFD700), COLOR_CE_BG, CHAR_BOLD));
            y += 2;
        }

        // Field 0: Commit Message
        if y + 3 < height {
            write_s(&mut buf, 2, y, width.saturating_sub(4), "Commit Message:", lbl);
            y += 1;
            let f_bg = if self.focus_field == 0 { COLOR_CE_FOCUS_BG } else { COLOR_CE_FIELD_BG };
            let f_st = Style::new(COLOR_CE_TEXT, f_bg, 0);
            let msg_lines: Vec<&str> = self.message.lines().collect();
            for row in 0..3 {
                if y >= height.saturating_sub(2) {
                    break;
                }
                for x in 2..width.saturating_sub(2) {
                    buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: f_st });
                }
                if let Some(l) = msg_lines.get(row) {
                    write_s(&mut buf, 3, y, width.saturating_sub(6), l, f_st);
                }
                y += 1;
            }
            y += 1;
        }

        // Fields 1-5: Author & Committer
        y = draw_labeled_field(&mut buf, y, height, width, "Author Name:    ", &self.author_name, self.focus_field == 1);
        y = draw_labeled_field(&mut buf, y, height, width, "Author Email:   ", &self.author_email, self.focus_field == 2);
        if y + 1 < height {
            let mark = if self.sync_committer { "x" } else { " " };
            let cb_st = if self.focus_field == 3 {
                Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
            } else {
                Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0)
            };
            write_s(&mut buf, 2, y, width.saturating_sub(4), &format!("[{mark}] Keep Committer synced with Author"), cb_st);
            y += 1;
        }
        y = draw_labeled_field(&mut buf, y, height, width, "Committer Name: ", &self.committer_name, self.focus_field == 4);
        y = draw_labeled_field(&mut buf, y, height, width, "Committer Email:", &self.committer_email, self.focus_field == 5);
        y += 1;

        // Field 6: Changed Files
        if y + 1 < height {
            let hdr_txt = format!("Changed Files ({}) [Enter: Diff]:", self.changed_files.len());
            write_s(&mut buf, 2, y, width.saturating_sub(4), &hdr_txt, lbl);
            y += 1;
            for (idx, (kind, path)) in self.changed_files.iter().enumerate() {
                if y >= height.saturating_sub(1) {
                    break;
                }
                let is_sel = self.focus_field == 6 && idx == self.selected_file_idx;
                let st = if is_sel {
                    Style::new(COLOR_CE_HEADER_FG, COLOR_CE_HEADER_BG, CHAR_BOLD)
                } else {
                    Style::new(COLOR_CE_TEXT, COLOR_CE_BG, 0)
                };
                if is_sel {
                    for x in 2..width.saturating_sub(2) {
                        buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: st });
                    }
                }
                write_s(&mut buf, 3, y, width.saturating_sub(6), &format!("{kind} {path}"), st);
                y += 1;
            }
        }

        // Bottom status bar
        if height >= 2 {
            let sy = height - 1;
            let st_bg = if self.confirm_close { COLOR_CE_WARN_BG } else { COLOR_CE_STATUS_BG };
            let st = Style::new(Color(0xFFFFFF), st_bg, if self.confirm_close { CHAR_BOLD } else { 0 });
            for x in 0..width {
                buf.set(x as i32, sy as i32, Cell { grapheme: String::from(" "), style: st });
            }
            let text = if self.confirm_close {
                String::from(" Discard unsaved commit changes? [Y] Yes  [N / Esc] Cancel ")
            } else if !self.status_msg.is_empty() {
                format!(" {}   |  F2/Ctrl+S: Save  Tab: Next field  Esc: Close", self.status_msg)
            } else {
                String::from(" F2 / Ctrl+S: Save & Rewrite   Tab: Next Field   Esc: Close ")
            };
            write_s(&mut buf, 0, sy, width, &text, st);
        }

        buf
    }
}

fn edit_string_field(target: &mut String, ke: &crate::ui::widget::KeyEvent, multiline: bool, dirty: &mut bool) {
    match ke.code {
        KeyCode::Backspace => {
            if target.pop().is_some() {
                *dirty = true;
            }
        }
        KeyCode::Enter if multiline => {
            target.push('\n');
            *dirty = true;
        }
        KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
            target.push(c);
            *dirty = true;
        }
        _ => {}
    }
}

fn draw_labeled_field(
    buf: &mut CellBuf,
    y: usize,
    height: usize,
    width: usize,
    label: &str,
    value: &str,
    focused: bool,
) -> usize {
    if y + 1 >= height {
        return y;
    }
    let lbl = Style::new(COLOR_CE_LABEL, COLOR_CE_BG, 0);
    let f_bg = if focused { COLOR_CE_FOCUS_BG } else { COLOR_CE_FIELD_BG };
    let f_st = Style::new(COLOR_CE_TEXT, f_bg, if focused { CHAR_BOLD } else { 0 });
    write_s(buf, 2, y, 18, label, lbl);
    let fx = 20usize;
    if fx < width.saturating_sub(2) {
        for x in fx..width.saturating_sub(2) {
            buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: f_st });
        }
        write_s(buf, fx + 1, y, width.saturating_sub(fx + 4), value, f_st);
    }
    y + 1
}

fn write_s(buf: &mut CellBuf, mut x: usize, y: usize, max_w: usize, s: &str, style: Style) {
    let end = x + max_w;
    for ch in s.chars() {
        let cw = char_display_width(ch).max(1);
        if x + cw > end {
            break;
        }
        buf.set(x as i32, y as i32, Cell { grapheme: ch.to_string(), style });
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

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let buf = self.render_cellbuf(r.w.max(1) as usize, r.h.max(1) as usize);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        let _ = self.handle_ui_event(ev);
        true
    }
}
