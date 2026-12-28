use ::std::time::{Duration, Instant};
use std::collections::HashMap;
use std::fs::read_dir;

use crate::editor::Editor;
use crate::file_ops::{self, base_name, join_path};
use crate::shell::{CommandBlock, ShellSession};

const MAX_COMMAND_BLOCKS: usize = 64;
const MAX_CMD_HISTORY: usize = 128;

#[derive(Clone)]
pub struct FileItem {
    pub name: String,
    pub is_dir: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ChatState {
    Closed,
    Open,
}

#[derive(Debug, Clone)]
pub enum ModalAction {
    Copy { src: String },
    Move { src: String },
    Mkdir { parent_dir: String },
    Delete { target: String, is_dir: bool },
}

#[derive(Debug, Clone)]
pub enum Modal {
    Input {
        title: String,
        label: String,
        value: String,
        action: ModalAction,
    },
    Confirm {
        title: String,
        message: String,
        action: ModalAction,
    },
}

pub struct App {
    // File manager state
    pub left_files: Vec<FileItem>,
    pub right_files: Vec<FileItem>,
    pub left_selected: usize,
    pub right_selected: usize,
    pub current_left_dir: String,
    pub current_right_dir: String,
    pub show_panels: bool,
    // Bash prompt / persistent interactive shell & CommandBlock plume state
    pub prompt: String,
    pub prompt_cursor: usize,
    pub cmd_history: Vec<String>,
    pub history_idx: Option<usize>,
    pub history_draft: String,
    pub blocks: Vec<CommandBlock>,
    pub plume_scroll: usize,
    pub next_block_id: u64,
    pub shell: ShellSession,
    pub running_sentinel: Option<String>,
    // Modal & Editor overlays
    pub modal: Option<Modal>,
    pub editor: Option<Editor>,
    pub status_msg: Option<String>,
    // AI chat state
    pub disable_ai: bool,
    pub chat_state: ChatState,
    pub chat_input: String,
    pub chat_messages: Vec<String>,
    pub chat_scroll: usize, // 0 means pinned to latest message
    // focus / misc
    pub should_quit: bool,
    pub active_pane: u8, // 0 = left, 1 = right, 2 = chat when open
    // Tab handling state
    pub tab_counter: u8, // counts consecutive Tab presses
    pub last_tab_instant: Option<std::time::Instant>,
    pub history: HashMap<String, usize>,
}

impl App {
    pub async fn new(disable_ai: bool) -> Self {
        extern crate std as real_std;
        let p = real_std::env::current_dir().unwrap_or_else(|_| real_std::path::PathBuf::from("."));
        let p_str = p.to_string_lossy().into_owned();
        Self {
            left_files: Self::load_dir(&p_str).await,
            right_files: Self::load_dir(&p_str).await,
            left_selected: 0,
            right_selected: 0,
            current_left_dir: p_str.clone(),
            current_right_dir: p_str,
            show_panels: true,
            prompt: String::new(),
            prompt_cursor: 0,
            cmd_history: Vec::new(),
            history_idx: None,
            history_draft: String::new(),
            blocks: Vec::new(),
            plume_scroll: 0,
            next_block_id: 1,
            shell: ShellSession::new(),
            running_sentinel: None,
            modal: None,
            editor: None,
            status_msg: None,
            disable_ai,
            chat_state: ChatState::Closed,
            chat_input: String::new(),
            chat_messages: Vec::new(),
            chat_scroll: 0,
            should_quit: false,
            active_pane: 0,
            tab_counter: 0,
            last_tab_instant: None,
            history: HashMap::new(),
        }
    }

    pub fn active_cwd(&self) -> &str {
        if self.active_pane == 1 {
            &self.current_right_dir
        } else {
            &self.current_left_dir
        }
    }

    pub fn opposite_cwd(&self) -> &str {
        if self.active_pane == 1 {
            &self.current_left_dir
        } else {
            &self.current_right_dir
        }
    }

    pub fn active_selected_item(&self) -> Option<&FileItem> {
        if self.active_pane == 1 {
            self.right_files.get(self.right_selected)
        } else {
            self.left_files.get(self.left_selected)
        }
    }

    // --- Prompt cursor & history helpers ---

    fn prompt_byte_idx(&self, char_pos: usize) -> usize {
        self.prompt
            .char_indices()
            .nth(char_pos)
            .map(|(i, _)| i)
            .unwrap_or(self.prompt.len())
    }

