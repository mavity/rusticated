//! Golden snapshot parity tests comparing `Host<AppWidget>` against Go
//! `kabibi/ui/app/snapshot/*.snap` fixtures.

use crate::git::RepoBadgeInfo;
use crate::ui::widget::Widget;
use crate::ui::app_widget::AppWidget;
use crate::ui::filepane::{PaneEntry, format_git_badge, format_mode_perm};
use crate::ui::host::Host;
use crate::ui::terminal::{Color, Terminal, to_ansi};
use crate::ui::widget::{Event, HostHandle, KeyCode, KeyEvent};

fn fixture_entries() -> Vec<PaneEntry> {
    vec![
        PaneEntry::parent_dir(),
        PaneEntry {
            name: String::from("docs"),
            is_dir: true,
            is_exec: false,
            size: 0,
            mode: 0o755,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        },
        PaneEntry {
            name: String::from("src"),
            is_dir: true,
            is_exec: false,
            size: 0,
            mode: 0o755,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        },
        PaneEntry {
            name: String::from("build.sh"),
            is_dir: false,
            is_exec: true,
            size: 1200,
            mode: 0o755,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        },
        PaneEntry {
            name: String::from("main.go"),
            is_dir: false,
            is_exec: false,
            size: 3000,
            mode: 0o644,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        },
        PaneEntry {
            name: String::from("README.md"),
            is_dir: false,
            is_exec: false,
            size: 2072,
            mode: 0o644,
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        },
    ]
}

#[test]
fn test_initial_humble_stack_matches_go_snapshot_structure() {
    let app = AppWidget::new("", false, false, Some("፧"));
    let mut host = Host::new(app, HostHandle::new());
    let ansi = host.run_frame(80, 24);
    assert!(!ansi.contains("\x1b[?1049h"), "must not enter alt screen");
    assert!(!ansi.contains("\x1b[2J"), "must not emit full screen clear");

    let buf = host.last_buffer();
    assert_eq!(buf.height, 6, "initial humble stack should be 6 rows (4 banner + 1 prompt + 1 footer)");
    let row0: String = (0..80).map(|x| buf.get(x, 0).grapheme).collect();
    assert!(row0.contains("🐚︎ K A B I B I : wearable shell v"), "row0={row0}");
    let row2: String = (0..80).map(|x| buf.get(x, 2).grapheme).collect();
    assert!(row2.contains("file manager (Escape)"), "row2={row2}");
    let row4: String = (0..80).map(|x| buf.get(x, 4).grapheme).collect();
    assert!(row4.starts_with('፧'), "row4={row4}");
}

#[test]
fn test_typing_echo_hello_matches_go_highlighting() {
    let app = AppWidget::new("", false, false, Some("፧"));
    let mut host = Host::new(app, HostHandle::new());
    for ch in "echo hello".chars() {
        host.handle_event(&Event::Key(KeyEvent::char(ch)));
    }
    let _ = host.run_frame(80, 24);
    let buf = host.last_buffer();
    assert_eq!(buf.height, 6);
    assert_eq!(buf.get(0, 4).grapheme, "፧");
    assert_eq!(buf.get(1, 4).grapheme, "e");
    assert_eq!(buf.get(1, 4).style.foreground(), Color::rgb(91, 130, 166));
    assert_eq!(buf.get(6, 4).grapheme, "h");
    assert!(buf.get(6, 4).style.has_attribute(crate::ui::CHAR_BOLD));
}

#[test]
fn test_blue_panels_open_overlays_top_18_rows_with_shell_below() {
    let mut app = AppWidget::new("/workspace/left", false, false, Some("፧"));
    app.set_pane_entries(0, "/workspace/left", fixture_entries());
    app.set_pane_entries(1, "/workspace/right", fixture_entries());
    let mut host = Host::new(app, HostHandle::new());
    let _ = host.run_frame(80, 24);

    // Toggle blue panels via Ctrl+O
    host.handle_event(&Event::Key(KeyEvent::ctrl('o')));
    let _ = host.run_frame(80, 24);
    let buf = host.last_buffer();
    assert_eq!(buf.height, 24);

    // Row 0: dual panels top border with shared center `┬` at col 39
    assert_eq!(buf.get(0, 0).grapheme, "┌");
    assert_eq!(buf.get(39, 0).grapheme, "┬");
    assert_eq!(buf.get(79, 0).grapheme, "┐");
    assert_eq!(buf.get(0, 0).style.background(), Color(0x0000A8));

    // Row 17: bottom border of dual panels with `[5]──6,272b` and shared `┴`
    assert_eq!(buf.get(0, 17).grapheme, "└");
    assert_eq!(buf.get(39, 17).grapheme, "┴");
    assert_eq!(buf.get(79, 17).grapheme, "┘");
    let row17: String = (0..80).map(|x| buf.get(x, 17).grapheme).collect();
    assert!(row17.contains("[5]"), "expected count badge in row17: {row17}");
    assert!(row17.contains("6,272b"), "expected byte total in row17: {row17}");

    // Rows 18..23: shell stack remains visible in bottom 6 rows!
    let row18: String = (0..80).map(|x| buf.get(x, 18).grapheme).collect();
    assert!(row18.contains("K A B I B I"), "expected banner below panels on row 18: {row18}");
    let row22: String = (0..80).map(|x| buf.get(x, 22).grapheme).collect();
    assert!(row22.starts_with('፧'), "expected prompt on row 22: {row22}");
}

