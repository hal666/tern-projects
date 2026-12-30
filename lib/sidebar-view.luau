--!strict
-- Pure view helpers for live chats and session matching.
local fmt = require("./fmt")
local i18n = require("./i18n")
local v = {}

-- ── Live agents ──────────────────────────────────────────────────────────────

local HARNESS_MAP: {[string]: string} = {
	omp = "omp", claude = "claude", codex = "codex", pi = "pi", opencode = "opencode",
	["cursor-agent"] = "cursor", cursor = "cursor", agent = "cursor", agy = "agy", ["agy.exe"] = "agy",
}
local function agent_id(row: any): string?
	local cmd = string.lower(tostring(row.command or ""))
	local base = string.match(cmd, "([^/\\]+)$") or cmd
	local id = HARNESS_MAP[base]
	if not id and (string.find(cmd, "^agy ") or string.find(cmd, "[/\\]agy ") or string.find(cmd, "^agy%.exe ") or string.find(cmd, "[/\\]agy%.exe ")) then id = "agy" end
	if id == nil then
		for _, key in { "claude", "codex", "omp", "opencode", "cursor" } do
			if string.find(cmd, key, 1, true) then id = key; break end
		end
	end
	return id
end

function v.row_agent(row: any): string
	local id = agent_id(row)
	return if id then fmt.agent_icon(id) else "terminal"
end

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
	if chat.agent == "omp" and argv and argv[2] == "--resume" and type(argv[3]) == "string" and next(index.files) then
		local exact = index.files[fmt.path_key(argv[3])]
		if exact then return exact end
	end
	if not next(index.titles) then return nil end
	local key = title_key(chat)
	local row = key and index.titles[key]
	if not row then return nil end
	local agent = agent_id(row)
	return if not agent or agent == chat.agent then row else nil
end

function v.status_label(row: any): (string, string)
	if row.state == "working" then return i18n.t("state.working", "Working"), "success" end
	if row.state == "waiting_input" then return i18n.t("state.waiting_input", "Needs you"), "warning" end
	if row.state == "unread" then return i18n.t("state.unread", "Unread"), "accent" end
	if row.state == "failed" then return i18n.t("state.failed", "Failed"), "error" end
	if row.state == "done" then return i18n.t("state.done", "Done"), "accent" end
	if row.focused then return i18n.t("state.current_title", "Current"), "accent" end
	return i18n.t("state.open", "Open"), "accent"
end

return v
