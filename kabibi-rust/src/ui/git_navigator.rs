//! Interactive Git Commit Navigator (`GitNavMode`) and Commit Tree Snapshot
//! (`GitSnapshotMode`) ported from Go `kabibi/ui/filemanager/git_navigator.go`
//! and `kabibi/ui/app/git_nav_wire.go`, backed by lifted async `gix-*`.

use std::collections::BTreeMap;
use std::rc::Rc;

use gix_fs::AsyncIterator;
use gix_object::FindExt;
use gix_odb::HeaderExt;
use gix_ref::file::ReferenceExt;

use crate::ui::filepane::{
    COLOR_BLUE, COLOR_BRIGHT_CYAN, COLOR_CYAN, COLOR_GRAY, COLOR_GREEN, COLOR_MUTED_RED,
    COLOR_NAVY, COLOR_WHITE, COLOR_YELLOW, PaneEntry,
};
use crate::ui::terminal::{CHAR_BOLD, Cell, CellBuf, Color, Style, char_display_width};
use crate::ui::widget::{KeyCode, KeyEvent};

/// Kind of ref chip displayed next to a commit in the graph.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GitRefKind {
    Head,
    Branch,
    Tag,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitRefChip {
    pub name: String,
    pub kind: GitRefKind,
}

/// Full metadata and changed-file summary for a single commit in `GitNavMode`.
#[derive(Clone, Debug)]
pub struct GitNavCommit {
    pub oid_hex: String,
    pub short_oid: String,
    pub parents: Vec<String>,
    pub author_name: String,
    pub author_email: String,
    pub author_time: String,
    pub committer_name: String,
    pub committer_email: String,
    pub committer_time: String,
    pub subject: String,
    pub body: String,
    pub refs: Vec<GitRefChip>,
    pub added: Vec<String>,
    pub updated: Vec<String>,
    pub deleted: Vec<String>,
    pub lane: usize,
}

/// Action emitted by `GitNavState` for `AppWidget` / `main.rs`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GitNavAction {
    ExitToDir,
    OpenSnapshot {
        repo_dir: String,
        commit_oid: String,
        commit_summary: String,
    },
    OpenFileDiff {
        repo_dir: String,
        commit_oid: String,
        parent_oid: Option<String>,
        file_path: String,
    },
    OpenCommitEditor {
        repo_dir: String,
        commit_oid: String,
    },
}

/// Interactive Git Commit Navigator state inside a `FilePaneWidget`.
#[derive(Clone, Debug)]
pub struct GitNavState {
    pub repo_dir: String,
    pub commits: Vec<GitNavCommit>,
    /// Row 0 is `..` (exit); rows 1..=filtered.len() are commits.
    pub selected_row: usize,
    pub scroll_top: usize,
    pub inspector_focused: bool,
    pub inspector_file_idx: usize,
    pub filtering: bool,
    pub filter_query: String,
}

/// Virtual read-only Commit Tree Snapshot state inside a `FilePaneWidget`.
#[derive(Clone, Debug)]
pub struct GitSnapshotState {
    pub repo_dir: String,
    pub commit_oid: String,
    pub parent_oid: Option<String>,
    pub commit_summary: String,
    pub sub_path: String, // "" for root, or "src/ui"
    pub entries: Vec<PaneEntry>,
}

impl GitNavState {
    pub fn new(repo_dir: String, commits: Vec<GitNavCommit>) -> Self {
        Self {
            repo_dir,
            commits,
            selected_row: if false { 0 } else { 1 },
            scroll_top: 0,
            inspector_focused: false,
            inspector_file_idx: 0,
            filtering: false,
            filter_query: String::new(),
        }
    }

    pub fn filtered_indices(&self) -> Vec<usize> {
        if self.filter_query.is_empty() {
            return (0..self.commits.len()).collect();
        }
        let q = self.filter_query.to_lowercase();
        self.commits
            .iter()
            .enumerate()
            .filter(|(_, c)| {
                c.subject.to_lowercase().contains(&q)
                    || c.short_oid.to_lowercase().contains(&q)
                    || c.author_name.to_lowercase().contains(&q)
                    || c.refs.iter().any(|r| r.name.to_lowercase().contains(&q))
            })
            .map(|(i, _)| i)
            .collect()
    }

    pub fn selected_commit(&self) -> Option<&GitNavCommit> {
        if self.selected_row == 0 {
            return None;
        }
        let filt = self.filtered_indices();
        let &ci = filt.get(self.selected_row - 1)?;
        self.commits.get(ci)
    }

    fn selected_commit_files(&self) -> Vec<(char, String)> {
        let Some(c) = self.selected_commit() else {
            return Vec::new();
        };
        let mut out = Vec::with_capacity(c.added.len() + c.updated.len() + c.deleted.len());
        for p in &c.added {
            out.push(('A', p.clone()));
        }
        for p in &c.updated {
            out.push(('M', p.clone()));
        }
        for p in &c.deleted {
            out.push(('D', p.clone()));
        }
        out
    }

