#!/usr/bin/env python3
"""Exercise the Luau library against a read-only legacy SQLite fixture and racing windows."""
import argparse
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile


def legacy_rows(path: Path, sql: str) -> str:
    db = sqlite3.connect(path)
    with db:
        db.executescript("""
            CREATE TABLE projects(id INTEGER PRIMARY KEY, name TEXT, icon TEXT, created_ms INTEGER);
            CREATE TABLE project_folders(project_id INTEGER, position INTEGER, path TEXT);
            CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO settings VALUES ('default_harness', '"custom:old"'),
                ('custom_commands', '[{"id":"old","name":"Old","command":"legacy command"}]');
            INSERT INTO projects VALUES
                (1, 'Hybrid', 'rocket', 1700000000010), (2, 'SSH only', 'code', 1700000000020),
                (3, 'Replaced', 'terminal', 1700000000003), (4, 'Removed', 'folder', 1700000000004),
                (5, 'Edited', 'code', 1700000000005), (6, 'Large', 'puzzle', 1700000000001),
                (9007199254740993, 'Share', 'wrench', 1700000000009);
        """)
        db.executemany("INSERT INTO project_folders VALUES (?, ?, ?)", [
            (1, 2, r"C:\Offline Folder"), (1, 0, "ssh://example/home"),
            (1, 1, r"\\?\C:\Work\项目"), (1, 3, "c:/work/项目/"),
            (2, 0, "ssh://example/remote"), (3, 0, r"D:\Add"),
            (4, 0, r"D:\Remove"), (5, 0, r"D:\Edit"),
            (9007199254740993, 0, r"\\server\share\repo"),
        ])
        # More than the default query limit, with a folder crossing the page boundary.
        db.executemany("INSERT INTO project_folders VALUES (6, ?, ?)",
                       ((i, f"/src/part-{i}") for i in range(1002)))
    db.close()
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
    try:
        return "{\n" + "\n".join(
            "{" + ",".join(json.dumps(value, ensure_ascii=False) for value in row) + "},"
            for row in db.execute(sql)
        ) + "\n}"
    finally:
        db.close()


