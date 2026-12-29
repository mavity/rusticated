use crate::ui::cellbuf::{
    CellBuf, STYLE_SOFT_WRAP, STYLE_WIDE_CONTINUATION, Style, classify_soft_wraps, to_ansi,
};
use crate::ui::dialog::{Frame, Grid, GridChild, Track, squeeze_auto_tracks, stable_dialog_width};
use crate::ui::host::Host;
use crate::ui::widget::{
    CursorPos, Event, KeyCode, KeyEvent, KeyMod, Rect, RenderContext, Widget,
};
use crate::ui::widgets::{Button, ButtonRow, Checkbox, Label, ProgressBar, TextInput};

#[test]
fn test_cellbuf_wide_char_and_to_ansi() {
    let mut buf = CellBuf::new(6, 1);
    let end = buf.write_str(0, 0, "界a", Style::default());
    assert_eq!(end, 3);
    assert_eq!(buf.get(0, 0).map(|c| c.ch), Some('界'));
    assert!(
        buf.get(1, 0)
            .map(|c| (c.style.flags & STYLE_WIDE_CONTINUATION) != 0)
            .unwrap_or(false)
    );
    assert_eq!(buf.get(2, 0).map(|c| c.ch), Some('a'));

    let ansi = to_ansi(buf.sub_buf(0, 1));
    assert!(ansi.contains("界a"));
    assert!(ansi.ends_with("\x1b[K\r\n"));
}

#[test]
fn test_soft_wrap_classification_and_serialization() {
    // P1: alphanumeric across boundary -> soft wrap.
    let mut buf = CellBuf::new(4, 2);
    buf.write_str(0, 0, "abcd", Style::default());
    buf.write_str(0, 1, "efgh", Style::default());
    classify_soft_wraps(&mut buf);
    assert!(buf.get(3, 0).map(|c| c.style.is_soft_wrap()).unwrap_or(false));
    let ansi = to_ansi(buf.sub_buf(0, 1));
    assert!(!ansi.contains("\x1b[K"), "soft-wrapped row must omit EL: {ansi:?}");
    assert!(!ansi.contains("\r\n"), "soft-wrapped row must omit CRLF: {ansi:?}");

    // Hard break: bullet list prefix on next row.
    let mut bullet = CellBuf::new(5, 2);
    bullet.write_str(0, 0, "hello", Style::default());
    bullet.write_str(0, 1, "- foo", Style::default());
    classify_soft_wraps(&mut bullet);
    assert!(!bullet.get(4, 0).map(|c| c.style.is_soft_wrap()).unwrap_or(true));

    // Hard break: box drawing character.
    let mut boxed = CellBuf::new(4, 2);
    boxed.write_str(0, 0, "abc│", Style::default());
    boxed.write_str(0, 1, "defg", Style::default());
    classify_soft_wraps(&mut boxed);
    assert!(!boxed.get(3, 0).map(|c| c.style.is_soft_wrap()).unwrap_or(true));

    // Exception: digit.digit across wrap stays soft.
    let mut pi = CellBuf::new(4, 2);
    pi.write_str(0, 0, "x=3.", Style::default());
    pi.write_str(0, 1, "1415", Style::default());
    classify_soft_wraps(&mut pi);
    assert!(
        pi.get(3, 0)
            .map(|c| (c.style.flags & STYLE_SOFT_WRAP) != 0)
            .unwrap_or(false)
    );
}

#[test]
fn test_host_bottom_gravity_watermark_and_slack_gap() {
    let mut host = Host::new(10, 6);
    let chrome2 = CellBuf::new(10, 2);
    let blocks2 = CellBuf::new(10, 2);

    // Frame 1: 2 blocks + 2 chrome = 4 <= 6 (no ejection).
    let f1 = host.render_frame(&blocks2, &chrome2, CursorPos { x: 0, y: 0, visible: true });
    assert_eq!(f1.ejected_watermark, 0);
    assert!(f1.scrollback.is_empty());
    assert_eq!(f1.occ_height, 4);
    assert_eq!(f1.alloc_height, 4);
    assert!(!f1.active.contains("\x1b[?1049h"));

    // Frame 2: 6 blocks + 2 chrome = 8 > 6 -> eject 2 rows.
    let mut blocks6 = CellBuf::new(10, 6);
    blocks6.write_str(0, 0, "line0", Style::default());
    blocks6.write_str(0, 1, "line1", Style::default());
    let f2 = host.render_frame(&blocks6, &chrome2, CursorPos { x: 0, y: 0, visible: true });
    assert_eq!(f2.ejected_watermark, 2);
    assert!(f2.scrollback.contains("line0"));
    assert!(f2.scrollback.contains("line1"));
    assert_eq!(f2.alloc_height, 6);

    // Frame 3: shrinking chrome opens slack gap without lowering watermark or alloc_height.
    let chrome1 = CellBuf::new(10, 1);
    let f3 = host.render_frame(&blocks6, &chrome1, CursorPos { x: 0, y: 0, visible: true });
    assert_eq!(f3.ejected_watermark, 2);
    assert_eq!(f3.occ_height, 5);
    assert_eq!(f3.alloc_height, 6);
}