    /// Handles keyboard input in `GitNavMode`.
    pub fn handle_key(&mut self, ke: &KeyEvent) -> Option<GitNavAction> {
        // Alt+char starts/appends incremental commit filter
        if ke.mods.alt && !ke.mods.ctrl {
            if let KeyCode::Char(c) = ke.code {
                self.filtering = true;
                self.filter_query.push(c);
                self.selected_row = 1.min(self.filtered_indices().len());
                self.scroll_top = 0;
                return None;
            }
        }
        if self.filtering {
            match ke.code {
                KeyCode::Esc => {
                    self.filtering = false;
                    self.filter_query.clear();
                    return None;
                }
                KeyCode::Backspace => {
                    self.filter_query.pop();
                    if self.filter_query.is_empty() {
                        self.filtering = false;
                    }
                    self.selected_row = 1.min(self.filtered_indices().len());
                    return None;
                }
                KeyCode::Char(c) if !ke.mods.ctrl => {
                    self.filter_query.push(c);
                    self.selected_row = 1.min(self.filtered_indices().len());
                    return None;
                }
                KeyCode::Enter => {
                    self.filtering = false;
                    return None;
                }
                _ => {
                    self.filtering = false;
                }
            }
        }

        let total_rows = 1 + self.filtered_indices().len();
        if self.selected_row >= total_rows {
            self.selected_row = total_rows.saturating_sub(1);
        }

        if self.inspector_focused {
            let files = self.selected_commit_files();
            match ke.code {
                KeyCode::Left | KeyCode::Esc => {
                    self.inspector_focused = false;
                }
                KeyCode::Up => {
                    self.inspector_file_idx = self.inspector_file_idx.saturating_sub(1);
                }
                KeyCode::Down => {
                    if !files.is_empty() {
                        self.inspector_file_idx = (self.inspector_file_idx + 1).min(files.len() - 1);
                    }
                }
                KeyCode::Enter => {
                    if let (Some(c), Some((_, path))) =
                        (self.selected_commit(), files.get(self.inspector_file_idx))
                    {
                        return Some(GitNavAction::OpenFileDiff {
                            repo_dir: self.repo_dir.clone(),
                            commit_oid: c.oid_hex.clone(),
                            parent_oid: c.parents.first().cloned(),
                            file_path: path.clone(),
                        });
                    }
                }
                KeyCode::F(4) => {
                    if let Some(c) = self.selected_commit() {
                        return Some(GitNavAction::OpenCommitEditor {
                            repo_dir: self.repo_dir.clone(),
                            commit_oid: c.oid_hex.clone(),
                        });
                    }
                }
                _ => {}
            }
            return None;
        }

        match ke.code {
            KeyCode::Esc | KeyCode::Backspace => return Some(GitNavAction::ExitToDir),
            KeyCode::Up => {
                self.selected_row = self.selected_row.saturating_sub(1);
                self.inspector_file_idx = 0;
            }
            KeyCode::Down => {
                if self.selected_row + 1 < total_rows {
                    self.selected_row += 1;
                    self.inspector_file_idx = 0;
                }
            }
            KeyCode::Home => {
                self.selected_row = 0;
                self.inspector_file_idx = 0;
            }
            KeyCode::End => {
                self.selected_row = total_rows.saturating_sub(1);
                self.inspector_file_idx = 0;
            }
            KeyCode::PageUp => {
                self.selected_row = self.selected_row.saturating_sub(10);
                self.inspector_file_idx = 0;
            }
            KeyCode::PageDown => {
                self.selected_row = (self.selected_row + 10).min(total_rows.saturating_sub(1));
                self.inspector_file_idx = 0;
            }
            KeyCode::Right => {
                if self.selected_commit().is_some() {
                    self.inspector_focused = true;
                    self.inspector_file_idx = 0;
                }
            }
            KeyCode::Enter => {
                if self.selected_row == 0 {
                    return Some(GitNavAction::ExitToDir);
                }
                if let Some(c) = self.selected_commit() {
                    return Some(GitNavAction::OpenSnapshot {
                        repo_dir: self.repo_dir.clone(),
                        commit_oid: c.oid_hex.clone(),
                        commit_summary: format!("{} {}", c.short_oid, c.subject),
                    });
                }
            }
            KeyCode::F(4) => {
                if let Some(c) = self.selected_commit() {
                    return Some(GitNavAction::OpenCommitEditor {
                        repo_dir: self.repo_dir.clone(),
                        commit_oid: c.oid_hex.clone(),
                    });
                }
            }
            _ => {}
        }
        None
    }

