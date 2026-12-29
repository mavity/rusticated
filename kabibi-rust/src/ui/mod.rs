//! Unified composable UI framework ported from Go `kabibi/ui/`.

pub mod app_widget;
pub mod dialog;
pub mod dualpane;
pub mod editor;
pub mod filepane;
pub mod git_commit_editor;
pub mod git_navigator;
pub mod host;
pub mod pager;
pub mod shell_widget;
#[cfg(test)]
mod snapshot_tests;
pub mod styles;
pub mod terminal;
pub mod widget;
pub mod widgets;
pub mod wizard;

#[allow(unused_imports)]
pub use app_widget::{AppEffect, AppWidget};
#[allow(unused_imports)]
pub use dialog::{DialogKind, DialogOutcome, ModalDialog, apply_dialog_shadow, stable_dialog_width};
#[allow(unused_imports)]
pub use dualpane::DualPaneWidget;
#[allow(unused_imports)]
pub use filepane::{FilePaneWidget, PaneAction, PaneEntry};
#[allow(unused_imports)]
pub use host::Host;
#[allow(unused_imports)]
pub use shell_widget::{BlockKind, BlockStatus, PROMPT_GLYPH, ShellAction, ShellBlock, ShellWidget};
#[allow(unused_imports)]
pub use terminal::{
    CHAR_BLINK, CHAR_BOLD, CHAR_DIM, CHAR_ITALIC, CHAR_RESET_BACKGROUND_DEFAULT,
    CHAR_RESET_FOREGROUND_DEFAULT, CHAR_SOFT_WRAP, CHAR_UNDERLINE, Cell, CellBuf, Color,
    CursorPos, Rect, Style, Terminal, char_display_width, classify_soft_wraps, from_ansi,
    from_ansi_string, from_ansi_string_with_cursor, new_sub_buf, str_display_width, to_ansi,
};
#[allow(unused_imports)]
pub use widget::{
    Constraints, Event, HostHandle, InputDecoder, KeyCode, KeyEvent, KeyMod, RenderContext, Size,
    Theme, Widget, ansi_frame, decode_events,
};
#[allow(unused_imports)]
pub use widgets::{
    Button, ButtonRow, Checkbox, Frame, Grid, GridChild, Label, ProgressBar, TextBlock, TextInput,
    Track, TrackKind,
};
