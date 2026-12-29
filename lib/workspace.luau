--!strict
-- Host-side projections. Never attach volatile chats or snippets to the saved projects.
local fmt = require("./fmt")
local folders = require("./folders")
local history = require("./history")
local library = require("./library")
local tools = require("./tools")
local workspace = {scan = history.scan}

function workspace.revision(): number
	return library.revision() + history.current().revision
end

local function annotated(chat: any, state: any, highlight: string?): any
	if not state and not highlight then return chat end
	local row = table.clone(chat)
	if state then
		if state.title then row.original_title = row.title; row.title = state.title end
		row.pinned, row.unread = state.pinned, state.unread
	end
	row.snippet = highlight
	return row
end

type Group = {[string]: boolean}

-- Resolve each distinct cwd once per request, including misses. Project edits
-- take effect on the next request without invalidating the history catalog.
local function membership(projects: {any}): (string) -> Group
	local paths: {[string]: Group} = {}
	for _, project in projects do
		for _, path in project.folders do
			local root = fmt.path_key(path) .. "/"
			if not paths[root] then paths[root] = {} end
			paths[root][project.id] = true
		end
	end
	local cache: {[string]: Group} = {}
	local none: Group = {}
	return function(cwd)
		local group = cache[cwd]
		if not group then
			group = fmt.closest_root(cwd, paths) or none
			cache[cwd] = group
		end
		return group
	end
end

-- A linked Git worktree has a .git file pointing to <repo>/.git/worktrees/<id>.
-- Only compare the pointer as text; never open a target from an untrusted file.
local function git_root(cwd: string, repo: boolean): string
	if not folders.absolute(cwd) then return fmt.path_key(cwd) end
	local dir = (if tern.runtime.os == "windows" then cwd:gsub("\\", "/") else cwd):gsub("/+$", "")
	while dir ~= "" do
		local dotgit = dir .. "/.git"
		if tern.fs.exists(dotgit) then
			if repo then
				local ok, pointer = pcall(tern.fs.read, dotgit, 4096)
				if ok then
					local root = pointer:gsub("\\", "/"):match("^gitdir: (.+)/%.git/worktrees/[^/]+%s*$")
					if root and (root:sub(1, 1) == "/" or root:match("^%a:/")) then return fmt.path_key(root) end
				end
			end
			return fmt.path_key(dir)
		end
		dir = dir:match("^(.*)/[^/]+$") or ""
	end
	return fmt.path_key(cwd)
end

local function scoped(cwd: string?, scope: string): ((string) -> boolean)?
	if not cwd or cwd == "" or scope == "all" then return nil end
	local repo = scope == "repository"
	local root = git_root(cwd, repo)
	local matches = {[cwd] = true}
	return function(path)
		if matches[path] == nil then matches[path] = git_root(path, repo) == root end
		return matches[path]
	end
end

