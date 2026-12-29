use std::io::{AsyncRead, AsyncWrite};
use std::mem;
use std::tty::{Tty, disable_raw_mode, enable_raw_mode, size, stderr, stdin, stdout};

mod app;
mod classifier;
mod cli;
mod complete;
#[allow(dead_code)]
mod coreutil_ctx;
mod editor;
mod file_ops;
mod shell;
mod ui;

use app::{App, ChatState, FileItem, Modal};
use classifier::{InputRoute, classify_input};
use cli::CliAction;
use editor::{Editor, EditorOutcome};
use shell::ShellStep;

struct RawModeGuard;

impl RawModeGuard {
    fn new() -> Self {
        let _ = enable_raw_mode();
        Self
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
    }
}

fn main() {
    std::spawn!(async_main());
}

async fn async_main() {
    let args: Vec<String> = std::env::args().collect();
    let cfg = match cli::parse_args(&args) {
        Ok(c) => c,
        Err(msg) => {
            let mut err = stderr();
            let line = format!("kabibi-rust: {}\n", msg);
            cli::write_tty_all(&mut err, line.as_bytes()).await;
            std::process::exit(2);
        }
    };

    if cfg.verbose {
        let mut err = stderr();
        let msg = format!("[kabibi-rust] CLI parse begin: {:?}\n", cfg.action);
        cli::write_tty_all(&mut err, msg.as_bytes()).await;
    }

    match cfg.action {
        CliAction::Version => {
            let mut out = stdout();
            let line = format!("Kabibi {} (rust)\n", cli::VERSION);
            cli::write_tty_all(&mut out, line.as_bytes()).await;
            std::process::exit(0);
        }
        CliAction::Help => {
            let mut out = stdout();
            cli::write_tty_all(&mut out, cli::help_text().as_bytes()).await;
            std::process::exit(0);
        }
        CliAction::Command(cmd) => {
            let code = cli::run_command_batch(&cmd).await;
            std::process::exit(code);
        }
        CliAction::Script(script) => {
            let code = cli::run_command_batch(&script).await;
            std::process::exit(code);
        }
        CliAction::Piped => {
            let code = cli::run_piped_stdin(cfg.verbose, cfg.disable_ai).await;
            std::process::exit(code);
        }
        CliAction::Edit(path) => {
            run_tui(cfg.disable_ai, Some(path)).await;
            std::process::exit(0);
        }
        CliAction::Tui => {
            run_tui(cfg.disable_ai, None).await;
            std::process::exit(0);
        }
    }
}

async fn run_tui(disable_ai: bool, initial_edit_path: Option<String>) {
    let _raw_guard = RawModeGuard::new();

    let mut out = stdout();
    let mut input = stdin();
    let mut size_stream = size();

    let (width, height) = size_stream.next().await;
    let mut host = ui::Host::new(width as usize, height as usize);
    let mut was_inline = false;

    let mut app = App::new(disable_ai).await;
    if let Some(path) = initial_edit_path {
        app.editor = Some(Editor::open(path, true).await);
    }

    let inline_now = !app.show_panels && app.editor.is_none() && app.modal.is_none();
    if inline_now {
        let frame = render_inline_shell(&mut host, &app);
        write_all(&mut out, frame.scrollback.as_bytes()).await;
        write_all(&mut out, frame.active.as_bytes()).await;
        was_inline = true;
    } else {
        let out_ansi = render_full_screen(&host, &app);
        write_all(&mut out, out_ansi.as_bytes()).await;
    }

    while !app.should_quit {
        let current_width = host.width as u16;
        let current_height = host.height as u16;
        let inner_height = current_height.saturating_sub(2) as usize;

        if let Some(sentinel) = app.running_sentinel.clone() {
            let mut live_lines = Vec::new();
            let ui_or_shell = std::rt::select(
                std::rt::select(size_stream.next(), input.read(Vec::with_capacity(64))),
                app.shell.poll_output(&sentinel, &mut live_lines),
            )
            .await;

            if !live_lines.is_empty() {
                if let Some(block) = app.blocks.last_mut() {
                    block.lines.extend(live_lines);
                }
            }

            match ui_or_shell {
                std::rt::Either::Left(std::rt::Either::Left((new_width, new_height))) => {
                    if new_width != current_width || new_height != current_height {
                        host.resize(new_width as usize, new_height as usize);
                    }
                }
                std::rt::Either::Left(std::rt::Either::Right((result, returned))) => match result {
                    Ok(0) | Err(_) => {
                        app.cancel_running_command();
                        app.should_quit = true;
                        break;
                    }
                    Ok(count) => {
                        if returned[..count].contains(&0x03) {
                            app.cancel_running_command();
                        }
                    }
                },
                std::rt::Either::Right(step) => match step {
                    ShellStep::Output => {}
                    ShellStep::Done { exit_code, cwd } => {
                        app.finish_running_command(exit_code, cwd).await;
                    }
                    ShellStep::Eof => {
                        app.finish_running_command(0, None).await;
                    }
                },
            }
        } else {
            match std::rt::select(size_stream.next(), input.read(Vec::with_capacity(64))).await {
                std::rt::Either::Left((new_width, new_height)) => {
                    if new_width != current_width || new_height != current_height {
                        host.resize(new_width as usize, new_height as usize);
                    }
                }
                std::rt::Either::Right((result, returned)) => match result {
                    Ok(0) | Err(_) => {
                        app.should_quit = true;
                        break;
                    }
                    Ok(count) => {
                        handle_input(&mut app, &returned[..count], inner_height).await;
                    }
                },
            }
        }

        let inline_now = !app.show_panels && app.editor.is_none() && app.modal.is_none();
        if inline_now {
            if !was_inline {
                write_all(&mut out, b"\x1b[2J\x1b[1;1H").await;
                host.resize(host.width, host.height);
            }
            let frame = render_inline_shell(&mut host, &app);
            if !frame.scrollback.is_empty() {
                write_all(&mut out, frame.scrollback.as_bytes()).await;
            }
            if !frame.active.is_empty() {
                write_all(&mut out, frame.active.as_bytes()).await;
            }
            was_inline = true;
        } else {
            let out_ansi = render_full_screen(&host, &app);
            write_all(&mut out, out_ansi.as_bytes()).await;
            was_inline = false;
        }
    }

    let mut clear = Vec::new();
    clear.extend_from_slice(b"\x1b[2J\x1b[1;1H\x1b[?25h\x1b[0m");
    write_all(&mut out, &clear).await;
}

