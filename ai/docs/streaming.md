# Streaming, Cancellation & Session Coordination

## 1. Lock-Free Streaming, Cancellation & Teardown (`ai/backend.go`, `ai/conversation.go`, `ai/engine.go`)

### LiteRT-LM C API Constraints

All references apply to `external/LiteRT-LM`:

1. **Streaming is asynchronous.** `litert_lm_conversation_send_message_stream` is non-blocking; callbacks arrive on the engine's single callback-pool thread (`callback_thread_pool_`, `c/conversation.h`). The FFI call returns before the final callback; completion is signalled only by the terminal chunk (`is_final == true`, `text == NULL`; `error_msg` set on failure).
2. **Cancellation is cooperative and reported through the stream.** `litert_lm_conversation_cancel_process` returns `void`; `CancelAllTasksInSession` sets an atomic `cancelled` flag per task (`threaded_execution_manager.cc`). A cancelled task later produces `absl::CancelledError("Task cancelled")`, turned into a terminal error chunk (`c/conversation.cc`). Cancellation may lose the race against normal completion.
3. **A cancelled conversation is poisoned.** Upstream: reusing a `Conversation` after `CancelProcess()` is neither recommended nor supported (`runtime/conversation/conversation.h`). After cancel, the conversation must be discarded and replaced.
4. **Callbacks run on one callback-pool thread.** A slow callback stalls all callbacks.
5. **Deleting a conversation waits on its tasks.** `~SessionAdvanced` calls `WaitUntilDone()` (`runtime/core/session_advanced.cc`), so calling `convDelete` from inside a callback can deadlock on the callback it is running in.
6. **Last-error text is thread-local.** Retrieve C API error strings on the exact OS thread that returned the failing status before another API call replaces them (pinned goroutine natively via `runtime.LockOSThread`; same `parentInvID` or serialized outer call under `dload`).

### Mandatory Invariants

1. **Single source of truth for validity:** `Conversation.impl` is an atomic pointer. Once swapped to `nil`, every later `SendStream` fails fast with `ErrClosed` without touching native code.
2. **No Go mutex held across an FFI call** (`convSendStream`, `convCancelProcess`, `convDelete`).
3. **No global callback registry:** `userData` carries the request's `*streamState` directly (single process-wide trampoline: `purego` callback natively; single `DylibRegisterCallback` behind `sync.Once` on Rusticated).
4. **Explicit pinning:** Because the trampoline is registered once per process, no per-request closure keeps `st` alive. `st` is pinned via `runtime.Pinner` from before `convSendStream` until **after `convDelete` has returned**.
5. **Late-callback suppression:** Late callbacks after cancel are expected by design. `st.cancelled` (atomic bool) is checked before every `onChunk`/`yield` so `yield` is never called after loop exit.
6. **No native deletion inside a callback frame:** The callback only signals `doneCh`.

### Lifecycle

- **Low level (`backend.go`, `backend_native.go`, `backend_rusticated.go`):**
  - `streamState`: `onChunk`, `cancelled atomic.Bool`, `doneCh chan error` (1-buffered; completion signal only).
  - `drvConversationBackend` stores the active stream as `atomic.Pointer[streamState]`; starting a stream uses `CompareAndSwap(nil, st)`, and a second concurrent stream returns an error.
  - Checks `ctx.Err()` before calling `convSendStream`.
- **Normal completion:** Pin `st` → CAS into `active` → `convSendStream` → trampoline invokes `onChunk` → `yield` in-frame → terminal chunk sends `nil` or error on `doneCh` → receive from `doneCh` → clear `active` → unpin `st`.
- **Cancellation (`ctx.Done()`, `yield` returning `false`, or loop detector):**
  1. Set `st.cancelled`; call `convCancelProcess`; swap conversation handle to `nil`.
  2. Return immediately (`ctx.Err()` or `ErrClosed`). Subsequent `SendStream` calls fail fast with `ErrClosed`.
  3. When the terminal chunk arrives, `sharedTokenCallback` sees `cancelled`, skips `onChunk`, and signals `doneCh`.
  4. A **teardown goroutine owned by the cancel path** (not spawned inside the callback) receives from `doneCh`, calls `convDelete`, and then unpins `st`.
