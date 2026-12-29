//! Composite TUI rendering engine for `kabibi-rust`, matching `kabibi/docs/ui.md`,
//! `kabibi/docs/cellbuf.md`, and `kabibi/docs/widgets.md`.

pub mod cellbuf;
pub mod dialog;
pub mod host;
pub mod widget;
pub mod widgets;

#[allow(unused_imports)]
pub use cellbuf::{Cell, CellBuf, Color, Style, SubBuf, classify_soft_wraps, to_ansi};
#[allow(unused_imports)]
pub use dialog::{Frame, Grid, GridChild, Track, TrackKind, stable_dialog_width};
#[allow(unused_imports)]
pub use host::{FrameOutput, Host};
#[allow(unused_imports)]
pub use widget::{Constraints, CursorPos, Event, KeyCode, KeyEvent, KeyMod, Rect, RenderContext, Size, Widget};
#[allow(unused_imports)]
pub use widgets::{Button, ButtonRow, Checkbox, Label, ProgressBar, TextInput};

#[cfg(test)]
mod tests;