/// Renders the inline shell (no alt-screen) through `ui::Host` + `CellBuf`,
/// implementing bottom gravity and monotonic scrollback ejection.
fn render_inline_shell(host: &mut ui::Host, app: &App) -> ui::FrameOutput {
    let w = host.width.max(1);
    let mut lines: Vec<String> = Vec::new();
    for block in &app.blocks {
        lines.extend(block.render_lines());
    }
    let mut blocks_buf = ui::CellBuf::new(w, lines.len());
    let block_style = ui::Style {
        fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
        bg: ui::Color::Default,
        flags: 0,
    };
    for (row, line) in lines.iter().enumerate() {
        blocks_buf.write_str(0, row, line, block_style);
    }
    ui::classify_soft_wraps(&mut blocks_buf);

    let prompt_prefix = if app.chat_state == ChatState::Open {
        "AI> "
    } else {
        "$ "
    };
    let prompt_body = if app.chat_state == ChatState::Open {
        app.chat_input.as_str()
    } else {
        app.prompt.as_str()
    };
    let prompt_line = format!("{prompt_prefix}{prompt_body}");
    let cursor_chars = if app.chat_state == ChatState::Open {
        prompt_prefix.chars().count() + app.chat_input.chars().count()
    } else {
        prompt_prefix.chars().count() + app.prompt_cursor
    };

    let footer_text = if let Some(ref msg) = app.status_msg {
        format!(" {msg} ")
    } else if app.running_sentinel.is_some() {
        String::from(" [running] Press ^C to interrupt ")
    } else {
        String::from(" ^O Panels  F4 Edit  F5 Copy  F6 Move  F7 Mkdir  F8 Del  ^Q Quit ")
    };

    let mut chrome_buf = ui::CellBuf::new(w, 2);
    let prompt_style = if app.chat_state == ChatState::Open {
        ui::Style {
            fg: ui::Color::Rgb(0xff, 0xff, 0xff),
            bg: ui::Color::Default,
            flags: ui::cellbuf::STYLE_BOLD,
        }
    } else {
        match classify_input(&app.prompt, app.disable_ai) {
            InputRoute::Shell | InputRoute::Builtin | InputRoute::Incomplete => ui::Style {
                fg: ui::Color::Rgb(0x7a, 0xc7, 0xe8),
                bg: ui::Color::Default,
                flags: 0,
            },
            InputRoute::Empty | InputRoute::Ai => ui::Style {
                fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
                bg: ui::Color::Default,
                flags: 0,
            },
        }
    };
    let footer_style = ui::Style {
        fg: ui::Color::Rgb(0xff, 0xd7, 0x00),
        bg: ui::Color::Rgb(0x2a, 0x2f, 0x36),
        flags: 0,
    };
    chrome_buf.write_str(0, 0, &prompt_line, prompt_style);
    chrome_buf.fill_rect(0, 1, w, 1, footer_style);
    chrome_buf.write_str(0, 1, &footer_text, footer_style);

    let cursor = ui::CursorPos {
        x: cursor_chars.min(w.saturating_sub(1)),
        y: 0,
        visible: true,
    };
    host.render_frame(&blocks_buf, &chrome_buf, cursor)
}

async fn write_all(out: &mut Tty, bytes: &[u8]) {
    let mut buf = bytes.to_vec();
    while !buf.is_empty() {
        let (result, mut returned) = out.write(buf).await;
        match result {
            Ok(written) => {
                buf = returned.split_off(written);
            }
            Err(_) => break,
        }
    }
}

