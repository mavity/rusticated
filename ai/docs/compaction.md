# Context Compaction & Turn Telemetry

## 1. Semantic Context Projection (`CanonicalHistory`)

Compact on-device models (such as Gemma 4 E2B) operate within a tight, fixed KV-cache budget. FIFO sliding-window compaction causes two failure modes:

- **Amnesia by distance:** Early requirements, schemas, or code snippets are flattened into vague summaries when a conversation drifts and later returns to them.
- **Compound degradation:** Repeatedly summarizing previously compacted summaries degrades early facts into noise.

`ai.Session` treats active context (`CompactedHistory`) as a **non-destructive, reversible RAG projection** of the untouched `CanonicalHistory`:

1. **Zero-cost topic sensing:** Computes the current conversation topic vector $\vec{V}_{\text{topic}}$ via an exponentially decaying weighted average of the latest $X$ embedded messages (no extra LLM call).
2. **Self-calibrating relevance boundary:** Measures the minimum cosine similarity among the most recent $X/2$ messages to establish a dynamic on-topic floor. When the user pivots to a new topic, the threshold tightens automatically.
3. **Pinning high-affinity anchors:** Scans older history and pins the top $X/4$ messages exceeding the relevance floor **verbatim** (preserving exact text, tool calls, tool responses, and image payloads). Switching Topic A → Topic B → Topic A resurrects the original verbatim turns from Topic A.
4. **Surgical gap compression:** Only low-affinity "glue" turns sitting between pinned anchors are summarized, with two mechanical guards:
   - **Guaranteed shrinkage (budget step-down):** Enforces a strict word ceiling (40% of input words). If the summarizer exceeds its budget, the constraint tightens by $0.75\times$ and retries.
   - **Recursive halving:** If a gap exceeds the summarizer's KV window, it is recursively split in half along atomic tool-call/tool-response boundaries until each piece fits.

## 2. Environmental System Context

`ai/assets.InspectRuntimePlatform()` (`assets/assets.go`, `platform_native.go`, `platform_rusticated.go`) and `ai/env_context.go` provide host/model awareness without `#ifdef` build-tag plumbing in applications:

- **`RuntimePlatformInfo`:**
  - `OS`: `"windows"`, `"linux"`, `"darwin"`, `"browser"`
  - `Arch`: `"amd64"`, `"arm64"`, `"wasm"`
  - `ExecutionMode`: `"native"` or `"mohabbat"`
  - `HostRuntime`: `"native"`, `"washmhost (wazero)"`, `"washmhost-node (node)"`, or `"washmhost (browser)"`
  - `EnvironmentKind`: `"desktop"` or `"browser"`
  - `WasmPlatform`, `BuildPlatform`: host target metadata when running under Mohabbat
- **Engine & model metadata:** Model filename and byte size (`ModelAssetSize`), active backend (`npu`, `gpu`, `cpu`, or WebGPU `GPU_ARTISAN`), allocated `maxTokens` vs. model capability (`MaxContextTokens`, dynamic/static), thinking/tool-calling support, and whether semantic compaction (`EmbeddingGemma 2`) is active.

## 3. Temporal Turn Telemetry & Strict Data Separation

`ai.Session` captures start and completion timestamps for every interaction:

- **User turn (`TurnTiming`, attached via `WithTurnTiming`):** `TypedAt` (first character) and `SubmittedAt`.
- **AI turn:** first output character and final output character.
- **Tool execution:** invocation start and completion.

**Strict Data Separation Invariant:** Go data structures (`ai.PromptPart.Text`, `ToolResponse`, `CommandBlock.Input`, `CommandBlock.Output`) store **pure, untimestamped content** so UI rendering, history assertions, and vector embeddings (`FormatPartForEmbedding`) are never polluted by timestamp strings.

**Wire-only projection:** Temporal headers are prepended only when serializing conversation turns for the LLM wire payload (`buildHistoryJSON`, `buildMessageJSON`, tool-enabled turn inputs):

- **First timestamp in sequence, or whenever `YYYY-MM-DD` changes:** date + weekday + `HH:MM`:
  - `[2026-10-18 Sun 23:12, typed for 14 seconds]`
- **Subsequent timestamps on the same calendar date:** `HH:MM` only:
  - `[23:12, typed for 14 seconds]`
  - `[23:13, talked for 4 seconds]`
  - `[23:13, ran for 2 seconds]`