    /// Renders `GitNavMode` into a `CellBuf` matching Go's adaptive vertical/horizontal split.
    pub fn render_buf(&mut self, width: usize, height: usize, focused: bool) -> CellBuf {
        let mut buf = CellBuf::new(width, height);
        if width < 4 || height < 4 {
            return buf;
        }
        let bg = Style::new(COLOR_WHITE, COLOR_BLUE, 0);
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
        draw_frame(&mut buf, width, height, &format!(" git: {} ", self.repo_dir), focused);

        let inner_x = 1usize;
        let inner_y = 1usize;
        let inner_w = width.saturating_sub(2);
        let inner_h = height.saturating_sub(2);

        if width >= 88 {
            let left_w = ((inner_w * 58) / 100).max(20);
            let div_x = inner_x + left_w;
            let right_x = div_x + 1;
            let right_w = inner_w.saturating_sub(left_w + 1);
            for y in inner_y..inner_y + inner_h {
                buf.set(
                    div_x as i32,
                    y as i32,
                    Cell {
                        grapheme: String::from("│"),
                        style: Style::new(COLOR_GRAY, COLOR_BLUE, 0),
                    },
                );
            }
            self.render_graph_list(&mut buf, inner_x, inner_y, left_w, inner_h, focused && !self.inspector_focused);
            self.render_inspector(&mut buf, right_x, inner_y, right_w, inner_h, focused && self.inspector_focused);
        } else {
            let top_h = ((inner_h * 65) / 100).max(3);
            let div_y = inner_y + top_h;
            let bot_y = div_y + 1;
            let bot_h = inner_h.saturating_sub(top_h + 1);
            for x in inner_x..inner_x + inner_w {
                buf.set(
                    x as i32,
                    div_y as i32,
                    Cell {
                        grapheme: String::from("─"),
                        style: Style::new(COLOR_GRAY, COLOR_BLUE, 0),
                    },
                );
            }
            self.render_graph_list(&mut buf, inner_x, inner_y, inner_w, top_h, focused && !self.inspector_focused);
            if bot_h > 0 {
                self.render_inspector(&mut buf, inner_x, bot_y, inner_w, bot_h, focused && self.inspector_focused);
            }
        }

        // Bottom hint bar inside frame border
        let hint = if self.filtering {
            format!(" Filter: {} ", self.filter_query)
        } else {
            String::from(" Enter:Tree  Right:Files  F4:Edit Commit  Alt+type:Filter  Esc:Back ")
        };
        write_str(
            &mut buf,
            2,
            height - 1,
            width.saturating_sub(4),
            &hint,
            Style::new(COLOR_YELLOW, COLOR_BLUE, if self.filtering { CHAR_BOLD } else { 0 }),
        );

        buf
    }

    fn render_graph_list(
        &mut self,
        buf: &mut CellBuf,
        x0: usize,
        y0: usize,
        w: usize,
        h: usize,
        active: bool,
    ) {
        if h == 0 || w == 0 {
            return;
        }
        let filt = self.filtered_indices();
        let total = 1 + filt.len();
        if self.selected_row >= total {
            self.selected_row = total.saturating_sub(1);
        }
        if self.selected_row < self.scroll_top {
            self.scroll_top = self.selected_row;
        } else if self.selected_row >= self.scroll_top + h {
            self.scroll_top = self.selected_row + 1 - h;
        }

        const LANE_COLORS: [Color; 4] = [COLOR_YELLOW, COLOR_BRIGHT_CYAN, COLOR_GREEN, Color(0xD2A8FF)];

        for vr in 0..h {
            let row = self.scroll_top + vr;
            if row >= total {
                break;
            }
            let y = y0 + vr;
            let is_sel = row == self.selected_row;
            let row_bg = if is_sel && active { COLOR_YELLOW } else if is_sel { Color(0x1E3A5F) } else { COLOR_BLUE };
            let row_fg = if is_sel && active { COLOR_NAVY } else { COLOR_WHITE };
            let row_st = Style::new(row_fg, row_bg, if is_sel { CHAR_BOLD } else { 0 });
            for x in x0..x0 + w {
                buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: row_st });
            }

            if row == 0 {
                write_str(buf, x0 + 1, y, w.saturating_sub(2), ".. (exit git navigator)", row_st);
                continue;
            }
            let c = &self.commits[filt[row - 1]];
            let mut x = x0 + 1;
            let lane_col = LANE_COLORS[c.lane % LANE_COLORS.len()];
            let graph_fg = if is_sel && active { COLOR_NAVY } else { lane_col };
            let glyph = if c.parents.len() > 1 { "◆ " } else { "● " };
            x = write_str(buf, x, y, (x0 + w).saturating_sub(x), glyph, Style::new(graph_fg, row_bg, CHAR_BOLD));

            let hash_fg = if is_sel && active { COLOR_NAVY } else { COLOR_BRIGHT_CYAN };
            x = write_str(buf, x, y, (x0 + w).saturating_sub(x), &c.short_oid, Style::new(hash_fg, row_bg, 0));
            x = write_str(buf, x, y, (x0 + w).saturating_sub(x), " ", row_st);