/// Renders full-viewport views (dual file panels, AI chat sidebar, F4 editor,
/// F5–F8 modals) directly onto `ui::CellBuf` without alternate screen or `ratatui`.
fn render_full_screen(host: &ui::Host, app: &App) -> String {
    let w = host.width.max(1);
    let h = host.height.max(1);

    let (buf, cursor) = if let Some(ref editor) = app.editor {
        editor.render_cellbuf(w, h)
    } else {
        render_panels_cellbuf(w, h, app)
    };

    let mut out = String::from("\x1b[1;1H");
    out.push_str(&ui::to_ansi(buf.sub_buf(0, h)));
    out.push_str(&format!("\x1b[{};{}H", cursor.y + 1, cursor.x + 1));
    if cursor.visible {
        out.push_str("\x1b[?25h");
    } else {
        out.push_str("\x1b[?25l");
    }
    out
}

fn render_panels_cellbuf(w: usize, h: usize, app: &App) -> (ui::CellBuf, ui::CursorPos) {
    let base_bg = ui::Style {
        fg: ui::Color::Rgb(0xc0, 0xc0, 0xc0),
        bg: ui::Color::Rgb(0x00, 0x00, 0x00),
        flags: 0,
    };
    let mut buf = ui::CellBuf::filled(w, h, base_bg);

    let prompt_prefix = if app.chat_state == ChatState::Open {
        "AI> "
    } else {
        "$ "
    };
    let prompt_body = if app.chat_state == ChatState::Open {
        app.chat_input.as_str()
    } else {
        app.prompt.as_str()
    };
    let prompt_line = format!("{prompt_prefix}{prompt_body}");
    let prompt_h = prompt_line_count(w as u16, prompt_line.chars().count()) as usize;
    let status_h = usize::from(h > prompt_h + 1);
    let bottom_reserved = (prompt_h + status_h).min(h);

    // Bottom-aligned plume history background.
    let plume_h = h.saturating_sub(bottom_reserved);
    let plume_text = bottom_aligned_plume_text(app, plume_h as u16);
    for (row, line) in plume_text.split('\n').take(plume_h).enumerate() {
        buf.write_str(0, row, line, base_bg);
    }

    if app.show_panels {
        let panel_top = usize::from(h > bottom_reserved + 2);
        let plume_footer_lines = 4usize;
        let panel_h = h
            .saturating_sub(panel_top)
            .saturating_sub(bottom_reserved + plume_footer_lines)
            .max(1);

        let chat_full_w = sidebar_chat_width(w as u16) as usize;
        let peek_w = if app.disable_ai {
            0usize
        } else {
            8usize.min(w.saturating_sub(2)).max(1)
        };
        let (files_w, chat_x, chat_w) = if app.chat_state == ChatState::Open && !app.disable_ai {
            let fw = w.saturating_sub(chat_full_w).max(2);
            (fw, fw, chat_full_w.min(w.saturating_sub(fw)))
        } else if peek_w > 0 {
            let fw = w.saturating_sub(peek_w).max(2);
            (fw, fw, w.saturating_sub(fw))
        } else {
            (w, w, 0)
        };

        let left_w = files_w / 2;
        let right_w = files_w.saturating_sub(left_w);
        draw_file_panel_buf(
            &mut buf,
            0,
            panel_top,
            left_w,
            panel_h,
            &app.left_files,
            app.left_selected,
            app.active_pane == 0,
            &dir_title_name(&app.current_left_dir),
        );
        draw_file_panel_buf(
            &mut buf,
            left_w,
            panel_top,
            right_w,
            panel_h,
            &app.right_files,
            app.right_selected,
            app.active_pane == 1,
            &dir_title_name(&app.current_right_dir),
        );

        if chat_w >= 2 {
            draw_chat_panel_buf(&mut buf, chat_x, panel_top, chat_w, panel_h, app);
        }
    }

    if status_h > 0 {
        let status_y = h.saturating_sub(bottom_reserved);
        let status_style = ui::Style {
            fg: ui::Color::Rgb(0xff, 0xd7, 0x00),
            bg: ui::Color::Rgb(0x2a, 0x2f, 0x36),
            flags: 0,
        };
        let status_text = if let Some(ref msg) = app.status_msg {
            format!(" {msg} ")
        } else if app.running_sentinel.is_some() {
            String::from(" [running] Press ^C to interrupt ")
        } else {
            String::from(" F4 Edit  F5 Copy  F6 Move  F7 Mkdir  F8 Del  ^O Panels  ^Q Quit ")
        };
        buf.fill_rect(0, status_y, w, 1, status_style);
        buf.write_str(0, status_y, &status_text, status_style);
    }

    let prompt_y = h.saturating_sub(prompt_h);
    let prompt_style = ui::Style {
        fg: ui::Color::Rgb(0xff, 0xff, 0xff),
        bg: ui::Color::Rgb(0x00, 0x00, 0x00),
        flags: ui::cellbuf::STYLE_BOLD,
    };
    buf.fill_rect(0, prompt_y, w, prompt_h, prompt_style);
    buf.write_str(0, prompt_y, &prompt_line, prompt_style);

    let mut cursor = ui::CursorPos {
        x: if app.chat_state == ChatState::Open {
            prompt_prefix.chars().count() + app.chat_input.chars().count()
        } else {
            prompt_prefix.chars().count() + app.prompt_cursor
        }
        .min(w.saturating_sub(1)),
        y: prompt_y.min(h.saturating_sub(1)),
        visible: true,
    };

    if let Some(ref modal) = app.modal {
        cursor = draw_modal_buf(&mut buf, w, h, modal);
    }

    (buf, cursor)
}

