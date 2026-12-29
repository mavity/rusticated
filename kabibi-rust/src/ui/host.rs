//! Owning bottom-gravity terminal `Host` ported from Go `kabibi/ui/host.go`.
//!
//! Owns the root `Widget`, double-buffered `CellBuf`s, relative-cursor span diffing,
//! scrollback archival, and strictly async TTY event loop (zero alternate screen,
//! zero `\x1b[2J`, zero blocking I/O).

use crate::ui::terminal::{
    CHAR_SOFT_WRAP, Cell, CellBuf, CursorPos, Rect, Terminal, from_ansi, new_sub_buf,
    swap_buf_cells, to_ansi,
};
use crate::ui::widget::{Constraints, Event, HostHandle, RenderContext, Theme, Widget};

/// Owns the root `Widget`, double-buffered frame engine, and terminal state.
pub struct Host<W: Widget> {
    pub root: W,
    pub handle: HostHandle,
    pub theme: Theme,
    frame_vt: Terminal,
    curr_buf: CellBuf,
    prev_buf: CellBuf,
    cursor_x: usize,
    cursor_y: usize,
    cursor_visible: bool,
    prev_cursor_x: usize,
    prev_cursor_y: usize,
    prev_cursor_visible: bool,
    has_rendered_once: bool,
    alloc_height: usize,
}

impl<W: Widget> Host<W> {
    /// Creates a new `Host` bound to `root` and `handle`.
    pub fn new(root: W, handle: HostHandle) -> Self {
        Self {
            root,
            handle,
            theme: Theme::default(),
            frame_vt: Terminal::new(80, 24),
            curr_buf: CellBuf::new(0, 0),
            prev_buf: CellBuf::new(0, 0),
            cursor_x: 0,
            cursor_y: 0,
            cursor_visible: false,
            prev_cursor_x: 0,
            prev_cursor_y: 0,
            prev_cursor_visible: false,
            has_rendered_once: false,
            alloc_height: 0,
        }
    }

    /// Returns a `RenderContext` for rendering the root widget.
    pub fn render_context(&self) -> RenderContext {
        RenderContext {
            focused: true,
            host: self.handle.clone(),
            theme: self.theme,
        }
    }

    /// Updates `self.theme` from a terminal OSC 10 (fg) or OSC 11 (bg) RGB reply.
    pub fn apply_osc_theme(&mut self, is_bg: bool, color: crate::ui::terminal::Color) {
        if is_bg {
            self.theme.default_background = color;
            self.theme.has_default_bg = true;
        } else {
            self.theme.default_foreground = color;
            self.theme.has_default_fg = true;
        }
        self.handle.invalidate();
    }

    /// Delivers an input `Event` to the root widget, returning `true` if a redraw is needed.
    pub fn handle_event(&mut self, ev: &Event) -> bool {
        if let Event::OscTheme { is_bg, color } = *ev {
            self.apply_osc_theme(is_bg, color);
            return true;
        }
        let consumed = self.root.handle_event(ev);
        if consumed {
            self.handle.invalidate();
        }
        consumed
    }

    /// Drains any pending dispatch callbacks from the host inbox.
    pub fn drain_dispatches(&mut self) -> bool {
        let callbacks: Vec<Box<dyn FnOnce()>> = self
            .handle
            .with_inbox_mut(|inbox| inbox.dispatches.drain(..).collect());
        let had_any = !callbacks.is_empty();
        for cb in callbacks {
            cb();
        }
        had_any
    }

    /// Renders the root widget into an exact-extent `CellBuf` + `CursorPos`
    /// (matches Go `Host.renderRootFrame`).
    pub fn render_root_frame(&mut self, width: usize, height: usize) -> (CellBuf, CursorPos) {
        let ctx = self.render_context();
        let rendered_ansi = self.root.render(
            Rect {
                x: 0,
                y: 0,
                w: width as i32,
                h: height as i32,
            },
            &ctx,
        );
        let (frame, cursor, extent) =
            self.frame_vt
                .render_ansi_for_composition(&rendered_ansi, width, height);
        let clamped = extent.min(height);
        let mut buf = CellBuf::new(width, clamped);
        let count = clamped * width;
        if count > 0 {
            buf.cells_mut()[..count].clone_from_slice(&frame.cells()[..count]);
        }
        (buf, cursor)
    }