#[test]
fn test_blue_panels_mkdir_dialog_and_shadow() {
    let mut app = AppWidget::new("/workspace/left", false, true, Some("፧"));
    app.set_pane_entries(0, "/workspace/left", fixture_entries());
    app.set_pane_entries(1, "/workspace/right", fixture_entries());
    let mut host = Host::new(app, HostHandle::new());
    let _ = host.run_frame(80, 24);

    // Press F7 to open Make Directory modal
    host.handle_event(&Event::Key(KeyEvent::special(KeyCode::F(7))));
    let _ = host.run_frame(80, 24);
    let buf = host.last_buffer();
    let rendered = to_ansi(buf);
    assert!(rendered.contains("Make Directory"));
    assert!(rendered.contains("Create directory:"));
    assert!(rendered.contains("Cancel"));

    // Verify rounded dialog corners and feathered shadow darkening on the blue panel behind it
    let mut found_corner = None;
    for y in 0..24 {
        for x in 0..80 {
            if buf.get(x, y).grapheme == "╭" {
                found_corner = Some((x, y));
                break;
            }
        }
        if found_corner.is_some() {
            break;
        }
    }
    let (dx, dy) = found_corner.expect("expected rounded dialog top-left corner ╭");
    assert_eq!(buf.get(dx, dy).style.background(), Color(0x2D3642));
    // One column to the right of the 60-wide dialog should have a darkened blue shadow (< 0xA8)
    let shadow_bg = buf.get(dx + 60, dy + 1).style.background();
    let (_, _, sb) = shadow_bg.to_rgb();
    assert!(sb < 0xA8 && sb > 0, "expected feathered blue drop shadow, got {shadow_bg:?}");
}

#[test]
fn test_live_git_badge_and_mode_formatting() {
    assert_eq!(format_mode_perm(0o755, true), "drwxr-xr-x");
    assert_eq!(format_mode_perm(0o644, false), "-rw-r--r--");
    assert_eq!(format_mode_perm(0o755, false), "-rwxr-xr-x");

    let live = RepoBadgeInfo {
        branch: String::from("main"),
        added: 2,
        modified: 5,
        deleted: 1,
        loaded: true,
        entry_changes: vec![(String::from("src"), 'M')],
    };
    assert_eq!(format_git_badge(&live), "main ✚2 ◈5 ✕1");

    let clean = RepoBadgeInfo {
        branch: String::from("main"),
        added: 0,
        modified: 0,
        deleted: 0,
        loaded: true,
        entry_changes: Vec::new(),
    };
    assert_eq!(format_git_badge(&clean), "main");
}

#[test]
fn test_vt_terminal_roundtrip_and_vs15_width() {
    let mut vt = Terminal::new(40, 6);
    vt.write_str("🐚︎ K A B I B I\r\n\x1b[1;38;2;91;130;166mecho\x1b[39m hello");
    let (buf, _) = vt.snapshot();
    assert_eq!(buf.get(0, 0).grapheme, "🐚︎");
    assert_eq!(buf.get(1, 0).grapheme, " ");
    assert_eq!(buf.get(2, 0).grapheme, "K");
    assert_eq!(buf.get(0, 1).grapheme, "e");
    assert_eq!(buf.get(0, 1).style.foreground(), Color::rgb(91, 130, 166));
}

