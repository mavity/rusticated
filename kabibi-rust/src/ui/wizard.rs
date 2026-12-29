//! Interactive onboarding/setup `WizardWidget` ported from Go `kabibi/ui/wizard/wizard.go`.
//! Supports `Choose` (arrow keys + `1..9`), `Confirm` (`Y`/`N`), `Text`, and `Secret` (masked) steps.

use crate::ui::dialog::apply_dialog_shadow;
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Theme, Widget, ansi_frame};

const COLOR_WIZ_BG: Color = Color(0x1E293B);
const COLOR_WIZ_BORDER: Color = Color(0xFFD700);
const COLOR_WIZ_TEXT: Color = Color(0xF1F5F9);
const COLOR_WIZ_MUTED: Color = Color(0x94A3B8);
const COLOR_WIZ_SEL_BG: Color = Color(0xFFD700);
const COLOR_WIZ_SEL_FG: Color = Color(0x111827);

/// Kind of interactive step inside `WizardWidget`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WizardMode {
    Choose { options: Vec<String>, selected: usize },
    Confirm { default_yes: bool },
    Text { value: String, placeholder: String },
    Secret { value: String, placeholder: String },
}

/// Outcome returned when the user submits or cancels a wizard step.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WizardOutcome {
    Submitted(String),
    Cancelled,
}

/// Multi-step wizard overlay (used for `/model` onboarding and interactive prompts).
pub struct WizardWidget {
    pub tag: String,
    pub title: String,
    pub message: String,
    pub mode: WizardMode,
    pub outcome: Option<WizardOutcome>,
}

impl WizardWidget {
    pub fn choose(
        tag: impl Into<String>,
        title: impl Into<String>,
        message: impl Into<String>,
        options: Vec<String>,
    ) -> Self {
        Self {
            tag: tag.into(),
            title: title.into(),
            message: message.into(),
            mode: WizardMode::Choose {
                options,
                selected: 0,
            },
            outcome: None,
        }
    }

    pub fn text(
        tag: impl Into<String>,
        title: impl Into<String>,
        message: impl Into<String>,
        initial: impl Into<String>,
        placeholder: impl Into<String>,
    ) -> Self {
        Self {
            tag: tag.into(),
            title: title.into(),
            message: message.into(),
            mode: WizardMode::Text {
                value: initial.into(),
                placeholder: placeholder.into(),
            },
            outcome: None,
        }
    }

    pub fn secret(
        tag: impl Into<String>,
        title: impl Into<String>,
        message: impl Into<String>,
        placeholder: impl Into<String>,
    ) -> Self {
        Self {
            tag: tag.into(),
            title: title.into(),
            message: message.into(),
            mode: WizardMode::Secret {
                value: String::new(),
                placeholder: placeholder.into(),
            },
            outcome: None,
        }
    }

    pub fn take_outcome(&mut self) -> Option<WizardOutcome> {
        self.outcome.take()
    }

