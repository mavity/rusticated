//! Modal dialog shell, standard file-operation dialogs (`Mkdir`, `Copy`, `Move`,
//! `Delete`, `Confirm`, `Error`, `Progress`), and Go's exact feathered drop-shadow
//! compositor, ported from Go `kabibi/ui/dialog/dialog.go` and `kabibi/ui/app/app_widget.go`.

use crate::ui::terminal::{
    CHAR_BOLD, CHAR_RESET_BACKGROUND_DEFAULT, CHAR_RESET_FOREGROUND_DEFAULT, Cell, CellBuf, Color,
    CursorPos, Rect, Style, Terminal, char_display_width, str_display_width,
};
use crate::ui::widget::{
    Constraints, Event, KeyCode, RenderContext, Size, Theme, Widget, ansi_frame,
};
use crate::ui::widgets::{
    Button, ButtonRow, Checkbox, Label, ProgressBar, TextBlock, TextInput, truncate_end,
};

pub const COLOR_DLG_BG: Color = Color(0x2D3642);
pub const COLOR_DLG_BORDER: Color = Color(0xFFD700);
pub const COLOR_DLG_TEXT: Color = Color(0xE5E5E5);
pub const COLOR_DLG_MUTED: Color = Color(0x9AA6B8);
pub const COLOR_BTN_BG: Color = Color(0xFFD700);
pub const COLOR_BTN_FG: Color = Color(0x1A1F26);
pub const COLOR_BTN_ALT_BG: Color = Color(0x3D4856);
pub const COLOR_BTN_ALT_FG: Color = Color(0xE5E5E5);
pub const COLOR_WARN_TEXT: Color = Color(0xFF6B6B);

#[inline]
fn make_style(fg: Color, bg: Color, bold: bool) -> Style {
    Style::new(fg, bg, if bold { CHAR_BOLD } else { 0 })
}

#[inline]
fn make_cell(ch: char, fg: Color, bg: Color, bold: bool) -> Cell {
    Cell {
        grapheme: ch.to_string(),
        style: make_style(fg, bg, bold),
    }
}

/// Computes Go's `stableDialogWidth(availW, minWidth, maxWidth)`.
pub fn stable_dialog_width(avail_w: usize, min_width: usize, max_width: usize) -> usize {
    let aw = if avail_w == 0 { 80 } else { avail_w };
    let mut target = (aw * 3) / 4;
    if target < min_width {
        target = min_width;
    }
    if max_width > 0 && target > max_width {
        target = max_width;
    }
    if target > aw {
        target = aw;
    }
    target.max(1)
}

fn dialog_inner_span(width: usize) -> (usize, usize) {
    if width >= 6 {
        (2, width - 4)
    } else if width >= 3 {
        (1, width - 2)
    } else {
        (0, width.max(1))
    }
}

fn draw_text(buf: &mut CellBuf, x: usize, y: usize, text: &str, max_width: usize, style: Style) {
    if y >= buf.height || max_width == 0 {
        return;
    }
    let mut col = x;
    for ch in text.chars() {
        let w = char_display_width(ch);
        if w == 0 {
            continue;
        }
        if col + w > x + max_width || col + w > buf.width {
            return;
        }
        buf.set(
            col as i32,
            y as i32,
            Cell {
                grapheme: ch.to_string(),
                style,
            },
        );
        if w == 2 {
            buf.set(
                (col + 1) as i32,
                y as i32,
                Cell {
                    grapheme: String::new(),
                    style,
                },
            );
        }
        col += w;
    }
}

fn draw_dialog_border(buf: &mut CellBuf, width: usize, height: usize, title: &str) {
    let border = make_style(COLOR_DLG_BORDER, COLOR_DLG_BG, false);
    for x in 1..(width - 1) {
        buf.set(
            x as i32,
            0,
            Cell {
                grapheme: String::from("─"),
                style: border,
            },
        );
        buf.set(
            x as i32,
            (height - 1) as i32,
            Cell {
                grapheme: String::from("─"),
                style: border,
            },
        );
    }
    for y in 1..(height - 1) {
        buf.set(
            0,
            y as i32,
            Cell {
                grapheme: String::from("│"),
                style: border,
            },
        );
        buf.set(
            (width - 1) as i32,
            y as i32,
            Cell {
                grapheme: String::from("│"),
                style: border,
            },
        );
    }
    buf.set(
        0,
        0,
        Cell {
            grapheme: String::from("╭"),
            style: border,
        },
    );
    buf.set(
        (width - 1) as i32,
        0,
        Cell {
            grapheme: String::from("╮"),
            style: border,
        },
    );
    buf.set(
        0,
        (height - 1) as i32,
        Cell {
            grapheme: String::from("╰"),
            style: border,
        },
    );
    buf.set(
        (width - 1) as i32,
        (height - 1) as i32,
        Cell {
            grapheme: String::from("╯"),
            style: border,
        },
    );
    if title.is_empty() || width <= 4 {
        return;
    }
    let mut title_text = format!(" {title} ");
    let mut title_w = str_display_width(&title_text);
    if title_w > width - 4 {
        title_text = truncate_end(&title_text, width - 4);
        title_w = str_display_width(&title_text);
    }
    let start = ((width - title_w) / 2).max(1);
    draw_text(
        buf,
        start,
        0,
        &title_text,
        title_w.min(width - start - 1),
        make_style(COLOR_BTN_FG, COLOR_DLG_BORDER, true),
    );
}

