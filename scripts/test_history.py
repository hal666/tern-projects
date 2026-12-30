#!/usr/bin/env python3
"""Exercise file discovery, project projection, search and stale transcript reads."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    lib = Path(__file__).resolve().parents[1] / "lib"
    modules = {p.stem: p.read_text(encoding="utf-8") for p in lib.glob("*.luau")}
    sources = "local sources = {\n" + "".join(
        f'    ["{key}"] = {json.dumps(text, ensure_ascii=False)},\n' for key, text in modules.items()
    ) + "}\n"
    harness = r'''
local files, folders, kv, timers = {}, {}, {}, {}
local function put(path, text)
    files[path] = text
    while path ~= "" do
        local parent, name = path:match("^(.*)/([^/]+)$")
        if not parent then break end
        folders[parent] = folders[parent] or {}
        if table.find(folders[parent], name) then break end
        table.insert(folders[parent], name)
        path = parent
    end
end
local home = "D:/测试 Home"
local app = "D:/work/app"
local omp = home .. "/.omp/agent/sessions/app/"
local session = omp .. "2026-09-10_alpha.jsonl"
local second = omp .. "2026-09-11_beta.jsonl"
local other = omp .. "2026-09-12_gamma.jsonl"
local records = {
    alpha = {type="session",id="alpha",cwd="D:\\Work\\App\\src",timestamp=1700000000000},
    beta = {type="session",id="beta",cwd=app,timestamp=1700000100000},
    gamma = {type="session",id="gamma",cwd=app.."-other",timestamp=1700000200000},
    msg = {type="message",id="m",message={role="user",content="Review folder"},timestamp=1700000001000},
    reply = {type="message",parentId="m",id="r",message={role="assistant",content={{type="text",text=string.rep("中文", 40).."Disk ERROR: [42]"}}},timestamp=1700000002000},
}
put(session, "alpha\nmsg\nreply\n")
put(second, "beta\nmsg\n")
put(other, "gamma\nmsg\n")
put(omp .. "subagents/hidden.jsonl", "alpha\nmsg\n")
put(omp .. ".hidden.jsonl", "alpha\nmsg\n")
put(omp .. "empty.jsonl", "invalid\n")
put(app .. "/.git/HEAD", "ref: refs/heads/main")
put(app .. "/src/main", "")
put(app .. "-other/.git", "gitdir: D:/work/app/.git/worktrees/linked\n")
local clock = 0
local env = {
    plugin = {data = "D:/test-data"},
    fs = {
        read = function(path, max)
            path = path:gsub("\\", "/")
            local text = assert(files[path], "missing "..path)
            assert(#text <= max)
            return text
        end,
        list = function(path) return assert(folders[(path:gsub("\\", "/"))]) end,
        exists = function(path)
            path = path:gsub("Work/App", "work/app")
            return files[path] ~= nil or folders[path] ~= nil
        end,
    },
    json = {decode=function(line) return assert(records[line]) end, array=function(x) return x or {} end, null=false},
    kv = {get=function(k) return kv[k] end, set=function(k,v) kv[k]=v end},
    getenv = function(k) if k == "TERN_PROJECTS_HOME" or k == "USERPROFILE" then return home end end,
    sha256 = function(s) return s end, runtime={os="windows"},
    timer = function(_,fn) table.insert(timers,fn) end,
    log = {error=function(s) error(s,0) end},
}
local loaded = {}
local function load(name)
    name = name:match("([^/]+)$")
    if not loaded[name] then
        local fn = assert(loadstring(assert(sources[name]),"@"..name))
        setfenv(fn, setmetatable({tern=env,require=load,os={time=os.time,date=os.date,clock=function() clock+=0.003; return clock end}}, {__index=getfenv()}))
        loaded[name] = fn()
    end
    return loaded[name]
end
local workspace = load("workspace")
local function drain()
    local n=0
    while #timers>0 do n+=1; assert(n < 1000); table.remove(timers,1)() end
end
local function request(payload)
    local result
    workspace.request(payload,function(v,err) assert(not err, err); result = v end)
    drain()
    return assert(result)
end
local function scan(live)
    local finished = false
    workspace.scan(function(_,err) assert(not err,err); finished=true end, live or {}, live == nil)
    drain(); assert(finished)
end
local function query(q,scope,project,offset)
    return request({op="query", q=q, scope=scope or "all", cwd=app, project_id=project, offset=offset or 0, limit=1,sort="relevance"})
end
local function project()
    return request({op="snapshot",per=-1}).projects[1]
end
local p = request({op="project-save",name="App",folders={app},cwd=app,icon="folder"}).project
scan()
local before=project()
assert(before.count == 2, "subfolders match despite case and separators, siblings and hidden files do not")
assert(query("").total == 3 and query("", "all", p.id).total == 2)
assert(query("", "workspace").total == 2 and query("", "repository").total == 3, "linked worktrees share only repository scope")
local hit = query("disk error: [42]")
assert(hit.total == 1 and hit.sessions[1].uid == "omp:alpha")
assert(utf8.len(hit.sessions[1].snippet) and hit.sessions[1].snippet:find("\1Disk ERROR: [42]\2",1,true), "valid UTF-8 literal hit highlighted")
assert(query("中文").sessions[1].snippet:find("\1中文\2", 1, true), "highlight literal non-ASCII text")
assert(query("Review").sessions[1].uid ~= query("Review", "all",nil,1).sessions[1].uid, "stable pages")
request({op="chat-rename",uid="omp:alpha",title="Query needle"})
request({op="chat-update",uid="omp:alpha",pinned=true})
local pinned = project()
local pins_only = request({op="snapshot",per=0,include_pinned=true})
assert(#pins_only.pinned == 1 and pins_only.pinned[1].title == "Query needle" and #pins_only.projects[1].sessions == 0,
    "the optional pins section works without loading project history")
assert(pinned.sessions[1].title == "Query needle" and pinned.sessions[2].uid == "omp:beta" and query("needle").total == 1)
request({op="chat-rename",uid="omp:gamma",title="Newest"})
local mixed = request({op="query", q="review", scope="all", offset=0, limit=2, sort="relevance"})
assert(mixed.total == 3 and mixed.sessions[1].uid == "omp:beta" and mixed.sessions[2].uid == "omp:gamma",
    "a later title displaces an earlier body match without losing it")
local tail = query("review", "all", nil, 2)
assert(tail.total == 3 and tail.sessions[1].pinned and tail.sessions[1].title == "Query needle"
    and tail.sessions[1].snippet:find("\1Review\2", 1, true), "body paging keeps annotations and highlights")
local newest = request({op="query", q="review", scope="all", offset=0, limit=1, sort="updated"})
assert(newest.total == 3 and newest.sessions[1].uid == "omp:gamma" and newest.sessions[1].snippet)
assert(query("").sessions[1].title == "Newest" and not query("").sessions[1].snippet, "highlights never leak into cached rows")
assert(#query("review", "all", nil, 3).sessions == 0, "page past last hit is empty")
local nested = request({op="project-save",name="Src",folders={app.."/src"},cwd=app,icon="folder"}).project
assert(query("", "all", p.id).total == 1 and query("", "all", nested.id).sessions[1].uid == "omp:alpha",
    "adding a nested root invalidates membership and excludes it from the parent")
request({op="projects-remove",projects={nested}})
assert(project().count == 2, "removing the nested root restores parent membership without a rescan")
assert(request({op="transcript",uid="omp:alpha"}).turns[2].markdown:find("Disk ERROR",1,true))
files[session] = "alpha\nmsg\n"
scan({})
assert(query("disk error").total == 1, "automatic scans reuse inactive cold sessions")
scan({{omp_session_file=session:upper():gsub("/", "\\")}})
assert(query("disk error").total == 0, "automatic scans still refresh active files with a different Windows spelling")
files[session] = "beta\nmsg\n"
env.log.error = function() end
local rejected=false
workspace.request({op="transcript",uid="omp:alpha"},function(v,err) rejected = v==nil and err~=nil end)
drain(); assert(rejected, "a replacement session must not appear under the previous title")
scan()
assert(project().count == 1 and query("needle").total == 0, "refresh removes stale rows and deduplicates session ids")
print("Local history: discovery, membership, scopes, search, preview and refresh passed.")
'''
    with tempfile.TemporaryDirectory(prefix="tern-history-") as temp:
        script = Path(temp) / "history.luau"
        script.write_text(sources + harness, encoding="utf-8")
        return subprocess.run([args.runtime, str(script)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