#[test]
fn test_gitcore_oid_ignore_and_tree_parsing() {
    use crate::gitcore::{IgnoreRules, Oid, store::parse_tree};

    let oid = Oid::hash_blob(b"hello\n");
    assert_eq!(oid.to_hex(), "ce013625030ba8dba906f756967f9e9ca394464a");

    let mut rules = IgnoreRules::new();
    rules.add_file("", "target/\n*.log\n!keep.log\n");
    assert!(rules.is_ignored("target", true));
    assert!(rules.is_ignored("app.log", false));
    assert!(!rules.is_ignored("keep.log", false));
    assert!(rules.is_ignored(".git", true));

    let mut raw_tree = Vec::new();
    raw_tree.extend_from_slice(b"100644 README.md\0");
    raw_tree.extend_from_slice(&oid.0);
    let parsed = parse_tree(&raw_tree);
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].name, "README.md");
    assert_eq!(parsed[0].oid, oid);
}

#[test]
fn test_filepane_exec_glyph_and_dualpane_exact_split() {
    let mut app = AppWidget::new("/workspace/left", false, true, Some("፧"));
    app.set_pane_entries(0, "/workspace/left", fixture_entries());
    app.set_pane_entries(1, "/workspace/right", fixture_entries());
    let mut host = Host::new(app, HostHandle::new());
    assert!(host.startup_sequence().contains("\x1b[>29u"));
    let _ = host.run_frame(80, 24);
    let buf = host.last_buffer();
    // Row 4 is `build.sh` (executable): must use `▸` (NOT `*`) and Go green `0x00FF87`.
    let row4: String = (0..39).map(|x| buf.get(x, 4).grapheme).collect();
    assert!(row4.contains("build.sh▸"), "expected `▸` exec indicator, got: {row4}");
    assert!(!row4.contains("build.sh*"), "must not append `*` for executables: {row4}");
    assert_eq!(buf.get(1, 4).style.foreground(), Color(0x00FF87));
    // Exact Go split at w=80: col 39 is the shared center divider.
    assert_eq!(buf.get(39, 0).grapheme, "┬");
    assert_eq!(buf.get(39, 15).grapheme, "┼");
    assert_eq!(buf.get(39, 17).grapheme, "┴");
}

#[test]
fn test_dialogs_keybindings_select_mask_and_restore_panels() {
    let mut app = AppWidget::new("/workspace/left", false, true, Some("፧"));
    app.set_pane_entries(0, "/workspace/left", fixture_entries());
    app.set_pane_entries(1, "/workspace/right", fixture_entries());

    // `+` opens SelectMask dialog and selects `*.sh`
    app.handle_event(&Event::Key(KeyEvent::char('+')));
    assert!(app.dialog.is_some());
    if let Some(d) = app.dialog.as_mut() {
        if let Some(inp) = d.input.as_mut() {
            inp.set_value("*.sh");
        }
    }
    app.handle_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
    assert!(app.dialog.is_none());
    assert_eq!(app.panels.left.marked_names(), vec!["build.sh"]);

    // `Ctrl+]` inserts right pane directory into prompt
    app.handle_event(&Event::Key(KeyEvent::ctrl(']')));
    assert!(app.shell.input.value().contains("/workspace/right"));

    // Submitting command hides panels and sets restore_panels_after_command
    app.handle_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
    assert!(!app.panels_visible);
    assert!(app.restore_panels_after_command);
    app.on_shell_command_finished();
    assert!(app.panels_visible);
    assert!(!app.restore_panels_after_command);

    // `F2` opens Rename dialog for selected item
    app.panels.left.selected_idx = 1;
    app.handle_event(&Event::Key(KeyEvent::special(KeyCode::F(2))));
    assert!(app.dialog.is_some());
    assert_eq!(app.dialog.as_ref().unwrap().title, "Rename");
    app.handle_event(&Event::Key(KeyEvent::special(KeyCode::Esc)));
    assert!(app.dialog.is_none());

    // `Ctrl+F` opens Find Files dialog
    app.handle_event(&Event::Key(KeyEvent::ctrl('f')));
    assert_eq!(app.dialog.as_ref().unwrap().title, "Find Files");
}

