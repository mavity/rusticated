//! Single Commander-style blue file-manager pane ported directly from Go
//! `kabibi/ui/filemanager/filepane_render.go` and `filepane_widget.go`.

use crate::git::RepoBadgeInfo;
use crate::ui::git_navigator::{GitNavAction, GitNavState, GitSnapshotState};
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, char_display_width, str_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame};

// Classic Norton / Far Manager blue panel palette matching Go `filepane_render.go`.
pub const COLOR_BLUE: Color = Color(0x0000A8);
pub const COLOR_YELLOW: Color = Color(0xFFD700);
pub const COLOR_WHITE: Color = Color(0xE5E5E5);
pub const COLOR_GRAY: Color = Color(0xB0B0B0);
pub const COLOR_DARK_GRAY: Color = Color(0x3A3A3A);
pub const COLOR_NAVY: Color = Color(0x000080);
pub const COLOR_CYAN: Color = Color(0x00D9FF);
pub const COLOR_BRIGHT_CYAN: Color = Color(0x55FFFF);
pub const COLOR_GREEN: Color = Color(0x00FF87);
pub const COLOR_FADED_META: Color = Color(0x5664A8);
pub const COLOR_DIM_DIR: Color = Color(0x8E9BB0);
pub const COLOR_MUTED_NAVY: Color = Color(0x4A5580);
pub const COLOR_MUTED_YELLOW: Color = Color(0xB89B00);
pub const COLOR_FADED_YELLOW: Color = Color(0x7A6612);
pub const COLOR_MUTED_GREEN: Color = Color(0x2E7D5B);
pub const COLOR_FADED_GREEN: Color = Color(0x1F5640);
pub const COLOR_MUTED_RED: Color = Color(0xA85858);
pub const COLOR_FADED_RED: Color = Color(0x6E3939);
pub const COLOR_GHOST_NAVY: Color = Color(0x2F3B6E);

pub const GLYPH_EXEC: char = '▸';
pub const GLYPH_MARKED: char = '✓';
pub const GLYPH_ADDED: char = '✚';
pub const GLYPH_MODIFIED: char = '◈';
pub const GLYPH_RENAMED: char = '⇄';
pub const GLYPH_DELETED: char = '✕';

const BASE_DESIRED_COL_WIDTH: usize = 18;
const MAX_DESIRED_COL_WIDTH: usize = 32;

/// One directory entry in a `FilePaneWidget`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PaneEntry {
    pub name: String,
    pub is_dir: bool,
    pub is_exec: bool,
    pub size: u64,
    pub mode: u32,
    pub meta_loaded: bool,
    pub mod_time_str: String,
    pub selected: bool,
    pub git_change: Option<char>,
    pub git_badge: Option<String>,
}

impl PaneEntry {
    pub fn parent_dir() -> Self {
        Self {
            name: String::from(".."),
            is_dir: true,
            is_exec: false,
            size: 0,
            mode: 0o755,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        }
    }
}

/// Formats a Unix-style permission string (`-rwxr-xr-x`, `drwxr-xr-x`, etc.) from `mode` and `is_dir`.
pub fn format_mode_perm(mode: u32, is_dir: bool) -> String {
    let mut s = String::with_capacity(10);
    s.push(if is_dir { 'd' } else { '-' });
    let bits = [
        (0o400, 'r'),
        (0o200, 'w'),
        (0o100, 'x'),
        (0o040, 'r'),
        (0o020, 'w'),
        (0o010, 'x'),
        (0o004, 'r'),
        (0o002, 'w'),
        (0o001, 'x'),
    ];
    for (mask, ch) in bits {
        s.push(if (mode & mask) != 0 { ch } else { '-' });
    }
    s
}

/// Formats `RepoBadgeInfo` into the exact Go `.git` badge string:
/// - While loading (`!loaded`): `main   ✚   ◈   ✕` (ghost placeholders)
/// - Once loaded: `main ✚3 ◈5 ✕1` (only non-zero counts shown, matching Go `formatGitBadge`)
pub fn format_git_badge(info: &RepoBadgeInfo) -> String {
    if !info.loaded {
        let mut parts = Vec::new();
        if !info.branch.is_empty() {
            parts.push(info.branch.clone());
        }
        parts.push(format!("  {GLYPH_ADDED}  "));
        parts.push(format!("{GLYPH_MODIFIED}  "));
        parts.push(format!("{GLYPH_DELETED}  "));
        return parts.join(" ");
    }
    let mut parts = Vec::new();
    if !info.branch.is_empty() {
        parts.push(info.branch.clone());
    }
    if info.added > 0 {
        parts.push(format!("{GLYPH_ADDED}{}", info.added));
    }
    if info.modified > 0 {
        parts.push(format!("{GLYPH_MODIFIED}{}", info.modified));
    }
    if info.deleted > 0 {
        parts.push(format!("{GLYPH_DELETED}{}", info.deleted));
    }
    parts.join(" ")
}

/// Formats an integer with ASCII thousands commas (`6,272`).
pub fn format_commas(n: u64) -> String {
    let s = n.to_string();
    let mut out = String::with_capacity(s.len() + s.len() / 3);
    for (i, ch) in s.chars().rev().enumerate() {
        if i > 0 && i % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    out.chars().rev().collect()
}

/// Extracts the short directory title name matching Go `dirTitleName`.
pub fn dir_title_name(path: &str) -> String {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        return String::from("/");
    }
    match trimmed.rfind(['/', '\\']) {
        Some(pos) => trimmed[pos + 1..].to_string(),
        None => trimmed.to_string(),
    }
}

/// Extracts parent directory name for the `..` status row.
pub fn parent_dir_title(path: &str) -> String {
    let trimmed = path.trim_end_matches(['/', '\\']);
    match trimmed.rfind(['/', '\\']) {
        Some(0) => String::from("/"),
        Some(pos) => dir_title_name(&trimmed[..pos]),
        None => String::from(".."),
    }
}