/// User decision on a file copy/move collision prompt.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CollisionAction {
    Skip,
    Overwrite,
    SkipAll,
    OverwriteAll,
    Cancel,
}

/// Outcome returned when a dialog is submitted or cancelled.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DialogOutcome {
    Submit(String),
    SubmitFields(Vec<String>),
    SubmitSettings {
        show_panels: bool,
        show_hidden: bool,
        enable_ai: bool,
    },
    CollisionChoice(CollisionAction),
    Confirm,
    Cancel,
}

/// Kind of modal dialog active in `AppWidget`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DialogKind {
    Mkdir,
    SelectMask { select: bool },
    Rename { source: String },
    RenamePath,
    Copy { sources: Vec<String> },
    CopyPath,
    Move { sources: Vec<String> },
    MovePath,
    DeletePath,
    Delete { targets: Vec<String> },
    EditPath,
    FindFiles,
    Settings,
    Error,
    Progress { title: String, collision: Option<String> },
}

/// Concrete modal dialog widget implementing Go's `dialogShell` layout, padding,
/// focus cycling, hotkey activation, and rendering.
pub struct ModalDialog {
    pub kind: DialogKind,
    pub title: String,
    pub min_width: usize,
    pub max_width: usize,
    pub prompt: Label,
    pub body: Option<TextBlock>,
    pub input: Option<TextInput>,
    pub extra_inputs: Vec<(Label, TextInput)>,
    pub checkboxes: Vec<Checkbox>,
    pub progress: Option<ProgressBar>,
    pub buttons: ButtonRow,
    /// Focus slot index across: `[input?]`, `extra_inputs[..]`, `checkboxes[..]`, `buttons`.
    pub focus_index: usize,
    pub outcome: Option<DialogOutcome>,
    compositor: Terminal,
}

impl ModalDialog {
    fn base(
        kind: DialogKind,
        title: impl Into<String>,
        min_width: usize,
        max_width: usize,
        prompt_text: impl Into<String>,
        buttons: ButtonRow,
    ) -> Self {
        let mut prompt = Label::new(prompt_text);
        prompt.style = make_style(COLOR_DLG_TEXT, COLOR_DLG_BG, false);
        Self {
            kind,
            title: title.into(),
            min_width,
            max_width,
            prompt,
            body: None,
            input: None,
            extra_inputs: Vec::new(),
            checkboxes: Vec::new(),
            progress: None,
            buttons,
            focus_index: 0,
            outcome: None,
            compositor: Terminal::new(1, 1),
        }
    }

    fn labeled_input(label_text: impl Into<String>, initial: &str) -> (Label, TextInput) {
        let mut lbl = Label::new(label_text);
        lbl.style = make_style(COLOR_DLG_TEXT, COLOR_DLG_BG, false);
        let inp = TextInput::new_dialog_input(initial, !initial.is_empty());
        (lbl, inp)
    }