#[test]
fn test_text_input_and_widgets() {
    let mut input = TextInput::new("hello world", true);
    assert!(input.selecting);
    // Typing replaces initial default selection.
    input.handle_event(&Event::Key(KeyEvent {
        code: KeyCode::Char('x'),
        mods: KeyMod(0),
    }));
    assert_eq!(input.text(), "x");

    let mut cb = Checkbox::new("Force", false);
    assert!(cb.handle_event(&Event::Key(KeyEvent {
        code: KeyCode::Space,
        mods: KeyMod(0),
    })));
    assert!(cb.checked);

    let mut row = ButtonRow::new(vec![Button::new("OK"), Button::new("Cancel")]);
    row.handle_event(&Event::Key(KeyEvent {
        code: KeyCode::Right,
        mods: KeyMod(0),
    }));
    row.handle_event(&Event::Key(KeyEvent {
        code: KeyCode::Enter,
        mods: KeyMod(0),
    }));
    assert!(row.buttons[1].activated);

    let bar = ProgressBar::new(5, 10);
    let (bbuf, _) = bar.render(
        Rect { x: 0, y: 0, width: 10, height: 1 },
        RenderContext::default(),
    );
    assert_eq!(bbuf.get(4, 0).map(|c| c.ch), Some('█'));
    assert_eq!(bbuf.get(5, 0).map(|c| c.ch), Some('░'));
}

#[test]
fn test_grid_squeeze_and_frame_render() {
    let mut sizes = [10usize, 8, 6];
    squeeze_auto_tracks(&mut sizes, &[0, 2], 5);
    assert_eq!(sizes.iter().sum::<usize>(), 19);
    assert_eq!(sizes[1], 8, "fixed track must not shrink");

    assert_eq!(stable_dialog_width(80, 20, 60), 60);
    assert_eq!(stable_dialog_width(40, 20, 60), 30);

    let grid = Grid::new(
        vec![Track::fixed(1)],
        vec![Track::auto(), Track::fraction(1)],
        vec![
            GridChild {
                row: 0,
                col: 0,
                row_span: 1,
                col_span: 1,
                child: Box::new(Label::new("Name:")),
            },
            GridChild {
                row: 0,
                col: 1,
                row_span: 1,
                col_span: 1,
                child: Box::new(TextInput::new("a.rs", true)),
            },
        ],
    );
    let frame = Frame::new("Rename", Box::new(grid));
    let (buf, _) = frame.render(
        Rect { x: 0, y: 0, width: 20, height: 3 },
        RenderContext {
            focused: true,
            term_width: 80,
            term_height: 24,
        },
    );
    assert_eq!(buf.get(0, 0).map(|c| c.ch), Some('┌'));
    assert_eq!(buf.get(19, 2).map(|c| c.ch), Some('┘'));
    let rendered = to_ansi(buf.sub_buf(0, 3));
    assert!(rendered.contains("Rename"));
    assert!(rendered.contains("Name:"));
}

#[test]
fn test_host_soft_wrap_last_dirty_row_cursor_tracking() {
    let mut host = Host::new(4, 3);
    let mut blocks = CellBuf::new(4, 2);
    blocks.write_str(0, 0, "abcd", Style::default());
    blocks.write_str(0, 1, "efgh", Style::default());
    classify_soft_wraps(&mut blocks);
    assert!(blocks.get(3, 0).map(|c| c.style.is_soft_wrap()).unwrap_or(false));

    let chrome = CellBuf::new(4, 1);
    let out = host.render_frame(&blocks, &chrome, CursorPos { x: 2, y: 0, visible: true });
    assert_eq!(out.alloc_height, 3);
    // Hardware cursor target row is row 2 (chrome row 0), column 2.
    assert!(out.active.contains("\x1b[2C"), "active={:?}", out.active);
}
