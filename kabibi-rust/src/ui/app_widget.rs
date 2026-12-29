//! Composite root `AppWidget` ported directly from Go `kabibi/ui/app/app_widget.go`.
//!
//! Coordinates the bottom-gravity `ShellWidget`, `DualPaneWidget` blue HUD panels
//! (`Ctrl+O` / `Escape`), modal dialogs (`F5`/`F6`/`F7`/`F8`) with Go's exact
//! feathered drop shadow, and the full-screen `Editor` (`F4`).

use crate::editor::{Editor, EditorOutcome};
use crate::git::RepoBadgeInfo;
use crate::ui::dialog::{CollisionAction, DialogKind, DialogOutcome, ModalDialog, apply_dialog_shadow};
use crate::ui::dualpane::DualPaneWidget;
use crate::ui::filepane::{PaneAction, PaneEntry};
use crate::ui::git_commit_editor::{CommitEditorOutcome, GitCommitEditor};
use crate::ui::git_navigator::GitNavAction;
use crate::ui::pager::PagerWidget;
use crate::ui::shell_widget::{BlockKind, BlockStatus, ShellAction, ShellWidget};
use crate::ui::terminal::{CellBuf, Rect, Terminal};
use crate::ui::widget::{
    Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame,
};
use crate::ui::wizard::{WizardOutcome, WizardWidget};

const DEFAULT_PANEL_GAP_ROWS: usize = 6;

/// Asynchronous side effects emitted by `AppWidget` for the thin async runtime loop.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppEffect {
    Exit,
    RunShellLine(String),
    InterruptShell,
    EjectShellBackground,
    RequestCompletion,
    LoadPaneDir {
        pane: usize,
        dir: String,
        focus_name: Option<String>,
    },
    RefreshBothPanes,
    OpenEditor { path: String },
    OpenGitNav { pane: usize, dir: String },
    OpenGitSnapshot {
        pane: usize,
        repo_dir: String,
        commit_oid: String,
        commit_summary: String,
        sub_path: String,
    },
    OpenGitFileDiff {
        repo_dir: String,
        commit_oid: String,
        parent_oid: Option<String>,
        file_path: String,
    },
    OpenCommitEditor {
        pane: usize,
        repo_dir: String,
        commit_oid: String,
    },
    SaveCommitEditor,
    SaveAndCloseCommitEditor,
    InspectGit { dir: String },
    Mkdir { dir: String, name: String },
    Copy { sources: Vec<String>, dest: String },
    Move { sources: Vec<String>, dest: String },
    Delete { targets: Vec<String> },
    FindFiles {
        dir: String,
        path_glob: String,
        content_query: String,
        max_results: usize,
    },
    SaveEditor,
    SaveAndCloseEditor,
    CopyToClipboard(String),
    FileOpCollision { action: CollisionAction },
    CancelFileOp,
    WizardCompleted { tag: String, value: String },
    WizardCancelled { tag: String },
}

/// Composite root UI coordinator implementing `ui::Widget`.
pub struct AppWidget {
    pub shell: ShellWidget,
    pub panels: DualPaneWidget,
    pub panels_visible: bool,
    pub restore_panels_after_command: bool,
    pub show_hidden: bool,
    pub full_screen_claimed: bool,
    pub dialog: Option<ModalDialog>,
    pub wizard: Option<WizardWidget>,
    pub pager: Option<PagerWidget>,
    pub editor: Option<Editor>,
    pub commit_editor: Option<GitCommitEditor>,
    pub disable_ai: bool,
    pub pending_effects: Vec<AppEffect>,
    compositor: Terminal,
}

impl AppWidget {
    /// Creates a new `AppWidget` starting in humble-stack mode (or panels-open if requested).
    pub fn new(cwd: &str, disable_ai: bool, panels_visible: bool, prompt_override: Option<&str>) -> Self {
        let mut w = Self {
            shell: ShellWidget::new(cwd, disable_ai, prompt_override),
            panels: DualPaneWidget::new(cwd, cwd),
            panels_visible: false,
            restore_panels_after_command: false,
            show_hidden: true,
            full_screen_claimed: false,
            dialog: None,
            wizard: None,
            pager: None,
            editor: None,
            commit_editor: None,
            disable_ai,
            pending_effects: Vec::new(),
            compositor: Terminal::new(1, 1),
        };
        if panels_visible {
            w.set_panels_visible(true);
        }
        w
    }

    /// Called when an active shell command finishes, restoring panels if they were open before submission.
    pub fn on_shell_command_finished(&mut self) {
        if self.restore_panels_after_command {
            self.restore_panels_after_command = false;
            self.set_panels_visible(true);
        }
    }

