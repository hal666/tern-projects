--!strict
-- One host VM owns this key. Each operation reads a detached KV value and
-- publishes the whole change (including the migration marker) in one rename.
local fmt = require("./fmt")
local folders = require("./folders")
local i18n = require("./i18n")
local library = {}

local KEY = "library:v1"
local LEGACY = tern.plugin.data .. "/library.sqlite"
local ICONS: {[string]: boolean} = {folder = true, code = true, terminal = true, puzzle = true, wrench = true, rocket = true}
local HARNESSES: {[string]: boolean} = {omp = true, claude = true, codex = true, pi = true, terminal = true}
local revision = 0

local function invalid_library(): never
	error(i18n.t("library.invalid", "The saved project library is invalid. No changes were made."), 0)
end

local function invalid_change(): never
	error(i18n.t("panel.mutate.change_failed", "Couldn't complete the change"), 0)
end

local function stale_project(): never
	error(i18n.t("library.project_changed", "The project changed or was removed. Refresh and try again."), 0)
end

local function load(): any
	local state = tern.kv.get(KEY)
	if state == nil then
		return {
			projects = tern.json.array(), chats = {},
			settings = {icon_style = "color", custom_commands = tern.json.array()},
			last_ms = 0, imported = not tern.fs.exists(LEGACY),
		}
	end
	if type(state) ~= "table" or type(state.projects) ~= "table" or type(state.chats) ~= "table"
		or type(state.settings) ~= "table" or type(state.settings.custom_commands) ~= "table"
		or type(state.last_ms) ~= "number" or type(state.imported) ~= "boolean" then invalid_library() end
	return state
end

local function save(state: any)
	tern.kv.set(KEY, state)
	revision += 1
end

function library.revision(): number
	return revision
end

function library.read(): any
	local state = load()
	return {projects = state.projects, chats = state.chats, settings = state.settings}
end

local function trim(s: any): string
	if type(s) ~= "string" then invalid_change() end
	return s:match("^%s*(.-)%s*$") :: string
end

