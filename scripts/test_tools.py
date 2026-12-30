#!/usr/bin/env python3
"""Exercise local folder browsing, launch plans and resume commands without running a shell."""
import argparse
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile


FIXTURE = r'''
local env, dirs, files, launched = {}, {}, {}, {}
local tern = {runtime = {os = "linux"}, plugin = {data = "/plugin data"}, fs = {}, process = {}}
function tern.getenv(k) return env[k] end
local function key(path)
    return if tern.runtime.os == "windows" then path:gsub("/", "\\"):lower() else path
end
local function dir(path, names) dirs[key(path)] = names or {} end
local function file(path)
    local name = key(path)
    dirs[name], files[name] = nil, "executable"
end
function tern.fs.exists(path) return files[key(path)] ~= nil or dirs[key(path)] ~= nil end
function tern.fs.list(path)
    local names = dirs[key(path)]
    if not names then error("not a directory", 0) end
    return table.clone(names)
end
function tern.fs.read(path, bound)
    local data = files[key(path)]
    if not data or #data > bound then error("cannot read", 0) end
    return data
end
function tern.fs.write(path, value) files[key(path)] = value end
local status = 0
function tern.process.run(argv, opts, cb)
    table.insert(launched, argv)
    cb({status = status, stderr = ""})
end
local modules = {}
local function require(path) return assert(modules[path:sub(3)], path) end
__MODULES__
local folders, tools = modules.folders, modules.tools
local function fails(fn, reason)
    local ok, err = pcall(fn)
    assert(not ok and tostring(err):find(reason, 1, true), tostring(err))
end
local function show(path, success)
    local calls = 0
    folders.show(path, function(data, err)
        calls += 1
        if success then assert(data.ok and err == nil) else assert(data == nil and err ~= nil) end
    end)
    assert(calls == 1)
    return launched[#launched]
end
-- Round-trip generated command lines in the Python caller, never executing them.
local function shell(plan)
    print("shell\t" .. plan.command .. "\t" .. table.concat(plan.argv, "\t"))
end

env.HOME = "/home/test"
dir("/"); dir(env.HOME); dir(tern.plugin.data)
dir("/work", {".cache", "a.txt", "b", "c", "d"})
file("/work/a.txt"); dir("/work/.cache"); dir("/work/b"); dir("/work/c"); dir("/work/d")
assert(folders.resolve("~/x/..") == env.HOME)
assert(folders.resolve("../b", "/work/d") == "/work/b")
assert(folders.resolve("/../../") == "/")
fails(function() folders.resolve("/work/a.txt") end, "No folder")
fails(function() folders.resolve("relative") end, "local folder")
local page = folders.list({path = "/work/", offset = 0, limit = 2})
assert(page.parent == "/" and page.total == 4 and page.entries[1].name == ".cache" and page.entries[2].path == "/work/b")
local rest = folders.list({path = page.path, offset = 2, limit = 2})
assert(rest.entries[1].path == "/work/c" and rest.entries[2].path == "/work/d")
assert(folders.list({path = "/"}).parent == nil)
fails(function() folders.list({path = "/", offset = -1}) end, "Invalid folder page")
fails(function() folders.list({path = "/", limit = 101}) end, "Invalid folder page")

local odd = [[/work/O'Brien & $(echo unsafe); 中文]]
dir(odd)
local projects = {{id = "P", folders = {"/work/b", odd, "/work/c", "/work/c/", "/missing"}}}
local function plan(agent, custom)
    return tools.plan({harness = agent, project_id = "P", custom_command = custom}, projects)
end
local native = plan("terminal")
assert(native.cwd == "/work/b" and native.command == "")
assert(#native.omitted == 2 and native.omitted[1] == odd and native.omitted[2] == "/work/c")
assert(#native.missing == 1 and native.missing[1] == "/missing")
local custom = plan("custom", [[  omp-work --profile 'my profile'  ]])
assert(custom.command == [[omp-work --profile 'my profile']] and #custom.omitted == 2 and #custom.missing == 1)
fails(function() plan("custom", "wrapper\nnext") end, "one line")
fails(function() tools.plan({project_id = "P", primary = "/", harness = "terminal"}, projects) end, "starting folder")
fails(function() tools.plan({project_id = "P", primary = "/missing", harness = "terminal"}, projects) end, "Primary source folder is missing or unreadable")
fails(function() tools.plan({project_id = "P", cwd = "/work", harness = "terminal"}, projects) end, "working directory")

env.PATH = ":relative:/first:/trusted tools:/first"
file("relative/pi"); dir("/first/pi"); file("/trusted tools/omp"); file("/first/claude"); file("/first/codex")
local h = tools.harnesses().harnesses
assert(#h == 4 and h[1].path == "/trusted tools/omp" and h[2].label == "Claude Code" and h[3].multi_root)
assert(not h[4].installed and h[4].reason:find("not found", 1, true))
fails(function() plan("pi") end, "CLI is not installed")
file("/first/pi")
local pi = plan("pi")
assert(#pi.omitted == 2 and #pi.missing == 1)
local claude = plan("claude")
assert(#claude.omitted == 0 and #claude.missing == 1 and claude.missing[1] == "/missing")
assert(claude.argv[2] == "--add-dir" and claude.argv[3] == odd and claude.argv[4] == "/work/c")
shell(claude)
local codex = tools.plan({project_id = "P", primary = odd, harness = "codex"}, projects)
assert(codex.cwd == odd and codex.argv[2] == "--cd" and codex.argv[3] == odd and projects[1].folders[1] == "/work/b")
assert(codex.argv[4] == "--add-dir" and codex.argv[5] == "/work/b" and codex.argv[6] == "--add-dir" and codex.argv[7] == "/work/c")
shell(codex)
local omp = plan("omp")
assert(omp.argv[2] == "--cwd" and omp.argv[4] == "--config" and files[omp.argv[5]] == "autoResume: false\n")
shell(omp)
files[omp.argv[5]] = "other"
fails(function() plan("omp") end, "fresh OMP chat")
assert(files[omp.argv[5]] == "other")

local path = odd .. [[/a\'; echo nope.jsonl]]
for _, agent in {"omp", "pi"} do
    local r = tools.resume(agent, "session", path, "/work")
    assert(r.kind == "tab" and r.cwd == "/work" and r.argv[3] == path)
    assert(r.argv[2] == (if agent == "omp" then "--resume" else "--session"))
    assert(r.command:find([['Brien & $(echo unsafe); 中文]], 1, true))
    shell(r)
    assert(not tools.resume(agent, "session", "/bad\nname.jsonl", "/work"))
    assert(not tools.resume(agent, "session", "-option", "/work"))
end
for _, agent in {"codex", "claude"} do
    local r = tools.resume(agent, "ab-12", path, "/work")
    assert(modules.resume.command(r.command, {auto_acp = true}) == "tern acp " .. agent .. " --resume ab-12")
    for _, id in {"--flag", "../escape", "a;echo", "a & b", "$(x)", "a\n", "a\0b"} do
        assert(not tools.resume(agent, id, path, "/work"))
    end
end
assert(not tools.resume("other", "ok", path, "/work"))
assert(not tools.resume("codex", "abc", path, "ssh://host/dir"))
assert(#launched == 0, "tool discovery and planning must not start processes")
for _, bad in {".", "--wait", "https://site", "//server/share", "/work/a.txt", "/work\n"} do show(bad, false) end
assert(#launched == 0)
local argv = show(odd, true)
assert(#argv == 2 and argv[1] == "xdg-open" and argv[2] == odd)
tern.runtime.os = "macos"
argv = show(odd, true)
assert(argv[1] == "/usr/bin/open" and argv[4] == odd)
status = 2
show(odd, false)

tern.runtime.os = "windows"
env.USERPROFILE, env.SystemRoot = [[C:\Users\小 林]], [[C:\Windows]]
env.PATH = [[relative;C:drive;\\host\share;"C:\Program Files\Agents";D:\bin]]
env.PATHEXT = ".EXE;.CMD;.PS1;.BAT"
dir(env.USERPROFILE); dir([[D:\]], {"项目"}); dir([[D:\项目]])
local work = [[D:\项目\A B]]
dir(work)
assert(folders.resolve("~") == env.USERPROFILE)
assert(folders.resolve([[..\项目\A B]], [[D:\项目]]) == work)
assert(folders.resolve([[\\?\D:\项目\..]]) == [[D:\]])
assert(folders.resolve("/项目", work) == [[D:\项目]])
page = folders.list({path = "d:/"})
assert(page.path == [[D:\]] and not page.parent and page.entries[1].path == [[D:\项目]])
assert(folders.list({path = "D:/项目"}).parent == [[D:\]])
for _, bad in {[[D:]], [[D:项目]], [[\\host\share]], [[\\.\D:\]], [[\\?\UNC\host\share]], [[D:\x:stream]], "ssh://host/dir"} do
    fails(function() folders.resolve(bad, work) end, "local folder")
end
file([[relative\pi.exe]]); file([[\\host\share\pi.exe]]); file([[D:\bin\pi.ps1]])
file([[D:\bin\claude.cmd]]); file([[C:\Program Files\Agents\codex.exe]])
h = tools.harnesses().harnesses
assert(h[2].installed and h[3].path == [[C:\Program Files\Agents\codex.exe]] and not h[4].installed)
local win = tools.plan({harness = "codex", cwd = work}, {})
assert(win.command:find([["D:\项目\A B"]], 1, true))
local selected = tools.plan({harness = "terminal", project_id = "P", primary = "d:/项目/a b/"}, {{id = "P", folders = {work, "D:/项目/A B"}}})
assert(selected.cwd == work and #selected.omitted == 0 and #selected.missing == 0)
local session = [[C:\Users\小 林\O'Brien.jsonl]]
local r = tools.resume("omp", "abc", session, work)
assert(r.argv[3] == session and r.command == [[omp --resume "C:\Users\小 林\O'Brien.jsonl"]])
for _, bad in {"$(echo bad)", "%VAR%", "!DELAYED!", "a&b", "a^b", "`n", 'a"b', 'a”b', 'a\rb'} do
    local unsafe = work .. "\\" .. bad
    assert(not tools.resume("pi", "abc", unsafe .. ".jsonl", work))
end
local unsafe = [[D:\项目\$(echo nope) & %TEMP%]]
dir(unsafe)
fails(function() tools.plan({harness = "codex", cwd = unsafe}, {}) end, "safely")
status = 1
argv = show(unsafe, true)
assert(#argv == 2 and argv[1] == [[C:\Windows\explorer.exe]] and argv[2] == unsafe)

-- An unavailable native dialog falls back; an explicit cancellation must not.
local output = unsafe
tern.process.run = function(args, opts, cb)
    assert(args[1] == [[C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe]])
    assert(opts.env.TERN_PROJECTS_START == unsafe and not table.concat(args):find(unsafe, 1, true))
    cb({status = status, stdout = output})
end
local function pick()
    local answer
    folders.pick(unsafe, function(data, err)
        assert(not answer)
        answer = data or {error = err}
    end)
    return assert(answer)
end
status = 0
assert(pick().path == unsafe)
output = ""
assert(next(pick()) == nil)
output = [[\\server\share]]
assert(pick().error:find("local folder", 1, true))
status = 1
assert(pick().unavailable)
tern.process.run = function() error("unavailable") end
assert(pick().unavailable)
'''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if not runtime:
        parser.error(f"Luau runtime not found: {args.runtime}")
    lib = Path(__file__).resolve().parent.parent / "lib"
    modules = []
    for name in ("i18n", "fmt", "folders", "tools", "resume"):
        source = (lib / f"{name}.luau").read_text(encoding="utf-8")
        modules.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    with tempfile.TemporaryDirectory(prefix="tern-tools-") as directory:
        script = Path(directory) / "tools.luau"
        script.write_text(FIXTURE.replace("__MODULES__", "\n".join(modules)), encoding="utf-8")
        result = subprocess.run([runtime, str(script)], stdout=subprocess.PIPE, encoding="utf-8", check=False)
    if result.returncode:
        return result.returncode
    for line in result.stdout.splitlines():
        _, command, *argv = line.split("\t")
        assert shlex.split(command) == argv, command
    print("Local folders, launch planning and resume: passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