    /// Displays an error modal dialog (matches Go `AppWidget.showErrorDialog`).
    pub fn show_error(&mut self, title: impl Into<String>, message: impl Into<String>) {
        self.dialog = Some(ModalDialog::error(title, message));
    }

    /// Toggles the blue file manager panels (`Ctrl+O` / `Escape`).
    pub fn set_panels_visible(&mut self, v: bool) {
        if !v {
            self.panels.left.close_search();
            self.panels.right.close_search();
        }
        self.panels_visible = v;
        self.full_screen_claimed = v;
        self.shell.set_bottom_aligned(v);
    }

    pub fn toggle_panels(&mut self) {
        self.set_panels_visible(!self.panels_visible);
    }

    /// Updates entries in pane `0` (left) or `1` (right), focusing `focus_name` if provided.
    pub fn set_pane_entries_focus(
        &mut self,
        pane: usize,
        dir: &str,
        entries: Vec<PaneEntry>,
        focus_name: Option<&str>,
        stats_done: bool,
    ) {
        if pane == 0 {
            self.panels
                .left
                .set_entries_focus(dir, entries, focus_name, stats_done);
        } else {
            self.panels
                .right
                .set_entries_focus(dir, entries, focus_name, stats_done);
        }
    }

    /// Updates entries in pane `0` (left) or `1` (right).
    pub fn set_pane_entries(&mut self, pane: usize, dir: &str, entries: Vec<PaneEntry>) {
        self.set_pane_entries_focus(pane, dir, entries, None, true);
    }

    /// Applies live `.git` badge counts to any pane currently viewing `dir`.
    pub fn apply_git_badge(&mut self, dir: &str, info: &RepoBadgeInfo) {
        self.apply_git_badge_styled(dir, info, false);
    }

    /// Applies `.git` badge counts with optional `faded` styling for stale-while-revalidate LRU hits.
    pub fn apply_git_badge_styled(&mut self, dir: &str, info: &RepoBadgeInfo, faded: bool) {
        if self.panels.left.dir == dir {
            self.panels.left.apply_git_badge_styled(info, faded);
        }
        if self.panels.right.dir == dir {
            self.panels.right.apply_git_badge_styled(info, faded);
        }
    }

    /// Drains pending asynchronous side effects.
    pub fn drain_effects(&mut self) -> Vec<AppEffect> {
        core::mem::take(&mut self.pending_effects)
    }

    /// Exact port of Go `AppWidget.computePanelHeight(totalW, totalH)`.
    pub fn compute_panel_height(&self, total_w: usize, total_h: usize) -> (usize, usize) {
        let th = if total_h == 0 { 24 } else { total_h };
        let input_h = self
            .shell
            .input
            .measure(Constraints {
                max_w: total_w,
                max_h: th.saturating_sub(1).max(1),
            })
            .h
            .max(1);
        let footer_h = 1usize;
        let mut gap_h = (3 + input_h + 1 + footer_h).max(DEFAULT_PANEL_GAP_ROWS);
        let max_gap = ((th as f64) * 0.40) as usize;
        let max_gap = max_gap.max(3);
        if gap_h > max_gap {
            gap_h = max_gap;
        }
        let mut panel_h = th.saturating_sub(gap_h);
        if panel_h < 3 {
            panel_h = 3;
        }
        if panel_h > th.saturating_sub(2) {
            panel_h = th.saturating_sub(2);
        }
        (panel_h, th.saturating_sub(panel_h))
    }

    fn op_sources(&self) -> Vec<String> {
        let active = self.panels.active();
        let dir = &active.dir;
        let marked = active.marked_names();
        if !marked.is_empty() {
            return marked
                .into_iter()
                .map(|name| crate::file_ops::join_path(dir, &name))
                .collect();
        }
        if let Some(it) = active.selected_item() {
            if it.name != ".." {
                return vec![crate::file_ops::join_path(dir, &it.name)];
            }
        }
        Vec::new()
    }

    fn open_mkdir_dialog(&mut self) {
        self.dialog = Some(ModalDialog::mkdir(""));
    }

    fn open_rename_dialog(&mut self) {
        let active = self.panels.active();
        if self.panels_visible {
            if let Some(it) = active.selected_item() {
                if it.name != ".." {
                    let src = crate::file_ops::join_path(&active.dir, &it.name);
                    self.dialog = Some(ModalDialog::rename(src, &it.name));
                    return;
                }
            }
        }
        self.dialog = Some(ModalDialog::rename_path(&active.dir));
    }

    fn open_copy_dialog(&mut self) {
        let sources = if self.panels_visible {
            self.op_sources()
        } else {
            Vec::new()
        };
        let dest = self.panels.inactive().dir.clone();
        if sources.is_empty() {
            let src = self.panels.active().dir.clone();
            self.dialog = Some(ModalDialog::copy_path(&src, &dest));
        } else {
            self.dialog = Some(ModalDialog::copy(sources, &dest));
        }
    }