#[derive(Copy, Clone, Debug)]
pub struct PaneGrid {
    pub num_cols: usize,
    pub items_per_col: usize,
    pub col_width: usize,
}

fn desired_col_width_for_items(items: &[PaneEntry]) -> usize {
    let mut desired = BASE_DESIRED_COL_WIDTH;
    for item in items {
        let needed = str_display_width(&item.name) + 1;
        if needed > desired {
            desired = needed;
            if desired >= MAX_DESIRED_COL_WIDTH {
                return MAX_DESIRED_COL_WIDTH;
            }
        }
    }
    desired
}

pub fn pane_grid_metrics(width: usize, height: usize, items: &[PaneEntry]) -> PaneGrid {
    let desired = desired_col_width_for_items(items);
    let inner_w = width.saturating_sub(2);
    let num_cols = (inner_w / desired).max(1);
    let items_per_col = if height > 4 { height - 4 } else { 1 };
    let col_width = (inner_w / num_cols).max(1);
    PaneGrid {
        num_cols,
        items_per_col,
        col_width,
    }
}

fn clamp_first_visible_col(
    first_col: usize,
    item_count: usize,
    num_cols: usize,
    items_per_col: usize,
) -> usize {
    let ipc = items_per_col.max(1);
    let total_cols = item_count.div_ceil(ipc);
    let max_first = total_cols.saturating_sub(num_cols);
    first_col.min(max_first)
}

fn ensure_selected_col_visible(
    first_col: usize,
    selected_idx: usize,
    item_count: usize,
    num_cols: usize,
    items_per_col: usize,
) -> usize {
    let ipc = items_per_col.max(1);
    let sel_col = selected_idx / ipc;
    let mut fc = clamp_first_visible_col(first_col, item_count, num_cols, ipc);
    if sel_col < fc {
        fc = sel_col;
    } else if sel_col >= fc + num_cols {
        fc = sel_col + 1 - num_cols;
    }
    clamp_first_visible_col(fc, item_count, num_cols, ipc)
}

#[inline]
fn make_cell(ch: char, fg: Color, bg: Color, bold: bool) -> Cell {
    Cell {
        grapheme: ch.to_string(),
        style: Style::new(fg, bg, if bold { CHAR_BOLD } else { 0 }),
    }
}

fn truncate_to_width(s: &str, max_width: usize) -> String {
    if str_display_width(s) <= max_width {
        return s.to_string();
    }
    let eff = max_width.saturating_sub(1);
    if eff == 0 {
        return String::new();
    }
    let mut out = String::new();
    let mut w = 0usize;
    for ch in s.chars() {
        let cw = char_display_width(ch);
        if w + cw > eff {
            break;
        }
        out.push(ch);
        w += cw;
    }
    out.trim_end_matches(' ').to_string()
}

fn entry_indicators(item: &PaneEntry) -> Vec<char> {
    if item.name == ".." {
        return Vec::new();
    }
    let mut ind = Vec::new();
    if item.is_exec && !item.is_dir {
        ind.push(GLYPH_EXEC);
    }
    if let Some(ch) = item.git_change {
        let glyph = match ch {
            'A' => Some(GLYPH_ADDED),
            'M' => Some(GLYPH_MODIFIED),
            'R' => Some(GLYPH_RENAMED),
            _ => None,
        };
        if let Some(g) = glyph {
            ind.push(' ');
            ind.push(g);
        }
    }
    if item.selected {
        ind.push(' ');
        ind.push(GLYPH_MARKED);
    }
    ind
}

fn pane_cell(ch: char, item: &PaneEntry, is_selected: bool) -> Cell {
    if is_selected {
        if item.selected {
            return make_cell(ch, COLOR_NAVY, COLOR_YELLOW, true);
        }
        let fg = if item.is_dir {
            COLOR_DARK_GRAY
        } else {
            COLOR_NAVY
        };
        return make_cell(ch, fg, COLOR_YELLOW, false);
    }
    if item.selected {
        return make_cell(ch, COLOR_YELLOW, COLOR_BLUE, true);
    }
    if item.is_dir {
        return make_cell(ch, COLOR_WHITE, COLOR_BLUE, false);
    }
    if item.is_exec {
        return make_cell(ch, COLOR_GREEN, COLOR_BLUE, false);
    }
    make_cell(ch, COLOR_CYAN, COLOR_BLUE, false)
}

fn pane_indicator_cell(ch: char, is_selected: bool, git_faded: bool) -> Cell {
    let bg = if is_selected { COLOR_YELLOW } else { COLOR_BLUE };
    let fg = if is_selected {
        COLOR_MUTED_NAVY
    } else if git_faded && matches!(ch, GLYPH_ADDED | GLYPH_MODIFIED | GLYPH_RENAMED | GLYPH_DELETED) {
        match ch {
            GLYPH_ADDED => COLOR_FADED_GREEN,
            GLYPH_MODIFIED => COLOR_FADED_YELLOW,
            GLYPH_RENAMED => COLOR_FADED_META,
            GLYPH_DELETED => COLOR_FADED_RED,
            _ => COLOR_FADED_META,
        }
    } else {
        match ch {
            GLYPH_EXEC => COLOR_MUTED_GREEN,
            GLYPH_ADDED => COLOR_GREEN,
            GLYPH_MODIFIED => COLOR_YELLOW,
            GLYPH_RENAMED => COLOR_BRIGHT_CYAN,
            GLYPH_DELETED => COLOR_MUTED_RED,
            GLYPH_MARKED => COLOR_MUTED_YELLOW,
            _ => COLOR_GRAY,
        }
    };
    make_cell(ch, fg, bg, false)
}

/// Incremental metadata update delivered by the background stat worker.
#[derive(Clone, Debug)]
pub struct PaneStatUpdate {
    pub name: String,
    pub is_dir: bool,
    pub is_exec: bool,
    pub size: u64,
    pub mode: u32,
    pub mod_time_str: String,
}

