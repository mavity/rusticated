# Kabibi Shell Extension for VS Code

This document defines the product and implementation contract for Kabibi for
VS Code, including `kwemu` ARM64 ELF execution and opt-in toolchain/mount
support. It is the contract for the extension, not a record of the design
discussion.

## VS Code API target

Target stable VS Code 1.99 or newer. The Language Model Tools API is stable
earlier, but extension-contributed tools became available in Agent mode in
1.99. Keep `engines.vscode` and the VS Code API typings aligned with the
minimum release.

Use stable public APIs only. The stable tool API does not expose a chat-session
identifier or a chat-session-ended event. This design does not require either:
each `run` is a one-shot shell invocation, and only an execution ejected into
the background remains addressable by its returned job ID. Do not add a
Copilot-session shell ID or depend on proposed/private chat APIs.

## Product boundary

Kabibi is unusual in combining an interactive shell and an AI harness in one
user interaction. The VS Code product intentionally separates those concerns:

- The **visible Kabibi terminal** is a shell, not a Kabibi AI chat.
- **Copilot integration** is provided by extension-owned language model tools.
  Each `run` starts a one-shot shell; a completed invocation is discarded.
- Visible terminals are independent persistent shells. A Copilot `run` never
  attaches to one; only a command ejected by `run` remains available to
  `run_read` or `run_send` by its returned job ID.

The extension must not attach Copilot to a particular visible terminal or
redirect terminal keystrokes to it.

## User-visible terminal

The extension contributes a Kabibi terminal profile and may provide a command
that opens that profile. The profile uses VS Code's terminal-provider API and a
`vscode.Pseudoterminal` backed by Kabibi and washmhost.

VS Code owns the terminal UI and rendering. The extension forwards terminal
input to Kabibi and emits Kabibi's output through the pseudoterminal events.
VS Code's integrated terminal renders that output.

**Do not bundle or launch Kabibi's browser terminal UI for this feature.** In
particular, do not bring forward Kabibi's xterm.js UI or its WebGL2 renderer.
There is no Kabibi webview terminal and no second terminal renderer: VS Code
provides the terminal surface.

Each visible terminal profile instance starts an independent Kabibi shell
session. It retains the normal Kabibi shell behavior and non-AI panels, including
the Ctrl+O blue-panel file manager.

## Kabibi AI is disabled in extension-launched shells

For the first VS Code release, every Kabibi shell launched by the extension
starts in an explicit AI-disabled mode. The extension passes the mode at startup;
it does not change the default behavior of Kabibi when launched outside VS Code.

In this mode:

- Shell parsing errors and unknown commands are reported as shell errors. They
  are not redirected to an AI fallback.
- `ai ...` commands do not enter Kabibi's AI command middleware, onboarding, or
  tool harness. They behave as unavailable shell commands.
- AI slash commands such as `/model` are not dispatched.
- Kabibi does not start its own AI session, configure providers, request
  credentials, or initialize AI-only services.
- Shell commands and the Ctrl+O file manager remain available.

This restriction applies to the shell processes used by both the visible
terminal and individual Copilot `run` invocations. It does **not** disable the
extension's separate Copilot-facing tools.

## Copilot-facing tools

The extension contributes its own VS Code Language Model Tools. These are not
VS Code's built-in `run_in_terminal` tool and do not control a visible terminal.
The extension exposes Kabibi's aligned terminal-tool contract:

- `run`
- `run_read`
- `run_send`

Tool input and output remain aligned with Kabibi's tool definitions in
[`ui/shell/tools_exec.go`](../ui/shell/tools_exec.go), returning tuned Markdown
tailored to the execution state. In particular, a `run` result communicates
output, non-zero exit status, `cwd` when relevant, and the unified job `id` when
ejected or truncated. `run` has no shell/session ID input. Each call starts a
fresh execution session with the extension's configured starting environment and
working directory; changes to cwd, environment, or functions are not carried
into the next `run`. A normally completed invocation disposes its session. If
it is ejected, the result returns an `id` for that still-running execution; only
`run_read` and `run_send` calls use that `id`.

### One-shot execution and ejected-job lifetime

Every `run` invocation is independent. A completed command leaves no shell
state for a later invocation to resume. A command that exceeds its foreground
timeout is the exception: its live execution is ejected and remains addressable
through the returned job `id`. `run_read` and `run_send` (including termination
sentinels) accept that `id`; they do not accept or require a shell-session ID.

The extension's job registry must route every returned `id` to exactly one
ejected execution, including when ejections come from separate or concurrent
Copilot calls. IDs must not collide while their executions remain live. Local
IDs are scoped to an `ExecutionSession`, so the extension allocates a unique
tool-visible integer `id` and maps it to the originating execution session and
its local `id`. The `run` Markdown result exposes the tool-visible `id`;
`run_read` and `run_send` inputs are translated back to the local `id`. Unknown
or expired IDs are explicit tool errors; they must never target another
execution or a visible terminal.

An ejected execution may outlive the Copilot call that created it. Reclaim
abandoned background executions through a bounded, extension-owned idle lease,
terminating the execution on expiry. The lease duration is an implementation
constant covered by tests, not a user-facing setting. Extension-host
deactivation terminates every remaining ejected execution.

### Background ejection

Ejection applies only to the current `run` invocation. The ejected execution
keeps running with its original runner and state; it is not resumed by a later
`run` and is never transferred to a visible terminal.

