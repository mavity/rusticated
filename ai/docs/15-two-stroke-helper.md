# Direct 5-Tool Main-Agent Surface (Superseding Two-Stroke `helper`)

> **Superseded:** The two-stroke `helper(task, description)` gate has been retired. Rather than routing every tool call through a fresh inner `helper` conversation (which added a 2× LLM round-trip and lossy context re-summarization), the main agent now calls a lean, coherent **5-tool** surface directly.

## Goal

Give the main agent direct access to a minimal, uniform, Gemma-friendly toolset—converging CLI capabilities (`ls`, `search` / `ai find-files`, `git`, `web` / `cdp`, `curl`, `edit`, etc.) onto Kabibi's shell builtins while keeping file I/O structured and anchor-safe.

## Main-Agent Tool Surface (5 Tools)

1. **Shell / Terminal Family (unified `id` space, tuned Markdown output):**
   - `run(command, timeout_sec?, keep_ansi?)` — execute a shell/terminal command or builtin. Fast completions return concise Markdown output (and exit status when non-zero); runs exceeding the threshold or producing truncated output return a unified `id`, output summary, and useful state (`cwd`).
   - `run_read(id, wait_ms?, start_line?, end_line?, search?, keep_ansi?)` — read output and state (`cwd`, running/exited) for an incomplete/running `id`, or slice/search output for a completed/truncated `id` (including user-run commands whose `id` was injected via `[Shell activity since last prompt]`).
   - `run_send(id, input?, signal?, wait_ms?)` — send stdin/keystrokes (`<enter>`, `<ctrl+c>`, `<ctrl+d>`, …) or a termination sentinel (`SIGINT`, `SIGTERM`, `SIGKILL`) to a running `id`, returning the resulting Markdown output and state.
2. **File Family:**
   - `file_read(path, start_line?, end_line?, search?, search_mode?, hashline?)` — read files with progressive search, fabric expansion, `LINE:HASH|` anchors, and transparent TFLite OCR for images.
   - `file_write(path, content?, edits?)` — create/overwrite a file with `content` (without anchors) or apply atomic, anchor-verified hashline `edits` (with `LINE:HASH` anchors).

## Retired Tools & Shell Builtin Convergence

- **Retired `helper`**: Main agent calls the 5 tools directly.
- **Retired `list_dir`, `find_files`**: Use `ls`, `search` / `ai find-files`, `rg`, or `find` via `run`.
- **Retired `git_inspect`, `git_mutate`**: Use in-process `git` via `run`.
- **Retired `browser_*` (all 7 tools)**: Use in-process `web` / `cdp` builtins via `run`.
- **Retired `shell_history`, `read_command_output`, `shell_state`, `term_kill`**: Inter-turn user shell activity is already injected into the prompt with unified `id`s; `run_read` reads both live and completed `id`s; `run_send` handles termination sentinels.

## Output Formatting

Every tool returns **tuned Markdown** tailored to the situation—omitting routine/obvious boilerplate (such as unchanged `cwd` or `exit_code: 0` on clean fast runs) while proactively surfacing what matters (non-zero exit codes, `cwd` changes, `id` when running or truncated, and fresh anchors after edits).