/// Action emitted by `FilePaneWidget::handle_event`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PaneAction {
    EnterDir(String),
    OpenFile(String),
    ExecFile(String),
    InspectGit(String),
    GitNav(GitNavAction),
    SnapshotEnterDir(String),
    SnapshotOpenFile(String),
    SnapshotExitToNav,
    SnapshotOpenCommitEditor,
}

/// Stateful single Commander-style file pane implementing `ui::Widget`.
pub struct FilePaneWidget {
    pub dir: String,
    pub title: String,
    pub items: Vec<PaneEntry>,
    pub selected_idx: usize,
    pub first_visible_col: usize,
    pub stats_done: bool,
    pub git_faded: bool,
    pub last_total_bytes: u64,
    pub has_last_total: bool,
    pub show_hidden: bool,
    pub searching: bool,
    pub search_start: usize,
    pub search_text: String,
    pub search_cursor: usize,
    pub last_width: usize,
    pub last_height: usize,
    pub git_nav: Option<GitNavState>,
    pub git_snapshot: Option<GitSnapshotState>,
    pub pending_actions: Vec<PaneAction>,
}

impl FilePaneWidget {
    pub fn new(dir: &str) -> Self {
        Self {
            dir: dir.to_string(),
            title: dir_title_name(dir),
            items: vec![PaneEntry::parent_dir()],
            selected_idx: 0,
            first_visible_col: 0,
            stats_done: true,
            git_faded: false,
            last_total_bytes: 0,
            has_last_total: false,
            show_hidden: true,
            searching: false,
            search_start: 0,
            search_text: String::new(),
            search_cursor: 0,
            last_width: 40,
            last_height: 18,
            git_nav: None,
            git_snapshot: None,
            pending_actions: Vec::new(),
        }
    }

    /// Enters interactive `GitNavMode` inside this pane.
    pub fn enter_git_nav(&mut self, nav: GitNavState) {
        self.git_snapshot = None;
        self.git_nav = Some(nav);
    }

    /// Enters read-only `GitSnapshotMode` inside this pane.
    pub fn enter_git_snapshot(&mut self, snap: GitSnapshotState) {
        let banner = if snap.sub_path.is_empty() {
            format!("@{}", snap.commit_summary)
        } else {
            format!("@{}/{}", snap.commit_summary, snap.sub_path)
        };
        self.title = banner;
        self.items = snap.entries.clone();
        self.selected_idx = 0;
        self.first_visible_col = 0;
        self.git_snapshot = Some(snap);
    }

    /// Exits `GitNavMode` / `GitSnapshotMode` back to normal directory view.
    pub fn exit_git_modes(&mut self) {
        self.git_nav = None;
        self.git_snapshot = None;
        self.title = dir_title_name(&self.dir);
    }

    pub fn set_entries(&mut self, dir: &str, entries: Vec<PaneEntry>) {
        self.set_entries_focus(dir, entries, None, true);
    }

    /// Replaces pane entries, focusing `focus_name` when present (matching Go `LoadDirFocus`),
    /// retaining prior footer totals while async stats are in flight, and ensuring the
    /// selected column is visible.
    pub fn set_entries_focus(
        &mut self,
        dir: &str,
        entries: Vec<PaneEntry>,
        focus_name: Option<&str>,
        stats_done: bool,
    ) {
        if self.stats_done && !self.dir.is_empty() {
            let total: u64 = self
                .items
                .iter()
                .filter(|i| i.name != ".." && !i.is_dir)
                .map(|i| i.size)
                .sum();
            self.last_total_bytes = total;
            self.has_last_total = true;
        }
        self.dir = dir.to_string();
        self.title = dir_title_name(dir);
        self.items = entries;
        self.selected_idx = 0;
        self.first_visible_col = 0;
        self.git_faded = false;
        if let Some(target) = focus_name {
            if let Some(pos) = self.items.iter().position(|it| it.name == target) {
                self.selected_idx = pos;
            }
        }
        let grid = pane_grid_metrics(self.last_width, self.last_height, &self.items);
        self.first_visible_col = ensure_selected_col_visible(
            self.first_visible_col,
            self.selected_idx,
            self.items.len(),
            grid.num_cols,
            grid.items_per_col,
        );
        self.stats_done = stats_done;
    }

    /// Applies an incremental batch of background stat updates when the pane is still on `dir`.
    pub fn apply_stat_batch(&mut self, dir: &str, updates: &[PaneStatUpdate], complete: bool) {
        if self.dir != dir || self.git_snapshot.is_some() {
            return;
        }
        for upd in updates {
            if let Some(it) = self.items.iter_mut().find(|i| i.name == upd.name) {
                it.is_dir = upd.is_dir;
                it.is_exec = upd.is_exec;
                it.size = upd.size;
                it.mode = upd.mode;
                it.mod_time_str = upd.mod_time_str.clone();
                it.meta_loaded = true;
            }
        }
        if complete {
            self.stats_done = true;
            let total: u64 = self
                .items
                .iter()
                .filter(|i| i.name != ".." && !i.is_dir)
                .map(|i| i.size)
                .sum();
            self.last_total_bytes = total;
            self.has_last_total = true;
        }
    }

    /// Applies live `RepoBadgeInfo` to the `.git` entry and top-level changed entries.
    pub fn apply_git_badge(&mut self, info: &RepoBadgeInfo) {
        self.apply_git_badge_styled(info, false);
    }

    /// Applies `RepoBadgeInfo` with optional `faded` styling for stale-while-revalidate LRU hits.
    pub fn apply_git_badge_styled(&mut self, info: &RepoBadgeInfo, faded: bool) {
        self.git_faded = faded;
        let badge = format_git_badge(info);
        for item in &mut self.items {
            if item.name == ".git" {
                item.git_badge = Some(badge.clone());
            } else {
                item.git_change = info
                    .entry_changes
                    .iter()
                    .find(|(n, _)| n == &item.name)
                    .map(|(_, c)| *c);
            }
        }
    }

    pub fn selected_item(&self) -> Option<&PaneEntry> {
        self.items.get(self.selected_idx)
    }