    pub fn render_overlay(&self, buf: &mut CellBuf, width: usize, height: usize) {
        if width < 14 || height < 7 {
            return;
        }
        let body_lines = match &self.mode {
            WizardMode::Choose { options, .. } => options.len() + 3,
            WizardMode::Confirm { .. } => 4,
            WizardMode::Text { .. } | WizardMode::Secret { .. } => 4,
        };
        let mw = 64usize.min(width.saturating_sub(2)).max(24);
        let mh = (body_lines + 4).min(height.saturating_sub(2)).max(7);
        let mx = (width.saturating_sub(mw)) / 2;
        let my = (height.saturating_sub(mh)) / 2;

        let rect = Rect {
            x: mx as i32,
            y: my as i32,
            w: mw as i32,
            h: mh as i32,
        };
        apply_dialog_shadow(buf, rect, Theme::default());

        let bg = Style::new(COLOR_WIZ_TEXT, COLOR_WIZ_BG, 0);
        let border = Style::new(COLOR_WIZ_BORDER, COLOR_WIZ_BG, 0);
        let title_st = Style::new(COLOR_WIZ_SEL_FG, COLOR_WIZ_BORDER, CHAR_BOLD);

        for dy in 0..mh {
            for dx in 0..mw {
                let ch = if dy == 0 && dx == 0 {
                    "╭"
                } else if dy == 0 && dx == mw - 1 {
                    "╮"
                } else if dy == mh - 1 && dx == 0 {
                    "╰"
                } else if dy == mh - 1 && dx == mw - 1 {
                    "╯"
                } else if dy == 0 || dy == mh - 1 {
                    "─"
                } else if dx == 0 || dx == mw - 1 {
                    "│"
                } else {
                    " "
                };
                let st = if dy == 0 || dy == mh - 1 || dx == 0 || dx == mw - 1 {
                    border
                } else {
                    bg
                };
                buf.set(
                    (mx + dx) as i32,
                    (my + dy) as i32,
                    Cell {
                        grapheme: ch.to_string(),
                        style: st,
                    },
                );
            }
        }

        let t_str = format!(" {} ", self.title);
        let tx = mx + mw.saturating_sub(t_str.chars().count()) / 2;
        write_w(buf, tx, my, mw.saturating_sub(2), &t_str, title_st);

        let inner_w = mw.saturating_sub(4);
        let mut y = my + 2;
        if y < my + mh - 1 {
            write_w(buf, mx + 2, y, inner_w, &self.message, bg);
            y += 2;
        }

        match &self.mode {
            WizardMode::Choose { options, selected } => {
                for (i, opt) in options.iter().enumerate() {
                    if y >= my + mh - 2 {
                        break;
                    }
                    let is_sel = i == *selected;
                    let st = if is_sel {
                        Style::new(COLOR_WIZ_SEL_FG, COLOR_WIZ_SEL_BG, CHAR_BOLD)
                    } else {
                        bg
                    };
                    if is_sel {
                        for dx in 0..inner_w {
                            buf.set(
                                (mx + 2 + dx) as i32,
                                y as i32,
                                Cell {
                                    grapheme: String::from(" "),
                                    style: st,
                                },
                            );
                        }
                    }
                    write_w(buf, mx + 2, y, inner_w, &format!(" {}. {opt}", i + 1), st);
                    y += 1;
                }
                if my + mh >= 2 {
                    write_w(
                        buf,
                        mx + 2,
                        my + mh - 2,
                        inner_w,
                        "[Up/Down/1-9] Select   [Enter] Continue   [Esc] Cancel",
                        Style::new(COLOR_WIZ_MUTED, COLOR_WIZ_BG, 0),
                    );
                }
            }
            WizardMode::Confirm { default_yes } => {
                let prompt = if *default_yes { "[Y/n]" } else { "[y/N]" };
                write_w(
                    buf,
                    mx + 2,
                    y,
                    inner_w,
                    &format!("Confirm {prompt}  [Enter] Accept   [Esc] Cancel"),
                    Style::new(COLOR_WIZ_BORDER, COLOR_WIZ_BG, CHAR_BOLD),
                );
            }
            WizardMode::Text { value, placeholder } => {
                let shown = if value.is_empty() {
                    format!("> {placeholder}")
                } else {
                    format!("> {value}_")
                };
                let st = if value.is_empty() {
                    Style::new(COLOR_WIZ_MUTED, Color(0x0F172A), 0)
                } else {
                    Style::new(COLOR_WIZ_TEXT, Color(0x0F172A), CHAR_BOLD)
                };
                for dx in 0..inner_w {
                    buf.set(
                        (mx + 2 + dx) as i32,
                        y as i32,
                        Cell {
                            grapheme: String::from(" "),
                            style: st,
                        },
                    );
                }
                write_w(buf, mx + 2, y, inner_w, &shown, st);
                if my + mh >= 2 {
                    write_w(
                        buf,
                        mx + 2,
                        my + mh - 2,
                        inner_w,
                        "[Enter] Submit   [Ctrl+U] Clear   [Esc] Cancel",
                        Style::new(COLOR_WIZ_MUTED, COLOR_WIZ_BG, 0),
                    );
                }
            }
            WizardMode::Secret { value, placeholder } => {
                let shown = if value.is_empty() {
                    format!("> {placeholder}")
                } else {
                    format!("> {}_", "*".repeat(value.chars().count()))
                };
                let st = if value.is_empty() {
                    Style::new(COLOR_WIZ_MUTED, Color(0x0F172A), 0)
                } else {
                    Style::new(COLOR_WIZ_TEXT, Color(0x0F172A), CHAR_BOLD)
                };
                for dx in 0..inner_w {
                    buf.set(
                        (mx + 2 + dx) as i32,
                        y as i32,
                        Cell {
                            grapheme: String::from(" "),
                            style: st,
                        },
                    );
                }
                write_w(buf, mx + 2, y, inner_w, &shown, st);
                if my + mh >= 2 {
                    write_w(
                        buf,
                        mx + 2,
                        my + mh - 2,
                        inner_w,
                        "[Enter] Submit   [Ctrl+U] Clear   [Esc] Cancel",
                        Style::new(COLOR_WIZ_MUTED, COLOR_WIZ_BG, 0),
                    );
                }
            }
        }
    }
}