#[allow(clippy::too_many_arguments)]
fn draw_file_panel_buf(
    buf: &mut ui::CellBuf,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    files: &[FileItem],
    selected: usize,
    is_active: bool,
    title: &str,
) {
    if w < 2 || h < 2 {
        return;
    }
    let panel_bg = ui::Style {
        fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
        bg: ui::Color::Rgb(0x00, 0x00, 0xa8),
        flags: 0,
    };
    let border_style = ui::Style {
        fg: ui::Color::Rgb(0x7a, 0x7a, 0x7a),
        bg: ui::Color::Rgb(0x00, 0x00, 0xa8),
        flags: 0,
    };
    let title_style = if is_active {
        ui::Style {
            fg: ui::Color::Rgb(0x3a, 0x3a, 0x3a),
            bg: ui::Color::Rgb(0xff, 0xd7, 0x00),
            flags: ui::cellbuf::STYLE_BOLD,
        }
    } else {
        ui::Style {
            fg: ui::Color::Rgb(0x7a, 0x7a, 0x7a),
            bg: ui::Color::Rgb(0x00, 0x00, 0xa8),
            flags: ui::cellbuf::STYLE_BOLD,
        }
    };

    buf.fill_rect(x, y, w, h, panel_bg);
    let inner_w = w.saturating_sub(2);
    let top_bar = format!("┌{}┐", "─".repeat(inner_w));
    let bot_bar = format!("└{}┘", "─".repeat(inner_w));
    buf.write_str(x, y, &top_bar, border_style);
    buf.write_str(x, y + h - 1, &bot_bar, border_style);
    for ry in 1..h - 1 {
        buf.write_str(x, y + ry, "│", border_style);
        buf.write_str(x + w - 1, y + ry, "│", border_style);
    }

    let title_label = format!(" {title} ");
    let title_len = title_label.chars().count().min(inner_w);
    let title_x = x + 1 + inner_w.saturating_sub(title_len) / 2;
    buf.write_str(title_x, y, &title_label, title_style);

    let inner_h = h.saturating_sub(2);
    if inner_h == 0 || inner_w == 0 {
        return;
    }

    let num_cols = (inner_w / 18).max(1);
    let col_w = (inner_w / num_cols).max(1);
    let items_per_page = inner_h * num_cols;
    let page = selected / items_per_page.max(1);
    let start_idx = page * items_per_page;

    for c in 0..num_cols {
        let cx = x + 1 + c * col_w;
        for r in 0..inner_h {
            let idx = start_idx + c * inner_h + r;
            if idx >= files.len() {
                break;
            }
            let item = &files[idx];
            let is_sel = is_active && idx == selected;
            let style = if is_sel {
                if item.is_dir {
                    ui::Style {
                        fg: ui::Color::Rgb(0x30, 0x30, 0x30),
                        bg: ui::Color::Rgb(0xff, 0xd7, 0x00),
                        flags: ui::cellbuf::STYLE_BOLD,
                    }
                } else {
                    ui::Style {
                        fg: ui::Color::Rgb(0x00, 0x00, 0x80),
                        bg: ui::Color::Rgb(0xff, 0xd7, 0x00),
                        flags: 0,
                    }
                }
            } else if item.is_dir {
                ui::Style {
                    fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
                    bg: ui::Color::Rgb(0x00, 0x00, 0xa8),
                    flags: ui::cellbuf::STYLE_BOLD,
                }
            } else {
                ui::Style {
                    fg: ui::Color::Rgb(0x00, 0xd9, 0xff),
                    bg: ui::Color::Rgb(0x00, 0x00, 0xa8),
                    flags: 0,
                }
            };
            let padded = pad_or_trim(&item.name, col_w);
            buf.write_str(cx, y + 1 + r, &padded, style);
        }
    }
}