#[test]
fn test_git_navigator_and_commit_editor_render() {
    use crate::ui::git_commit_editor::GitCommitEditor;
    use crate::ui::git_navigator::{GitNavAction, GitNavCommit, GitNavState, GitRefChip, GitRefKind};

    let commit = GitNavCommit {
        oid_hex: String::from("0123456789abcdef0123456789abcdef01234567"),
        short_oid: String::from("0123456"),
        parents: vec![String::from("fedcba9876543210fedcba9876543210fedcba98")],
        author_name: String::from("Alice"),
        author_email: String::from("alice@example.com"),
        author_time: String::from("1700000000"),
        committer_name: String::from("Alice"),
        committer_email: String::from("alice@example.com"),
        committer_time: String::from("1700000000"),
        subject: String::from("Initial async git commit"),
        body: String::from("Body details"),
        refs: vec![
            GitRefChip { name: String::from("HEAD"), kind: GitRefKind::Head },
            GitRefChip { name: String::from("main"), kind: GitRefKind::Branch },
        ],
        added: vec![String::from("src/main.rs")],
        updated: vec![String::from("Cargo.toml")],
        deleted: Vec::new(),
        lane: 0,
    };

    let mut nav = GitNavState::new(String::from("/repo"), vec![commit.clone()]);
    let buf = nav.render_buf(100, 16, true);
    let mut text = String::new();
    for y in 0..buf.height {
        for x in 0..buf.width {
            text.push_str(&buf.get(x as i32, y as i32).grapheme);
        }
        text.push('\n');
    }
    assert!(text.contains("0123456"));
    assert!(text.contains("Initial async git commit"));
    assert!(text.contains("src/main.rs"));

    // Right focuses inspector, Enter opens file diff
    assert!(nav.handle_key(&KeyEvent::special(KeyCode::Right)).is_none());
    assert!(nav.inspector_focused);
    let act = nav.handle_key(&KeyEvent::special(KeyCode::Enter));
    assert!(matches!(act, Some(GitNavAction::OpenFileDiff { .. })));

    // Commit editor renders header, HEAD badge, and fields
    let ce = GitCommitEditor::from_commit(String::from("/repo"), &commit, true, 1);
    let cbuf = ce.render_cellbuf(90, 20);
    let mut ctext = String::new();
    for y in 0..cbuf.height {
        for x in 0..cbuf.width {
            ctext.push_str(&cbuf.get(x as i32, y as i32).grapheme);
        }
        ctext.push('\n');
    }
    assert!(ctext.contains("Commit Editor"));
    assert!(ctext.contains("HEAD"));
    assert!(ctext.contains("Alice"));
    assert!(ctext.contains("Initial async git commit"));
}