local function snapshot(payload: any, data: any, checkpoint: () -> ()): any
	local projects, by_id, pinned, recent = {}, {}, {}, {}
	local members = if payload.per ~= 0 and #data.projects > 0 then membership(data.projects) else nil
	for _, project in data.projects do
		local row = {id = project.id, name = project.name, icon = project.icon, created_ms = project.created_ms,
			folders = project.folders, count = 0, sessions = {}}
		table.insert(projects, row)
		by_id[row.id] = row
	end
	if members or payload.recent > 0 then
		local show_recent = if payload.recent > 0 then scoped(payload.recent_cwd, "workspace") else nil
		-- Catalog order is already newest first. Keep that order in both
		-- partitions instead of sorting every project's sessions again.
		local pins: {[string]: {any}} = {}
		for _, chat in history.current().rows do
			checkpoint()
			local state = data.chats[chat.uid]
			local is_pin = payload.recent > 0 and state and state.pinned
			local is_recent = #recent < payload.recent and (not show_recent or show_recent(chat.cwd))
			local group = members and members(chat.cwd)
			if not is_pin and not is_recent and (not group or not next(group)) then continue end
			local item = annotated(chat, state)
			if is_pin then table.insert(pinned, item) end
			if is_recent then table.insert(recent, item) end
			if group then
				for id in group do
					if item.pinned then
						if not pins[id] then pins[id] = {} end
						table.insert(pins[id], item)
					else
						table.insert(by_id[id].sessions, item)
					end
				end
			end
		end
		for _, project in projects do
			local top = pins[project.id]
			if top then
				table.move(project.sessions, 1, #project.sessions, #top + 1, top)
				project.sessions = top
			end
			project.count = #project.sessions
		end
	end
	return {projects = projects, pinned = pinned, recent = recent, settings = data.settings}
end

local function snippet(text: string, start: number, stop: number): string
	local first = utf8.offset(text, 0, math.max(1, start - 60)) or 1
	local last = (utf8.offset(text, 0, math.min(#text + 1, stop + 121)) or (#text + 1)) - 1
	return text:sub(first, start - 1) .. "\1" .. text:sub(start, stop) .. "\2" .. text:sub(stop + 1, last)
end

local function query(payload: any, data: any, checkpoint: () -> ()): any
	local catalog = history.current()
	local in_scope = scoped(payload.cwd, payload.scope)
	local filter = if payload.project_id then membership(data.projects) else nil
	local needle = payload.q:lower():match("^%s*(.-)%s*$")
	local offset, stop = payload.offset, payload.offset + payload.limit
	local sessions = {}
	if needle == "" and not filter and not in_scope then
		for i = offset + 1, math.min(#catalog.rows, stop) do
			local chat = catalog.rows[i]
			table.insert(sessions, annotated(chat, data.chats[chat.uid]))
		end
		return {total = #catalog.rows, sessions = sessions}
	end

	-- Luau folds ASCII only. A Chinese or numeric query can use the original bytes.
	local fold = needle:find("[a-z]") ~= nil
	local function find(text: string): (number?, number?)
		return (if fold then text:lower() else text):find(needle, 1, true)
	end
	-- In relevance order a later title can displace an earlier body hit.
	-- Keep only candidates up to the page end, but count all hits.
	local secondary = if payload.sort == "relevance" and needle ~= "" then {} else nil
	local total, primary = 0, 0
	for _, chat in catalog.rows do
		checkpoint()
		if filter and not filter(chat.cwd)[payload.project_id] then continue end
		if in_scope and not in_scope(chat.cwd) then continue end
		local state = data.chats[chat.uid]
		local body, first, last
		if needle ~= "" and not find((state and state.title) or chat.title) then
			body = history.body(catalog.by_uid[chat.uid], checkpoint)
			first, last = find(body)
			if not first then continue end
		end
		total += 1
		if secondary and body then
			if total <= stop then table.insert(secondary, annotated(chat, state, snippet(body, first, last))) end
		else
			primary += 1
			if primary > offset and primary <= stop then
				local highlight = if body then snippet(body, first, last) else nil
				table.insert(sessions, annotated(chat, state, highlight))
			end
		end
	end
	if secondary then
		for i = math.max(1, offset - primary + 1), math.min(#secondary, stop - primary) do
			table.insert(sessions, secondary[i])
		end
	end
	return {total = total, sessions = sessions}
end

local function execute(payload: any, checkpoint: () -> ()): any
	local op = payload.op
	if op == "snapshot" then return snapshot(payload, library.read(), checkpoint) end
	if op == "query" then return query(payload, library.read(), checkpoint) end
	if op == "transcript" then
		local preview = history.preview(payload.uid, checkpoint)
		local state = library.read().chats[payload.uid]
		if state and state.title then preview.title = state.title end
		return preview
	end
	if op == "folders" then return folders.list(payload, checkpoint) end
	if op == "resolve-folder" then return {path = folders.resolve(payload.path, nil)} end
	if op == "harnesses" then return tools.harnesses() end
	if op == "launch-plan" then return tools.plan(payload, library.read().projects) end
	return library.mutate(payload)
end

function workspace.request(payload: any, reply: (any?, string?) -> (), current: (() -> boolean)?)
	if payload.op == "show-folder" then folders.show(payload.path, reply); return end
	history.run(function(checkpoint) return execute(payload, checkpoint) end, reply, current)
end

return workspace
