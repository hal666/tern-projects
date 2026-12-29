# Adding a local history source

Keep the plugin self-contained: no build step, database server or executable download. History is read-only; only the user's explicit New chat or Resume action may launch a chat tool.

1. **Discover files** in `lib/history.luau`. Name the exact store under the home directory, its known subdirectory depth and filename pattern. Avoid unrelated files, hidden entries and nested helper sessions. Use bounded regular-file reads and checkpoint long loops.
2. **Parse records** in `lib/transcripts.luau`. Derive a stable ID and working directory, times in milliseconds, title and human-visible messages. Treat malformed, truncated and tool-only rows as untrusted input. Keep search and preview text bounded, skip private reasoning, and preserve valid UTF-8. Never read an arbitrary path given in a transcript.
3. **Launch safely** in `lib/tools.luau`. Choose a fixed executable name and argument grammar. Reject unsupported IDs and shell-unsafe arguments rather than executing a transcript-provided command. Carry the session identity in `resume.argv`. Match live panes in `lib/sidebar-view.luau` without overriding conflicting file identities.
4. **Expose the tool** in `blocks/panel.luau`, `lib/fmt.luau`, `locales/en.json` and `locales/zh-Hans.json`. Document which local files the plugin reads in [README](../README.md).
5. **Exercise real shapes** with synthetic examples in `scripts/test_transcripts.py`, `scripts/test_history.py` and `scripts/test_tools.py`. Cover a partial write, duplicate identity, unsafe arguments, folder boundaries, search, preview and resume. Run the [local checks](../CONTRIBUTING.md#checks).
