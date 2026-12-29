#!/usr/bin/env python3
"""Exercise the Projects Recents This folder/All scope without a model or network."""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if runtime is None:
        parser.error(f"Luau runtime not found: {args.runtime}")
    root = Path(__file__).resolve().parent.parent
    fixture = r'''
local assertions = 0
local function check(value, message)
    assert(value, message)
    assertions += 1
end
local function node(kind, props, children)
    return {kind = kind, props = props or {}, children = children or {}}
end
local kv = {}
tern = {
    ui = {node = node, el = node, col = function(children) return node("col", nil, children) end, span = function(text) return node("span", {text = text}) end, link = function(text, href) return node("span", {text = text, href = href}) end},
    json = {array = function(value) return value end, null = false, decode = function(value) return value end, encode = function(value) return value end},
    fs = {exists = function() return true end, write = function() end},
    pane = {list = function() return {{pane = 1}} end},
    plugin = {data = "/tmp/recents-test/plugin"},
    runtime = {os = "linux"},
    getenv = function() return nil end,
    now = function() return 1 end,
    timer = function(_, _) return {cancel = function() end} end,
    kv = {get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end},
}
local global_recent = {{uid = "all-1", title = "All one"}, {uid = "all-2", title = "All two"}}
local scoped_recent = {{uid = "repo-1", title = "Repo one"}}
local projects, snapshot_error, mutation_error = {}, nil, nil
local snapshot_settings, ignored = {}, {}
local calls, pending = {}, {}
local modules = {picker = {}, resume = {}, updates = {get = function() return {local_build = true} end, subscribe = function() return function() end end}}
modules.workspace = {
    revision = function() return 0 end,
    scan = function(cb) cb({}) end,
    request = function(payload, cb) table.insert(calls, payload); table.insert(pending, {payload = payload, cb = cb}) end,
}
local function require(path)
    local name = string.match(path, "([^/]+)$")
    return assert(modules[name], "unknown fixture dependency: " .. path)
end
__MODULES__
local launched = {}
modules["chat-launch"].open = function(_, cwd, command, placement, resuming)
    table.insert(launched, {cwd = cwd, command = command, placement = placement, resuming = resuming})
end
local panel = modules.panel
local function answer(job)
    local p = job.payload
    if p.op == "snapshot" then
        if snapshot_error then job.cb(nil, snapshot_error); return end
        assert(p.view == "mine", "sidebar must never request folder discovery")
        job.cb({projects = projects, settings = snapshot_settings, ignored_sources = ignored, pinned = {}, recent = if p.recent == 0 then {} elseif p.recent_cwd then table.clone(scoped_recent) else table.clone(global_recent)}, nil)
    elseif p.op == "projects-remove" then
        if mutation_error then job.cb(nil, mutation_error); return end
        for _, target in p.projects do
            for i, project in projects do
                if project.id == target.id and project.created_ms == target.created_ms then table.remove(projects, i); break end
            end
        end
        job.cb({ok = true}, nil)
    elseif p.op == "chat-update" then
        if mutation_error then job.cb(nil, mutation_error); return end
        for _, chat in global_recent do
            if chat.uid == p.uid and p.unread ~= nil then chat.unread = p.unread end
        end
        job.cb({ok = true}, nil)
    elseif p.op == "harnesses" then
        job.cb({harnesses = {
            {id = "omp", label = "OMP", installed = true},
            {id = "claude", label = "Claude Code", installed = true},
            {id = "codex", label = "Codex", installed = true},
        }}, nil)
    else
        job.cb({}, nil)
    end
end
local function settle()
    local job = table.remove(pending, 1)
    if job then answer(job) end
end
local function flush()
    local count = 0
    while #pending > 0 do
        count += 1
        assert(count < 200, "unexpected request loop")
        settle()
    end
end
local opened = {}
local renders = 0
local clipboard, toast_kind
local cx = {pane = 1, render = function() renders += 1 end, frame = function() end,
    toast = function(_, kind) toast_kind = kind end, open = function(_, url) table.insert(opened, url) end,
    copy = function(_, text) clipboard = text end}
local function action(s, act, value)
    panel.event(s, {ev = "action", act = act, value = value}, cx)
end
local function last_snapshot()
    for i = #calls, 1, -1 do if calls[i].op == "snapshot" then return calls[i] end end
end
local function uids(list)
    local out = {}
    for _, chat in list do table.insert(out, chat.uid) end
    return table.concat(out, ",")
end
local function shows(s, uid) return s.rows["recent:" .. uid] ~= nil end
local function note(s, key) return s.rows[key] and s.rows[key].ref.label end
local function start(saved)
    local state = panel.init(cx, {"projects", "/tmp/recents/repo"}, saved)
    if not state.activity then action(state, "activity") end
    return state
end
-- A new panel waits for its first snapshot instead of showing the previous scope.
local s = start(nil)
check(s.recent_filter == "folder", "Recents defaults to This folder")
check(#s.recent == 0 and note(s, "recent:wait") == "Loading chats…", "a new panel shows a loading state")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/repo", "This folder scopes the snapshot to the panel path")
check(uids(s.recent) == "repo-1", "This folder shows only its chats")
check(shows(s, "repo-1") and not shows(s, "all-1"), "This folder rows come from the folder list")
check(s.rows["card:first"] and s.rows.create.ref.act == "create", "history alone leaves an Add folder prompt")
local chosen = panel.init(cx, {"projects", "/tmp"}, {view = "discovered", group_chosen = true, mode = "workspaces"}); flush()
check(chosen.mode == "projects" and chosen.rows["card:first"] and not chosen.rows["h:recent"], "old grouping and workspace state do not auto-populate the sidebar")
check(last_snapshot().recent == 0 and not last_snapshot().recent_cwd, "a project-only panel does not request unrelated recents")
action(chosen, "panel-options")
check(table.concat(chosen.menu.ids, ",") == "remove-projects,refresh,activity,mode=settings", "manual projects have no discovery, ignore or archive controls")
panel.event(chosen, {ev = "action", id = "layer.menu", act = "menu-close"}, cx)
check(chosen.menu == nil, "outside click dismisses view options")
action(chosen, "mode", "settings"); flush()
local function pref_key(name) panel.key(chosen, {name = name}, cx) end
pref_key("up"); pref_key("enter")
check(chosen.picker.kind == "resume-placement" and chosen.picker.selected == "tab", "Up reaches the last visible setting, Resume")
pref_key("escape"); pref_key("up"); pref_key("enter")
check(chosen.picker.kind == "new-chat-placement" and chosen.picker.selected == "right", "the previous row is New chat")
chosen.picker.selected = "down"
action(chosen, "choose")
pref_key("enter")
check(chosen.picker.selected == "down", "the saved new chat placement is shown on reopening")
chosen.picker.selected = "right"
action(chosen, "choose")
pref_key("up"); pref_key("enter"); flush()
check(chosen.picker.kind == "default-harness", "the top row opens the harness picker")
pref_key("escape")
action(chosen, "mode", "search"); flush()
check(chosen.mode == "search", "the search action opens search")
action(chosen, "mode", "projects"); flush()
check(chosen.mode == "projects" and chosen.rows["card:first"] and not panel.save(chosen).view, "returning from search keeps manual projects only")
-- Switching scope drops the old rows at once and shows the loading state.
action(s, "recent", "all")
check(#s.recent == 0 and note(s, "recent:wait") == "Loading chats…", "switching scope shows a loading state")
check(not shows(s, "repo-1"), "the previous scope's chats are not shown while loading")
flush()
check(s.recent_filter == "all", "All is selected")
check(last_snapshot().recent_cwd == nil, "All sends the global snapshot without a folder")
check(uids(s.recent) == "all-1,all-2", "All keeps the unchanged newest-first list")
check(shows(s, "all-1") and not shows(s, "repo-1"), "All replaces the folder rows")
check(kv["recents-filter:v2"] == "all", "the choice is remembered outside the panel state")
-- A reopened panel has no saved state and still keeps All.
local reopened = start(nil)
check(reopened.recent_filter == "all", "reopening the panel keeps All")
flush()
check(last_snapshot().recent_cwd == nil, "the reopened panel requests the global list")
check(uids(reopened.recent) == "all-1,all-2", "the reopened panel lists every folder")
-- Saved panel state still wins over the remembered choice.
local saved_folder = start({recents = "folder"})
check(saved_folder.recent_filter == "folder", "saved panel state restores its own scope")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/repo", "the restored scope decides the request")
-- Values written under the old All default are not read back.
kv["recents-filter:v2"] = nil
kv["recents-filter:v1"] = "all"
local legacy = start({recent_filter = "all"})
check(legacy.recent_filter == "folder", "old automatic All values fall back to This folder")
flush()
-- An empty folder says so instead of showing chats from elsewhere.
local folder = start({recents = "folder"})
check(#folder.recent == 0 and note(folder, "recent:wait") == "Loading chats…", "a restored folder waits for its own list")
flush()
scoped_recent = {}
action(folder, "reload"); flush()
check(note(folder, "recent:none") == "No chats in this folder yet", "an empty folder shows its empty state")
-- A different panel path follows the scope, and the saved state carries it across reload.
scoped_recent = {{uid = "other-1", title = "Other one"}}
action(folder, "open=projects:/tmp/recents/other")
check(#folder.recent == 0 and note(folder, "recent:wait") == "Loading chats…", "a new panel path drops the old folder's rows")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/other", "changing the panel path scopes This folder to it")
check(uids(folder.recent) == "other-1", "changing the panel path refreshes the folder list")
local carried = panel.save(folder)
check(carried.ctx_cwd == "/tmp/recents/other", "the panel saves the path it was retargeted to")
local retargeted = start(carried)
check(retargeted.ctx_cwd == "/tmp/recents/other", "a reloaded panel restores the retargeted path")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/other", "the restored path scopes the snapshot")
check(uids(retargeted.recent) == "other-1", "the restored path lists its own chats")
-- A superseded scope's response never replaces the current scope's rows.
action(retargeted, "recent", "all")          -- request 1: all
local stale = table.remove(pending, 1)
scoped_recent = {{uid = "fresh-1", title = "Fresh one"}}
action(retargeted, "recent", "folder")       -- request 2: folder
local fresh = table.remove(pending, 1)
stale.cb({projects = {}, settings = {}, pinned = {}, recent = {{uid = "stale-1"}}}, nil)
check(#retargeted.recent == 0 and not shows(retargeted, "stale-1"), "a superseded scope's response is ignored")
fresh.cb({projects = {}, settings = {}, pinned = {}, recent = {{uid = "fresh-1"}}}, nil)
check(uids(retargeted.recent) == "fresh-1", "the current scope's response applies")
-- Switching away and back before either answer lands stays loading through later rebuilds.
action(retargeted, "recent", "all")
action(retargeted, "recent", "folder")
action(retargeted, "mode", "projects")
check(note(retargeted, "recent:wait") == "Loading chats…", "switching back before either answer lands stays loading after a rebuild")
flush()
check(uids(retargeted.recent) == "fresh-1", "the folder's own answer then replaces the loading state")
-- A failed snapshot shows an error and never the previous list.
snapshot_error = "library unavailable"
action(retargeted, "reload")
flush()
check(retargeted.error == "library unavailable", "the failure is reported")
check(#retargeted.recent == 0 and not shows(retargeted, "fresh-1"), "a failed reload drops the old rows")
check(note(retargeted, "recent:wait") == "Couldn't load chats", "the recents area reports the failure instead of chats")
snapshot_error = nil
action(retargeted, "refresh"); flush()
check(uids(retargeted.recent) == "fresh-1", "explicit Refresh retries the library and recovers the folder list")
-- Changing scope keeps the page that holds the Recents header and its toggle.
projects = {}
for i = 1, 160 do projects[i] = {id = tostring(i), name = "P" .. i, icon = "folder", folders = {"/tmp/p" .. i}, count = 0} end
action(retargeted, "reload"); flush()
local index = table.find(retargeted.order, "h:recent")
check(index ~= nil, "the Recents header is in the list")
local recents_page = math.floor((index - 1) / 150)
check(recents_page > 0, "the fixture puts Recents on a later page")
retargeted.page = recents_page
action(retargeted, "recent", if retargeted.recent_filter == "folder" then "all" else "folder")
check(retargeted.page == recents_page, "changing scope keeps the Recents page visible")
flush()
check(retargeted.page == recents_page, "the Recents page stays visible after the snapshot lands")
-- The followed terminal's folder retargets the panel in place.
local function follow(s, path) panel.event(s, {ev = "action", id = "main", act = "follow-cwd", value = path}, cx) end
if retargeted.recent_filter ~= "folder" then action(retargeted, "recent", "folder"); flush() end
scoped_recent = {{uid = "cd-1", title = "After cd"}}
retargeted.page = recents_page
retargeted.menu = {ids = {"refresh"}, selected = "refresh"}
retargeted.editor = modules["project-editor"].new({name = "", folders = {}})
follow(retargeted, "/tmp/recents/cd")
check(retargeted.ctx_cwd == "/tmp/recents/cd", "the followed terminal's folder retargets the panel")
check(retargeted.menu ~= nil and retargeted.mode == "projects", "following a folder keeps the open menu and the mode")
check(retargeted.editor ~= nil, "following a folder leaves an open dialog alone")
retargeted.editor = nil
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/cd", "This folder follows the terminal's folder")
check(uids(retargeted.recent) == "cd-1", "the followed folder's chats replace the old ones")
check(retargeted.page == recents_page, "following a folder keeps the Recents page")
local count = #calls
follow(retargeted, "/tmp/recents/cd")
follow(retargeted, "")
check(#calls == count and retargeted.ctx_cwd == "/tmp/recents/cd", "the same or an unknown folder changes nothing")
-- A selected chat from the old folder and its row menu leave with it; the page stays.
check(retargeted.rows["recent:cd-1"] ~= nil, "the fixture shows the followed folder's chat")
retargeted.sel = "recent:cd-1"
retargeted.menu = {target = "recent:cd-1", ids = {"resume"}, selected = "resume"}
scoped_recent = {{uid = "cd-2", title = "Next folder"}}
follow(retargeted, "/tmp/recents/cd2")
check(retargeted.menu == nil and retargeted.sel == nil, "the old folder's selected chat and its row menu are dropped")
flush()
check(retargeted.page == recents_page and uids(retargeted.recent) == "cd-2", "a selected chat from the old folder does not move the page")
action(retargeted, "recent", "all"); flush()
count = #calls
follow(retargeted, "/tmp/recents/elsewhere")
check(retargeted.ctx_cwd == "/tmp/recents/elsewhere" and #calls == count, "with All the folder only relabels the panel")
check(panel.save(retargeted).ctx_cwd == "/tmp/recents/elsewhere", "a followed folder survives reload")
-- Search's folder scopes follow too, from their first page.
action(retargeted, "open=search:"); flush()
action(retargeted, "scope", "workspace"); flush()
retargeted.offset = 40
follow(retargeted, "/tmp/recents/search"); flush()
check(retargeted.offset == 0 and calls[#calls].cwd == "/tmp/recents/search", "Worktree search follows the terminal's folder")
-- Refresh asks the window for the followed folder again.
table.clear(opened)
action(retargeted, "refresh"); flush()
check(table.find(opened, "tern-projects://follow?") ~= nil, "Refresh asks the window for the followed folder")
-- A custom OMP wrapper selected as the default resumes OMP chats through the wrapper.
snapshot_settings = {default_harness = "custom:omp-astra", custom_commands = {{id = "omp-astra", name = "omp-astra", command = "omp-astra --profile work"}}}
global_recent = {{uid = "omp-1", title = "OMP chat", agent = "omp", cwd = "/tmp/recents/repo", resume = {kind = "tab", command = "omp --resume '/tmp/omp.jsonl'"}}}
scoped_recent = global_recent
local omp_panel = start(nil); flush()
omp_panel.sel = "recent:omp-1"
table.clear(launched)
action(omp_panel, "resume"); flush()
check(#launched == 1 and launched[1].command == "omp-astra --profile work --resume '/tmp/omp.jsonl'" and launched[1].resuming, "custom OMP default resumes through its wrapper")
snapshot_settings = {default_harness = "omp", custom_commands = {}}
action(omp_panel, "reload"); flush()
omp_panel.sel = "recent:omp-1"
action(omp_panel, "resume"); flush()
check(launched[#launched].command == "omp --resume '/tmp/omp.jsonl'", "built-in OMP default keeps the plain resume command")
-- Read state is a chat action, not a side effect of selection or refreshing.
table.insert(global_recent, {uid = "omp-2", title = "Second OMP chat", agent = "omp", cwd = "/tmp/recents/repo", resume = {kind = "tab", command = "omp --resume '/tmp/other.jsonl'"}})
action(omp_panel, "reload"); flush()
omp_panel.sel = "recent:omp-1"
global_recent[2].unread = true
action(omp_panel, "reload"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == true, "refresh does not acknowledge an unread chat")
table.clear(launched)
action(omp_panel, "resume", "recent:omp-2"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == false, "opening an unread chat acknowledges it")
check(#launched == 1 and launched[1].command == "omp --resume '/tmp/other.jsonl'" and launched[1].placement == "tab", "acknowledging keeps Resume intact")
-- Open chats reuse the window's existing unseen-result ledger.
panel.event(omp_panel, {ev = "action", act = "live-agents", value = {agents = {{pane = 9, title = "Open chat", state = "idle", cwd = "/tmp/recents/repo"}}}}, cx)
action(omp_panel, "mode", "projects")
table.clear(opened)
action(omp_panel, "mark-unread", "live:9")
check(opened[1] == "tern-projects://unread?pane=9", "Mark as unread on an open chat routes to the window's unread ledger")
-- Two windows attached to this host publish different lists; the panel keeps to one.
local function publish(window, here, ...)
    local agents = {}
    for _, pane in {...} do table.insert(agents, {pane = pane, title = "Chat " .. pane, state = "idle", cwd = "/tmp/a b"}) end
    panel.event(omp_panel, {ev = "action", act = "live-agents", value = {agents = agents, window = window, here = here}}, cx)
    return #omp_panel.live
end
omp_panel.live_owner = nil
check(publish("remote", false, 1, 2, 3) == 3, "a remote window's list shows while no other window publishes")
check(publish("local", true, 4) == 1, "this machine's window takes the list over at once")
check(publish("remote", false, 1, 2, 3) == 1, "a remote window does not replace it")
check(publish("local", true, 4, 5) == 2, "the owning window's updates apply")
table.clear(opened)
action(omp_panel, "focus-live", "4")
check(opened[1] == "tern-projects://focus?pane=4&window=local&cwd=%2Ftmp%2Fa%20b&title=Chat%204", "a click names the listing window, folder and title")
omp_panel.live_owner.at -= 15
check(publish("remote", false, 1, 2, 3) == 3, "a remote window takes over once this machine's window is gone")
omp_panel.live[1].offset = -6
table.clear(opened)
action(omp_panel, "focus-live", "1")
check(string.find(opened[1], "&offset=-6", 1, true) ~= nil, "a click passes the row's offset from the panel")
-- The harness picker is searchable from the keyboard.
action(retargeted, "default-picker"); flush()
check(retargeted.picker and retargeted.picker.kind == "default-harness", "default-picker opens the harness picker")
check(retargeted.picker.query ~= nil, "the harness picker has a search field")
local view = modules.picker.view(retargeted.picker)
check(view.props.query ~= nil and view.props.placeholder == "Search harnesses", "the picker view renders the search field")
panel.key(retargeted, {name = "c", text = "c"}, cx)
panel.key(retargeted, {name = "l", text = "l"}, cx)
local picked = modules.picker.selected_item(retargeted.picker)
check(picked and picked.id == "claude", "typing fuzzy-filters harnesses and selects the best match")
panel.key(retargeted, {name = "escape"}, cx)
-- The default view does not depend on the extra activity lists.
local session = {uid = "omp:main", agent = "omp", title = "Design review", cwd = "/code/app", updated_ms = 5000,
    resume = {kind = "tab", command = "omp --resume /chats/a.jsonl", argv = {"omp", "--resume", "/chats/a.jsonl"}}}
projects = {
    {id = "1", created_ms = 1001, name = "App", folders = {"/code/app"}, count = 1, sessions = {session}},
    {id = "2", created_ms = 1002, name = "UI", folders = {"/code/ui", "ssh://devbox/work"}, count = 0, sessions = {}},
}
kv["collapsed-sections:v1"] = {["h:projects"] = true}
local tick, timer = nil, tern.timer
tern.timer = function(ms, callback)
    if ms == 1000 then tick = callback end
    return timer(ms, callback)
end
local plain = panel.init(cx, {"projects", "/code", ""}); flush()
tern.timer = timer
local pk, sk = "project:1", "project:1:omp:main"
local function list_item(key)
    for _, list in panel.view(plain, cx).main.children do
        if list.props.key == "rows" then
            for _, item in list.children do
                if item.props.key == key then return item end
            end
        end
    end
    error("missing row: " .. key)
end
local function project_count(key)
    for _, child in list_item(key).children[1].children do
        if child.props.class == "tp-count" then return child.props.text end
    end
end
check(plain.order[1] == pk and project_count(pk) == nil, "a reopened project does not report zero before the window sends its open panes")
action(plain, "activate", pk)
check(not note(plain, pk .. ":empty"), "a pending window snapshot is not an empty workspace")
action(plain, "live-agents", {agents = {}})
check(project_count(pk) == "0", "a confirmed empty list shows zero, not a history total")
check(not plain.rows[sk] and note(plain, pk .. ":empty") == "No open chats", "expanding a project alone never floods it with history")
action(plain, "history", pk); flush()
check(plain.rows[sk] and not plain.rows["project:2:history"], "only the clicked project's history expands")
do
    local function click_pin(key)
        for _, child in list_item(key).children[1].children do
            if child.props.key == "pin" then
                local act, value = string.match(child.props.actions.click, "^([^=]+)=(.*)$")
                action(plain, act, value)
                return child.props.attrs["aria-pressed"]
            end
        end
        error("missing project pin: " .. key)
    end
    local ui, lib = "project:2", "project:3"
    table.insert(projects, {id = "3", created_ms = 1003, name = "Lib", folders = {"/code/lib"}, sessions = {}})
    action(plain, "reload"); flush()
    local other = panel.init(cx, {"projects", "/code", "passive"}); flush()
    check(click_pin(lib) == "false" and plain.order[1] == lib and plain.order[2] == pk, "pin moves the clicked project above more active projects")
    click_pin(ui)
    check(plain.order[1] == ui and plain.order[2] == lib and plain.order[3] == pk, "the most recent pin comes first without replacing earlier pins")
    check(plain.order[4] == pk .. ":history" and plain.order[5] == sk, "project history moves with its parent")
    action(other, "sidebar-sync")
    check(other.order[1] == ui and other.order[2] == lib, "switching tabs picks up the current pin order before refresh")
    flush()
    check(click_pin(lib) == "true" and plain.order[1] == ui and plain.order[2] == pk, "unpinning restores library order below remaining pins")
    click_pin(lib)
    local restored = panel.init(cx, {"projects", "/code"}); flush()
    check(restored.order[1] == lib and restored.order[2] == ui, "re-pinning takes first place and survives reopening")
    click_pin(lib); click_pin(ui)
    check(plain.order[1] == pk and plain.sel == pk and plain.rows[sk], "clearing pins keeps selection and history intact")
    table.remove(projects)
    action(plain, "reload"); flush()
end
panel.event(plain, {ev = "select", id = "main.rows", item = sk}, cx)
action(plain, "reload"); flush()
check(not panel.view(plain, cx).dock, "ordinary selection and reload never open chat details")
table.clear(launched)
action(plain, "actions", sk)
check(table.concat(plain.menu.ids, ",") == "pin,rename,-,copy-chat-id", "the session menu offers only pin, rename and copy ID")
local function menu_choice(id)
    panel.event(plain, {ev = "action", id = "layer.menu.list." .. id, act = "menu", value = id}, cx)
end
panel.key(plain, {name = "end"}, cx)
panel.key(plain, {name = "up"}, cx)
check(plain.menu.selected == "rename", "keyboard navigation skips the divider above Copy Session ID")
panel.key(plain, {name = "enter"}, cx)
panel.event(plain, {ev = "edit", id = "layer.confirm:rename.body.title", from = 0, to = 13, cursor = 4, text = "订单校验"}, cx)
panel.key(plain, {name = "enter"}, cx)
check(calls[#calls].op == "chat-rename" and calls[#calls].uid == session.uid and calls[#calls].title == "订单校验", "native UTF-16 edit saves a local title for the clicked chat")
flush()
action(plain, "inspect", sk)
check(panel.view(plain, cx).dock and #launched == 0, "clicking history opens details without resuming")
action(plain, "dock-close")
check(not panel.view(plain, cx).dock, "inspector close clears details without clearing selection")
action(plain, "inspect", sk)
panel.key(plain, {name = "escape"}, cx)
check(not panel.view(plain, cx).dock, "Escape closes history details")
action(plain, "inspect", sk)
local function show_pane(state, focused)
    action(plain, "live-agents", {agents = {{pane = 12, state = state, focused = focused, cwd = "/code", title = "Different", omp_session_file = "/chats/a.jsonl"}}})
    return list_item(sk).props
end
local history = list_item(sk).props
check(history.tone == "muted" and history.value ~= nil, "history has a neutral icon and a timestamp")
local running = show_pane("working", true)
check(not panel.view(plain, cx).dock, "an open session supersedes history details")
check(running.tone == "success" and running.role == "tern-projects.child-current" and not running.value and running.title:find("Working"), "a focused running chat keeps its green icon and row highlight, not a status column")
local current = show_pane("idle", true)
check(current.tone == "accent" and current.role == running.role and not current.value and current.title:find("Current"), "finishing work changes the icon without clearing the highlight")
local background = show_pane("idle", false)
check(background.tone == current.tone and background.role == "tern-projects.child" and not background.value and background.title:find("Open"), "unfocused open chats keep the open icon but lose the highlight")
local waiting = show_pane("waiting_input", false)
check(waiting.tone == "warning" and waiting.title:find("Needs you"), "input requests are distinct from open and running chats")
table.clear(opened)
action(plain, "inspect", sk)
action(plain, "resume", sk)
panel.event(plain, {ev = "activate", id = "main.rows", item = sk}, cx)
check(#opened == 3 and opened[1] == "tern-projects://focus?pane=12" and opened[2] == opened[1] and opened[3] == opened[1] and #launched == 0, "click, Resume and activation all focus the original pane")
check(not panel.view(plain, cx).dock, "focusing a pane does not open details")
check(note(plain, pk .. ":history") == "No closed chats", "a live pane leaves no duplicate in history")
do
    local app = projects[1]
    local closed = {}
    for i = 1, 26 do table.insert(closed, {uid = "closed" .. i, title = "Older " .. i, cwd = "/code/app"}) end
    table.insert(closed, session)
    app.sessions, app.count = closed, #closed
    action(plain, "reload"); flush()
    check(plain.rows[sk] and note(plain, pk .. ":history") == "History · 26" and plain.rows[pk .. ":closed25"]
        and not plain.rows[pk .. ":closed26"], "a live match beyond page one stays open and out of the closed count")
    action(plain, "activate", pk .. ":more")
    check(plain.rows[pk .. ":closed26"] and not plain.rows[pk .. ":more"], "the last closed chat appears on Show more")
    app.sessions, app.count = {session}, 1
end
action(plain, "history", pk)
check(plain.rows[sk] and not plain.rows[pk .. ":history"], "hiding history keeps open panes visible")
action(plain, "live-agents", {agents = {}})
check(not plain.rows[sk] and project_count(pk) == "0", "closing the last pane clears the open count")
-- The project already has a complete snapshot. The next agent starts before
-- there's a transcript; its first message can race a scan already in progress.
do
    local run, scans = modules.workspace.scan, {}
    modules.workspace.scan = function(cb)
        table.insert(scans, cb)
    end
    local function publish_new(state, file)
        action(plain, "live-agents", {agents = {
            {pane = 12, cwd = "/code/app", title = "omp", omp_session_file = "/chats/a.jsonl"},
            {pane = 15, cwd = "/code/app", title = "omp", command = "omp", focused = true,
                state = state, omp_session_file = file, new_project = "1"},
        }})
    end
    local fresh = pk .. ":live:15"
    publish_new("idle"); tick()
    check(plain.rows[sk] and project_count(pk) == "2" and not note(plain, pk .. ":empty"), "the new agent counts before it has a transcript, alongside an already indexed chat")
    check(list_item(fresh).props.role == "tern-projects.child-current" and project_count("project:2") == "0", "only the clicked project shows the new current pane")
    table.clear(opened)
    action(plain, "focus-live", "15")
    check(opened[1] == "tern-projects://focus?pane=15" and #launched == 0, "an unindexed chat focuses its own pane instead of launching again")
    action(plain, "history", pk)
    check(project_count(pk) == "2" and note(plain, pk .. ":history") == "No closed chats", "history counts a pending chat once and never treats it as closed")
    action(plain, "history", pk)
    publish_new("working"); tick()
    check(#scans == 1 and list_item(fresh).props.tone == "success", "the first turn automatically starts indexing and shows activity")
    local file = [[\\?\D:\History\b.jsonl]]
    publish_new("working", file); tick()
    check(#scans == 1, "the late file announcement does not overlap an in-flight scan")
    scans[1]({}); flush(); tick()
    check(#scans == 2 and plain.rows[fresh], "a late file is picked up after the older scan misses it")
    local indexed = {uid = "omp:new", title = "First message", agent = "omp", cwd = "/code/app",
        resume = {argv = {"omp", "--resume", "d:/history/b.jsonl"}}}
    projects[1].sessions, projects[1].count = {indexed, session}, 2
    scans[2]({}); flush()
    publish_new("working", file); tick()
    check(not plain.rows[fresh] and list_item(pk .. ":omp:new").props.label == "First message" and project_count(pk) == "2", "the indexed title replaces the live row without a duplicate or manual refresh")
    publish_new("idle", file); tick()
    check(#scans == 2, "heartbeats and state changes of a matched session do not reindex")
    publish_new("exited", file)
    check(project_count(pk) == "1" and not plain.rows[fresh], "an exited pane cannot leave a pending chat")
    action(plain, "live-agents", {agents = {}})
    check(project_count(pk) == "0", "closing the agents removes both open rows")
    projects[1].sessions, projects[1].count = {session}, 1
    modules.workspace.scan = run
end
-- No Projects launch claim: a shell command and a native Tern agent both
-- appear from the window's live list, including before the first message.
do
    local saved = projects
    projects = {
        {id = "1", name = "App", folders = {[[D:\Work\App]]}, sessions = {session}, count = 1},
        {id = "2", name = "UI", folders = {"d:/work/app/UI"}, sessions = {}, count = 0},
    }
    action(plain, "reload"); flush()
    local shell = {pane = 61, command = "omp", cwd = [[\\?\D:\WORK\app\ui\src]], title = "omp", state = "idle"}
    local native = {pane = 62, cwd = "d:/Work/App/", title = "omp", state = "idle"}
    local function publish(...)
        action(plain, "live-agents", {agents = {...}})
        flush()
    end
    local ui = "project:2"
    local shell_key = ui .. ":live:61"
    publish(shell, native,
        {pane = 63, cwd = "D:/Work/Application", title = "Sibling"},
        {pane = 64, cwd = "D:/Work/App", title = "Remote", other_host = true},
        {pane = 65, cwd = "D:/Work/App", title = "Ended", exited = true},
        {pane = 66, cwd = "/work/ui", title = "Not an SSH pane"})
    check(project_count(pk) == "1" and plain.rows[pk .. ":live:62"], "a native agent opened outside Projects appears under its local folder only")
    check(project_count(ui) == "1" and list_item(shell_key).props.label == "omp", "a manual omp in a subfolder appears under the most specific project before its first message")
    table.clear(opened)
    action(plain, "activate", shell_key)
    check(opened[1] == "tern-projects://focus?pane=61", "activation focuses the terminal running omp")
    action(plain, "refresh"); flush()
    check(table.find(opened, "tern-projects://live?") and plain.rows[shell_key], "Refresh asks the owning window for current shells and keeps an empty chat visible")
    local same = table.clone(shell)
    same.pane = 67
    publish(shell, same)
    check(project_count(ui) == "2" and project_count(pk) == "0", "two newly opened same-title terminals are distinct live panes")
    shell.omp_session_file, shell.state = [[D:\history\external.jsonl]], "working"
    same.omp_session_file = "d:/history/EXTERNAL.jsonl"
    shell.focused = true
    publish(same, shell)
    check(project_count(ui) == "1" and plain.rows[shell_key], "two reports of one session file count once and prefer the focused pane")
    local indexed = {uid = "omp:external", title = "Saved from terminal", agent = "omp", cwd = "D:/Work/App/UI/src",
        resume = {argv = {"omp", "--resume", "d:/history/external.jsonl"}}}
    projects[2].sessions, projects[2].count = {indexed}, 1
    tick(); flush()
    check(not plain.rows[shell_key] and list_item(ui .. ":omp:external").props.label == indexed.title and project_count(ui) == "1", "an external transcript automatically replaces its temporary row")
    shell.cwd = "D:/Work/App"
    publish(shell)
    check(project_count(ui) == "1" and project_count(pk) == "0", "an indexed project wins over the pane's current directory")
    publish()
    check(project_count(ui) == "0" and not plain.rows[ui .. ":omp:external"], "returning to a shell prompt removes the open row")
    projects = saved
    action(plain, "reload"); flush()
end
for i = 2, 210 do
    table.insert(projects[1].sessions, {uid = "id" .. i, title = "Order " .. i, agent = "omp", cwd = "/code/app"})
end
projects[1].count = 210
action(plain, "live-agents", {agents = {{pane = 33, title = "Order 210", cwd = "/code/app", command = "omp"}}})
flush()
check(plain.rows["project:1:id210"] and not plain.rows[sk] and project_count(pk) == "1", "an old open chat counts even outside the first history page")
action(plain, "activate", pk)
check(not plain.rows["project:1:id210"] and project_count(pk) == "1", "a folded project still counts open chats")
action(plain, "history", pk); flush()
check(project_count(pk) == "210" and project_count("project:2") == "0", "history shows the full count, not just its first page or another project's chats")
check(note(plain, pk .. ":history") == "History · 209" and plain.rows[sk] and not plain.rows["project:1:id26"], "history pages exclude open chats before counting")
for i = 1, 8 do action(plain, "activate", pk .. ":more") end
check(plain.rows["project:1:id209"] and not plain.rows[pk .. ":more"], "all 209 unopened chats can be reached")
action(plain, "history", pk)
check(project_count(pk) == "1", "hiding paged history restores only the open count")
action(plain, "actions", pk)
check(table.concat(plain.menu.ids, ",") == "show-folder,copy-relative-path,copy-absolute-path,-,remove-project…", "folder actions are grouped above removal")
menu_choice("show-folder")
check(calls[#calls].op == "show-folder" and calls[#calls].path == "/code/app", "show in folder targets the selected project root")
flush()
action(plain, "actions", pk)
menu_choice("copy-relative-path")
check(clipboard == "app" and not plain.menu, "the relative path starts at the tab's working folder")
action(plain, "copy-absolute-path", "project:2")
check(clipboard == "/code/ui", "the native action copies the clicked folder, not the selected row or SSH source")
action(plain, "follow-cwd", "/code/ui/src")
action(plain, "copy-relative-path", pk)
check(clipboard == "../../app", "relative copies follow the tab to a sibling project's subdirectory")
action(plain, "follow-cwd", [[D:\Work]])
action(plain, "copy-relative-path", pk)
check(clipboard == "../../app" and toast_kind == "error", "incompatible roots report an error without overwriting the clipboard")
action(plain, "follow-cwd", "/code"); flush()
local rel = modules.fmt.relative_path
check(rel([[D:\Work\前端 项目]], [[\\?\d:\work\Server\]]) == [[..\前端 项目]], "Windows copy retains the project's spelling")
check(rel([[C:\Work\App]], "c:/work/app/") == ".", "the current folder copies as a dot")
check(rel([[D:\Work]], [[D:\Work\App\src]]) == [[..\..]], "an ancestor path has no trailing separator")
check(rel([[C:\Work]], [[D:\Work]]) == nil and rel("/project", "") == nil, "different drives and missing working directories are not relative")
check(rel([[\\server\share\Code]], [[\\?\UNC\Server\Share\Lib]]) == [[..\Code]], "UNC roots are compared case-insensitively")
check(rel([[\\server\other\Code]], [[\\server\share\Lib]]) == nil, "UNC shares cannot be traversed with parent segments")
check(rel("/repo/App", "/repo/app") == "../App" and rel("/repo/app", "/") == "repo/app", "POSIX paths preserve case and support root")
action(plain, "remove-project…", "project:2")
action(plain, "confirm", "cancel")
check(not plain.confirm and #projects == 2, "cancelling removal keeps the project")
action(plain, "panel-options")
local project_options = table.concat(plain.menu.ids, ",")
menu_choice("remove-projects")
action(plain, "batch-all")
action(plain, "batch-clear")
check(plain.batch.count == 0, "deselect all does not remove anything")
action(plain, "batch-toggle", "1")
mutation_error = "library is read-only"
action(plain, "batch-apply"); flush()
check(plain.batch.error and plain.batch.count == 1 and #projects == 2, "a failed removal preserves the selection")
mutation_error = nil
action(plain, "batch-apply"); flush()
check(not plain.batch and #projects == 1 and projects[1].id == "2" and not plain.rows[pk], "removal drops only the selected project")
action(plain, "remove-project…", "project:2")
action(plain, "confirm", "remove-confirm"); flush()
check(plain.rows["card:first"] and #projects == 0, "removing the final project never falls back to discovery")
ignored = {{path = "/old/folder"}}
action(plain, "reload"); flush()
check(plain.rows.create and not plain.rows.ignored, "old snapshots still offer only Add folder in an empty library")
action(plain, "panel-options")
check(table.concat(plain.menu.ids, ",") == project_options and not table.find(plain.menu.ids, "ignored"), "legacy folder rules do not change the user's view options")
-- Shared sidebar state: only the active panel writes it; a new or synced panel adopts it.
local shared_panel = start(nil); flush()
local shown = panel.init(cx, {"projects", "/tmp", ""}); flush()
action(shown, "mode", "settings"); panel.save(shown)
action(shown, "mode", "projects"); panel.save(shown)
check(kv["sidebar-state:v1"].mode == "projects", "leaving Settings before the first window sync opens new project tabs on Projects")
local initial_shared = kv["sidebar-state:v1"]
panel.save(shared_panel)
check(kv["sidebar-state:v1"] == initial_shared, "an inactive panel does not write shared sidebar state")
panel.event(shared_panel, {ev = "action", id = "main", act = "sidebar-sync"}, cx)
action(shared_panel, "open=search:"); flush()
modules.textfield.set(shared_panel.query, "needle")
panel.save(shared_panel)
check(kv["sidebar-state:v1"] and kv["sidebar-state:v1"].mode == "search", "the active panel writes the shared mode")
check(kv["sidebar-state:v1"].query == "needle", "the shared state carries the search query")
local adopted = start(nil)
check(adopted.mode == "search" and adopted.query.text == "needle", "a new tab's panel adopts the shared mode and query")
flush()
local changed = table.clone(kv["sidebar-state:v1"])
changed.mode = "projects"; changed.query = ""; changed.view = "discovered"; changed.group_chosen = true
kv["sidebar-state:v1"] = changed
panel.event(adopted, {ev = "action", id = "main", act = "sidebar-sync"}, cx); flush()
check(adopted.mode == "projects" and adopted.rows["card:first"] and adopted.query.text == "" and not panel.save(adopted).view, "sync adopts mode and query but ignores obsolete discovered grouping")
panel.event(adopted, {ev = "action", id = "main", act = "sidebar-inactive"}, cx)
local before = kv["sidebar-state:v1"]
action(adopted, "mode", "search"); panel.save(adopted)
check(kv["sidebar-state:v1"] == before, "an inactive panel stops writing shared sidebar state")
-- Closing a panel (unmount) stops late library replies from rendering into it.
flush()
local closing_panel = start(nil)
local renders_before = renders
panel.unmount(closing_panel, cx)
check(closing_panel.alive == false, "unmount marks the panel dead")
settle()
check(renders == renders_before, "a late library reply after unmount does not render")
print("Recents scope: " .. tostring(assertions) .. " assertions passed (no model or network)")
'''
    names = ("i18n", "textfield", "fmt", "input", "ui", "batch", "project-editor", "picker", "resume", "chat-launch", "sidebar-view", "panel")
    modules = []
    for name in names:
        path = root / ("blocks/panel.luau" if name == "panel" else f"lib/{name}.luau")
        source = path.read_text(encoding="utf-8")
        modules.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    fixture = fixture.replace("__MODULES__", "\n".join(modules))
    with tempfile.TemporaryDirectory(prefix="recents-") as directory:
        file = Path(directory) / "recents.luau"
        file.write_text(fixture, encoding="utf-8")
        return subprocess.run([runtime, str(file)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
