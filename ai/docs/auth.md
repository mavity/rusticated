# Authentication, Credential Store & Provider Wire Protocols

Implemented across `ai/auth_terminal.go`, `ai/auth_providers.go`, `ai/backend_remote.go`, `ai/auth.go`, and `kabibi/credstore/credstore.go`.

## 1. Unified Virtual Terminal (`TerminalSession`)

All interactive AI initialization and provider authentication flows run through a single narrow `TerminalSession` interface rather than custom wizard widget slots:

```go
type TerminalSession interface {
    io.Reader
    io.Writer
    Size() (cols, rows int)
    ResizeCh() <-chan struct{}
    IsTTY() bool
    SubscribeRawInput() (readKey func(ctx context.Context, p []byte) (int, error), release func())
}
```

Shared reusable helpers (`ai/auth_terminal.go`):

- **`PromptSelect(ctx, term, title, options, defaultIdx)`** — interactive arrow-key / numbered selector using ANSI redraws when `term.IsTTY()` is true, or numbered line prompt otherwise.
- **`PromptLine(ctx, term, prompt, secret)`** — when `secret == true`, subscribes to raw control input and echoes `*` in both TUI and stdio TTY modes.
- **`RenderProgress(term, stage, detail, percent)`** — carriage-return progress bars.
- **`GeneratePKCE()`** — 32-byte `crypto/rand` base64url verifier + `SHA-256` `S256` challenge (used by OpenRouter, Anthropic, OpenAI).
- **`StartLoopbackCallbackServer` / `WaitForCallbackOrManualInput`** — ephemeral `127.0.0.1` `net/http` server raced against manual URL/code paste in `TerminalSession`, cancelling the prompt context as soon as HTTP wins and closing active connections on shutdown.
- **`PollDeviceCodeFlow`** — RFC 8628 poller honoring `waitBeforeFirstPoll`, deadline tracking, `ctx.Done()`, `+5s` on `slow_down`, and server-supplied `interval` overrides (survives VM/WSL clock drift).

## 2. Structured Credential Store & Locked Token Refresh

`kabibi/credstore` persists one JSON `Credential` per provider in `ai-credentials.json` (`0600` / Windows protected DACL; browser origin-scoped `localStorage`, with an in-memory session fallback when `file://` opaque `"null"` origins restrict `localStorage`). Git HTTPS credentials use separate `git:<host>` provider keys (e.g. `git:github.com`) so they never share scope or lifecycle with AI provider tokens.

```go
type Credential struct {
    Type      CredentialType `json:"type"` // "api_key" | "oauth"
    Key       string         `json:"key,omitempty"`
    Access    string         `json:"access,omitempty"`
    Refresh   string         `json:"refresh,omitempty"`
    ExpiresAt int64          `json:"expires_at,omitempty"` // Unix millis
    Metadata  map[string]any `json:"metadata,omitempty"`   // client_id, account_id, enterprise_url, available_models
}
```

### Locked Rotation Invariant (`credstore.Modify`)

- `Modify(ctx, providerID, fn)` is the **only** write path: acquires store lock, reloads latest on-disk state, passes `current` to `fn`, and atomically writes/syncs before releasing the lock.
- **Double-checked locking on refresh:** Before every remote request, if `now + 5m >= cred.ExpiresAt`, enter `Modify` and re-check `current`. If logged out (`nil`) or already refreshed by another goroutine/process, skip the network call.
- **Uncancellable rotation commit:** Once the HTTP refresh call starts inside `Modify`, execute the HTTP refresh and disk write with an independent bounded timeout (`15s`, `context.WithoutCancel(ctx)`) so cancelling a caller's prompt never discards a single-use rotating refresh token.
- **No silent env fallback:** A stored credential owns the provider. Failed refresh returns an explicit auth error prompting re-login.

## 3. Provider Specifications

Each provider implements `Login(ctx, term)`, `Refresh(ctx, cred)`, and `PrepareRequest(ctx, cred, cfg, parts)`.

### 3.1 OpenRouter (`openrouter`)

