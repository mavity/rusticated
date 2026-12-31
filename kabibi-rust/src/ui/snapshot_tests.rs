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
    let mut ce = GitCommitEditor::from_commit(String::from("/repo"), &commit, true, 1);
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

#[test]
fn test_pane_focus_on_parent_faded_git_badge_stat_batch_and_clean_exit() {
    use crate::git::RepoBadgeInfo;
    use crate::ui::filepane::{FilePaneWidget, PaneEntry, PaneStatUpdate};
    use crate::ui::{AppEffect, AppWidget, Event, Host, HostHandle, KeyCode, KeyEvent, Widget};

    fn mk_entry(name: &str, is_dir: bool, size: u64) -> PaneEntry {
        PaneEntry {
            name: String::from(name),
            is_dir,
            is_exec: false,
            size,
            mode: if is_dir { 0o755 } else { 0o644 },
            meta_loaded: true,
            mod_time_str: String::new(),
            selected: false,
            git_change: None,
            git_badge: None,
        }
    }

    // 1. Pressing Enter on `..` emits LoadPaneDir with focus_name = former directory name.
    let mut app = AppWidget::new("/work/alpha/beta", false, true, Some("፧"));
    app.set_pane_entries(
        0,
        "/work/alpha/beta",
        vec![PaneEntry::parent_dir(), mk_entry("notes.txt", false, 10)],
    );
    app.handle_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
    let effects = app.drain_effects();
    assert!(
        effects.iter().any(|e| matches!(
            e,
            AppEffect::LoadPaneDir {
                pane: 0,
                dir,
                focus_name: Some(name)
            } if dir == "/work/alpha" && name == "beta"
        )),
        "Enter on .. must emit LoadPaneDir with focus_name=Some(\"beta\"), got: {effects:?}"
    );

    // 2. set_entries_focus highlights `focus_name` and scrolls to its column.
    let mut pane = FilePaneWidget::new("/work/alpha");
    pane.last_width = 40;
    pane.last_height = 8; // 4 items per col, 2 cols visible
    let mut items = vec![PaneEntry::parent_dir()];
    for i in 0..12 {
        items.push(mk_entry(&format!("dir_{i:02}"), true, 0));
    }
    items.push(mk_entry("beta", true, 0));
    pane.set_entries_focus("/work/alpha", items, Some("beta"), false);
    assert_eq!(pane.selected_item().map(|e| e.name.as_str()), Some("beta"));
    assert!(
        pane.first_visible_col > 0,
        "selected column for 'beta' should scroll into view"
    );
    assert!(!pane.stats_done);

    // 3. apply_stat_batch incrementally updates entry metadata and marks stats_done on complete.
    pane.apply_stat_batch(
        "/work/alpha",
        &[PaneStatUpdate {
            name: String::from("beta"),
            is_dir: true,
            is_exec: false,
            size: 0,
            mode: 0o755,
            mod_time_str: String::from("01.01.2026 00:00:00"),
        }],
        true,
    );
    assert!(pane.stats_done);
    let beta = pane.items.iter().find(|e| e.name == "beta").unwrap();
    assert!(beta.meta_loaded);
    assert_eq!(beta.mod_time_str, "01.01.2026 00:00:00");

    // 4. apply_git_badge_styled switches between faded LRU colors and full live colors.
    let mut git_pane = FilePaneWidget::new("/repo");
    git_pane.set_entries(
        "/repo",
        vec![
            PaneEntry::parent_dir(),
            mk_entry(".git", true, 0),
            mk_entry("mod.rs", false, 42),
        ],
    );
    let info = RepoBadgeInfo {
        branch: String::from("main"),
        added: 1,
        modified: 2,
        deleted: 0,
        loaded: true,
        entry_changes: vec![(String::from("mod.rs"), 'M')],
    };
    git_pane.apply_git_badge_styled(&info, true);
    assert!(git_pane.git_faded);
    let faded_buf = git_pane.render_buf(40, 8, false);
    let mut saw_faded_yellow = false;
    for y in 0..faded_buf.height {
        for x in 0..faded_buf.width {
            let c = faded_buf.get(x as i32, y as i32);
            if c.grapheme == "◈" && c.style.foreground() == crate::ui::filepane::COLOR_FADED_YELLOW {
                saw_faded_yellow = true;
            }
        }
    }
    assert!(saw_faded_yellow, "stale LRU badge must render with faded yellow glyph");

    git_pane.apply_git_badge_styled(&info, false);
    assert!(!git_pane.git_faded);
    let live_buf = git_pane.render_buf(40, 8, false);
    let mut saw_full_yellow = false;
    for y in 0..live_buf.height {
        for x in 0..live_buf.width {
            let c = live_buf.get(x as i32, y as i32);
            if c.grapheme == "◈" && c.style.foreground() == crate::ui::filepane::COLOR_YELLOW {
                saw_full_yellow = true;
            }
        }
    }
    assert!(saw_full_yellow, "fresh/settled badge must render with full yellow glyph");

    // 5. Clean exit teardown removes panels from the rendered frame.
    let mut host = Host::new(AppWidget::new("/work", false, true, Some("፧")), HostHandle::new());
    let _ = host.run_frame(80, 24);
    assert!(host.root.panels_visible);
    host.root.set_panels_visible(false);
    let _ = host.run_frame(80, 24);
    let clean_buf = host.last_buffer();
    let mut clean_screen = String::new();
    for y in 0..clean_buf.height {
        for x in 0..clean_buf.width {
            clean_screen.push_str(&clean_buf.get(x as i32, y as i32).grapheme);
        }
    }
    assert!(
        !clean_screen.contains('┌'),
        "closing panels before exit must leave no panel border on screen"
    );
}

