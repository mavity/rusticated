//! Core `Widget` trait, `RenderContext`, `ANSIFrame`, and canonical terminal `Event` types
//! ported from Go `kabibi/ui/widget.go`.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::rc::Rc;

use crate::ui::terminal::{CellBuf, Color, CursorPos, Rect, Terminal, to_ansi};

/// Maximum available dimensions a widget may use.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct Constraints {
    pub max_w: usize,
    pub max_h: usize,
}

/// Measured dimensions of a widget.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct Size {
    pub w: usize,
    pub h: usize,
}

/// Terminal-level color defaults threaded through `RenderContext`.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct Theme {
    pub default_foreground: Color,
    pub default_background: Color,
    pub has_default_fg: bool,
    pub has_default_bg: bool,
}

impl Default for Theme {
    fn default() -> Self {
        Self {
            default_foreground: Color(0xE5E5E5),
            default_background: Color(0x000000),
            has_default_fg: false,
            has_default_bg: false,
        }
    }
}

impl Theme {
    /// Returns `default_foreground` or the light-gray fallback `0xE5E5E5`.
    pub fn effective_foreground(self) -> Color {
        if self.has_default_fg || self.default_foreground.0 != 0 {
            self.default_foreground
        } else {
            Color(0xE5E5E5)
        }
    }

    /// Returns `default_background` or black `0x000000`.
    pub fn effective_background(self) -> Color {
        if self.has_default_bg || self.default_background.0 != 0 {
            self.default_background
        } else {
            Color(0x000000)
        }
    }
}

/// Shared host inbox for cooperative async invalidation, scrollback archival,
/// clipboard OSC-52, dispatch callbacks, and clean shutdown.
#[derive(Default)]
pub struct HostInbox {
    pub dirty: bool,
    pub stopped: bool,
    pub scrollback: VecDeque<String>,
    pub clipboard: VecDeque<String>,
    pub dispatches: VecDeque<Box<dyn FnOnce()>>,
    pub notified: bool,
    pub waker: Option<std::task::Waker>,
}

impl HostInbox {
    fn wake(&mut self) {
        self.notified = true;
        if let Some(w) = self.waker.take() {
            w.wake();
        }
    }
}

/// Cloneable handle to the owning `Host`'s coordinator inbox.
#[derive(Clone, Default)]
pub struct HostHandle {
    inbox: Rc<RefCell<HostInbox>>,
}

impl HostHandle {
    /// Creates a new handle backed by a fresh `HostInbox`.
    pub fn new() -> Self {
        Self {
            inbox: Rc::new(RefCell::new(HostInbox::default())),
        }
    }

    /// Requests a host redraw.
    pub fn invalidate(&self) {
        let mut guard = self.inbox.borrow_mut();
        guard.dirty = true;
        guard.wake();
    }

    /// Queues a callback to run on the host loop and requests a redraw.
    pub fn dispatch(&self, f: impl FnOnce() + 'static) {
        let mut guard = self.inbox.borrow_mut();
        guard.dispatches.push_back(Box::new(f));
        guard.dirty = true;
        guard.wake();
    }

    /// Queues a scrollback archival chunk.
    pub fn write_scrollback(&self, text: impl Into<String>) {
        let mut guard = self.inbox.borrow_mut();
        guard.scrollback.push_back(text.into());
        guard.dirty = true;
        guard.wake();
    }

    /// Queues an OSC 52 clipboard write.
    pub fn copy_to_clipboard(&self, text: impl Into<String>) {
        let mut guard = self.inbox.borrow_mut();
        guard.clipboard.push_back(text.into());
        guard.wake();
    }

    /// Signals the host loop to exit cleanly.
    pub fn stop(&self) {
        let mut guard = self.inbox.borrow_mut();
        guard.stopped = true;
        guard.wake();
    }