fn draw_chat_panel_buf(
    buf: &mut ui::CellBuf,
    x: usize,
    y: usize,
    w: usize,
    h: usize,
    app: &App,
) {
    if w < 2 || h < 2 {
        return;
    }
    let open = app.chat_state == ChatState::Open;
    let bg = ui::Style {
        fg: ui::Color::Rgb(0xff, 0xff, 0xff),
        bg: ui::Color::Rgb(0x2d, 0x2d, 0x30),
        flags: 0,
    };
    let border = ui::Style {
        fg: ui::Color::Rgb(0x76, 0x76, 0x76),
        bg: ui::Color::Rgb(0x2d, 0x2d, 0x30),
        flags: 0,
    };
    let title_style = if app.active_pane == 2 {
        ui::Style {
            fg: ui::Color::Rgb(0x20, 0x20, 0x20),
            bg: ui::Color::Rgb(0xff, 0xd7, 0x00),
            flags: ui::cellbuf::STYLE_BOLD,
        }
    } else {
        bg
    };

    buf.fill_rect(x, y, w, h, bg);
    let inner_w = w.saturating_sub(if open { 2 } else { 1 });
    for ry in 1..h - 1 {
        buf.write_str(x, y + ry, "│", border);
        if open {
            buf.write_str(x + w - 1, y + ry, "│", border);
        }
    }
    let top = if open {
        format!("┌{}┐", "─".repeat(inner_w))
    } else {
        format!("┌{}", "─".repeat(inner_w))
    };
    let bot = if open {
        format!("└{}┘", "─".repeat(inner_w))
    } else {
        format!("└{}", "─".repeat(inner_w))
    };
    buf.write_str(x, y, &top, border);
    buf.write_str(x, y + h - 1, &bot, border);

    let title = if open { " AI Chat " } else { " AI> " };
    buf.write_str(x + 1, y, title, title_style);

    let text_w = inner_w.saturating_sub(1).max(1);
    let wrapped = wrap_lines(chat_messages_with_input(app), text_w);
    let inner_h = h.saturating_sub(2);
    let start = chat_view_start(wrapped.len(), inner_h, app.chat_scroll);
    for (row, line) in wrapped.iter().skip(start).take(inner_h).enumerate() {
        buf.write_str(x + 1, y + 1 + row, line, bg);
    }
}

fn draw_modal_buf(buf: &mut ui::CellBuf, w: usize, h: usize, modal: &Modal) -> ui::CursorPos {
    let mw = 56usize.min(w.saturating_sub(4)).max(20);
    let mh = 6usize.min(h.saturating_sub(2)).max(4);
    let mx = w.saturating_sub(mw) / 2;
    let my = h.saturating_sub(mh) / 2;
    let style = ui::Style {
        fg: ui::Color::Rgb(0xff, 0xd7, 0x00),
        bg: ui::Color::Rgb(0x1a, 0x1f, 0x26),
        flags: 0,
    };
    let text_style = ui::Style {
        fg: ui::Color::Rgb(0xe5, 0xe5, 0xe5),
        bg: ui::Color::Rgb(0x1a, 0x1f, 0x26),
        flags: 0,
    };
    buf.fill_rect(mx, my, mw, mh, style);
    let inner_w = mw.saturating_sub(2);
    buf.write_str(mx, my, &format!("┌{}┐", "─".repeat(inner_w)), style);
    buf.write_str(mx, my + mh - 1, &format!("└{}┘", "─".repeat(inner_w)), style);
    for ry in 1..mh - 1 {
        buf.write_str(mx, my + ry, "│", style);
        buf.write_str(mx + mw - 1, my + ry, "│", style);
    }

    match modal {
        Modal::Input {
            title,
            label,
            value,
            ..
        } => {
            buf.write_str(mx + 2, my, &format!(" {title} "), style);
            buf.write_str(mx + 2, my + 1, label, text_style);
            let input_line = format!("> {value}");
            buf.write_str(mx + 2, my + 2, &input_line, style);
            buf.write_str(mx + 2, my + mh - 2, "[Enter] OK   [Esc] Cancel", text_style);
            ui::CursorPos {
                x: (mx + 4 + value.chars().count()).min(w.saturating_sub(1)),
                y: my + 2,
                visible: true,
            }
        }
        Modal::Confirm { title, message, .. } => {
            buf.write_str(mx + 2, my, &format!(" {title} "), style);
            for (i, line) in wrap_lines(vec![message.clone()], inner_w.saturating_sub(2))
                .iter()
                .take(mh.saturating_sub(2))
                .enumerate()
            {
                buf.write_str(mx + 2, my + 1 + i, line, text_style);
            }
            ui::CursorPos {
                x: 0,
                y: 0,
                visible: false,
            }
        }
    }
}

fn dir_title_name(path: &str) -> String {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        return "/".to_string();
    }
    if trimmed == "." || trimmed == ".." {
        return trimmed.to_string();
    }
    if trimmed.len() == 2 && trimmed.chars().nth(1) == Some(':') {
        return trimmed.to_string();
    }

    if let Some((_, tail)) = trimmed.rsplit_once(['/', '\\']) {
        if tail.is_empty() {
            trimmed.to_string()
        } else {
            tail.to_string()
        }
    } else {
        trimmed.to_string()
    }
}

fn sidebar_chat_width(total_width: u16) -> u16 {
    let preferred = ((total_width as u32 * 35) / 100) as u16;
    preferred.clamp(30, total_width.saturating_sub(1).max(1))
}

