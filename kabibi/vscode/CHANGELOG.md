# Change Log

## 0.8.53

- Wire the embedded `kwemu.wasm` ARM64 ELF emulator on all four extension paths
  (Desktop and Web, visible terminals and Copilot tool bridge).
- Add Node `washmhost` `kw_host_jit_{caps,compile,free}` support, child error
  reporting, `kwemu` PTY sizing/resize forwarding, and Windows `PATH` delimiter
  preservation in `mergeMountEnvObject`.
- Add opt-in `kabibi.toolchains`, `kabibi.toolchainBaseUrl`, and `kabibi.mounts`
  settings with shared read-only mount caches and non-intrusive Web mount status
  feedback.
- Load source-checkout browser and Node `washmhost` modules directly in
  development and tests without requiring prior asset staging.

## 0.8.32

- Run Desktop and remote Node washmhost instances directly in the VS Code
  extension host, with per-instance stdio, terminal, cwd, and exit handling.
- Remove Node-host child-process startup and the private TTY/workspace/addon
  environment-variable protocols; Desktop uses real filesystem paths.
- Keep the browser workspace filesystem adapter in `extension.js` and use the
  freshly built checkout vegetable for source-development launches.

## 0.8.29

- Fix Desktop terminal startup by omitting the redundant guest executable name
  from Node-host WASM arguments.

## 0.1.0

- Add a VS Code-owned `🐚︎ Kabibi` terminal profile with `🐚︎ Kb` terminal tabs.
- Add independent Copilot terminal tools with one-shot execution and managed
  background-job routing.
- Disable Kabibi's own AI behavior in extension-launched shells.