- **Auth:** OAuth PKCE or manual API key (`OPENROUTER_API_KEY`, `sk-or-...`).
- **OAuth flow:** PKCE `S256`; loopback server on `127.0.0.1:0` with random capability path `/oauth/callback/<uuid>` (OpenRouter does not echo `state`); authorize URL `https://openrouter.ai/auth?callback_url=...&code_challenge=...&code_challenge_method=S256`; exchange via `POST https://openrouter.ai/api/v1/auth/keys` JSON `{"code", "code_verifier", "code_challenge_method": "S256"}`. Stores permanent `body.key` with `ExpiresAt = math.MaxInt64`.
- **Refresh:** No-op (permanent until revoked).
- **Models & wire protocol:** `GET https://openrouter.ai/api/v1/models/user` (Bearer); OpenAI Chat Completions (`POST https://openrouter.ai/api/v1/chat/completions`).

### 3.2 Anthropic (`anthropic`)

- **Auth:** Claude Pro/Max OAuth or manual API key (`ANTHROPIC_API_KEY`, `sk-ant-api...`).
- **OAuth flow:**
  - Browser login (default): loopback `127.0.0.1:53692` (fallback port `0`), `redirect_uri = http://localhost:<port>/callback`, raced against manual paste.
  - Copy-code login (headless): `redirect_uri = https://platform.claude.com/oauth/code/callback` (user pastes `code#state`).
  - Client ID: `9d1c250a-e61b-44d9-88ed-5944d1962f5e`.
  - Scopes: `org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload`.
  - Authorize: `https://claude.ai/oauth/authorize` (`code=true`, `state=verifier`, PKCE `S256`).
  - Exchange: `POST https://platform.claude.com/v1/oauth/token` JSON `{grant_type: "authorization_code", client_id, code, state, redirect_uri, code_verifier}`. Store `ExpiresAt = now + expires_in*1000 - 5m`.
- **Refresh:** `POST https://platform.claude.com/v1/oauth/token` JSON `{grant_type: "refresh_token", client_id, refresh_token}` (**omit `scope`** on refresh). Persist rotated tokens.
- **Wire protocol (OAuth tokens, `sk-ant-oat...`):**
  - Headers: `Authorization: Bearer <access>` (not `x-api-key`), `anthropic-version: 2023-06-01`, `anthropic-beta: claude-code-20250219,oauth-2025-04-20` (plus `interleaved-thinking-2025-05-14` when thinking enabled), `user-agent: claude-cli/2.1.280`, `x-app: cli`.
  - System prompt: first block must be `{"type": "text", "text": "You are Claude Code, Anthropic's official CLI for Claude."}`, followed by Kabibi's system prompt.
  - Tool name casing: remap names colliding case-insensitively with Claude Code built-ins (`Read`, `Write`, `Edit`, `Bash`, `Grep`, `Glob`, etc.) on the wire and map back on `tool_use`.

### 3.3 OpenAI (`openai`)

- **Auth:** Sign in with ChatGPT OAuth (loopback or device code) or manual API key (`OPENAI_API_KEY`, `sk-...`).
- **Option A — Direct API token sharing:** Persistent installation UUID (`urn:uuid:<uuid>`); loopback `127.0.0.1:1455/auth/callback`; authorize `https://auth.openai.com/api/accounts/authorize` with `client_id=dynamic_agent_client`, `agent_name_hint=Kabibi`, `ext_agent_host_id=urn:uuid:<uuid>`, `resource=https://api.openai.com/v1`, `scope=openid profile email offline_access resource.invoke chatgpt.tokens.use.direct`, `state`, `nonce`, PKCE `S256`. Callback returns dynamically issued `client_id` (`oaiapp_...`); exchange form-urlencoded at `POST https://auth.openai.com/api/accounts/oauth/token`. Verify non-empty `id_token` and `chatgpt.tokens.use.direct` scope; store `ExpiresAt` (3 min margin) and `Metadata["client_id"]`.
- **Option B — Headless device code:** `POST https://auth.openai.com/api/accounts/deviceauth/usercode` (`client_id = "app_EMoamEEZ73f0CkXaXp7hrann"`); show `user_code` + `https://auth.openai.com/codex/device`; poll `POST https://auth.openai.com/api/accounts/deviceauth/token` (`403`/`404` or `deviceauth_authorization_pending` = pending; `slow_down` = `+5s`); exchange `{authorization_code, code_verifier}` at `https://auth.openai.com/oauth/token`.
- **Refresh:** Form-urlencoded `POST https://auth.openai.com/api/accounts/oauth/token` with `grant_type=refresh_token`, stored `client_id`, `refresh_token`, `resource=https://api.openai.com/v1`. Must persist rotated `refresh_token`.
- **Wire protocol:** ChatGPT OAuth tokens (`!strings.HasPrefix(token, "sk-")`) target the **OpenAI Responses API** (`POST https://api.openai.com/v1/responses`), not `/v1/chat/completions`, and reject `temperature`, `max_output_tokens`, and `prompt_cache_retention`. Streams `response.output_text.delta`, `response.function_call_arguments.delta`, `response.output_item.done`.