fn chat_messages_with_input(app: &App) -> Vec<String> {
    let mut lines = app.chat_messages.clone();
    if app.chat_state == ChatState::Open {
        lines.push(format!("AI> {}", app.chat_input));
    }
    lines
}

fn wrap_lines(lines: Vec<String>, width: usize) -> Vec<String> {
    let mut wrapped = Vec::new();
    let safe_width = width.max(1);
    for line in lines {
        if line.is_empty() {
            wrapped.push(String::new());
            continue;
        }

        let mut current = String::new();
        let mut count = 0usize;
        for ch in line.chars() {
            current.push(ch);
            count += 1;
            if count >= safe_width {
                wrapped.push(current.clone());
                current.clear();
                count = 0;
            }
        }
        if !current.is_empty() {
            wrapped.push(current);
        }
    }
    wrapped
}

fn chat_view_start(total_lines: usize, visible_lines: usize, scroll: usize) -> usize {
    if total_lines <= visible_lines {
        return 0;
    }
    let max_start = total_lines - visible_lines;
    max_start.saturating_sub(scroll.min(max_start))
}

fn bottom_aligned_plume_text(app: &App, height: u16) -> String {
    let max_lines = height.max(1) as usize;
    let mut rendered = Vec::new();
    for block in &app.blocks {
        rendered.extend(block.render_lines());
    }
    let total = rendered.len();
    let max_start = total.saturating_sub(max_lines);
    let start = max_start.saturating_sub(app.plume_scroll.min(max_start));
    let end = (start + max_lines).min(total);
    let visible = &rendered[start..end];
    let pad_count = max_lines.saturating_sub(visible.len());

    let mut out = String::new();
    for _ in 0..pad_count {
        out.push('\n');
    }
    out.push_str(&visible.join("\n"));
    out
}

fn prompt_line_count(width: u16, text_len: usize) -> u16 {
    let cols = width.max(1) as usize;
    let lines = text_len.max(1).div_ceil(cols);
    lines.min(u16::MAX as usize) as u16
}

fn pad_or_trim(value: &str, width: usize) -> String {
    let mut out = String::new();
    for ch in value.chars().take(width) {
        out.push(ch);
    }
    let len = out.chars().count();
    if len < width {
        out.push_str(&" ".repeat(width - len));
    }
    out
}