SCENARIO = r'''
local checks = 0
local function check(ok, message) assert(ok, message); checks += 1 end
local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, v in value do result[key] = copy(v) end
    return result
end
local data = [=[C:\Tern data\tern-projects]=]
local present, fail_read, fail_write = true, false, false
local pins = "project-pins:v1"
local kv = {[pins] = {{id = "1", created_ms = 1700000000010}}}
local host = {
    plugin = {data = data},
    json = {null = {}, array = function(t) return t or {} end},
    fs = {exists = function(path) return present and path == data .. "/library.sqlite" end},
    kv = {
        get = function(key) return copy(kv[key]) end,
        set = function(key, value)
            if fail_write then error("Disk full") end
            kv[key] = copy(value)
        end,
    },
}
local failures, pending = {}, {}
local cx = {
    toast = function(_, _, _, detail) table.insert(failures, detail) end,
    hosts = {}, db = {},
}
local window = {plugin = host.plugin, timer = function(_, f) f(cx) end,
    log = {error = function(text) table.insert(failures, text) end}}
local modules = {
    folders = {resolve = function(path, cwd)
        if path:find("Offline", 1, true) then error("Not a readable folder") end
        if path:find("://", 1, true) then error("Not local") end
        return if path == "." then assert(cwd) else path
    end},
}
local function load(name, api)
    local chunk = assert(loadstring(sources[name], name))
    setfenv(chunk, setmetatable({tern = api, os = {time = function() return 1800000000 end},
        require = function(dep) return assert(modules[dep:sub(3)], dep) end}, {__index = getfenv()}))
    return chunk()
end
modules.i18n = load("i18n", host)
modules.fmt = load("fmt", host)
local lib = load("library", host)
local importer = load("import-projects", window)
local function answered(value, err)
    return {next = function(_, fn) fn(value, err, cx) end}
end
local opens, query = 0, nil
function cx.db:open(path, options)
    assert(path == data .. "/library.sqlite" and options.read_only, "open only the existing local library read-only")
    opens += 1
    return answered(opens)
end
function cx.db:query(_, sql, options)
    query = sql
    if fail_read or not rows then return answered(nil, "Cannot read library") end
    local limited = {}
    for i = 1, math.min(options.limit, #rows) do limited[i] = rows[i] end
    return answered({rows = limited})
end
function cx.hosts:send(target, message)
    assert(target == "local", "a remote tab must not receive a local library")
    if not message.rows then return answered(lib.message(message)) end
    return {next = function(_, fn)
        table.insert(pending, function() fn(lib.message(message), nil, cx) end)
    end}
end
-- The first pass asks the window for its query. Python runs that statement on
-- the fixture using SQLite's read-only flags and supplies the result on pass two.
if not rows then importer.start(); print(assert(query)); return end
local function find(id)
    for _, p in lib.read().projects do if p.id == id then return p end end
    return nil
end
local function save(name, paths, id)
    return lib.mutate({op = "project-save", name = name, folders = paths, icon = "code", id = id, cwd = [[d:\add]]}).project
end
local function remove(...)
    lib.mutate({op = "projects-remove", projects = {...}})
end
present = false
importer.start()
check(opens == 0 and #lib.read().projects == 0, "a clean install does not try to open or create a database")
present = true
lib = load("library", host)
fail_read = true
importer.start()
check(#failures > 0 and #pending == 0, "failed read reported without committing an empty import")
fail_read = false
importer.start(); importer.start()
local added = save("  Newer  ", {".", "D:/ADD/"})
check(added.name == "Newer" and #added.folders == 1 and added.folders[1] == [[d:\add]], "resolve before Windows deduplication")
local gone = save("Remove me", {"D:/remove"})
local edited = save("Edit me", {"D:/edit"})
local stale = {id = gone.id, created_ms = gone.created_ms - 1}
check(not pcall(remove, added, stale) and find(added.id) and find(gone.id), "a stale identity aborts the entire removal")
check(not pcall(remove, gone, stale) and find(gone.id), "a conflicting duplicate is not ignored")
remove(gone, gone)
local replacement = save("New folder", {"D:/new"})
check(not find(gone.id) and replacement.id ~= gone.id and not pcall(remove, gone), "same-second re-add cannot reuse a removed identity")
local changed = save("Edited", {"D:/elsewhere"}, edited.id)
check(changed.created_ms == edited.created_ms and find(edited.id).folders[1] == "D:/elsewhere", "edit preserves identity, not the old folder")
check(not pcall(save, "Rejected", {"D:/Offline"}, edited.id) and find(edited.id).name == "Edited", "unreadable new folder cannot partly replace a project")
check(not pcall(save, "No remote", {"ssh://example/tmp"}, edited.id) and find(edited.id).name == "Edited", "no remote folders")
local uid = "omp:test"
lib.mutate({op = "chat-update", uid = uid, pinned = true, unread = true})
lib.mutate({op = "chat-rename", uid = uid, title = "  My title "})
local command = {id = "new", name = "My tool", command = "omp --flag"}
lib.mutate({op = "settings-update", default_harness = "custom:new", custom_commands = {command}, icon_style = "monochrome"})
local revision = lib.revision()
fail_write = true
pending[1]()
check(lib.revision() == revision and not find("1"), "failed import writes publish neither projects nor a revision")
fail_write = false
importer.start()
pending[2]()
check(lib.revision() > revision and #lib.read().projects == 6, "a complete import refreshes panels and preserves newer projects")
local hybrid = find("1")
check(hybrid.name == "Hybrid" and hybrid.icon == "rocket" and #hybrid.folders == 2
    and hybrid.folders[1] == [=[\\?\C:\Work\项目]=] and hybrid.folders[2] == [[C:\Offline Folder]], "hybrid local folders retain primary order, Unicode and offline paths")
check(kv[pins][1].id == hybrid.id and kv[pins][1].created_ms == hybrid.created_ms, "existing sidebar pin still identifies the imported project")
check(find("9007199254740993").folders[1] == [[\\server\share\repo]], "preserve exact SQLite id and UNC folder")
check(find("6").folders[1002] == "/src/part-1001", "a capped query must not silently lose the last folders")
check(not find("2") and not find("3") and not find("4") and not find("5") and find(added.id).name == "Newer", "skip SSH-only and concurrently added, deleted or edited folder sets")
local state = lib.read()
check(state.settings.default_harness == "custom:new" and state.settings.custom_commands[1].command == "omp --flag"
    and #state.settings.custom_commands == 1 and state.settings.icon_style == "monochrome", "legacy commands and defaults cannot override new settings")
check(state.chats[uid].title == "My title" and state.chats[uid].pinned and state.chats[uid].unread, "import preserves chat annotations")
save("Renamed", hybrid.folders, hybrid.id)
remove(find("6"), replacement)
revision = lib.revision()
pending[3]()
check(lib.revision() == revision and not find("6") and not find(replacement.id) and find("1").name == "Renamed", "a late window cannot resurrect or replace projects")
local before = opens
lib = load("library", host)
importer.start()
check(opens == before and not find("6") and find("1").created_ms == hybrid.created_ms, "restart keeps the one-time marker and original pin identity")
lib.mutate({op = "chat-update", uid = uid, unread = false})
local chat = lib.read().chats[uid]
check(not chat.unread and chat.pinned and chat.title == "My title", "acknowledging a chat does not unpin or rename it")
check(not pcall(lib.mutate, {op = "chat-rename", uid = uid, title = "bad\ntitle"}) and lib.read().chats[uid].title == "My title", "reject multiline titles without clearing overrides")
lib.mutate({op = "chat-rename", uid = uid, title = " "})
chat = lib.read().chats[uid]
check(chat.pinned and not chat.title, "clearing an override preserves the pin")
lib.mutate({op = "chat-update", uid = uid, pinned = false})
check(not (lib.read().chats[uid] or {}).pinned, "unpin survives a fresh read")
local function settings(commands, default)
    return lib.mutate({op = "settings-update", custom_commands = commands, default_harness = default}).settings
end
check(not pcall(settings, {command, command}) and not pcall(settings, {{id = "new", name = "Unsafe", command = "omp\nother"}})
    and not pcall(settings, {}, "custom:unknown") and lib.read().settings.default_harness == "custom:new", "invalid command patches leave the saved default intact")
check(not settings({}).default_harness and #lib.read().settings.custom_commands == 0, "removing the default command clears both settings")
settings(nil, "pi")
check(not settings(nil, host.json.null).default_harness and lib.read().settings.icon_style == "monochrome", "explicit null clears only the default harness")
kv, pending = {}, {}
lib = load("library", host)
importer.start()
pending[1]()
local migrated = lib.read()
check(find("3") and not migrated.settings.default_harness and #migrated.settings.custom_commands == 0,
    "even with no native settings, an old command cannot become a launch default")
remove(table.unpack(migrated.projects))
lib = load("library", host)
importer.start()
check(#lib.read().projects == 0 and #pending == 1, "an intentionally empty library stays empty across restarts")
print("Local library: " .. tostring(checks) .. " checks passed")
'''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if runtime is None:
        parser.error(f"Luau runtime not found: {args.runtime}")
    lib = Path(__file__).resolve().parent.parent / "lib"
    sources = "local sources = {\n" + "".join(
        f'[{json.dumps(name)}] = {json.dumps((lib / (name + ".luau")).read_text(encoding="utf-8"), ensure_ascii=False)},\n'
        for name in ("library", "import-projects", "fmt", "i18n")
    ) + "}\n"
    with tempfile.TemporaryDirectory(prefix="projects-library-") as directory:
        script = Path(directory) / "regression.luau"
        script.write_text(sources + "local rows = nil\n" + SCENARIO, encoding="utf-8")
        sql = subprocess.check_output([runtime, str(script)], encoding="utf-8")
        rows = legacy_rows(Path(directory) / "library.sqlite", sql)
        script.write_text(sources + "local rows = " + rows + "\n" + SCENARIO, encoding="utf-8")
        return subprocess.run([runtime, str(script)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