When a `run` exceeds its foreground timeout:

1. Kabibi ejects the still-running command into a managed background job.
2. The command keeps running with its original runner and state.
3. The `run` result reports the job `id` and directs Copilot to `run_read` or
   `run_send` with that `id`.
4. The one-shot shell is not reused by a later `run`; state changes made by
   the ejected execution do not flow into later invocations.
5. Once the job exits, is terminated via `run_send`, or expires, its execution
   state is disposed.

The implementation must use Kabibi's existing eject behavior rather than
reimplementing state copying or job ownership in JavaScript. The extension
owns only the routing map from its unique tool-visible `id` to the originating
`ExecutionSession` and local `id`. Relevant behavior and coverage are in
[`ui/shell/exec_session.go`](../ui/shell/exec_session.go) and
[`ui/shell/exec_session_eject_test.go`](../ui/shell/exec_session_eject_test.go).

### VS Code confirmation, cancellation, and errors

The extension uses VS Code's Language Model Tool API and its normal tool
acceptance flow. `prepareInvocation` supplies useful confirmation context,
including the command and explanation for `run`, or the addressed job and
action for a `run_read` / `run_send` call. It must be side-effect-free; shell
creation and command execution happen only in `invoke`. Returning confirmation
messages requests VS Code's normal confirmation UI, but remembered approvals or
auto-approval policies may bypass a fresh prompt. The extension must not add a
competing Kabibi-specific prompt or claim that confirmation is a sandbox.

The invocation cancellation token is passed to the active tool operation. If
the user cancels a foreground invocation, the active command is cancelled using
Kabibi's cancellation path. Cancelling a `run_read` must not kill its job.
Timeout is different: it ejects the command and returns a job `id` rather than
cancelling it. Cancellation is per invocation, not a chat-session-end signal.

Errors must be returned as errors to VS Code, not disguised as successful tool
results. A rejected or cancelled tool invocation must not leave a shell marked
busy or accidentally affect a different session.

## Runtime and filesystem

The extension selects its host from the available VS Code extension host. The
same product behavior and workspace mapping apply, but the washmhost runtime
must match the selected host.

| VS Code host | Runtime | Required behavior |
| --- | --- | --- |
| Browser-only extension host (`vscode.dev`, `github.dev`, and similar) | The existing browser washmhost infrastructure | Run the Kabibi WASM guest using the browser host and its asynchronous virtual filesystem. Do not introduce a browser terminal UI or claim arbitrary OS process spawning. |
| Desktop local Node extension host | Node washmhost instantiated in the extension-host process | Use the extension host's existing Node runtime. Keep Kabibi's shell interpreter as the primary shell execution path; use host processes for commands that require them. Do not spawn a second Node process to run washmhost. |
| Remote workspace Node extension host (SSH, WSL, containers, Codespaces) | Node washmhost instantiated in the workspace extension-host process | Run shell commands where the workspace lives. Do not assume a browser UI implies a browser extension host when a remote Node host is available. |

Runtime selection belongs in the extension bootstrap. Do not force the browser
host on Desktop when the Node host can be used, and do not assume Node APIs exist
in a browser extension host. Prefer the workspace host when available so
external processes and workspace files are on the same machine; browser-only
VS Code uses the browser entry point. Test host placement explicitly for
desktop, browser-only, and remote-workspace configurations.

Set `extensionKind` to prefer the workspace host when it exists (for example,
`["workspace", "ui"]`). This lets a remote workspace use its remote Node host,
while browser-only VS Code still uses the browser entry point.

The Web extension host uses the `VSCodeMountedFS` mapping embedded directly in
`extension.js` because it has no direct access to the user's filesystem. Do not
split this small extension-specific adapter into a separately loaded `vfs.js`
asset. Base-first shadowing in `createBrowserFilesystem` is deliberate; do not
add a special `renameEntry` `EROFS` bypass check for `VSCodeMountedFS`. Desktop
and remote Node hosts must use real host paths and the actual workspace cwd,
just like a native terminal. Do not create temporary workspace symlinks, mount
projections, or `/workspace` path translations for Node. In multi-root
workspaces, choose a real folder as the initial cwd; the other roots remain
accessible by their actual filesystem paths.

Shell state isolation does not imply filesystem isolation: visible terminals,
one-shot `exec` invocations, and ejected jobs can all read and modify the same
real workspace files. A completed `exec` does not carry its cwd or environment
into another invocation.

The browser host does not provide arbitrary native OS process spawning, and Node
hosts use the Node washmhost implementation in the extension process for
process compatibility. On **both** hosts, `process_spawn` also supports
executing ARM64 Linux ELF binaries (such as mounted toolchains or user binaries)
through the embedded `kwemu.wasm` emulator. `process_spawn` may still create
native child processes requested by the guest on Node; those are command
processes, not a second Node process hosting washmhost. This is an intentional
host distinction, not a reason to replace the browser runtime with a webview or
a remote shell.

The extension executes shell commands and modifies workspace files. Declare
and test an explicit Workspace Trust policy; do not imply that tool approval or
the browser host sandboxes commands.

## Extension implementation

The extension is raw JavaScript with no bundler. Keep the extension bootstrap,
including the browser workspace filesystem adapter, in `kabibi/vscode/extension.js`.
Preserve the VS Code terminal-provider approach and Copilot tool surface.

### Source-checkout development

