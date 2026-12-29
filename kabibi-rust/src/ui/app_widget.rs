//! Composite root `AppWidget` ported directly from Go `kabibi/ui/app/app_widget.go`.
//!
//! Coordinates the bottom-gravity `ShellWidget`, `DualPaneWidget` blue HUD panels
//! (`Ctrl+O` / `Escape`), modal dialogs (`F5`/`F6`/`F7`/`F8`) with Go's exact
//! feathered drop shadow, and the full-screen `Editor` (`F4`).

use crate::editor::{Editor, EditorOutcome};
use crate::git::RepoBadgeInfo;
use crate::ui::dialog::{DialogKind, DialogOutcome, ModalDialog, apply_dialog_shadow};
use crate::ui::dualpane::DualPaneWidget;
use crate::ui::filepane::{PaneAction, PaneEntry};
use crate::ui::shell_widget::{BlockKind, BlockStatus, ShellAction, ShellWidget};
use crate::ui::terminal::{CellBuf, Rect, Terminal};
use crate::ui::widget::{
    Constraints, Event, KeyCode, RenderContext, Size, Widget, ansi_frame,
};

const DEFAULT_PANEL_GAP_ROWS: usize = 6;

/// Asynchronous side effects emitted by `AppWidget` for the thin async runtime loop.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppEffect {
    Exit,
    RunShellLine(String),
    InterruptShell,
    EjectShellBackground,
    RequestCompletion,
    LoadPaneDir { pane: usize, dir: String },
    OpenEditor { path: String },
    InspectGit { dir: String },
    Mkdir { dir: String, name: String },
    Copy { sources: Vec<String>, dest: String },
    Move { sources: Vec<String>, dest: String },
    Delete { targets: Vec<String> },
    SaveEditor,
}