    /// Returns the currently selected non-`..` entry name so `Refresh` preserves focus.
    pub fn refresh_focus_name(&self) -> Option<String> {
        self.selected_item()
            .filter(|i| i.name != "..")
            .map(|i| i.name.clone())
    }

    pub fn marked_names(&self) -> Vec<String> {
        self.items
            .iter()
            .filter(|i| i.selected && i.name != "..")
            .map(|i| i.name.clone())
            .collect()
    }

    pub fn close_search(&mut self) {
        self.searching = false;
        self.search_text.clear();
        self.search_cursor = 0;
    }

    /// Selects or deselects all non-`..` entries matching a glob pattern (`*`, `?`).
    pub fn select_by_glob(&mut self, pattern: &str, select: bool) -> usize {
        let pat = pattern.trim();
        if pat.is_empty() {
            return 0;
        }
        let mut changed = 0usize;
        for item in &mut self.items {
            if item.name == ".." {
                continue;
            }
            if glob_match_ci(pat, &item.name) {
                if item.selected != select {
                    item.selected = select;
                    changed += 1;
                }
            }
        }
        changed
    }

    pub fn drain_actions(&mut self) -> Vec<PaneAction> {
        core::mem::take(&mut self.pending_actions)
    }

    /// Renders this pane directly into a `CellBuf` (shared by `Widget::render` and `DualPaneWidget`).
    pub fn render_buf(&mut self, width: usize, height: usize, focused: bool) -> CellBuf {
        self.last_width = width;
        self.last_height = height;
        if self.git_snapshot.is_none() {
            if let Some(nav) = self.git_nav.as_mut() {
                return nav.render_buf(width, height, focused);
            }
        }
        let mut buf = CellBuf::new(width, height);
        if width == 0 || height == 0 {
            return buf;
        }

        // Fill navy background + frame border
        buf.fill(
            Rect {
                x: 0,
                y: 0,
                w: width as i32,
                h: height as i32,
            },
            &make_cell(' ', COLOR_WHITE, COLOR_BLUE, false),
        );
        if width >= 2 && height >= 2 {
            for x in 1..(width - 1) {
                buf.set(x as i32, 0, make_cell('─', COLOR_GRAY, COLOR_BLUE, false));
                buf.set(
                    x as i32,
                    (height - 1) as i32,
                    make_cell('─', COLOR_GRAY, COLOR_BLUE, false),
                );
            }
            for y in 1..(height - 1) {
                buf.set(0, y as i32, make_cell('│', COLOR_GRAY, COLOR_BLUE, false));
                buf.set(
                    (width - 1) as i32,
                    y as i32,
                    make_cell('│', COLOR_GRAY, COLOR_BLUE, false),
                );
            }
            buf.set(0, 0, make_cell('┌', COLOR_GRAY, COLOR_BLUE, false));
            buf.set(
                (width - 1) as i32,
                0,
                make_cell('┐', COLOR_GRAY, COLOR_BLUE, false),
            );
            buf.set(
                0,
                (height - 1) as i32,
                make_cell('└', COLOR_GRAY, COLOR_BLUE, false),
            );
            buf.set(
                (width - 1) as i32,
                (height - 1) as i32,
                make_cell('┘', COLOR_GRAY, COLOR_BLUE, false),
            );
        }

        // Centered title
        let title_str = if self.title.trim().is_empty() {
            "."
        } else {
            self.title.trim()
        };
        if width > 2 {
            let max_t = width - 2;
            let mut label = format!(" {title_str} ");
            if str_display_width(&label) > max_t {
                label = format!(" {} ", truncate_to_width(title_str, max_t.saturating_sub(2)));
            }
            let start = 1 + max_t.saturating_sub(str_display_width(&label)) / 2;
            let (tfg, tbg) = if focused {
                (COLOR_DARK_GRAY, COLOR_YELLOW)
            } else {
                (COLOR_GRAY, COLOR_BLUE)
            };
            let mut col = 0usize;
            for ch in label.chars() {
                if start + col >= width - 1 {
                    break;
                }
                buf.set((start + col) as i32, 0, make_cell(ch, tfg, tbg, true));
                col += char_display_width(ch).max(1);
            }
        }

        let inner_w = width.saturating_sub(2);
        let inner_h = height.saturating_sub(2);
        if inner_w == 0 || inner_h == 0 {
            return buf;
        }

        // Optional Git Snapshot Mode banner row (`@<short_oid> <summary>  [F4: Edit]`)
        let banner_rows = if let Some(ref snap) = self.git_snapshot {
            if inner_h >= 4 {
                let short = &snap.commit_oid[..snap.commit_oid.len().min(7)];
                let sub = if snap.sub_path.is_empty() {
                    String::new()
                } else {
                    format!(" /{}", snap.sub_path)
                };
                let banner = format!("@{short}{sub}  {}  [F4: Edit]", snap.commit_summary);
                let trunc = truncate_to_width(&banner, inner_w);
                let mut cx = 1usize;
                for ch in trunc.chars() {
                    if cx >= width - 1 {
                        break;
                    }
                    buf.set(cx as i32, 1, make_cell(ch, COLOR_YELLOW, COLOR_BLUE, true));
                    cx += char_display_width(ch).max(1);
                }
                1usize
            } else {
                0usize
            }
        } else {
            0usize
        };

        // Multi-column file grid
        let grid = pane_grid_metrics(width, height.saturating_sub(banner_rows), &self.items);
        self.first_visible_col = ensure_selected_col_visible(
            self.first_visible_col,
            self.selected_idx,
            self.items.len(),
            grid.num_cols,
            grid.items_per_col,
        );
        let start_idx = self.first_visible_col * grid.items_per_col;
        for c in 0..grid.num_cols {
            for r in 0..grid.items_per_col {
                let idx = start_idx + c * grid.items_per_col + r;
                let Some(item) = self.items.get(idx) else {
                    continue;
                };
                render_pane_entry(
                    &mut buf,
                    1 + c * grid.col_width,
                    1 + banner_rows + r,
                    grid.col_width,
                    width - 1,
                    item,
                    idx == self.selected_idx && focused,
                    self.git_faded,
                );
            }
        }

        // Footer separator + selected item details
        if inner_h >= 2 && height >= 4 {
            let sep_y = height - 3;
            let detail_y = height - 2;
            for x in 1..(width - 1) {
                buf.set(
                    x as i32,
                    sep_y as i32,
                    make_cell('─', COLOR_GRAY, COLOR_BLUE, false),
                );
                buf.set(
                    x as i32,
                    detail_y as i32,
                    make_cell(' ', COLOR_WHITE, COLOR_BLUE, false),
                );
            }
            buf.set(
                0,
                sep_y as i32,
                make_cell('├', COLOR_GRAY, COLOR_BLUE, false),
            );
            buf.set(
                (width - 1) as i32,
                sep_y as i32,
                make_cell('┤', COLOR_GRAY, COLOR_BLUE, false),
            );
            self.render_selected_details(&mut buf, detail_y, width);
        }

        // Bottom border total count + bytes (or right-aligned instant search bar matching Go `filepane_render.go:1081-1117`).
        if self.searching {
            let needle = self.search_text.to_lowercase();
            let has_match = !needle.is_empty()
                && self
                    .items
                    .iter()
                    .any(|it| it.name != ".." && it.name.to_lowercase().starts_with(&needle));
            let text_fg = if has_match || needle.is_empty() {
                COLOR_YELLOW
            } else {
                COLOR_CYAN
            };
            let chars: Vec<char> = self.search_text.chars().collect();
            let cur = self.search_cursor.min(chars.len());
            let left: String = chars[..cur].iter().collect();
            let right: String = chars[cur..].iter().collect();
            let label = format!("[{left}|{right}]");
            let lw = str_display_width(&label);
            let mut col = width.saturating_sub(1 + lw).max(1);
            for ch in label.chars() {
                if col >= width - 1 {
                    break;
                }
                buf.set(
                    col as i32,
                    (height - 1) as i32,
                    make_cell(ch, text_fg, COLOR_NAVY, false),
                );
                col += char_display_width(ch).max(1);
            }
        } else {
            self.render_bottom_total(&mut buf, width, height);
        }

        buf
    }