    /// Resolves asynchronously whenever a background task calls `dispatch`, `invalidate`, or `stop`.
    pub fn notified(&self) -> impl std::future::Future<Output = ()> + '_ {
        std::future::poll_fn(move |cx| {
            let mut guard = self.inbox.borrow_mut();
            if guard.notified || !guard.dispatches.is_empty() || guard.stopped {
                guard.notified = false;
                std::task::Poll::Ready(())
            } else {
                guard.waker = Some(cx.waker().clone());
                std::task::Poll::Pending
            }
        })
    }

    /// Reports whether `stop()` was requested.
    pub fn is_stopped(&self) -> bool {
        self.inbox.borrow().stopped
    }

    /// Gives the owning `Host` mutable access to drain the inbox.
    pub(crate) fn with_inbox_mut<R>(&self, f: impl FnOnce(&mut HostInbox) -> R) -> R {
        f(&mut self.inbox.borrow_mut())
    }
}

/// Context threaded top-down through the widget tree during `render`.
#[derive(Clone)]
pub struct RenderContext {
    pub focused: bool,
    pub host: HostHandle,
    pub theme: Theme,
}

impl Default for RenderContext {
    fn default() -> Self {
        Self {
            focused: true,
            host: HostHandle::new(),
            theme: Theme::default(),
        }
    }
}

impl RenderContext {
    /// Returns a child context whose focus is constrained by its parent.
    pub fn for_child(&self, focused: bool) -> Self {
        Self {
            focused: self.focused && focused,
            host: self.host.clone(),
            theme: self.theme,
        }
    }

    /// Requests a host redraw.
    pub fn invalidate(&self) {
        self.host.invalidate();
    }

    /// Interprets one child's ANSI output in an isolated terminal, then composites
    /// its exact allocation into `dst` using reset-color fallback.
    pub fn composite_ansi(
        &self,
        dst: &mut CellBuf,
        term: &mut Terminal,
        rect: Rect,
        ansi_text: &str,
    ) -> CursorPos {
        if rect.w <= 0 || rect.h <= 0 {
            return CursorPos::default();
        }
        let (child, mut cursor, _) =
            term.render_ansi_for_composition(ansi_text, rect.w as usize, rect.h as usize);
        dst.blit_with_reset_fallback(&child, rect.x, rect.y);
        if !self.focused || !cursor.visible {
            return CursorPos::default();
        }
        cursor.x = (cursor.x as i32 + rect.x).max(0) as usize;
        cursor.y = (cursor.y as i32 + rect.y).max(0) as usize;
        cursor
    }
}

/// Serializes an internally composed `CellBuf` and restores the selected cursor
/// position as the final terminal state (exact port of Go `ui.ANSIFrame`).
pub fn ansi_frame(buf: &CellBuf, cursor: CursorPos) -> String {
    let mut out = String::with_capacity(buf.width * buf.height + 64);
    for y in 0..buf.height {
        out.push_str(&format!("\x1b[{};1H\x1b[0m", y + 1));
        let mut row = CellBuf::new(buf.width + 1, 1);
        for x in 0..buf.width {
            row.set(x as i32, 0, buf.get(x as i32, y as i32));
        }
        out.push_str(&to_ansi(&row));
    }
    if cursor.visible {
        out.push_str(&format!("\x1b[?25h\x1b[{};{}H", cursor.y + 1, cursor.x + 1));
    } else {
        out.push_str("\x1b[?25l");
    }
    out
}

/// Key modifier flags matching `charmbracelet/x/input`.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct KeyMod {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
}

impl KeyMod {
    pub const NONE: Self = Self {
        ctrl: false,
        alt: false,
        shift: false,
    };
    pub const CTRL: Self = Self {
        ctrl: true,
        alt: false,
        shift: false,
    };
    pub const ALT: Self = Self {
        ctrl: false,
        alt: true,
        shift: false,
    };
    pub const SHIFT: Self = Self {
        ctrl: false,
        alt: false,
        shift: true,
    };
}

/// Logical key codes matching Go `kabibi`'s `x/input` usage.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum KeyCode {
    Char(char),
    Enter,
    Tab,
    BackTab,
    Backspace,
    Delete,
    Insert,
    Esc,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    PageUp,
    PageDown,
    F(u8),
}

/// Canonical key press event.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyEvent {
    pub code: KeyCode,
    pub mods: KeyMod,
    pub text: String,
}

impl KeyEvent {
    pub fn char(c: char) -> Self {
        Self {
            code: KeyCode::Char(c),
            mods: KeyMod::NONE,
            text: c.to_string(),
        }
    }