    /// Creates `Make Directory` dialog matching `kabibi/ui/dialog/dialog.go::NewMkdirDialog`
    /// and `kabibi/ui/app/snapshot/blue_panels_mkdir_dialog_w80h24.snap`.
    pub fn mkdir(initial: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("create", "Create", Some('c')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::Mkdir,
            "Make Directory",
            36,
            60,
            "Create directory:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(initial, !initial.is_empty()));
        d
    }

    /// Creates `Select` / `Deselect` glob mask dialog (`+` / `-` keys).
    pub fn select_mask(select: bool) -> Self {
        let (title, prompt, btn_id, btn_label, hotkey) = if select {
            ("Select", "Select files matching glob:", "select", "Select", Some('s'))
        } else {
            (
                "Deselect",
                "Deselect files matching glob:",
                "deselect",
                "Deselect",
                Some('d'),
            )
        };
        let buttons = ButtonRow::new(vec![
            Button::new(btn_id, btn_label, hotkey),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::SelectMask { select },
            title,
            36,
            60,
            prompt,
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input("*", true));
        d
    }

    /// Creates `Rename` dialog for a single selected item (`F2`).
    pub fn rename(source: String, current_name: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("rename", "Rename", Some('r')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::Rename { source },
            "Rename",
            44,
            68,
            format!("Rename {current_name} to:"),
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(current_name, !current_name.is_empty()));
        d
    }

    /// Creates two-field `Rename` dialog when no item is selected.
    pub fn rename_path(initial_src: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("rename", "Rename", Some('r')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::RenamePath,
            "Rename",
            48,
            72,
            "Source path:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(initial_src, !initial_src.is_empty()));
        d.extra_inputs
            .push(Self::labeled_input("New path:", initial_src));
        d
    }

    pub fn copy(sources: Vec<String>, dest: &str) -> Self {
        let prompt_str = if sources.len() == 1 {
            format!("Copy {} to:", sources[0])
        } else {
            format!("Copy {} items to:", sources.len())
        };
        let buttons = ButtonRow::new(vec![
            Button::new("ok", "Copy", Some('c')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::Copy { sources },
            "Copy",
            48,
            72,
            prompt_str,
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(dest, !dest.is_empty()));
        d
    }

    /// Two-field `Copy` dialog (`Source` + `Destination`) when no item is selected or panels hidden.
    pub fn copy_path(src: &str, dest: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("ok", "Copy", Some('c')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::CopyPath,
            "Copy",
            48,
            72,
            "Source path:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(src, !src.is_empty()));
        d.extra_inputs
            .push(Self::labeled_input("Destination path:", dest));
        d
    }

    pub fn move_items(sources: Vec<String>, dest: &str) -> Self {
        let prompt_str = if sources.len() == 1 {
            format!("Move / Rename {} to:", sources[0])
        } else {
            format!("Move {} items to:", sources.len())
        };
        let buttons = ButtonRow::new(vec![
            Button::new("ok", "Move", Some('m')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::Move { sources },
            "Move / Rename",
            48,
            72,
            prompt_str,
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(dest, !dest.is_empty()));
        d
    }

    /// Two-field `Move / Rename` dialog when no item is selected or panels hidden.
    pub fn move_path(src: &str, dest: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("ok", "Move", Some('m')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::MovePath,
            "Move / Rename",
            48,
            72,
            "Source path:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(src, !src.is_empty()));
        d.extra_inputs
            .push(Self::labeled_input("Destination path:", dest));
        d
    }

    /// `Delete` path prompt when no item is selected or panels hidden.
    pub fn delete_path(initial: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("continue", "Continue", Some('c')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::DeletePath,
            "Delete",
            44,
            68,
            "Path to delete:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(initial, !initial.is_empty()));
        d
    }

    pub fn delete(targets: Vec<String>) -> Self {
        let prompt_str = if targets.len() == 1 {
            format!("Delete {}?", targets[0])
        } else {
            format!("Delete {} selected items?", targets.len())
        };
        let mut buttons = ButtonRow::new(vec![
            Button::new("delete", "Delete", Some('d')),
            Button::new("cancel", "Cancel", Some('c')),
        ]);
        buttons.index = 1; // Default focus on Cancel (matches Go `dialog.go:1164-1215`)
        Self::base(
            DialogKind::Delete { targets },
            "Delete",
            36,
            60,
            prompt_str,
            buttons,
        )
    }

    /// `Edit File` path prompt (for `edit` with no args).
    pub fn edit_path(initial: &str) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("open", "Open", Some('o')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::EditPath,
            "Edit File",
            44,
            68,
            "File path:",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input(initial, !initial.is_empty()));
        d
    }

    /// `Find Files` 3-field dialog (`Ctrl+F` / `Alt+F7`).
    pub fn find_files() -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("search", "Search", Some('s')),
            Button::new("cancel", "Cancel", None),
        ]);
        let mut d = Self::base(
            DialogKind::FindFiles,
            "Find Files",
            52,
            76,
            "Path pattern (glob, empty = *):",
            buttons,
        );
        d.input = Some(TextInput::new_dialog_input("*", true));
        d.extra_inputs
            .push(Self::labeled_input("Content contains (optional):", ""));
        d.extra_inputs
            .push(Self::labeled_input("Max results:", "200"));
        d
    }

    /// `Settings` checkbox dialog (`/settings`).
    pub fn settings(show_panels: bool, show_hidden: bool, enable_ai: bool) -> Self {
        let buttons = ButtonRow::new(vec![
            Button::new("ok", "OK", Some('o')),
            Button::new("cancel", "Cancel", Some('c')),
        ]);
        let mut d = Self::base(
            DialogKind::Settings,
            "Settings",
            46,
            66,
            "Panel & Display settings:",
            buttons,
        );
        let mut cb_panels = Checkbox::new("Show panels (p)", show_panels);
        cb_panels.hotkey = Some('p');
        let mut cb_hidden = Checkbox::new("Show hidden files (h)", show_hidden);
        cb_hidden.hotkey = Some('h');
        let mut cb_ai = Checkbox::new("Enable AI assistant (a)", enable_ai);
        cb_ai.hotkey = Some('a');
        d.checkboxes = vec![cb_panels, cb_hidden, cb_ai];
        d
    }

    pub fn error(title: impl Into<String>, message: impl Into<String>) -> Self {
        let buttons = ButtonRow::new(vec![Button::new("ok", "OK", Some('o'))]);
        let mut d = Self::base(DialogKind::Error, title, 48, 80, "", buttons);
        d.prompt.style = make_style(COLOR_WARN_TEXT, COLOR_DLG_BG, true);
        let mut body = TextBlock::new(message);
        body.style = make_style(COLOR_DLG_TEXT, COLOR_DLG_BG, false);
        d.body = Some(body);
        d
    }

    /// Middle-elides a long filesystem path to fit within `max_w` columns (`prefix…suffix`).
    pub fn elide_middle_path(path: &str, max_w: usize) -> String {
        let chars: Vec<char> = path.chars().collect();
        if chars.len() <= max_w || max_w < 5 {
            return path.to_string();
        }
        let head = (max_w - 1) / 2;
        let tail = max_w - 1 - head;
        let mut out = String::with_capacity(max_w + 3);
        for &c in &chars[..head] {
            out.push(c);
        }
        out.push('…');
        for &c in &chars[chars.len() - tail..] {
            out.push(c);
        }
        out
    }

    /// `Progress` dialog with optional collision prompt (`Skip`/`Overwrite`/`Skip all`/`Overwrite all`/`Cancel`).
    pub fn progress(title: impl Into<String>, current_item: impl Into<String>, fraction: f64) -> Self {
        let title_s = title.into();
        let item_s = Self::elide_middle_path(&current_item.into(), 64);
        let buttons = ButtonRow::new(vec![Button::new("cancel", "Cancel", Some('c'))]);
        let mut d = Self::base(
            DialogKind::Progress {
                title: title_s.clone(),
                collision: None,
            },
            title_s,
            52,
            76,
            item_s,
            buttons,
        );
        let mut pb = ProgressBar::default();
        pb.done = (fraction.clamp(0.0, 1.0) * 100.0).round() as i64;
        pb.total = 100;
        d.progress = Some(pb);
        d
    }

    /// `Progress` dialog displaying live transfer throughput (`bytes/s`) and item counts.
    pub fn progress_with_stats(
        title: impl Into<String>,
        current_item: impl Into<String>,
        done_items: usize,
        total_items: usize,
        done_bytes: u64,
        bytes_per_sec: u64,
    ) -> Self {
        let frac = if total_items == 0 {
            1.0
        } else {
            done_items as f64 / total_items as f64
        };
        let mut d = Self::progress(title, current_item, frac);
        let speed_str = if bytes_per_sec >= 1024 * 1024 {
            format!("{:.1} MB/s", bytes_per_sec as f64 / (1024.0 * 1024.0))
        } else if bytes_per_sec >= 1024 {
            format!("{:.1} KB/s", bytes_per_sec as f64 / 1024.0)
        } else {
            format!("{bytes_per_sec} B/s")
        };
        let info = format!("{done_items}/{total_items} items · {done_bytes} B · {speed_str}");
        let mut body = TextBlock::new(info);
        body.style = make_style(COLOR_DLG_TEXT, COLOR_DLG_BG, false);
        d.body = Some(body);
        d
    }

    /// Clears a collision prompt and restores the single `Cancel` progress button.
    pub fn clear_collision(&mut self) {
        if let DialogKind::Progress { collision, .. } = &mut self.kind {
            *collision = None;
        }
        self.body = None;
        self.buttons = ButtonRow::new(vec![Button::new("cancel", "Cancel", Some('c'))]);
        self.focus_index = self.button_slot();
    }

    /// Switches a `Progress` dialog into collision-resolution mode.
    pub fn set_collision(&mut self, conflict_path: impl Into<String>) {
        let path_s = Self::elide_middle_path(&conflict_path.into(), 64);
        if let DialogKind::Progress { collision, .. } = &mut self.kind {
            *collision = Some(path_s.clone());
        }
        let mut body = TextBlock::new(format!("Target already exists:\n{path_s}"));
        body.style = make_style(COLOR_WARN_TEXT, COLOR_DLG_BG, false);
        self.body = Some(body);
        self.buttons = ButtonRow::new(vec![
            Button::new("skip", "Skip", Some('s')),
            Button::new("overwrite", "Overwrite", Some('o')),
            Button::new("skip_all", "Skip all", Some('k')),
            Button::new("overwrite_all", "Overwrite all", Some('a')),
            Button::new("cancel", "Cancel", Some('c')),
        ]);
        self.focus_index = self.button_slot();
    }

    pub fn take_outcome(&mut self) -> Option<DialogOutcome> {
        self.outcome.take()
    }

    fn primary_input_slots(&self) -> usize {
        usize::from(self.input.is_some())
    }

    fn total_input_slots(&self) -> usize {
        self.primary_input_slots() + self.extra_inputs.len()
    }

    fn button_slot(&self) -> usize {
        self.total_input_slots() + self.checkboxes.len()
    }

    fn total_focus_slots(&self) -> usize {
        self.button_slot() + 1
    }

    fn is_in_text_input(&self) -> bool {
        self.focus_index < self.total_input_slots()
    }

    fn collect_submit_outcome(&self) -> Option<DialogOutcome> {
        if matches!(self.kind, DialogKind::Settings) {
            return Some(DialogOutcome::SubmitSettings {
                show_panels: self.checkboxes.first().is_some_and(|c| c.checked),
                show_hidden: self.checkboxes.get(1).is_some_and(|c| c.checked),
                enable_ai: self.checkboxes.get(2).is_some_and(|c| c.checked),
            });
        }
        if !self.extra_inputs.is_empty() {
            let mut vals = Vec::with_capacity(1 + self.extra_inputs.len());
            if let Some(inp) = &self.input {
                vals.push(inp.value().trim().to_string());
            }
            for (_, inp) in &self.extra_inputs {
                vals.push(inp.value().trim().to_string());
            }
            return Some(DialogOutcome::SubmitFields(vals));
        }
        if let Some(inp) = &self.input {
            let trimmed = inp.value().trim().to_string();
            if !trimmed.is_empty() || matches!(self.kind, DialogKind::FindFiles) {
                return Some(DialogOutcome::Submit(trimmed));
            }
            return None;
        }
        Some(DialogOutcome::Confirm)
    }

    fn content_height(&self, inner_w: usize, max_h: usize) -> usize {
        let c = Constraints {
            max_w: inner_w,
            max_h,
        };
        let mut h = 0usize;
        if !self.prompt.text.is_empty() {
            h += self.prompt.measure(c).h;
        }
        if let Some(body) = &self.body {
            h += body.measure(c).h;
        }
        if self.input.is_some() {
            h += 1;
        }
        h += self.extra_inputs.len() * 2;
        h += self.checkboxes.len();
        if let Some(pb) = &self.progress {
            h += pb.measure(c).h;
        }
        h += self.buttons.measure(c).h;
        h.max(1)
    }
}

impl Widget for ModalDialog {
    fn measure(&self, c: Constraints) -> Size {
        let avail_w = if c.max_w == 0 { 80 } else { c.max_w };
        let avail_h = if c.max_h == 0 { 24 } else { c.max_h };
        let width = stable_dialog_width(avail_w, self.min_width, self.max_width);
        let (_, inner_w) = dialog_inner_span(width);
        let chrome_h = if avail_h < 3 { 0 } else { 2 };
        let grid_h = self.content_height(inner_w, avail_h.saturating_sub(chrome_h).max(1));
        let height = if avail_h >= grid_h + 5 {
            grid_h + 5
        } else if avail_h >= grid_h + 4 {
            grid_h + 4
        } else if avail_h >= grid_h + 2 {
            grid_h + 2
        } else {
            avail_h
        };
        Size {
            w: width,
            h: height.clamp(1, avail_h),
        }
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let sz = self.measure(Constraints {
            max_w: r.w.max(0) as usize,
            max_h: r.h.max(0) as usize,
        });
        let width = if r.w > 0 { r.w as usize } else { sz.w };
        let height = if r.h > 0 { r.h as usize } else { sz.h };

        let mut buf = CellBuf::new(width, height);
        buf.fill(
            Rect {
                x: 0,
                y: 0,
                w: width as i32,
                h: height as i32,
            },
            &make_cell(' ', COLOR_DLG_TEXT, COLOR_DLG_BG, false),
        );
        if width < 2 || height < 2 {
            return ansi_frame(&buf, CursorPos::default());
        }
        draw_dialog_border(&mut buf, width, height, &self.title);

        let (inner_x, inner_w) = dialog_inner_span(width);
        let max_inner_h = height.saturating_sub(2).max(1);
        let grid_h = self.content_height(inner_w, max_inner_h);
        let inner_y = if height >= grid_h + 4 { 2 } else { 1 };
        let has_btn_spacer = height >= grid_h + 5 && grid_h >= 2;

        let mut y = inner_y;
        let mut cursor = CursorPos::default();

        if !self.prompt.text.is_empty() && y < height - 1 {
            let ansi = self.prompt.render(
                Rect {
                    x: 0,
                    y: 0,
                    w: inner_w as i32,
                    h: 1,
                },
                &ctx.for_child(false),
            );
            ctx.composite_ansi(
                &mut buf,
                &mut self.compositor,
                Rect {
                    x: inner_x as i32,
                    y: y as i32,
                    w: inner_w as i32,
                    h: 1,
                },
                &ansi,
            );
            y += 1;
        }

        if let Some(body) = self.body.as_mut() {
            let bh = body
                .measure(Constraints {
                    max_w: inner_w,
                    max_h: height.saturating_sub(y + 2).max(1),
                })
                .h;
            let ansi = body.render(
                Rect {
                    x: 0,
                    y: 0,
                    w: inner_w as i32,
                    h: bh as i32,
                },
                &ctx.for_child(false),
            );
            ctx.composite_ansi(
                &mut buf,
                &mut self.compositor,
                Rect {
                    x: inner_x as i32,
                    y: y as i32,
                    w: inner_w as i32,
                    h: bh as i32,
                },
                &ansi,
            );
            y += bh;
        }

        let mut slot = 0usize;
        if let Some(input) = self.input.as_mut() {
            if y < height - 1 {
                let in_ctx = ctx.for_child(self.focus_index == slot);
                let ansi = input.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &in_ctx,
                );
                let cur = in_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: inner_x as i32,
                        y: y as i32,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &ansi,
                );
                if cur.visible {
                    cursor = cur;
                }
                y += 1;
            }
            slot += 1;
        }

        for (lbl, inp) in &mut self.extra_inputs {
            if y < height - 1 {
                let ansi = lbl.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &ctx.for_child(false),
                );
                ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: inner_x as i32,
                        y: y as i32,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &ansi,
                );
                y += 1;
            }
            if y < height - 1 {
                let in_ctx = ctx.for_child(self.focus_index == slot);
                let ansi = inp.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &in_ctx,
                );
                let cur = in_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: inner_x as i32,
                        y: y as i32,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &ansi,
                );
                if cur.visible {
                    cursor = cur;
                }
                y += 1;
            }
            slot += 1;
        }

        for cb in &mut self.checkboxes {
            if y < height - 1 {
                let cb_ctx = ctx.for_child(self.focus_index == slot);
                let ansi = cb.render(
                    Rect {
                        x: 0,
                        y: 0,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &cb_ctx,
                );
                cb_ctx.composite_ansi(
                    &mut buf,
                    &mut self.compositor,
                    Rect {
                        x: inner_x as i32,
                        y: y as i32,
                        w: inner_w as i32,
                        h: 1,
                    },
                    &ansi,
                );
                y += 1;
            }
            slot += 1;
        }

        if let Some(pb) = self.progress.as_mut() {
            let ph = pb
                .measure(Constraints {
                    max_w: inner_w,
                    max_h: height.saturating_sub(y + 2).max(1),
                })
                .h;
            let ansi = pb.render(
                Rect {
                    x: 0,
                    y: 0,
                    w: inner_w as i32,
                    h: ph as i32,
                },
                &ctx.for_child(false),
            );
            ctx.composite_ansi(
                &mut buf,
                &mut self.compositor,
                Rect {
                    x: inner_x as i32,
                    y: y as i32,
                    w: inner_w as i32,
                    h: ph as i32,
                },
                &ansi,
            );
            y += ph;
        }

        if has_btn_spacer {
            y += 1;
        }
        if y < height - 1 {
            let btn_ctx = ctx.for_child(self.focus_index == slot);
            let ansi = self.buttons.render(
                Rect {
                    x: 0,
                    y: 0,
                    w: inner_w as i32,
                    h: 1,
                },
                &btn_ctx,
            );
            btn_ctx.composite_ansi(
                &mut buf,
                &mut self.compositor,
                Rect {
                    x: inner_x as i32,
                    y: y as i32,
                    w: inner_w as i32,
                    h: 1,
                },
                &ansi,
            );
        }

        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        let total_slots = self.total_focus_slots();
        let primary_slots = self.primary_input_slots();
        let input_slots = self.total_input_slots();
        let btn_slot = self.button_slot();

        if let Event::Key(ke) = ev {
            if ke.code == KeyCode::Esc {
                self.outcome = Some(DialogOutcome::Cancel);
                return true;
            }
            if matches!(self.kind, DialogKind::Delete { .. }) && self.input.is_none() {
                match ke.code {
                    KeyCode::Char('y') | KeyCode::Char('Y') => {
                        self.outcome = Some(DialogOutcome::Confirm);
                        return true;
                    }
                    KeyCode::Char('n') | KeyCode::Char('N') => {
                        self.outcome = Some(DialogOutcome::Cancel);
                        return true;
                    }
                    _ => {}
                }
            }
            // Focus cycling with Tab / Shift+Tab / Up / Down
            if total_slots > 1 {
                match ke.code {
                    KeyCode::Tab | KeyCode::Down => {
                        self.focus_index = (self.focus_index + 1) % total_slots;
                        return true;
                    }
                    KeyCode::BackTab | KeyCode::Up => {
                        self.focus_index = (self.focus_index + total_slots - 1) % total_slots;
                        return true;
                    }
                    _ => {}
                }
            }
            // Checkbox hotkeys work from any non-text-input slot
            if !self.is_in_text_input() {
                if let KeyCode::Char(c) = ke.code {
                    if !ke.mods.ctrl && !ke.mods.alt {
                        for cb in &mut self.checkboxes {
                            if cb.hotkey.is_some_and(|h| h.eq_ignore_ascii_case(&c)) {
                                cb.checked = !cb.checked;
                                return true;
                            }
                        }
                    }
                }
            }
        }

        // Focused on primary input
        if self.input.is_some() && self.focus_index == 0 {
            if let Event::Key(ke) = ev {
                if ke.code == KeyCode::Enter {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    }
                    return true;
                }
            }
            if let Some(input) = self.input.as_mut() {
                input.handle_event(ev);
                if input.take_submitted().is_some() {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    }
                }
                return true;
            }
        }