#[test]
fn test_vt_sgr7_scroll_region_input_decoder_and_commit_editor_textinput() {
    use crate::ui::dialog::ModalDialog;
    use crate::ui::filepane::normalize_option_glyph;
    use crate::ui::git_commit_editor::{CommitEditorOutcome, CommitField, GitCommitEditor};
    use crate::ui::git_navigator::{GitNavCommit, GitRefChip, GitRefKind};
    use crate::ui::terminal::{CHAR_BLINK, Color, Rect, Terminal};
    use crate::ui::{Event, Host, HostHandle, InputDecoder, KeyCode, KeyEvent, KeyMod, RenderContext, Widget};

    // 1. InputDecoder coalesces split CSI, split paste, split UTF-8, OSC 11 theme, and Kitty base key.
    let mut dec = InputDecoder::new();
    assert!(dec.feed(b"\x1b[").is_empty());
    let evs = dec.feed(b"A");
    assert_eq!(evs, vec![Event::Key(KeyEvent::special(KeyCode::Up))]);

    assert!(dec.feed(b"\x1b[200~hel").is_empty());
    let paste_evs = dec.feed(b"lo\x1b[201~");
    assert_eq!(paste_evs, vec![Event::Paste(String::from("hello"))]);

    let e_acute = "é".as_bytes();
    assert!(dec.feed(&e_acute[..1]).is_empty());
    assert_eq!(dec.feed(&e_acute[1..]), vec![Event::Key(KeyEvent::char('é'))]);

    let osc_evs = dec.feed(b"\x1b]11;rgb:ffff/eeee/dddd\x07");
    assert_eq!(
        osc_evs,
        vec![Event::OscTheme {
            is_bg: true,
            color: Color::rgb(0xFF, 0xEE, 0xDD),
        }]
    );
    let mut host = Host::new(crate::ui::AppWidget::new("/w", false, false, Some("፧")), HostHandle::new());
    host.handle_event(&osc_evs[0]);
    assert!(host.theme.has_default_bg);
    assert_eq!(host.theme.default_background, Color::rgb(0xFF, 0xEE, 0xDD));

    // Kitty CSI-u non-ASCII Alt+key falls back to base ASCII key (`97` = 'a')
    let kitty_evs = dec.feed(b"\x1b[1092::97;3u");
    assert_eq!(kitty_evs, vec![Event::Key(KeyEvent::with_mods(KeyCode::Char('a'), KeyMod::ALT))]);

    // 2. stateful::Terminal SGR 7 reverse video (not CHAR_BLINK), colon truecolor, scroll regions, DCS.
    let mut vt = Terminal::new(10, 4);
    vt.write_str("\x1b[38:2::10:20:30m\x1b[7mX\x1b[27m\x1bPignored\x1b\\Y");
    let snap = vt.viewport_snapshot();
    let cx = snap.get(0, 0);
    assert_eq!(cx.grapheme, "X");
    assert!(!cx.style.has_attribute(CHAR_BLINK), "SGR 7 must not set CHAR_BLINK");
    assert_eq!(cx.style.background(), Color::rgb(10, 20, 30), "SGR 7 swaps fg into bg");
    let cy = snap.get(1, 0);
    assert_eq!(cy.grapheme, "Y");
    assert_eq!(cy.style.foreground(), Color::rgb(10, 20, 30));

    // Scroll region CSI 2;3r + CSI S
    let mut vt2 = Terminal::new(5, 4);
    vt2.write_str("0000\n1111\n2222\n3333\x1b[2;3r\x1b[1S");
    let s2 = vt2.viewport_snapshot();
    assert_eq!(s2.get(0, 0).grapheme, "0");
    assert_eq!(s2.get(0, 1).grapheme, "2");
    assert_eq!(s2.get(0, 2).grapheme, " ");
    assert_eq!(s2.get(0, 3).grapheme, "3");

    // 3. Option+digit normalization and middle path elision
    assert_eq!(normalize_option_glyph('¡'), Some('1'));
    assert_eq!(normalize_option_glyph('º'), Some('0'));
    let elided = ModalDialog::elide_middle_path("/very/long/directory/path/to/some/file.rs", 20);
    assert!(elided.contains('…') && elided.chars().count() <= 20);

    // 4. GitCommitEditor real TextInput editing, visible hardware cursor, synced committer skip, confirm_close
    let sample_commit = GitNavCommit {
        oid_hex: String::from("0123456789abcdef0123456789abcdef01234567"),
        short_oid: String::from("0123456"),
        parents: vec![String::from("abcdef0123456789abcdef0123456789abcdef01")],
        author_name: String::from("Alice"),
        author_email: String::from("alice@example.com"),
        author_time: String::from("2026-12-30 10:00:00 +0000"),
        committer_name: String::from("Alice"),
        committer_email: String::from("alice@example.com"),
        committer_time: String::from("2026-12-30 10:00:00 +0000"),
        subject: String::from("Initial commit"),
        body: String::new(),
        refs: vec![GitRefChip {
            name: String::from("main"),
            kind: GitRefKind::Branch,
        }],
        added: vec![String::from("src/main.rs")],
        updated: Vec::new(),
        deleted: Vec::new(),
        lane: 0,
    };
    let mut ce = GitCommitEditor::from_commit(String::from("/repo"), &sample_commit, true, 1);
    assert!(ce.sync_committer);
    assert_eq!(ce.focus_field, CommitField::Message);
    ce.handle_ui_event(&Event::Key(KeyEvent::char('!')));
    assert!(ce.dirty);
    assert_eq!(ce.message_input.value(), "Initial commit!");

    // Render via Widget::render and confirm hardware cursor is visible inside the focused TextInput
    let ctx = RenderContext::default();
    let ansi = ce.render(Rect { x: 0, y: 0, w: 80, h: 24 }, &ctx);
    assert!(ansi.contains("\x1b[?25h"), "GitCommitEditor must show hardware cursor inside active TextInput");

    // Esc while dirty opens confirm_close; Y returns SaveAndClose; N returns Close
    assert_eq!(ce.handle_ui_event(&Event::Key(KeyEvent::special(KeyCode::Esc))), CommitEditorOutcome::Continue);
    assert!(ce.confirm_close);
    assert_eq!(ce.handle_ui_event(&Event::Key(KeyEvent::char('y'))), CommitEditorOutcome::SaveAndClose);

    // 5. Shell classifier: comments, heredocs, and `[[ ]]`
    assert!(!crate::classifier::is_incomplete_shell("echo hi # it's a comment"));
    assert!(crate::classifier::is_incomplete_shell("cat <<EOF\nhello"));
    assert!(!crate::classifier::is_incomplete_shell("cat <<EOF\nhello\nEOF"));
    assert!(crate::classifier::is_incomplete_shell("[[ -f foo"));
    assert!(!crate::classifier::is_incomplete_shell("[[ -f foo ]]"));

    // 6. AI HTTP chunked transfer decoding + CLI `-p` flag
    assert_eq!(
        crate::ai::decode_http_chunked("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"),
        "hello world"
    );
    let parsed = crate::cli::parse_args(&[
        String::from("kabibi-rust"),
        String::from("-p"),
        String::from("explain git"),
    ])
    .expect("parse -p");
    assert_eq!(
        parsed.action,
        crate::cli::CliAction::Prompt(String::from("explain git"))
    );

    // 7. ShellWidget hides PromptInput cursor while running
    let mut sh = crate::ui::shell_widget::ShellWidget::new("/work", false, Some("፧"));
    sh.running = true;
    let sh_ansi = sh.render(Rect { x: 0, y: 0, w: 80, h: 12 }, &ctx);
    assert!(
        !sh_ansi.contains("\x1b[?25h"),
        "ShellWidget must hide prompt cursor while a command is running"
    );

    // 8. gitcore ignore.rs escaped `#`/`!` and `[abc]` character classes
    let mut ig = crate::gitcore::ignore::IgnoreRules::new();
    ig.add_file("", "\\#notes.txt\n\\!important.md\nfile[0-9].log\n");
    assert!(ig.is_ignored("#notes.txt", false));
    assert!(ig.is_ignored("!important.md", false));
    assert!(ig.is_ignored("file5.log", false));
    assert!(!ig.is_ignored("filea.log", false));

    // 9. ShellWidget interactive completion popup (Tab cycles, Enter accepts)
    let mut sh_comp = crate::ui::shell_widget::ShellWidget::new("/work", false, Some("፧"));
    sh_comp.input.set_value("git c");
    sh_comp.set_completions(vec![String::from("checkout"), String::from("commit")], 4, 5);
    sh_comp.handle_event(&Event::Key(KeyEvent::special(KeyCode::Tab)));
    assert_eq!(sh_comp.completion_idx, 1);
    sh_comp.handle_event(&Event::Key(KeyEvent::special(KeyCode::Enter)));
    assert_eq!(sh_comp.input.value(), "git commit");
    assert!(sh_comp.completion_items.is_empty());

    // 10. Editor diff common prefix/suffix stripping on large unchanged files
    let old_big: Vec<String> = (0..5000).map(|i| format!("line {i}")).collect();
    let mut new_big = old_big.clone();
    new_big[2500] = String::from("line 2500 MODIFIED");
    let diff = crate::ui::editor::diff::compute_diff(&old_big, &new_big);
    assert_eq!(diff.added, 1);
    assert_eq!(diff.deleted, 1);
    let _ = old_big.len();

    // 11. Grid multi-span column deficit distribution and auto squeezing
    let mut g = crate::ui::widgets::Grid::new();
    g.columns = vec![crate::ui::widgets::Track::auto(), crate::ui::widgets::Track::auto()];
    g.rows = vec![crate::ui::widgets::Track::auto()];
    g.children.push(crate::ui::widgets::GridChild {
        row: 0,
        col: 0,
        row_span: 1,
        col_span: 2,
        child: Box::new(crate::ui::widgets::Label::new("twelve_chars")),
    });
    let gsz = g.measure(crate::ui::Constraints { max_w: 80, max_h: 5 });
    assert_eq!(gsz.w, 12);
    let gsz_sq = g.measure(crate::ui::Constraints { max_w: 8, max_h: 5 });
    assert_eq!(gsz_sq.w, 8);

    // 12. Editor regex search, backward hex search, Go-To b0x/b:/c:, 256B hex ladder, wrap movement
    let rx_lines = vec![String::from("foo 123 bar 456"), String::from("baz 789")];
    let rx_opts = crate::ui::editor::search::SearchOptions {
        case_sensitive: false,
        whole_word: false,
        regex: true,
    };
    let rx_matches = crate::ui::editor::search::find_all_matches(&rx_lines, r"\d+", rx_opts);
    assert_eq!(rx_matches.len(), 3);
    assert_eq!((rx_matches[0].row, rx_matches[0].start_char, rx_matches[0].end_char), (0, 4, 7));

    assert_eq!(
        crate::ui::editor::search::parse_jump_target("b0x1A0"),
        Some(crate::ui::editor::search::JumpTarget::ByteOffset(0x1A0))
    );
    assert_eq!(
        crate::ui::editor::search::parse_jump_target("b:416"),
        Some(crate::ui::editor::search::JumpTarget::ByteOffset(416))
    );
    assert_eq!(
        crate::ui::editor::search::parse_jump_target("c:1200"),
        Some(crate::ui::editor::search::JumpTarget::CharOffset(1200))
    );
    assert_eq!(
        crate::ui::editor::search::find_prev_hex(b"xxAByyABzz", "AB", 7),
        Some(6)
    );
    assert_eq!(
        crate::ui::editor::search::find_prev_hex(b"xxAByyABzz", "AB", 6),
        Some(2)
    );
    assert_eq!(crate::ui::editor::hex::hex_bytes_per_row(1200), 256);

    // Word-wrap vertical movement steps through wrapped sub-rows of a long logical line
    let long_line = "a".repeat(80);
    let mut ed_wrap = crate::ui::editor::Editor::open_read_only_content(
        String::from("wrap.txt"),
        format!("{long_line}\nsecond").into_bytes(),
    );
    ed_wrap.last_width = 30;
    ed_wrap.wrap_mode = true;
    ed_wrap.cursor_row = 0;
    ed_wrap.cursor_col = 2;
    ed_wrap.move_vertical(1, false);
    assert_eq!(ed_wrap.cursor_row, 0, "Down in wrapped long line should stay on row 0 sub-row 1");
    assert!(ed_wrap.cursor_col > 2, "Down in wrapped long line should advance cursor_col");
}