At activation, the Node extension host detects the repository layout
`kabibi/vscode` using the repository `go.mod` and extension `package.json`
markers. In that case select `../../release/dist/kabibi.bat`, the Node
washmhost source at `../../mohabbat/washmhost/js/node/index.js`, and the
browser washmhost source at `../../mohabbat/washmhost/js/browser/index.js`
rather than reading a stale staged `kabibi/vscode/washmhost.js`. The
development vegetable path is selected even before the file has been built; a
missing or invalid development artifact must be reported rather than silently
falling back to a stale packaged copy. Otherwise, load `kabibi.bat` (or
`kabibi.wasm`), `washmhost.js`, and `washmhost-node.mjs` from the extension
package. Browser-only hosts cannot read a local checkout artifact and always use
the packaged assets. Extension Node tests must also work from a clean source
checkout without requiring prior asset staging via `go run ./release`.

#### Build and launch from the source checkout

Run these commands from the repository root (the directory containing the root
`go.mod`). The first command builds the Kabibi guest vegetable directly to the
development path consumed by the extension:

```
go run . kabibi -o release/dist/kabibi.bat
```

Then launch VS Code with the source extension and a disposable profile:

```
code --user-data-dir ./target/vscode-ext/user --extensions-dir ./target/vscode-ext/extensions --extensionDevelopmentPath=./kabibi/vscode .
```

The arguments have distinct purposes:

- `--user-data-dir` puts settings, state, and caches under `target/vscode-ext/user`
  instead of changing the regular VS Code profile.
- `--extensions-dir` isolates installed extensions under
  `target\vscode-ext\extensions`; it does not install the source extension.
- `--extensionDevelopmentPath` loads `kabibi/vscode` directly from this
  checkout. The final `.` opens the repository as the test workspace.

Pass an absolute path to `--extensionDevelopmentPath`. A relative value can be
resolved incorrectly by the VS Code CLI (for example, as `/kabibi/vscode`),
causing the Extension Development Host to start without loading Kabibi. The
isolated `--extensions-dir` is intentionally empty; the development extension
is loaded from `--extensionDevelopmentPath`, not installed into that directory.

On activation, the extension identifies the checkout from its directory layout
and repository markers, selects `release/dist/kabibi.bat`, and imports the Node
washmhost source from `mohabbat/washmhost/js/node/index.js`. It does not use a
VSIX, download, or installed extension version for this launch. If the
development vegetable has not been built, startup reports that missing artifact
instead of silently running the package's stale copy.

In the launched window, open **🐚︎ Kabibi** from the terminal profile picker or
run **🐚︎ Kabibi: Open Shell**. Trust the checkout workspace if VS Code prompts
for it. To try updated guest or extension code, close the development window,
rebuild the vegetable, and launch the same command again; alternatively, use
**Developer: Reload Window** after rebuilding so the extension host starts a
fresh runtime and reads the new artifact. This source-checkout detection is for
Node extension hosts; browser-only hosts continue to use packaged assets.

### In-process Node washmhost

The Node washmhost module must expose a per-instance construction API that
creates its host state and default `env` import object without instantiating or
starting the WASM guest. The VS Code extension obtains that instance in the
existing extension-host Node process, adjusts only the needed import functions,
then asks the instance to instantiate and run the guest with the finalized
imports. WebAssembly binds the import functions during instantiation, so all
overrides must be installed before `run`.

Each instance owns its ABI environment, cwd, stdio handles, pending operations,
signals, PTY handles, and exit state. It must not use `process.chdir`,
`process.exit`, or process-global signal handlers to implement guest behavior.
Relative filesystem paths and child-process cwd resolve against that instance's
cwd; `set_cwd` updates only that instance. The extension host's cwd, environment,
stdio, and lifetime must remain untouched.

The extension wires the visible terminal's input queue to the instance's stdin
handle and its stdout/stderr handles to VS Code's pseudoterminal write event.
Before instantiation it overrides the Node defaults for:

- `process_exit`: request termination of this guest only; resolve its host run
  with the guest exit code and fire that pseudoterminal's `onDidClose`.
- `fd_isatty`: report the VS Code terminal's stdio handles as terminals.
- `tty_get_size`: return that terminal instance's current dimensions for
  stdio, delegating non-stdio handles to the Node implementation.
- `tty_set_size`: update the instance's stdio dimensions where supported and
  delegate non-stdio handles.
- `tty_set_mode`: handle the VS Code stdin terminal mode without changing the
  extension host's process stdin; delegate non-stdio handles.

The extension updates the instance's dimensions on VS Code resize and signals
the guest through the host instance's signal-delivery API. Default `read` and
`write` implementations continue to handle files, pipes, sockets, and PTYs;
stdio is connected through that instance's configured streams. Overrides must
save and call the instance's defaults for handles or behavior they do not own.
Aliases such as `proc_spawn` must stay consistent with any replaced canonical
imports.

Use the extension host's real workspace folder path as the Node guest's initial
cwd. Do not create a washmhost child process, tool-server child process,
temporary wasm file, temporary workspace mount, or private IPC protocol.
The extension reads the packaged native PTY addon and loads it into the Node
washmhost instance. Guest `process_spawn` remains available for commands and
PTYs as defined by Rusticated ABI.

Host configuration is passed as ordinary constructor arguments, not through
custom environment variables. Remove the `MOHABBAT_PSEUDO_TTY*`,
`MOHABBAT_WORKSPACE_MOUNT`, `MOHABBAT_WORKSPACE_ROOTS`, and
`MOHABBAT_NODE_PTY_ADDON` protocols, along with the Node washmhost's
`MOHABBAT_VERBOSE` environment toggle. Shell environment variables remain
guest environment data; they are not a host-control channel.