            for chip in &c.refs {
                let chip_fg = if is_sel && active {
                    COLOR_NAVY
                } else {
                    match chip.kind {
                        GitRefKind::Head => COLOR_YELLOW,
                        GitRefKind::Branch => COLOR_GREEN,
                        GitRefKind::Tag => Color(0xFFAB70),
                    }
                };
                let label = format!("[{}] ", chip.name);
                x = write_str(buf, x, y, (x0 + w).saturating_sub(x), &label, Style::new(chip_fg, row_bg, CHAR_BOLD));
            }
            let _ = write_str(buf, x, y, (x0 + w).saturating_sub(x), &c.subject, row_st);
        }
    }

    fn render_inspector(
        &self,
        buf: &mut CellBuf,
        x0: usize,
        y0: usize,
        w: usize,
        h: usize,
        focused: bool,
    ) {
        let Some(c) = self.selected_commit() else {
            write_str(
                buf,
                x0 + 1,
                y0,
                w.saturating_sub(2),
                "Select a commit to inspect details and changed files.",
                Style::new(COLOR_GRAY, COLOR_BLUE, 0),
            );
            return;
        };
        let mut y = y0;
        let end_y = y0 + h;
        let lbl = Style::new(COLOR_GRAY, COLOR_BLUE, 0);
        let val = Style::new(COLOR_WHITE, COLOR_BLUE, 0);
        let hi = Style::new(COLOR_YELLOW, COLOR_BLUE, CHAR_BOLD);

        if y < end_y {
            let x = write_str(buf, x0 + 1, y, w.saturating_sub(2), "commit ", lbl);
            let _ = write_str(buf, x, y, (x0 + w).saturating_sub(x), &c.oid_hex, hi);
            y += 1;
        }
        if y < end_y {
            let auth = format!("Author: {} <{}> {}", c.author_name, c.author_email, c.author_time);
            write_str(buf, x0 + 1, y, w.saturating_sub(2), &auth, Style::new(COLOR_CYAN, COLOR_BLUE, 0));
            y += 1;
        }
        if !c.parents.is_empty() && y < end_y {
            let p_str: Vec<&str> = c.parents.iter().map(|p| &p[..p.len().min(7)]).collect();
            write_str(buf, x0 + 1, y, w.saturating_sub(2), &format!("Parents: {}", p_str.join(" ")), lbl);
            y += 1;
        }
        if y < end_y {
            write_str(buf, x0 + 1, y, w.saturating_sub(2), &c.subject, Style::new(COLOR_WHITE, COLOR_BLUE, CHAR_BOLD));
            y += 1;
        }
        if !c.body.is_empty() && y < end_y {
            for line in c.body.lines().take(2) {
                if y >= end_y {
                    break;
                }
                write_str(buf, x0 + 1, y, w.saturating_sub(2), line, val);
                y += 1;
            }
        }
        if y < end_y {
            let summary = format!(
                "Files (+{} ~{} -{}){}:",
                c.added.len(),
                c.updated.len(),
                c.deleted.len(),
                if focused { " [Enter:Diff]" } else { "" }
            );
            write_str(buf, x0 + 1, y, w.saturating_sub(2), &summary, hi);
            y += 1;
        }

        let files = self.selected_commit_files();
        for (idx, (kind, path)) in files.iter().enumerate() {
            if y >= end_y {
                break;
            }
            let is_sel = focused && idx == self.inspector_file_idx;
            let (fg, bg) = if is_sel {
                (COLOR_NAVY, COLOR_YELLOW)
            } else {
                let c_fg = match kind {
                    'A' => COLOR_GREEN,
                    'M' => COLOR_YELLOW,
                    'D' => COLOR_MUTED_RED,
                    _ => COLOR_WHITE,
                };
                (c_fg, COLOR_BLUE)
            };
            let st = Style::new(fg, bg, if is_sel { CHAR_BOLD } else { 0 });
            if is_sel {
                for x in x0..x0 + w {
                    buf.set(x as i32, y as i32, Cell { grapheme: String::from(" "), style: st });
                }
            }
            let glyph = match kind {
                'A' => "+",
                'M' => "~",
                'D' => "-",
                _ => " ",
            };
            write_str(buf, x0 + 1, y, w.saturating_sub(2), &format!("{glyph} {path}"), st);
            y += 1;
        }
    }
}

fn draw_frame(buf: &mut CellBuf, width: usize, height: usize, title: &str, focused: bool) {
    let border = Style::new(if focused { COLOR_WHITE } else { COLOR_GRAY }, COLOR_BLUE, 0);
    for x in 1..width - 1 {
        buf.set(x as i32, 0, Cell { grapheme: String::from("─"), style: border });
        buf.set(x as i32, (height - 1) as i32, Cell { grapheme: String::from("─"), style: border });
    }
    for y in 1..height - 1 {
        buf.set(0, y as i32, Cell { grapheme: String::from("│"), style: border });
        buf.set((width - 1) as i32, y as i32, Cell { grapheme: String::from("│"), style: border });
    }
    buf.set(0, 0, Cell { grapheme: String::from("┌"), style: border });
    buf.set((width - 1) as i32, 0, Cell { grapheme: String::from("┐"), style: border });
    buf.set(0, (height - 1) as i32, Cell { grapheme: String::from("└"), style: border });
    buf.set((width - 1) as i32, (height - 1) as i32, Cell { grapheme: String::from("┘"), style: border });
    let t_st = if focused {
        Style::new(COLOR_NAVY, COLOR_YELLOW, CHAR_BOLD)
    } else {
        Style::new(COLOR_WHITE, COLOR_BLUE, 0)
    };
    write_str(buf, 2, 0, width.saturating_sub(4), title, t_st);
}