    fn open_move_dialog(&mut self) {
        let sources = if self.panels_visible {
            self.op_sources()
        } else {
            Vec::new()
        };
        let dest = self.panels.inactive().dir.clone();
        if sources.is_empty() {
            let src = self.panels.active().dir.clone();
            self.dialog = Some(ModalDialog::move_path(&src, &dest));
        } else {
            self.dialog = Some(ModalDialog::move_items(sources, &dest));
        }
    }

    fn open_delete_dialog(&mut self) {
        let targets = if self.panels_visible {
            self.op_sources()
        } else {
            Vec::new()
        };
        if targets.is_empty() {
            self.dialog = Some(ModalDialog::delete_path(""));
        } else {
            self.dialog = Some(ModalDialog::delete(targets));
        }
    }

    fn open_select_mask_dialog(&mut self, select: bool) {
        self.dialog = Some(ModalDialog::select_mask(select));
    }

    fn open_find_files_dialog(&mut self) {
        self.dialog = Some(ModalDialog::find_files());
    }

    fn open_settings_dialog(&mut self) {
        self.dialog = Some(ModalDialog::settings(
            self.panels_visible,
            self.show_hidden,
            !self.disable_ai,
        ));
    }

    fn insert_into_prompt(&mut self, token: &str) {
        let quoted = shell_quote_token(token);
        let cur = self.shell.input.value();
        let chars: Vec<char> = cur.chars().collect();
        let pos = self.shell.input.cursor_pos().min(chars.len());
        let mut insert = String::new();
        if pos > 0 && !chars[pos - 1].is_whitespace() {
            insert.push(' ');
        }
        insert.push_str(&quoted);
        if pos == chars.len() || !chars[pos].is_whitespace() {
            insert.push(' ');
        }
        let mut out = String::with_capacity(cur.len() + insert.len());
        for &c in &chars[..pos] {
            out.push(c);
        }
        out.push_str(&insert);
        for &c in &chars[pos..] {
            out.push(c);
        }
        self.shell.input.set_value(&out);
    }

    fn open_selected_in_editor(&mut self) {
        let active = self.panels.active();
        if let Some(it) = active.selected_item() {
            if !it.is_dir && it.name != ".." {
                let path = crate::file_ops::join_path(&active.dir, &it.name);
                self.pending_effects.push(AppEffect::OpenEditor { path });
            }
        }
    }

    fn drain_shell_actions(&mut self) {
        for act in self.shell.drain_actions() {
            match act {
                ShellAction::SubmitLine(line) => {
                    let trimmed = line.trim();
                    if trimmed == "exit" || trimmed == "quit" {
                        self.set_panels_visible(false);
                        self.pending_effects.push(AppEffect::Exit);
                    } else if trimmed == "/panels" {
                        self.toggle_panels();
                    } else if trimmed == "/settings" {
                        self.open_settings_dialog();
                    } else if trimmed == "mkdir" {
                        self.open_mkdir_dialog();
                    } else if trimmed == "cp" {
                        self.open_copy_dialog();
                    } else if trimmed == "mv" {
                        self.open_move_dialog();
                    } else if trimmed == "rm" {
                        self.open_delete_dialog();
                    } else if trimmed == "edit" {
                        self.dialog = Some(ModalDialog::edit_path(""));
                    } else if !trimmed.is_empty() {
                        if self.panels_visible {
                            self.restore_panels_after_command = true;
                            self.set_panels_visible(false);
                        }
                        self.pending_effects
                            .push(AppEffect::RunShellLine(trimmed.to_string()));
                    } else {
                        // Empty submit appends an empty prompt line or stays idle.
                        let _ = self
                            .shell
                            .push_block(BlockKind::Command, "", BlockStatus::Success);
                    }
                }
                ShellAction::Interrupt => {
                    self.pending_effects.push(AppEffect::InterruptShell);
                }
                ShellAction::EjectBackground => {
                    self.pending_effects.push(AppEffect::EjectShellBackground);
                }
                ShellAction::RequestCompletion => {
                    self.pending_effects.push(AppEffect::RequestCompletion);
                }
            }
        }
    }