The extension is responsible for:

1. Constructing an in-process washmhost instance for each visible terminal.
2. Starting a fresh in-process washmhost instance for each `run`, disposing it on normal completion,
   and retaining only executions ejected into the background.
3. Hosting the Kabibi tool-server guest in-process and routing tool requests
   directly, with an extension-owned registry routing `run_read` and `run_send`
   calls by the returned ejected-job ID. Do not create a child process or
   machine-wide listener.
4. Passing the AI-disabled startup mode as guest arguments to every
   extension-launched Kabibi shell.
5. Mapping tool confirmation and cancellation to VS Code's tool lifecycle.
6. Disposing visible-terminal hosts when their terminals close; expiring
   abandoned ejected executions through the bounded idle lease; and disposing
   all remaining hosts on extension deactivation. Do not depend on a Copilot
   chat-ended event.

The tool server invokes the aligned terminal tools (`run`, `run_read`,
`run_send`) against a fresh one-shot execution session for each `run`. It
retains an ejected session under its unique tool-visible job `id` so `run_read`
and `run_send` reach that exact session and local `id`. Dispose a normally
completed invocation session. The extension must not attach Copilot to a visible
terminal or reimplement Kabibi's underlying execution/ejection behavior.

### `kwemu`, toolchains, and mounts

`kabibi.bat` embeds both `brain` and `kwemu` WASM modules. `extension.js` must
unpack the vegetable bundle once via `unpackVegetableBundle` and cache
`{ brain, kwemu }` (preserving the `loadCachedKabibiWasm` contract or updating
its tests accordingly), then pass `kwemu` / `kwemuWasm` on all four runtime
paths: Desktop terminal, Desktop tool bridge, Web terminal, and Web tool
bridge. Because `washmhost()` only auto-extracts an embedded `kwemu` when given
a raw vegetable rather than an already-unpacked `brain` buffer, `kwemu` must be
passed explicitly. Do not expect `unpackVegetableBundle` to supply a Node-usable
archive decompressor: the browser-slot decompressor exports only
`brot_decompress`, whereas Node `.tar.xz`/`.tar.zst` mounting requires
`brot_decompress_xz`/`brot_decompress_zstd` (or `zlib.zstdDecompressSync`).

`kwemu` execution is always enabled on both Web and Desktop because it requires
no additional download. For Node hosts:

- `mohabbat/washmhost/js/node/index.js` must provide `kw_host_jit_caps`
  (matching the browser host's `1 | 2 | 16 | 32` capabilities),
  `kw_host_jit_compile`, and `kw_host_jit_free` imports for `kwemu.wasm` child
  instances, and must report child instantiation failures rather than silently
  swallowing them with exit code `1`.
- `kwemu` child PTY spawns (`pty` / `pty:cols,rows,term`) must receive
  `terminalSize` and `terminalHandles: [0n, 1n, 2n]` and forward `tty_set_size`
  to `childHost.resize(...)`.
- `mergeMountEnvObject` must join `PATH` entries with `path.delimiter` (`;` on
  Windows, `:` on POSIX) so POSIX mount paths coexist with Windows drive paths,
  and export the helper for testing.

Toolchain and archive mounts are **opt-in** via VS Code configuration
(`contributes.configuration`):

- **Web (`vscode.dev`):** `kabibi.toolchains` defaults to `[]` (no automatic
  download, since `zig` + `go` + `rust` + `crt-musl` total ~525 MB), and
  `kabibi.toolchainBaseUrl` defaults to `https://assets.kabi.bi/`.
- **Desktop / Remote Node:** `kabibi.mounts` defaults to `[]`. When configured,
  mounts load before shell boot and reuse `assets.kabi.bi` ZIPs via Node's URL
  mount path (applying the `BUILTIN_TOOLCHAINS` env/`PATH` layers, since
  `mergeMountEnvObject` only handles `toolchain_*` kinds).
- Never forward `--mount` in guest arguments to `kabibi`; `kabibi/main.go`
  rejects it.
- Share one compiled `kwemu` `WebAssembly.Module` and one read-only `MountTable`
  / ZIP cache across terminals and the tool bridge in the extension host, while
  keeping each terminal's writable workspace/IndexedDB layer isolated.
- Surface background toolchain download/mount progress cleanly (such as via a
  status bar item or output channel) without polluting terminal byte streams.

## Packaging and Marketplace release

The extension package must contain every runtime asset it loads. The release
process stages the Kabibi vegetable, browser and Node washmhost assets,
supported native PTY addons, and the generated PNG icon into `kabibi/vscode`;
a clean release build must produce the complete package.

The Marketplace icon must be a PNG generated from the existing
[`kabibi.svg`](../kabibi.svg). Reference the generated PNG from the extension
manifest; do not point the Marketplace manifest at the SVG.

Before publishing, complete and validate:

- Extension-local README, LICENSE, and CHANGELOG kept in sync with
  `package.json` (documenting `kwemu` ARM64 ELF execution, toolchain/mount
  settings, and Web vs Desktop behavior).
- Manifest license, keywords, a Marketplace-supported category, gallery
  presentation metadata, supported VS Code engine version, `contributes.configuration`
  settings for opt-in toolchains/mounts, and icon.
- Language Model Tool contributions and Agent-mode discoverability metadata
  (`toolReferenceName` and `canBeReferencedInPrompt`) for all four tools.
- Explicit Workspace Trust support metadata. The public Marketplace category
  list does not include `Terminal`; use a listed category unless Marketplace
  validation confirms otherwise.
- Correct runtime and WASM assets for both Web and Node extension hosts,
  including the platform-matching Node PTY addon.
- `.vscodeignore` exclusions that omit tests and development files without
  excluding required runtime assets.
- Reproducible staging through the release build.
- VSIX packaging and inspection of its included files.
- A Node.js version compatible with the selected tooling. The current
  `@vscode/test-web` line requires Node 20 or newer; current `@vscode/vsce` 4.x
  requires Node 22 or newer.

Publishing credentials and the actual Marketplace publish operation are
separate from building and validating the release artifact.

## Verification and release acceptance

### Shell-mode behavior

- Extension-launched Kabibi does not redirect parse errors or unknown commands
  to AI.
- `ai ...` and AI slash commands do not activate Kabibi's built-in AI behavior.
- Normal shell commands and Ctrl+O file-manager panels still work.
- Normal non-extension Kabibi startup retains its existing AI behavior.

### Terminal and host behavior

- VS Code terminal profiles start separate shell sessions and render entirely
  through the VS Code terminal.
- Resizing and input are forwarded through the terminal-provider API.
- Workspace reads and writes work for single-root and multi-root workspaces.
- Web tests run through browser washmhost without bundling or invoking Kabibi's
  terminal renderer, and verify `kwemu` ARM64 ELF execution with shared
  read-only mounts.
- Desktop tests verify in-process Node washmhost instantiation, external
  command spawning and `kwemu` ARM64 ELF execution through the Rusticated ABI,
  Windows `PATH` delimiter preservation in `mergeMountEnvObject`, real-path
  workspace access, and isolation between concurrent washmhost instances.

### Copilot tool behavior

- Each `exec` starts with fresh shell state and disposes that shell when the
  command completes normally.
- An ejected `exec` returns an ID that uniquely addresses its background
  execution. `term_*` calls using that ID affect only that execution.
- Missing, unknown, and expired job IDs fail explicitly. No call falls back to
  another execution or a visible terminal.
- `exec` returns its output, footer, exit status, and cwd.
- A timed-out `exec` ejects, returns a job ID, and permits another `exec` in the
  independent fresh shell.
- The ejected job can be read, sent input where supported, and terminated only
  through its returned job ID.
- Ejected-job state changes do not leak into a later `exec`.
- VS Code confirmation and cancellation use the native tool lifecycle without
  duplicate prompts or success-shaped error results. Tests account for
  remembered or auto-approved tool permissions.
- Idle expiry terminates an abandoned ejected execution; extension deactivation
  terminates all remaining executions and visible-terminal hosts.

Run the extension's Node tests (without requiring staged assets in source
checkouts), the relevant Kabibi tests and documented Rusticated/custom-sysroot
builds, `start-web` with an opt-in toolchain enabled, a real `vscode.dev`
verification (Cache API and CSP `connect-src` behavior), and `vsce package`.
Inspect the resulting VSIX rather than relying only on tests that map staged
asset reads back to source files. Test against VS Code 1.99 or newer, and
include a current stable release in the release gate.

## Testing and Validation

The tests target the **boundaries where this feature could accidentally become
the wrong product**, not just individual functions. The highest-risk changes
are: disabling Kabibi’s AI only in extension-launched shells, isolating
one-shot `exec` invocations while routing ejected jobs by ID, choosing the
correct washmhost for each host, and packaging the actual assets the extension
runs.

### Likely change hotspots

1. **AI-disabled startup mode.** The setting will need to reach every shell entry path, then gate parse-error fallback, `ai …` handling, and slash-command dispatch without disturbing normal Kabibi startup. Likely touchpoints include `main.go`, `piped.go`, `shell_widget.go`, `ai_onboarding.go`, and `app_widget.go`. This is the area most at risk of scattered, incomplete gates.

2. **Copilot tool execution and ejected-job routing.** Each `exec` gets a fresh shell that is discarded on normal completion. An ejected execution is retained under the ID returned by that `exec`, and only `term_*` uses that ID. Ensure IDs route to the correct job across concurrent calls without relying on VS Code chat identity. Preserve behavior in `tools_exec.go` and `exec_session.go`; do not recreate it in JavaScript.

3. **Extension host bootstrap.** `extension.js` selects browser washmhost or constructs a Node washmhost instance inside the Node extension host, then overrides that instance's import functions before WASM instantiation. The Web workspace mapping is implemented in that same file; Desktop and remote Node use real paths. A source-checkout extension loads the freshly built `../../release/dist/kabibi.bat`; an installed extension loads its staged package asset. The VS Code terminal provider remains the only terminal UI: its output goes to VS Code to render.

4. **Build and release staging.** `release/main.go`, the extension manifest, and packaged host assets must agree. A passing source-level test is not enough if the VSIX omits a runtime file.

### Testing proposal

I’d make the test pyramid build from the shell outward:

- **Go behavior tests:** Test AI-disabled and normal startup side by side. With AI disabled, malformed input and unknown commands must produce shell errors, `ai …` and `/model` must not invoke Kabibi’s AI harness, and Ctrl+O must still open the file manager. Existing shell AI and slash-command tests are good places to extend.

