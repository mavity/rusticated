//! Shared context-neutral UI widgets mirroring Go `kabibi/ui/widgets/` 1:1.

pub mod button;
pub mod checkbox;
pub mod frame;
pub mod grid;
pub mod label;
pub mod progress_bar;
pub mod text_input;

#[allow(unused_imports)]
pub use button::{Button, ButtonRow, ButtonStyles};
#[allow(unused_imports)]
pub use checkbox::{Checkbox, CheckboxStyles};
#[allow(unused_imports)]
pub use frame::{Frame, FrameStyles};
#[allow(unused_imports)]
pub use grid::{Grid, GridChild, Track, TrackKind};
#[allow(unused_imports)]
pub use label::{Label, TextBlock, truncate_end, wrap_text, write_text};
#[allow(unused_imports)]
pub use progress_bar::{ProgressBar, ProgressBarStyles, format_human_bytes};
#[allow(unused_imports)]
pub use text_input::{TextInput, TextInputStyles};

use crate::ui::terminal::Style;

#[inline]
pub fn style_or(s: Style, fallback: Style) -> Style {
    if s.0 != 0 { s } else { fallback }
}