- **`Close()` while a stream is active:** Same as cancellation — invalidate, cancel, let the teardown goroutine delete after `doneCh`. `Close()` with no active stream calls `convDelete` directly.
- **Retry on loop/KV-limit:** Cancel the stream, compact, construct a **new** `Conversation` (the old one is poisoned), and retry with a bounded retry cap.
- **Caller responsibilities:** Because `yield` runs on the native callback thread, panicking inside the loop body unwinds through C++ frames and kills the process. Calling `Close()` from inside the body is safe (it only signals, never waits). Early `break` invalidates the conversation.
- **`ErrClosed` reporting:** On an already-closed conversation, `SendStream` yields `(nil, ErrClosed)` once without starting a stream; closing mid-stream yields `ErrClosed` and ends iteration.

## 2. Foreground Chat Turns vs. Sequential Background Embeddings (`ai/session.go`)

### Target Behavior

- **Foreground turns intrude on background embedding without interrupting an in-flight embedding:** Signal `turnWaiting`, wait for the current single embedding (and embedder cleanup) to finish, reopen `*ai.Engine` if sequential mode closed it, run the turn, then resume background embedding.
- **Fast-fail admission for concurrent/reentrant foreground calls:** A second concurrent `RunTurn`, reentrant `RunTurn` from inside a callback, or concurrent `CompactContext`/`FlushEmbeddings` fails fast immediately with `ErrSessionBusy` (never queued).
- **Batch sequential close/reopen around the background pass:** On constrained GPUs where chat and embedding engines cannot coexist, close `*ai.Engine` **once** at the start of a background pass, keep `*ai.Embedder` open across pending items while `!turnWaiting`, and close `*ai.Embedder` on yield or completion—leaving `s.engine == nil` until the next `RunTurn` or `CompactContext` needs it.

### State Model (Guarded by `operationMu`)

- **Foreground slot (`s.activeOperation *sessionOperation`):** Exclusively owned by `RunTurnWithTiming`, `CompactContext`, `FlushEmbeddingsContext`, `Init`, `ReplaceEngine`, `SuspendConversation`, `Close`. `beginOperation(ctx)` rejects `s.shuttingDown` (`ErrSessionClosed`) and `s.activeOperation != nil` (`ErrSessionBusy`).
- **Background worker state:** `bgEmbedRunning bool`, `bgEmbedDone chan struct{}`.
  - `embedWorkerLoop` locks `operationMu`; if `s.shuttingDown`, `s.activeOperation != nil`, or `s.turnWaiting.Load()`, it returns without starting. Otherwise it sets `bgEmbedRunning = true` and `bgEmbedDone = make(chan struct{})`.
  - On exit/yield, it sets `bgEmbedRunning = false`, unlocks `operationMu`, and closes `bgDone`.

### Foreground Intrusion Sequence

1. Acquire `s.activeOperation` via `beginOperation(ctx)` (fails fast with `ErrSessionBusy` before touching `turnWaiting`).
2. `s.turnWaiting.Store(true)`.
3. Under `operationMu`, snapshot `bgDone := s.bgEmbedDone` if `s.bgEmbedRunning`. Unlock `operationMu`.
4. If `bgDone != nil`, `select { case <-bgDone: case <-ctx.Done(): s.turnWaiting.Store(false); s.endOperation(op); return ctx.Err() }`.
5. `s.turnWaiting.Store(false)`.
6. For `RunTurnWithTiming` and `CompactContext`, if `s.engine == nil`, reopen the engine via the runner-supplied reopen hook and rebuild `s.conv` from `CompactedHistory`.
7. Execute the operation.
8. On exit (`defer`), call `s.endOperation(op)` and `s.triggerBackgroundEmbedding()`.

### Lock Ordering & In-Turn Embeddings

- `operationMu` is **never** held while waiting on `bgDone`, calling `Embed`, or calling the LLM.
- `historyMu` is held only briefly to read `CanonicalHistory[idx]` or write back the computed embedding (`applyEmbeddingLocked`).
- `embedWorkerLoop` never calls `beginOperation` while `bgEmbedRunning` is true (deadlock-free).
- **In-turn embeddings** (e.g. `search` / `ai find-files` tool calls or `compactContextForRetry`) run with `activeOperation` held and `bgEmbedRunning == false`; in sequential mode, they suspend `s.conv`, close `engine`, open/run/close the embedder, reopen `engine`, and restore `s.conv` via `ReplaceEngineDuringOperation`.