- **Shell ejection tests:** Reuse the already substantial cases in `exec_session_eject_test.go`. Add coverage at the tool contract boundary so an `exec` timeout returns the correct job ID and footer, a later independent `exec` can run while the ejected job remains active, and `term_read`/`term_input`/`term_kill` affect only the addressed job. Use gates and channels for timing-sensitive cases rather than relying on sleeps.

- **Extension adapter tests:** Test that `exec` has no shell/session ID input and that `term_*` accepts the returned ejected-job ID. Verify normal completion disposes the invocation shell and does not preserve cwd/environment; concurrent ejections receive unambiguous IDs; and missing, unknown, expired, or completed IDs fail explicitly. Test that confirmation rejection does not launch a command and cancellation does not create an ejected job.

- **Real host acceptance tests:** Extend the existing `vfs.test.js` style, but run the **built extension assets**, not only source files substituted by the test harness. In the browser host, verify shell behavior, workspace reads/writes, resize/input, and the expected lack of arbitrary process spawning. On Desktop and remote Node hosts, verify washmhost runs in the extension process, guest `process_spawn` can spawn an external command where the workspace lives, filesystem operations use real paths, and Kabibi's interpreter still handles normal shell syntax. Include browser duplicate-named multi-root folders, two isolated visible terminals, concurrent ejected jobs, and PTY input with the packaged native addon on each supported OS/architecture.

- **VS Code/Copilot acceptance:** Run a real VS Code extension-host smoke test for the terminal profile and tool registration in Agent mode on VS Code 1.99 or newer. Then do a release-gate Copilot check: under default approval settings, confirmation can be accepted or rejected; cancellation interrupts a foreground command; timeout ejects rather than cancels; and `term_*` can manage the ejected job using the returned ID. Remembered approvals may suppress later prompts. A real Copilot interaction should be a release check, not a CI dependency on account credentials or a live model.

- **VSIX validation:** Build from a clean staging state, package it, and inspect the VSIX contents. Verify the PNG generated from the SVG and all selected runtime assets are present; verify that no Kabibi browser terminal renderer or WebGL UI has slipped into the package. Run Marketplace validation for categories and metadata before publishing.

The key pass/fail criterion is end-to-end: **the tested extension artifact** must preserve those behaviors across the VS Code tool API, the session router, the Kabibi shell, and the selected host—not merely pass unit tests for each piece in isolation.

### Manual acceptance runbook

These are behavioral acceptance tests, not screenshot tasks. A test passes only
when its stated result is observed and checked. Screenshots document that result;
they do not replace checking command output, filesystem state, session state, or
tool results.

#### Test setup and evidence rules

1. Build and stage the release candidate so the test uses the same WASM and
   washmhost assets that will be packaged. Do not rely on the unit-test mapping
   that substitutes source files for missing staged assets.
2. Start `vscode-test-web` with `--browser none`, `--quality stable`, and a
   pinned VS Code commit. Open the served URL in the integrated browser frame;
   do not launch a second Chromium instance for this run. Record the exact
   command and URL.
3. Use a disposable workspace containing:
   - `README.md` with a known, unique line such as `KABIBI_WORKSPACE_FIXTURE`.
   - `alpha/seed.txt` and `beta/seed.txt`, each with distinct contents.
   - Multi-root folders with distinct names and seed files, plus a case with
     duplicate folder names that must be disambiguated.
4. Record the extension build/commit, VS Code version, browser, host type (Web
   or Desktop), workspace layout, and test date. For Copilot tests, record
   whether the test used a signed-in Copilot account and the tool-approval
   policy (default, remembered, or auto-approved).
5. After each test, record the exact input, observed output or external state,
   pass/fail, and any error. Capture screenshots only after the outcome is
   visible—for example, after a file exists and its contents are verified, not
   merely after issuing the write command.

#### Web-host terminal

**WEB-01 — Open Kabibi in the VS Code terminal**

1. Open a Kabibi terminal using the contributed profile or its open command.
2. Wait for Kabibi's shell prompt, then run `printf 'KABIBI_TERMINAL_OK\n'`.
3. Confirm the command output appears in the VS Code integrated terminal and
   that typing another command works.
4. Confirm there is no Kabibi browser terminal page, webview, xterm.js UI, or
   WebGL2 renderer layered over or replacing the VS Code terminal.

**Pass:** the VS Code terminal owns the visible surface and renders the shell
output; the shell remains interactive.

**Screenshot:** after `KABIBI_TERMINAL_OK` is visible, capture the VS Code
window with the terminal tab, prompt, and result. This documents the actual
rendering surface, not just that the terminal was opened.

**WEB-02 — Workspace reads and writes**

1. Run `cat /workspace/README.md` and confirm the unique fixture line is read.
2. Run `printf 'KABIBI_WRITE_OK\n' > /workspace/kabibi-vscode-write.txt`.
3. Refresh or inspect the VS Code Explorer and open the new file in the editor.
4. Confirm the editor contains exactly `KABIBI_WRITE_OK` followed by a newline.
5. Re-read the file from Kabibi and confirm the same contents.

**Pass:** both directions agree: Kabibi reads the VS Code workspace, and a
Kabibi write becomes visible through VS Code's workspace APIs.

**Screenshot:** capture after the new file is visible in the Explorer and its
verified contents are open in the editor, with the successful shell command
visible if practical.

**WEB-03 — Multi-root workspace mapping**

