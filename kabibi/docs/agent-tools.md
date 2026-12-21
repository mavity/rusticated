# AI Agent Tool Surface & Semantic File Search

Kabibi's main AI agent calls a direct **5-tool** surface (`kabibi/ui/shell/tools_exec.go`, `kabibi/ui/shell/tools_file.go`), converging CLI capabilities (`ls`, `search` / `ai find-files`, `git`, `web` / `cdp`, `rg`, `sed`, `curl`) onto shell builtins invoked via `run`. Every tool returns **tuned Markdown** omitting routine boilerplate (unchanged `cwd`, `exit_code: 0` on clean fast runs) while surfacing non-zero exits, `cwd` changes, job `id`s, and fresh anchors.

## 1. Direct 5-Tool Surface (Verified Against `tools_exec.go` & `tools_file.go`)

1. **`run(command, timeout_sec?, keep_ansi?)`**
   - Executes a shell/terminal command or builtin inside Kabibi's interactive shell (`timeout_sec` default `15`, `keep_ansi` default `false`).
   - Fast completions return concise Markdown; runs exceeding the timeout are ejected (see [shell.md](shell.md)) and return a unified job `id` and state.
2. **`run_read(id, wait_ms?, only_new?, start_line?, end_line?, search?, keep_ansi?)`**
   - Reads output and state (`cwd`, running/exited) for a live ejected `id`, or slices/searches completed/truncated output (including user-run commands surfaced via `[Shell activity since last prompt]`).
   - Defaults: `wait_ms = 2000` (max `30000`), `only_new = true` for live processes, `keep_ansi = false`.
3. **`run_send(id, input?, signal?, wait_ms?)`**
   - Sends stdin/keystrokes (`<enter>`, `<ctrl+c>`, `<ctrl+d>`, `<up>`, `<esc>`, …) or a termination sentinel (`SIGINT`, `SIGTERM`, `SIGKILL`) to a running `id` (`wait_ms` default `1000`).
4. **`file_read(path, start_line?, end_line?, search?, search_mode?, hashline?)`**
   - 4-tier progressive search funnel (`exact` → `regex` → `fuzzy` → `semantic` embeddings); `search_mode`: `auto` (default), `plain`, `regex`, `semantic`.
   - Indentation-based fabric block expansion (`kabibi/tools/fabric/`).
   - `LINE:HASH|` anchors + `[path#TAG]` header (`kabibi/tools/hashline/`, `hashline` default `true`).
   - Transparent TFLite OCR for images (`.png`, `.jpg`, `.gif`, `kabibi/tools/ocr/`).
5. **`file_write(path, content?, edits?)`**
   - Mutually exclusive `content` (full create/overwrite without anchors) or atomic hashline `edits` (with `LINE:HASH` anchors; unique hashes auto-relocate within ±30 lines if surrounding lines shifted).

## 2. `search` / `ai find-files` Builtin (`FindFilesInput`, `kabibi/tools/filelist/`)

| Field | Default | Contract |
| --- | --- | --- |
| `directory` | Shell CWD | Root directory (relative to shell CWD or absolute) |
| `find_paths` | `**` | Structural glob, exact path/name, or directory prefix; **never** uses embeddings |
| `find_content` | Empty | Literal text or natural-language concept (semantic + literal by default whenever non-empty) |
| `no_semantic` | `false` | Disables embeddings; literal content matching only (no effect when `find_content` is empty) |
| `max_results` | `50` | Maximum entries returned (subject to interactive viewport cap) |

- **Evaluation order:** Apply `directory`, filter candidates structurally with `find_paths`, then scan/rank with `find_content`. Semantic ranking runs even when literal hits alone fit within `max_results`.
- **No silent semantic fallback:** If semantic search is requested with no embedder available, return an explicit error. Mode labels distinguish structural path search, literal content search, and semantic content search.

## 3. Persistent Binary Embedding Cache & Interactive Progress

- **Cache format:** Hash-named binary vector records stored under the user cache directory outside searched files (never storing source text; query and quote embeddings stay ephemeral). Each record stores only format marker, vector dimension, checksum, and little-endian `float32` values.
- **Entry identity & cache key:** Hashes metadata only — basename, file size, mtime/ctime/btime (nanoseconds when valid), full mode/attribute bits (**excluding** `atime` and directory path) — plus embedding kind, provider/model, dimensions, input recipe version, and format version.
  - Filename recipe: basename. Content recipe: basename + `\n` + first 1500 bytes.
- **Write discipline:** Atomic file replacement without per-record synchronous `fsync`. Cache hits return immediately, bypassing the embedder queue completely.
- **Interactive TTY progress:** Renders a replace-in-place view showing top matches count, eligible files assessed, elapsed time per file, current file, and top matches (score, path, size, bisected best-line quote on whole-line boundaries). Routes requests through a bounded, context-aware scheduler with two buckets (`high`/`low`) at a **4:1** high-to-low ratio when both have work.