fn write_str(buf: &mut CellBuf, mut x: usize, y: usize, max_w: usize, s: &str, style: Style) -> usize {
    let end = x + max_w;
    for ch in s.chars() {
        let cw = char_display_width(ch).max(1);
        if x + cw > end {
            break;
        }
        buf.set(x as i32, y as i32, Cell { grapheme: ch.to_string(), style });
        x += cw;
    }
    x
}

/// Loads up to `max_commits` commits, refs, and changed-file summaries strictly asynchronously via `gix-*`.
pub async fn load_git_nav_state(repo_dir: &str, max_commits: usize) -> Result<GitNavState, String> {
    let (git_path, _) = gix_discover::upwards(std::path::Path::new(repo_dir))
        .await
        .map_err(|e| format!("not a git repository: {e}"))?;
    let (git_dir, _) = git_path.into_repository_and_work_tree_directories();
    let objects_dir = git_dir.join("objects");
    let store = gix_odb::Store::at_opts(
        objects_dir,
        gix_hash::Kind::Sha1,
        &mut std::iter::empty(),
        gix_odb::store::init::Options {
            current_dir: Some(std::path::PathBuf::from(repo_dir)),
            ..Default::default()
        },
    )
    .await
    .map_err(|e| format!("open odb: {e}"))?;
    let odb: gix_odb::Handle = Rc::new(store).to_handle().into();
    let refs = gix_ref::file::Store::at(git_dir.clone(), gix_hash::Kind::Sha1);

    // Collect ref chips keyed by commit OID hex
    let mut ref_map: BTreeMap<String, Vec<GitRefChip>> = BTreeMap::new();
    let mut last_ref_err: Option<String> = None;
    let head_oid = match refs.find("HEAD").await {
        Ok(mut head_ref) => match head_ref.peel_to_id(&refs, &odb).await {
            Ok(id) => {
                let hex = id.to_string();
                ref_map.entry(hex.clone()).or_default().push(GitRefChip {
                    name: String::from("HEAD"),
                    kind: GitRefKind::Head,
                });
                Some(id)
            }
            Err(e) => {
                last_ref_err = Some(format!("peel HEAD: {e}"));
                None
            }
        },
        Err(e) => {
            last_ref_err = Some(format!("find HEAD: {e}"));
            None
        }
    };

    let mut walk_tips: Vec<gix_hash::ObjectId> = Vec::new();
    if let Some(tip) = head_oid {
        walk_tips.push(tip);
    }
    match refs.iter() {
        Ok(platform) => match platform.all().await {
            Ok(mut iter) => {
                while let Some(res) = iter.next().await {
                    let mut r = match res {
                        Ok(r) => r,
                        Err(e) => {
                            if last_ref_err.is_none() {
                                last_ref_err = Some(format!("iter ref: {e}"));
                            }
                            continue;
                        }
                    };
                    let full = r.name.as_bstr().to_string();
                    let (kind, short) = if let Some(b) = full.strip_prefix("refs/heads/") {
                        (GitRefKind::Branch, b.to_string())
                    } else if let Some(t) = full.strip_prefix("refs/tags/") {
                        (GitRefKind::Tag, t.to_string())
                    } else {
                        continue;
                    };
                    match r.peel_to_id(&refs, &odb).await {
                        Ok(id) => {
                            if kind == GitRefKind::Branch && !walk_tips.contains(&id) {
                                walk_tips.push(id);
                            }
                            ref_map
                                .entry(id.to_string())
                                .or_default()
                                .push(GitRefChip { name: short, kind });
                        }
                        Err(e) => {
                            if last_ref_err.is_none() {
                                last_ref_err = Some(format!("peel {full}: {e}"));
                            }
                        }
                    }
                }
            }
            Err(e) => {
                if last_ref_err.is_none() {
                    last_ref_err = Some(format!("refs all: {e}"));
                }
            }
        },
        Err(e) => {
            if last_ref_err.is_none() {
                last_ref_err = Some(format!("refs iter: {e}"));
            }
        }
    }

    if walk_tips.is_empty() {
        if let Some(err) = last_ref_err {
            return Err(format!("load refs ({}): {err}", git_dir.display()));
        }
        return Ok(GitNavState::new(repo_dir.to_string(), Vec::new()));
    }

    let mut commits = Vec::new();
    let mut walk = gix_traverse::commit::Simple::new(walk_tips, &odb);
    let mut buf = Vec::new();
    let mut active_lanes: Vec<Option<String>> = Vec::new();
    while commits.len() < max_commits {
        let Some(Ok(info)) = walk.next().await else {
            break;
        };
        let oid = info.id;
        let Ok(commit_ref) = odb.find_commit(&oid, &mut buf).await else {
            continue;
        };
        let oid_hex = oid.to_string();
        let short_oid = oid_hex[..oid_hex.len().min(7)].to_string();
        let parents: Vec<String> = commit_ref.parents().map(|p| p.to_string()).collect();
        let first_parent = commit_ref.parents().next();
        let tree_id = commit_ref.tree();
        let msg = String::from_utf8_lossy(commit_ref.message).into_owned();
        let mut msg_lines = msg.lines();
        let subject = msg_lines.next().unwrap_or("").to_string();
        let body = msg_lines.collect::<Vec<_>>().join("\n").trim().to_string();
        let (author_name, author_email, author_time) = match commit_ref.author() {
            Ok(a) => (
                String::from_utf8_lossy(a.name).into_owned(),
                String::from_utf8_lossy(a.email).into_owned(),
                a.time().map(format_git_time).unwrap_or_default(),
            ),
            Err(_) => (String::new(), String::new(), String::new()),
        };
        let (committer_name, committer_email, committer_time) = match commit_ref.committer() {
            Ok(c) => (
                String::from_utf8_lossy(c.name).into_owned(),
                String::from_utf8_lossy(c.email).into_owned(),
                c.time().map(format_git_time).unwrap_or_default(),
            ),
            Err(_) => (String::new(), String::new(), String::new()),
        };

        // Only eagerly diff the first 16 commits so entering `.git` stays fast;
        // older commits can be inspected via snapshot/diff on demand.
        let mut added = Vec::new();
        let mut updated = Vec::new();
        let mut deleted = Vec::new();
        if commits.len() < 16 {
            let parent_tree = if let Some(pid) = first_parent {
                let mut pbuf = Vec::new();
                odb.find_commit(&pid, &mut pbuf).await.ok().map(|pc| pc.tree())
            } else {
                None
            };
            diff_trees(&odb, parent_tree, Some(tree_id), &mut added, &mut updated, &mut deleted).await;
        }

        // Assign multi-lane DAG column for this commit and advance lane expectations to its parents.
        let lane = if let Some(pos) = active_lanes.iter().position(|slot| slot.as_deref() == Some(oid_hex.as_str())) {
            pos
        } else if let Some(empty) = active_lanes.iter().position(|slot| slot.is_none()) {
            empty
        } else {
            active_lanes.push(None);
            active_lanes.len() - 1
        };
        for (i, slot) in active_lanes.iter_mut().enumerate() {
            if i != lane && slot.as_deref() == Some(oid_hex.as_str()) {
                *slot = None;
            }
        }
        active_lanes[lane] = parents.first().cloned();
        for p in parents.iter().skip(1) {
            if !active_lanes.iter().any(|s| s.as_deref() == Some(p.as_str())) {
                if let Some(empty) = active_lanes.iter().position(|s| s.is_none()) {
                    active_lanes[empty] = Some(p.clone());
                } else if active_lanes.len() < 6 {
                    active_lanes.push(Some(p.clone()));
                }
            }
        }

        let chips = ref_map.remove(&oid_hex).unwrap_or_default();
        commits.push(GitNavCommit {
            oid_hex,
            short_oid,
            parents,
            author_name,
            author_email,
            author_time,
            committer_name,
            committer_email,
            committer_time,
            subject,
            body,
            refs: chips,
            added,
            updated,
            deleted,
            lane,
        });
    }

    Ok(GitNavState::new(repo_dir.to_string(), commits))
}

