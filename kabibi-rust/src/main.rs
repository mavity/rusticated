use ratatui::Terminal;
use ratatui::backend::Backend;
use ratatui::layout::Rect;
use ratatui::layout::{Alignment, Constraint, Direction, Layout};
use ratatui::style::{Color, Style};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, ListState, Paragraph, Wrap};
use std::io::{AsyncRead, AsyncWrite};
use std::mem;
use std::tty::{Tty, disable_raw_mode, enable_raw_mode, size, stderr, stdin, stdout};

mod app;
mod cli;
mod editor;
mod file_ops;
mod shell;
mod truant;

use app::{App, ChatState, FileItem, Modal};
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
            let code = cli::run_piped_stdin().await;
            std::process::exit(code);
        }
        CliAction::Edit(path) => {
            run_tui(cfg.disable_ai, Some(path)).await;
        }
        CliAction::Tui => {
            run_tui(cfg.disable_ai, None).await;
        }
    }
}

async fn run_tui(disable_ai: bool, initial_edit_path: Option<String>) {
    let _raw_guard = RawModeGuard::new();

    let mut out = stdout();
    let mut input = stdin();
    let mut size_stream = size();

    let (width, height) = size_stream.next().await;
    let backend = truant::TruantBackend::new(width, height);
    let mut terminal = Terminal::new(backend).unwrap();
    terminal.clear().unwrap();

    let mut app = App::new(disable_ai).await;
    if let Some(path) = initial_edit_path {
        app.editor = Some(Editor::open(path, true).await);
    }

    terminal.draw(|f| draw_ui(f, &app)).unwrap();
    write_all(&mut out, terminal.backend().buffer.as_bytes()).await;
    terminal.backend_mut().buffer.clear();

    while !app.should_quit {
        let current_width = getattr_width(&terminal);
        let current_height = getattr_height(&terminal);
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
                        terminal.backend_mut().resize(new_width, new_height);
                        terminal.clear().unwrap();
                    }
                }
                std::rt::Either::Left(std::rt::Either::Right((result, returned))) => {
                    if let Ok(count) = result {
                        if count > 0 && returned[..count].contains(&0x03) {
                            app.cancel_running_command();
                        }
                    }
                }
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
                        terminal.backend_mut().resize(new_width, new_height);
                        terminal.clear().unwrap();
                    }
                }
                std::rt::Either::Right((result, returned)) => {
                    if let Ok(count) = result {
                        if count > 0 {
                            handle_input(&mut app, &returned[..count], inner_height).await;
                        }
                    }
                }
            }
        }

        terminal.draw(|f| draw_ui(f, &app)).unwrap();
        write_all(&mut out, terminal.backend().buffer.as_bytes()).await;
        terminal.backend_mut().buffer.clear();
    }

    let mut clear = Vec::new();
    clear.extend_from_slice(b"\x1b[2J\x1b[1;1H\x1b[?25h\x1b[0m");
    write_all(&mut out, &clear).await;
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

