//! Bottom-gravity inline compositor implementing the three equations from
//! `kabibi/docs/ui.md`:
//!
//! 1. Monotonic scrollback ejection watermark `E`.
//! 2. Occupied vs. allocated canvas height (`H_occ` vs `H_alloc`) with gap-first gravity.
//! 3. Single dirty-row span diff using strictly relative vertical cursor motion.

use crate::ui::cellbuf::{CellBuf, to_ansi};
use crate::ui::widget::CursorPos;

/// ANSI byte output produced by one [`Host::render_frame`] tick.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FrameOutput {
    /// Rows permanently ejected into native terminal scrollback (emitted once).
    pub scrollback: String,
    /// Minimal relative-cursor diff update for the active canvas.
    pub active: String,
    /// Updated monotonic scrollback watermark `E`.
    pub ejected_watermark: usize,
    /// Current allocated canvas height `H_alloc`.
    pub alloc_height: usize,
    /// Current occupied height `H_occ`.
    pub occ_height: usize,
}

/// Bottom-gravity inline terminal host with zero alternate-screen switching.
#[derive(Debug)]
pub struct Host {
    /// Terminal width in columns.
    pub width: usize,
    /// Terminal height in rows.
    pub height: usize,
    /// Monotonic watermark `E` of visual block rows already ejected to scrollback.
    pub ejected_watermark: usize,
    /// Previous allocated canvas height `H_alloc_prev`.
    pub alloc_height: usize,
    /// Previous cursor row relative to the active canvas top.
    prev_cursor_y: usize,
    /// Previously committed canvas buffer.
    prev_buf: CellBuf,
    /// Working buffer for the current frame (swapped with `prev_buf` in O(1)).
    curr_buf: CellBuf,
}

impl Host {
    /// Creates a new bottom-gravity host anchored at the current cursor row.
    pub fn new(width: usize, height: usize) -> Self {
        let w = width.max(1);
        let h = height.max(1);
        Self {
            width: w,
            height: h,
            ejected_watermark: 0,
            alloc_height: 0,
            prev_cursor_y: 0,
            prev_buf: CellBuf::new(w, 0),
            curr_buf: CellBuf::new(w, 0),
        }
    }

    /// Resizes the viewport without jumping to alternate screen.
    pub fn resize(&mut self, width: usize, height: usize) {
        self.width = width.max(1);
        self.height = height.max(1);
        self.alloc_height = self.alloc_height.min(self.height);
        self.prev_cursor_y = self.prev_cursor_y.min(self.alloc_height.saturating_sub(1));
        self.prev_buf = CellBuf::new(self.width, 0);
        self.curr_buf = CellBuf::new(self.width, 0);
    }

