--!strict
-- One in-memory catalog per host. No transcript text is written to plugin data.
local fmt = require("./fmt")
local i18n = require("./i18n")
local tools = require("./tools")
local transcripts = require("./transcripts")
local history = {}

local FILE_LIMIT = 24 * 1024 * 1024
local BODY_BUDGET = 32 * 1024 * 1024
local home = tern.getenv("TERN_PROJECTS_HOME") or tern.getenv("HOME") or tern.getenv("USERPROFILE") or ""
local stores = {
	{agent = "omp", path = ".omp/agent/sessions"},
	{agent = "claude", path = ".claude/projects"},
	{agent = "codex", path = ".codex/sessions"},
	{agent = "pi", path = ".pi/agent/sessions"},
}
local catalog: any = {by_path = {}, by_uid = {}, rows = {}, revision = 0}

type Reply = (any?, string?) -> ()
type Checkpoint = () -> ()

-- Keep filesystem work off the window thread and let panel events run between
-- slices. os.clock advances while parsing even in a headless Tern scenario.
function history.run(work: (Checkpoint) -> any, reply: Reply, current: (() -> boolean)?)
	local deadline = 0
	local function checkpoint()
		if os.clock() >= deadline then coroutine.yield() end
	end
	local worker = coroutine.create(function() return work(checkpoint) end)
	local function step()
		if current and not current() then return end
		deadline = os.clock() + 0.012
		local ok, result = coroutine.resume(worker)
		if not ok then
			tern.log.error("Projects: " .. tostring(result))
			reply(nil, tostring(result))
		elseif coroutine.status(worker) == "dead" then reply(result, nil)
		else tern.timer(1, step) end
	end
	step()
end

local function walk(agent: string, dir: string, depth: number, visit: (string, string) -> (), checkpoint: Checkpoint)
	local ok, entries = pcall(tern.fs.list, dir)
	if not ok then return end
	for i = #entries, 1, -1 do
		local name = entries[i]
		if name:sub(1, 1) == "." then continue end
		local path = dir .. "/" .. name
		if agent == "codex" then
			if name:match("^rollout%-.*%.jsonl$") then visit(agent, path)
			elseif depth < 3 and name:match("^%d+$") then walk(agent, path, depth + 1, visit, checkpoint) end
		elseif depth == 0 then walk(agent, path, 1, visit, checkpoint)
		elseif name:match("%.jsonl$") then visit(agent, path) end
		checkpoint()
	end
end

local function read(path: string): string?
	local ok, text = pcall(tern.fs.read, path, FILE_LIMIT)
	return if ok then text else nil
end

local function load(agent: string, path: string, previous: any?, checkpoint: Checkpoint): any?
	local raw = read(path)
	if not raw then return nil end
	local hash = tern.sha256(raw)
	if previous and previous.hash == hash then return previous end
	local parsed = transcripts.parse(agent, path, raw, false, checkpoint)
	if not parsed then return nil end
	local body = parsed.body
	parsed.body = nil
	parsed.agent = agent
	parsed.uid = agent .. ":" .. parsed.id
	parsed.resume = tools.resume(agent, parsed.id, path, parsed.cwd)
	return {path = path, hash = hash, chat = parsed, body = body}
end

local function newer(a: any, b: any): boolean
	if a.updated_ms ~= b.updated_ms then return a.updated_ms > b.updated_ms end
	return a.uid < b.uid
end

local function scan(live: {any}, force: boolean, checkpoint: Checkpoint): any
	local active = {}
	for _, pane in live do
		if type(pane.omp_session_file) == "string" then active[fmt.path_key(pane.omp_session_file)] = true end
	end
	local has_active = next(active) ~= nil
	local by_path, by_uid, rows = {}, {}, {}
	local budget = BODY_BUDGET
	local function visit(agent: string, path: string)
		local file = catalog.by_path[path]
		-- Tern has no stat call. Check new, open and recently written sessions
		-- automatically; an explicit refresh also revisits cold files.
		if force or not file or file.chat.updated_ms >= catalog.recent_since or (has_active and active[fmt.path_key(path)]) then
			file = load(agent, path, file, checkpoint)
		end
		if not file then return end
		if file.body then
			if #file.body <= budget then budget -= #file.body
			else file = {path = path, hash = file.hash, chat = file.chat} end
		end
		by_path[path] = file
		local uid = file.chat.uid
		if not by_uid[uid] or newer(file.chat, by_uid[uid].chat) then by_uid[uid] = file end
	end
	if home ~= "" then
		for _, store in stores do walk(store.agent, home .. "/" .. store.path, 0, visit, checkpoint) end
	end
	for _, file in by_uid do table.insert(rows, file.chat) end
	table.sort(rows, newer)
	return {rows = rows, by_uid = by_uid, by_path = by_path, revision = catalog.revision + 1,
		recent_since = (os.time() - 600) * 1000}
end

local pending: {Reply}? = nil
function history.scan(reply: Reply, live: {any}, force: boolean?)
	if pending then table.insert(pending, reply); return end
	pending = {reply}
	history.run(function(checkpoint) return scan(live, force == true, checkpoint) end, function(next_catalog, err)
		if next_catalog then catalog = next_catalog end
		local callbacks = pending :: {Reply}
		pending = nil
		for _, done in callbacks do
			local ok, failure = pcall(done, next_catalog ~= nil, err)
			if not ok then tern.log.error("Projects refresh: " .. tostring(failure)) end
		end
	end, nil)
end

function history.current(): any
	return catalog
end

local function reread(file: any, preview: boolean, checkpoint: Checkpoint): any?
	local raw = read(file.path)
	if not raw then return nil end
	local parsed = transcripts.parse(file.chat.agent, file.path, raw, preview, checkpoint)
	return if parsed and parsed.id == file.chat.id then parsed else nil
end

function history.body(file: any, checkpoint: Checkpoint): string
	if file.body then return file.body end
	local parsed = reread(file, false, checkpoint)
	return if parsed then parsed.body else ""
end

function history.preview(uid: string, checkpoint: Checkpoint): any
	local file = catalog.by_uid[uid]
	local parsed = file and reread(file, true, checkpoint)
	if not parsed then error(i18n.t("history.unavailable", "This chat is no longer available. Refresh the list."), 0) end
	return {title = parsed.title, label = fmt.agent_label(file.chat.agent), cwd = parsed.cwd,
		turns = parsed.turns, hidden = parsed.omitted}
end

return history