/// Formats a `gix_date::Time` as `YYYY-MM-DD HH:MM:SS ±HHMM` (matching Go `git_navigator.go`).
fn format_git_time(t: gix_date::Time) -> String {
    let local_secs = t.seconds + (t.offset as i64);
    let days = local_secs.div_euclid(86_400);
    let secs_of_day = local_secs.rem_euclid(86_400);
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let sign = if t.offset < 0 { '-' } else { '+' };
    let abs_off = t.offset.unsigned_abs();
    let oh = abs_off / 3600;
    let om = (abs_off % 3600) / 60;
    format!("{year:04}-{m:02}-{d:02} {hour:02}:{minute:02}:{second:02} {sign}{oh:02}{om:02}")
}

/// Diffs two Git trees iteratively, immediately skipping any subtree whose `ObjectId`
/// matches between `old_tree` and `new_tree`. This avoids decompressing unchanged
/// directories across commit history when entering `.git`.
async fn diff_trees(
    odb: &gix_odb::Handle,
    old_tree: Option<gix_hash::ObjectId>,
    new_tree: Option<gix_hash::ObjectId>,
    added: &mut Vec<String>,
    updated: &mut Vec<String>,
    deleted: &mut Vec<String>,
) {
    let mut stack: Vec<(Option<gix_hash::ObjectId>, Option<gix_hash::ObjectId>, String)> =
        vec![(old_tree, new_tree, String::new())];
    let mut obuf = Vec::new();
    let mut nbuf = Vec::new();

    while let Some((oid_old, oid_new, prefix)) = stack.pop() {
        if oid_old == oid_new {
            continue;
        }
        let mut old_map: BTreeMap<String, (bool, gix_hash::ObjectId)> = BTreeMap::new();
        if let Some(tid) = oid_old {
            if let Ok(iter) = odb.find_tree_iter(&tid, &mut obuf).await {
                for ent in iter.flatten() {
                    let name = String::from_utf8_lossy(ent.filename).into_owned();
                    old_map.insert(name, (ent.mode.is_tree(), ent.oid.to_owned()));
                }
            }
        }
        let mut new_map: BTreeMap<String, (bool, gix_hash::ObjectId)> = BTreeMap::new();
        if let Some(tid) = oid_new {
            if let Ok(iter) = odb.find_tree_iter(&tid, &mut nbuf).await {
                for ent in iter.flatten() {
                    let name = String::from_utf8_lossy(ent.filename).into_owned();
                    new_map.insert(name, (ent.mode.is_tree(), ent.oid.to_owned()));
                }
            }
        }

        for (name, (new_is_tree, new_oid)) in &new_map {
            let full = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            match old_map.get(name) {
                None => {
                    if *new_is_tree {
                        stack.push((None, Some(*new_oid), full));
                    } else {
                        added.push(full);
                    }
                }
                Some((old_is_tree, old_oid)) => {
                    if old_oid == new_oid && old_is_tree == new_is_tree {
                        continue;
                    }
                    match (*old_is_tree, *new_is_tree) {
                        (true, true) => stack.push((Some(*old_oid), Some(*new_oid), full)),
                        (false, false) => updated.push(full),
                        (true, false) => {
                            stack.push((Some(*old_oid), None, full.clone()));
                            added.push(full);
                        }
                        (false, true) => {
                            deleted.push(full.clone());
                            stack.push((None, Some(*new_oid), full));
                        }
                    }
                }
            }
        }
        for (name, (old_is_tree, old_oid)) in &old_map {
            if !new_map.contains_key(name) {
                let full = if prefix.is_empty() {
                    name.clone()
                } else {
                    format!("{prefix}/{name}")
                };
                if *old_is_tree {
                    stack.push((Some(*old_oid), None, full));
                } else {
                    deleted.push(full);
                }
            }
        }
    }
}