    /// Runs one full `Measure -> Render -> Diff` frame cycle and returns the exact
    /// ANSI bytes to write to stdout (matches Go `Host.runFrame`).
    pub fn run_frame(&mut self, width: usize, height: usize) -> String {
        if width == 0 || height == 0 {
            return String::new();
        }

        // Clear dirty flag before rendering so Render() can re-mark if needed.
        self.handle.with_inbox_mut(|inbox| inbox.dirty = false);

        let _ = self.root.measure(Constraints {
            max_w: width,
            max_h: height,
        });
        let (rendered, cursor) = self.render_root_frame(width, height);
        self.cursor_x = cursor.x;
        self.cursor_y = cursor.y;
        self.cursor_visible = cursor.visible;

        let occ_h = rendered.height.clamp(1, height);
        if self.alloc_height == 0 && self.curr_buf.height > 0 && !self.has_rendered_once {
            self.alloc_height = self.curr_buf.height;
        }
        let prev_alloc = self.alloc_height;
        if occ_h > self.alloc_height {
            self.alloc_height = occ_h;
        }
        if self.alloc_height > height {
            self.alloc_height = height;
        }
        let mut buf_h = self.alloc_height.max(occ_h);

        let mut out = String::new();
        // Drain any pending OSC 52 clipboard writes before any scrollback early return.
        let clip_items: Vec<String> = self
            .handle
            .with_inbox_mut(|inbox| inbox.clipboard.drain(..).collect());
        for text in clip_items {
            out.push_str("\x1b]52;c;");
            out.push_str(&base64_encode(text.as_bytes()));
            out.push('\x07');
        }

        let sb_lines: Vec<String> = self
            .handle
            .with_inbox_mut(|inbox| inbox.scrollback.drain(..).collect());
        if !sb_lines.is_empty() {
            out.push_str(&self.flush_scrollback_and_frame(width, occ_h, buf_h, &rendered, &sb_lines));
            return out;
        }
        let width_changed = self.curr_buf.width != width;
        let mut force_full = !self.has_rendered_once || width_changed;

        if width_changed {
            buf_h = occ_h;
            self.alloc_height = occ_h;
            self.curr_buf = CellBuf::new(width, buf_h);
            self.prev_buf = CellBuf::new(width, buf_h);
        } else if self.curr_buf.height != buf_h {
            let new_curr = CellBuf::new(width, buf_h);
            let mut new_prev = CellBuf::new(width, buf_h);
            if self.has_rendered_once && self.prev_buf.width == width {
                let copy_rows = self.prev_buf.height.min(buf_h);
                if prev_alloc > 0 && buf_h > prev_alloc {
                    let extra_rows = buf_h - prev_alloc;
                    let last_old_row = prev_alloc - 1;
                    append_relative_row(&mut out, self.prev_cursor_y, last_old_row);
                    out.push_str("\x1b[0m");
                    for _ in 0..extra_rows {
                        out.push_str("\r\n");
                    }
                    self.prev_cursor_y = buf_h - 1;
                }
                if !(buf_h == height && prev_alloc > 0 && prev_alloc < height) {
                    let n = copy_rows * width;
                    new_prev.cells_mut()[..n].clone_from_slice(&self.prev_buf.cells()[..n]);
                } else {
                    force_full = true;
                }
            }
            self.curr_buf = new_curr;
            self.prev_buf = new_prev;
        } else {
            let blank = CellBuf::new(width, buf_h);
            self.curr_buf.cells_mut().clone_from_slice(blank.cells());
        }

        let copy_cells = occ_h * width;
        if copy_cells > 0 {
            self.curr_buf.cells_mut()[..copy_cells]
                .clone_from_slice(&rendered.cells()[..copy_cells]);
        }

        let (mut line_min, mut line_max, mut changed) = self.span_detect();
        if force_full {
            line_min = 0;
            line_max = buf_h.saturating_sub(1);
            changed = true;
        }
        let cursor_changed = force_full
            || self.cursor_x != self.prev_cursor_x
            || self.cursor_y != self.prev_cursor_y
            || self.cursor_visible != self.prev_cursor_visible;

        if !changed && !cursor_changed {
            return out;
        }

        if changed {
            out.push_str(&self.emit_dirty_region(line_min, line_max));
            swap_buf_cells(&mut self.curr_buf, &mut self.prev_buf);
        } else {
            out.push_str(&self.emit_cursor_only());
        }

        self.prev_cursor_x = self.cursor_x;
        self.prev_cursor_y = self.cursor_y;
        self.prev_cursor_visible = self.cursor_visible;
        self.has_rendered_once = true;
        out
    }

    /// Returns the clean exit sequence matching Go `Host.runCore` defer block.
    pub fn finish_exit(&self) -> String {
        let mut out = String::new();
        if self.has_rendered_once {
            out.push_str("\x1b[0m\r\n\x1b[2K\x1b[J\x1b[?25h");
        }
        out.push_str("\x1b[<1u\x1b[?2004l\x1b[?1006l\x1b[?1000l");
        out
    }