    pub fn ctrl(c: char) -> Self {
        Self {
            code: KeyCode::Char(c),
            mods: KeyMod::CTRL,
            text: String::new(),
        }
    }

    pub fn alt(c: char) -> Self {
        Self {
            code: KeyCode::Char(c),
            mods: KeyMod::ALT,
            text: String::new(),
        }
    }

    pub fn special(code: KeyCode) -> Self {
        Self {
            code,
            mods: KeyMod::NONE,
            text: String::new(),
        }
    }

    pub fn with_mods(code: KeyCode, mods: KeyMod) -> Self {
        Self {
            code,
            mods,
            text: String::new(),
        }
    }
}

/// Canonical terminal input event delivered to `Widget::handle_event`.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Middle,
    Right,
    WheelUp,
    WheelDown,
    None,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum MouseKind {
    Down,
    Up,
    Drag,
    Scroll,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct MouseEvent {
    pub x: usize,
    pub y: usize,
    pub button: MouseButton,
    pub kind: MouseKind,
    pub mods: KeyMod,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Key(KeyEvent),
    Mouse(MouseEvent),
    Paste(String),
    Resize(usize, usize),
    FocusGained,
    FocusLost,
    /// Terminal OSC 10 (foreground) or OSC 11 (background) RGB color reply.
    OscTheme { is_bg: bool, color: Color },
}

/// Core layout, rendering, and event contract ported from Go `kabibi/ui/widget.go`.
pub trait Widget {
    /// Declares desired dimensions under constraints.
    fn measure(&self, c: Constraints) -> Size;

    /// Renders the widget's ANSI representation for `r`.
    fn render(&mut self, r: Rect, ctx: &RenderContext) -> String;

    /// Handles a canonical input event. Returns `true` if consumed.
    fn handle_event(&mut self, ev: &Event) -> bool;
}

/// Stateful cross-read input decoder (port of Go `oscCoalescingReader`) that buffers
/// incomplete trailing escape/CSI/OSC/bracketed-paste/UTF-8 sequences across `stdin.read` chunks.
#[derive(Default, Debug)]
pub struct InputDecoder {
    pending: Vec<u8>,
}

impl InputDecoder {
    pub fn new() -> Self {
        Self {
            pending: Vec::new(),
        }
    }

    /// Feeds a raw byte chunk and returns all complete events, retaining any incomplete
    /// trailing CSI/SS3/OSC/bracketed-paste/UTF-8 prefix for the next chunk.
    /// A lone standalone `0x1B` chunk is emitted immediately as `KeyCode::Esc` for zero-latency Esc.
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<Event> {
        if self.pending.is_empty() && bytes == [0x1B] {
            return vec![Event::Key(KeyEvent::special(KeyCode::Esc))];
        }
        self.pending.extend_from_slice(bytes);
        let (events, consumed) = decode_events_impl(&self.pending, false);
        if consumed > 0 {
            self.pending.drain(..consumed);
        }
        events
    }

    /// Flushes any buffered trailing bytes (e.g. a lone `Esc` key when no follow-up byte arrived).
    pub fn flush(&mut self) -> Vec<Event> {
        if self.pending.is_empty() {
            return Vec::new();
        }
        let (events, consumed) = decode_events_impl(&self.pending, true);
        if consumed >= self.pending.len() {
            self.pending.clear();
        } else if consumed > 0 {
            self.pending.drain(..consumed);
        }
        events
    }
}

/// Decodes a complete raw byte slice into canonical `Event`s,
/// supporting VT/ANSI CSI/SS3 sequences, Kitty keyboard CSI-u, Alt+key,
/// bracketed paste (`\x1b[200~...\x1b[201~`), OSC 10/11 replies, and UTF-8.
pub fn decode_events(bytes: &[u8]) -> Vec<Event> {
    let (events, _) = decode_events_impl(bytes, true);
    events
}

fn parse_osc_theme(body: &[u8]) -> Option<Event> {
    let s = core::str::from_utf8(body).ok()?;
    let (code, rest) = s.split_once(';')?;
    let is_bg = match code {
        "10" => false,
        "11" => true,
        _ => return None,
    };
    let rgb = rest.strip_prefix("rgb:")?;
    let mut parts = rgb.split('/');
    let parse_chan = |p: &str| -> Option<u8> {
        let v = u16::from_str_radix(p, 16).ok()?;
        Some(if p.len() >= 4 { (v >> 8) as u8 } else { v as u8 })
    };
    let r = parse_chan(parts.next()?)?;
    let g = parse_chan(parts.next()?)?;
    let b = parse_chan(parts.next()?)?;
    Some(Event::OscTheme {
        is_bg,
        color: Color::rgb(r, g, b),
    })
}

fn utf8_expected_len(first: u8) -> usize {
    if (0xC2..=0xDF).contains(&first) {
        2
    } else if (0xE0..=0xEF).contains(&first) {
        3
    } else if (0xF0..=0xF4).contains(&first) {
        4
    } else {
        1
    }
}

fn decode_events_impl(bytes: &[u8], flush_incomplete: bool) -> (Vec<Event>, usize) {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b == 0x1B {
            if i + 1 >= bytes.len() {
                if !flush_incomplete {
                    break;
                }
                out.push(Event::Key(KeyEvent::special(KeyCode::Esc)));
                i += 1;
                continue;
            }
            let next = bytes[i + 1];
            // Bracketed paste: \x1b[200~ ... \x1b[201~
            if bytes[i..].starts_with(b"\x1b[200~") {
                let start = i + 6;
                if let Some(rel_end) = find_subslice(&bytes[start..], b"\x1b[201~") {
                    let pasted = String::from_utf8_lossy(&bytes[start..start + rel_end]).into_owned();
                    out.push(Event::Paste(pasted));
                    i = start + rel_end + 6;
                    continue;
                }
                if !flush_incomplete {
                    break;
                }
            }
            // OSC sequence (\x1b]...(\x07|\x1b\\)): parse OSC 10/11 theme replies, consume others.
            if next == b']' {
                let start = i + 2;
                let mut j = start;
                let mut terminated = false;
                let mut end_body = start;
                while j < bytes.len() {
                    if bytes[j] == 0x07 {
                        end_body = j;
                        j += 1;
                        terminated = true;
                        break;
                    }
                    if bytes[j] == 0x1B && j + 1 < bytes.len() && bytes[j + 1] == b'\\' {
                        end_body = j;
                        j += 2;
                        terminated = true;
                        break;
                    }
                    j += 1;
                }
                if !terminated {
                    if !flush_incomplete {
                        break;
                    }
                    i = bytes.len();
                    continue;
                }
                if let Some(ev) = parse_osc_theme(&bytes[start..end_body]) {
                    out.push(ev);
                }
                i = j;
                continue;
            }
            // CSI sequence: \x1b[ ...
            if next == b'[' {
                let start = i + 2;
                let mut end = start;
                while end < bytes.len() && !(0x40..=0x7E).contains(&bytes[end]) {
                    end += 1;
                }
                if end < bytes.len() {
                    let params = &bytes[start..end];
                    let final_b = bytes[end];
                    if let Some(ev) = parse_csi_event(params, final_b) {
                        out.push(ev);
                    }
                    i = end + 1;
                    continue;
                }
                if !flush_incomplete {
                    break;
                }
                out.push(Event::Key(KeyEvent::special(KeyCode::Esc)));
                i += 1;
                continue;
            }
            // SS3 sequence: \x1bO <ch>
            if next == b'O' {
                if i + 2 >= bytes.len() {
                    if !flush_incomplete {
                        break;
                    }
                } else {
                    let code = match bytes[i + 2] {
                        b'A' => Some(KeyCode::Up),
                        b'B' => Some(KeyCode::Down),
                        b'C' => Some(KeyCode::Right),
                        b'D' => Some(KeyCode::Left),
                        b'H' => Some(KeyCode::Home),
                        b'F' => Some(KeyCode::End),
                        b'P' => Some(KeyCode::F(1)),
                        b'Q' => Some(KeyCode::F(2)),
                        b'R' => Some(KeyCode::F(3)),
                        b'S' => Some(KeyCode::F(4)),
                        _ => None,
                    };
                    if let Some(c) = code {
                        out.push(Event::Key(KeyEvent::special(c)));
                        i += 3;
                        continue;
                    }
                }
            }
            // Alt + printable ASCII or Ctrl
            if (0x20..=0x7E).contains(&next) {
                out.push(Event::Key(KeyEvent::alt(next as char)));
                i += 2;
                continue;
            }
            if next == 0x7F || next == 0x08 {
                out.push(Event::Key(KeyEvent::with_mods(
                    KeyCode::Backspace,
                    KeyMod::ALT,
                )));
                i += 2;
                continue;
            }
            out.push(Event::Key(KeyEvent::special(KeyCode::Esc)));
            i += 1;
            continue;
        }

        match b {
            0x00 => {
                out.push(Event::Key(KeyEvent::ctrl(' ')));
                i += 1;
            }
            b'\r' | b'\n' => {
                out.push(Event::Key(KeyEvent::special(KeyCode::Enter)));
                i += 1;
            }
            b'\t' => {
                out.push(Event::Key(KeyEvent::special(KeyCode::Tab)));
                i += 1;
            }
            0x7F | 0x08 => {
                out.push(Event::Key(KeyEvent::special(KeyCode::Backspace)));
                i += 1;
            }
            0x01..=0x1A => {
                let ch = (b'a' + (b - 1)) as char;
                out.push(Event::Key(KeyEvent::ctrl(ch)));
                i += 1;
            }
            0x1D => {
                out.push(Event::Key(KeyEvent::ctrl(']')));
                i += 1;
            }
            0x20..=0x7E => {
                out.push(Event::Key(KeyEvent::char(b as char)));
                i += 1;
            }
            _ => {
                let expected = utf8_expected_len(b);
                if expected > 1 && i + expected > bytes.len() && !flush_incomplete {
                    break;
                }
                if let Ok(s) = core::str::from_utf8(&bytes[i..]) {
                    if let Some(ch) = s.chars().next() {
                        out.push(Event::Key(KeyEvent::char(ch)));
                        i += ch.len_utf8();
                        continue;
                    }
                }
                i += 1;
            }
        }
    }
    (out, i)
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn parse_csi_mods(mod_param: usize) -> KeyMod {
    if mod_param <= 1 {
        return KeyMod::NONE;
    }
    let bits = mod_param - 1;
    KeyMod {
        shift: (bits & 1) != 0,
        alt: (bits & 2) != 0,
        ctrl: (bits & 4) != 0,
    }
}

fn parse_csi_event(params: &[u8], final_b: u8) -> Option<Event> {
    let s = core::str::from_utf8(params).ok()?;
    match final_b {
        b'I' => return Some(Event::FocusGained),
        b'O' => return Some(Event::FocusLost),
        b'Z' => return Some(Event::Key(KeyEvent::special(KeyCode::BackTab))),
        _ => {}
    }

    // SGR mouse event: `\x1b[<btn;col;rowM` (press/scroll/drag) or `m` (release)
    if (final_b == b'M' || final_b == b'm') && s.starts_with('<') {
        let mut parts = s[1..].split(';');
        let cb = parts.next()?.parse::<usize>().ok()?;
        let col = parts.next()?.parse::<usize>().ok()?;
        let row = parts.next()?.parse::<usize>().ok()?;
        let mods = KeyMod {
            shift: (cb & 4) != 0,
            alt: (cb & 8) != 0,
            ctrl: (cb & 16) != 0,
        };
        let is_drag = (cb & 32) != 0;
        let is_wheel = (cb & 64) != 0;
        let btn_bits = cb & 3;
        let (button, kind) = if is_wheel {
            let b = match btn_bits {
                0 => MouseButton::WheelUp,
                1 => MouseButton::WheelDown,
                _ => MouseButton::None,
            };
            (b, MouseKind::Scroll)
        } else {
            let b = match btn_bits {
                0 => MouseButton::Left,
                1 => MouseButton::Middle,
                2 => MouseButton::Right,
                _ => MouseButton::None,
            };
            let k = if final_b == b'm' {
                MouseKind::Up
            } else if is_drag {
                MouseKind::Drag
            } else {
                MouseKind::Down
            };
            (b, k)
        };
        return Some(Event::Mouse(MouseEvent {
            x: col.saturating_sub(1),
            y: row.saturating_sub(1),
            button,
            kind,
            mods,
        }));
    }

    // Kitty CSI-u format: `codepoint[:shifted[:base]][;mods[:event_type]]u`
    if final_b == b'u' {
        let mut parts = s.split(';');
        let key_part = parts.next().unwrap_or("");
        let mod_part = parts.next().unwrap_or("1");
        let mod_num = mod_part
            .split(':')
            .next()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(1);
        // Ignore key release events (`:3`)
        if mod_part.split(':').nth(1) == Some("3") {
            return None;
        }
        let mods = parse_csi_mods(mod_num);
        let mut kp = key_part.split(':');
        let primary_cp = kp.next().and_then(|v| v.parse::<u32>().ok())?;
        let shifted_cp = kp.next().and_then(|v| v.parse::<u32>().ok());
        let base_cp = kp.next().and_then(|v| v.parse::<u32>().ok());
        // On non-ASCII layouts with Ctrl/Alt modifiers, fall back to the Kitty base layout key.
        let effective_cp = if (mods.ctrl || mods.alt) && primary_cp > 0x7F {
            base_cp.unwrap_or(primary_cp)
        } else {
            primary_cp
        };
        let code = match effective_cp {
            9 => {
                if mods.shift {
                    KeyCode::BackTab
                } else {
                    KeyCode::Tab
                }
            }
            13 => KeyCode::Enter,
            27 => KeyCode::Esc,
            127 => KeyCode::Backspace,
            _ => KeyCode::Char(char::from_u32(effective_cp)?),
        };
        let text = match code {
            KeyCode::Char(c) if !mods.ctrl && !mods.alt => {
                if mods.shift {
                    shifted_cp
                        .and_then(char::from_u32)
                        .unwrap_or(c)
                        .to_string()
                } else {
                    c.to_string()
                }
            }
            _ => String::new(),
        };
        return Some(Event::Key(KeyEvent { code, mods, text }));
    }

    let mut nums = s.split(';').map(|p| p.parse::<usize>().unwrap_or(0));
    let p0 = nums.next().unwrap_or(0);
    let p1 = nums.next().unwrap_or(1);
    let p2 = nums.next();
    let mods = parse_csi_mods(p1);

    // xterm modifyOtherKeys: `\x1b[27;<mods>;<codepoint>~`
    if final_b == b'~' && p0 == 27 {
        if let Some(cp) = p2.and_then(|v| u32::try_from(v).ok()) {
            let code = match cp {
                9 => {
                    if mods.shift {
                        KeyCode::BackTab
                    } else {
                        KeyCode::Tab
                    }
                }
                13 => KeyCode::Enter,
                27 => KeyCode::Esc,
                127 => KeyCode::Backspace,
                _ => KeyCode::Char(char::from_u32(cp)?),
            };
            return Some(Event::Key(KeyEvent::with_mods(code, mods)));
        }
    }

    let code = match final_b {
        b'A' => KeyCode::Up,
        b'B' => KeyCode::Down,
        b'C' => KeyCode::Right,
        b'D' => KeyCode::Left,
        b'H' => KeyCode::Home,
        b'F' => KeyCode::End,
        b'P' => KeyCode::F(1),
        b'Q' => KeyCode::F(2),
        b'R' => KeyCode::F(3),
        b'S' => KeyCode::F(4),
        b'~' => match p0 {
            1 | 7 => KeyCode::Home,
            2 => KeyCode::Insert,
            3 => KeyCode::Delete,
            4 | 8 => KeyCode::End,
            5 => KeyCode::PageUp,
            6 => KeyCode::PageDown,
            11 => KeyCode::F(1),
            12 => KeyCode::F(2),
            13 => KeyCode::F(3),
            14 => KeyCode::F(4),
            15 => KeyCode::F(5),
            17 => KeyCode::F(6),
            18 => KeyCode::F(7),
            19 => KeyCode::F(8),
            20 => KeyCode::F(9),
            21 => KeyCode::F(10),
            23 => KeyCode::F(11),
            24 => KeyCode::F(12),
            _ => return None,
        },
        _ => return None,
    };

    Some(Event::Key(KeyEvent::with_mods(code, mods)))
}