fn draw_ui(f: &mut ratatui::Frame, app: &App) {
    let area = f.area();
    if area.height == 0 || area.width == 0 {
        return;
    }

    if let Some(ref editor) = app.editor {
        editor.draw(f, area);
        return;
    }

    let prompt_prefix = if app.chat_state == ChatState::Open {
        "AI> "
    } else {
        "$ "
    };
    let prompt_content = if app.chat_state == ChatState::Open {
        format!("{}{}▏", prompt_prefix, app.chat_input)
    } else {
        let b_idx = app
            .prompt
            .char_indices()
            .nth(app.prompt_cursor)
            .map(|(i, _)| i)
            .unwrap_or(app.prompt.len());
        format!(
            "{}{}▏{}",
            prompt_prefix,
            &app.prompt[..b_idx],
            &app.prompt[b_idx..]
        )
    };
    let prompt_height = prompt_line_count(area.width, prompt_content.chars().count());
    let status_height = if area.height > prompt_height + 1 { 1u16 } else { 0u16 };
    let bottom_reserved = prompt_height.saturating_add(status_height);

    let panel_top_margin = 1u16;
    let plume_footer_lines = 4u16;
    let panel_reserved_bottom = bottom_reserved.saturating_add(plume_footer_lines);
    let panel_height = area
        .height
        .saturating_sub(panel_top_margin)
        .saturating_sub(panel_reserved_bottom)
        .max(1);
    let overlay_area = Rect {
        x: area.x,
        y: area.y.saturating_add(panel_top_margin),
        width: area.width,
        height: panel_height,
    };
    let status_area = Rect {
        x: area.x,
        y: area.y + area.height.saturating_sub(bottom_reserved),
        width: area.width,
        height: status_height,
    };
    let prompt_area = Rect {
        x: area.x,
        y: area.y + area.height.saturating_sub(prompt_height),
        width: area.width,
        height: prompt_height,
    };
    let plume_area = Rect {
        x: area.x,
        y: area.y,
        width: area.width,
        height: area.height.saturating_sub(bottom_reserved),
    };

    let plume_canvas = Paragraph::new(bottom_aligned_plume_text(app, plume_area.height))
        .style(Style::default().bg(Color::Black).fg(Color::Gray));
    f.render_widget(plume_canvas, plume_area);

    if app.show_panels {
        let chat_full_width = sidebar_chat_width(area.width);
        let peek_width = if app.disable_ai {
            0u16
        } else {
            8u16.min(area.width.saturating_sub(2)).max(1)
        };
        let (files_area, chat_rect) = if app.chat_state == ChatState::Open && !app.disable_ai {
            let files_width = overlay_area.width.saturating_sub(chat_full_width).max(2);
            (
                Rect {
                    x: overlay_area.x,
                    y: overlay_area.y,
                    width: files_width,
                    height: overlay_area.height,
                },
                Some(Rect {
                    x: overlay_area.x.saturating_add(files_width),
                    y: overlay_area.y,
                    width: chat_full_width,
                    height: overlay_area.height,
                }),
            )
        } else if peek_width > 0 {
            let files_width = overlay_area.width.saturating_sub(peek_width).max(2);
            (
                Rect {
                    x: overlay_area.x,
                    y: overlay_area.y,
                    width: files_width,
                    height: overlay_area.height,
                },
                Some(Rect {
                    x: overlay_area.x.saturating_add(files_width),
                    y: overlay_area.y,
                    width: chat_full_width,
                    height: overlay_area.height,
                }),
            )
        } else {
            (overlay_area, None)
        };

        let panel_chunks = Layout::default()
            .direction(Direction::Horizontal)
            .constraints([Constraint::Percentage(50), Constraint::Percentage(50)].as_ref())
            .split(files_area);

        draw_file_panel(
            f,
            panel_chunks[0],
            &app.left_files,
            app.left_selected,
            app.active_pane == 0,
            &dir_title_name(&app.current_left_dir),
        );
        draw_file_panel(
            f,
            panel_chunks[1],
            &app.right_files,
            app.right_selected,
            app.active_pane == 1,
            &dir_title_name(&app.current_right_dir),
        );

        if let Some(chat_rect) = chat_rect {
            let chat_inner = chat_inner_area(chat_rect, app.chat_state == ChatState::Open);
            let chat_text_width = chat_inner.width.saturating_sub(1).max(1);
            let wrapped_chat_lines =
                wrap_lines(chat_messages_with_input(app), chat_text_width as usize);
            let visible_chat_lines = chat_inner.height.max(1) as usize;
            let start = chat_view_start(
                wrapped_chat_lines.len(),
                visible_chat_lines,
                app.chat_scroll,
            );
            let end = (start + visible_chat_lines).min(wrapped_chat_lines.len());
            let mut visible = wrapped_chat_lines[start..end].join("\n");
            if !visible.is_empty() {
                visible.push('\n');
            }

            f.render_widget(
                Block::default().style(Style::default().bg(Color::DarkGray).fg(Color::White)),
                chat_rect,
            );
            let chat_title = if app.chat_state == ChatState::Open {
                " AI Chat "
            } else {
                " AI> "
            };
            let chat_borders = if app.chat_state == ChatState::Open {
                Borders::ALL
            } else {
                Borders::LEFT | Borders::TOP | Borders::BOTTOM
            };
            let chat_title_style = if app.active_pane == 2 {
                Style::default().bg(Color::Yellow).fg(Color::DarkGray)
            } else {
                Style::default().fg(Color::White)
            };
            f.render_widget(
                Block::default()
                    .borders(chat_borders)
                    .title(ratatui::text::Line::from(chat_title).style(chat_title_style))
                    .border_style(Style::default().fg(Color::Indexed(242)))
                    .style(Style::default().bg(Color::DarkGray).fg(Color::White)),
                chat_rect,
            );

            let chat_text_area = Rect {
                x: chat_inner.x,
                y: chat_inner.y,
                width: chat_inner.width.saturating_sub(1).max(1),
                height: chat_inner.height,
            };
            let chat_paragraph = Paragraph::new(visible)
                .style(Style::default().bg(Color::DarkGray).fg(Color::White))
                .wrap(Wrap { trim: false });
            f.render_widget(chat_paragraph, chat_text_area);

            render_scrollbar(
                f,
                wrapped_chat_lines.len(),
                visible_chat_lines,
                start,
                Rect {
                    x: chat_inner.x + chat_inner.width.saturating_sub(1),
                    y: chat_inner.y,
                    width: 1,
                    height: chat_inner.height,
                },
            );
        }
    }

    if status_height > 0 {
        let status_text = if let Some(ref msg) = app.status_msg {
            format!(" {} ", msg)
        } else if app.running_sentinel.is_some() {
            String::from(" [running] Press ^C to interrupt ")
        } else {
            String::from(" F4 Edit  F5 Copy  F6 Move  F7 Mkdir  F8 Del  ^O Panels  ^Q Quit ")
        };
        f.render_widget(
            Paragraph::new(status_text)
                .style(Style::default().bg(Color::Indexed(236)).fg(Color::Yellow)),
            status_area,
        );
    }

    let prompt_paragraph = Paragraph::new(prompt_content)
        .style(Style::default().bg(Color::Black).fg(Color::White))
        .wrap(Wrap { trim: false });
    f.render_widget(prompt_paragraph, prompt_area);

    if let Some(ref modal) = app.modal {
        draw_modal(f, area, modal);
    }
}

