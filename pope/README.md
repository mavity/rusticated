# `pope`

Minimal standalone CLI AI harness exercising the `ai` package outside Kabibi's full shell/TUI stack.

## Architecture

- **`main.go` & `config.go`:** Resolves `assets.DefaultCacheDir()`, ensures the LiteRT-LM runtime and default Gemma 4 model (plus optional EmbeddingGemma 2), introspects `ai.LoadModelInfo`, validates backend selection, and sizes the context window.
- **`terminal.go`:** Drives either one-shot prompt execution (`-p`) or a line-oriented interactive REPL over `ai.Session`, streaming tokens and triggering automatic semantic context compaction on KV-cache pressure.
- **`tools.go`, `tools_file.go`, `tools_exec.go`:** Registers minimal local system tools (`read_file`, `write_file`, `exec`) on `ai.Session` for end-to-end tool-calling verification.
