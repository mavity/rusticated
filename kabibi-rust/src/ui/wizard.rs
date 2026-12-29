//! Interactive onboarding/setup `WizardWidget` built on Kabibi's `CellBuf` widget engine.
//!
//! Styled in a minimalist obsidian-carbon, brushed-titanium, and Ferrari Rosso Corsa palette,
//! reusing [`TextInput`] for all typing steps so the real hardware cursor, selection, paste,
//! and word navigation work seamlessly with zero ANSI ghosting.

use crate::ui::dialog::apply_dialog_shadow;
use crate::ui::terminal::{
    CHAR_BOLD, Cell, CellBuf, Color, CursorPos, Rect, Style, Terminal, char_display_width,
};
use crate::ui::widget::{Constraints, Event, KeyCode, RenderContext, Size, Theme, Widget, ansi_frame};
use crate::ui::widgets::text_input::{TextInput, TextInputStyles};

const COLOR_OBSIDIAN: Color = Color(0x0D0F12);
const COLOR_GRAPHITE: Color = Color(0x171B22);
const COLOR_TITANIUM_BORDER: Color = Color(0x2E3440);
const COLOR_TITANIUM_MUTED: Color = Color(0x6B7280);
const COLOR_ALABASTER: Color = Color(0xF4F6F8);
const COLOR_ROSSO: Color = Color(0xE11D2E);
const COLOR_EMERALD: Color = Color(0x34D399);