fn draw_modal(f: &mut ratatui::Frame, area: Rect, modal: &Modal) {
    let w = 56u16.min(area.width.saturating_sub(4)).max(20);
    let h = 6u16.min(area.height.saturating_sub(2)).max(4);
    let popup = Rect {
        x: area.x + (area.width.saturating_sub(w)) / 2,
        y: area.y + (area.height.saturating_sub(h)) / 2,
        width: w,
        height: h,
    };
    f.render_widget(Clear, popup);
    match modal {
        Modal::Input {
            title,
            label,
            value,
            ..
        } => {
            let body = format!("{}\n> {}▏\n[Enter] OK   [Esc] Cancel", label, value);
            let widget = Paragraph::new(body)
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .title(title.as_str())
                        .style(Style::default().bg(Color::DarkGray).fg(Color::White)),
                )
                .style(Style::default().bg(Color::DarkGray).fg(Color::Yellow));
            f.render_widget(widget, popup);
        }
        Modal::Confirm { title, message, .. } => {
            let widget = Paragraph::new(message.as_str())
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .title(title.as_str())
                        .style(Style::default().bg(Color::DarkGray).fg(Color::White)),
                )
                .style(Style::default().bg(Color::DarkGray).fg(Color::Yellow))
                .wrap(Wrap { trim: false });
            f.render_widget(widget, popup);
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

fn draw_file_panel(
    f: &mut ratatui::Frame,
    area: Rect,
    files: &[FileItem],
    selected: usize,
    is_active: bool,
    title: &str,
) {
    let list_style = Style::default().bg(Color::Blue).fg(Color::White);
    let selection_bg = Color::Yellow;
    let file_selection_fg = Color::Rgb(0, 0, 128); // Navy
    let dir_selection_fg = Color::DarkGray;

    let border_style = Style::default().fg(Color::Indexed(242));
    let title_style = if is_active {
        Style::default().bg(selection_bg).fg(dir_selection_fg)
    } else {
        Style::default().fg(Color::White)
    };

    f.render_widget(Block::default().style(list_style), area);
    let block = Block::default()
        .borders(Borders::ALL)
        .title(ratatui::text::Line::from(format!(" {} ", title)).style(title_style))
        .title_alignment(Alignment::Center)
        .border_style(border_style)
        .style(list_style);
    let inner = block.inner(area);
    f.render_widget(block, area);

    if inner.height == 0 || inner.width == 0 {
        return;
    }

    let items_per_col = inner.height as usize;
    let num_cols = (inner.width / 18).max(1) as usize;
    let constraints = (0..num_cols)
        .map(|_| Constraint::Percentage(100 / num_cols as u16))
        .collect::<Vec<_>>();
    let col_chunks = Layout::default()
        .direction(Direction::Horizontal)
        .constraints(constraints)
        .split(inner);

    let items_per_page = items_per_col * num_cols;
    let page = selected / items_per_page.max(1);
    let start_idx = page * items_per_page;

    let mut cols_items = (0..num_cols).map(|_| Vec::new()).collect::<Vec<_>>();
    let mut cols_states = (0..num_cols)
        .map(|_| ListState::default())
        .collect::<Vec<_>>();

    for c in 0..num_cols {
        let row_width = col_chunks[c].width.max(1) as usize;
        for r in 0..items_per_col {
            let idx = start_idx + c * items_per_col + r;
            if idx < files.len() {
                let item = &files[idx];
                let is_selected = is_active && idx == selected;

                let (fg, bg) = if is_selected {
                    if item.is_dir {
                        (dir_selection_fg, selection_bg)
                    } else {
                        (file_selection_fg, selection_bg)
                    }
                } else {
                    if item.is_dir {
                        (Color::White, Color::Blue)
                    } else {
                        (Color::Cyan, Color::Blue)
                    }
                };

                let style = Style::default().fg(fg).bg(bg);
                cols_items[c].push(ListItem::new(pad_or_trim(&item.name, row_width)).style(style));
            }
        }
    }

    if is_active {
        let local_sel = selected.saturating_sub(start_idx);
        let sel_col = local_sel / items_per_col;
        let sel_row = local_sel % items_per_col;
        if sel_col < num_cols {
            cols_states[sel_col].select(Some(sel_row));
        }
    }

    for c in 0..num_cols {
        f.render_widget(Block::default().style(list_style), col_chunks[c]);
        let list = List::new(cols_items[c].clone()).style(list_style);
        // We don't use list.highlight_style here because we applied it manually to ListItem to handle dir/file distinction
        f.render_stateful_widget(list, col_chunks[c], &mut cols_states[c]);
    }
}

fn sidebar_chat_width(total_width: u16) -> u16 {
    let preferred = ((total_width as u32 * 35) / 100) as u16;
    preferred.clamp(30, total_width.saturating_sub(1).max(1))
}

fn chat_inner_area(chat_rect: Rect, has_right_border: bool) -> Rect {
    let border_width = if has_right_border { 2 } else { 1 };
    Rect {
        x: chat_rect.x.saturating_add(1),
        y: chat_rect.y.saturating_add(1),
        width: chat_rect.width.saturating_sub(border_width),
        height: chat_rect.height.saturating_sub(2),
    }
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

fn render_scrollbar(
    f: &mut ratatui::Frame,
    total_lines: usize,
    visible_lines: usize,
    start: usize,
    area: Rect,
) {
    if area.height == 0 || area.width == 0 {
        return;
    }

    let mut track = vec![" ".to_string(); area.height as usize];
    if total_lines > 0 && visible_lines > 0 {
        let thumb_height = ((visible_lines as u64 * area.height as u64) / total_lines as u64)
            .max(1)
            .min(area.height as u64) as usize;
        let max_top = area.height as usize - thumb_height;
        let thumb_top = if total_lines <= visible_lines {
            0
        } else {
            ((start as u64 * max_top as u64) / (total_lines - visible_lines) as u64) as usize
        };

        for i in 0..thumb_height {
            track[thumb_top + i] = "█".to_string();
        }
    }

    let track_widget = Paragraph::new(track.join("\n")).style(
        Style::default()
            .bg(Color::Indexed(234))
            .fg(Color::Indexed(242)),
    );
    f.render_widget(track_widget, area);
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

fn getattr_width(terminal: &Terminal<truant::TruantBackend>) -> u16 {
    terminal
        .backend()
        .size()
        .unwrap_or(ratatui::layout::Size {
            width: 0,
            height: 0,
        })
        .width
}

fn getattr_height(terminal: &Terminal<truant::TruantBackend>) -> u16 {
    terminal
        .backend()
        .size()
        .unwrap_or(ratatui::layout::Size {
            width: 0,
            height: 0,
        })
        .height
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
        b"\t" => {
            if app.show_panels {
                app.handle_tab();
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
                let cmd = mem::take(&mut app.prompt);
                app.prompt_cursor = 0;
                app.start_prompt_command(cmd).await;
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