        // Focused on one of extra_inputs
        if self.focus_index >= primary_slots && self.focus_index < input_slots {
            let idx = self.focus_index - primary_slots;
            if let Event::Key(ke) = ev {
                if ke.code == KeyCode::Enter {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    }
                    return true;
                }
            }
            if let Some((_, inp)) = self.extra_inputs.get_mut(idx) {
                inp.handle_event(ev);
                if inp.take_submitted().is_some() {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    }
                }
                return true;
            }
        }

        // Focused on one of checkboxes
        if self.focus_index >= input_slots && self.focus_index < btn_slot {
            let idx = self.focus_index - input_slots;
            if let Event::Key(ke) = ev {
                if ke.code == KeyCode::Enter {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    }
                    return true;
                }
            }
            if let Some(cb) = self.checkboxes.get_mut(idx) {
                if cb.handle_event(ev) {
                    return true;
                }
            }
        }

        // Buttons row (or fallback hotkey)
        self.buttons.handle_event(ev);
        if let Some(btn_id) = self.buttons.take_activated() {
            match btn_id {
                "cancel" => self.outcome = Some(DialogOutcome::Cancel),
                "skip" => self.outcome = Some(DialogOutcome::CollisionChoice(CollisionAction::Skip)),
                "overwrite" => {
                    self.outcome = Some(DialogOutcome::CollisionChoice(CollisionAction::Overwrite))
                }
                "skip_all" => {
                    self.outcome = Some(DialogOutcome::CollisionChoice(CollisionAction::SkipAll))
                }
                "overwrite_all" => {
                    self.outcome = Some(DialogOutcome::CollisionChoice(CollisionAction::OverwriteAll))
                }
                _ => {
                    if let Some(out) = self.collect_submit_outcome() {
                        self.outcome = Some(out);
                    } else if self.input.is_some() {
                        self.focus_index = 0;
                    }
                }
            }
        }
        true
    }
}

