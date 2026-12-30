# AGENTS.md

`tern-projects` is a native Luau Tern plugin for local projects, live chat panes and file-backed chat history. Use Tern storage and APIs directly; no build or external indexer.

## Contribution workflow

`hal666` is the sole maintainer. Use [Issues](https://github.com/hal666/tern-projects/issues) for feedback. Pull requests are disabled. See [CONTRIBUTING.md](CONTRIBUTING.md) for reporting guidelines and setup. Preserve the original MIT notices.
- Prefer Jujutsu (`jj`) for version-control tasks; use Git if `jj` is unavailable. Do not run destructive version-control commands unless explicitly requested.
- Keep changes focused. Update this file when the code map, commands, conventions, or core invariants change; do not turn it into a change log or an exhaustive file inventory.
- Maintainers handle version bumps when publishing releases. Do not change `plugin.toml`'s version unless the maintainer requests a release; commits without a version increase do not trigger update notifications.

## Verification

Run commands from the repository root with Tern and the tools below. No build step.

```sh
python3 scripts/test_library.py                        # KV project state and read-only old library import
python3 scripts/test_history.py                        # File discovery, search scopes and preview
python3 scripts/test_transcripts.py                    # OMP, Claude Code, Codex and Pi JSONL
python3 scripts/test_tools.py                          # Directory and command handling
python3 scripts/check-luau.py                          # Requires luau-compile 0.745
python3 scripts/test_i18n.py                           # Requires Luau CLI 0.745; catalog parity + locale adaptation
python3 scripts/test_chat_launch.py                    # Requires Luau CLI 0.745
python3 scripts/test_recents.py                        # Requires Luau CLI 0.745; project rows, pinned chats and panel actions
python3 scripts/test_live_agents.py                    # Requires Luau CLI 0.745; unread marks and tab acknowledgements
python3 scripts/test_follow_cwd.py                   # Requires Luau CLI 0.745; panel folder follows the tab's terminal, no window
luau scripts/test_open_chats.luau                    # Requires Luau CLI 0.745; Open chats terminal fallback, no window
python3 scripts/test_sidebar.py                      # Requires Luau CLI 0.745; per-tab sidebar panels, no moves or resizes on tab switch
tern plugin test . <scenario.txt>                      # Isolated native UI checks
actionlint                                           # Requires actionlint 1.7.12
tern plugin types .                                  # Regenerate tern.d.luau after Tern updates
tern plugin link .                                   # Link plugin to local Tern instance
tern plugin reload                                   # Reload plugin in running Tern instance
```

- Run checks relevant to the change. Keep tests isolated with synthetic projects and session files; do not rely on the developer’s chat stores.
- Luau checks compile runtime files at the root and under `blocks/` and `lib/`, excluding generated declarations. They do not check SDK types or native UI behavior; verify UI changes in Tern.
- CI runs on pushes to `main` and manual dispatch. Preserve the stable `PR checks` aggregate: failure, cancellation, or skipped dependencies must fail it. Keep fork runs secret-free, permissions read-only, checkout credentials unpersisted, actions commit-pinned, and downloaded tools checksum-verified. See [CONTRIBUTING.md](CONTRIBUTING.md#local-checks) for tool setup.

## Repo layout

| Area | Responsibility |
| --- | --- |
| `host.luau` | Host process: start update checks, register the panel, manage shared state. |
| `window.luau` | Window process: shortcuts, native settings, toggles, and the `tern-projects://launch`, `pick-folder`, `follow`, `live` and `focus` routes. |
| `lib/sidebar.luau` | Window-only: omnipresent sidebar — keeps the Projects panel pinned left in the shown tab, open state and width, Projects toggle. |
| `lib/sidebar-view.luau` | Live status, harness icons and file/title matching. |
| `lib/live-agents.luau` | Window-only: publishes Tern agent state (working, needs input, unseen done/failed) to Projects panels. |
| `blocks/panel.luau`, `styles.css` | Sidebar projects, project pins, pinned chats, search, preview and settings. |
| `lib/library.luau`, `lib/import-projects.luau` | Host KV project state and desktop read-only import of legacy local projects. |
| `lib/workspace.luau`, `lib/history.luau`, `lib/transcripts.luau` | Local projections, time-sliced file discovery, JSONL parsing, search and preview. |
| `lib/folders.luau`, `lib/tools.luau` | Local directory picker operations, tool discovery and launch plans. |
| `lib/updates.luau` | Host-only update checks, consent-gated installation, recovery. |
| `lib/chat-launch.luau`, `lib/resume.luau` | Origin-targeted host tab/split launches and ACP resume command selection. |
| `lib/follow-cwd.luau` | Window-only: per-tab last focused terminal/agent, pushes its folder to the tab's panels; `follow?` route for Refresh. |
| `lib/input.luau`, `lib/textfield.luau` | Shortcuts, UTF-16 native edits, UTF-8 text fields. |
| `lib/ui.luau`, `lib/picker.luau`, `lib/project-editor.luau`, `lib/fmt.luau`, `lib/i18n.luau` | Shared widgets, selection sheets, project drafts/directory browser, formatting, localization wrapper. |
| `locales/` | Native Tern `tern.i18n` message catalogs (`en.json`, `zh-Hans.json`) including localized manifest metadata. |
| `scripts/check-luau.py`, `scripts/test_*.py`, `.github/workflows/ci.yml` | Luau compilation, focused regressions and CI checks. |
| `plugin.toml`, `CHANGELOG.md`, `CONTRIBUTING.md`, `docs/` | Manifest, release notes, reporting guidelines and technical guides. |
| `tern.d.luau` | Gitignored generated Tern declarations. |

For a new harness, follow [docs/adding-a-harness.md](docs/adding-a-harness.md) rather than inventing a second adapter pattern.

## Code conventions

- **Luau:** every runtime file starts with `--!strict`. Window scripts must not call host-only APIs (`tern.fs.*`, `tern.pane.list`). Guard nil execution contexts and pane/generation liveness before applying asynchronous results. Use `lib/input.luau` for native UTF-16 edit conversion.

## Invariants

Subsystem invariants live in [docs/invariants.md](docs/invariants.md). Before changing an area, read its section; when a change moves an invariant, update that section in the same change.

|Area|Section|
|---|---|
|Host KV, SQLite import and local history|[Storage](docs/invariants.md#storage)|
|Update checks and installation|[Plugin updates](docs/invariants.md#plugin-updates)|
|Shortcuts, `tern-projects://` routes, New chat and Resume|[Keyboard shortcuts and chat launch](docs/invariants.md#keyboard-shortcuts-and-chat-launch)|
|Read-only transcript drawer|[Chat preview](docs/invariants.md#chat-preview)|
|Omnipresent sidebar, Projects toggle, live agent state|[Sidebar](docs/invariants.md#sidebar)|
