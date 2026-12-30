--!strict
-- Tern has no realpath/stat. Keep a lexical absolute path, and use a directory
-- read (not just exists) to validate it before saving, launching or opening.
local i18n = require("./i18n")
local folders = {}

local function invalid(): never
	error(i18n.t("folders.invalid_path", "Enter a local folder path."), 0)
end

-- A login shell, file manager or PATH lookup must not be handed a URL, a
-- network share, a Windows device path or a drive-relative path like D:work.
function folders.absolute(path: string): boolean
	if type(path) ~= "string" or path:find("%c") then return false end
	if tern.runtime.os == "windows" then
		return path:find("^%a:[/\\]") ~= nil and not path:find('[:*?"<>|]', 3)
	end
	return path:sub(1, 1) == "/" and path:sub(1, 2) ~= "//"
end

local function slash(path: string): string
	if tern.runtime.os ~= "windows" then return path end
	return (path:gsub("\\", "/"):gsub("^//%?/(%a:/)", "%1"))
end

local function normalize(path: string, cwd: string?): string
	local windows = tern.runtime.os == "windows"
	if type(path) ~= "string" or path == "" or path:find("%c") then invalid() end
	path = slash(path)
	if path == "~" or path:sub(1, 2) == "~/" then
		local home = (if windows then tern.getenv("USERPROFILE") else nil) or tern.getenv("HOME")
		if not home or not folders.absolute(home) then invalid() end
		path = slash(home):gsub("/+$", "") .. "/" .. path:sub(3)
	elseif not folders.absolute(path) then
		if path:find("^[/\\][/\\]") or path:find("^%a[%w+.-]*://") or path:find("^%a:")
			or not cwd or not folders.absolute(cwd) then invalid() end
		local base = slash(cwd)
		path = if windows and path:sub(1, 1) == "/" then base:sub(1, 2) .. path
			else base:gsub("/+$", "") .. "/" .. path
	end
	if not folders.absolute(path) then invalid() end
	local root = if windows then path:sub(1, 2):upper() .. "\\" else "/"
	local parts: {string} = {}
	for part in path:sub(#root + 1):gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 then table.remove(parts) end
		elseif part ~= "." then
			if windows and part:find("[ .]$") then invalid() end
			table.insert(parts, part)
		end
	end
	return root .. table.concat(parts, if windows then "\\" else "/")
end

local function read_dir(path: string): {string}
	local ok, names = pcall(tern.fs.list, path)
	if not ok then
		error(i18n.t("editor.browser_not_found", "No folder at {path}. Check the path or choose a parent folder.", {path = path}), 0)
	end
	return names
end

function folders.resolve(path: string, cwd: string?): string
	local dir = normalize(path, cwd)
	read_dir(dir)
	return dir
end

-- Reuse just the last unfinished listing for Show more. Opening a directory
-- always starts a fresh snapshot. Selecting it later revalidates the path.
local page: {path: string, names: {string}, offset: number}? = nil
function folders.list(payload: any, checkpoint: (() -> ())?): any
	local offset, limit = payload.offset or 0, payload.limit or 100
	if offset < 0 or offset % 1 ~= 0 or limit < 1 or limit > 100 or limit % 1 ~= 0 then
		error("Invalid folder page", 0)
	end
	local path = normalize(payload.path, payload.cwd)
	local windows = tern.runtime.os == "windows"
	local sep = if windows then "\\" else "/"
	local root = if windows then 3 else 1
	local prefix = if #path == root then path else path .. sep
	local parent: string? = nil
	if #path > root then
		local last = path:match(if windows then "^.*()\\" else "^.*()/") :: number
		parent = path:sub(1, math.max(root, last - 1))
	end
	local names: {string}
	local previous = page
	if offset > 0 and previous and previous.path == path and previous.offset == offset then
		names = previous.names
	else
		-- fs.list returns sorted names but no file types. Compact the array in
		-- place, doing one directory check per name, never recursing.
		names = read_dir(path)
		local count = 0
		for i, name in names do
			if checkpoint and i % 16 == 0 then checkpoint() end
			if not name:find("%c") and pcall(tern.fs.list, prefix .. name) then
				count += 1
				names[count] = name
			end
		end
		for i = #names, count + 1, -1 do names[i] = nil end
	end
	local entries = {}
	local last = math.min(offset + limit, #names)
	for i = offset + 1, last do
		local name = names[i]
		table.insert(entries, {name = name, path = prefix .. name})
	end
	page = if last < #names then {path = path, names = names, offset = last} else nil
	return {path = path, parent = parent, entries = entries, total = #names}
end

-- Windows PowerShell ships with .NET Framework, whose FolderBrowserDialog is
-- the old tree view. Use WinForms' IFileDialog bridge in folder mode instead.
-- Only fixed code goes to -Command; paths and localized text are data.
local WINDOWS_PICKER = [[
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$open = New-Object System.Windows.Forms.OpenFileDialog
$open.Title = $env:TERN_PROJECTS_TITLE
if ([IO.Directory]::Exists($env:TERN_PROJECTS_START)) {
    $open.InitialDirectory = $env:TERN_PROJECTS_START
}
$flags = [Reflection.BindingFlags]'Instance,NonPublic'
$type = $open.GetType()
$create = $type.GetMethod('CreateVistaDialog', $flags)
$dialog = $create.Invoke($open, $null)
$type.GetMethod('OnBeforeVistaDialog', $flags).Invoke($open, @($dialog))
$set = $create.ReturnType.GetMethod('SetOptions')
$options = [Enum]::Parse($set.GetParameters()[0].ParameterType,
    'FOS_PICKFOLDERS, FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST, FOS_NOCHANGEDIR')
$set.Invoke($dialog, @($options))
# The daemon isn't the foreground process. Keep the dialog above Tern,
# but never make another application its owner if the user switched away.
$native = $type.Assembly.GetType('System.Windows.Forms.UnsafeNativeMethods')
$front = $native.GetMethod('GetForegroundWindow', [Reflection.BindingFlags]'Static,Public,NonPublic').Invoke($null, $null)
$owner = [IntPtr]::Zero
if ([Diagnostics.Process]::GetProcessesByName('tern').MainWindowHandle -contains $front) {
    $owner = $front
}
$result = $create.ReturnType.GetMethod('Show').Invoke($dialog, @($owner))
if ($result -eq -2147023673) { exit 0 } # HRESULT_FROM_WIN32(ERROR_CANCELLED)
[Runtime.InteropServices.Marshal]::ThrowExceptionForHR($result)
$path = $type.GetMethod('ProcessVistaFiles', $flags).Invoke($open, @($dialog))[0]
$bytes = [Text.Encoding]::UTF8.GetBytes($path)
[Console]::OpenStandardOutput().Write($bytes, 0, $bytes.Length)
]]

function folders.pick(start: string?, reply: (any?, string?) -> ())
	local root = tern.getenv("SystemRoot") or tern.getenv("WINDIR")
	if tern.runtime.os ~= "windows" or not root or not folders.absolute(root) then
		reply({unavailable = true}, nil)
		return
	end
	local system = root .. "\\System32"
	local argv = {system .. "\\WindowsPowerShell\\v1.0\\powershell.exe",
		"-NoProfile", "-NonInteractive", "-STA", "-WindowStyle", "Hidden", "-Command", WINDOWS_PICKER}
	local env = {
		TERN_PROJECTS_START = if start and folders.absolute(start) then start else "",
		TERN_PROJECTS_TITLE = i18n.t("editor.browser_title_add", "Add folder"),
	}
	local started = pcall(tern.process.run, argv, {cwd = system, env = env}, function(result: any)
		if result.status ~= 0 then reply({unavailable = true}, nil)
		elseif result.stdout == "" then reply({}, nil) -- Cancel is not a request for another picker.
		elseif not folders.absolute(result.stdout) then reply(nil, i18n.t("folders.invalid_path", "Enter a local folder path."))
		else reply({path = result.stdout}, nil) end
	end)
	if not started then reply({unavailable = true}, nil) end
end

local function file_manager(path: string): {string}
	if not folders.absolute(path) then invalid() end
	local dir = folders.resolve(path)
	if tern.runtime.os == "windows" then
		local root = tern.getenv("SystemRoot") or tern.getenv("WINDIR")
		if not root or not folders.absolute(root) then error(i18n.t("panel.menu.open_failed", "Could not open folder"), 0) end
		return {root .. "\\explorer.exe", dir}
	elseif tern.runtime.os == "macos" then
		return {"/usr/bin/open", "-a", "Finder", dir}
	end
	return {"xdg-open", dir}
end

function folders.show(path: string, callback: (any?, string?) -> ())
	local ok, argv = pcall(file_manager, path)
	if not ok then callback(nil, tostring(argv)); return end
	-- The directory is one literal argv element. Never interpret it in a shell.
	local started, err = pcall(tern.process.run, argv, {timeout_ms = 10000}, function(result: any)
		-- Explorer can return 1 after handing off to the running desktop.
		if result.status == 0 or (tern.runtime.os == "windows" and result.status == 1 and result.stderr == "") then
			callback({ok = true}, nil)
		else
			callback(nil, if result.stderr ~= "" then result.stderr else i18n.t("panel.menu.open_failed", "Could not open folder"))
		end
	end)
	if not started then callback(nil, tostring(err)) end
end

return folders
