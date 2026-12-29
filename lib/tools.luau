--!strict
-- Local launch planning. Discovery never starts a process. Tern starts the
-- chosen command in a login shell; only user-defined commands are shell text.
local fmt = require("./fmt")
local folders = require("./folders")
local i18n = require("./i18n")
local tools = {}

local AGENTS = {"omp", "claude", "codex", "pi"}
local MULTI: {[string]: boolean} = {omp = true, claude = true, codex = true}

local function extensions(): {string}
	if tern.runtime.os ~= "windows" then return {""} end
	local out = {}
	for extension in (tern.getenv("PATHEXT") or ".COM;.EXE;.BAT;.CMD"):lower():gmatch("[^;]+") do
		if extension == ".exe" or extension == ".com" or extension == ".bat" or extension == ".cmd" then
			table.insert(out, extension)
		end
	end
	return out
end

-- A picker surveys the four names in one pass. A launch resolves just the
-- requested tool again. Tern exposes existence, not Unix permission bits.
local function discover(agents: {string}): {[string]: string}
	local windows = tern.runtime.os == "windows"
	local suffixes = extensions()
	local seen: {[string]: boolean} = {}
	local found: {[string]: string} = {}
	local remaining = #agents
	for dir in (tern.getenv("PATH") or ""):gmatch(if windows then "[^;]+" else "[^:]+") do
		if windows then dir = dir:gsub('^"(.*)"$', "%1"):gsub("/", "\\") end
		if not folders.absolute(dir) then continue end
		local key = fmt.path_key(dir)
		if seen[key] then continue end
		seen[key] = true
		local prefix = if windows then dir:gsub("\\+$", "") .. "\\" else dir:gsub("/+$", "") .. "/"
		for _, agent in agents do
			if found[agent] then continue end
			for _, suffix in suffixes do
				local path = prefix .. agent .. suffix
				if tern.fs.exists(path) and not pcall(tern.fs.list, path) then
					found[agent] = path
					remaining -= 1
					if remaining == 0 then return found end
					break
				end
			end
		end
	end
	return found
end

function tools.harnesses(): any
	local found = discover(AGENTS)
	local harnesses = {}
	for _, agent in AGENTS do
		local label, path = fmt.agent_label(agent), found[agent]
		table.insert(harnesses, {
			id = agent, label = label, path = path, installed = path ~= nil,
			multi_root = path ~= nil and MULTI[agent] == true,
			reason = if not path then label .. " CLI was not found in PATH" else nil,
		})
	end
	return {harnesses = harnesses}
end

-- Windows uses the intersection of cmd and PowerShell literal arguments.
-- Double quotes alone do NOT prevent environment/command expansion. Also
-- exclude PowerShell's smart double quotes (U+201C..201F) and line breaks.
local function argument(value: string): string?
	if value == "" or value:find("%c") or not utf8.len(value) then return nil end
	if tern.runtime.os == "windows" then
		if value:find('["%%!$`^&|<>;]') or value:find("\xE2\x80[\x9C-\x9F\xA8\xA9]") then return nil end
		if value:match("^[%w_./:\\%-]+$") then return value end
		return '"' .. value .. '"'
	end
	if value:match("^[%w_@%%+=:,./%-]+$") then return value end
	-- Take quotes and backslashes outside the single-quoted text so both
	-- POSIX shells and fish preserve the exact bytes.
	return "'" .. value:gsub("['\\]", function(c) return "'\\" .. c .. "'" end) .. "'"
end