    fn render_selected_details(&self, buf: &mut CellBuf, detail_y: usize, width: usize) {
        // Render right-aligned marked-items totals on the separator row (`├─┤`) with yellow digits
        // (matching Go `filepane_render.go`).
        if detail_y >= 1 {
            let sep_y = (detail_y - 1) as i32;
            let marked_count = self.items.iter().filter(|i| i.selected && i.name != "..").count();
            if marked_count > 0 {
                let marked_bytes: u64 = self
                    .items
                    .iter()
                    .filter(|i| i.selected && i.name != ".." && !i.is_dir)
                    .map(|i| i.size)
                    .sum();
                let cnt = format_commas(marked_count as u64);
                let sz = if marked_bytes > 0 {
                    format!("──{}b", format_commas(marked_bytes))
                } else {
                    String::new()
                };
                let label = format!(" {GLYPH_MARKED} [{cnt}]{sz} ");
                let label_w = str_display_width(&label);
                if label_w + 2 < width {
                    let mut mx = width.saturating_sub(2 + label_w);
                    for ch in label.chars() {
                        if mx >= width - 1 {
                            break;
                        }
                        let (fg, bold) = if ch == GLYPH_MARKED {
                            (COLOR_YELLOW, true)
                        } else if ch.is_ascii_digit() {
                            (COLOR_YELLOW, false)
                        } else {
                            (COLOR_GRAY, false)
                        };
                        buf.set(mx as i32, sep_y, make_cell(ch, fg, COLOR_BLUE, bold));
                        mx += char_display_width(ch).max(1);
                    }
                }
            }
        }

        let Some(item) = self.items.get(self.selected_idx) else {
            return;
        };
        let display_name = if item.name == ".." && !self.dir.is_empty() {
            parent_dir_title(&self.dir)
        } else {
            item.name.clone()
        };

        // Flags `[R,H,X]` + perm, timestamp, size (matching Go `filepane_render.go:845-910`).
        let mut flags: Vec<&str> = Vec::new();
        if item.meta_loaded && (item.mode & 0o222) == 0 {
            flags.push("R");
        }
        if item.name != ".." && item.name.starts_with('.') {
            flags.push("H");
        }
        if item.meta_loaded && item.is_exec && !item.is_dir {
            flags.push("X");
        }
        let mut attr_chunk = String::new();
        if !flags.is_empty() {
            attr_chunk = format!("[{}]", flags.join(","));
        }
        if item.meta_loaded {
            if !attr_chunk.is_empty() {
                attr_chunk.push(' ');
            }
            attr_chunk.push_str(&format_mode_perm(item.mode, item.is_dir));
        }

        let size_chunk = if !item.is_dir && item.meta_loaded {
            format!("{}b", format_commas(item.size))
        } else {
            String::new()
        };

        // Narrow drop order matching Go: drop attributes -> time -> size (keep size highest priority).
        let mut meta_chunks: Vec<(String, bool)> = Vec::new();
        if !attr_chunk.is_empty() {
            meta_chunks.push((attr_chunk, false));
        }
        if item.meta_loaded && !item.mod_time_str.is_empty() {
            meta_chunks.push((item.mod_time_str.clone(), false));
        }
        if !size_chunk.is_empty() {
            meta_chunks.push((size_chunk, true));
        }

        let avail = width.saturating_sub(2);
        let total_meta_w = |cs: &[(String, bool)]| -> usize {
            cs.iter().enumerate().fold(0usize, |acc, (i, (t, _))| {
                acc + if i > 0 { 2 } else { 0 } + str_display_width(t)
            })
        };
        while !meta_chunks.is_empty() && total_meta_w(&meta_chunks) + 4 > avail {
            meta_chunks.remove(0);
        }
        let meta_w = total_meta_w(&meta_chunks);

        let name_fg = if item.is_dir {
            COLOR_WHITE
        } else if item.is_exec {
            COLOR_GREEN
        } else {
            COLOR_CYAN
        };
        let name_budget = avail.saturating_sub(if meta_w > 0 { meta_w + 1 } else { 0 });
        let name_trunc = truncate_to_width(&display_name, name_budget);
        let mut col = 1usize;
        for ch in name_trunc.chars() {
            if col >= width - 1 {
                break;
            }
            buf.set(
                col as i32,
                detail_y as i32,
                make_cell(ch, name_fg, COLOR_BLUE, false),
            );
            col += char_display_width(ch).max(1);
        }

        if !meta_chunks.is_empty() {
            let mut mx = width.saturating_sub(1 + meta_w);
            for (i, (text, is_size)) in meta_chunks.iter().enumerate() {
                if i > 0 {
                    mx += 2;
                }
                for ch in text.chars() {
                    if mx >= width - 1 {
                        break;
                    }
                    let fg = if *is_size && ch.is_ascii_digit() {
                        COLOR_BRIGHT_CYAN
                    } else {
                        COLOR_GRAY
                    };
                    buf.set(
                        mx as i32,
                        detail_y as i32,
                        make_cell(ch, fg, COLOR_BLUE, false),
                    );
                    mx += char_display_width(ch).max(1);
                }
            }
        }
    }

