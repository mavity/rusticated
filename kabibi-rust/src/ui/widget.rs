//! Core widget contract (`measure`, `render`, `handle_event`) and input event types.

use crate::ui::cellbuf::CellBuf;

/// Minimum and maximum bounds passed to [`Widget::measure`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Constraints {
    /// Minimum width in columns.
    pub min_w: usize,
    /// Maximum width in columns.
    pub max_w: usize,
    /// Minimum height in rows.
    pub min_h: usize,
    /// Maximum height in rows.
    pub max_h: usize,
}

impl Constraints {
    /// Creates tight constraints fixing exact dimensions.
    pub const fn tight(width: usize, height: usize) -> Self {
        Self {
            min_w: width,
            max_w: width,
            min_h: height,
            max_h: height,
        }
    }

    /// Creates loose constraints bounded only by `max_w` and `max_h`.
    pub const fn loose(max_w: usize, max_h: usize) -> Self {
        Self {
            min_w: 0,
            max_w,
            min_h: 0,
            max_h,
        }
    }
}

/// Measured widget size in terminal cells.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Size {
    /// Width in columns.
    pub width: usize,
    /// Height in rows.
    pub height: usize,
}

/// Rectangle in terminal cell coordinates.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rect {
    /// Left column index.
    pub x: usize,
    /// Top row index.
    pub y: usize,
    /// Width in columns.
    pub width: usize,
    /// Height in rows.
    pub height: usize,
}

/// Cursor position relative to the rendered widget buffer.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CursorPos {
    /// Column offset.
    pub x: usize,
    /// Row offset.
    pub y: usize,
    /// Whether the hardware cursor should be visible.
    pub visible: bool,
}

/// Per-frame rendering context passed into [`Widget::render`].
#[derive(Clone, Copy, Debug, Default)]
pub struct RenderContext {
    /// Whether this widget currently holds keyboard focus.
    pub focused: bool,
    /// Full terminal width in columns.
    pub term_width: usize,
    /// Full terminal height in rows.
    pub term_height: usize,
}

/// Keyboard modifier bitflags.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct KeyMod(pub u8);

impl KeyMod {
    /// Shift modifier bit.
    pub const SHIFT: u8 = 1 << 0;
    /// Control modifier bit.
    pub const CTRL: u8 = 1 << 1;
    /// Alt/Option modifier bit.
    pub const ALT: u8 = 1 << 2;
    /// Super/Meta/Command modifier bit.
    pub const SUPER: u8 = 1 << 3;

    /// Returns `true` if `flag` is set.
    pub const fn contains(self, flag: u8) -> bool {
        (self.0 & flag) != 0
    }
}

/// Logical keyboard key code.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyCode {
    /// Printable character.
    Char(char),
    /// Enter / Return.
    Enter,
    /// Escape.
    Esc,
    /// Tab.
    Tab,
    /// Backspace.
    Backspace,
    /// Delete.
    Delete,
    /// Left arrow.
    Left,
    /// Right arrow.
    Right,
    /// Up arrow.
    Up,
    /// Down arrow.
    Down,
    /// Home.
    Home,
    /// End.
    End,
    /// Spacebar.
    Space,
}

/// A decoded keyboard event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyEvent {
    /// Logical key code.
    pub code: KeyCode,
    /// Active modifiers.
    pub mods: KeyMod,
}

/// Input event dispatched to [`Widget::handle_event`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// Keyboard event.
    Key(KeyEvent),
    /// Bracketed paste text.
    Paste(String),
}

/// Common UI widget contract matching `kabibi/ui/widget.go`.
pub trait Widget {
    /// Returns the widget's desired dimensions for `c`.
    fn measure(&self, c: Constraints) -> Size;

    /// Renders the widget inside `r`, returning a `r.width x r.height` [`CellBuf`] and cursor.
    fn render(&self, r: Rect, ctx: RenderContext) -> (CellBuf, CursorPos);

    /// Handles a keyboard or paste event, returning `true` if consumed.
    fn handle_event(&mut self, ev: &Event) -> bool;
}