1. Open a workspace with roots named `alpha` and `beta`.
2. Run `cat /workspace/alpha/seed.txt` and
   `cat /workspace/beta/seed.txt`.
3. Create one file under each root and verify each appears in the corresponding
   VS Code folder.
4. Try a nonexistent root name and confirm the operation fails rather than
   silently reading or writing another root.

**Pass:** each named root maps to its own VS Code workspace folder, and invalid
root names fail clearly.

**Screenshot:** capture the two folders and their distinct created files after
the writes have been verified.

**WEB-04 — Shell operation and terminal resizing**

1. Run ordinary shell operations that exercise the interpreter, such as
   `pwd`, variable assignment/export, a pipeline, and file redirection.
2. Resize the VS Code terminal narrower and taller, then run another command.
3. Confirm input still reaches Kabibi, output is still legible, and terminal
   state has not reset during resize.

**Pass:** the shell remains usable and preserves its cwd/environment across
terminal resizes.

**Screenshot:** capture a completed command after resize at the new dimensions;
do not use a screenshot of the resize gesture alone.

**WEB-05 — Kabibi's AI is disabled without disabling the shell**

1. Enter a known invalid one-line shell construct. Confirm Kabibi reports a
   parser error and does not hand the text to an AI.
2. Run a uniquely named nonexistent command. Confirm a normal shell
   command-not-found error, with no AI prompt, generated answer, or provider
   setup.
3. Run `ai status`. Confirm it does not enter Kabibi's AI builtin or onboarding
   flow.
4. Enter `/model`. Confirm no model picker or AI slash-command action opens.
5. Run a valid shell command afterward and confirm the session is still usable.

**Pass:** all four AI entry paths remain inactive, while normal shell execution
continues. The expected failure text may vary by host; the decisive check is
that no Kabibi AI flow runs.

**Screenshot:** capture the shell's resulting error/output after the invalid
command and `ai status`, with no AI dialog or generated response. Pair this
with the test log stating that no AI flow was entered.

**WEB-06 — Ctrl+O file manager remains available**

1. Press Ctrl+O at the shell prompt.
2. Browse to the fixture files and select or preview one.
3. Exit the panel and run another shell command.

**Pass:** the blue-panel file manager opens, shows the real mounted workspace,
and returns control to the shell without losing the session.

**Screenshot:** capture the populated file-manager panel showing the known
fixture names, then capture or record the successful command after returning
to the shell.

**WEB-07 — Visible terminal sessions are isolated**

1. Open two Kabibi terminal instances and arrange them so both outputs are
   visible.
2. In terminal A, run `cd /workspace/alpha` and
   `export KABIBI_TERMINAL_OWNER=alpha`.
3. In terminal B, run `pwd` and `echo "$KABIBI_TERMINAL_OWNER"`.
4. In terminal B, set a different cwd and value. Recheck terminal A.

**Pass:** A retains only A's cwd and environment; B retains only B's. Both can
still access the shared workspace files.

**Screenshot:** capture both terminals after printing their respective cwd and
owner values. The screenshot should show the observed independent state, not
just two open terminal tabs.

#### Copilot tools and ejected-job behavior

These tests require Copilot Chat in agent mode with the extension's tools
available on VS Code 1.99 or newer. Use a disposable workspace and harmless
commands. If Copilot is not available in the Web test host, record the Web case
as blocked; a Desktop run does not establish Web-host tool discovery.

**COP-01 — Tool exposure**

1. Open the Copilot tool picker or tool list.
2. Confirm the extension exposes `exec`, `term_read`, `term_input`, and
   `term_kill` as Kabibi tools.
3. Confirm these are the extension's custom tools and do not attach Copilot to
   a visible Kabibi terminal.

**Pass:** all four tools are discoverable and identifiable as Kabibi extension
tools.

**Screenshot:** capture the actual Copilot tool list with all four tools
visible.

**COP-02 — VS Code approval and rejection**

Run under default approval settings with no remembered approval for these
tools. A remembered or auto-approved policy may legitimately suppress the
confirmation UI; that is VS Code policy, not an extension-specific prompt.

1. Ask Copilot to use `exec` to create a uniquely named marker file.
2. When VS Code presents its normal tool-approval UI, verify it shows the
   command and explanation.
3. Reject the invocation.
4. From a Kabibi terminal, verify the marker does not exist.
5. Repeat with a different marker and approve it.
6. Verify the approved file exists and contains the exact requested contents.

**Pass:** rejection prevents the side effect; approval performs it; the tool
result reports the command outcome. Verify filesystem state independently of
the chat response.

**Screenshots:** capture the approval UI with the proposed command; after
rejection, capture the resulting chat state and shell check showing the marker
is absent; after approval, capture the created file and verified contents.

**COP-03 — Completed exec invocations do not preserve state**

1. In conversation A, invoke `exec` with
   `cd /workspace/alpha && export KABIBI_COPILOT_OWNER=alpha && pwd && echo "$KABIBI_COPILOT_OWNER"`.
2. After that command completes, invoke a new `exec` from A with `pwd` and
   `echo "$KABIBI_COPILOT_OWNER"`.
3. In a separate conversation B, run a one-shot command that changes cwd and
   sets a different value, then run a second `exec`.
4. Run the same checks in a visible Kabibi terminal, whose shell remains
   interactive and persistent.

**Pass:** each completed `exec` starts with the configured initial cwd and
environment; state changed by a completed invocation is not carried into the
next invocation. The visible terminal retains its own interactive state and
does not share it with either Copilot call.

