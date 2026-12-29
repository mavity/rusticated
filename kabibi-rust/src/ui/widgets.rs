//! Reusable UI primitives (`Label`, `TextInput`, `Checkbox`, `Button`,
//! `ButtonRow`, `ProgressBar`) matching `kabibi/docs/widgets.md`.

use crate::ui::cellbuf::{Cell, CellBuf, Color, STYLE_BOLD, Style};
use crate::ui::widget::{
    Constraints, CursorPos, Event, KeyCode, KeyMod, Rect, RenderContext, Size, Widget,
};

/// Default dark-gray surface color (`#1A1F26`).
pub const THEME_BG: Color = Color::Rgb(0x1a, 0x1f, 0x26);
/// Default gold highlight/border color (`#FFD700`).
pub const THEME_GOLD: Color = Color::Rgb(0xff, 0xd7, 0x00);
/// Default primary text color (`#E5E5E5`).
pub const THEME_FG: Color = Color::Rgb(0xe5, 0xe5, 0xe5);
/// Default muted label color (`#8A95A5`).
pub const THEME_MUTED: Color = Color::Rgb(0x8a, 0x95, 0xa5);

/// Single-line text label widget.
#[derive(Clone, Debug)]
pub struct Label {
    /// Text content.
    pub text: String,
    /// Visual style.
    pub style: Style,
}

impl Label {
    /// Creates a new label with default muted theme styling.
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            style: Style {
                fg: THEME_MUTED,
                bg: THEME_BG,
                flags: 0,
            },
        }
    }
}

impl Widget for Label {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            width: self.text.chars().count().min(c.max_w).max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, _ctx: RenderContext) -> (CellBuf, CursorPos) {
        let mut buf = CellBuf::filled(r.width, r.height, self.style);
        buf.write_str(0, 0, &self.text, self.style);
        (buf, CursorPos::default())
    }

    fn handle_event(&mut self, _ev: &Event) -> bool {
        false
    }
}

/// Unified editable text input shared by modal dialogs and the shell prompt.
#[derive(Clone, Debug)]
pub struct TextInput {
    /// Optional prompt prefix displayed before the input value.
    pub prompt: String,
    /// Character buffer.
    pub value: Vec<char>,
    /// Active caret position in characters.
    pub cursor: usize,
    /// Selection anchor index.
    pub anchor: usize,
    /// Whether a selection range is active.
    pub selecting: bool,
    /// Horizontal scroll column for single-line dialog inputs.
    pub scroll_col: usize,
    /// Whether `Ctrl+A` selects all (`true` in dialogs; `false` in shell).
    pub select_all_on_ctrl_a: bool,
    /// Whether `Enter` inserts newlines instead of submitting.
    pub allow_newlines: bool,
    /// Base style.
    pub style: Style,
    /// Selection highlight style.
    pub selection_style: Style,
    /// Set to `true` when the user submits with `Enter`.
    pub submitted: bool,
}

impl TextInput {
    /// Creates a new text input initialized with `initial`.
    pub fn new(initial: &str, select_all_default: bool) -> Self {
        let value: Vec<char> = initial.chars().collect();
        let len = value.len();
        Self {
            prompt: String::new(),
            value,
            cursor: len,
            anchor: 0,
            selecting: select_all_default && len > 0,
            scroll_col: 0,
            select_all_on_ctrl_a: select_all_default,
            allow_newlines: false,
            style: Style {
                fg: THEME_FG,
                bg: THEME_BG,
                flags: 0,
            },
            selection_style: Style {
                fg: THEME_BG,
                bg: THEME_GOLD,
                flags: STYLE_BOLD,
            },
            submitted: false,
        }
    }

    /// Returns the current value as a UTF-8 `String`.
    pub fn text(&self) -> String {
        self.value.iter().collect()
    }

    fn clear_selection_if_active(&mut self) -> bool {
        if !self.selecting {
            return false;
        }
        let (lo, hi) = (self.anchor.min(self.cursor), self.anchor.max(self.cursor));
        if lo < hi && hi <= self.value.len() {
            self.value.drain(lo..hi);
            self.cursor = lo;
        }
        self.selecting = false;
        self.anchor = self.cursor;
        true
    }