    fn render_bottom_total(&self, buf: &mut CellBuf, width: usize, height: usize) {
        let y = (height - 1) as i32;
        let count = self.items.iter().filter(|i| i.name != "..").count();
        let has_files = self.items.iter().any(|i| i.name != ".." && !i.is_dir);
        let total_bytes: u64 = self
            .items
            .iter()
            .filter(|i| i.name != ".." && !i.is_dir)
            .map(|i| i.size)
            .sum();
        let count_str = format_commas(count as u64);

        let mut x = 4usize; // `└───[count]`
        if x + count_str.len() + 2 >= width.saturating_sub(1) {
            return;
        }
        buf.set(x as i32, y, make_cell('[', COLOR_GRAY, COLOR_BLUE, false));
        x += 1;
        for ch in count_str.chars() {
            let fg = if ch == ',' { COLOR_GRAY } else { COLOR_BRIGHT_CYAN };
            buf.set(x as i32, y, make_cell(ch, fg, COLOR_BLUE, false));
            x += 1;
        }
        buf.set(x as i32, y, make_cell(']', COLOR_GRAY, COLOR_BLUE, false));
        x += 3; // two `─` dashes

        // Hide `──0b` when directory contains no regular files (matches Go `filepane_render.go:1040-1079`).
        if has_files {
            let shown_bytes = if !self.stats_done && total_bytes == 0 && self.has_last_total {
                self.last_total_bytes
            } else {
                total_bytes
            };
            let size_str = format_commas(shown_bytes);
            if x + size_str.len() + 1 < width.saturating_sub(1) {
                let num_color = if self.stats_done && shown_bytes > 0 {
                    COLOR_BRIGHT_CYAN
                } else {
                    COLOR_FADED_META
                };
                for ch in size_str.chars() {
                    let fg = if ch == ',' { COLOR_GRAY } else { num_color };
                    buf.set(x as i32, y, make_cell(ch, fg, COLOR_BLUE, false));
                    x += 1;
                }
                buf.set(x as i32, y, make_cell('b', COLOR_GRAY, COLOR_BLUE, false));
            }
        }
    }

    fn apply_instant_search(&mut self, advance: bool) {
        let needle = self.search_text.to_lowercase();
        if needle.is_empty() || self.items.is_empty() {
            return;
        }
        let n = self.items.len();
        let start = if advance {
            (self.selected_idx + 1) % n
        } else {
            self.selected_idx.min(n - 1)
        };
        // First pass: prefix match wrapping from `start`.
        for off in 0..n {
            let idx = (start + off) % n;
            if self.items[idx].name.to_lowercase().starts_with(&needle) {
                self.selected_idx = idx;
                return;
            }
        }
        // Second pass: subsequence match wrapping from `start` (matches Go `filepane_widget.go`).
        for off in 0..n {
            let idx = (start + off) % n;
            if is_subsequence_ci(&needle, &self.items[idx].name) {
                self.selected_idx = idx;
                return;
            }
        }
    }

    fn search_insert_char(&mut self, ch: char) {
        let mut chars: Vec<char> = self.search_text.chars().collect();
        let pos = self.search_cursor.min(chars.len());
        chars.insert(pos, ch);
        self.search_text = chars.into_iter().collect();
        self.search_cursor = pos + 1;
    }

    fn search_backspace(&mut self) {
        let mut chars: Vec<char> = self.search_text.chars().collect();
        let pos = self.search_cursor.min(chars.len());
        if pos > 0 {
            chars.remove(pos - 1);
            self.search_text = chars.into_iter().collect();
            self.search_cursor = pos - 1;
        }
    }

    fn search_delete(&mut self) {
        let mut chars: Vec<char> = self.search_text.chars().collect();
        let pos = self.search_cursor.min(chars.len());
        if pos < chars.len() {
            chars.remove(pos);
            self.search_text = chars.into_iter().collect();
        }
    }
}