#[test]
fn test_in_process_pipeline_pager_wizard_and_git_color() {
    use crate::coreutil_ctx::try_run_in_process_pipeline;
    use crate::git_builtin::colorize_git_output;
    use crate::ui::pager::PagerWidget;
    use crate::ui::wizard::{WizardOutcome, WizardWidget};

    std::spawn!(async {
        let env = std::collections::HashMap::new();
        // Multi-stage pipeline: echo -> tr -> grep (TTY color only on last stage!)
        let res = try_run_in_process_pipeline(
            "echo alpha beta | tr a-z A-Z | grep BETA",
            "/work",
            &env,
            80,
            24,
            true,
        )
        .await
        .expect("pipeline handled in-process");
        assert_eq!(res.exit_code, 0);
        assert!(res.stdout.contains("\x1b[1;31mBETA\x1b[0m"));
        assert!(!res.page_output);

        // Pipe into `more` sets `page_output = true`
        let paged = try_run_in_process_pipeline("echo line1 | more", "/work", &env, 80, 24, true)
            .await
            .expect("more pipeline");
        assert!(paged.page_output);
        assert_eq!(paged.stdout, "line1\n");
    });

    // Git ANSI colorization
    let colored_diff = colorize_git_output("diff", "@@ -1 +1 @@\n-old\n+new\n");
    assert!(colored_diff.contains("\x1b[36m@@ -1 +1 @@\x1b[0m"));
    assert!(colored_diff.contains("\x1b[31m-old\x1b[0m"));
    assert!(colored_diff.contains("\x1b[32m+new\x1b[0m"));

    // PagerWidget scrolling and quit
    let mut pg = PagerWidget::new("test", "a\nb\nc\nd\ne\n");
    let pbuf = pg.render_cellbuf(60, 4);
    let ptext: String = (0..pbuf.width)
        .map(|x| pbuf.get(x as i32, 3).grapheme)
        .collect();
    assert!(ptext.contains("--More--"));
    pg.handle_event(&Event::Key(KeyEvent::char('j')));
    assert_eq!(pg.scroll, 1);
    pg.handle_event(&Event::Key(KeyEvent::char('q')));
    assert!(pg.closed);

    // WizardWidget choose + quick numeric hotkey
    let mut wiz = WizardWidget::choose(
        "model_provider",
        "AI Model Setup",
        "Choose provider:",
        vec![String::from("OpenAI"), String::from("Anthropic")],
    );
    wiz.handle_event(&Event::Key(KeyEvent::char('2')));
    assert_eq!(
        wiz.take_outcome(),
        Some(WizardOutcome::Submitted(String::from("Anthropic")))
    );

    // Regression test: `/model` wizard renders completed choices trail + opaque box in humble-stack mode
    assert_eq!(crate::ui::wizard::mask_secret("sk-1234567890abcd"), "sk-1••••abcd");
    assert_eq!(crate::ui::wizard::mask_secret(""), "(env / none)");

    let mut app = AppWidget::new("/work", false, false, Some("፧"));
    app.wizard = Some(
        WizardWidget::confirm(
            "model_confirm",
            "AI Model Setup — Confirm",
            "Save this configuration to ~/.kabibi/config.json?",
            true,
        )
        .with_completed(vec![
            (String::from("Provider"), String::from("openai")),
            (String::from("Model"), String::from("gpt-4o")),
            (String::from("Endpoint"), String::from("https://api.openai.com/v1")),
            (String::from("API Key"), String::from("sk-1••••abcd")),
        ]),
    );
    let mut host = Host::new(app, HostHandle::new());
    let _ = host.run_frame(80, 24);
    let buf = host.last_buffer();
    let mut screen = String::new();
    for y in 0..buf.height {
        for x in 0..buf.width {
            screen.push_str(&buf.get(x as i32, y as i32).grapheme);
        }
        screen.push('\n');
    }
    assert!(buf.height >= 14, "wizard must expand humble-stack height, got {}", buf.height);
    assert!(screen.contains("AI Model Setup"), "wizard title missing:\n{screen}");
    assert!(screen.contains("Confirm"), "wizard step label missing:\n{screen}");
    assert!(screen.contains("✓ Provider"), "completed provider missing:\n{screen}");
    assert!(screen.contains("gpt-4o"), "completed model missing:\n{screen}");
    assert!(screen.contains("sk-1••••abcd"), "masked secret missing:\n{screen}");

    // Typing step in WizardWidget reuses TextInput and emits a visible hardware cursor inside the field
    let mut app_txt = AppWidget::new("/work", false, false, Some("፧"));
    let mut wiz_sec = WizardWidget::secret(
        "model_apikey",
        "AI Model Setup — API Key",
        "API key:",
        "Enter key",
    );
    wiz_sec.handle_event(&Event::Key(KeyEvent::char('s')));
    wiz_sec.handle_event(&Event::Key(KeyEvent::char('k')));
    app_txt.wizard = Some(wiz_sec);
    let mut host_txt = Host::new(app_txt, HostHandle::new());
    let ansi_txt = host_txt.run_frame(80, 24);
    assert!(
        ansi_txt.contains("\x1b[?25h"),
        "typing wizard step must show hardware cursor"
    );
    let sec_buf = host_txt.last_buffer();
    let mut sec_screen = String::new();
    for y in 0..sec_buf.height {
        for x in 0..sec_buf.width {
            sec_screen.push_str(&sec_buf.get(x as i32, y as i32).grapheme);
        }
        sec_screen.push('\n');
    }
    assert!(sec_screen.contains("••"), "secret TextInput must mask typed chars:\n{sec_screen}");
    assert!(!sec_screen.contains("sk"), "secret TextInput must not leak raw chars:\n{sec_screen}");

    // Multiline RouteIncomplete continuation: Enter on unclosed quote appends newline instead of submitting
    let mut sh = crate::ui::shell_widget::ShellWidget::new("/work", false, Some("፧"));
    sh.input.set_value("echo \"unclosed");
    sh.handle_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
    assert!(
        sh.pending_actions.is_empty(),
        "unclosed quote should not submit line"
    );
    assert_eq!(sh.input.value(), "echo \"unclosed\n");

    // Spinner line on active block
    let sbid = sh.push_block(
        crate::ui::shell_widget::BlockKind::Command,
        "sleep 1",
        crate::ui::shell_widget::BlockStatus::Active,
    );
    sh.set_spinner(sbid, 2, "running…");
    let anim = sh.blocks.iter().find(|b| b.id == sbid).unwrap().anim_line.clone();
    assert!(anim.contains("⠹") && anim.contains("running…"));

    // SGR mouse decoding + PagerWidget wheel scrolling
    let evs = crate::ui::widget::decode_events(b"\x1b[<65;10;5M\x1b[<64;10;5M\x1b[<0;12;3M\x1b[<0;12;3m");
    assert_eq!(evs.len(), 4);
    let mut pg_m = PagerWidget::new("mouse", "0\n1\n2\n3\n4\n5\n6\n7\n8\n");
    pg_m.handle_event(&evs[0]); // WheelDown
    assert_eq!(pg_m.scroll, 3);
    pg_m.handle_event(&evs[1]); // WheelUp
    assert_eq!(pg_m.scroll, 0);
}