async fn handle_input(app: &mut App, bytes: &[u8], inner_height: usize) {
    if bytes.is_empty() {
        return;
    }

    // 1. Embedded async editor takes all input when open.
    if let Some(ref mut editor) = app.editor {
        let outcome = editor.handle_input(bytes, inner_height).await;
        if outcome == EditorOutcome::Close {
            let standalone = editor.standalone;
            app.editor = None;
            if standalone {
                app.should_quit = true;
            } else {
                app.refresh_both_panes().await;
            }
        }
        return;
    }

    // 2. Active modal dialog takes all input when open.
    if let Some(modal) = app.modal.take() {
        match modal {
            Modal::Confirm {
                title,
                message,
                action,
            } => match bytes {
                b"y" | b"Y" | b"\r" | b"\n" => {
                    app.execute_modal_action(action, String::new()).await;
                }
                b"n" | b"N" | b"\x1b" | b"\x03" => {
                    app.status_msg = Some(String::from("Cancelled"));
                }
                _ => {
                    app.modal = Some(Modal::Confirm {
                        title,
                        message,
                        action,
                    });
                }
            },
            Modal::Input {
                title,
                label,
                mut value,
                action,
            } => match bytes {
                b"\x1b" | b"\x03" => {
                    app.status_msg = Some(String::from("Cancelled"));
                }
                b"\r" | b"\n" => {
                    app.execute_modal_action(action, value).await;
                }
                b"\x08" | b"\x7f" => {
                    value.pop();
                    app.modal = Some(Modal::Input {
                        title,
                        label,
                        value,
                        action,
                    });
                }
                _ => {
                    for &b in bytes {
                        if b.is_ascii_graphic() || b == b' ' {
                            value.push(b as char);
                        }
                    }
                    app.modal = Some(Modal::Input {
                        title,
                        label,
                        value,
                        action,
                    });
                }
            },
        }
        return;
    }

    app.status_msg = None;

    match bytes {
        b"\x11" => {
            // Ctrl+Q
            app.should_quit = true;
            return;
        }
        b"\x03" => {
            // Ctrl+C: cancel prompt if non-empty, else quit
            if !app.prompt.is_empty() {
                app.clear_prompt();
            } else {
                app.should_quit = true;
            }
            return;
        }
        b"\x1b" => {
            if !app.prompt.is_empty() {
                app.clear_prompt();
            } else if app.chat_state == ChatState::Open {
                app.chat_state = ChatState::Closed;
                app.active_pane = 0;
            } else {
                app.should_quit = true;
            }
            return;
        }
        b"\x0f" => {
            // Ctrl+O: toggle dual-pane file manager overlay
            app.show_panels = !app.show_panels;
            return;
        }
        b"\x00" => {
            // Ctrl+Space: explicit completion regardless of panel visibility.
            apply_prompt_completion(app).await;
            return;
        }
        b"\t" => {
            if app.show_panels {
                app.handle_tab();
            } else {
                apply_prompt_completion(app).await;
            }
            return;
        }
        b"\x1bOS" | b"\x1b[14~" => {
            // F4: open selected file in async editor
            if app.show_panels && app.chat_state == ChatState::Closed {
                app.open_selected_in_editor().await;
            }
            return;
        }
        b"\x1b[15~" => {
            // F5: copy
            if app.show_panels && app.chat_state == ChatState::Closed {
                app.open_copy_modal();
            }
            return;
        }
        b"\x1b[17~" => {
            // F6: move/rename
            if app.show_panels && app.chat_state == ChatState::Closed {
                app.open_move_modal();
            }
            return;
        }
        b"\x1b[18~" => {
            // F7: mkdir
            if app.show_panels && app.chat_state == ChatState::Closed {
                app.open_mkdir_modal();
            }
            return;
        }
        b"\x1b[19~" => {
            // F8: delete
            if app.show_panels && app.chat_state == ChatState::Closed {
                app.open_delete_modal();
            }
            return;
        }
        b"\x1b[5~" => {
            // PageUp: scroll plume up
            app.plume_scroll = app.plume_scroll.saturating_add(5);
            return;
        }
        b"\x1b[6~" => {
            // PageDown: scroll plume down
            app.plume_scroll = app.plume_scroll.saturating_sub(5);
            return;
        }
        b"\x10" => {
            // Ctrl+P: previous command history
            app.history_prev();
            return;
        }
        b"\x0e" => {
            // Ctrl+N: next command history
            app.history_next();
            return;
        }
        b"\x01" | b"\x1b[H" | b"\x1b[1~" => {
            // Ctrl+A / Home
            app.home_prompt();
            return;
        }
        b"\x05" | b"\x1b[F" | b"\x1b[4~" => {
            // Ctrl+E / End
            app.end_prompt();
            return;
        }
        b"\x15" => {
            // Ctrl+U
            app.clear_prompt_to_start();
            return;
        }
        b"\x0b" => {
            // Ctrl+K
            app.clear_prompt_to_end();
            return;
        }
        b"\x1b[3~" => {
            // Delete
            app.delete_prompt();
            return;
        }
        b"\x1b[A" => {
            if app.chat_state == ChatState::Open {
                app.chat_scroll = app.chat_scroll.saturating_add(1);
                return;
            }
            if !app.show_panels {
                app.history_prev();
                return;
            }
            let selected = if app.active_pane == 0 {
                app.left_selected
            } else {
                app.right_selected
            };
            let new_sel = selected.saturating_sub(1);
            if app.active_pane == 0 {
                app.left_selected = new_sel;
            } else if app.active_pane == 1 {
                app.right_selected = new_sel;
            }
            return;
        }
        b"\x1b[B" => {
            if app.chat_state == ChatState::Open {
                app.chat_scroll = app.chat_scroll.saturating_sub(1);
                return;
            }
            if !app.show_panels {
                app.history_next();
                return;
            }
            let files_len = if app.active_pane == 0 {
                app.left_files.len()
            } else {
                app.right_files.len()
            };
            let selected = if app.active_pane == 0 {
                app.left_selected
            } else {
                app.right_selected
            };
            let new_sel = (selected + 1).min(files_len.saturating_sub(1));
            if app.active_pane == 0 {
                app.left_selected = new_sel;
            } else if app.active_pane == 1 {
                app.right_selected = new_sel;
            }
            return;
        }
        b"\x1b[D" => {
            if app.chat_state == ChatState::Open {
                app.chat_scroll = app.chat_scroll.saturating_add(3);
            } else if !app.prompt.is_empty() || !app.show_panels {
                app.move_prompt_left();
            } else {
                app.active_pane = 0;
            }
            return;
        }
        b"\x1b[C" => {
            if app.chat_state == ChatState::Open {
                app.chat_scroll = app.chat_scroll.saturating_sub(3);
            } else if !app.prompt.is_empty() || !app.show_panels {
                app.move_prompt_right();
            } else {
                app.active_pane = 1;
            }
            return;
        }
        b"\x08" | b"\x7f" => {
            if app.chat_state == ChatState::Open {
                app.chat_input.pop();
            } else {
                app.backspace_prompt();
            }
            return;
        }
        b"\r" | b"\n" => {
            if app.chat_state == ChatState::Open {
                let user_msg = mem::take(&mut app.chat_input);
                if !user_msg.is_empty() {
                    app.chat_messages.push(format!("You: {}", user_msg));
                    for line in mock_ai_reply(&user_msg) {
                        app.chat_messages.push(format!("AI: {}", line));
                    }
                    app.chat_scroll = 0;
                }
                return;
            }

            if !app.prompt.is_empty() {
                match classify_input(&app.prompt, app.disable_ai) {
                    InputRoute::Empty => {
                        app.prompt.clear();
                        app.prompt_cursor = 0;
                    }
                    InputRoute::Incomplete => {
                        app.insert_prompt_char('\n');
                    }
                    InputRoute::Builtin => {
                        let cmd = mem::take(&mut app.prompt);
                        app.prompt_cursor = 0;
                        match cmd.trim() {
                            "exit" | "quit" => app.should_quit = true,
                            "help" => {
                                app.status_msg = Some(String::from(
                                    "^O Panels  F4 Edit  F5-F8 File ops  ^C Cancel  ^Q Quit",
                                ));
                            }
                            _ => app.start_prompt_command(cmd).await,
                        }
                    }
                    InputRoute::Ai => {
                        let user_msg = mem::take(&mut app.prompt);
                        app.prompt_cursor = 0;
                        app.chat_state = ChatState::Open;
                        app.chat_messages.push(format!("You: {}", user_msg));
                        for line in mock_ai_reply(&user_msg) {
                            app.chat_messages.push(format!("AI: {}", line));
                        }
                        app.chat_scroll = 0;
                    }
                    InputRoute::Shell => {
                        let cmd = mem::take(&mut app.prompt);
                        app.prompt_cursor = 0;
                        app.start_prompt_command(cmd).await;
                    }
                }
                return;
            }

            if app.show_panels
                && app.chat_state == ChatState::Closed
                && (app.active_pane == 0 || app.active_pane == 1)
            {
                if open_selected_directory(app).await {
                    return;
                }
            }
            return;
        }
        _ => {}
    }

    for &byte in bytes {
        if byte.is_ascii_graphic() || byte == b' ' {
            if app.chat_state == ChatState::Open {
                app.chat_input.push(byte as char);
                app.chat_scroll = 0;
            } else {
                app.insert_prompt_char(byte as char);
            }
        }
    }
}