**Screenshot:** capture the in-command state changes, the fresh state in the
next `exec`, and the separately retained visible-terminal state.

**COP-04 — Ejection preserves only the background execution**

Use a unique release-file name for each run. In conversation A, call `exec`
with `timeout_sec: 1`. The fixture must wait using a yield-capable async shell
operation; do not use a pure busy-spin loop, which can starve the browser host.

The fixture should set `KABIBI_EJECT_VISIBLE=before`, wait for a unique release
signal, then set `KABIBI_EJECT_BACKGROUND=after`, change cwd, and print
`KABIBI_BACKGROUND_FINISHED`.

1. Confirm `exec` returns with `still_running: true`, its job ID, current
   output, and a footer directing Copilot to the corresponding `term_*` tools
   with that ID.
2. Before releasing the job, call a new `exec`. Confirm it runs promptly from
   the configured initial cwd and does not see
   `KABIBI_EJECT_VISIBLE=before`.
3. Have that foreground `exec` write the unique release file.
4. Use `term_read` with the returned job ID until the job reports exit and
   `KABIBI_BACKGROUND_FINISHED`.
5. Run another fresh `exec`; confirm it still has its configured initial cwd
   and does not see either variable set by the ejected execution.

**Pass:** timeout ejects instead of cancelling; a later independent `exec` runs
while the job runs; the ejected execution is controllable only by its returned
job ID; its state is not imported by later invocations. Confirm that the
browser host remains responsive while the fixture waits.

**Screenshots:** capture the ejected `exec` result with its returned ID, the
independent later `exec`, and the final `term_read` output/status. A screenshot
of only the timeout notice is insufficient.

**COP-05 — Kill an ejected job**

1. Start a yielding, otherwise nonterminating fixture with `timeout_sec: 1`.
2. Record the returned job ID and invoke `term_kill` with that ID.
3. Use `term_read` with that ID to verify the job is exited.
4. Run a new `exec` and confirm it starts with fresh shell state.

**Pass:** the addressed job stops and the tool reports its final status; no
unrelated job is killed.

**Screenshot:** capture the kill result and the subsequent read showing the
same job ID as exited, followed by a successful new `exec`.

**COP-06 — Interactive background input on Desktop**

This case uses the Desktop Node washmhost and a known interactive process
fixture that echoes received input.

1. Start the fixture through `exec` with a short timeout so it ejects; record
   the returned job ID.
2. Send a unique line with `term_input` using that ID.
3. Read the output using `term_read` with that ID.

**Pass:** only the addressed process receives the input and emits the unique
echo. On the Web host, where arbitrary OS process spawning is unavailable,
`term_input` must report an honest unsupported/no-interactive-PTY result for a
job without an input-capable PTY; it must not claim success.

**Screenshot:** on Desktop, capture the `term_input` result and the matching
echo in the subsequent `term_read` result.

**COP-07 — VS Code cancellation is not timeout ejection**

1. Start a foreground command that remains active, with a timeout long enough
   not to eject during the test.
2. Cancel it through VS Code's normal tool cancellation UI.
3. Confirm the invocation reports cancellation rather than a successful
   background job ID.
4. Run another `exec` and confirm it starts with fresh shell state.
5. Confirm no command continues silently in the background.

**Pass:** user cancellation stops the foreground operation; it is not reported
as timeout ejection, and no unrelated execution is affected.

**Screenshot:** capture the cancelled invocation's final state and the
successful follow-up tool call. Verify process/session state independently.

#### Desktop host

**DESK-01 — In-process Node washmhost and process execution**

1. Open the extension in Desktop VS Code and start a Kabibi terminal. Verify
   washmhost runs in the extension-host process and no second Node host process
   is launched.
2. Run a controlled external-process fixture supplied by the test setup. It
   must print unique stdout and stderr markers and exit with a known nonzero
   code.
3. Verify both streams, the exit code, and cwd/environment propagation. Confirm
   `process_exit` closes only this Kabibi terminal and leaves the extension
   host active.
4. Run shell-interpreter syntax and confirm it continues to be handled by
   Kabibi rather than being incorrectly passed through as one OS command.

**Pass:** this demonstrates direct in-process Node washmhost execution,
Rusticated ABI child-process support, and Kabibi's shell-first execution
behavior without process-global cwd, stdio, signal, or exit side effects.

**Screenshot:** capture the completed external command with both output markers
and its reported exit status visible.

**DESK-02 — Re-run terminal and ejected-job isolation**

Repeat WEB-07 and COP-03 on Desktop. This ensures selecting the Node host does
not accidentally introduce shared process state between terminals and
completed one-shot `exec` invocations.

#### Close-out and evidence

1. Close a visible terminal while a long-running foreground command is active.
   Confirm its host and command are disposed and a newly opened terminal starts
   with a fresh cwd and environment while workspace files remain.
2. In a test build with an accelerated idle lease, leave an ejected execution
   idle and verify that expiry terminates it and its ID no longer targets a
   live job.
3. Deactivate the extension host with ejected executions still present; confirm
   all are terminated.
4. Repeat any failed case from a fresh host and record whether it is
   reproducible.
5. Save screenshots under the matching test IDs above. Each image must show the
   completed observable behavior; attach a short evidence note listing the
   checked command output or external state. Never count an image of a click,
   prompt, or open panel alone as a passing test.