/// Loads virtual `PaneEntry` items for a commit's tree at `sub_path` (for `GitSnapshotMode`).
pub async fn load_snapshot_entries(
    repo_dir: &str,
    commit_oid: &str,
    sub_path: &str,
) -> Result<(Option<String>, Vec<PaneEntry>), String> {
    let (git_path, _) = gix_discover::upwards(std::path::Path::new(repo_dir))
        .await
        .map_err(|e| format!("open repo: {e}"))?;
    let (git_dir, _) = git_path.into_repository_and_work_tree_directories();
    let store = gix_odb::Store::at_opts(
        git_dir.join("objects"),
        gix_hash::Kind::Sha1,
        &mut std::iter::empty(),
        gix_odb::store::init::Options {
            current_dir: Some(std::path::PathBuf::from(repo_dir)),
            ..Default::default()
        },
    )
    .await
    .map_err(|e| format!("open odb: {e}"))?;
    let odb: gix_odb::Handle = Rc::new(store).to_handle().into();
    let oid = gix_hash::ObjectId::from_hex(commit_oid.as_bytes())
        .map_err(|e| format!("invalid oid: {e}"))?;
    let mut buf = Vec::new();
    let commit = odb
        .find_commit(&oid, &mut buf)
        .await
        .map_err(|e| format!("find commit: {e}"))?;
    let parent_oid = commit.parents().next().map(|p| p.to_string());
    let mut cur_tree = commit.tree();

    // Descend into `sub_path`
    for seg in sub_path.split('/').filter(|s| !s.is_empty()) {
        let mut tbuf = Vec::new();
        let tree_iter = odb
            .find_tree_iter(&cur_tree, &mut tbuf)
            .await
            .map_err(|e| format!("find tree: {e}"))?;
        let mut found = None;
        for ent in tree_iter.flatten() {
            if ent.filename == seg.as_bytes() && ent.mode.is_tree() {
                found = Some(ent.oid.to_owned());
                break;
            }
        }
        cur_tree = found.ok_or_else(|| format!("tree path not found: {sub_path}"))?;
    }

    let commit_time_str = commit
        .author()
        .ok()
        .and_then(|a| a.time().ok())
        .map(format_git_time)
        .unwrap_or_default();
    let mut tbuf = Vec::new();
    let tree_iter = odb
        .find_tree_iter(&cur_tree, &mut tbuf)
        .await
        .map_err(|e| format!("read tree: {e}"))?;
    let mut raw_entries: Vec<(String, bool, u32, gix_hash::ObjectId)> = Vec::new();
    for ent in tree_iter.flatten() {
        let name = String::from_utf8_lossy(ent.filename).into_owned();
        raw_entries.push((name, ent.mode.is_tree(), ent.mode.value() as u32, ent.oid.to_owned()));
    }
    let mut entries = vec![PaneEntry::parent_dir()];
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    for (name, is_dir, mode_val, ent_oid) in raw_entries {
        let is_exec = !is_dir && (mode_val & 0o111) != 0;
        let size = if is_dir {
            0
        } else {
            odb.header(&ent_oid)
                .await
                .ok()
                .map(|h| h.size())
                .unwrap_or(0)
        };
        let item = PaneEntry {
            name,
            is_dir,
            is_exec,
            size,
            mode: mode_val & 0o777,
            meta_loaded: true,
            mod_time_str: commit_time_str.clone(),
            selected: false,
            git_change: None,
            git_badge: None,
        };
        if is_dir {
            dirs.push(item);
        } else {
            files.push(item);
        }
    }
    dirs.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    files.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    entries.extend(dirs);
    entries.extend(files);
    Ok((parent_oid, entries))
}