#[test]
fn test_editor_encodings_multiline_syntax_hex_cursor_git_remote_and_ai_schemas() {
    use crate::ai::{ModelConfig, build_http_request, parse_endpoint_url, parse_sse_line, render_thought_ansi};
    use crate::gitcore::remote::{RemoteUrl, parse_git_credentials, parse_netrc};
    use crate::ui::editor::encoding::{LineEnding, TextEncoding, decode_bytes, encode_lines};
    use crate::ui::editor::render::{COLOR_SYN_COMMENT, tokenize_line_colors_stateful};

    // 1. Full 15-encoding registry roundtrip (ISO-8859-2/5/15, Win-1250/1251, KOI8-R, MacRoman)
    assert_eq!(TextEncoding::ALL.len(), 15);
    for (enc, sample) in [
        (TextEncoding::Iso8859_15, "Price: 50€ ŠŽ"),
        (TextEncoding::Windows1251, "Привет мир"),
        (TextEncoding::Koi8R, "Привет"),
        (TextEncoding::Iso8859_2, "Český jazyk"),
        (TextEncoding::Windows1250, "Łódź €"),
        (TextEncoding::MacRoman, "Apple™ €"),
    ] {
        let encoded = encode_lines(&[sample.to_string()], LineEnding::Lf, enc);
        let (decoded, _) = decode_bytes(&encoded, enc);
        assert_eq!(decoded[0], sample, "roundtrip failed for {enc:?}");
    }

    // 2. Multi-line `/* ... */` block comment state carried across lines
    let (c1, in_bc1) = tokenize_line_colors_stateful("let x = 1; /* start", "Rust", false);
    assert!(in_bc1);
    assert_eq!(c1[11].0, COLOR_SYN_COMMENT);
    let (c2, in_bc2) = tokenize_line_colors_stateful("still comment */ let y = 2;", "Rust", in_bc1);
    assert!(!in_bc2);
    assert_eq!(c2[0].0, COLOR_SYN_COMMENT);
    assert_ne!(c2[20].0, COLOR_SYN_COMMENT);

    // 3. Hex hardware cursor & nibble Right/Left navigation
    let mut ed_hex = crate::ui::editor::Editor::open_read_only_content(
        String::from("bin.dat"),
        vec![0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01],
    );
    assert!(ed_hex.hex_mode);
    assert!(ed_hex.hex_nibble_high);
    let (_buf1, cur1) = ed_hex.render_cellbuf(80, 10);
    assert!(cur1.visible, "hex mode must show hardware cursor");
    ed_hex.handle_ui_event(&Event::Key(KeyEvent::special(KeyCode::Right)));
    assert!(!ed_hex.hex_nibble_high, "Right moves from high nibble to low nibble");
    let (_buf2, cur2) = ed_hex.render_cellbuf(80, 10);
    assert_eq!(cur2.x, cur1.x + 1, "low nibble cursor must advance by 1 cell");

    // 4. Git remote URL & credential parsing
    let rurl = RemoteUrl::parse("git@github.com:mihai/rustica.git").expect("ssh parse");
    assert_eq!(rurl.scheme, "ssh");
    assert_eq!(rurl.host, "github.com");
    assert_eq!(
        rurl.smart_http_info_refs("git-upload-pack"),
        "https://github.com/mihai/rustica.git/info/refs?service=git-upload-pack"
    );
    let cred = parse_git_credentials("https://alice:secret123@github.com\n", "github.com")
        .expect("git-credentials match");
    assert!(cred.basic_auth_header().starts_with("Basic "));
    let ncred = parse_netrc("machine gitlab.com login bob password tok\n", "gitlab.com")
        .expect("netrc match");
    assert_eq!(ncred.username, "bob");
    assert_eq!(ncred.password, "tok");

    // 5. AI OpenRouter/Copilot endpoints, native tool schemas, and reasoning rendering
    let or_cfg = ModelConfig::parse_command("openrouter anthropic/claude-3.7-sonnet").unwrap();
    assert_eq!(or_cfg.endpoint, "https://openrouter.ai/api/v1");
    let parsed = parse_endpoint_url(&or_cfg.endpoint).unwrap();
    let req = String::from_utf8(build_http_request(&or_cfg, &parsed, "hello")).unwrap();
    assert!(req.contains("\"tools\":"));
    assert!(req.contains("\"file_edit\""));
    let thought = parse_sse_line("openai", r#"data: {"choices":[{"delta":{"reasoning_content":"checking"}}]}"#);
    assert!(thought.as_deref().unwrap_or("").contains("checking"));
    assert!(render_thought_ansi("step 1").contains("\x1b[2;3;38;2;148;163;184m"));
}

#[test]
fn test_shell_live_vt_markdown_ps1_streaming_pager_ai_json_tools_smart_http_and_aux() {
    use crate::ai::{AiTool, extract_tool_directives};
    use crate::aux_tools::{
        build_cdp_request, compare_semver, dispatch_vscode_rpc, is_safe_web_url,
        parse_cdp_ws_url, parse_github_release_tag, parse_proc_mounts,
    };
    use crate::gitcore::remote::{RemoteUrl, build_smart_http_refs_request, parse_pkt_line_refs};
    use crate::ui::pager::PagerWidget;
    use crate::ui::shell_widget::{
        BlockKind, BlockStatus, ShellWidget, expand_ps1, render_markdown_ansi,
    };

    // 1. Incremental live_vt overwrites carriage-return progress in place
    let mut sw = ShellWidget::new("/work", false, Some("፧"));
    let bid = sw.push_block(BlockKind::Command, "download", BlockStatus::Active);
    sw.append_output(bid, "Progress 10%");
    let _ = sw.blocks.last_mut().unwrap().render_buf_mut(40);
    sw.append_output(bid, "\rProgress 99%");
    let buf = sw.blocks.last_mut().unwrap().render_buf_mut(40);
    let mut rendered = String::new();
    for y in 0..buf.height {
        for x in 0..buf.width {
            rendered.push_str(&buf.get(x as i32, y as i32).grapheme);
        }
        rendered.push('\n');
    }
    assert!(rendered.contains("Progress 99%"), "expected overwritten progress:\n{rendered}");
    assert!(!rendered.contains("Progress 10%"), "old CR line should be overwritten:\n{rendered}");

    // 2. Markdown ANSI renderer & $PS1 expansion
    let md = render_markdown_ansi("# Title\n- **bold** and `code`\n```rs\nfn a() {}\n```");
    assert!(md.contains("\x1b[1;38;2;255;215;0mTitle\x1b[0m"));
    assert!(md.contains("•"));
    assert!(md.contains("\x1b[38;2;158;206;106mcode\x1b[0m"));
    assert!(md.contains("\x1b[38;2;121;192;255m  fn a() {}\x1b[0m"));
    let ps1 = expand_ps1(r"\W\$ ", "/home/dev/project");
    assert_eq!(ps1, "project$ ");

    // 3. Streaming PagerWidget
    let mut pg = PagerWidget::new_streaming("live.log");
    pg.append_chunk("line 1\nline 2\n");
    let pbuf = pg.render_cellbuf(60, 4);
    let status: String = (0..pbuf.width)
        .map(|x| pbuf.get(x as i32, 3).grapheme)
        .collect();
    assert!(status.contains("streaming"));
    pg.finish_stream();
    let pbuf2 = pg.render_cellbuf(60, 4);
    let status2: String = (0..pbuf2.width)
        .map(|x| pbuf2.get(x as i32, 3).grapheme)
        .collect();
    assert!(!status2.contains("streaming"));

    // 4. Native JSON tool-call parsing in AI
    let json_reply = r#"{"tool_calls":[{"function":{"name":"file_edit","arguments":{"path":"a.rs","anchor":"L4#abcd","new_line":"let z = 1;"}}}]}"#;
    let parsed_tools = extract_tool_directives(json_reply);
    assert_eq!(
        parsed_tools,
        vec![AiTool::FileEdit {
            path: String::from("a.rs"),
            line_no: 4,
            expected_hash: String::from("abcd"),
            new_line: String::from("let z = 1;"),
        }]
    );

    // 5. Git Smart-HTTP pkt-line parsing & request builder
    let oid = "1111111111111111111111111111111111111111";
    let line = format!("{oid} refs/heads/main\0multi_ack\n");
    let pkt = format!("001e# service=git-upload-pack\n0000{:04x}{line}0000", line.len() + 4);
    let refs = parse_pkt_line_refs(pkt.as_bytes());
    assert_eq!(refs, vec![(String::from("refs/heads/main"), oid.to_string())]);
    let rurl = RemoteUrl::parse("https://github.com/a/b.git").unwrap();
    let req = String::from_utf8(build_smart_http_refs_request(&rurl, "git-upload-pack", None)).unwrap();
    assert!(req.starts_with("GET /a/b.git/info/refs?service=git-upload-pack HTTP/1.1"));

    // 6. Auxiliary subsystems (url_open, updater, browser CDP, mount, vscode RPC)
    assert!(is_safe_web_url("https://example.com/a?b=1"));
    assert!(!is_safe_web_url("javascript:alert(1)"));
    assert_eq!(compare_semver("0.10.8", "v0.11.0"), core::cmp::Ordering::Less);
    assert_eq!(parse_github_release_tag(r#"{"tag_name":"v1.2.3"}"#).as_deref(), Some("v1.2.3"));
    assert!(build_cdp_request(7, "Page.navigate", r#"{"url":"https://a"}"#).contains("\"id\":7"));
    assert_eq!(
        parse_cdp_ws_url(r#"[{"webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/page/1"}]"#).as_deref(),
        Some("ws://127.0.0.1:9222/devtools/page/1")
    );
    let mounts = parse_proc_mounts("/dev/sda1 / ext4 rw 0 0\n");
    assert_eq!(mounts.len(), 1);
    assert_eq!(mounts[0].fstype, "ext4");
    assert!(dispatch_vscode_rpc(r#"{"id":"9","method":"ping"}"#, "/work").contains("\"pong\""));

    // 7. Runtime platform path & live Git Navigator via standard `gix_discover::upwards`
    if std::system_info::is_windows_host() {
        assert!(std::path::Path::new(r"C:\Users\mihai\rustica").is_absolute());
        assert_eq!(
            std::path::Path::new(r"C:\Users\mihai\rustica").parent(),
            Some(std::path::Path::new(r"C:\Users\mihai"))
        );
        assert_eq!(
            std::path::Path::new(r"C:\Users").parent(),
            Some(std::path::Path::new(r"C:\"))
        );
        assert_eq!(std::path::Path::new(r"C:\").parent(), None);
        assert_eq!(
            std::path::Path::new(r"C:\Users\mihai\rustica").join(".git").as_str(),
            r"C:\Users\mihai\rustica\.git"
        );
    }
    std::spawn!(async {
        if let Ok(cwd) = std::env::current_dir() {
            let cwd_str = cwd.to_string();
            if std::fs::metadata(&std::path::Path::new(&cwd_str).join(".git").to_string())
                .await
                .is_ok()
            {
                let nav = crate::ui::git_navigator::load_git_nav_state(&cwd_str, 5)
                    .await
                    .expect("load_git_nav_state must succeed via gix_discover::upwards on host cwd");
                assert!(!nav.commits.is_empty(), "expected commits from live repo");
            }
        }
    });
}