    pub fn insert_prompt_char(&mut self, ch: char) {
        let idx = self.prompt_byte_idx(self.prompt_cursor);
        self.prompt.insert(idx, ch);
        self.prompt_cursor += 1;
        self.history_idx = None;
    }

    pub fn backspace_prompt(&mut self) {
        if self.prompt_cursor > 0 {
            let idx = self.prompt_byte_idx(self.prompt_cursor - 1);
            self.prompt.remove(idx);
            self.prompt_cursor -= 1;
            self.history_idx = None;
        }
    }

    pub fn delete_prompt(&mut self) {
        let len = self.prompt.chars().count();
        if self.prompt_cursor < len {
            let idx = self.prompt_byte_idx(self.prompt_cursor);
            self.prompt.remove(idx);
            self.history_idx = None;
        }
    }

    pub fn move_prompt_left(&mut self) {
        self.prompt_cursor = self.prompt_cursor.saturating_sub(1);
    }

    pub fn move_prompt_right(&mut self) {
        let len = self.prompt.chars().count();
        if self.prompt_cursor < len {
            self.prompt_cursor += 1;
        }
    }

    pub fn home_prompt(&mut self) {
        self.prompt_cursor = 0;
    }

    pub fn end_prompt(&mut self) {
        self.prompt_cursor = self.prompt.chars().count();
    }

    pub fn clear_prompt_to_start(&mut self) {
        let idx = self.prompt_byte_idx(self.prompt_cursor);
        self.prompt.drain(..idx);
        self.prompt_cursor = 0;
        self.history_idx = None;
    }

    pub fn clear_prompt_to_end(&mut self) {
        let idx = self.prompt_byte_idx(self.prompt_cursor);
        self.prompt.truncate(idx);
        self.history_idx = None;
    }

    pub fn clear_prompt(&mut self) {
        self.prompt.clear();
        self.prompt_cursor = 0;
        self.history_idx = None;
    }

    pub fn history_prev(&mut self) {
        if self.cmd_history.is_empty() {
            return;
        }
        let next_idx = match self.history_idx {
            None => {
                self.history_draft = self.prompt.clone();
                self.cmd_history.len() - 1
            }
            Some(0) => 0,
            Some(i) => i - 1,
        };
        self.history_idx = Some(next_idx);
        self.prompt = self.cmd_history[next_idx].clone();
        self.prompt_cursor = self.prompt.chars().count();
    }

    pub fn history_next(&mut self) {
        let Some(cur) = self.history_idx else {
            return;
        };
        if cur + 1 < self.cmd_history.len() {
            let next_idx = cur + 1;
            self.history_idx = Some(next_idx);
            self.prompt = self.cmd_history[next_idx].clone();
        } else {
            self.history_idx = None;
            self.prompt = std::mem::take(&mut self.history_draft);
        }
        self.prompt_cursor = self.prompt.chars().count();
    }

    // --- Streaming shell command lifecycle ---

    pub async fn start_prompt_command(&mut self, cmd: String) {
        let trimmed = cmd.trim();
        if trimmed.is_empty() {
            return;
        }
        if self.cmd_history.last().map(|s| s.as_str()) != Some(trimmed) {
            self.cmd_history.push(trimmed.to_string());
            if self.cmd_history.len() > MAX_CMD_HISTORY {
                self.cmd_history.remove(0);
            }
        }
        self.history_idx = None;
        self.plume_scroll = 0;

        let cwd = self.active_cwd().to_string();
        let id = self.next_block_id;
        self.next_block_id = self.next_block_id.saturating_add(1);

        match self.shell.start_command(trimmed, &cwd).await {
            Ok(sentinel) => {
                self.push_block(CommandBlock {
                    id,
                    command: cmd,
                    cwd,
                    lines: Vec::new(),
                    exit_code: None,
                });
                self.running_sentinel = Some(sentinel);
            }
            Err(msg) => {
                self.push_block(CommandBlock {
                    id,
                    command: cmd,
                    cwd,
                    lines: vec![msg],
                    exit_code: Some(127),
                });
            }
        }
    }

