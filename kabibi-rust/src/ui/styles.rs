//! Shared UI styles and animation color helpers ported from Go `kabibi/ui/styles.go`.

use crate::ui::terminal::{CHAR_BOLD, Color, Style};

pub const FILE_PANEL_STYLE: Style = Style::new(Color(0x0000A8), Color(0xE5E5E5), 0);
pub const FILE_PANEL_ACTIVE_STYLE: Style = Style::new(Color(0xFFD700), Color(0x0000A8), 0);
pub const FOLDER_STYLE: Style = Style::new(Color(0xE5E5E5), Color(0x0000A8), 0);
pub const FILE_STYLE: Style = Style::new(Color(0x00D9FF), Color(0x0000A8), 0);
pub const SELECTED_FILE_STYLE: Style = Style::new(Color(0x000080), Color(0xFFD700), 0);
pub const SELECTED_FOLDER_STYLE: Style = Style::new(Color(0x3A3A3A), Color(0xFFD700), 0);
pub const SELECTED_STYLE: Style = SELECTED_FILE_STYLE;
pub const MARKED_STYLE: Style = Style::new(Color(0xFFD700), Color(0x0000A8), CHAR_BOLD);
pub const ACTIVE_TITLE_STYLE: Style = Style::new(Color(0x3A3A3A), Color(0xFFD700), CHAR_BOLD);
pub const INACTIVE_SELECTED_STYLE: Style = Style::new(Color(0xE5E5E5), Color(0x0000A8), 0);
pub const CHAT_STYLE: Style = Style::new(Color(0xE5E5E5), Color(0x3A3A3A), 0);
pub const PLUME_STYLE: Style = Style::new(Color(0), Color(0), 0);
pub const PROMPT_STYLE: Style = Style::new(Color(0), Color(0), 0);

/// Returns an interpolated color for the breathing glow animation (`phase` in `0.0..=1.0`).
pub fn glow_color(phase: f64) -> Color {
    let t = 0.5 * (1.0 - (2.0 * core::f64::consts::PI * phase).cos());
    let v = (229.0 - t * 53.0).clamp(0.0, 255.0) as u8;
    Color::rgb(v, v, v)
}

/// Returns an interpolated color for the completion flash (`elapsed_ms`).
pub fn flash_color(elapsed_ms: f64) -> Color {
    let v = if elapsed_ms < 150.0 {
        let t = (elapsed_ms / 150.0).clamp(0.0, 1.0);
        (229.0 + t * 26.0).clamp(0.0, 255.0) as u8
    } else {
        let t = ((elapsed_ms - 150.0) / 400.0).clamp(0.0, 1.0);
        (255.0 - t * 26.0).clamp(0.0, 255.0) as u8
    };
    Color::rgb(v, v, v)
}