async fn apply_prompt_completion(app: &mut App) {
    let cwd = if app.active_pane == 1 {
        app.current_right_dir.as_str()
    } else {
        app.current_left_dir.as_str()
    };
    let result = complete::complete(&app.prompt, app.prompt_cursor, cwd, 1).await;
    if result.candidates.is_empty() {
        app.status_msg = Some(String::from("No completions"));
        return;
    }

    let insertion = if result.candidates.len() == 1 {
        result.candidates[0].clone()
    } else {
        complete::common_prefix(&result.candidates)
    };
    if insertion.len() > result.replace_end.saturating_sub(result.replace_start) {
        let mut next = String::with_capacity(app.prompt.len() + insertion.len());
        next.push_str(&app.prompt[..result.replace_start]);
        next.push_str(&insertion);
        next.push_str(&app.prompt[result.replace_end..]);
        app.prompt_cursor = app.prompt[..result.replace_start].chars().count()
            + insertion.chars().count();
        app.prompt = next;
    }

    if result.candidates.len() == 1 {
        app.status_msg = None;
    } else {
        app.status_msg = Some(complete::format_footer_candidates(&result.candidates, 100));
    }
}

fn mock_ai_reply(input: &str) -> Vec<String> {
    let lowered = input.to_lowercase();
    let mut lines = Vec::new();

    if lowered.contains("help") {
        lines.push("I can summarize files, suggest commands, and draft snippets.".to_string());
        lines.push("Try: 'summarize README.md' or 'explain src/app.rs'.".to_string());
        return lines;
    }
    if lowered.contains("list") || lowered.contains("ls") {
        lines.push("Mock planner: inspect current directory and rank likely targets.".to_string());
        lines.push("Suggestion: open left panel and hit Enter on a directory.".to_string());
        return lines;
    }
    if lowered.contains("build") {
        lines.push("Mock execution: cargo build -p kabibi-rust".to_string());
        lines.push("Result: success (simulated).".to_string());
        return lines;
    }

    lines.push("Received. I will treat this as a planning request.".to_string());
    lines.push(format!("Echo: {}", input));
    lines.push("No external model call is made in this mock mode.".to_string());
    lines
}

async fn open_selected_directory(app: &mut App) -> bool {
    let (active_dir, active_sel, files) = if app.active_pane == 0 {
        (
            &mut app.current_left_dir,
            &mut app.left_selected,
            &app.left_files,
        )
    } else {
        (
            &mut app.current_right_dir,
            &mut app.right_selected,
            &app.right_files,
        )
    };

    let selected = *active_sel;
    if selected >= files.len() {
        return false;
    }

    let target = files[selected].clone();
    if !target.is_dir {
        return false;
    }

    app.history.insert(active_dir.clone(), selected);
    App::push_path(active_dir, &target.name);

    let new_path = active_dir.clone();
    let new_files = App::load_dir(&new_path).await;
    let restored_sel = app.history.get(&new_path).copied().unwrap_or(0);
    let final_sel = restored_sel.min(new_files.len().saturating_sub(1));

    if app.active_pane == 0 {
        app.left_files = new_files;
        app.left_selected = final_sel;
    } else {
        app.right_files = new_files;
        app.right_selected = final_sel;
    }

    true
}
