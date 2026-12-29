--!strict
-- Pure view helpers for live chats and session matching.
local fmt = require("./fmt")
local i18n = require("./i18n")
local v = {}

-- ── Live agents ──────────────────────────────────────────────────────────────

-- Harness identity and a colorful icon/tone for an open chat row. Falls back to a
-- stable palette color keyed by the pane when the command is not a known harness.
local HARNESS_MAP: {[string]: string} = {
	omp = "omp", claude = "claude", codex = "codex", pi = "pi", opencode = "opencode",
	["cursor-agent"] = "cursor", cursor = "cursor", agent = "cursor", agy = "agy", ["agy.exe"] = "agy",
}
local HARNESS_TONES = { "accent", "warning", "success", "info", "user" }
function v.row_agent(row: any): (string?, string, string)
	local cmd = string.lower(tostring(row.command or ""))
	local base = string.match(cmd, "([^/\\]+)$") or cmd
	local id = HARNESS_MAP[base]
	if not id and (string.find(cmd, "^agy ") or string.find(cmd, "[/\\]agy ") or string.find(cmd, "^agy%.exe ") or string.find(cmd, "[/\\]agy%.exe ")) then id = "agy" end
	if id == nil then
		for _, key in { "claude", "codex", "omp", "opencode", "cursor" } do
			if string.find(cmd, key, 1, true) then id = key; break end
		end
	end
	-- Vary the color per open chat (stable across refreshes) so the section stays lively
	-- even when several panes run the same harness.
	local seed = tostring(row.pane or "") .. tostring(row.title or "") .. tostring(row.cwd or "")
	local hash = 0
	for i = 1, #seed do hash = (hash * 31 + string.byte(seed, i)) % 1000003 end
	local tone = HARNESS_TONES[(hash % #HARNESS_TONES) + 1]
	if id then return id, fmt.agent_icon(id), tone end
	return nil, "terminal", tone
end

local LIVE_ICON: {[string]: string} = { working = "activity", waiting_input = "clock", done = "check", failed = "x-circle", idle = "pause", unread = "eye" }
local LIVE_TONE: {[string]: string} = { working = "accent", waiting_input = "warning", done = "success", failed = "error", idle = "muted", unread = "accent" }

function v.live_active(row: any): boolean
	return row.state == "working" or row.state == "waiting_input"
end

-- Tern reports the actual OMP session file, even when the pane title is just
-- "omp". Titles and model names are not identities; never override a file mismatch.
local function title_key(row: any): string?
	local original = if type(row.original_title) == "string" then row.original_title else row.title
	if type(row.cwd) ~= "string" or row.cwd == "" or type(original) ~= "string" then return nil end
	local title = original:lower():gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
	if title == "" then return nil end
	return fmt.path_key(row.cwd) .. "\0" .. title
end

function v.index_live(rows: {any}): any
	local index = {files = {} :: {[string]: any}, titles = {} :: {[string]: any}, local_panes = {} :: {[any]: boolean}}
	for _, row in rows do
		if row.exited or row.other_host or row.state == "exited" then continue end
		local path = row.omp_session_file
		if type(path) == "string" and path ~= "" then
			local key = fmt.path_key(path)
			local previous = index.files[key]
			if previous then
				if not row.focused then continue end
				index.local_panes[previous] = nil
			end
			index.files[key] = row
		else
			local key = title_key(row)
			if key then index.titles[key] = if index.titles[key] == nil then row else false end
		end
		index.local_panes[row] = true
	end
	return index
end

function v.open_pane(index: any, chat: any): any?
	if not index or (type(chat.host) == "string" and chat.host ~= "") then return nil end
	local argv = chat.resume and chat.resume.argv
	if chat.agent == "omp" and argv and argv[2] == "--resume" and type(argv[3]) == "string" then
		local exact = index.files[fmt.path_key(argv[3])]
		if exact then return exact end
	end
	if not next(index.titles) then return nil end
	local key = title_key(chat)
	local row = key and index.titles[key]
	if not row then return nil end
	local agent = v.row_agent(row)
	return if not agent or agent == chat.agent then row else nil
end

function v.status_label(row: any): (string, string)
	if row.state == "working" then return i18n.t("state.working", "Working"), "success" end
	if row.state == "waiting_input" then return i18n.t("state.waiting_input", "Needs you"), "warning" end
	if row.focused then return i18n.t("state.current_title", "Current"), "accent" end
	return i18n.t("state.open", "Open"), "accent"
end

-- Elapsed time as 12s, 3m, 1h.
function v.elapsed(seconds: number): string
	if seconds < 60 then return i18n.t("time.elapsed_sec", "{n}s", { n = math.max(0, math.floor(seconds)) }) end
	if seconds < 3600 then return i18n.t("time.elapsed_min", "{n}m", { n = math.floor(seconds / 60) }) end
	return i18n.t("time.elapsed_hour", "{n}h", { n = math.floor(seconds / 3600) })
end

-- {icon, tone, text, active} for a live agent row.
function v.live_state(row: any, now: number?): any
	local at = now or os.time()
	local state = row.state or "idle"
	local icon = LIVE_ICON[state] or "activity"
	local tone = LIVE_TONE[state] or "muted"
	local text
	if state == "working" then
		text = i18n.t("state.working", "Working") .. " " .. v.elapsed(at - (row.since or at))
	elseif state == "waiting_input" then
		text = i18n.t("state.waiting_input", "Needs you") .. " " .. v.elapsed(at - (row.since or at))
	elseif state == "done" then
		text = i18n.t("state.done", "Done")
	elseif state == "failed" then
		text = i18n.t("state.failed", "Failed")
	elseif state == "unread" then
		text = i18n.t("state.unread", "Unread")
	else
		text = i18n.t("state.idle", "Idle")
	end
	return {icon = icon, tone = tone, text = text, active = state == "working" or state == "waiting_input"}
end

return v