local function folder_set(paths: {string}): string
	local keys = table.create(#paths)
	for i, path in paths do keys[i] = fmt.path_key(path) end
	table.sort(keys)
	return table.concat(keys, "\0")
end

local function add_folder(paths: {string}, seen: {[string]: boolean}, path: string)
	local key = fmt.path_key(path)
	if not seen[key] then
		seen[key] = true
		table.insert(paths, path)
	end
end

local function save_project(state: any, payload: any): any
	local name = trim(payload.name)
	if name == "" or name:find("[%z\r\n]") then error(i18n.t("editor.name_required", "Enter a project name."), 0) end
	if not ICONS[payload.icon] then invalid_change() end
	if #payload.folders == 0 then error(i18n.t("editor.empty_folders", "Add the folder where this project's chats run."), 0) end
	local project
	if payload.id ~= nil then
		for _, p in state.projects do
			if p.id == payload.id then project = p; break end
		end
		if not project then stale_project() end
	end
	local paths, seen = {}, {}
	for _, path in payload.folders do
		if path:match("^%s*%a[%w+.-]+://") then invalid_change() end
		-- A temporarily unavailable existing folder need not be discarded to edit a name.
		local existing = project and table.find(project.folders, path)
		add_folder(paths, seen, if existing then path else folders.resolve(path, payload.cwd))
	end
	if not project then
		-- Legacy ids are decimal. Never reuse a native identity, even after
		-- deleting the last project and adding another in the same second.
		state.last_ms = math.max(os.time() * 1000, state.last_ms + 1)
		project = {id = "p" .. tostring(state.last_ms), created_ms = state.last_ms}
		table.insert(state.projects, 1, project)
	end
	project.name, project.icon, project.folders = name, payload.icon, paths
	if not state.imported then
		-- Keep claims through edits/removal while the window's read is in flight.
		-- A delayed import must not restore a folder set the user just replaced.
		state.claimed = state.claimed or {}
		state.claimed[folder_set(paths)] = true
	end
	return {project = project}
end

local function remove_projects(state: any, selection: {any})
	if #selection == 0 then invalid_change() end
	local selected = {}
	for _, p in selection do
		if type(p.id) ~= "string" or type(p.created_ms) ~= "number"
			or (selected[p.id] and selected[p.id] ~= p.created_ms) then stale_project() end
		selected[p.id] = p.created_ms
	end
	local keep = tern.json.array()
	for _, p in state.projects do
		if not selected[p.id] then table.insert(keep, p)
		elseif selected[p.id] ~= p.created_ms then stale_project()
		else selected[p.id] = nil end
	end
	if next(selected) then stale_project() end
	state.projects = keep
end

local function update_chat(state: any, payload: any): boolean
	local uid = payload.uid
	if type(uid) ~= "string" or uid == "" then invalid_change() end
	local chat = state.chats[uid] or {}
	if payload.op == "chat-rename" then
		local title = trim(payload.title)
		if title:find("%c") or title:find("\194[\128-\159]") then
			error(i18n.t("library.title_invalid", "Enter a single-line chat title."), 0)
		end
		local value = if title == "" then nil else title
		if chat.title == value then return false end
		chat.title = value
	else
		local changed = false
		for _, key in {"pinned", "unread"} do
			local value = payload[key]
			if value == nil then continue end
			if type(value) ~= "boolean" then invalid_change() end
			if (chat[key] == true) ~= value then changed = true end
			chat[key] = value or nil
		end
		if not changed then return false end
	end
	state.chats[uid] = if next(chat) then chat else nil
	return true
end

local function custom_commands(items: any): {any}
	if type(items) ~= "table" or #items > 50 then
		error(i18n.t("library.command_limit", "You can save up to 50 custom commands."), 0)
	end
	local commands, ids = tern.json.array(), {}
	for i, item in items do
		if i ~= #commands + 1 or type(item) ~= "table" then invalid_change() end
		local id = item.id
		if type(id) ~= "string" or #id > 64 or not id:match("^[%w._-]+$") or ids[id] then invalid_change() end
		ids[id] = true
		local name, command = trim(item.name), trim(item.command)
		if name == "" or #name > 120 or name:find("[%z\r\n]") then invalid_change() end
		if command == "" then error(i18n.t("panel.harness.command_required", "Enter a command, for example omp-astra."), 0) end
		if #command > 4096 then error(i18n.t("panel.harness.command_too_long", "Command is too long."), 0) end
		if command:find("[%z\r\n]") then error(i18n.t("panel.harness.command_single_line", "Command must be one line without control characters."), 0) end
		table.insert(commands, {id = id, name = name, command = command})
	end
	return commands
end

local function update_settings(settings: any, payload: any)
	if payload.icon_style ~= nil then
		if payload.icon_style ~= "color" and payload.icon_style ~= "monochrome" then invalid_change() end
		settings.icon_style = payload.icon_style
	end
	if payload.custom_commands ~= nil then settings.custom_commands = custom_commands(payload.custom_commands) end
	if payload.default_harness ~= nil then
		settings.default_harness = if payload.default_harness == tern.json.null then nil else payload.default_harness
	end
	local default = settings.default_harness
	if default == nil or HARNESSES[default] then return end
	local id = if type(default) == "string" then default:match("^custom:(.+)$") else nil
	if not id then invalid_change() end
	for _, command in settings.custom_commands do if command.id == id then return end end
	if payload.default_harness ~= nil then
		error(i18n.t("panel.harness.custom_missing_banner", "That custom command is missing. Choose another or add one under Default harness."), 0)
	end
	-- Removing the default command also clears the default in the same write.
	settings.default_harness = nil
end

function library.mutate(payload: any): any
	local state = load()
	local result
	if payload.op == "project-save" then result = save_project(state, payload)
	elseif payload.op == "projects-remove" then remove_projects(state, payload.projects)
	elseif payload.op == "chat-update" or payload.op == "chat-rename" then
		if not update_chat(state, payload) then return {ok = true} end
	elseif payload.op == "settings-update" then
		update_settings(state.settings, payload)
		result = {settings = state.settings}
	else invalid_change() end
	save(state)
	return result or {ok = true}
end

-- The window reads one ordered join, never old settings or commands. Use the
-- original id + timestamp for existing project pins, including hybrid projects
-- whose first surviving local folder now becomes primary. Offline paths stay.
local function import_projects(rows: any): any
	local state = load()
	if state.imported then return {done = true} end
	if not rows then return {path = LEGACY} end
	local project: any
	local seen: {[string]: boolean} = {}
	local function append()
		if project and not (state.claimed and state.claimed[folder_set(project.folders)]) then
			table.insert(state.projects, project)
		end
	end
	for _, row in rows do
		local id, name, icon, created, path = row[1], row[2], row[3], row[4], row[5]
		if type(path) ~= "string" or path:find("[%z\r\n]") or not (path:match("^/") or path:match("^%a:[/\\]") or path:match("^\\\\")) then
			invalid_library()
		end
		if not project or project.id ~= id then
			append()
			if type(id) ~= "string" or not id:match("^%d+$") or type(name) ~= "string" or not name:find("%S")
				or not ICONS[icon] or type(created) ~= "number" then invalid_library() end
			project = {id = id, name = name, icon = icon, created_ms = created, folders = {}}
			table.clear(seen)
		end
		add_folder(project.folders, seen, path)
	end
	append()
	state.imported, state.claimed = true, nil
	save(state)
	return {done = true}
end

function library.message(data: any): any
	if type(data) ~= "table" or data.op ~= "import-projects" then return nil end
	local ok, result = pcall(import_projects, data.rows)
	return if ok then result else {error = tostring(result)}
end

return library