    fn drain_pane_actions(&mut self) {
        let active_idx = self.panels.active_pane;
        let cur_dir = self.panels.active().dir.clone();
        for act in self.panels.drain_active_actions() {
            match act {
                PaneAction::EnterDir(name) => {
                    let (next, focus_name) = if name == ".." {
                        let prev_name = crate::ui::filepane::dir_title_name(&cur_dir);
                        let p = parent_path(&cur_dir);
                        let focus = if p != cur_dir && !prev_name.is_empty() && prev_name != "/" {
                            Some(prev_name)
                        } else {
                            None
                        };
                        (p, focus)
                    } else {
                        (crate::file_ops::join_path(&cur_dir, &name), None)
                    };
                    self.shell.set_cwd(&next);
                    self.pending_effects.push(AppEffect::LoadPaneDir {
                        pane: active_idx,
                        dir: next,
                        focus_name,
                    });
                }
                PaneAction::OpenFile(name) => {
                    let path = crate::file_ops::join_path(&cur_dir, &name);
                    self.pending_effects.push(AppEffect::OpenEditor { path });
                }
                PaneAction::ExecFile(name) => {
                    let cmd = format!("./{}", shell_quote_token(&name));
                    if self.panels_visible {
                        self.restore_panels_after_command = true;
                        self.set_panels_visible(false);
                    }
                    self.pending_effects.push(AppEffect::RunShellLine(cmd));
                }
                PaneAction::InspectGit(dir) => {
                    self.pending_effects.push(AppEffect::OpenGitNav {
                        pane: active_idx,
                        dir,
                    });
                }
                PaneAction::GitNav(nav_act) => match nav_act {
                    GitNavAction::ExitToDir => {
                        self.pending_effects.push(AppEffect::LoadPaneDir {
                            pane: active_idx,
                            dir: cur_dir.clone(),
                            focus_name: Some(String::from(".git")),
                        });
                    }
                    GitNavAction::OpenSnapshot {
                        repo_dir,
                        commit_oid,
                        commit_summary,
                    } => {
                        self.pending_effects.push(AppEffect::OpenGitSnapshot {
                            pane: active_idx,
                            repo_dir,
                            commit_oid,
                            commit_summary,
                            sub_path: String::new(),
                        });
                    }
                    GitNavAction::OpenFileDiff {
                        repo_dir,
                        commit_oid,
                        parent_oid,
                        file_path,
                    } => {
                        self.pending_effects.push(AppEffect::OpenGitFileDiff {
                            repo_dir,
                            commit_oid,
                            parent_oid,
                            file_path,
                        });
                    }
                    GitNavAction::OpenCommitEditor {
                        repo_dir,
                        commit_oid,
                    } => {
                        self.pending_effects.push(AppEffect::OpenCommitEditor {
                            pane: active_idx,
                            repo_dir,
                            commit_oid,
                        });
                    }
                },
                PaneAction::SnapshotEnterDir(name) => {
                    if let Some(snap) = self.panels.active().git_snapshot.clone() {
                        let next_sub = if name == ".." {
                            match snap.sub_path.rfind('/') {
                                Some(pos) => snap.sub_path[..pos].to_string(),
                                None => String::new(),
                            }
                        } else if snap.sub_path.is_empty() {
                            name
                        } else {
                            format!("{}/{}", snap.sub_path, name)
                        };
                        self.pending_effects.push(AppEffect::OpenGitSnapshot {
                            pane: active_idx,
                            repo_dir: snap.repo_dir,
                            commit_oid: snap.commit_oid,
                            commit_summary: snap.commit_summary,
                            sub_path: next_sub,
                        });
                    }
                }
                PaneAction::SnapshotOpenFile(name) => {
                    if let Some(snap) = self.panels.active().git_snapshot.clone() {
                        let file_path = if snap.sub_path.is_empty() {
                            name
                        } else {
                            format!("{}/{}", snap.sub_path, name)
                        };
                        self.pending_effects.push(AppEffect::OpenGitFileDiff {
                            repo_dir: snap.repo_dir,
                            commit_oid: snap.commit_oid,
                            parent_oid: snap.parent_oid,
                            file_path,
                        });
                    }
                }
                PaneAction::SnapshotExitToNav => {}
                PaneAction::SnapshotOpenCommitEditor => {
                    if let Some(snap) = self.panels.active().git_snapshot.clone() {
                        self.pending_effects.push(AppEffect::OpenCommitEditor {
                            pane: active_idx,
                            repo_dir: snap.repo_dir,
                            commit_oid: snap.commit_oid,
                        });
                    }
                }
            }
        }
    }
}

fn shell_quote_token(s: &str) -> String {
    if !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'\\' | b'.' | b'-' | b'_' | b':'))
    {
        return s.to_string();
    }
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn parent_path(path: &str) -> String {
    let trimmed = path.trim_end_matches(['/', '\\']);
    match trimmed.rfind(['/', '\\']) {
        Some(0) => String::from("/"),
        Some(pos) => {
            if pos == 2 && trimmed.as_bytes().get(1) == Some(&b':') {
                format!("{}\\", &trimmed[..2])
            } else {
                trimmed[..pos].to_string()
            }
        }
        None => trimmed.to_string(),
    }
}