    /// Returns the startup terminal setup sequence (bracketed paste + Kitty flags 29 matching Go `host.go:29-32`).
    pub fn startup_sequence(&self) -> &'static str {
        "\x1b[?1006l\x1b[?1000l\x1b[?2004h\x1b[>29u"
    }

    /// Returns the current visible `prev_buf` snapshot (useful for snapshot assertions).
    pub fn last_buffer(&self) -> &CellBuf {
        &self.prev_buf
    }

    fn span_detect(&self) -> (usize, usize, bool) {
        let curr = self.curr_buf.cells();
        let prev = self.prev_buf.cells();
        let n = curr.len();
        if n == 0 || prev.len() != n {
            if n > 0 {
                return (0, self.curr_buf.height.saturating_sub(1), true);
            }
            return (0, 0, false);
        }
        let Some(i_min) = curr.iter().zip(prev.iter()).position(|(a, b)| a != b) else {
            return (0, 0, false);
        };
        let i_max = curr
            .iter()
            .zip(prev.iter())
            .rposition(|(a, b)| a != b)
            .unwrap_or(i_min);
        let w = self.curr_buf.width.max(1);
        (i_min / w, i_max / w, true)
    }

    fn emit_dirty_region(&self, line_min: usize, line_max: usize) -> String {
        let from_row = if self.has_rendered_once {
            self.prev_cursor_y
        } else {
            0
        };
        let sub_h = line_max - line_min + 1;
        let mut sub_buf = new_sub_buf(&self.curr_buf, line_min, sub_h);
        if sub_buf.width > 0 {
            for y in 0..sub_h {
                let x = (sub_buf.width - 1) as i32;
                let c = sub_buf.get(x, y as i32);
                if c.style.has_attribute(CHAR_SOFT_WRAP) {
                    let clean = Cell {
                        grapheme: c.grapheme,
                        style: c.style.remove_attribute(CHAR_SOFT_WRAP),
                    };
                    sub_buf.set(x, y as i32, clean);
                }
            }
        }
        let sub_ansi = to_ansi(&sub_buf);

        let mut sb = String::with_capacity(sub_ansi.len() + 80);
        sb.push_str("\x1b[?2026h");
        append_relative_row(&mut sb, from_row, line_min);
        sb.push_str("\x1b[0m\x1b[2K");
        sb.push_str(&sub_ansi);
        append_cursor_pos(
            &mut sb,
            line_max,
            self.cursor_x,
            self.cursor_y,
            self.cursor_visible,
        );
        sb.push_str("\x1b[?2026l");
        sb
    }

    fn emit_cursor_only(&self) -> String {
        let from_row = if self.has_rendered_once {
            self.prev_cursor_y
        } else {
            0
        };
        let mut sb = String::new();
        append_cursor_pos(
            &mut sb,
            from_row,
            self.cursor_x,
            self.cursor_y,
            self.cursor_visible,
        );
        sb
    }

    fn flush_scrollback_and_frame(
        &mut self,
        w: usize,
        occ_h: usize,
        buf_h: usize,
        rendered: &CellBuf,
        lines: &[String],
    ) -> String {
        let mut normalized: Vec<String> = Vec::new();
        for raw in lines {
            let clean = raw.replace("\r\n", "\n");
            let trimmed = clean.strip_suffix('\n').unwrap_or(&clean);
            for part in trimmed.split('\n') {
                normalized.push(part.to_string());
            }
        }
        let refs: Vec<&str> = normalized.iter().map(|s| s.as_str()).collect();
        let scroll_buf = from_ansi(&refs, w);

        self.curr_buf = CellBuf::new(w, buf_h);
        self.prev_buf = CellBuf::new(w, buf_h);
        let n = occ_h * w;
        if n > 0 {
            self.curr_buf.cells_mut()[..n].clone_from_slice(&rendered.cells()[..n]);
        }

        let mut out = String::new();
        if self.has_rendered_once && self.prev_cursor_y > 0 {
            out.push_str(&format!("\x1b[{}A", self.prev_cursor_y));
        }
        if scroll_buf.height > 0 {
            out.push_str("\x1b[0m\r\x1b[2K\x1b[J");
            out.push_str(&to_ansi(&scroll_buf));
            out.push_str("\r\n");
        }

        self.has_rendered_once = false;
        out.push_str(&self.emit_dirty_region(0, buf_h.saturating_sub(1)));
        self.prev_buf
            .cells_mut()
            .clone_from_slice(self.curr_buf.cells());
        self.prev_cursor_x = self.cursor_x;
        self.prev_cursor_y = self.cursor_y;
        self.prev_cursor_visible = self.cursor_visible;
        self.has_rendered_once = true;
        out
    }
}

fn append_relative_row(sb: &mut String, from_row: usize, to_row: usize) {
    if to_row < from_row {
        sb.push_str(&format!("\x1b[{}A", from_row - to_row));
    } else if to_row > from_row {
        sb.push_str(&format!("\x1b[{}B", to_row - from_row));
    }
    sb.push('\r');
}

fn append_cursor_pos(
    sb: &mut String,
    from_row: usize,
    cursor_x: usize,
    cursor_y: usize,
    cursor_visible: bool,
) {
    append_relative_row(sb, from_row, cursor_y);
    if cursor_x > 0 {
        sb.push_str(&format!("\x1b[{cursor_x}C"));
    }
    if cursor_visible {
        sb.push_str("\x1b[?25h");
    } else {
        sb.push_str("\x1b[?25l");
    }
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}