/// Exact port of Go `kabibi/ui/app/app_widget.go::applyDialogShadow`.
pub fn apply_dialog_shadow(buf: &mut CellBuf, dlg_rect: Rect, theme: Theme) {
    if dlg_rect.w <= 0 || dlg_rect.h <= 0 || buf.width == 0 || buf.height == 0 {
        return;
    }
    const RIGHT_STEPS: [f64; 5] = [1.0, 0.25, 0.58, 0.78, 0.90];
    const LEFT_STEPS: [f64; 3] = [1.0, 0.91, 0.96];
    const DOWN_STEPS: [f64; 3] = [1.0, 0.28, 0.78];
    const UP_STEP: f64 = 0.91;

    let min_x = 0.max(dlg_rect.x - 2);
    let max_x = ((buf.width as i32) - 1).min(dlg_rect.x + dlg_rect.w + 3);
    let min_y = 0.max(dlg_rect.y - 1);
    let max_y = ((buf.height as i32) - 1).min(dlg_rect.y + dlg_rect.h + 1);

    for y in min_y..=max_y {
        for x in min_x..=max_x {
            if x >= dlg_rect.x
                && x < dlg_rect.x + dlg_rect.w
                && y >= dlg_rect.y
                && y < dlg_rect.y + dlg_rect.h
            {
                continue;
            }
            let top_dist = if y < dlg_rect.y { dlg_rect.y - y } else { 0 };
            let bottom_dist = if y >= dlg_rect.y + dlg_rect.h {
                y - (dlg_rect.y + dlg_rect.h) + 1
            } else {
                0
            };
            let left_dist = if x < dlg_rect.x { dlg_rect.x - x } else { 0 };
            let right_dist = if x >= dlg_rect.x + dlg_rect.w {
                x - (dlg_rect.x + dlg_rect.w) + 1
            } else {
                0
            };

            let mut factor = 1.0f64;
            if top_dist == 1 {
                if left_dist == 2 {
                    factor = 0.95;
                } else if left_dist == 1 {
                    factor = 0.92;
                } else if right_dist == 0 {
                    factor = UP_STEP;
                } else if right_dist <= 4 {
                    let darkness = (1.0 - UP_STEP) * (1.0 - RIGHT_STEPS[right_dist as usize])
                        / (1.0 - RIGHT_STEPS[1]);
                    factor = 1.0 - darkness;
                }
            } else if bottom_dist == 0 && left_dist > 0 {
                if left_dist <= 2 {
                    factor = LEFT_STEPS[left_dist as usize];
                    if y == dlg_rect.y {
                        factor = 1.0 - (1.0 - factor) * 0.65;
                    }
                }
            } else if bottom_dist == 0 && right_dist > 0 {
                if right_dist <= 4 {
                    factor = RIGHT_STEPS[right_dist as usize];
                    if y == dlg_rect.y {
                        factor = 1.0 - (1.0 - factor) * 0.55;
                    }
                }
            } else if (1..=2).contains(&bottom_dist) {
                let base_v = DOWN_STEPS[bottom_dist as usize];
                let v_darkness = 1.0 - base_v;
                let h_weight = if left_dist == 2 {
                    0.08
                } else if left_dist == 1 {
                    0.28
                } else if x == dlg_rect.x {
                    0.72
                } else if x == dlg_rect.x + 1 {
                    0.92
                } else if right_dist == 0 {
                    1.0
                } else if right_dist <= 4 {
                    (1.0 - RIGHT_STEPS[right_dist as usize]) / (1.0 - RIGHT_STEPS[1])
                } else {
                    0.0
                };
                if h_weight > 0.0 {
                    factor = 1.0 - v_darkness * h_weight;
                }
            }

            if factor < 1.0 {
                let cell = buf.get(x, y);
                buf.set(x, y, darken_shadow_cell(cell, theme, factor));
            }
        }
    }
}