    pub async fn finish_running_command(&mut self, exit_code: i32, new_cwd: Option<String>) {
        self.running_sentinel = None;
        let fallback_cwd = self.active_cwd().to_string();
        let effective_cwd = new_cwd.unwrap_or(fallback_cwd);
        if let Some(block) = self.blocks.last_mut() {
            block.exit_code = Some(exit_code);
            block.cwd = effective_cwd.clone();
        }
        let refreshed = Self::load_dir(&effective_cwd).await;
        if self.active_pane == 1 {
            if self.current_right_dir != effective_cwd {
                self.current_right_dir = effective_cwd;
                self.right_selected = 0;
            }
            self.right_files = refreshed;
            self.right_selected = self
                .right_selected
                .min(self.right_files.len().saturating_sub(1));
        } else {
            if self.current_left_dir != effective_cwd {
                self.current_left_dir = effective_cwd;
                self.left_selected = 0;
            }
            self.left_files = refreshed;
            self.left_selected = self
                .left_selected
                .min(self.left_files.len().saturating_sub(1));
        }
    }

    pub fn cancel_running_command(&mut self) {
        if self.running_sentinel.take().is_some() {
            self.shell.abort();
            if let Some(block) = self.blocks.last_mut() {
                block.lines.push(String::from("^C (interrupted)"));
                block.exit_code = Some(130);
            }
            self.status_msg = Some(String::from("Command interrupted (^C)"));
        }
    }

    // --- File manager operations (F4-F8) ---

    pub async fn open_selected_in_editor(&mut self) {
        let Some(item) = self.active_selected_item().cloned() else {
            return;
        };
        if item.is_dir || item.name == ".." {
            self.status_msg = Some(String::from("Cannot edit a directory"));
            return;
        }
        let full = join_path(self.active_cwd(), &item.name);
        self.editor = Some(Editor::open(full, false).await);
    }

    pub fn open_copy_modal(&mut self) {
        let Some(item) = self.active_selected_item().cloned() else {
            return;
        };
        if item.name == ".." {
            return;
        }
        let src = join_path(self.active_cwd(), &item.name);
        let default_dst = join_path(self.opposite_cwd(), &item.name);
        self.modal = Some(Modal::Input {
            title: String::from(" Copy (F5) "),
            label: format!("Copy '{}' to:", item.name),
            value: default_dst,
            action: ModalAction::Copy { src },
        });
    }

    pub fn open_move_modal(&mut self) {
        let Some(item) = self.active_selected_item().cloned() else {
            return;
        };
        if item.name == ".." {
            return;
        }
        let src = join_path(self.active_cwd(), &item.name);
        let default_dst = join_path(self.opposite_cwd(), &item.name);
        self.modal = Some(Modal::Input {
            title: String::from(" Move / Rename (F6) "),
            label: format!("Move '{}' to:", item.name),
            value: default_dst,
            action: ModalAction::Move { src },
        });
    }

    pub fn open_mkdir_modal(&mut self) {
        let parent_dir = self.active_cwd().to_string();
        self.modal = Some(Modal::Input {
            title: String::from(" New Directory (F7) "),
            label: String::from("Directory name:"),
            value: String::new(),
            action: ModalAction::Mkdir { parent_dir },
        });
    }

    pub fn open_delete_modal(&mut self) {
        let Some(item) = self.active_selected_item().cloned() else {
            return;
        };
        if item.name == ".." {
            return;
        }
        let target = join_path(self.active_cwd(), &item.name);
        let kind = if item.is_dir { "directory" } else { "file" };
        self.modal = Some(Modal::Confirm {
            title: String::from(" Delete (F8) "),
            message: format!("Delete {} '{}'? [Y/Enter] Yes  [N/Esc] No", kind, item.name),
            action: ModalAction::Delete {
                target,
                is_dir: item.is_dir,
            },
        });
    }

    pub async fn execute_modal_action(&mut self, action: ModalAction, value: String) {
        let outcome = match action {
            ModalAction::Copy { src } => {
                let dst = if value.trim().is_empty() {
                    join_path(self.opposite_cwd(), base_name(&src))
                } else {
                    value.trim().to_string()
                };
                match file_ops::copy_entry(&src, &dst).await {
                    Ok(bytes) => format!("Copied to {} ({} B)", dst, bytes),
                    Err(e) => format!("Copy failed: {:?}", e),
                }
            }
            ModalAction::Move { src } => {
                let dst = value.trim().to_string();
                if dst.is_empty() {
                    String::from("Move cancelled: empty destination")
                } else {
                    match std::fs::rename(&src, &dst).await {
                        Ok(()) => format!("Moved to {}", dst),
                        Err(e) => format!("Move failed: {:?}", e),
                    }
                }
            }
            ModalAction::Mkdir { parent_dir } => {
                let name = value.trim();
                if name.is_empty() {
                    String::from("Mkdir cancelled: empty name")
                } else {
                    let target = join_path(&parent_dir, name);
                    match std::fs::create_dir(&target).await {
                        Ok(()) => format!("Created directory {}", target),
                        Err(e) => format!("Mkdir failed: {:?}", e),
                    }
                }
            }
            ModalAction::Delete { target, .. } => match file_ops::delete_entry(&target).await {
                Ok(()) => format!("Deleted {}", target),
                Err(e) => format!("Delete failed: {:?}", e),
            },
        };
        self.status_msg = Some(outcome);
        self.refresh_both_panes().await;
    }