fn write_w(buf: &mut CellBuf, mut x: usize, y: usize, max_w: usize, s: &str, style: Style) {
    let end = x + max_w;
    for ch in s.chars() {
        let cw = char_display_width(ch).max(1);
        if x + cw > end {
            break;
        }
        buf.set(
            x as i32,
            y as i32,
            Cell {
                grapheme: ch.to_string(),
                style,
            },
        );
        x += cw;
    }
}

impl Widget for WizardWidget {
    fn measure(&self, c: Constraints) -> Size {
        Size {
            w: if c.max_w > 0 { c.max_w } else { 80 },
            h: if c.max_h > 0 { c.max_h } else { 24 },
        }
    }

    fn render(&mut self, r: Rect, _ctx: &RenderContext) -> String {
        let w = r.w.max(1) as usize;
        let h = r.h.max(1) as usize;
        let mut buf = CellBuf::new(w, h);
        self.render_overlay(&mut buf, w, h);
        ansi_frame(&buf, CursorPos::default())
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::Paste(pasted) = ev {
            match &mut self.mode {
                WizardMode::Text { value, .. } | WizardMode::Secret { value, .. } => {
                    value.push_str(pasted.trim_matches(['\r', '\n']));
                    return true;
                }
                _ => {}
            }
        }
        let Event::Key(ke) = ev else {
            return false;
        };
        if ke.code == KeyCode::Esc {
            self.outcome = Some(WizardOutcome::Cancelled);
            return true;
        }
        match &mut self.mode {
            WizardMode::Choose { options, selected } => match ke.code {
                KeyCode::Up => *selected = selected.saturating_sub(1),
                KeyCode::Down => {
                    if !options.is_empty() {
                        *selected = (*selected + 1).min(options.len() - 1);
                    }
                }
                KeyCode::Enter => {
                    if let Some(opt) = options.get(*selected) {
                        self.outcome = Some(WizardOutcome::Submitted(opt.clone()));
                    }
                }
                KeyCode::Char(c) if ('1'..='9').contains(&c) && !ke.mods.ctrl && !ke.mods.alt => {
                    let idx = (c as usize) - ('1' as usize);
                    if let Some(opt) = options.get(idx) {
                        *selected = idx;
                        self.outcome = Some(WizardOutcome::Submitted(opt.clone()));
                    }
                }
                _ => {}
            },
            WizardMode::Confirm { default_yes } => match ke.code {
                KeyCode::Char('y' | 'Y') => {
                    self.outcome = Some(WizardOutcome::Submitted(String::from("yes")));
                }
                KeyCode::Char('n' | 'N') => {
                    self.outcome = Some(WizardOutcome::Submitted(String::from("no")));
                }
                KeyCode::Enter => {
                    let v = if *default_yes { "yes" } else { "no" };
                    self.outcome = Some(WizardOutcome::Submitted(String::from(v)));
                }
                _ => {}
            },
            WizardMode::Text { value, .. } | WizardMode::Secret { value, .. } => match ke.code {
                KeyCode::Enter => {
                    self.outcome = Some(WizardOutcome::Submitted(value.clone()));
                }
                KeyCode::Backspace => {
                    value.pop();
                }
                KeyCode::Char('u') if ke.mods.ctrl => {
                    value.clear();
                }
                KeyCode::Char(c) if !ke.mods.ctrl && !ke.mods.alt => {
                    value.push(c);
                }
                _ => {}
            },
        }
        true
    }
}