/// Masks an API key or secret for safe display in wizard summaries and shell scrollback.
pub fn mask_secret(secret: &str) -> String {
    let trimmed = secret.trim();
    if trimmed.is_empty() {
        return String::from("(env / none)");
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= 8 {
        return "•".repeat(chars.len().max(4));
    }
    let prefix: String = chars[..4].iter().collect();
    let suffix: String = chars[chars.len() - 4..].iter().collect();
    format!("{prefix}••••{suffix}")
}

fn make_wizard_input(initial: &str, placeholder: &str, mask: Option<char>) -> TextInput {
    let mut ti = TextInput::new(initial);
    ti.placeholder = placeholder.to_string();
    ti.mask_char = mask;
    ti.ctrl_a_home = true;
    ti.max_lines = 1;
    ti.styles = TextInputStyles {
        text: Style::new(COLOR_ALABASTER, COLOR_GRAPHITE, 0),
        focused: Style::new(COLOR_ALABASTER, COLOR_GRAPHITE, 0),
        selected: Style::new(COLOR_ALABASTER, COLOR_ROSSO, CHAR_BOLD),
        overflow: Style::new(COLOR_ROSSO, COLOR_GRAPHITE, CHAR_BOLD),
        background: Style::new(COLOR_ALABASTER, COLOR_GRAPHITE, 0),
    };
    ti
}

/// Kind of interactive step inside `WizardWidget`.
pub enum WizardMode {
    Choose { options: Vec<String>, selected: usize },
    Confirm { selected_yes: bool },
    Text { input: TextInput },
    Secret { input: TextInput },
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
    pub step_label: String,
    pub message: String,
    pub completed: Vec<(String, String)>,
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
        let (main_title, step) = split_title(&title.into());
        Self {
            tag: tag.into(),
            title: main_title,
            step_label: step,
            message: message.into(),
            completed: Vec::new(),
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
        let (main_title, step) = split_title(&title.into());
        let init = initial.into();
        let ph = placeholder.into();
        Self {
            tag: tag.into(),
            title: main_title,
            step_label: step,
            message: message.into(),
            completed: Vec::new(),
            mode: WizardMode::Text {
                input: make_wizard_input(&init, &ph, None),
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
        let (main_title, step) = split_title(&title.into());
        let ph = placeholder.into();
        Self {
            tag: tag.into(),
            title: main_title,
            step_label: step,
            message: message.into(),
            completed: Vec::new(),
            mode: WizardMode::Secret {
                input: make_wizard_input("", &ph, Some('•')),
            },
            outcome: None,
        }
    }

    pub fn confirm(
        tag: impl Into<String>,
        title: impl Into<String>,
        message: impl Into<String>,
        default_yes: bool,
    ) -> Self {
        let (main_title, step) = split_title(&title.into());
        Self {
            tag: tag.into(),
            title: main_title,
            step_label: step,
            message: message.into(),
            completed: Vec::new(),
            mode: WizardMode::Confirm {
                selected_yes: default_yes,
            },
            outcome: None,
        }
    }

    /// Attaches completed `(label, value)` choices from earlier steps to display at the top.
    pub fn with_completed(mut self, completed: Vec<(String, String)>) -> Self {
        self.completed = completed;
        self
    }

    pub fn take_outcome(&mut self) -> Option<WizardOutcome> {
        self.outcome.take()
    }

    /// Computes the exact bordered overlay dimensions for a viewport of `(max_w, max_h)`.
    pub fn box_size(&self, max_w: usize, max_h: usize) -> Size {
        let completed_rows = if self.completed.is_empty() {
            0
        } else {
            self.completed.len() + 1
        };
        let body_rows = match &self.mode {
            WizardMode::Choose { options, .. } => options.len() + 2,
            WizardMode::Confirm { .. } => 3,
            WizardMode::Text { .. } | WizardMode::Secret { .. } => 3,
        };
        // Chrome: top border(1) + header(1) + rule(1) + spacer(1) + footer(2) + bottom border(1) = 7
        let mw = 68usize.min(max_w.saturating_sub(2)).max(28);
        let mh = (completed_rows + body_rows + 7)
            .min(max_h.saturating_sub(2))
            .max(9);
        Size { w: mw, h: mh }
    }

    /// Renders the wizard overlay onto `buf`, compositing its child [`TextInput`] widget when
    /// typing is active, and returns the exact hardware [`CursorPos`] inside the input field.
    pub fn render_overlay(
        &mut self,
        buf: &mut CellBuf,
        compositor: &mut Terminal,
        ctx: &RenderContext,
        width: usize,
        height: usize,
    ) -> CursorPos {
        if width < 16 || height < 9 {
            return CursorPos::default();
        }
        let sz = self.box_size(width, height);
        let mw = sz.w.min(width);
        let mh = sz.h.min(height);
        let mx = (width.saturating_sub(mw)) / 2;
        let my = (height.saturating_sub(mh)) / 2;

        let rect = Rect {
            x: mx as i32,
            y: my as i32,
            w: mw as i32,
            h: mh as i32,
        };
        apply_dialog_shadow(buf, rect, Theme::default());

        let bg = Style::new(COLOR_ALABASTER, COLOR_OBSIDIAN, 0);
        let border = Style::new(COLOR_TITANIUM_BORDER, COLOR_OBSIDIAN, 0);
        let title_st = Style::new(COLOR_ALABASTER, COLOR_OBSIDIAN, CHAR_BOLD);
        let rosso_st = Style::new(COLOR_ROSSO, COLOR_OBSIDIAN, CHAR_BOLD);
        let ok_st = Style::new(COLOR_EMERALD, COLOR_OBSIDIAN, CHAR_BOLD);
        let muted_st = Style::new(COLOR_TITANIUM_MUTED, COLOR_OBSIDIAN, 0);

        // Paint every cell inside the bounding box with matte obsidian so prior output never bleeds.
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

        let pad_x = mx + 3;
        let inner_w = mw.saturating_sub(6);

        // Header row: Rosso Corsa dot + crisp title on left, muted step name right-aligned
        let header_y = my + 1;
        write_w(buf, pad_x, header_y, 2, "● ", rosso_st);
        write_w(buf, pad_x + 2, header_y, inner_w.saturating_sub(2), &self.title, title_st);
        if !self.step_label.is_empty() {
            let sw = self.step_label.chars().count();
            if sw + 2 < inner_w {
                write_w(buf, pad_x + inner_w - sw, header_y, sw, &self.step_label, muted_st);
            }
        }

        // Hairline titanium rule under header
        let rule_y = my + 2;
        if rule_y < my + mh - 1 {
            let rule = "─".repeat(inner_w);
            write_w(buf, pad_x, rule_y, inner_w, &rule, border);
        }

        let mut y = my + 3;

        // Completed choices trail
        if !self.completed.is_empty() {
            for (label, val) in &self.completed {
                if y >= my + mh - 4 {
                    break;
                }
                write_w(buf, pad_x, y, 2, "✓ ", ok_st);
                let lbl = format!("{label:<9}");
                write_w(buf, pad_x + 2, y, 10, &lbl, muted_st);
                write_w(buf, pad_x + 12, y, inner_w.saturating_sub(12), val, bg);
                y += 1;
            }
            y += 1;
        }

        // Prompt message
        if y < my + mh - 2 {
            write_w(buf, pad_x, y, inner_w, &self.message, bg);
            y += 2;
        }

        let mut cursor = CursorPos::default();
        let footer_y = my + mh - 2;

        match &mut self.mode {
            WizardMode::Choose { options, selected } => {
                let row_sel_bg = Style::new(COLOR_ALABASTER, COLOR_GRAPHITE, CHAR_BOLD);
                let row_sel_bar = Style::new(COLOR_ROSSO, COLOR_GRAPHITE, CHAR_BOLD);
                let row_sel_hint = Style::new(COLOR_TITANIUM_MUTED, COLOR_GRAPHITE, 0);
                for (i, opt) in options.iter().enumerate() {
                    if y >= footer_y {
                        break;
                    }
                    let is_sel = i == *selected;
                    if is_sel {
                        for dx in 0..inner_w {
                            buf.set(
                                (pad_x + dx) as i32,
                                y as i32,
                                Cell {
                                    grapheme: String::from(" "),
                                    style: row_sel_bg,
                                },
                            );
                        }
                        write_w(buf, pad_x, y, 2, "▎ ", row_sel_bar);
                        write_w(
                            buf,
                            pad_x + 2,
                            y,
                            inner_w.saturating_sub(5),
                            &format!("{}  {opt}", i + 1),
                            row_sel_bg,
                        );
                        if inner_w >= 4 {
                            write_w(buf, pad_x + inner_w - 2, y, 1, "↵", row_sel_hint);
                        }
                    } else {
                        write_w(
                            buf,
                            pad_x + 2,
                            y,
                            inner_w.saturating_sub(2),
                            &format!("{}  {opt}", i + 1),
                            bg,
                        );
                    }
                    y += 1;
                }
                let max_num = options.len().min(9);
                write_w(
                    buf,
                    pad_x,
                    footer_y,
                    inner_w,
                    &format!("↑↓ select   1-{max_num} jump   ↵ continue   esc cancel"),
                    muted_st,
                );
            }
            WizardMode::Confirm { selected_yes } => {
                if y < footer_y {
                    let yes_st = if *selected_yes {
                        Style::new(COLOR_ALABASTER, COLOR_ROSSO, CHAR_BOLD)
                    } else {
                        Style::new(COLOR_TITANIUM_MUTED, COLOR_GRAPHITE, 0)
                    };
                    let no_st = if !*selected_yes {
                        Style::new(COLOR_ALABASTER, COLOR_ROSSO, CHAR_BOLD)
                    } else {
                        Style::new(COLOR_TITANIUM_MUTED, COLOR_GRAPHITE, 0)
                    };
                    write_w(buf, pad_x, y, 10, "   Save   ", yes_st);
                    write_w(buf, pad_x + 12, y, 10, "  Cancel  ", no_st);
                }
                write_w(
                    buf,
                    pad_x,
                    footer_y,
                    inner_w,
                    "←→ switch   y/n choose   ↵ confirm   esc cancel",
                    muted_st,
                );
            }
            WizardMode::Text { input } | WizardMode::Secret { input } => {
                if y < footer_y && inner_w >= 4 {
                    // Rosso Corsa left accent bar + graphite well + real TextInput widget
                    let bar_st = Style::new(COLOR_ROSSO, COLOR_GRAPHITE, CHAR_BOLD);
                    let well_st = Style::new(COLOR_ALABASTER, COLOR_GRAPHITE, 0);
                    buf.set(
                        pad_x as i32,
                        y as i32,
                        Cell {
                            grapheme: String::from("▎"),
                            style: bar_st,
                        },
                    );
                    buf.set(
                        (pad_x + 1) as i32,
                        y as i32,
                        Cell {
                            grapheme: String::from(" "),
                            style: well_st,
                        },
                    );
                    let input_rect = Rect {
                        x: (pad_x + 2) as i32,
                        y: y as i32,
                        w: (inner_w - 2) as i32,
                        h: 1,
                    };
                    let input_ansi = input.render(
                        Rect {
                            x: 0,
                            y: 0,
                            w: input_rect.w,
                            h: 1,
                        },
                        &ctx.for_child(true),
                    );
                    cursor = ctx.composite_ansi(buf, compositor, input_rect, &input_ansi);
                    cursor.visible = true;
                }
                write_w(
                    buf,
                    pad_x,
                    footer_y,
                    inner_w,
                    "↵ continue   ctrl+u clear   esc cancel",
                    muted_st,
                );
            }
        }

        cursor
    }
}

fn split_title(raw: &str) -> (String, String) {
    if let Some((left, right)) = raw.split_once(" — ") {
        (left.trim().to_string(), right.trim().to_string())
    } else {
        (raw.trim().to_string(), String::new())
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
        let max_w = if c.max_w > 0 { c.max_w } else { 80 };
        let max_h = if c.max_h > 0 { c.max_h } else { 24 };
        self.box_size(max_w, max_h)
    }

    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String {
        let w = r.w.max(1) as usize;
        let h = r.h.max(1) as usize;
        let mut buf = CellBuf::new(w, h);
        let mut comp = Terminal::new(w, h);
        let cursor = self.render_overlay(&mut buf, &mut comp, ctx, w, h);
        ansi_frame(&buf, cursor)
    }

    fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::Key(ke) = ev {
            if ke.code == KeyCode::Esc {
                self.outcome = Some(WizardOutcome::Cancelled);
                return true;
            }
        }
        match &mut self.mode {
            WizardMode::Choose { options, selected } => {
                let Event::Key(ke) = ev else {
                    return false;
                };
                match ke.code {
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
                    KeyCode::Char(c)
                        if ('1'..='9').contains(&c) && !ke.mods.ctrl && !ke.mods.alt =>
                    {
                        let idx = (c as usize) - ('1' as usize);
                        if let Some(opt) = options.get(idx) {
                            *selected = idx;
                            self.outcome = Some(WizardOutcome::Submitted(opt.clone()));
                        }
                    }
                    _ => {}
                }
            }
            WizardMode::Confirm { selected_yes } => {
                let Event::Key(ke) = ev else {
                    return false;
                };
                match ke.code {
                    KeyCode::Left | KeyCode::Right | KeyCode::Tab => {
                        *selected_yes = !*selected_yes;
                    }
                    KeyCode::Char('y' | 'Y') => {
                        self.outcome = Some(WizardOutcome::Submitted(String::from("yes")));
                    }
                    KeyCode::Char('n' | 'N') => {
                        self.outcome = Some(WizardOutcome::Submitted(String::from("no")));
                    }
                    KeyCode::Enter => {
                        let v = if *selected_yes { "yes" } else { "no" };
                        self.outcome = Some(WizardOutcome::Submitted(String::from(v)));
                    }
                    _ => {}
                }
            }
            WizardMode::Text { input } | WizardMode::Secret { input } => {
                input.handle_event(ev);
                if let Some(val) = input.take_submitted() {
                    self.outcome = Some(WizardOutcome::Submitted(val));
                }
            }
        }
        true
    }
}