    /// Computes the three bottom-gravity equations and emits scrollback + active span diff.
    ///
    /// - `blocks_buf`: all visual rows of history/active blocks at width `self.width`.
    /// - `chrome_buf`: bottom-pinned interactive chrome (`PromptInput` + reserved footer row).
    /// - `chrome_cursor`: cursor position relative to `chrome_buf`.
    pub fn render_frame(
        &mut self,
        blocks_buf: &CellBuf,
        chrome_buf: &CellBuf,
        chrome_cursor: CursorPos,
    ) -> FrameOutput {
        let h_term = self.height;
        let h_blocks = blocks_buf.height;
        let h_chrome = chrome_buf.height.min(h_term);
        let h_budget = h_term.saturating_sub(h_chrome);

        // Equation 1: monotonic watermark advance (eject only when overflowing H_term).
        let needed_eject = h_blocks.saturating_sub(h_budget);
        let e_next = self.ejected_watermark.max(needed_eject);
        let mut scrollback = String::new();
        if e_next > self.ejected_watermark {
            let count = e_next - self.ejected_watermark;
            scrollback = to_ansi(blocks_buf.sub_buf(self.ejected_watermark, count));
            self.ejected_watermark = e_next;
        }

        // Equation 2: occupied vs. allocated canvas height (gap-first downward gravity).
        let h_unejected = h_blocks.saturating_sub(e_next).min(h_budget);
        let h_occ = h_unejected + h_chrome;
        let h_alloc = h_term.min(self.alloc_height.max(h_occ));

        self.curr_buf = CellBuf::new(self.width, h_alloc);
        if h_unejected > 0 {
            let start = e_next.min(h_blocks);
            for i in 0..h_unejected {
                let sy = start + i;
                if sy >= h_blocks {
                    break;
                }
                for x in 0..self.width.min(blocks_buf.width) {
                    if let Some(&cell) = blocks_buf.get(x, sy) {
                        self.curr_buf.set(x, i, cell);
                    }
                }
            }
        }
        if h_chrome > 0 {
            self.curr_buf.blit(chrome_buf, 0, h_unejected);
        }

        // Equation 3: single dirty-row span diff + relative vertical cursor motion.
        let mut line_min: Option<usize> = None;
        let mut line_max = 0usize;
        for y in 0..h_alloc {
            let same = y < self.prev_buf.height && self.curr_buf.rows_equal(y, &self.prev_buf, y);
            if !same {
                if line_min.is_none() {
                    line_min = Some(y);
                }
                line_max = y;
            }
        }

        let target_cursor_y = (h_unejected + chrome_cursor.y).min(h_alloc.saturating_sub(1));
        let target_cursor_x = chrome_cursor.x.min(self.width.saturating_sub(1));

        let mut active = String::new();
        // When scrollback rows were emitted prior to `active`, the terminal cursor
        // advanced to the bottom of the scrollback region; reset relative tracking
        // to the start of the active canvas rather than the stale `prev_cursor_y`.
        let effective_prev_y = if !scrollback.is_empty() {
            0
        } else {
            self.prev_cursor_y
        };
        if let Some(min_y) = line_min {
            let mut cur_y = effective_prev_y;
            active.push('\r');
            if cur_y > min_y {
                active.push_str(&format!("\x1b[{}A", cur_y - min_y));
            } else if cur_y < min_y {
                active.push_str(&format!("\x1b[{}B", min_y - cur_y));
            }
            active.push('\r');

            let span_rows = line_max - min_y + 1;
            active.push_str(&to_ansi(self.curr_buf.sub_buf(min_y, span_rows)));

            // If the last row of the dirty span is soft-wrapped, `to_ansi` omits `\r\n`,
            // so the cursor stays on `line_max` instead of advancing to `line_max + 1`.
            let last_soft_wrap = self.width > 0
                && self
                    .curr_buf
                    .get(self.width - 1, line_max)
                    .map(|c| c.style.is_soft_wrap())
                    .unwrap_or(false);
            cur_y = if last_soft_wrap { line_max } else { min_y + span_rows };

            active.push('\r');
            if cur_y > target_cursor_y {
                active.push_str(&format!("\x1b[{}A", cur_y - target_cursor_y));
            } else if cur_y < target_cursor_y {
                active.push_str(&format!("\x1b[{}B", target_cursor_y - cur_y));
            }
            active.push('\r');
            if target_cursor_x > 0 {
                active.push_str(&format!("\x1b[{}C", target_cursor_x));
            }
        } else if target_cursor_y != effective_prev_y {
            if effective_prev_y > target_cursor_y {
                active.push_str(&format!("\x1b[{}A", effective_prev_y - target_cursor_y));
            } else {
                active.push_str(&format!("\x1b[{}B", target_cursor_y - effective_prev_y));
            }
            active.push('\r');
            if target_cursor_x > 0 {
                active.push_str(&format!("\x1b[{}C", target_cursor_x));
            }
        }

        if chrome_cursor.visible {
            active.push_str("\x1b[?25h");
        } else {
            active.push_str("\x1b[?25l");
        }

        core::mem::swap(&mut self.prev_buf, &mut self.curr_buf);
        self.alloc_height = h_alloc;
        self.prev_cursor_y = target_cursor_y;

        FrameOutput {
            scrollback,
            active,
            ejected_watermark: self.ejected_watermark,
            alloc_height: self.alloc_height,
            occ_height: h_occ,
        }
    }
}
