# 问题反馈与本地开发

本项目由 [@hal666](https://github.com/hal666) 独立维护。仅接受 [Issues](https://github.com/hal666/tern-projects/issues)，已关闭 Pull Requests。反馈时请隐去令牌、私人路径和会话内容。

Report bugs and suggestions through [GitHub Issues](https://github.com/hal666/tern-projects/issues), not pull requests. Include your OS and Tern version, the plugin revision, the steps to reproduce, and the expected and actual behavior. Do not upload personal transcripts or databases.

## Local development

[Tern](https://stencil.so/tern) loads this plugin directly. There is no build, separate server, or package dependency installation.

```sh
git clone https://github.com/hal666/tern-projects.git
cd tern-projects
tern plugin link .
tern plugin list --json
```

Link only when no other copy with the same plugin ID is installed. Tern reloads Luau and style changes. Use `tern plugin types .` for matching local SDK declarations. Use `tern plugin test . <scenario.txt>` or `tern serve` with `plugins load` for isolated UI checks. For tests involving history, set `TERN_PROJECTS_HOME` to a temporary home before starting Tern.

## Local checks

Development only: put [Luau 0.745](https://github.com/luau-lang/luau/releases/tag/0.745) (`luau` and `luau-compile`), Python 3 and [actionlint 1.7.12](https://github.com/rhysd/actionlint/releases/tag/v1.7.12) on `PATH`. From the project root:

```sh
python3 scripts/check-luau.py
python3 scripts/test_i18n.py
python3 scripts/test_library.py
python3 scripts/test_history.py
python3 scripts/test_transcripts.py
python3 scripts/test_tools.py
python3 scripts/test_chat_launch.py
python3 scripts/test_recents.py
python3 scripts/test_sidebar.py
python3 scripts/test_follow_cwd.py
python3 scripts/test_live_agents.py
luau scripts/test_open_chats.luau
actionlint
```

The compiler checks syntax and `--!strict` headers, not SDK types or native behavior. Check the actual panel in Tern after UI changes. Use synthetic data for tests. Changes to local storage, launch behavior and file reading must respect [the invariants](docs/invariants.md). Keep the code map in [AGENTS.md](AGENTS.md) current.

## Continuous integration

[CI](.github/workflows/ci.yml) runs on pushes to `main` and manual dispatch. The aggregate status `PR checks` keeps its historical name and fails if a dependent check fails, is cancelled or is skipped. Use read-only permissions, unpersisted checkout credentials, commit-pinned actions and checksum-verified downloads.

See [adding a local history source](docs/adding-a-harness.md) to extend session support.
