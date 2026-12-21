# AI Model Onboarding (`/model` & `ai setup`)

`/model` (`kabibi/ui/app/app_widget.go`) dispatches `ai setup`, implemented in `kabibi/ui/shell/ai_setup.go` and `kabibi/ui/shell/ai_onboarding.go` over `ai.TerminalSession` (`CommandTerminal` in TUI mode; `ai.StdioTerminalSession` in headless/piped mode). It provides a contextual onboarding flow for local Gemma 4 models, cloud providers, and custom endpoints.

## 1. Contextual First Menu

- **Keep current configuration** (when AI is configured) — exits immediately with no changes.
- **Re-authenticate** (when credentials exist for the current remote config) — retains provider, endpoint, and model.
- **Local Gemma 4 tiers** filtered by host capability: E2B, E4B, 12B, 26B MoE, 31B.
- **Cloud providers:** OpenRouter, Anthropic, OpenAI, GitHub Copilot, Google Gemini.
- **Custom endpoint** and **Cancel**.

Selecting a cloud provider discloses that prompts and tool results go to that provider (no extra confirmation step), reuses valid saved credentials when present, and opens a **searchable multi-column model picker** (live typing filter, `Backspace` edits query, `Up`/`Down` moves, `Enter` accepts, `Escape` cancels, explicit manual exact model ID entry, family icons, resize recalculates columns/rows). Non-TTY/stdin sessions retain a simple line-oriented flow.

Interactive OAuth displays the authorization URL and one input prompt together: blank/whitespace Enter opens the browser while keeping the prompt active; pasting a code or redirect URL submits it.

## 2. Local Download Consent

Before prompting, check the selected tier and all host-required assets (runtime wheel and embedding model):

- If nothing needs downloading, save/select the tier immediately with no confirmation prompt.
- If assets are missing, prompt **once** reporting only the remaining uncached download sizes and total (never showing a zero-byte download).

## 3. Custom Endpoints

Accepts an endpoint URL supporting all five remote wire protocols (OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, Gemini `generateContent`, GitHub Copilot). Attempts protocol auto-detection only when the URL or response gives reliable evidence; if ambiguous, asks the user to choose a protocol before requesting credentials. Persists endpoint, protocol, model, and credential identity together.