### 3.4 GitHub Copilot (`github-copilot`)

- **Auth:** GitHub device-code OAuth or `COPILOT_GITHUB_TOKEN`.
- **OAuth flow:**
  1. Optional GitHub Enterprise domain (default `github.com`).
  2. `POST https://<domain>/login/device/code` (`client_id = "Iv1.b507a08c87ecfe98"`, `scope = "read:user"`).
  3. Validate `verification_uri` is `http(s)://`; poll `POST https://<domain>/login/oauth/access_token` (`grant_type=urn:ietf:params:oauth:grant-type:device_code`). Store long-lived `ghu_...` as `cred.Refresh`.
  4. Exchange via `GET https://api.<domain>/copilot_internal/v2/token` (`Authorization: Bearer <ghu_token>`, `User-Agent: GitHubCopilotChat/0.35.0`, `Editor-Version: vscode/1.107.0`, `Editor-Plugin-Version: copilot-chat/0.35.0`, `Copilot-Integration-Id: vscode-chat`).
  5. Parse `proxy-ep=...` from the semicolon-delimited session token and replace `^proxy\.` with `https://api.` for the account-specific `baseUrl`.
  6. Fetch `GET <baseUrl>/models` (`X-GitHub-Api-Version: 2026-06-01`), filter tool-capable models, auto-enable policy models via `POST <baseUrl>/models/<id>/policy` (`{"state": "enabled"}`), and store `availableModelIds` in metadata.
- **Refresh:** Re-call `/copilot_internal/v2/token` when `cred.Access` is within 5 minutes of expiry (`maxRetries: 0`).
- **Wire protocol:** Account-derived `baseUrl` with `Authorization: Bearer <session_token>`, Copilot headers, `Openai-Intent: conversation-edits`, `X-Initiator: "user"` or `"agent"`, and `Copilot-Vision-Request: "true"` when images are present. Claude models use `/v1/messages`; GPT/Grok/Gemini use `/chat/completions` or `/responses`.
- **Separation from Git HTTPS:** The `github-copilot` token (`Iv1.b507a08c87ecfe98`, `read:user`) is not reused for Git remote operations; Git HTTPS authenticates under `git:<host>` using Kabibi’s dedicated GitHub App (native loopback OAuth + PKCE with embedded `client_secret` per RFC 8252 §8.5, falling back to Device Flow for headless/airgapped runs) or, in browser HTML vegetables (`https://kabi.bi` and `file://`), via the pre-filled GitHub PAT link (`https://github.com/settings/tokens/new?scopes=repo&description=Kabibi`) paired with `api.github.com` (see `kabibi/docs/git.md`).

### 3.5 Google Gemini (`gemini`)

- **Auth:** API key only (`GEMINI_API_KEY` or masked interactive input).
- **Flow:** Validate against `GET https://generativelanguage.googleapis.com/v1beta/models` (`x-goog-api-key`), persist `Credential{Type: CredentialAPIKey, Key: apiKey}` via `credstore.Modify`.
- **Wire protocol:** `streamGenerateContent?alt=sse`.
