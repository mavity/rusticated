# Shell Classifier, Ejection & Completions

For the split between `Shell` (widget) and `ExecutionSession` (interpreter), concurrency, and PTY allocation, see [ui/shell/README.md](../ui/shell/README.md).

## 1. Three-Way Pre-Execution Input Classifier & Piped Mode

`ExecutionSession.ClassifyInput` parses input with `mvdan.cc/sh/v3/syntax` (`KeepComments(false)`) and performs read-only command resolution (`CanResolveCommand`) before execution:

- **Command resolution chain:** shell keywords (`if`, `for`, `while`, `until`, `case`, `select`, `function`, `{`, `(`, `[[`, `((`, `!`, `time`, `coproc`), pure assignments/redirections, lifecycle builtins (`exit`, `quit`, `help`), POSIX/Bash builtins (`interp.IsBuiltin`), user-defined functions (`es.runner.Funcs`), nested shell names (`bash`, `sh`, `kabibi`), Kabibi builtins (`git`, `web`, `cdp`, `ai`, registered `u-root` coreutils), `.sh`/`#!` scripts in `es.Dir()`, and `PATH`/`PATHEXT` executables.
- **Decision matrix:**
  1. Whitespace/comments only → **`RouteEmpty`**.
  2. Definitive parse error (`!syntax.IsIncomplete(err)`) → **`RouteAI`** (unless `--disable-ai`).
  3. Incomplete parse (`syntax.IsIncomplete(err)`) or unescaped trailing `\` before newline → **`RouteIncomplete`** *only if* `hasShellHead` recognizes a shell head; otherwise **`RouteAI`** (so prose like `What's the largest file?` never triggers shell continuation).
  4. Standalone `exit`/`quit` → **`RouteBuiltin`**.
  5. Complete compound/dynamic/assignment/resolvable command → **`RouteShell`**; unresolved leading word (e.g. `Name a bridge in Paris`) → **`RouteAI`**.
  - *Defense in depth:* `ErrUnknownCommandAtStart` remains in `RunCommand` if an executable disappears between classification and execution.
- **Interactive TTY multiline continuation:** On `Enter`, `RouteIncomplete` calls `PromptInput.InsertNewline()`; `Ctrl+C` resets the entire buffer.
- **Classifier-driven inline syntax highlighting:** `RouteAI` renders unhighlighted in default foreground; `RouteShell`/`RouteBuiltin`/`RouteIncomplete` highlight tokens in a muted mid-luminance palette legible on both dark and light backgrounds.
- **Headless piped mode (`kabibi/piped.go`):** When stdin is not a TTY and no one-shot flags are passed, Kabibi bypasses `app.Boot()`, `DualPaneWidget`, and `ui.Host`, feeding stdin line-by-line through the same classifier (accumulating `RouteIncomplete`, executing `RouteShell` immediately, routing `RouteAI` to `LazyAIRunner`).

## 2. Background Command Ejection (`run` Timeout)

mvdan/sh cannot move a running script between `Runner`s, so ejection moves the running interpreter out whole and seeds an independent copy into the session:

1. **Move out, copy in:** The running `es.runner` becomes the background job's interpreter (never interrupted or cancelled). `es.runner` is replaced by `Runner.Subshell()` (flattened variables, functions, aliases, `pushd` stack, options, `$?`, positional parameters; no locks held, no writes back to parent). Copied only when ejecting.
2. **Safe-point conditions:** Copy is safe only while paused inside an exec/call handler on a synchronous chain from `es.runner` (not concurrent pipeline stages, `&` jobs, or process substitutions), with temporary per-command assignments (`FOO=x cmd`) and function-local scopes stripped.
3. **Run state admission token (`*runState`):** `beginRun(desc)` returns a `*runState` token assigned to `es.current` (`running` ⇔ `es.current != nil`). `endRun(st)` clears `es.current` only if `es.current == st`, so an ejected job never clears the admission of a later foreground command.
4. **Isolation:** Ejected jobs are reachable solely by their unified `id` via `run_read` and `run_send`, never reused by a later `run`.

## 3. Syntax-Aware Completion & Hints

- **Two modes:** Explicit (`Tab` when blue panels are hidden; `Ctrl+Space` regardless of panel visibility) and speculative (background search after 1 s idle, rendered as a non-committing hint in the single reserved footer row).
- **Syntax & dispatch:** Uses the Bash parser at cursor position (command head, argument, redirection, keyword, or dynamic/unsupported) tolerating incomplete input, open quotes, and trailing operators without executing expansions. Reuses the session's 1-minute `PATH` cache and resolves command precedence identically to runtime dispatch.
- **Runtime definitions only:** Reuses extracted `FlagSet` constructors from `u-root` commands and Kabibi builtin registries—never scraping help text, docs, or source code. Limited delegated Git completion is the approved exception (do not check in a fork of `go-git`).
- **Scheduling, ownership & failure isolation:** Completion requests carry a monotonic generation counter (`Gen`) and cancellable `context.Context`; stale results from superseded edits are discarded before touching `PromptInput`. Errors or slow filesystem probes fail silently without blocking typing, mutating shell state, or altering what `Enter` submits unless the user explicitly accepts a candidate.
- **Candidate-row rendering:** Candidates render inside the single reserved footer row (`H_footer = 1`) without stealing extra permanent vertical rows from the shell stack.