const DIALOG_SHADOW_OPACITY: f64 = 0.7;

fn darken_shadow_cell(cell: Cell, theme: Theme, factor: f64) -> Cell {
    let style = cell.style;
    let mut attrs = style.attributes();
    let mut fg = style.foreground();
    let mut bg = style.background();
    if (attrs & CHAR_RESET_FOREGROUND_DEFAULT) != 0 {
        fg = theme.effective_foreground();
        attrs &= !CHAR_RESET_FOREGROUND_DEFAULT;
    }
    if (attrs & CHAR_RESET_BACKGROUND_DEFAULT) != 0 {
        bg = theme.effective_background();
        attrs &= !CHAR_RESET_BACKGROUND_DEFAULT;
    }
    let f = 1.0 - DIALOG_SHADOW_OPACITY * (1.0 - factor);
    Cell {
        grapheme: cell.grapheme,
        style: Style::new(scale_rgb(fg, f), scale_rgb(bg, f), attrs),
    }
}

fn scale_rgb(c: Color, factor: f64) -> Color {
    if factor <= 0.0 {
        return Color(0);
    }
    if factor >= 1.0 {
        return c;
    }
    let (r, g, b) = c.to_rgb();
    Color::rgb(
        ((r as f64) * factor).round().clamp(0.0, 255.0) as u8,
        ((g as f64) * factor).round().clamp(0.0, 255.0) as u8,
        ((b as f64) * factor).round().clamp(0.0, 255.0) as u8,
    )
}