local function command(argv: {string}): string
	local parts = table.create(#argv)
	for i, value in argv do
		local part = argument(value)
		if not part then error(i18n.t("tools.unsafe_path", "This path cannot be passed safely to the shell: {path}", {path = value}), 0) end
		-- A quoted executable is a string, not a command, in PowerShell.
		if i == 1 and tern.runtime.os == "windows" and part:sub(1, 1) == '"' then part = "& " .. part end
		parts[i] = part
	end
	return table.concat(parts, " ")
end

-- Keep the bare agent prefix for Tern's ACP conversion and custom OMP
-- wrappers. Matching live OMP panes needs the unquoted session file in argv.
function tools.resume(agent: string, id: string, path: string, cwd: string): any?
	if not folders.absolute(cwd) then return nil end
	local value: string
	if agent == "omp" or agent == "pi" then
		if not folders.absolute(path) then return nil end
		value = path
	elseif agent == "claude" or agent == "codex" then
		if not id:match("^[%w_][%w_.%-]*$") then return nil end
		value = id
	else
		return nil
	end
	local quoted = argument(value)
	if not quoted then return nil end
	local flag = if agent == "codex" then "resume" elseif agent == "pi" then "--session" else "--resume"
	return {kind = "tab", cwd = cwd, argv = {agent, flag, value}, command = agent .. " " .. flag .. " " .. quoted}
end

-- Never let an OMP auto-resume preference turn New chat into Resume. Reuse
-- only the expected constant, never overwrite a pre-existing configuration.
local function fresh_config(): string
	local data, name = tern.plugin.data, "omp-new.yml"
	local path = data .. (if tern.runtime.os == "windows" then "\\" else "/") .. name
	local content = "autoResume: false\n"
	if not tern.fs.exists(path) and not table.find(tern.fs.list(data), name) then
		tern.fs.write(path, content)
	else
		local ok, existing = pcall(tern.fs.read, path, #content)
		if not ok or existing ~= content then
			error(i18n.t("tools.config_conflict", "Cannot start a fresh OMP chat without replacing {path}.", {path = path}), 0)
		end
	end
	return path
end

local function target(payload: any, projects: {any}): (string, {string}?)
	if (payload.project_id == nil) == (payload.cwd == nil) then
		error(i18n.t("panel.launch.invalid_body", "The working directory or command is missing or invalid."), 0)
	end
	if payload.cwd then return payload.cwd, nil end
	for _, project in projects do
		if project.id ~= payload.project_id then continue end
		local paths = project.folders
		if payload.primary == nil and paths[1] then return paths[1], paths end
		if payload.primary then
			local wanted = fmt.path_key(payload.primary)
			for _, path in paths do
				if fmt.path_key(path) == wanted then return path, paths end
			end
		end
		break
	end
	error(i18n.t("tools.target_changed", "This project or its starting folder is no longer available. Refresh and try again."), 0)
end

local function custom_command(value: string?): string
	if not value or not value:find("%S") then error(i18n.t("panel.harness.command_required", "Enter a command, for example omp-astra."), 0) end
	if #value > 4096 then error(i18n.t("panel.harness.command_too_long", "Command is too long."), 0) end
	if value:find("%c") then error(i18n.t("panel.harness.command_single_line", "Command must be one line without control characters."), 0) end
	return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

function tools.plan(payload: any, projects: {any}): any
	local primary, paths = target(payload, projects)
	local ok, cwd = pcall(folders.resolve, primary)
	-- The panel uses these error/warning prefixes to offer Edit, return to
	-- the tool picker, or show the omitted folders in its localized dialog.
	if not ok then error("Primary source folder is missing or unreadable: " .. primary, 0) end
	local agent = payload.harness
	local argv: {string} = {}
	local cmd = ""
	if agent == "custom" then
		cmd = custom_command(payload.custom_command)
	elseif agent ~= "terminal" then
		if not table.find(AGENTS, agent) then error(i18n.t("panel.launch.invalid_body", "The working directory or command is missing or invalid."), 0) end
		local executable = discover({agent})[agent]
		if not executable then error(fmt.agent_label(agent) .. " CLI is not installed", 0) end
		table.insert(argv, executable)
		if agent == "omp" or agent == "codex" then
			table.insert(argv, if agent == "omp" then "--cwd" else "--cd")
			table.insert(argv, cwd)
		end
		if agent == "omp" then
			table.insert(argv, "--config")
			table.insert(argv, fresh_config())
		end
	end
	local warnings: {string} = {}
	if paths and #paths > 1 then
		local seen = {[fmt.path_key(cwd)] = true}
		if primary ~= cwd then seen[fmt.path_key(primary)] = true end
		local added = false
		for _, path in paths do
			local key = fmt.path_key(path)
			if seen[key] then continue end
			local available, extra = pcall(folders.resolve, path)
			if not available then
				table.insert(warnings, "Additional source folder was not added because it is missing or unreadable: " .. path .. " (" .. i18n.t("editor.folder_not_found", "Folder not found") .. ")")
			else
				local resolved = if path == extra then key else fmt.path_key(extra)
				if seen[resolved] then seen[key] = true; continue end
				seen[resolved] = true
				if MULTI[agent] then
					if agent ~= "claude" or not added then table.insert(argv, "--add-dir") end
					table.insert(argv, extra)
					added = true
				else
					table.insert(warnings, "Additional source folder was not added: " .. extra)
				end
			end
			seen[key] = true
		end
	end
	if #argv > 0 then cmd = command(argv) end
	return {cwd = cwd, command = cmd, argv = argv, warnings = warnings}
end

return tools