/// Composite root UI coordinator implementing `ui::Widget`.
pub struct AppWidget {
    pub shell: ShellWidget,
    pub panels: DualPaneWidget,
    pub panels_visible: bool,
    pub full_screen_claimed: bool,
    pub dialog: Option<ModalDialog>,
    pub editor: Option<Editor>,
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
            full_screen_claimed: false,
            dialog: None,
            editor: None,
            disable_ai,
            pending_effects: Vec::new(),
            compositor: Terminal::new(1, 1),
        };
        if panels_visible {
            w.set_panels_visible(true);
        }
        w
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

    /// Updates entries in pane `0` (left) or `1` (right).
    pub fn set_pane_entries(&mut self, pane: usize, dir: &str, entries: Vec<PaneEntry>) {
        if pane == 0 {
            self.panels.left.set_entries(dir, entries);
        } else {
            self.panels.right.set_entries(dir, entries);
        }
    }

    /// Applies live `.git` badge counts to any pane currently viewing `dir`.
    pub fn apply_git_badge(&mut self, dir: &str, info: &RepoBadgeInfo) {
        if self.panels.left.dir == dir {
            self.panels.left.apply_git_badge(info);
        }
        if self.panels.right.dir == dir {
            self.panels.right.apply_git_badge(info);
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

    fn open_copy_dialog(&mut self) {
        let sources = self.op_sources();
        if sources.is_empty() {
            return;
        }
        let dest = self.panels.inactive().dir.clone();
        self.dialog = Some(ModalDialog::copy(sources, &dest));
    }

    fn open_move_dialog(&mut self) {
        let sources = self.op_sources();
        if sources.is_empty() {
            return;
        }
        let dest = self.panels.inactive().dir.clone();
        self.dialog = Some(ModalDialog::move_items(sources, &dest));
    }

    fn open_delete_dialog(&mut self) {
        let targets = self.op_sources();
        if targets.is_empty() {
            return;
        }
        self.dialog = Some(ModalDialog::delete(targets));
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
                    } else if !trimmed.is_empty() {
                        if self.panels_visible {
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
                    let next = if name == ".." {
                        parent_path(&cur_dir)
                    } else {
                        crate::file_ops::join_path(&cur_dir, &name)
                    };
                    self.shell.set_cwd(&next);
                    self.pending_effects.push(AppEffect::LoadPaneDir {
                        pane: active_idx,
                        dir: next,
                    });
                }
                PaneAction::OpenFile(name) => {
                    let path = crate::file_ops::join_path(&cur_dir, &name);
                    self.pending_effects.push(AppEffect::OpenEditor { path });
                }
                PaneAction::InspectGit(dir) => {
                    self.set_panels_visible(false);
                    self.pending_effects.push(AppEffect::InspectGit { dir });
                }
            }
        }
    }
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
        if self.editor.is_some() || self.panels_visible || self.full_screen_claimed {
            return Size { w: max_w, h: max_h };
        }
        if let Some(dlg) = &self.dialog {
            let shell_sz = self.shell.measure(c);
            let dlg_sz = dlg.measure(Constraints { max_w, max_h });
            let h = shell_sz.h.max(dlg_sz.h + 3).min(max_h);
            return Size { w: max_w, h };
        }
        self.shell.measure(c)
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        if let Some(ed) = self.editor.as_mut() {
            return ed.render(r, &ctx.for_child(true));
        }

        let w = r.w.max(1) as usize;
        let h = r.h.max(1) as usize;
        let has_dialog = self.dialog.is_some();

        let shell_ansi = self.shell.render(r, &ctx.for_child(!has_dialog));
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
                    .render(panel_rect, &ctx.for_child(!has_dialog));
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
            if let Event::Key(ke) = ev {
                if ke.mods.ctrl && ke.code == KeyCode::Char('s') {
                    self.pending_effects.push(AppEffect::SaveEditor);
                    return true;
                }
            }
            let outcome = ed.handle_ui_event(ev);
            if outcome == EditorOutcome::Close {
                let was_standalone = ed.standalone;
                self.editor = None;
                if was_standalone {
                    self.pending_effects.push(AppEffect::Exit);
                }
            }
            return true;
        }

        // 2. Modal dialog overlay
        if let Some(dlg) = self.dialog.as_mut() {
            dlg.handle_event(ev);
            if let Some(outcome) = dlg.take_outcome() {
                let kind = dlg.kind.clone();
                self.dialog = None;
                match (kind, outcome) {
                    (_, DialogOutcome::Cancel) => {}
                    (DialogKind::Mkdir, DialogOutcome::Submit(name)) if !name.is_empty() => {
                        let dir = self.panels.active().dir.clone();
                        self.pending_effects.push(AppEffect::Mkdir { dir, name });
                    }
                    (DialogKind::Copy { sources }, DialogOutcome::Submit(dest))
                        if !dest.is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Copy { sources, dest });
                    }
                    (DialogKind::Move { sources }, DialogOutcome::Submit(dest))
                        if !dest.is_empty() =>
                    {
                        self.pending_effects.push(AppEffect::Move { sources, dest });
                    }
                    (DialogKind::Delete { targets }, DialogOutcome::Confirm) => {
                        self.pending_effects.push(AppEffect::Delete { targets });
                    }
                    _ => {}
                }
            }
            return true;
        }

        // 3. Global panels toggle (Ctrl+O)
        if let Event::Key(ke) = ev {
            if ke.mods.ctrl && !ke.mods.alt && ke.code == KeyCode::Char('o') {
                self.toggle_panels();
                return true;
            }
        }

        // 4. Dual panels mode
        if self.panels_visible {
            if let Event::Key(ke) = ev {
                let has_input = !self.shell.input.value().is_empty();
                match ke.code {
                    KeyCode::F(4) => {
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
                    KeyCode::Tab
                    | KeyCode::Up
                    | KeyCode::Down
                    | KeyCode::Home
                    | KeyCode::End
                    | KeyCode::PageUp
                    | KeyCode::PageDown
                    | KeyCode::Insert
                        if !has_input =>
                    {
                        let consumed = self.panels.handle_event(ev);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    KeyCode::Left | KeyCode::Right if !has_input => {
                        let consumed = self.panels.handle_event(ev);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    KeyCode::Enter if !has_input => {
                        let consumed = self.panels.handle_event(ev);
                        self.drain_pane_actions();
                        return consumed;
                    }
                    _ if ke.mods.alt && !has_input => {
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