/// Reads a single blob at `file_path` inside `commit_oid` (returns `None` if absent).
pub async fn read_commit_blob(
    repo_dir: &str,
    commit_oid: &str,
    file_path: &str,
) -> Option<Vec<u8>> {
    let (git_path, _) = gix_discover::upwards(std::path::Path::new(repo_dir))
        .await
        .ok()?;
    let (git_dir, _) = git_path.into_repository_and_work_tree_directories();
    let store = gix_odb::Store::at_opts(
        git_dir.join("objects"),
        gix_hash::Kind::Sha1,
        &mut std::iter::empty(),
        gix_odb::store::init::Options {
            current_dir: Some(std::path::PathBuf::from(repo_dir)),
            ..Default::default()
        },
    )
    .await
    .ok()?;
    let odb: gix_odb::Handle = Rc::new(store).to_handle().into();
    let oid = gix_hash::ObjectId::from_hex(commit_oid.as_bytes()).ok()?;
    let mut buf = Vec::new();
    let commit = odb.find_commit(&oid, &mut buf).await.ok()?;
    let mut cur_tree = commit.tree();
    let segs: Vec<&str> = file_path.split('/').filter(|s| !s.is_empty()).collect();
    if segs.is_empty() {
        return None;
    }
    for (idx, &seg) in segs.iter().enumerate() {
        let mut tbuf = Vec::new();
        let tree_iter = odb.find_tree_iter(&cur_tree, &mut tbuf).await.ok()?;
        let mut found = None;
        for ent in tree_iter.flatten() {
            if ent.filename == seg.as_bytes() {
                found = Some((ent.mode.is_tree(), ent.oid.to_owned()));
                break;
            }
        }
        let (is_tree, next_oid) = found?;
        if idx + 1 == segs.len() {
            if is_tree {
                return None;
            }
            let mut bbuf = Vec::new();
            let blob = odb.find_blob(&next_oid, &mut bbuf).await.ok()?;
            return Some(blob.data.to_vec());
        } else {
            if !is_tree {
                return None;
            }
            cur_tree = next_oid;
        }
    }
    None
}

/// Computes changed files (`added`, `updated`, `deleted`) for a single commit on demand
/// (used when inspecting or editing commits beyond the upfront eager diff window).
pub async fn load_commit_diff_on_demand(
    repo_dir: &str,
    commit_oid: &str,
) -> Result<(Vec<String>, Vec<String>, Vec<String>), String> {
    let (git_path, _) = gix_discover::upwards(std::path::Path::new(repo_dir))
        .await
        .map_err(|e| format!("open repo: {e}"))?;
    let git_dir = git_path.as_ref().to_path_buf();
    let store = gix_odb::Store::at_opts(
        git_dir.join("objects"),
        gix_hash::Kind::Sha1,
        &mut std::iter::empty(),
        gix_odb::store::init::Options {
            current_dir: Some(std::path::PathBuf::from(repo_dir)),
            ..Default::default()
        },
    )
    .await
    .map_err(|e| format!("open odb: {e}"))?;
    let odb: gix_odb::Handle = Rc::new(store).to_handle().into();
    let oid = gix_hash::ObjectId::from_hex(commit_oid.as_bytes())
        .map_err(|e| format!("invalid oid: {e}"))?;
    let mut buf = Vec::new();
    let commit = odb
        .find_commit(&oid, &mut buf)
        .await
        .map_err(|e| format!("find commit: {e}"))?;
    let tree_id = commit.tree();
    let parent_tree = if let Some(pid) = commit.parents().next() {
        let mut pbuf = Vec::new();
        odb.find_commit(&pid, &mut pbuf).await.ok().map(|pc| pc.tree())
    } else {
        None
    };
    let mut added = Vec::new();
    let mut updated = Vec::new();
    let mut deleted = Vec::new();
    diff_trees(&odb, parent_tree, Some(tree_id), &mut added, &mut updated, &mut deleted).await;
    Ok((added, updated, deleted))
}