/// Case-insensitive glob matcher supporting `*` and `?`.
pub fn glob_match_ci(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.to_lowercase().chars().collect();
    let t: Vec<char> = text.to_lowercase().chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_pi, mut star_ti) = (None::<usize>, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Subsequence match enforcing Go's first-rune rule: the first character of `needle_lower`
/// must match the first character of `haystack` (case-insensitively).
fn is_subsequence_ci(needle_lower: &str, haystack: &str) -> bool {
    let mut n_chars = needle_lower.chars();
    let Some(first_n) = n_chars.next() else {
        return true;
    };
    let h_lower = haystack.to_lowercase();
    let mut h_chars = h_lower.chars();
    if h_chars.next() != Some(first_n) {
        return false;
    }
    let mut cur = match n_chars.next() {
        Some(c) => c,
        None => return true,
    };
    for hc in h_chars {
        if hc == cur {
            match n_chars.next() {
                Some(next) => cur = next,
                None => return true,
            }
        }
    }
    false
}

/// Normalizes macOS Option-key composed glyphs (letters + digits) back to ASCII
/// (matches Go `option_glyphs.go`).
pub fn normalize_option_glyph(c: char) -> Option<char> {
    Some(match c {
        'å' | 'Å' => 'a',
        '∫' => 'b',
        'ç' | 'Ç' => 'c',
        '∂' => 'd',
        '´' => 'e',
        'ƒ' => 'f',
        '©' => 'g',
        '˙' => 'h',
        'ˆ' => 'i',
        '∆' => 'j',
        '˚' => 'k',
        '¬' => 'l',
        'µ' => 'm',
        '˜' => 'n',
        'ø' | 'Ø' => 'o',
        'π' => 'p',
        'œ' | 'Œ' => 'q',
        '®' => 'r',
        'ß' => 's',
        '†' => 't',
        '¨' => 'u',
        '√' => 'v',
        '∑' => 'w',
        '≈' => 'x',
        '¥' => 'y',
        'Ω' => 'z',
        '¡' => '1',
        '™' => '2',
        '£' => '3',
        '¢' => '4',
        '∞' => '5',
        '§' => '6',
        '¶' => '7',
        '•' => '8',
        'ª' => '9',
        'º' => '0',
        _ => return None,
    })
}

fn render_pane_entry(
    buf: &mut CellBuf,
    x: usize,
    y: usize,
    col_width: usize,
    max_x: usize,
    item: &PaneEntry,
    is_selected: bool,
    git_faded: bool,
) {
    let raw_name = item.name.clone();
    let indicators = entry_indicators(item);
    let ind_w: usize = indicators
        .iter()
        .map(|&c| char_display_width(c).max(1))
        .sum();
    let max_name_w = col_width.saturating_sub(1 + ind_w);
    let name = if str_display_width(&raw_name) > max_name_w {
        if col_width >= 4 && max_name_w >= 1 {
            format!("{}…", truncate_to_width(&raw_name, max_name_w))
        } else {
            truncate_to_width(&raw_name, max_name_w + 1)
        }
    } else {
        raw_name
    };

    let mut col_off = 0usize;
    for ch in name.chars() {
        if x + col_off >= max_x {
            break;
        }
        buf.set(
            (x + col_off) as i32,
            y as i32,
            pane_cell(ch, item, is_selected),
        );
        col_off += char_display_width(ch).max(1);
    }

    // Live `.git` badge (branch + dynamic colored status counts or ghost placeholders).
    if item.name == ".git" {
        if let Some(ref badge_raw) = item.git_badge {
            let rem = col_width.saturating_sub(col_off + ind_w + 2);
            if rem > 0 {
                let mut badge = format!(" {badge_raw}");
                if str_display_width(&badge) > rem + 1 {
                    badge = format!(" {}", truncate_to_width(badge_raw, rem));
                }
                let badge_fg = if is_selected {
                    COLOR_DARK_GRAY
                } else {
                    COLOR_DIM_DIR
                };
                let badge_bg = if is_selected { COLOR_YELLOW } else { COLOR_BLUE };
                let chars: Vec<char> = badge.chars().collect();
                let mut cur_fg = badge_fg;
                for (i, &ch) in chars.iter().enumerate() {
                    if x + col_off >= max_x {
                        break;
                    }
                    let mut cell_fg = cur_fg;
                    if ch == ' ' {
                        cur_fg = badge_fg;
                        cell_fg = badge_fg;
                    } else if !is_selected {
                        let has_num = chars.get(i + 1).is_some_and(|c| c.is_ascii_digit());
                        match ch {
                            GLYPH_ADDED => {
                                cell_fg = if has_num {
                                    COLOR_FADED_GREEN
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                                cur_fg = if has_num {
                                    if git_faded { COLOR_FADED_GREEN } else { COLOR_MUTED_GREEN }
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                            }
                            GLYPH_MODIFIED => {
                                cell_fg = if has_num {
                                    COLOR_FADED_YELLOW
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                                cur_fg = if has_num {
                                    if git_faded { COLOR_FADED_YELLOW } else { COLOR_MUTED_YELLOW }
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                            }
                            GLYPH_DELETED => {
                                cell_fg = if has_num {
                                    COLOR_FADED_RED
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                                cur_fg = if has_num {
                                    if git_faded { COLOR_FADED_RED } else { COLOR_MUTED_RED }
                                } else {
                                    COLOR_GHOST_NAVY
                                };
                            }
                            _ => {}
                        }
                    }
                    buf.set(
                        (x + col_off) as i32,
                        y as i32,
                        make_cell(ch, cell_fg, badge_bg, false),
                    );
                    col_off += char_display_width(ch).max(1);
                }
            }
        }
    }

    for &ch in &indicators {
        if x + col_off >= max_x {
            break;
        }
        let cell = if ch == ' ' {
            pane_cell(' ', item, is_selected)
        } else {
            pane_indicator_cell(ch, is_selected, git_faded)
        };
        buf.set((x + col_off) as i32, y as i32, cell);
        col_off += char_display_width(ch).max(1);
    }

    while col_off < col_width && x + col_off < max_x {
        buf.set(
            (x + col_off) as i32,
            y as i32,
            pane_cell(' ', item, is_selected),
        );
        col_off += 1;
    }
}

impl Widget for FilePaneWidget {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: c.max_w,
            h: c.max_h,
        }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let buf = self.render_buf(r.w.max(0) as usize, r.h.max(0) as usize, ctx.focused);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        let Event::Key(ke) = ev else {
            return false;
        };

        // GitNavMode takes priority when active and not inside a snapshot
        if self.git_snapshot.is_none() {
            if let Some(nav) = self.git_nav.as_mut() {
                if let Some(act) = nav.handle_key(ke) {
                    if act == GitNavAction::ExitToDir {
                        self.git_nav = None;
                        self.title = dir_title_name(&self.dir);
                    }
                    self.pending_actions.push(PaneAction::GitNav(act));
                }
                return true;
            }
        }

        // Instant Alt-search mode (including macOS Option-key composed glyphs)
        if !ke.mods.ctrl {
            if let KeyCode::Char(c) = ke.code {
                if ke.mods.alt {
                    if !self.searching {
                        self.searching = true;
                        self.search_start = self.selected_idx;
                    }
                    self.search_insert_char(c);
                    self.apply_instant_search(false);
                    return true;
                } else if let Some(ascii) = normalize_option_glyph(c) {
                    if !self.searching {
                        self.searching = true;
                        self.search_start = self.selected_idx;
                    }
                    self.search_insert_char(ascii);
                    self.apply_instant_search(false);
                    return true;
                }
            }
        }
        if self.searching {
            match ke.code {
                KeyCode::Esc => {
                    self.close_search();
                    return true;
                }
                KeyCode::Left => {
                    self.search_cursor = self.search_cursor.saturating_sub(1);
                    return true;
                }
                KeyCode::Right => {
                    let len = self.search_text.chars().count();
                    self.search_cursor = (self.search_cursor + 1).min(len);
                    return true;
                }
                KeyCode::Home => {
                    self.search_cursor = 0;
                    return true;
                }
                KeyCode::End => {
                    self.search_cursor = self.search_text.chars().count();
                    return true;
                }
                KeyCode::Backspace => {
                    self.search_backspace();
                    if self.search_text.is_empty() {
                        self.selected_idx = self.search_start.min(self.items.len().saturating_sub(1));
                    } else {
                        self.apply_instant_search(false);
                    }
                    return true;
                }
                KeyCode::Delete => {
                    self.search_delete();
                    if self.search_text.is_empty() {
                        self.searching = false;
                    } else {
                        self.apply_instant_search(false);
                    }
                    return true;
                }
                KeyCode::Char(c) if !ke.mods.ctrl => {
                    self.search_insert_char(c);
                    self.apply_instant_search(false);
                    return true;
                }
                _ => {
                    // Close search and fall through so Enter/Up/Down act immediately.
                    self.close_search();
                }
            }
        }

        let len = self.items.len();
        if len == 0 {
            return false;
        }
        let grid = pane_grid_metrics(self.last_width, self.last_height, &self.items);

        match ke.code {
            KeyCode::Up => {
                if self.selected_idx > 0 {
                    self.selected_idx -= 1;
                }
                true
            }
            KeyCode::Down => {
                if self.selected_idx + 1 < len {
                    self.selected_idx += 1;
                }
                true
            }
            KeyCode::Left => {
                self.selected_idx = self.selected_idx.saturating_sub(grid.items_per_col);
                true
            }
            KeyCode::Right => {
                self.selected_idx = (self.selected_idx + grid.items_per_col).min(len - 1);
                true
            }
            KeyCode::Home => {
                self.selected_idx = 0;
                true
            }
            KeyCode::End => {
                self.selected_idx = len - 1;
                true
            }
            KeyCode::PageUp => {
                let page = grid.items_per_col * grid.num_cols;
                self.selected_idx = self.selected_idx.saturating_sub(page);
                self.first_visible_col = self.first_visible_col.saturating_sub(grid.num_cols);
                true
            }
            KeyCode::PageDown => {
                let page = grid.items_per_col * grid.num_cols;
                self.selected_idx = (self.selected_idx + page).min(len - 1);
                self.first_visible_col = self.first_visible_col.saturating_add(grid.num_cols);
                true
            }
            KeyCode::Insert => {
                if let Some(it) = self.items.get_mut(self.selected_idx) {
                    if it.name != ".." {
                        it.selected = !it.selected;
                    }
                }
                if self.selected_idx + 1 < len {
                    self.selected_idx += 1;
                }
                true
            }
            KeyCode::Backspace => {
                if let Some(snap) = &self.git_snapshot {
                    if snap.sub_path.is_empty() {
                        self.git_snapshot = None;
                        self.pending_actions.push(PaneAction::SnapshotExitToNav);
                    } else {
                        self.pending_actions
                            .push(PaneAction::SnapshotEnterDir(String::from("..")));
                    }
                } else {
                    self.pending_actions
                        .push(PaneAction::EnterDir(String::from("..")));
                }
                true
            }
            KeyCode::F(4) if self.git_snapshot.is_some() => {
                if let Some(it) = self.items.get(self.selected_idx) {
                    if it.name == ".." {
                        self.pending_actions
                            .push(PaneAction::SnapshotOpenCommitEditor);
                    } else if !it.is_dir {
                        self.pending_actions
                            .push(PaneAction::SnapshotOpenFile(it.name.clone()));
                    }
                }
                true
            }
            KeyCode::Enter => {
                if let Some(snap) = &self.git_snapshot {
                    if let Some(it) = self.items.get(self.selected_idx) {
                        if it.name == ".." {
                            if snap.sub_path.is_empty() {
                                self.git_snapshot = None;
                                self.pending_actions.push(PaneAction::SnapshotExitToNav);
                            } else {
                                self.pending_actions
                                    .push(PaneAction::SnapshotEnterDir(String::from("..")));
                            }
                        } else if it.is_dir {
                            self.pending_actions
                                .push(PaneAction::SnapshotEnterDir(it.name.clone()));
                        } else {
                            self.pending_actions
                                .push(PaneAction::SnapshotOpenFile(it.name.clone()));
                        }
                    }
                } else if let Some(it) = self.items.get(self.selected_idx) {
                    if it.name == ".git" {
                        self.pending_actions
                            .push(PaneAction::InspectGit(self.dir.clone()));
                    } else if it.is_dir {
                        self.pending_actions
                            .push(PaneAction::EnterDir(it.name.clone()));
                    } else if it.is_exec {
                        self.pending_actions
                            .push(PaneAction::ExecFile(it.name.clone()));
                    } else {
                        self.pending_actions
                            .push(PaneAction::OpenFile(it.name.clone()));
                    }
                }
                true
            }
            _ => false,
        }
    }
}