    fn insert_char(&mut self, ch: char) {
        self.clear_selection_if_active();
        let idx = self.cursor.min(self.value.len());
        self.value.insert(idx, ch);
        self.cursor = idx + 1;
        self.anchor = self.cursor;
    }

    fn move_word_left(&mut self) {
        let mut i = self.cursor.min(self.value.len());
        while i > 0 && self.value[i - 1].is_whitespace() {
            i -= 1;
        }
        while i > 0 && !self.value[i - 1].is_whitespace() {
            i -= 1;
        }
        self.cursor = i;
    }

    fn move_word_right(&mut self) {
        let mut i = self.cursor.min(self.value.len());
        while i < self.value.len() && self.value[i].is_whitespace() {
            i += 1;
        }
        while i < self.value.len() && !self.value[i].is_whitespace() {
            i += 1;
        }
        self.cursor = i;
    }
}

impl Widget for TextInput {
    fn measure(&self, c: Constraints) -> Size {
        let prompt_len = self.prompt.chars().count();
        let wanted_w = prompt_len + self.value.len() + 1;
        Size {
            width: wanted_w.min(c.max_w).max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let mut buf = CellBuf::filled(r.width, r.height, self.style);
        if r.height == 0 || r.width == 0 {
            return (buf, CursorPos::default());
        }

        let prompt_end = buf.write_str(0, 0, &self.prompt, self.style);
        let avail = r.width.saturating_sub(prompt_end);
        let mut scroll = self.scroll_col;
        if self.cursor < scroll {
            scroll = self.cursor;
        } else if avail > 0 && self.cursor >= scroll + avail {
            scroll = self.cursor - avail + 1;
        }

        let (sel_lo, sel_hi) = if self.selecting {
            (self.anchor.min(self.cursor), self.anchor.max(self.cursor))
        } else {
            (0, 0)
        };

        for col in 0..avail {
            let idx = scroll + col;
            let Some(&ch) = self.value.get(idx) else {
                break;
            };
            let st = if self.selecting && idx >= sel_lo && idx < sel_hi {
                self.selection_style
            } else {
                self.style
            };
            buf.set(prompt_end + col, 0, Cell { ch, style: st });
        }

        let cursor_x = (prompt_end + self.cursor.saturating_sub(scroll))
            .min(r.width.saturating_sub(1));
        (
            buf,
            CursorPos {
                x: cursor_x,
                y: 0,
                visible: ctx.focused,
            },
        )
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        match ev {
            Event::Paste(text) => {
                for ch in text.chars() {
                    if ch != '\n' || self.allow_newlines {
                        self.insert_char(ch);
                    }
                }
                true
            }
            Event::Key(ke) => {
                let shift = ke.mods.contains(KeyMod::SHIFT);
                let ctrl = ke.mods.contains(KeyMod::CTRL);
                let alt = ke.mods.contains(KeyMod::ALT);
                let sup = ke.mods.contains(KeyMod::SUPER);

                match ke.code {
                    KeyCode::Char('a') if (ctrl && self.select_all_on_ctrl_a) || sup || (ctrl && shift) => {
                        self.anchor = 0;
                        self.cursor = self.value.len();
                        self.selecting = !self.value.is_empty();
                        true
                    }
                    KeyCode::Char('a') if ctrl => {
                        self.selecting = false;
                        self.cursor = 0;
                        true
                    }
                    KeyCode::Char('e') if ctrl => {
                        self.selecting = false;
                        self.cursor = self.value.len();
                        true
                    }
                    KeyCode::Char('b') if alt => {
                        self.selecting = shift;
                        self.move_word_left();
                        true
                    }
                    KeyCode::Char('f') if alt => {
                        self.selecting = shift;
                        self.move_word_right();
                        true
                    }
                    KeyCode::Left => {
                        if shift && !self.selecting {
                            self.anchor = self.cursor;
                            self.selecting = true;
                        } else if !shift {
                            self.selecting = false;
                        }
                        if ctrl || alt {
                            self.move_word_left();
                        } else if sup {
                            self.cursor = 0;
                        } else {
                            self.cursor = self.cursor.saturating_sub(1);
                        }
                        true
                    }
                    KeyCode::Right => {
                        if shift && !self.selecting {
                            self.anchor = self.cursor;
                            self.selecting = true;
                        } else if !shift {
                            self.selecting = false;
                        }
                        if ctrl || alt {
                            self.move_word_right();
                        } else if sup {
                            self.cursor = self.value.len();
                        } else {
                            self.cursor = (self.cursor + 1).min(self.value.len());
                        }
                        true
                    }
                    KeyCode::Home => {
                        if shift && !self.selecting {
                            self.anchor = self.cursor;
                            self.selecting = true;
                        } else if !shift {
                            self.selecting = false;
                        }
                        self.cursor = 0;
                        true
                    }
                    KeyCode::End => {
                        if shift && !self.selecting {
                            self.anchor = self.cursor;
                            self.selecting = true;
                        } else if !shift {
                            self.selecting = false;
                        }
                        self.cursor = self.value.len();
                        true
                    }
                    KeyCode::Backspace => {
                        if !self.clear_selection_if_active() && self.cursor > 0 {
                            self.cursor -= 1;
                            self.value.remove(self.cursor);
                            self.anchor = self.cursor;
                        }
                        true
                    }
                    KeyCode::Delete => {
                        if !self.clear_selection_if_active() && self.cursor < self.value.len() {
                            self.value.remove(self.cursor);
                        }
                        true
                    }
                    KeyCode::Space => {
                        self.insert_char(' ');
                        true
                    }
                    KeyCode::Enter => {
                        if self.allow_newlines && shift {
                            self.insert_char('\n');
                        } else {
                            self.submitted = true;
                        }
                        true
                    }
                    KeyCode::Char(ch) if !ctrl && !alt && !sup => {
                        self.insert_char(ch);
                        true
                    }
                    _ => false,
                }
            }
        }
    }
}

/// Boolean toggle checkbox widget.
#[derive(Clone, Debug)]
pub struct Checkbox {
    /// Display label.
    pub label: String,
    /// Current toggle value.
    pub checked: bool,
    /// Whether the checkbox accepts input.
    pub disabled: bool,
}

impl Checkbox {
    /// Creates a new enabled checkbox.
    pub fn new(label: impl Into<String>, checked: bool) -> Self {
        Self {
            label: label.into(),
            checked,
            disabled: false,
        }
    }
}

impl Widget for Checkbox {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            width: (self.label.chars().count() + 4).min(c.max_w).max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let style = if self.disabled {
            Style { fg: THEME_MUTED, bg: THEME_BG, flags: 0 }
        } else if ctx.focused {
            Style { fg: THEME_BG, bg: THEME_GOLD, flags: STYLE_BOLD }
        } else {
            Style { fg: THEME_FG, bg: THEME_BG, flags: 0 }
        };
        let mut buf = CellBuf::filled(r.width, r.height, style);
        let mark = if self.checked { 'x' } else { ' ' };
        buf.write_str(0, 0, &format!("[{mark}] {}", self.label), style);
        (buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if self.disabled {
            return false;
        }
        if let Event::Key(ke) = ev {
            if matches!(ke.code, KeyCode::Space | KeyCode::Enter) {
                self.checked = !self.checked;
                return true;
            }
        }
        false
    }
}

/// Action button widget.
#[derive(Clone, Debug)]
pub struct Button {
    /// Visible label text.
    pub label: String,
    /// Whether the button is disabled.
    pub disabled: bool,
    /// Set to `true` when activated.
    pub activated: bool,
}

impl Button {
    /// Creates a new enabled button.
    pub fn new(label: impl Into<String>) -> Self {
        Self {
            label: label.into(),
            disabled: false,
            activated: false,
        }
    }
}

impl Widget for Button {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            width: (self.label.chars().count() + 4).min(c.max_w).max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let style = if self.disabled {
            Style { fg: THEME_MUTED, bg: THEME_BG, flags: 0 }
        } else if ctx.focused {
            Style { fg: THEME_BG, bg: THEME_GOLD, flags: STYLE_BOLD }
        } else {
            Style { fg: THEME_GOLD, bg: THEME_BG, flags: 0 }
        };
        let mut buf = CellBuf::filled(r.width, r.height, style);
        buf.write_str(0, 0, &format!("[ {} ]", self.label), style);
        (buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if self.disabled {
            return false;
        }
        if let Event::Key(ke) = ev {
            if matches!(ke.code, KeyCode::Enter | KeyCode::Space) {
                self.activated = true;
                return true;
            }
        }
        false
    }
}

/// Horizontal row of focusable action buttons.
#[derive(Clone, Debug)]
pub struct ButtonRow {
    /// Buttons displayed left-to-right.
    pub buttons: Vec<Button>,
    /// Index of the currently focused button.
    pub focused_idx: usize,
}

impl ButtonRow {
    /// Creates a new button row with the first button focused.
    pub fn new(buttons: Vec<Button>) -> Self {
        Self {
            buttons,
            focused_idx: 0,
        }
    }
}

impl Widget for ButtonRow {
    fn measure(&self, c: Constraints) -> Size {
        let total_w: usize = self
            .buttons
            .iter()
            .map(|b| b.label.chars().count() + 4)
            .sum::<usize>()
            + self.buttons.len().saturating_sub(1);
        Size {
            width: total_w.min(c.max_w).max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos) {
        let bg = Style { fg: THEME_FG, bg: THEME_BG, flags: 0 };
        let mut buf = CellBuf::filled(r.width, r.height, bg);
        let mut x = 0usize;
        for (idx, btn) in self.buttons.iter().enumerate() {
            let bw = (btn.label.chars().count() + 4).min(r.width.saturating_sub(x));
            if bw == 0 {
                break;
            }
            let (b_buf, _) = btn.render(
                Rect { x: 0, y: 0, width: bw, height: 1 },
                RenderContext {
                    focused: ctx.focused && idx == self.focused_idx,
                    ..ctx
                },
            );
            buf.blit(&b_buf, x, 0);
            x += bw + 1;
        }
        (buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if self.buttons.is_empty() {
            return false;
        }
        if let Event::Key(ke) = ev {
            match ke.code {
                KeyCode::Left => {
                    self.focused_idx = self.focused_idx.saturating_sub(1);
                    return true;
                }
                KeyCode::Right => {
                    self.focused_idx = (self.focused_idx + 1).min(self.buttons.len() - 1);
                    return true;
                }
                _ => {}
            }
        }
        if let Some(btn) = self.buttons.get_mut(self.focused_idx) {
            return btn.handle_event(ev);
        }
        false
    }
}

/// Bounded progress meter widget.
#[derive(Clone, Copy, Debug)]
pub struct ProgressBar {
    /// Current completed units.
    pub current: u64,
    /// Total expected units.
    pub total: u64,
}

impl ProgressBar {
    /// Creates a new progress bar.
    pub const fn new(current: u64, total: u64) -> Self {
        Self { current, total }
    }
}

impl Widget for ProgressBar {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            width: c.max_w.max(c.min_w),
            height: 1usize.min(c.max_h).max(c.min_h),
        }
    }

    fn render(&self, r: Rect, _ctx: RenderContext) -> (CellBuf, CursorPos) {
        let base = Style { fg: THEME_MUTED, bg: THEME_BG, flags: 0 };
        let fill = Style { fg: THEME_GOLD, bg: THEME_BG, flags: 0 };
        let mut buf = CellBuf::filled(r.width, r.height, base);
        if r.height == 0 || r.width == 0 {
            return (buf, CursorPos::default());
        }
        let filled = if self.total == 0 {
            0
        } else {
            ((self.current.min(self.total) as u128 * r.width as u128) / self.total as u128) as usize
        };
        for x in 0..r.width {
            let (ch, st) = if x < filled { ('█', fill) } else { ('░', base) };
            buf.set(x, 0, Cell { ch, style: st });
        }
        (buf, CursorPos::default())
    }

    fn handle_event(&mut self, _ev: &Event) -> bool {
        false
    }
}