impl Widget for AppWidget {
    fn measure(&self, c: Constraints) -> Size {
        let max_w = if c.max_w > 0 { c.max_w } else { 80 };
        let max_h = if c.max_h > 0 { c.max_h } else { 24 };
        if self.editor.is_some()
            || self.commit_editor.is_some()
            || self.pager.is_some()
            || self.panels_visible
            || self.full_screen_claimed
        {
            return Size { w: max_w, h: max_h };
        }
        if let Some(dlg) = &self.dialog {
            let shell_sz = self.shell.measure(c);
            let dlg_sz = dlg.measure(Constraints { max_w, max_h });
            let h = shell_sz.h.max(dlg_sz.h + 3).min(max_h);
            return Size { w: max_w, h };
        }
        if let Some(wiz) = &self.wizard {
            let shell_sz = self.shell.measure(c);
            let wiz_sz = wiz.box_size(max_w, max_h);
            let h = shell_sz.h.max(wiz_sz.h + 3).min(max_h);
            return Size { w: max_w, h };
        }
        self.shell.measure(c)
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        if let Some(ed) = self.editor.as_mut() {
            return ed.render(r, &ctx.for_child(true));
        }
        if let Some(ce) = self.commit_editor.as_mut() {
            return ce.render(r, &ctx.for_child(true));
        }
        if let Some(pg) = self.pager.as_mut() {
            return pg.render(r, &ctx.for_child(true));
        }

        let w = r.w.max(1) as usize;
        let h = r.h.max(1) as usize;
        let has_overlay = self.dialog.is_some() || self.wizard.is_some();

        let shell_ansi = self.shell.render(r, &ctx.for_child(!has_overlay));
        let (shell_frame, mut cursor, shell_h) =
            self.compositor.render_ansi_for_composition(&shell_ansi, w, h);

        let mut shell_buf = CellBuf::new(w, shell_h);
        if shell_h > 0 {
            let n = shell_h * w;
            shell_buf.cells_mut()[..n].clone_from_slice(&shell_frame.cells()[..n]);
        }

        let mut dlg_size = Size::default();
        if let Some(dlg) = &self.dialog {
            if shell_buf.width > 0 && shell_buf.height > 0 {
                dlg_size = dlg.measure(Constraints {
                    max_w: shell_buf.width,
                    max_h: h,
                });
                let needed_h = h.min(dlg_size.h + 3);
                if !self.panels_visible && shell_buf.height < needed_h {
                    let mut expanded = CellBuf::new(shell_buf.width, needed_h);
                    expanded.blit(&shell_buf, 0, 0);
                    shell_buf = expanded;
                }
            }
        }
        if let Some(wiz) = &self.wizard {
            if shell_buf.width > 0 && shell_buf.height > 0 {
                let wiz_sz = wiz.box_size(shell_buf.width, h);
                let needed_h = h.min(wiz_sz.h + 3);
                if !self.panels_visible && shell_buf.height < needed_h {
                    let mut expanded = CellBuf::new(shell_buf.width, needed_h);
                    expanded.blit(&shell_buf, 0, 0);
                    shell_buf = expanded;
                }
            }
        }

        if self.panels_visible && w > 0 && h > 0 {
            let (panel_h, _) = self.compute_panel_height(w, h);
            if panel_h > 0 && panel_h <= shell_buf.height {
                let panel_rect = Rect {
                    x: 0,
                    y: 0,
                    w: w as i32,
                    h: panel_h as i32,
                };
                let panel_ansi = self
                    .panels
                    .render(panel_rect, &ctx.for_child(!has_overlay));
                ctx.composite_ansi(&mut shell_buf, &mut self.compositor, panel_rect, &panel_ansi);
            }
        }

        if let Some(dlg) = self.dialog.as_mut() {
            if shell_buf.width > 0 && shell_buf.height > 0 {
                let dx = shell_buf.width.saturating_sub(dlg_size.w) / 2;
                let mut dy = shell_buf.height.saturating_sub(dlg_size.h) / 2;
                if shell_buf.height >= dlg_size.h + 2 && dy + dlg_size.h + 2 > shell_buf.height {
                    dy = shell_buf.height - dlg_size.h - 2;
                }
                let dlg_rect = Rect {
                    x: dx as i32,
                    y: dy as i32,
                    w: dlg_size.w as i32,
                    h: dlg_size.h as i32,
                };
                apply_dialog_shadow(&mut shell_buf, dlg_rect, ctx.theme);
                let dlg_ansi = dlg.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: dlg_size.w as i32,
                        h: dlg_size.h as i32,
                    },
                    &ctx.for_child(true),
                );
                cursor = ctx.composite_ansi(&mut shell_buf, &mut self.compositor, dlg_rect, &dlg_ansi);
            }
        }

        if let Some(wiz) = self.wizard.as_mut() {
            if shell_buf.width > 0 && shell_buf.height > 0 {
                let sw = shell_buf.width;
                let sh = shell_buf.height;
                cursor = wiz.render_overlay(&mut shell_buf, &mut self.compositor, ctx, sw, sh);
            }
        }

        ansi_frame(&shell_buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        // Global quit: Ctrl+Q
        if let Event::Key(ke) = ev {
            if ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char('q') {
                self.pending_effects.push(AppEffect::Exit);
                return true;
            }
        }

        // 1. Full-screen Editor overlay
        if let Some(ed) = self.editor.as_mut() {
            let outcome = if let Event::Mouse(me) = ev {
                match me.button {
                    crate::ui::widget::MouseButton::WheelUp => {
                        ed.handle_ui_event(&Event::Key(crate::ui::widget::KeyEvent::special(KeyCode::Up)))
                    }
                    crate::ui::widget::MouseButton::WheelDown => {
                        ed.handle_ui_event(&Event::Key(crate::ui::widget::KeyEvent::special(KeyCode::Down)))
                    }
                    _ => EditorOutcome::Continue,
                }
            } else {
                ed.handle_ui_event(ev)
            };
            if let Some(clip) = ed.take_pending_clipboard_write() {
                self.pending_effects.push(AppEffect::CopyToClipboard(clip));
            }
            match outcome {
                EditorOutcome::Continue => {}
                EditorOutcome::Save => {
                    self.pending_effects.push(AppEffect::SaveEditor);
                }
                EditorOutcome::SaveAndClose => {
                    self.pending_effects.push(AppEffect::SaveAndCloseEditor);
                }
                EditorOutcome::Close => {
                    let was_standalone = ed.standalone;
                    self.editor = None;
                    if was_standalone {
                        self.pending_effects.push(AppEffect::Exit);
                    }
                }
            }
            return true;
        }

        // 1b. Full-screen Git Commit Editor overlay
        if let Some(ce) = self.commit_editor.as_mut() {
            match ce.handle_ui_event(ev) {
                CommitEditorOutcome::Continue => {}
                CommitEditorOutcome::Close => {
                    self.commit_editor = None;
                }
                CommitEditorOutcome::SaveRewrite => {
                    self.pending_effects.push(AppEffect::SaveCommitEditor);
                }
                CommitEditorOutcome::SaveAndClose => {
                    self.pending_effects.push(AppEffect::SaveAndCloseCommitEditor);
                }
                CommitEditorOutcome::OpenFileDiff {
                    repo_dir,
                    commit_oid,
                    parent_oid,
                    file_path,
                } => {
                    self.pending_effects.push(AppEffect::OpenGitFileDiff {
                        repo_dir,
                        commit_oid,
                        parent_oid,
                        file_path,
                    });
                }
            }
            return true;
        }

        // 1c. Full-screen `--More--` pager overlay
        if let Some(pg) = self.pager.as_mut() {
            pg.handle_event(ev);
            if pg.closed {
                self.pager = None;
            }
            return true;
        }

        // 1d. Wizard onboarding overlay
        if let Some(wiz) = self.wizard.as_mut() {
            wiz.handle_event(ev);
            if let Some(outcome) = wiz.take_outcome() {
                let tag = wiz.tag.clone();
                self.wizard = None;
                match outcome {
                    WizardOutcome::Submitted(value) => {
                        self.pending_effects
                            .push(AppEffect::WizardCompleted { tag, value });
                    }
                    WizardOutcome::Cancelled => {
                        self.pending_effects
                            .push(AppEffect::WizardCancelled { tag });
                    }
                }
            }
            return true;
        }

        // 2. Modal dialog overlay
        if let Some(dlg) = self.dialog.as_mut() {
            dlg.handle_event(ev);
            if let Some(outcome) = dlg.take_outcome() {
                let kind = dlg.kind.clone();
                if matches!(kind, DialogKind::Progress { .. }) {
                    match outcome {
                        DialogOutcome::CollisionChoice(action) => {
                            if matches!(action, CollisionAction::Cancel) {
                                self.dialog = None;
                            }
                            self.pending_effects
                                .push(AppEffect::FileOpCollision { action });
                        }
                        DialogOutcome::Cancel => {
                            self.dialog = None;
                            self.pending_effects.push(AppEffect::CancelFileOp);
                        }
                        _ => {}
                    }
                    return true;
                }
                self.dialog = None;
                let active_dir = self.panels.active().dir.clone();
                match (kind, outcome) {
                    (_, DialogOutcome::Cancel) => {}
                    (DialogKind::Mkdir, DialogOutcome::Submit(name)) if !name.is_empty() => {
                        self.pending_effects.push(AppEffect::Mkdir {
                            dir: active_dir,
                            name,
                        });
                    }
                    (DialogKind::SelectMask { select }, DialogOutcome::Submit(pattern))
                        if !pattern.is_empty() =>
                    {
                        self.panels.active_mut().select_by_glob(&pattern, select);
                    }
                    (DialogKind::Rename { source }, DialogOutcome::Submit(new_name))
                        if !new_name.is_empty() =>
                    {
                        let dest = if new_name.contains('/') || new_name.contains('\\') {
                            new_name
                        } else {
                            crate::file_ops::join_path(&active_dir, &new_name)
                        };
                        self.pending_effects.push(AppEffect::Move {
                            sources: vec![source],
                            dest,
                        });
                    }
                    (DialogKind::RenamePath, DialogOutcome::SubmitFields(fields))
                        if fields.len() >= 2 && !fields[0].is_empty() && !fields[1].is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Move {
                            sources: vec![fields[0].clone()],
                            dest: fields[1].clone(),
                        });
                    }
                    (DialogKind::Copy { sources }, DialogOutcome::Submit(dest))
                        if !dest.is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Copy { sources, dest });
                    }
                    (DialogKind::CopyPath, DialogOutcome::SubmitFields(fields))
                        if fields.len() >= 2 && !fields[0].is_empty() && !fields[1].is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Copy {
                            sources: vec![fields[0].clone()],
                            dest: fields[1].clone(),
                        });
                    }
                    (DialogKind::Move { sources }, DialogOutcome::Submit(dest))
                        if !dest.is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Move { sources, dest });
                    }
                    (DialogKind::MovePath, DialogOutcome::SubmitFields(fields))
                        if fields.len() >= 2 && !fields[0].is_empty() && !fields[1].is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Move {
                            sources: vec![fields[0].clone()],
                            dest: fields[1].clone(),
                        });
                    }
                    (DialogKind::DeletePath, DialogOutcome::Submit(path)) if !path.is_empty() => {
                        let resolved = if path.starts_with('/')
                            || (path.len() >= 2 && path.as_bytes()[1] == b':')
                        {
                            path
                        } else {
                            crate::file_ops::join_path(&active_dir, &path)
                        };
                        self.dialog = Some(ModalDialog::delete(vec![resolved]));
                    }
                    (DialogKind::Delete { targets }, DialogOutcome::Confirm) => {
                        self.pending_effects.push(AppEffect::Delete { targets });
                    }
                    (DialogKind::EditPath, DialogOutcome::Submit(path)) if !path.is_empty() => {
                        let resolved = if path.starts_with('/')
                            || (path.len() >= 2 && path.as_bytes()[1] == b':')
                        {
                            path
                        } else {
                            crate::file_ops::join_path(&active_dir, &path)
                        };
                        self.pending_effects
                            .push(AppEffect::OpenEditor { path: resolved });
                    }
                    (DialogKind::FindFiles, DialogOutcome::SubmitFields(fields)) => {
                        let path_glob = fields
                            .first()
                            .filter(|s| !s.is_empty())
                            .cloned()
                            .unwrap_or_else(|| String::from("*"));
                        let content_query = fields.get(1).cloned().unwrap_or_default();
                        let max_results = fields
                            .get(2)
                            .and_then(|s| s.parse::<usize>().ok())
                            .unwrap_or(200)
                            .clamp(1, 5000);
                        if self.panels_visible {
                            self.restore_panels_after_command = true;
                            self.set_panels_visible(false);
                        }
                        self.pending_effects.push(AppEffect::FindFiles {
                            dir: active_dir,
                            path_glob,
                            content_query,
                            max_results,
                        });
                    }
                    (
                        DialogKind::Settings,
                        DialogOutcome::SubmitSettings {
                            show_panels,
                            show_hidden,
                            enable_ai,
                        },
                    ) => {
                        self.set_panels_visible(show_panels);
                        self.show_hidden = show_hidden;
                        self.panels.left.show_hidden = show_hidden;
                        self.panels.right.show_hidden = show_hidden;
                        self.disable_ai = !enable_ai;
                        self.shell.disable_ai = !enable_ai;
                        self.pending_effects.push(AppEffect::RefreshBothPanes);
                    }
                    _ => {}
                }
            }
            return true;
        }

        // 3. Global shortcuts (Ctrl+O panels toggle, Ctrl+F / Alt+F7 Find Files, Ctrl+[/] insert pane dir, Ctrl+D exit on empty)
        if let Event::Key(ke) = ev {
            if ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char('o') {
                self.toggle_panels();
                return true;
            }
            if (self.panels_visible && ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char('f'))
                || ((ke.mods.alt || ke.mods.ctrl) && ke.code == KeyCode::F(7))
            {
                self.open_find_files_dialog();
                return true;
            }
            if ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char('[') {
                let d = self.panels.left.dir.clone();
                self.insert_into_prompt(&d);
                return true;
            }
            if ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char(']') {
                let d = self.panels.right.dir.clone();
                self.insert_into_prompt(&d);
                return true;
            }
            if ke.mods.ctrl
                && !ke.mods.alt
                && ke.code == KeyCode::Char('d')
                && self.shell.input.value().is_empty()
                && !self.shell.running
            {
                self.pending_effects.push(AppEffect::Exit);
                return true;
            }
        }

        // 4. Dual panels mode
        if self.panels_visible {
            if let Event::Key(ke) = ev {
                let has_input = !self.shell.input.value().is_empty();
                let searching = self.panels.active().searching;

                // Ctrl+Enter / Ctrl+Shift+Enter: insert selected filename or full path into prompt
                if ke.mods.ctrl && ke.code == KeyCode::Enter {
                    if let Some(it) = self.panels.active().selected_item() {
                        if it.name != ".." {
                            let tok = if ke.mods.shift {
                                crate::file_ops::join_path(&self.panels.active().dir, &it.name)
                            } else {
                                it.name.clone()
                            };
                            self.insert_into_prompt(&tok);
                            return true;
                        }
                    }
                }

                // While active pane is in GitNavMode, route all keys directly to the navigator.
                if self.panels.active().git_nav.is_some()
                    && self.panels.active().git_snapshot.is_none()
                    && !has_input
                {
                    let consumed = self.panels.handle_event(ev);
                    self.drain_pane_actions();
                    return consumed;
                }

                // While pane instant-search is active, route typing/cursor keys directly to the pane.
                if searching && !has_input {
                    let consumed = self.panels.handle_event(ev);
                    self.drain_pane_actions();
                    return consumed;
                }

                match ke.code {
                    KeyCode::F(2) => {
                        self.open_rename_dialog();
                        return true;
                    }
                    KeyCode::F(4) => {
                        if self.panels.active().git_snapshot.is_some() {
                            let consumed = self.panels.handle_event(ev);
                            self.drain_pane_actions();
                            return consumed;
                        }
                        self.open_selected_in_editor();
                        return true;
                    }
                    KeyCode::F(5) => {
                        self.open_copy_dialog();
                        return true;
                    }
                    KeyCode::F(6) => {
                        self.open_move_dialog();
                        return true;
                    }
                    KeyCode::F(7) => {
                        self.open_mkdir_dialog();
                        return true;
                    }
                    KeyCode::F(8) => {
                        self.open_delete_dialog();
                        return true;
                    }
                    KeyCode::Delete if !has_input => {
                        self.open_delete_dialog();
                        return true;
                    }
                    KeyCode::Char('+') if !has_input && !ke.mods.ctrl && !ke.mods.alt => {
                        self.open_select_mask_dialog(true);
                        return true;
                    }
                    KeyCode::Char('-') if !has_input && !ke.mods.ctrl && !ke.mods.alt => {
                        self.open_select_mask_dialog(false);
                        return true;
                    }
                    KeyCode::Esc => {
                        if has_input {
                            self.shell.input.reset();
                        } else if self.panels.active().searching {
                            self.panels.active_mut().close_search();
                        } else {
                            self.set_panels_visible(false);
                        }
                        return true;
                    }
                    KeyCode::Tab if !has_input => {
                        let consumed = self.panels.handle_event(ev);
                        let new_dir = self.panels.active().dir.clone();
                        self.shell.set_cwd(&new_dir);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    KeyCode::Up
                    | KeyCode::Down
                    | KeyCode::Left
                    | KeyCode::Right
                    | KeyCode::Home
                    | KeyCode::End
                    | KeyCode::PageUp
                    | KeyCode::PageDown
                    | KeyCode::Insert
                    | KeyCode::Backspace
                    | KeyCode::Enter
                        if !has_input =>
                    {
                        let consumed = self.panels.handle_event(ev);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    KeyCode::Char(c)
                        if !has_input
                            && !ke.mods.ctrl
                            && (ke.mods.alt
                                || crate::ui::filepane::normalize_option_glyph(c).is_some()) =>
                    {
                        let consumed = self.panels.handle_event(ev);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    _ => {}
                }
            }
        } else if let Event::Key(ke) = ev {
            if ke.code == KeyCode::Esc {
                if !self.shell.input.value().is_empty() {
                    self.shell.input.reset();
                } else {
                    self.set_panels_visible(true);
                }
                return true;
            }
        }

        // 5. Shell prompt input
        let consumed = self.shell.handle_event(ev);
        self.drain_shell_actions();
        consumed
    }
}
