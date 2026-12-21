# `ai`

Go inference, conversation, embedding, provider authentication, and asset-management library supporting native desktop builds and Rusticated WASM vegetables (desktop via `dload`, browser via `/dev/eval` + `@litert-lm/core`).

## Core Primitives

- **`Engine` / `ModelInfo` (`ai.go`, `engine.go`):** Loads a local LiteRT-LM model (`NewEngine`, `NewEngineWithOptions`, `LoadModelInfo`) or connects to a remote cloud provider (`backend_remote.go`) or browser WebGPU runtime (`backend_web_rusticated.go`).
- **`Conversation` (`conversation.go`, `backend*.go`):** Lock-free streaming (`SendStream`), cancellation, and teardown over LiteRT-LM C API, remote HTTP streaming, or browser WebGPU.
- **`Session` (`session.go`):** Stateful turn runner (`RunTurn`, `RunTurnWithTiming`, `CompactContext`, `FlushEmbeddingsContext`) with fast-fail busy admission (`ErrSessionBusy`, `ErrSessionClosed`), semantic RAG context projection over `CanonicalHistory`, temporal turn telemetry (`TurnTiming` / `WithTurnTiming`), and background embedding coordination.
- **`Embedder` (`remote_embedder.go`, local LiteRT-LM):** Computes embeddings locally (EmbeddingGemma 2) or via provider-matched remote embedding APIs.
- **`Interpreter` (`tflite_native.go`, `tflite_rusticated.go`):** TFLite tensor inference for vision/OCR models (such as `ocr4`).
- **Auth & terminal helpers (`auth_terminal.go`, `auth_providers.go`):** `TerminalSession`, PKCE, loopback callback server raced against manual input, RFC 8628 device-code poller, locked credential rotation, and provider-specific OAuth/API-key flows.
- **`ai/assets` (`assets/`):** Runtime wheel, model, and embedding downloads, mirror fallbacks, validation, and hardware introspection (`InspectRuntimePlatform`).

## Testing

```text
go run . -t ai
go -C ai test ./...
```

## Documentation

- [Streaming, Cancellation & Session Coordination](docs/streaming.md) — LiteRT-LM callback invariants, pinning, teardown goroutine, foreground-turn intrusion, and sequential engine lifecycle.
- [Context Compaction & Turn Telemetry](docs/compaction.md) — semantic projection over `CanonicalHistory`, budget step-down, recursive halving, environmental context, and temporal wire formatting.
- [Providers, Runtimes & Asset Catalog](docs/providers.md) — LiteRT-LM `0.20.1` pin, wheel matrix, WebGPU `GPU_ARTISAN`, model catalog, mirrors, and embedding residency policy.
- [Auth, Credential Store & Wire Protocols](docs/auth.md) — `TerminalSession`, locked `credstore.Modify`, and exact OAuth/refresh/wire protocol specs for OpenRouter, Anthropic, OpenAI, GitHub Copilot, and Google Gemini.
