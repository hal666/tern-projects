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

local function annotated(chat: any, state: any): any
	if not state then return chat end
	local row = table.clone(chat)
	if state.title then row.original_title = row.title; row.title = state.title end
	row.pinned, row.unread = state.pinned, state.unread
	return row
end

-- Project history and the same project's search must agree for nested roots.
local function membership(projects: {any}): {[string]: {[string]: boolean}}
	local paths = {}
	for _, project in projects do
		for _, path in project.folders do
			local root = fmt.path_key(path) .. "/"
			if not paths[root] then paths[root] = {} end
			paths[root][project.id] = true
		end
	end
	return paths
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

local function scoped(cwd: string?, scope: string): (string) -> boolean
	if not cwd or cwd == "" or scope == "all" then return function() return true end end
	local repo = scope == "repository"
	local root = git_root(cwd, repo)
	local matches = {}
	return function(path)
		if matches[path] == nil then matches[path] = git_root(path, repo) == root end
		return matches[path]
	end
end

local function pinned_first(a: any, b: any): boolean
	if (a.pinned == true) ~= (b.pinned == true) then return a.pinned == true end
	if a.updated_ms ~= b.updated_ms then return a.updated_ms > b.updated_ms end
	return a.uid < b.uid
end

local function snapshot(payload: any, data: any, checkpoint: () -> ()): any
	local projects, by_id, pinned, recent = {}, {}, {}, {}
	local members = if payload.per ~= 0 then membership(data.projects) else nil
	for _, project in data.projects do
		local row = {id = project.id, name = project.name, icon = project.icon, created_ms = project.created_ms,
			folders = project.folders, count = 0, sessions = {}}
		table.insert(projects, row)
		by_id[row.id] = row
	end
	local show_recent = scoped(payload.recent_cwd, "workspace")
	if payload.per ~= 0 or payload.recent > 0 then
		for _, chat in history.current().rows do
			local item = annotated(chat, data.chats[chat.uid])
			if payload.recent > 0 and item.pinned then table.insert(pinned, item) end
			if #recent < payload.recent and show_recent(chat.cwd) then table.insert(recent, item) end
			local group = members and fmt.closest_root(chat.cwd, members)
			if group then
				for id in group do
					local project = by_id[id]
					table.insert(project.sessions, item)
					project.count += 1
				end
			end
			checkpoint()
		end
		for _, project in projects do table.sort(project.sessions, pinned_first) end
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
	local matches, titles = {}, {}
	local relevant = payload.sort == "relevance" and needle ~= ""
	for _, chat in catalog.rows do
		checkpoint()
		if filter then
			local group = fmt.closest_root(chat.cwd, filter)
			if not group or not group[payload.project_id] then continue end
		end
		if not in_scope(chat.cwd) then continue end
		local item = annotated(chat, data.chats[chat.uid])
		if needle ~= "" then
			if item.title:lower():find(needle, 1, true) then
				if relevant then table.insert(titles, item); continue end
			else
				local body = history.body(catalog.by_uid[chat.uid], checkpoint)
				local first, last = body:lower():find(needle, 1, true)
				if not first then continue end
				item = table.clone(item)
				item.snippet = snippet(body, first, last)
			end
		end
		table.insert(matches, item)
	end
	local total = #titles + #matches
	local sessions = {}
	for i = payload.offset + 1, math.min(total, payload.offset + payload.limit) do
		table.insert(sessions, titles[i] or matches[i - #titles])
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