    pub async fn refresh_both_panes(&mut self) {
        self.left_files = Self::load_dir(&self.current_left_dir).await;
        self.left_selected = self
            .left_selected
            .min(self.left_files.len().saturating_sub(1));
        self.right_files = Self::load_dir(&self.current_right_dir).await;
        self.right_selected = self
            .right_selected
            .min(self.right_files.len().saturating_sub(1));
    }

    fn push_block(&mut self, block: CommandBlock) {
        self.blocks.push(block);
        if self.blocks.len() > MAX_COMMAND_BLOCKS {
            let excess = self.blocks.len() - MAX_COMMAND_BLOCKS;
            self.blocks.drain(0..excess);
        }
    }

    /// Handle Tab key presses for UI navigation.
    ///
    /// - Single Tab when AI panel is collapsed toggles active file manager pane.
    /// - Double Tab (within 300ms) expands AI panel and focuses chat input (unless `--disable-ai`).
    /// - Any Tab when AI panel is expanded collapses it back.
    pub fn handle_tab(&mut self) {
        let now = Instant::now();
        let is_fast = match self.last_tab_instant {
            Some(prev) => now.duration_since(prev) <= Duration::from_millis(300),
            None => false,
        };
        if is_fast {
            self.tab_counter = self.tab_counter.saturating_add(1);
        } else {
            self.tab_counter = 1;
        }
        self.last_tab_instant = Some(now);

        match self.chat_state {
            ChatState::Closed => {
                if self.tab_counter == 1 || self.disable_ai {
                    self.active_pane = if self.active_pane == 0 { 1 } else { 0 };
                    if self.disable_ai {
                        self.tab_counter = 0;
                    }
                } else if self.tab_counter >= 2 {
                    self.chat_state = ChatState::Open;
                    self.active_pane = 2;
                    self.tab_counter = 0;
                }
            }
            ChatState::Open => {
                self.chat_state = ChatState::Closed;
                self.active_pane = 0;
                self.tab_counter = 0;
                self.last_tab_instant = None;
            }
        }
    }
    pub fn push_path(dir: &mut String, entry: &str) {
        if entry == ".." {
            if dir == "." || dir == ".." || dir.ends_with("/..") || dir.ends_with("\\..") {
                dir.push_str("/..");
            } else if let Some(pos) = dir.rfind(|c| c == '/' || c == '\\') {
                if pos == 2 && dir.chars().nth(1) == Some(':') {
                    dir.truncate(pos + 1);
                } else if pos == 0 {
                    dir.truncate(1);
                } else {
                    dir.truncate(pos);
                }
                if dir.is_empty() {
                    *dir = ".".to_string();
                }
            } else {
                *dir = ".".to_string();
            }
        } else {
            if dir == "." {
                *dir = entry.to_string();
            } else if dir.ends_with('/') || dir.ends_with('\\') {
                dir.push_str(entry);
            } else {
                dir.push('/');
                dir.push_str(entry);
            }
        }
    }

    pub async fn load_dir(path: &str) -> Vec<FileItem> {
        let mut files = vec![FileItem {
            name: String::from(".."),
            is_dir: true,
        }];
        if let Ok(dir) = read_dir(path).await {
            for entry in dir {
                if let Ok(entry) = entry {
                    let is_dir = entry.metadata().map(|m| m.is_dir()).unwrap_or(false);
                    files.push(FileItem {
                        name: entry.file_name().to_string(),
                        is_dir,
                    });
                }
            }
        }
        files.sort_by(|a, b| {
            if a.name == ".." {
                return std::cmp::Ordering::Less;
            }
            if b.name == ".." {
                return std::cmp::Ordering::Greater;
            }
            b.is_dir
                .cmp(&a.is_dir)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        files
    }
}
