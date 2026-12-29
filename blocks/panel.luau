--!strict
-- Local projects and history are shared by the host, never stored in pane snapshots.
local ui = tern.ui
local workspace = require("../lib/workspace")
local fmt = require("../lib/fmt")
local i18n = require("../lib/i18n")
local tf = require("../lib/textfield")
local input = require("../lib/input")
local editor = require("../lib/project-editor")
local batch = require("../lib/batch")
local picker = require("../lib/picker")
local c = require("../lib/ui")
local updates = require("../lib/updates")
local chat_launch = require("../lib/chat-launch")
local sv = require("../lib/sidebar-view")

local PAGE = 150 -- rendered list rows; Tern virtualizes (and unwires row actions) past 200
local SEARCH_PAGE = 50
local NAME_FIELD = "layer.editor.form.name"
local RENAME_FIELD = "layer.confirm:rename.body.title"
local PATH_FIELD = "layer.browser.form.path"
local SEARCH_FIELD = "main.searchbox.query"
local NULL = (tern.json :: any).null
local LAUNCH_CLAIM_LIFETIME = 10 -- seconds; window.luau rejects claims outside the same bound
local SIDEBAR_COLS_KEY = "sidebar-cols:v1:"
local function report_cols(cx: any, cols: number)
	pcall(tern.kv.set, SIDEBAR_COLS_KEY .. tostring(cx.pane), cols)
	if tern.plugin and tern.plugin.data then
		pcall(tern.fs.write, tern.plugin.data .. "/sidebar-cols-" .. tostring(cx.pane), tostring(cols))
	end
end
local launch_nonce = 0
local cancel_flow: (any) -> ()

local function pane_alive(id: number): boolean
	for _, p in tern.pane.list() do if p.pane == id then return true end end
	return false
end
local function live(s: any): boolean
	if not s.alive then return false end
	if pane_alive(s.cx.pane) then return true end
	s.alive = false
	if s.update_unsubscribe then
		local unsubscribe = s.update_unsubscribe
		s.update_unsubscribe = nil
		unsubscribe()
	end
	cancel_flow(s)
	return false
end
local function toast(s: any, level: any, text: string, sub: string?) s.cx:toast(level, text, sub) end
local function project_key(p: any): string return "project:" .. tostring(p.id) end
local function project_name(p: any): string return p.name end
local function navigable(row: any): boolean return row.kind ~= "header" and row.kind ~= "note" and row.kind ~= "card" end
local function scope_label(s: any): string
	local path = fmt.path(s.search_cwd or s.ctx_cwd)
	local scoped = if s.scope == "all" then i18n.t("panel.scope.all_chats", "All chats") else i18n.t("panel.scope.in_path", "In {path}", { path = path })
	return if s.project_id then (s.project_label or i18n.t("panel.scope.project_fallback", "Project")) .. (if s.scope ~= "all" then " · " .. scoped else "") else scoped
end
-- Shorten only at folder boundaries; native truncation handles a single long basename.
local function display_path(path: string, budget: number): string
	local shown = fmt.path(path)
	if #shown <= budget then return shown end
	local rest = string.gsub(shown, "^[/\\]+", "")
	while #rest + 2 > budget do
		local next = string.match(rest, "^[^/\\]+[/\\](.+)$")
		if not next then break end
		rest = next
	end
	return "…/" .. rest
end

-- Recents scope: a plugin-level memory of the choice (a reopened panel has no saved state)
-- and the key of the list a snapshot would show, so stale rows never appear under a new scope.
-- v1 and the saved `recent_filter` field held the old automatic All default, so they are not read.
local RECENTS_KEY = "recents-filter:v2"
local function recent_key(s: any): string
	return if s.recent_filter == "folder" then "folder:" .. s.ctx_cwd else "all"
end
local function stored_filter(): string?
	local ok, value = pcall(tern.kv.get, RECENTS_KEY)
	if ok and (value == "all" or value == "folder") then return value end
	return nil
end
local function remember_filter(filter: string) pcall(tern.kv.set, RECENTS_KEY, filter) end
local COLLAPSED_KEY = "collapsed-sections:v1"
local function stored_collapsed(): {[string]: boolean}
	local ok, value = pcall(tern.kv.get, COLLAPSED_KEY)
	local out: {[string]: boolean} = {}
	if ok and type(value) == "table" then
		for _, key in {"h:live", "h:pinned", "h:recent"} do
			if value[key] == true then out[key] = true end
		end
	end
	return out
end
local function remember_collapsed(collapsed: {[string]: boolean})
	pcall(tern.kv.set, COLLAPSED_KEY, collapsed)
end

-- Sidebar order only: keep the library order for unpinned rows and folder matching.
local project_pins = {key = "project-pins:v1"}
function project_pins.sync(s: any): boolean
	local ok, pins = pcall(tern.kv.get, project_pins.key)
	if not ok then return false end
	if type(pins) ~= "table" then pins = {} end
	if #pins == 0 and #s.project_pins == 0 then return false end
	s.project_pins = pins
	return true
end

function project_pins.set(s: any, projects: {any}, pinned: boolean): boolean
	local ok, err = pcall(function()
		-- Read at click time so another tab's pins aren't replaced by a stale view.
		local previous = tern.kv.get(project_pins.key) or {}
		local changed, pins = {}, {}
		for _, p in projects do
			changed[tostring(p.id)] = p.created_ms
			if pinned then table.insert(pins, {id = tostring(p.id), created_ms = p.created_ms}) end
		end
		for _, pin in previous do
			if changed[pin.id] ~= pin.created_ms then table.insert(pins, pin) end
		end
		if pinned or #pins ~= #previous then
			tern.kv.set(project_pins.key, if #pins > 0 then pins else nil)
		end
		s.project_pins = pins
	end)
	if not ok then toast(s, "error", i18n.t("panel.mutate.change_failed", "Couldn't complete the change"), fmt.error(tostring(err))) end
	return ok
end

local function reveal_recents(s: any)
	local idx = table.find(s.order, "h:recent")
	if idx then s.page = math.floor((idx - 1) / PAGE) end
end

-- Rows -----------------------------------------------------------------------------------

local function local_projects(s: any): {[string]: string}
	if s.local_projects then return s.local_projects end
	local roots = {}
	for _, p in s.projects do
		for _, folder in p.folders do
			roots[fmt.path_key(folder) .. "/"] = tostring(p.id)
		end
	end
	s.local_projects = roots
	return roots
end

-- Resolve indexed membership across all projects first. A pane's current cwd
-- must not add a second row when its conversation already belongs elsewhere.
local function project_chats(s: any): (any, {any})
	local groups, matched = {}, {}
	for _, p in s.projects do
		local key = project_key(p)
		local history = if s.expanded[key] ~= false then s.history[key] else nil
		local group = {project = p, opened = {}, history = history, closed = if history then {} else nil}
		groups[tostring(p.id)] = group
		if p.sessions and (#s.live > 0 or history) then
			for _, chat in p.sessions do
				local pane = sv.open_pane(s.live_index, chat)
				if pane then
					matched[pane] = true
					table.insert(group.opened, chat)
				elseif group.closed then table.insert(group.closed, chat) end
			end
		end
	end
	s.starting = {}
	for _, pane in s.live do
		if matched[pane] or not s.live_index.local_panes[pane] then continue end
		local group = groups[pane.new_project]
		if not group and type(pane.cwd) == "string" and pane.cwd ~= "" then
			local id = fmt.closest_root(pane.cwd, local_projects(s))
			if id then group = groups[id] end
		end
		if group then
			if not group.pending then group.pending = {} end
			table.insert(group.pending, pane)
			s.starting[pane.pane] = pane
		end
	end
	if #s.project_pins == 0 then return groups, s.projects end
	local ordered = table.create(#s.projects)
	for _, pin in s.project_pins do
		local group = groups[pin.id]
		if group and group.project.created_ms == pin.created_ms then
			group.pinned = true
			table.insert(ordered, group.project)
		end
	end
	for _, p in s.projects do
		if not groups[tostring(p.id)].pinned then table.insert(ordered, p) end
	end
	return groups, ordered
end

local function rebuild(s: any)
	local old_index = table.find(s.order, s.sel)
	local rows, order = {}, {}
	local function add(k: string, kind: string, ref: any, parent: string?)
		rows[k] = {kind = kind, ref = ref, parent = parent}; table.insert(order, k)
	end
	local function card(k: string, ref: any)
		add(k, "card", ref)
		for _, b in ref.buttons or {} do add(b.row, "cardbtn", b, k) end
	end
	if s.mode == "projects" then
		if s.loaded and #s.projects == 0 then
			card("card:first", {
				icon = "folder-plus", title = i18n.t("panel.section.no_projects_title", "No projects yet"),
				body = i18n.t("panel.section.no_projects_body", "Choose a folder to see chats from it and its subfolders."),
				buttons = {{row = "create", label = i18n.t("panel.section.create_project", "Add folder"), act = "create", variant = "primary"}},
			})
		end
		local has_live = #s.live > 0
		local live_ready = s.live_owner ~= nil and (not has_live or s.has_membership)
		local groups, projects = project_chats(s)
		for _, p in projects do
			local key = project_key(p)
			add(key, "project", p)
			local group = groups[tostring(p.id)]
			rows[key].pinned = group.pinned == true
			local history, closed = group.history, group.closed
			local pending = if group.pending then #group.pending else 0
			local opened = #group.opened + pending
			rows[key].open_count = if live_ready or opened > 0 then opened else nil
			rows[key].total = (p.count or 0) + pending
			if s.expanded[key] ~= false then
				if opened > 0 and s.expanded[key] == nil then s.expanded[key] = true end
				for _, chat in group.opened do add(key .. ":" .. chat.uid, "session", chat, key) end
				if group.pending then
					for _, pane in group.pending do add(key .. ":live:" .. tostring(pane.pane), "live", pane, key) end
				end
				if closed then
					local label = if #closed > 0 then i18n.t("panel.rows.history_count", "History · {count}", {count = #closed})
						elseif s.loading or s.indexing then i18n.t("panel.section.loading_chats", "Loading chats…")
						else i18n.t("panel.rows.no_history", "No closed chats")
					add(key .. ":history", "note", {label = label}, key)
					for i = 1, math.min(#closed, history) do
						local chat = closed[i]
						add(key .. ":" .. chat.uid, "session", chat, key)
					end
					if #closed > history then add(key .. ":more", "more", {count = math.min(#closed - history, 25)}, key) end
				elseif live_ready and opened == 0 and s.expanded[key] then
					add(key .. ":empty", "note", {label = i18n.t("panel.rows.no_open", "No open chats")}, key)
				end
			end
		end
		if s.activity then
			local collapsed = s.collapsed
			local open = s.live or {}
			add("h:live", "header", {label = i18n.t("panel.section.open_chats", "Open chats"), value = tostring(#open), collapsed = collapsed["h:live"] == true})
			if not collapsed["h:live"] then
				if #open == 0 then add("live:none", "note", {label = i18n.t("panel.section.no_open_chats", "No open chats in this window")})
				else for _, row in open do add("live:" .. tostring(row.pane), "live", row) end end
			end
			if #s.pinned > 0 then
				add("h:pinned", "header", {label = i18n.t("panel.section.pinned", "Pinned"), value = tostring(#s.pinned), collapsed = collapsed["h:pinned"] == true})
				if not collapsed["h:pinned"] then
					for _, chat in s.pinned do add("pin:" .. chat.uid, "session", chat) end
				end
			end
			add("h:recent", "header", {label = i18n.t("panel.section.recents", "Recents"), filter = s.recent_filter, collapsed = collapsed["h:recent"] == true})
			if not collapsed["h:recent"] then
				local key = recent_key(s)
				if s.recent_scope ~= key then
					add("recent:wait", "note", {label = if s.recent_error == key then i18n.t("panel.section.recent_error", "Couldn't load chats") else i18n.t("panel.section.loading_chats", "Loading chats…")})
				elseif s.loaded and #s.recent == 0 then
					add("recent:none", "note", {label = if s.recent_filter == "folder" then i18n.t("panel.section.no_chats_in_folder", "No chats in this folder yet") else i18n.t("panel.section.no_chats_yet", "No chats yet")})
				end
				for _, chat in s.recent do add("recent:" .. chat.uid, "session", chat) end
			end
		end
	elseif s.mode == "search" then
		for _, chat in s.results do add("search:" .. chat.uid, "session", chat) end
		if s.loaded and not s.indexing and not s.loading and #s.results == 0 then
			local q = s.query.text
			local buttons = {}
			if s.scope ~= "all" then table.insert(buttons, {row = "widen", label = if q ~= "" then i18n.t("panel.section.search_all_chats", "Search all chats") else i18n.t("panel.section.show_all_chats", "Show all chats"), act = "scope=all", variant = "primary", icon = "search"}) end
			if s.project_id then table.insert(buttons, {row = "unfilter", label = i18n.t("panel.section.clear_project_filter", "Clear project filter"), act = "filter-project=all", variant = "ghost"}) end
			local title = if q ~= "" then i18n.t("panel.section.no_matches_title", "No matches for “{query}”", { query = q }) else i18n.t("panel.section.no_chats_title", "No chats")
			local body = if s.scope ~= "all" or s.project_id then (if q ~= "" then i18n.t("panel.section.scoped_no_matches", "{scope} · No matches.", { scope = scope_label(s) }) else i18n.t("panel.section.scoped_no_chats", "{scope} · No chats yet.", { scope = scope_label(s) })) else (if q ~= "" then i18n.t("panel.section.try_different_words", "Try different words.") else i18n.t("panel.section.after_indexing", "Chats appear after indexing."))
			card("card:noresults", {icon = "search", title = title, body = body, buttons = buttons})
		end
	end
	s.rows, s.order = rows, order
	s.page = math.min(s.page, math.max(0, math.ceil(#order / PAGE) - 1))
	if s.sel and not rows[s.sel] then
		s.sel = nil
		local idx = math.max(1, math.min(old_index or 1, #order))
		for i = idx, #order do if navigable(rows[order[i]]) then s.sel = order[i]; break end end
		if not s.sel then for i = idx - 1, 1, -1 do if navigable(rows[order[i]]) then s.sel = order[i]; break end end end
		if s.sel then s.page = math.floor(((table.find(order, s.sel) or 1) - 1) / PAGE) end
	end
end

-- Requests -------------------------------------------------------------------------------

local reload: (any) -> ()
local action: (any, string, string?) -> ()
local end_launch_wait: (any) -> ()
local follow_preview: (any) -> ()

-- Launch waiting: New chat reports a stage and a deadline instead of going quiet ------
local LAUNCH_TIMEOUT = {["launch-plan"] = 15000, harnesses = 65000}

local function clear_launch_claim(s: any)
	local claim = s.launch_claim
	s.launch_claim = nil
	if not claim then return end
	if claim.timer then pcall(function() claim.timer:cancel() end) end
	pcall(tern.kv.set, claim.key, nil)
end

end_launch_wait = function(s: any)
	for _, timer in s.launch_timers or {} do pcall(function() timer:cancel() end) end
	s.launch_timers = nil
	s.launch_wait_seq = (s.launch_wait_seq or 0) + 1
	s.launch_pending = false
	s.launch_slow = false
	s.launch_phase = nil
	-- The picker's subtitle is the only line a loading sheet shows.
	local p = s.launch_picker
	if p and p.subtitle_backup then p.subtitle = p.subtitle_backup; p.subtitle_backup = nil end
	s.launch_picker = nil
end

cancel_flow = function(s: any)
	s.flow = (s.flow or 0) + 1
	s.picker = nil; s.menu = nil; s.confirm = nil; s.pending_plan = nil; s.batch = nil
	end_launch_wait(s)
	clear_launch_claim(s)
end

-- A picker names its own stage; the panel banner names the launch itself.
local function wait_text(s: any, in_picker: boolean): string
	if s.launch_slow then return i18n.t("panel.launch.still_preparing", "Still preparing. You can cancel and retry.") end
	if not in_picker then return i18n.t("panel.launch.preparing_new_chat", "Preparing new chat…") end
	return if s.launch_phase == "harnesses" then i18n.t("panel.launch.checking_tools", "Checking installed tools…") else i18n.t("panel.launch.preparing", "Preparing launch…")
end

local function launch_timeout_text(): string
	return i18n.t("panel.launch.timed_out", "Preparing new chat timed out. Retry or choose another tool.")
end

local function begin_launch_wait(s: any, phase: string)
	end_launch_wait(s)
	local seq = s.launch_wait_seq
	s.launch_pending = true
	s.launch_slow = false
	s.launch_phase = phase
	-- A new attempt supersedes the banner of the last one.
	s.error = nil; s.error_reload = false
	if s.picker then
		s.launch_picker = s.picker
		s.picker.subtitle_backup = s.picker.subtitle
		s.picker.subtitle = wait_text(s, true)
	end
	local function current(): boolean return live(s) and s.launch_pending and s.launch_wait_seq == seq end
	s.launch_timers = {
		tern.timer(5000, function()
			if not current() then return end
			s.launch_slow = true
			if s.picker then s.picker.subtitle = wait_text(s, true) end
			s.cx:render()
		end),
		tern.timer(LAUNCH_TIMEOUT[phase], function()
			if not current() then return end
			local p = s.picker
			local text = launch_timeout_text()
			cancel_flow(s)
			-- Verified tools remain actionable after a plan timeout; survey seeds never do.
			if p then
				p.state = if p.data and p.data.verified then "ready" else "error"
				p.message = text
				for _, a in p.actions do if a.id == "retry-harnesses" then a.disabled = false end end
				s.picker = p; picker.settle(p)
			else s.error = text; s.error_reload = false end
			toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), text)
			s.cx:render()
		end),
	}
	s.cx:render()
end

local function request(s: any, payload: any, cb: (any) -> (), channel: string?, on_err: ((string) -> ())?)
	local key = channel or "request"
	s.tokens[key] = (s.tokens[key] or 0) + 1
	local token = s.tokens[key]
	local mode, flow = s.mode, s.flow or 0
	local function current(): boolean
		return live(s) and s.tokens[key] == token and s.mode == mode and (s.flow or 0) == flow
	end
	workspace.request(payload, function(data, err)
		if not live(s) or s.tokens[key] ~= token then return end
		if key ~= "mutation" and (s.mode ~= mode or (s.flow or 0) ~= flow) then s.cx:render(); return end
		if err then
			if key == "mutation" then s.busy = false end
			if on_err then on_err(err) else s.error = err; s.error_reload = false end
		else cb(data) end
		s.cx:render()
	end, if key == "launch" or key == "harnesses" then current else nil)
end
local function mutate(s: any, payload: any, done: ((any) -> ())?, on_err: ((string) -> ())?)
	if s.busy then return end
	local conf, p = s.confirm, s.picker
	local verb = if payload.op == "projects-remove" then i18n.t("panel.mutate.removing", "Removing…")
		else i18n.t("common.saving", "Saving…")
	s.busy = true; s.busy_label = verb
	if conf then conf.error = nil end
	if p then p.message = nil; p.busy_label = verb end
	request(s, payload, function(data)
		s.busy = false; s.busy_label = nil; s.error = nil
		if done then done(data) else toast(s, "success", i18n.t("panel.mutate.changes_saved", "Changes saved")) end
		reload(s)
	end, "mutation", function(err)
		s.busy_label = nil
		if conf and s.confirm == conf then conf.error = fmt.error(err)
		elseif p and s.picker == p then p.message = fmt.error(err)
		elseif s.batch then s.batch.error = fmt.error(err)
		else s.error = err; s.error_reload = false end
		toast(s, "error", i18n.t("panel.mutate.change_failed", "Couldn't complete the change"), fmt.error(err))
		if on_err then on_err(err) end
	end)
end
reload = function(s: any)
	s.revision = workspace.revision()
	s.gen += 1
	local gen = s.gen
	local function accept(data: any, err: string?)
		if not live(s) or s.gen ~= gen then return end
		local key = recent_key(s)
		s.loading = false
		if err then
			s.error = err; s.error_reload = true
			if s.mode == "projects" and s.recent_pending == key then
				s.recent, s.recent_scope = {}, nil
				s.recent_error = key; s.recent_pending = nil; rebuild(s)
			end
		else
			s.error = nil; s.loaded = true
			if s.mode == "search" then s.results = data.sessions or {}; s.total = data.total or 0
			else
				s.projects = data.projects or {}; s.pinned = data.pinned or {}; s.settings = data.settings or s.settings
				project_pins.sync(s)
				s.local_projects = nil
				s.has_membership = s.full_snapshot
				-- Only this scope's answer may replace its rows; a stale or mismatched reply is dropped.
				if s.mode == "projects" and s.recent_pending == key then
					s.recent = data.recent or {}; s.recent_scope = key; s.recent_error = nil; s.recent_pending = nil
				end
			end
			rebuild(s)
			if s.search_edge and s.mode == "search" then
				s.sel = s.order[if s.search_edge == "last" then #s.order else 1]
				s.search_edge = nil
			end
			-- A rebuild or page change can move the selection without input; the drawer follows it.
			follow_preview(s)
		end
		s.cx:render()
	end
	s.loading = true
	if s.mode == "search" then
		workspace.request({op = "snapshot", view = "mine", per = 0, recent = 0}, function(data, err)
			if not live(s) or s.gen ~= gen or err or not data then return end
			s.settings = data.settings or s.settings
			s.project_list = data.projects or {}
			if s.project_id then
				local found = false
				for _, p in s.project_list do if tostring(p.id) == s.project_id then found = true; s.project_label = p.name end end
				if not found then s.project_id = nil; s.project_label = nil; s.search_cwd = nil; s.offset = 0; reload(s); return end
			end
			s.cx:render()
		end)
		workspace.request({op = "query", scope = s.scope, cwd = s.search_cwd or s.ctx_cwd, sort = s.sort,
			limit = SEARCH_PAGE, offset = s.offset, q = s.query.text, project_id = s.project_id}, accept, function()
			return live(s) and s.gen == gen
		end)
	else
		local key = recent_key(s)
		if s.recent_scope ~= key then
			-- Never show the previous scope's chats under the new scope while its snapshot runs; dropping the
			-- cached scope keeps the rows "loading" until this scope's own answer lands.
			s.recent, s.recent_error, s.recent_scope = {}, nil, nil
			rebuild(s)
		end
		s.recent_pending = if s.mode == "projects" then key else nil
		-- An open pane can predate any fixed “most recent” cutoff. Fetch the
		-- complete membership only when we need to match panes or show history.
		s.full_snapshot = s.mode == "projects" and (#s.live > 0 or next(s.history) ~= nil)
		local payload: any = {op = "snapshot", view = "mine", per = if s.full_snapshot then -1 else 0, recent = if s.activity then 15 else 0}
		if s.activity and s.recent_filter == "folder" then payload.recent_cwd = s.ctx_cwd end
		workspace.request(payload, accept)
	end
end
local function trim_text(text: any): string
	local out = string.gsub(tostring(text or ""), "^%s+", "")
	return string.gsub(out, "%s+$", "")
end
local function has_active_live(s: any): boolean
	for _, row in s.live or {} do
		if sv.live_active(row) then return true end
	end
	return false
end
local open_new_chat_picker: (any, boolean, string?) -> ()
local function index_chats(s: any, force: boolean?)
	if not live(s) then return end
	if s.indexing then
		if force then s.scan_again = true end
		return
	end
	s.indexing = true
	workspace.scan(function(_, err)
		if not live(s) then return end
		s.indexing = false
		if s.scan_again then s.scan_again = nil; index_chats(s, true); return end
		if err then s.error = err; s.error_reload = true; s.cx:render() else reload(s) end
	end, s.live, force)
end

-- Coalesce startup events on the existing shown-panel tick. Don't consume a
-- change while an older index/snapshot is in flight, or rescan on heartbeats.
local function index_new_chats(s: any)
	if s.mode ~= "projects" or s.indexing or s.loading then return end
	local previous = s.checked_starts
	s.checked_starts = s.starting
	if previous == s.starting then return end
	for id, pane in s.starting do
		local old = previous and previous[id]
		if (pane.omp_session_file and (not old or old.omp_session_file ~= pane.omp_session_file))
			or (sv.live_active(pane) ~= (old ~= nil and sv.live_active(old)))
			or (pane.last and not (old and old.last)) then
			index_chats(s)
			return
		end
	end
end
local function refresh(s: any, automatic: boolean?)
	-- The window answers with the followed shell's folder (see lib/follow-cwd).
	s.refreshed_at = os.time()
	s.cx:open("tern-projects://follow?")
	-- A shell can start a chat without creating a pane. Explicit Refresh
	-- requests its current state even when a window already owns the list.
	if not automatic or not s.live_owner then s.cx:open("tern-projects://live?") end
	reload(s)
	index_chats(s, not automatic)
end
-- Open dialogs, menus and the Recents page stay; only lists scoped to the folder reload.
local function follow_cwd(s: any, cwd: any): boolean
	if type(cwd) ~= "string" or cwd == "" or cwd == s.ctx_cwd then return false end
	s.ctx_cwd = cwd
	if s.mode == "projects" and s.activity and s.recent_filter == "folder" then
		-- The old folder's chats leave the list: drop their selection (which would move the page to a
		-- neighbor) and their row menu (whose actions would find no row).
		if s.sel and string.sub(s.sel, 1, 7) == "recent:" then s.sel = nil end
		if s.menu and s.menu.target and string.sub(s.menu.target, 1, 7) == "recent:" then s.menu = nil end
		reload(s)
	elseif s.mode == "search" and s.scope ~= "all" and not s.search_cwd then s.offset = 0; s.page = 0; reload(s) end
	return true
end
local PLACEMENT_KEYS = {
	["new-chat-placement"] = "new-chat-placement:v1",
	["resume-placement"] = "resume-placement:v1",
}
type ChatPlacement = chat_launch.Placement | "window"
local function placement_label(placement: ChatPlacement): string
	local defaults: {[ChatPlacement]: string} = {
		tab = "New tab", right = "Split right", down = "Split down", window = "New window",
	}
	return i18n.t("panel.placement." .. placement, defaults[placement])
end
local function placement_items(): {any}
	return {
		{id = "tab", label = placement_label("tab")},
		{id = "right", label = placement_label("right")},
		{id = "down", label = placement_label("down")},
		{id = "window", label = placement_label("window"), detail = i18n.t("panel.picker.placement_local_detail", "On the local desktop")},
	}
end
local function chat_placement(kind: string): ChatPlacement
	local ok, value = pcall(tern.kv.get, PLACEMENT_KEYS[kind])
	if ok then
		if value == "tab" or value == "right" or value == "down" or value == "window" then return value end
		-- The previous Resume setting stored right splits as "split".
		if kind == "resume-placement" and value == "split" then return "right" end
	end
	return if kind == "new-chat-placement" then "right" else "tab"
end
-- Longest directory match wins when a subfolder is itself a saved project.
local function project_roots(s: any, id: string, cwd: string): {[string]: boolean}
	local roots = {}
	for path, owner in local_projects(s) do roots[path] = owner == id end
	roots[fmt.path_key(cwd) .. "/"] = true
	return roots
end
local function open_chat(s: any, cwd: string, command: string, kind: "new" | "resume", project_id: string?)
	if not live(s) then return end
	if cwd == "" or string.find(cwd, "[%z\r\n]") or string.find(command, "[%z\r\n]") then
		toast(s, "error", i18n.t("window.toast.invalid_launch", "Invalid chat launch"), i18n.t("panel.launch.invalid_body", "The working directory or command is missing or invalid."))
		return
	end
	clear_launch_claim(s)
	local placement = if project_id then "project" else chat_placement(if kind == "new" then "new-chat-placement" else "resume-placement")
	local resuming = kind == "resume"
	local function open_in_window()
		if not live(s) then return end
		-- A CLI attempt may have timed out; authorize the window with a fresh lifetime.
		clear_launch_claim(s)
		launch_nonce += 1
		local created = os.time()
		local nonce = tostring(created) .. "-" .. tostring(tern.now()) .. "-" .. tostring(s.cx.pane) .. "-" .. tostring(launch_nonce)
		local key = "launch:" .. nonce
		local ok, err = pcall(tern.kv.set, key, {
			pane = s.cx.pane, cwd = cwd, command = command, placement = placement, resuming = resuming, created = created,
			project_id = project_id, roots = if project_id then project_roots(s, project_id, cwd) else nil,
		})
		if not ok then s.error = i18n.t("panel.launch.auth_failed", "Cannot authorize chat launch: {err}", { err = tostring(err) }); s.cx:render(); return end
		local claim: any = {key = key}
		s.launch_claim = claim
		claim.timer = tern.timer(LAUNCH_CLAIM_LIFETIME * 1000, function()
			if s.launch_claim == claim then clear_launch_claim(s) end
		end)
		if project_id then s.expanded["project:" .. project_id] = true end
		local opened, failure = pcall(function() s.cx:open("tern-projects://launch?n=" .. fmt.pct(nonce)) end)
		if not opened then clear_launch_claim(s); s.error = i18n.t("panel.launch.open_link_failed", "Cannot open chat launch: {err}", { err = tostring(failure) }); s.cx:render() end
	end
	if placement == "project" or placement == "window" then open_in_window()
	else chat_launch.open(s.cx.pane, cwd, command, placement, resuming, function() return live(s) end, open_in_window) end
end
-- A custom OMP wrapper (for example `omp-astra`) selected as the default also
-- resumes OMP chats, so wrapper overlays and profiles are not silently dropped.
local function resume_command(s: any, chat: any): string?
	local command = chat.resume and chat.resume.command
	if type(command) ~= "string" or command == "" then return command end
	if chat.agent == "omp" and string.sub(command, 1, 4) == "omp " then
		local default = s.settings.default_harness
		local id = if type(default) == "string" then string.match(default, "^custom:(.+)$") else nil
		local list = if type(s.settings.custom_commands) == "table" then s.settings.custom_commands else {}
		local custom_command
		for _, c in list do if id and c.id == id then custom_command = c.command; break end end
		if type(custom_command) == "string" and custom_command ~= "" then
			local token = string.match(custom_command, "^%S+") or ""
			local base = string.match(token, "([^/\\]+)$") or token
			if string.find(base, "^omp") then
				return custom_command .. string.sub(command, 4)
			end
		end
	end
	return command
end
local function acknowledge_chat(s: any, chat: any)
	if chat.unread then
		mutate(s, {op = "chat-update", uid = chat.uid, unread = false}, function() chat.unread = false end)
	end
end
local function resume(s: any, chat: any)
	local r = chat.resume
	if not r then
		toast(s, "error", i18n.t("panel.resume.failed", "Couldn't resume chat"), i18n.t("panel.resume.invalid", "The session path or ID cannot be safely passed to the shell."))
		return
	end
	if r.command and r.command ~= "" then
		open_chat(s, chat.cwd or "", resume_command(s, chat) or r.command, "resume")
		acknowledge_chat(s, chat)
	end
end
-- Seconds an Open chats list stays with the window that published it after its last message.
local LIVE_LEASE = 15
-- Every window attached to this host publishes its own Open chats list here, and this pane has one view
-- for all of them: keep to one window's list. A window on this machine wins over remote ones; the
-- others take over once it stops publishing.
local function accept_live(s: any, data: any): boolean
	local now, owner, here = os.time(), s.live_owner, data.here == true
	if owner and owner.window ~= data.window and now - owner.at < LIVE_LEASE and (owner.here or not here) then return false end
	s.live_owner = {window = data.window, here = here, at = now}
	s.live = data.agents or {}
	for _, row in s.live do row.window = data.window end
	s.live_index = sv.index_live(s.live)
	if s.dock_key then
		local row = s.rows[s.dock_key]
		if not row or sv.open_pane(s.live_index, row.ref) then s.dock_key = nil end
	end
	return true
end
-- Ask the clicking window to focus or mark a live row. Its pane id belongs to the window that listed it;
-- the offset from this panel, or folder and title on another machine, let any other window find the chat.
local function open_live(s: any, route: string, row: any)
	if route == "focus" then s.dock_key = nil end
	local url = "tern-projects://" .. route .. "?pane=" .. tostring(row.pane)
	if row.window then
		url ..= "&window=" .. fmt.pct(row.window) .. "&cwd=" .. fmt.pct(row.cwd or "") .. "&title=" .. fmt.pct(row.title or "")
		if row.offset then url ..= "&offset=" .. tostring(row.offset) end
	end
	s.cx:open(url)
end
-- A click on history only opens the inspector. Explicit resume, double-click
-- and Enter share the same live-pane check to avoid a second writer.
local function open_chat_row(s: any, chat: any, inspect_key: string?)
	s.dock_key = nil
	local pane = if s.live_index then sv.open_pane(s.live_index, chat) else nil
	if pane then
		s.preview = nil
		open_live(s, "focus", pane)
		acknowledge_chat(s, chat)
	elseif inspect_key then
		if not s.preview then s.dock_key = inspect_key end
	else
		resume(s, chat)
	end
end
local function copy(s: any, text: string, what: string)
	if text == "" then return end
	s.cx:copy(text)
	toast(s, "success", i18n.t("panel.resume.copied", "Copied {what}", { what = what }))
end

-- Chat preview -------------------------------------------------------------------------------
-- A read-only drawer over the lower part of the panel; while open it follows the selection.
local PREVIEW_DELAY = 150 -- ms; arrowing through the list fetches only the chat it settles on
local function preview_title(title: any): string
	return if type(title) == "string" and title ~= "" then title else i18n.t("panel.preview.title", "Chat preview")
end
-- One transcript request per panel: while it runs, only the newest wanted chat is remembered and
-- fetched when the answer lands. The drawer keeps the chat it shows until a new transcript arrives.
local function fetch_preview(s: any)
	local p = s.preview
	if s.preview_busy or not p.pending then return end
	local chat = p.pending
	p.pending = nil
	-- The panel owns the slot: an answer for a drawer closed meanwhile still frees it.
	s.preview_busy = true
	p.seq += 1
	local seq = p.seq
	workspace.request({op = "transcript", uid = chat.uid}, function(data, err)
		if not live(s) then return end
		s.preview_busy = false
		-- A cleared drawer or a newer wanted chat drops this answer; seq also drops reopened ones.
		if s.preview == p and p.seq == seq and p.want == chat.uid then
			local ok = err == nil and type(data) == "table" and type(data.turns) == "table"
			p.agent = chat.agent
			local resolved_title = if ok and type(data.title) == "string" and data.title ~= "" then data.title else chat.title
			p.has_custom_title = type(resolved_title) == "string" and resolved_title ~= ""
			p.no_selection = false
			p.title = preview_title(resolved_title)
			p.data = if ok then data else nil
			p.error = if ok then nil else (err or i18n.t("panel.preview.no_transcript", "No readable messages in this session."))
			p.hint = nil
			if ok then acknowledge_chat(s, chat) end
			s.cx:render()
		end
		if s.preview and s.preview.pending then fetch_preview(s) end
	end)
end
local function load_preview(s: any, chat: any, delay: number?)
	local p = s.preview
	p.pending = chat
	p.want = chat.uid
	p.no_selection = false
	p.hint = nil
	if delay then
		tern.timer(delay, function()
			if not live(s) or s.preview ~= p or p.pending ~= chat then return end
			fetch_preview(s)
		end)
	else
		fetch_preview(s)
	end
end
local function close_preview(s: any)
	s.preview = nil
end
-- The drawer no longer shows a chat: drop what it shows and anything still on its way.
local function clear_preview(s: any)
	local p = s.preview
	if not p or (p.want == nil and p.pending == nil and p.data == nil and p.error == nil) then return end
	p.seq += 1
	p.want = nil
	p.pending = nil
	p.data = nil
	p.error = nil
	p.agent = nil
	p.has_custom_title = false
	p.no_selection = true
	p.title = preview_title(nil)
	p.hint = i18n.t("panel.preview.no_chat_selected", "No chat selected.")
end
-- Space, the dock button and the menu open the drawer on `chat`, or close it when it already shows that chat.
local function toggle_preview(s: any, chat: any)
	if s.preview and s.preview.want == chat.uid then close_preview(s); return end
	if not s.preview then
		s.dock_key = nil
		-- Opening shrinks the list; bring the selected row back into view above the drawer.
		s.preview = {seq = 0, title = preview_title(chat.title), has_custom_title = type(chat.title) == "string" and chat.title ~= "", no_selection = false, agent = chat.agent, reveal = true}
		local p = s.preview
		tern.timer(50, function()
			if not live(s) or s.preview ~= p then return end
			p.reveal = nil
			s.cx:render()
		end)
	end
	load_preview(s, chat)
end
follow_preview = function(s: any)
	if s.dock_key ~= s.sel then s.dock_key = nil end
	if not s.preview then return end
	local row = s.rows[s.sel or ""]
	-- A project row or no selection at all leaves nothing to follow: stale text must not stay.
	if not row or row.kind ~= "session" then clear_preview(s); return end
	if row.ref.uid == s.preview.want then return end
	load_preview(s, row.ref, PREVIEW_DELAY)
end

-- Project editor -------------------------------------------------------------------------

local function focus_editor_field(s: any)
	local d = s.editor
	if not d then return end
	if d.browser then return end
	s.cx:frame({{"focus", if d.focus == "name" then NAME_FIELD else NULL}})
end
local function open_editor(s: any, p: any?)
	cancel_flow(s)
	s.editor = editor.new(p)
	local draft = s.editor
	if not p and s.ctx_cwd ~= "" then
		request(s, {op = "resolve-folder", path = s.ctx_cwd}, function(data)
			if s.editor == draft and #draft.folders == 0 then editor.add_folder(draft, data.path) end
		end, "prefill", function() end)
	end
	s.cx:render(); focus_editor_field(s)
end
-- Lists `path` (typed text when nil). `opts.filter` keeps a partial name filter; otherwise the
-- field is rewritten to the listed folder followed by "/".
local function browse(s: any, path: string?, opts: any?)
	local d = s.editor
	if not d or not d.browser then return end
	local b = d.browser
	local o = opts or {}
	b.gen += 1
	local gen, text = b.gen, path or b.picker.query.text
	if text == "" then text = if s.ctx_cwd ~= "" then s.ctx_cwd else "~" end
	b.busy = true
	editor.sync_browser(d)
	workspace.request({op = "folders", path = text, cwd = s.ctx_cwd, offset = 0, limit = 100}, function(data, err)
		if not live(s) or s.editor ~= d or d.browser ~= b or b.gen ~= gen then return end
		b.busy = false
		if err then
			b.error = fmt.error(err)
			b.entries = {}; b.total = 0; b.parent = nil; b.listing = nil
		else
			b.error = nil; b.loaded = true
			b.listing = data.path
			b.parent = if type(data.parent) == "string" then data.parent else nil
			b.entries = data.entries or {}; b.total = data.total or 0
			b.picker.selected = nil
			if o.filter then b.filter = o.filter else
				b.filter = ""
				local shown = editor.display_dir(data.path)
				b.picker.query_all = false
				tf.set(b.picker.query, if string.sub(shown, -1) == "/" then shown else shown .. "/")
			end
		end
		editor.sync_browser(d)
		s.cx:render()
	end)
	s.cx:render()
end
local function browse_more(s: any)
	local d = s.editor
	local b = d and d.browser
	if not b or not b.listing or b.busy then return end
	local gen, offset = b.gen, #b.entries
	b.busy = true
	workspace.request({op = "folders", path = b.listing, cwd = s.ctx_cwd, offset = offset, limit = 100}, function(data, err)
		if not live(s) or s.editor ~= d or d.browser ~= b or b.gen ~= gen then return end
		b.busy = false
		if err then b.error = err else
			for _, e in data.entries or {} do table.insert(b.entries, e) end
			b.total = data.total or b.total
		end
		editor.sync_browser(d)
		s.cx:render()
	end)
end
-- The field changed: filter the listed folder, or list the folder the text now names.
local function browser_query(s: any)
	local d = s.editor
	local b = d and d.browser
	if not b then return end
	local dir, base = editor.split(b.picker.query.text)
	b.error = nil
	if dir == nil or editor.is_listing(b, dir) then
		b.filter = base
		b.gen += 1; b.busy = false
		editor.sync_browser(d)
		return
	end
	b.filter = base
	b.gen += 1
	-- The text now names a different folder: no old row may authorize acceptance.
	b.busy = true; b.target = nil
	editor.sync_browser(d)
	local gen = b.gen
	tern.timer(140, function()
		if live(s) and s.editor == d and d.browser == b and b.gen == gen then browse(s, dir, {filter = base}) end
	end)
end
local launch_plan: (any, string, boolean) -> ()
local harness_picker: (any, string, boolean?) -> ()
local custom_commands_picker: (any) -> ()
local custom_command_picker: (any, string?, string?, boolean?) -> ()
local start_launch: (any, boolean, boolean?) -> ()
local editor_intent: (any, string?, string?) -> ()

local function add_project_folder(s: any, target: string)
	-- Picking a listed folder again should reveal it rather than make a duplicate.
	for _, project in s.projects do
		local paths = project.folders
		if paths and #paths == 1 and fmt.path_key(paths[1]) == fmt.path_key(target) then
			local key = project_key(project)
			s.editor = nil
			s.sel, s.expanded[key] = key, true
			rebuild(s)
			s.page = math.floor(((table.find(s.order, key) or 1) - 1) / PAGE)
			s.cx:frame({{"focus", NULL}})
			return
		end
	end
	s.editor = editor.new(nil)
	s.editor.quick_create = true
	editor.add_folder(s.editor, target)
	editor_intent(s, "save", nil)
end

local function choose_project_folder(s: any)
	cancel_flow(s)
	local start = if s.ctx_cwd ~= "" then s.ctx_cwd else nil
	s.editor = editor.new(nil)
	s.editor.quick_create = true
	-- Offer the current folder, but leave the input empty for a pasted absolute path.
	editor.open_browser(s.editor, nil)
	browse(s, start, {filter = ""})
	s.cx:frame({{"focus", PATH_FIELD}})
end

local function browser_intent(s: any, intent: string?, value: string?)
	local d = s.editor
	if not d or not d.browser or not intent then return end
	local b = d.browser
	if intent == "close" then
		d.browser = nil
		if d.launch_only or d.quick_create then s.editor = nil end
		s.cx:render(); focus_editor_field(s)
	elseif intent == "open" or intent == "complete" then browse(s, value)
	elseif intent == "browse" then browse(s, nil)
	elseif intent == "query" then browser_query(s)
	elseif intent == "more" then browse_more(s)
	elseif intent == "add" then
		local target = b.target
		if not target or b.busy then return end
		if d.launch_only then
			s.launch_target = {cwd = target, label = fmt.basename(fmt.path(target))}
			s.editor = nil
			start_launch(s, d.choose_harness == true)
			return
		end
		if d.quick_create then add_project_folder(s, target); return end
		if table.find(d.folders, target) then return end
		editor.add_folder(d, target)
		d.browser = nil; d.focus = "add-folder"
		s.cx:render(); focus_editor_field(s)
	end
end
editor_intent = function(s: any, intent: string?, value: string?)
	local d = s.editor
	if not d or not intent then return end
	if intent == "focus" then focus_editor_field(s); return end
	if intent == "cancel" then s.editor = nil; s.tokens.prefill = (s.tokens.prefill or 0) + 1; s.cx:frame({{"focus", NULL}}); return end
	if intent == "browse" then
		-- Start beside the primary local folder: related folders usually share its parent.
		local folder = d.folders[1]
		local start = if folder then editor.split(folder) or folder else nil
		editor.open_browser(d, start)
		browse(s, start)
		s.cx:frame({{"focus", PATH_FIELD}})
		return
	end
	if intent == "save" then
		if s.busy then return end
		d.attempted = true
		if not editor.valid(d) then d.quick_create = nil; focus_editor_field(s); return end
		s.busy = true; s.busy_label = i18n.t("common.saving", "Saving…"); d.error = nil
		workspace.request({op = "project-save", id = d.id, name = d.name.text, icon = d.icon, folders = (tern.json :: any).array(d.folders), cwd = s.ctx_cwd}, function(data, err)
			if not live(s) then return end
			s.busy = false; s.busy_label = nil
			if s.editor ~= d then
				if err then toast(s, "error", i18n.t("panel.project.save_failed", "Couldn't save project"), fmt.error(err))
				else toast(s, "success", i18n.t("panel.project.saved", "Saved {name}", { name = d.name.text })) end
				reload(s); return
			end
			if err and d.quick_create then
				s.editor = nil
				toast(s, "error", i18n.t("panel.project.save_failed", "Couldn't save project"), fmt.error(err))
			elseif err then d.error = fmt.error(err)
			else
				s.editor = nil
			s.mode = "projects"
				local p = data and data.project
				if p then
					local key = "project:" .. tostring(p.id); s.sel = key; s.expanded[key] = true
				else s.sel = nil end
				toast(s, "success", if d.id then i18n.t("panel.project.saved", "Saved {name}", { name = d.name.text }) else i18n.t("panel.project.created", "Created {name}", { name = d.name.text }))
				s.cx:frame({{"focus", NULL}})
				reload(s)
			end
			s.cx:render()
		end)
		return
	end
	-- Form controls ("icon", "primary", "remove-folder", "add-folder", ...)
	local next = editor.action(d, intent, value)
	if next then editor_intent(s, next, nil) else focus_editor_field(s) end
end

-- Pickers --------------------------------------------------------------------------------

local function open_picker(s: any, spec: any)
	cancel_flow(s)
	s.picker = picker.new(spec)
	s.cx:frame({{"focus", NULL}})
end
local function open_local_new_chat(s: any, choose: boolean)
	cancel_flow(s)
	s.editor = editor.new({name = "", folders = {}})
	s.editor.launch_only = true; s.editor.choose_harness = choose
	editor.open_browser(s.editor, nil)
	browse(s, nil)
	s.cx:frame({{"focus", PATH_FIELD}})
end
local builders = {}
function builders.new_chat_items(s: any, suggested: string?): {any}
	local items: {any} = {}
	if type(suggested) == "string" and suggested ~= "" then
		table.insert(items, {id = "suggested", label = i18n.t("panel.bar.this_folder", "This folder"), detail = fmt.path(suggested), title = suggested, icon = "folder", group = i18n.t("panel.picker.local_group", "Local"), data = {cwd = suggested}})
	end
	table.insert(items, {
		id = "local", label = if type(suggested) == "string" and suggested ~= "" then i18n.t("panel.picker.choose_another_folder", "Choose another folder…") else i18n.t("panel.picker.choose_folder", "Choose a folder…"),
		detail = i18n.t("panel.picker.browse_local", "Browse folders on this computer"), icon = "folder", group = i18n.t("panel.picker.local_group", "Local"),
	})
	return items
end
function builders.open_chats_items(chats: {any}): {any}
	local items = {}
	for _, c in chats or {} do
		if type(c) == "table" and type(c.pane) == "number" then
			local state = c.state or "idle"
			local icon = if state == "working" then "activity" elseif state == "waiting_input" then "clock" elseif state == "failed" then "x-circle" elseif state == "done" then "check" elseif state == "exited" then "x" else "terminal"
			local parts = {}
			if type(c.cwd) == "string" and c.cwd ~= "" then table.insert(parts, fmt.path(c.cwd)) end
			local state_text = if state == "working" then i18n.t("state.working", "Working") elseif state == "waiting_input" then i18n.t("state.waiting_input", "Needs you") elseif state == "done" then i18n.t("state.done", "Done") elseif state == "failed" then i18n.t("state.failed", "Failed") elseif state == "exited" then i18n.t("state.exited", "Exited") else nil
			if state_text then table.insert(parts, state_text) end
			local title = if type(c.title) == "string" and c.title ~= "" then c.title else fmt.basename(c.cwd or "")
			table.insert(items, {id = tostring(c.pane), label = if title ~= "" then title else i18n.t("panel.picker.chat_fallback", "Chat {pane}", { pane = c.pane }), detail = table.concat(parts, " · "), icon = icon, data = c})
		end
	end
	return items
end
open_new_chat_picker = function(s: any, choose: boolean, suggested: string?)
	s.picker = picker.new({
		kind = "new-chat", title = i18n.t("panel.bar.new_chat", "New chat"), subtitle = i18n.t("panel.picker.new_chat_subtitle", "Choose where this chat runs"),
		icon = "pen", noun = i18n.t("panel.picker.place_noun", "places"), search = true, placeholder = i18n.t("panel.picker.filter_places", "Filter places"),
		state = "ready", items = builders.new_chat_items(s, suggested),
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}},
		data = {choose = choose, suggested = suggested},
	})
	s.cx:frame({{"focus", NULL}})
end
local function open_open_chats_picker(s: any, chats: {any})
	s.picker = picker.new({
		kind = "open-chats", title = i18n.t("panel.section.open_chats", "Open chats"), subtitle = i18n.t("panel.picker.open_chats_subtitle", "Switch to a chat running in a Tern tab"),
		icon = "activity", noun = i18n.t("panel.picker.open_chats_noun", "open chats"), search = true, placeholder = i18n.t("panel.picker.filter_open_chats", "Filter open chats"),
		state = "ready", items = builders.open_chats_items(chats), empty = i18n.t("panel.picker.open_chats_empty", "No open chats in this window."),
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.focus_chat", "Focus chat"), keys = {"enter"}, primary = true}},
		data = {chats = chats},
	})
	s.cx:frame({{"focus", NULL}})
end
local function project_items(projects: any, current: string?): {any}
	local names: {[string]: number} = {}
	for _, p in projects do names[p.name] = (names[p.name] or 0) + 1 end
	local out = {}
	for _, p in projects do
		local folders = p.folders or {}
		local detail = if names[p.name] > 1 and folders[1] then fmt.path(folders[1]) else i18n.plural("panel.bar.chat_count", p.count or 0, "{count} chat", "{count} chats")
		table.insert(out, {id = tostring(p.id), label = p.name, detail = detail, icon = p.icon or "folder", group = i18n.t("panel.section.projects", "Projects")})
	end
	return out
end
local function load_projects(s: any, p: any)
	request(s, {op = "snapshot", view = "mine", per = 0, recent = 0}, function(data)
		if s.picker ~= p then return end
		s.project_list = data.projects or {}
		local items = builders.filter_prefix()
		for _, it in project_items(s.project_list, nil) do table.insert(items, it) end
		p.items = items; p.state = "ready"
		picker.settle(p)
	end, "choices", function(err) if s.picker == p then p.state = "error"; p.message = fmt.error(err) end end)
end
function builders.filter_prefix(): {any}
	return {{id = "all", label = i18n.t("panel.bar.all_projects", "All projects"), detail = i18n.t("panel.picker.no_project_filter", "No project filter"), icon = "layers"}}
end
local function filter_picker(s: any)
	local prefix = builders.filter_prefix()
	local current = s.project_id or "all"
	open_picker(s, {kind = "filter", title = i18n.t("panel.picker.filter_title", "Filter by project"), subtitle = i18n.t("panel.picker.filter_subtitle", "Search within a named project"), icon = "funnel", noun = i18n.t("panel.picker.move_noun", "projects"), search = true, placeholder = i18n.t("panel.picker.filter_projects", "Filter projects"), state = "loading", items = prefix, current = {current}, selected = current,
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.filter_btn", "Filter"), keys = {"enter"}, primary = true}}})
	load_projects(s, s.picker)
end
local function launch_label(s: any): string?
	local t = s.launch_target
	return t and t.label
end
local function custom_commands(s: any): {any}
	if type(s.settings.custom_commands) == "table" then return s.settings.custom_commands end
	return {}
end
local function custom_command_by_id(s: any, id: string): any?
	for _, c in custom_commands(s) do if c.id == id then return c end end
end
local function custom_for_harness(s: any, harness: string): any?
	local id = string.match(harness, "^custom:(.+)$")
	if id then return custom_command_by_id(s, id) end
end
local function harness_label(s: any, harness: string): string
	if harness == "terminal" then return i18n.t("agent.terminal", "Terminal") end
	local c = custom_for_harness(s, harness)
	if c then return c.name or c.command or i18n.t("agent.custom", "Custom command") end
	return fmt.agent_label(harness)
end
local function custom_command_name(text: string): string
	local quoted = string.match(text, '^"([^"]+)"') or string.match(text, "^'([^']+)'")
	local token = quoted or string.match(text, "^%S+") or text
	return fmt.basename(token)
end
local function custom_command_id(commands: {any}, base: string): string
	local slug = string.gsub(string.lower(base), "[^a-z0-9._-]+", "-")
	slug = string.gsub(slug, "^%-+", "")
	slug = string.gsub(slug, "%-+$", "")
	if slug == "" then slug = "command" end
	local used = {}
	for _, c in commands do used[c.id] = true end
	local id, n = slug, 1
	while used[id] do n += 1; id = slug .. "-" .. tostring(n) end
	return id
end
function builders.default_unavailable_text(s: any): string?
	local spec = s.default_unavailable
	if type(spec) == "string" then return spec end
	if type(spec) ~= "table" then return nil end
	if spec.kind == "missing_custom" then
		return i18n.t("panel.harness.custom_missing_banner", "That custom command is missing. Choose another or add one under Default harness.")
	elseif spec.kind == "unavailable" then
		return i18n.t("panel.launch.default_unavailable", "{label} isn't available. {message}", { label = harness_label(s, spec.harness), message = spec.message })
	end
	return nil
end
function builders.build_harness_seeds(s: any, is_default: boolean): {any}
	local seeds = {}
	if is_default then table.insert(seeds, {id = "ask", label = i18n.t("panel.harness.auto", "Auto"), icon = "help", disabled = true}) end
	for _, id in {"omp", "claude", "codex", "pi"} do table.insert(seeds, {id = id, label = fmt.agent_label(id), icon = fmt.agent_icon(id), disabled = true}) end
	table.insert(seeds, {id = "terminal", label = i18n.t("agent.terminal", "Terminal"), icon = "terminal", disabled = true})
	for _, c in custom_commands(s) do table.insert(seeds, {id = "custom:" .. c.id, label = c.name or c.command, icon = "terminal", disabled = true}) end
	table.insert(seeds, {id = "add-custom", label = i18n.t("panel.harness.add_custom", "Add custom command…"), icon = "plus", disabled = true})
	return seeds
end
function builders.build_harness_items(s: any, is_default: boolean, harnesses: {any}): {any}
	local default = s.settings.default_harness
	local items = {}
	if is_default then
		table.insert(items, {
			id = "ask", label = i18n.t("panel.harness.auto", "Auto"), icon = "help",
			title = i18n.t("panel.harness.ask_detail", "Project + uses Tern’s default agent. Other launches ask which tool to use."),
		})
	end
	local folders = s.launch_target and s.launch_target.folders or 1
	for _, h in harnesses or {} do
		local available = h.installed
		local badges = {}
		if h.id == default then table.insert(badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
		local capability = if h.multi_root then i18n.plural("editor.folder_count", folders, "{count} folder", "{count} folders") else i18n.t("panel.harness.primary_only", "Primary folder only")
		local reason = if type(h.reason) == "string" and h.reason ~= "" then h.reason else i18n.t("panel.harness.not_installed", "Not installed")
		local short_reason = i18n.t("panel.harness.not_installed", "Not installed")
		table.insert(items, {
			id = h.id, label = h.label, icon = fmt.agent_icon(h.id), tone = fmt.agent_tone(h.id, s.settings.icon_style),
			detail = if available then (if is_default then nil else capability) else short_reason,
			disabled = if available then nil else reason,
			title = if available then h.path else reason,
			badges = badges,
		})
	end
	local terminal_badges = {}
	if default == "terminal" then table.insert(terminal_badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
	table.insert(items, {
		id = "terminal", label = i18n.t("agent.terminal", "Terminal"), icon = fmt.agent_icon("terminal"), tone = fmt.agent_tone("terminal", s.settings.icon_style),
		detail = if is_default then i18n.t("panel.harness.terminal_detail_default", "Open a shell; pick your own agent or profile") else i18n.t("panel.harness.terminal_detail_local", "Open a shell in this folder"),
		title = i18n.t("panel.harness.terminal_title", "Open a shell and choose your agent or profile yourself"),
		group = i18n.t("panel.harness.custom_group", "Custom"), badges = terminal_badges,
	})
	for _, c in custom_commands(s) do
		local id = "custom:" .. c.id
		local badges = {}
		if default == id then table.insert(badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
		table.insert(items, {
			id = id, label = c.name or c.command, icon = fmt.agent_icon("custom"), tone = fmt.agent_tone("custom", s.settings.icon_style),
			detail = c.command, title = c.command, group = i18n.t("panel.harness.custom_group", "Custom"), badges = badges,
		})
	end
	table.insert(items, {
		id = "add-custom", label = i18n.t("panel.harness.add_custom", "Add custom command…"), detail = i18n.t("panel.harness.add_custom_detail", "Create a named command like omp-astra or an OMP wrapper"),
		icon = "plus", group = i18n.t("panel.harness.custom_group", "Custom"),
	})
	if is_default and #custom_commands(s) > 0 then
		table.insert(items, {id = "custom-commands", label = i18n.t("panel.harness.manage_custom", "Manage custom commands…"), icon = "sliders", group = i18n.t("panel.harness.custom_group", "Custom")})
	end
	return items
end
function builders.harness_actions(is_default: boolean): {any}
	local actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "retry-harnesses", label = i18n.t("panel.harness.retry_check", "Retry tool check"), keys = {"ctrl+r"}, disabled = true}, {id = "choose", label = if is_default then i18n.t("panel.harness.use_as_default", "Use as default") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}}
	if not is_default then table.insert(actions, {id = "choose-default", label = i18n.t("panel.harness.start_set_default", "Start & set default"), keys = {if tern.runtime.os == "macos" then "cmd+enter" else "ctrl+enter"}, disabled = true, ["end"] = true}) end
	return actions
end
harness_picker = function(s: any, purpose: string, refresh: boolean?)
	local default = s.settings.default_harness
	local is_default = purpose == "default"
	local where = launch_label(s)
	open_picker(s, {
		kind = if is_default then "default-harness" else "harness",
		title = if is_default then i18n.t("panel.harness.default_title", "Default harness") else i18n.t("panel.bar.new_chat", "New chat"),
		subtitle = if is_default then i18n.t("panel.harness.default_subtitle", "For plugin commands. Project + uses Tern’s default agent.") elseif where then i18n.t("panel.launch.start_in", "Start in {name}", { name = where }) else i18n.t("panel.harness.choose_subtitle", "Choose a harness"),
		icon = if is_default then "sliders" else "pen",
		noun = i18n.t("panel.harness.noun", "harnesses"),
		search = true,
		placeholder = i18n.t("panel.harness.search_placeholder", "Search harnesses"),
		state = "loading",
		message = nil,
		items = builders.build_harness_seeds(s, is_default),
		current = if is_default then {if type(default) == "string" then default else "ask"} else {},
		actions = builders.harness_actions(is_default),
		data = {purpose = purpose, verified = false},
	})
	local p = s.picker
	local unavail = builders.default_unavailable_text(s)
	if not is_default and unavail then p.subtitle = unavail end
	if not is_default then begin_launch_wait(s, "harnesses") end
	request(s, {op = "harnesses", refresh = refresh == true}, function(data)
		if s.picker ~= p then return end
		end_launch_wait(s)
		local harnesses = data.harnesses or {}
		local items = builders.build_harness_items(s, is_default, harnesses)
		p.data.harnesses = harnesses
		p.items = items; p.state = "ready"; p.data.verified = true
		for _, a in p.actions do if a.id == "choose-default" then a.disabled = false end end
		if is_default then
			p.selected = if type(default) == "string" then default else "ask"
		else
			-- A missing or unavailable default must not stay selected; settle picks the first usable tool.
			p.selected = nil
			if type(default) == "string" then
				for _, it in items do if it.id == default and not it.disabled then p.selected = default end end
			end
		end
		picker.settle(p)
	end, "harnesses", function(err)
		if s.picker == p then
			end_launch_wait(s)
			p.state = "error"; p.message = fmt.error(err)
			for _, a in p.actions do if a.id == "retry-harnesses" then a.disabled = false end end
		end
	end)
end
function builders.custom_commands_items(s: any): {any}
	local items = {{id = "add", label = i18n.t("panel.harness.add_custom", "Add custom command…"), detail = i18n.t("panel.harness.add_custom_manage_detail", "Run your own command, like omp-astra or omp-work --profile work"), icon = "plus"}}
	for _, c in custom_commands(s) do
		table.insert(items, {id = c.id, label = c.name or c.command, detail = c.command, title = c.command, icon = fmt.agent_icon("custom"), tone = fmt.agent_tone("custom", s.settings.icon_style)})
	end
	return items
end
custom_commands_picker = function(s: any)
	open_picker(s, {
		kind = "custom-commands", title = i18n.t("panel.harness.custom_commands_title", "Custom commands"),
		subtitle = i18n.t("panel.harness.custom_commands_subtitle", "Named commands appear in New chat with… and can be the default harness."),
		icon = "terminal", noun = i18n.t("panel.harness.commands_noun", "commands"), search = true, placeholder = i18n.t("panel.harness.filter_commands", "Filter commands"),
		state = "ready", items = builders.custom_commands_items(s),
		actions = {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "choose", label = i18n.t("common.open", "Open"), keys = {"enter"}, primary = true}},
	})
end
function builders.custom_command_actions(s: any, return_to: string?, edit_id: string?): {any}
	local existing = if edit_id then custom_command_by_id(s, edit_id) else nil
	local actions = {{id = "close", label = if return_to == "default" or return_to == "custom-commands" or return_to == "launch" then i18n.t("common.back", "Back") else i18n.t("common.cancel", "Cancel"), keys = {"esc"}}}
	if existing then
		table.insert(actions, {id = "remove", label = i18n.t("panel.harness.remove_command", "Remove command"), keys = {if tern.runtime.os == "macos" then "cmd+backspace" else "ctrl+backspace"}, danger = true})
	end
	table.insert(actions, {id = "save", label = i18n.t("panel.harness.save_command", "Save command"), keys = {"enter"}, primary = true})
	return actions
end
custom_command_picker = function(s: any, return_to: string?, edit_id: string?, make_default: boolean?)
	local existing = if edit_id then custom_command_by_id(s, edit_id) else nil
	open_picker(s, {
		kind = "custom-command",
		title = if existing then i18n.t("panel.harness.edit_command_title", "Edit custom command") else i18n.t("panel.harness.add_command_title", "Add custom command"),
		subtitle = i18n.t("panel.harness.command_subtitle", "Command run when you start a new chat, e.g. omp-astra or omp-work --profile work."),
		icon = "terminal", noun = i18n.t("panel.harness.commands_noun", "commands"), search = true, filter = false,
		query = if existing and type(existing.command) == "string" then existing.command else "",
		placeholder = i18n.t("panel.harness.command_placeholder", "Command, e.g. omp-astra"), state = "ready", items = {},
		actions = builders.custom_command_actions(s, return_to, edit_id),
		data = {return_to = return_to, edit_id = edit_id, make_default = make_default == true},
	})
end
-- Bind consent to each saved project, never a row position or a reusable SQLite ID.
local function apply_batch(s: any, result: any)
	if result == "close" then cancel_flow(s); return end
	if not result then return end
	local draft, conf = s.batch, s.confirm
	mutate(s, result, function()
		if s.batch == draft then s.batch = nil end
		if s.confirm == conf then s.confirm = nil end
		project_pins.set(s, result.projects, false)
		for _, project in result.projects do
			local key = project_key(project)
			s.expanded[key], s.history[key] = nil, nil
			if s.project_id == project.id then s.project_id = nil; s.project_label = nil; s.search_cwd = nil; s.offset = 0 end
		end
		toast(s, "success", i18n.t("panel.project.removed", "Removed from the project list"), i18n.t("panel.project.removed_body", "Chats and folders were not changed."))
	end)
end

-- Launching ------------------------------------------------------------------------------

local function launch_route(s: any, plan: any)
	if not live(s) then return end
	if type(plan.cwd) ~= "string" or type(plan.command) ~= "string" then s.error = i18n.t("panel.launch.plan_incomplete", "The launch plan was incomplete."); return end
	s.picker = nil; s.confirm = nil; s.pending_plan = nil
	open_chat(s, plan.cwd, plan.command, "new", plan.native_project)
end
function builders.launch_confirm_spec(s: any, plan: any, harness: string, api_harness: string, target: any): (string, {any}, {any})
	local label = if plan.native_project then "Tern" else harness_label(s, harness)
	-- Launch warnings name each omitted folder; group them instead of repeating sentences.
	local unsupported, missing, notes = {}, {}, {}
	for _, w in plan.warnings do
		local gone, why = string.match(w, "^Additional source folder was not added because it is missing or unreadable: (.-) %((.*)%)$")
		local omitted = string.match(w, "^Additional source folder was not added: (.+)$")
		if gone then table.insert(missing, {path = gone, why = why})
		elseif omitted then table.insert(unsupported, {path = omitted})
		elseif not string.match(w, " will open the primary folder only%.") then table.insert(notes, w) end
	end
	local function folder_row(path: string, icon: string, tag: any?, title: string?): any
		local kids: {any} = {ui.node("icon", {name = icon, tone = if icon == "warn" then "warning" else nil}), ui.node("text", {text = display_path(path, math.max(18, (s.cols or 44) - 20)), truncate = "start", grow = 1, title = title or path, role = "tern-projects.path"})}
		if tag then table.insert(kids, tag) end
		return ui.el("div", {class = "tp-folder" .. (if icon == "folder-open" then " primary" else " omitted")}, kids)
	end
	local body: {any} = {}
	if #unsupported > 0 then
		table.insert(body, c.note(i18n.t("panel.launch.single_folder_note", "{label} opens one folder per chat, so this chat starts in the primary folder.", { label = label })))
	else
		table.insert(body, c.note(i18n.t("panel.launch.missing_folders_note", "Some source folders can't be opened. The chat starts without them.")))
	end
	table.insert(body, ui.el("div", {class = "tp-folders"}, {folder_row(plan.cwd, "folder-open", ui.el("span", {class = "tp-tag", text = i18n.t("editor.primary_tag", "Primary")}))}))
	local left_out = {}
	for _, f in unsupported do table.insert(left_out, folder_row(f.path, "slash-circle")) end
	for _, f in missing do table.insert(left_out, folder_row(f.path, "warn", ui.el("span", {class = "tp-tag warn", text = i18n.t("panel.launch.unavailable_tag", "Unavailable")}), f.why)) end
	if #left_out > 0 then
		table.insert(body, c.label(i18n.t("panel.launch.not_included", "Not included")))
		table.insert(body, ui.el("div", {class = "tp-folders"}, left_out))
	end
	for _, n in notes do table.insert(body, c.note(n)) end
	if #unsupported > 0 and #(plan.manual_commands or {}) == 0 and api_harness ~= "custom" and api_harness ~= "terminal" then
		table.insert(body, c.note(i18n.t("panel.launch.no_add_folder_cmd", "{label} has no command to add folders after the chat starts.", { label = label }), "muted"))
	end
	for i, cmd in plan.manual_commands or {} do
		table.insert(body, ui.el("div", {class = "tp-cmd"}, {ui.node("text", {text = cmd, truncate = "end", grow = 1, role = "tern-projects.command"}), c.button(i18n.t("common.copy", "Copy"), "confirm=copy-manual-" .. tostring(i), {size = "xs"})}))
	end
	local target_name = target.label or i18n.t("panel.launch.this_project", "this project")
	local title = if #unsupported > 0 then i18n.t("panel.launch.confirm_title_single", "Start {label} in {target}'s primary folder only?", { label = label, target = target_name }) else i18n.t("panel.launch.confirm_title_missing", "Start {label} in {target} without unavailable folders?", { label = label, target = target_name })
	local btns = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "launch-accept", label = i18n.t("panel.launch.start_in", "Start in {name}", { name = fmt.basename(plan.cwd) }), variant = "primary"}}
	return title, body, btns
end
launch_plan = function(s: any, harness: string, from_default: boolean)
	local target = s.launch_target
	if not target then return end
	begin_launch_wait(s, "launch-plan")
	if s.picker then s.picker.state = "loading"; s.picker.data.launching = true; s.picker.message = i18n.t("panel.launch.preparing", "Preparing launch…") end
	local custom = custom_for_harness(s, harness)
	local api_harness = if harness == "terminal" then "terminal" elseif custom then "custom" else harness
	local custom_command = if custom then custom.command else nil
	local label = harness_label(s, harness)
	local payload = {op = "launch-plan", harness = api_harness, project_id = target.project_id, cwd = target.cwd, primary = target.primary, custom_command = custom_command}
	request(s, payload, function(plan)
		end_launch_wait(s)
		if target.native then plan.native_project = target.project_id end
		if #(plan.warnings or {}) == 0 then launch_route(s, plan); return end
		s.pending_plan = plan
		s.picker = nil
		local title, body, btns = builders.launch_confirm_spec(s, plan, harness, api_harness, target)
		s.confirm = {kind = "launch", title = title, body = body, buttons = btns, focus = 2, data = plan, launch_meta = {plan = plan, harness = harness, api_harness = api_harness, target = target}}
	end, "launch", function(err)
		end_launch_wait(s)
		local message = fmt.error(err)
		if target.project_id and string.find(err, "Primary source folder is missing or unreadable", 1, true) then
			s.picker = nil
			s.confirm = {kind = "missing-primary", title = i18n.t("panel.launch.missing_primary_title", "Primary folder is unavailable"), body = {c.note(message), c.note(i18n.t("panel.launch.missing_primary_body", "Edit the project to choose another primary source folder."))},
				buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "edit-launch-project", label = i18n.t("panel.menu.edit_project", "Edit project…"), variant = "primary"}}, focus = 1, data = target, message = message}
		elseif from_default and (string.find(err, " CLI is not installed", 1, true) or string.find(err, " is unavailable:", 1, true)) then
			-- The default tool is gone: say why and hand over to the picker instead of failing quietly.
			s.default_unavailable = {kind = "unavailable", harness = harness, message = message}
			toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message)
			harness_picker(s, "launch")
		elseif s.picker then s.picker.state = "ready"; s.picker.data.launching = false; s.picker.message = message; toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message)
		else s.error = err; s.error_reload = false; toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message) end
	end)
end
start_launch = function(s: any, choose: boolean, quick: boolean?)
	s.default_unavailable = nil
	if quick then
		-- The command-free plan validates the saved project and primary folder,
		-- including warnings for extra folders. Tern itself chooses the agent.
		s.launch_target.native = true
		launch_plan(s, "terminal", false)
		return
	end
	local default = s.settings.default_harness
	-- An installed default needs one launch plan, not the whole tool survey.
	if choose or type(default) ~= "string" then harness_picker(s, "launch"); return end
	if default == "terminal" then launch_plan(s, default, true); return end
	if string.sub(default, 1, 7) == "custom:" then
		local c = custom_for_harness(s, default)
		if not c or type(c.command) ~= "string" or trim_text(c.command) == "" then
			s.default_unavailable = {kind = "missing_custom"}
			toast(s, "error", i18n.t("panel.harness.custom_not_set_title", "Custom command isn't set"), i18n.t("panel.harness.custom_not_set_body", "Add it under Default harness."))
			harness_picker(s, "launch")
			return
		end
	end
	launch_plan(s, default, true)
end
local function new_chat(s: any, key: string?, choose: boolean, quick: boolean?)
	if s.launch_pending then return end
	if quick and (not key or not s.rows[key] or s.rows[key].kind ~= "project") then return end
	local target_row = s.rows[key or s.sel or ""]
	if target_row and target_row.parent then target_row = s.rows[target_row.parent] end
	if target_row and target_row.kind == "project" then
		local p = target_row.ref
		cancel_flow(s)
		s.launch_target = {project_id = tostring(p.id), label = project_name(p), folders = #p.folders, primary = p.folders[1]}
		start_launch(s, choose, quick)
		return
	end
	local suggested = nil
	if target_row and target_row.kind == "session" and type(target_row.ref.cwd) == "string" and target_row.ref.cwd ~= "" then
		suggested = target_row.ref.cwd
	end
	cancel_flow(s)
	if suggested == nil and s.ctx_cwd ~= "" then suggested = s.ctx_cwd end
	open_new_chat_picker(s, choose, suggested)
end

-- Menus and confirmations -------------------------------------------------------------------

-- One action list per row kind; "-" marks a separator in both keyboard and native menus.
local function menu_entries(s: any, key: string): {string}
	local row = s.rows[key]
	if not row then return {} end
	if row.kind == "session" then
		return {if row.ref.pinned then "unpin" else "pin", "rename", "-", "copy-chat-id"}
	elseif row.kind == "live" then
		return {"live-focus", "mark-unread", "live-copy-cwd"}
	elseif row.kind == "project" then
		return {"show-folder", "copy-relative-path", "copy-absolute-path", "-", "remove-project…"}
	end
	return {}
end
local MENU_META: {[string]: any} = {
	["mark-unread"] = {key = "panel.menu.mark_unread", label = "Mark as unread", icon = "eye"},
	["copy-chat-id"] = {key = "panel.menu.copy_chat_id", label = "Copy Session ID", icon = "copy"},
	["pin"] = {key = "panel.menu.pin", label = "Pin", icon = "pin"},
	["unpin"] = {key = "panel.menu.unpin", label = "Unpin", icon = "pin"},
	["rename"] = {key = "panel.menu.rename", label = "Rename", icon = "pen"},
	["show-folder"] = {key = "panel.menu.show_folder", label = "Show in folder", icon = "folder-open"},
	["copy-relative-path"] = {key = "panel.menu.copy_relative_path", label = "Copy relative path", icon = "copy"},
	["copy-absolute-path"] = {key = "panel.menu.copy_absolute_path", label = "Copy absolute path", icon = "copy"},
	["remove-project…"] = {key = "panel.project.remove_btn", label = "Remove project", icon = "trash", tone = "error"},
	["remove-projects"] = {key = "panel.project.remove_btn", label = "Remove project", icon = "trash", tone = "error"},
	["refresh"] = {key = "panel.menu.refresh", label = "Refresh", icon = "redo", hint = {"ctrl", "r"}},
	["scope=workspace"] = {key = "panel.menu.scope_workspace", label = "Worktree", icon = "folder"},
	["scope=repository"] = {key = "panel.menu.scope_repository", label = "Repository", icon = "code"},
	["scope=all"] = {key = "panel.menu.scope_all", label = "All chats", icon = "layers"},
	["filter"] = {key = "panel.menu.filter", label = "Filter by project…", icon = "funnel"},
	["filter-project=all"] = {key = "panel.menu.filter_clear", label = "Clear project filter", icon = "x"},
	["sort=updated"] = {key = "panel.menu.sort_updated", label = "Sort: Newest", icon = "clock"},
	["sort=relevance"] = {key = "panel.menu.sort_relevance", label = "Sort: Best match", icon = "sparkle"},
	["mode=settings"] = {key = "panel.nav.settings", label = "Settings", icon = "gear"},
	["live-focus"] = {key = "panel.menu.live_focus", label = "Focus agent", icon = "activity"},
	["live-copy-cwd"] = {key = "panel.menu.live_copy_cwd", label = "Copy folder", icon = "copy"},
	activity = {key = "panel.menu.activity", label = "Open, pinned and recent chats", icon = "activity"},
}
local function native_menu(s: any, key: string): {any}
	local out: {any} = {}
	for _, id in menu_entries(s, key) do
		if id == "-" then
			table.insert(out, "-")
		else
			local meta = MENU_META[id]
			local label = i18n.t(meta.key, meta.label)
			local entry: {[string]: any} = {id = id, label = label}
			if meta.icon then entry.icon = meta.icon end
			if meta.hint then entry.keys = meta.hint end
			if meta.tone == "error" then entry.danger = true end
			table.insert(out, entry)
		end
	end
	return out
end
local function open_menu(s: any, key: string?)
	key = key or s.sel
	cancel_flow(s)
	local kind = if s.rows[key] then s.rows[key].kind else nil
	if not key or not kind or (kind ~= "session" and kind ~= "project" and kind ~= "live") then
		local ids
		if s.mode == "search" then
			ids = {"scope=workspace", "scope=repository", "scope=all", "-", "filter", "filter-project=all", "-", "sort=updated", "sort=relevance"}
		else
			ids = {"remove-projects", "refresh"}
		table.insert(ids, "activity")
			table.insert(ids, "mode=settings")
		end
		s.menu = {ids = ids, selected = ids[1], mode = s.mode, title = if s.mode == "search" then i18n.t("panel.menu.search_options_title", "Search options") else i18n.t("panel.menu.panel_options", "View options")}
		return
	end
	local ids = menu_entries(s, key)
	s.sel = key
	s.menu = {target = key, ids = ids, selected = ids[1]}
end

-- Row activation ---------------------------------------------------------------------------

local function find_chat(s: any, key: string): any
	local row = s.rows[key]
	if row and row.kind == "session" then return row.ref end
	return nil
end
local function enter_search(s: any)
	cancel_flow(s)
	s.mode = "search"; s.page = 0; s.offset = 0; s.sel = nil; s.loaded = false
	rebuild(s); reload(s)
	s.cx:frame({{"focus", SEARCH_FIELD}})
end
local function activate(s: any, key: string?)
	local row = s.rows[key or ""]
	if not row then return end
	if row.kind == "cardbtn" then
		local a, v = string.match(row.ref.act, "^([^=]+)=(.*)$")
		action(s, a or row.ref.act, v)
		return
	end
	s.sel = key
	if row.kind == "session" then
		local now = os.time()
		if s.last_resume and s.last_resume.uid == row.ref.uid and now == s.last_resume.at then return end
		s.last_resume = {uid = row.ref.uid, at = now}
		open_chat_row(s, row.ref)
	elseif row.kind == "live" then action(s, "focus-live", tostring(row.ref.pane))
	elseif row.kind == "project" then
		s.expanded[key] = not s.expanded[key]
		if not s.expanded[key] then s.history[key] = nil end
		rebuild(s)
	elseif row.kind == "more" then
		s.history[row.parent] += row.ref.count
		rebuild(s)
	end
end
local function change_mode(s: any, mode: string)
	if mode ~= "projects" and mode ~= "search" and mode ~= "settings" then return end
	s.dock_key = nil
	if mode == "search" then
		if s.search_cwd then s.search_cwd = nil end
		enter_search(s)
		return
	end
	cancel_flow(s)
	s.mode = mode; s.page = 0; s.settings_focus = nil
	rebuild(s); reload(s)
	s.cx:frame({{"focus", NULL}})
end
local function search_changed(s: any)
	s.offset = 0; s.page = 0; s.gen += 1
	local gen = s.gen
	tern.timer(150, function() if live(s) and s.gen == gen then reload(s) end end)
end

-- Actions ------------------------------------------------------------------------------------

local SETTINGS = {"default-picker", "new-chat-placement", "resume-placement"}
if not updates.get().local_build then
	for _, id in {"update-auto", "update-auto-install", "update-check", "update-install", "update-copy"} do table.insert(SETTINGS, id) end
end
local function update_busy(snapshot: any): boolean
	return snapshot.status == "checking" or snapshot.status == "installing"
end
function builders.update_confirm_body(current_version: string, latest_version: string): {any}
	return {
		c.note(i18n.t("panel.updates.confirm_body_1", "Replace installed plugin files with the main branch of hal666/tern-projects, then reload the plugin. Open Projects panes may close.")),
		c.note(i18n.t("panel.updates.confirm_body_2", "Linked development checkouts are not overwritten. Use a regular plugin installation to update from here.")),
		c.note(i18n.t("panel.updates.confirm_body_3", "Installed {current}. Last checked version: {latest}. The branch may change before installation.", { current = current_version, latest = latest_version })),
	}
end
function builders.auto_install_confirm_body(available_version: string?): {any}
	local body = {
		c.note(i18n.t("panel.updates.auto_confirm_body_1", "When a newer version is found, install the main branch of hal666/tern-projects and reload the plugin. Open Projects panes may close.")),
		c.note(i18n.t("panel.updates.auto_confirm_body_2", "Linked development checkouts are never overwritten.")),
		c.note(i18n.t("panel.updates.auto_confirm_body_4", "A failed automatic installation is not retried for the same version.")),
	}
	if available_version then
		table.insert(body, c.note(i18n.t("panel.updates.auto_confirm_available", "Version {version} is available and will install now.", { version = available_version })))
	end
	return body
end
local function confirm_update(s: any)
	local snapshot = updates.get()
	if snapshot.status ~= "available" or not snapshot.latest_version then return end
	cancel_flow(s)
	s.update_confirm_seq = (s.update_confirm_seq or 0) + 1
	local accept = "update-install-" .. tostring(s.update_confirm_seq)
	s.confirm = {kind = "update", title = i18n.t("panel.updates.confirm_title", "Install the latest Projects update?"),
		body = builders.update_confirm_body(snapshot.current_version, snapshot.latest_version),
		buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = accept, label = i18n.t("panel.updates.install_btn", "Install update"), variant = "primary"}}, focus = 1,
		current_version = snapshot.current_version, version = snapshot.latest_version, accept = accept}
end
local function confirm_auto_install(s: any)
	cancel_flow(s)
	s.update_confirm_seq = (s.update_confirm_seq or 0) + 1
	local accept = "update-auto-install-" .. tostring(s.update_confirm_seq)
	local snapshot = updates.get()
	local available_version = if snapshot.status == "available" and snapshot.latest_version then snapshot.latest_version else nil
	s.confirm = {kind = "auto-install", title = i18n.t("panel.updates.auto_confirm_title", "Install updates automatically?"),
		body = builders.auto_install_confirm_body(available_version),
		buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = accept, label = i18n.t("panel.updates.turn_on", "Turn on"), variant = "primary"}}, focus = 1,
		available_version = available_version, accept = accept}
end
local function hide_busy(s: any)
	cancel_flow(s)
	s.editor = nil
	toast(s, "info", s.busy_label or i18n.t("panel.busy.in_progress", "Change in progress"), i18n.t("panel.busy.hidden_body", "Hidden, not cancelled. You'll be notified when it finishes."))
end
local function picker_action(s: any, act: string?)
	local p = s.picker
	if not p or not act then return end
	if act == "close" then
		if p.kind == "custom-commands" then harness_picker(s, "default"); return end
		if p.kind == "custom-command" and p.data and not s.busy then
			local back = p.data.return_to
			if back == "default" then harness_picker(s, "default"); return
			elseif back == "launch" then harness_picker(s, "launch"); return
			elseif back == "custom-commands" then custom_commands_picker(s); return end
		end
		if s.busy then hide_busy(s) else cancel_flow(s) end
		return
	end
	if s.busy then return end
	for _, a in p.actions do if a.id == act and a.disabled then return end end
	if act == "query" then return end
	if act == "clear" then
		if p.query then tf.set(p.query, ""); p.query_all = false; picker.settle(p) end
		return
	end
	if act == "retry-harnesses" and (p.kind == "harness" or p.kind == "default-harness") then
		harness_picker(s, p.data.purpose, true)
		return
	end
	local it = picker.selected_item(p)
	if p.kind == "harness" then
		if it and it.id == "add-custom" and (act == "choose" or act == "choose-default") then
			custom_command_picker(s, "launch", nil, act == "choose-default")
			return
		end
		if (act == "choose" or act == "choose-default") and it and not it.disabled and p.state == "ready" then
			if act == "choose-default" then
				mutate(s, {op = "settings-update", default_harness = it.id}, function()
					s.settings.default_harness = it.id
					toast(s, "success", i18n.t("panel.harness.default_set", "Default harness set to {label}", { label = it.label }))
					if s.picker == p then launch_plan(s, it.id, false) end
				end)
			else launch_plan(s, it.id, false) end
		end
	elseif PLACEMENT_KEYS[p.kind] then
		if act == "choose" and it then
			local ok, err = pcall(tern.kv.set, PLACEMENT_KEYS[p.kind], it.id)
			if ok then s.picker = nil
			else toast(s, "error", i18n.t("panel.picker.placement_save_failed", "Could not save chat placement"), tostring(err)) end
		end
	elseif p.kind == "default-harness" then
		if act == "choose" and it and not it.disabled and p.state == "ready" then
			if it.id == "add-custom" then custom_command_picker(s, "default", nil, true); return end
			if it.id == "custom-commands" then custom_commands_picker(s); return end
			if table.find(p.current, it.id) then cancel_flow(s); return end
			local value = if it.id == "ask" then NULL else it.id
			mutate(s, {op = "settings-update", default_harness = value}, function()
				s.picker = nil
				toast(s, "success", i18n.t("panel.harness.default_set", "Default harness set to {label}", { label = it.label }))
			end)
		end
	elseif p.kind == "custom-commands" then
		if act == "choose" and it then
			if it.id == "add" then custom_command_picker(s, "custom-commands", nil, false)
			else custom_command_picker(s, "custom-commands", it.id, false) end
		end
	elseif p.kind == "custom-command" then
		if act == "save" then
			local text = trim_text(p.query and p.query.text or "")
			if text == "" then
				p.state = "error"; p.message = i18n.t("panel.harness.command_required", "Enter a command, for example omp-astra."); s.cx:render(); return
			elseif #text > 4096 then
				p.state = "error"; p.message = i18n.t("panel.harness.command_too_long", "Command is too long."); s.cx:render(); return
			elseif string.find(text, "[%z\r\n]") then
				p.state = "error"; p.message = i18n.t("panel.harness.command_single_line", "Command must be one line without control characters."); s.cx:render(); return
			end
			local commands = {}
			for _, c in custom_commands(s) do table.insert(commands, {id = c.id, name = c.name, command = c.command}) end
			local name = custom_command_name(text)
			local id = p.data and p.data.edit_id
			local index = nil
			if id then for i, c in commands do if c.id == id then index = i end end end
			if index then commands[index] = {id = id, name = name, command = text}
			else
				id = custom_command_id(commands, name)
				table.insert(commands, {id = id, name = name, command = text})
			end
			local make_default = p.data and p.data.make_default == true
			local payload = {op = "settings-update", custom_commands = (tern.json :: any).array(commands)}
			if make_default then payload.default_harness = "custom:" .. id end
			local return_to = p.data and p.data.return_to
			mutate(s, payload, function()
				s.settings.custom_commands = commands
				if make_default then s.settings.default_harness = "custom:" .. id end
				if return_to == "launch" then harness_picker(s, "launch")
				elseif return_to == "custom-commands" then custom_commands_picker(s)
				elseif return_to == "default" and not make_default then harness_picker(s, "default")
				else s.picker = nil end
				toast(s, "success", if index then i18n.t("panel.harness.command_saved", "Saved {name}", { name = name }) else i18n.t("panel.harness.command_added", "Added {name}", { name = name }), text)
			end)
		elseif act == "remove" then
			local id = p.data and p.data.edit_id
			if not id then return end
			local commands = {}
			for _, c in custom_commands(s) do if c.id ~= id then table.insert(commands, {id = c.id, name = c.name, command = c.command}) end end
			local was_default = s.settings.default_harness == "custom:" .. id
			local payload = {op = "settings-update", custom_commands = (tern.json :: any).array(commands)}
			if was_default then payload.default_harness = NULL end
			local return_to = p.data and p.data.return_to
			mutate(s, payload, function()
				s.settings.custom_commands = commands
				if was_default then s.settings.default_harness = nil end
				if return_to == "custom-commands" then custom_commands_picker(s)
				elseif return_to == "default" then harness_picker(s, "default")
				elseif return_to == "launch" then harness_picker(s, "launch")
				else s.picker = nil end
				toast(s, "success", i18n.t("panel.harness.command_removed", "Removed custom command"))
			end)
		end
	elseif p.kind == "filter" then
		if act == "choose" and it then action(s, "filter-project", it.id); s.picker = nil end
	elseif p.kind == "open-chats" then
		if act == "choose" and it then
			s.picker = nil
			open_live(s, "focus", it.data)
		end
	elseif p.kind == "new-chat" then
		if act == "choose" and it then
			local choose = p.data and p.data.choose == true
			local suggested = p.data and p.data.suggested
			if it.id == "suggested" and type(suggested) == "string" and suggested ~= "" then
				s.picker = nil
				s.launch_target = {cwd = suggested, label = fmt.basename(fmt.path(suggested)), folders = 1}
				start_launch(s, choose)
			elseif it.id == "local" then
				open_local_new_chat(s, choose)
			end
		end
	end
end
local function confirm_action(s: any, id: string)
	local conf = s.confirm
	if not conf then return end
	for _, b in conf.buttons do if b.id == id and b.disabled then return end end
	if id == "cancel" then
		if s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install" then hide_busy(s); return end
		cancel_flow(s)
		return
	end
	if s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install" then return end
	if conf.kind == "update" then
		-- Only this dialog's affirmative action can grant consent, never a stale click.
		if id ~= conf.accept then return end
		local snapshot = updates.get()
		if snapshot.status ~= "available" or snapshot.latest_version ~= conf.version then
			conf.error_kind = "available_changed"
			conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
			conf.buttons[2].disabled = true
			conf.focus = 1
			return
		end
		s.confirm = nil
		updates.install(conf.version)
		return
	end
	if conf.kind == "auto-install" then
		if id ~= conf.accept then return end
		local snapshot = updates.get()
		if not snapshot.automatic or update_busy(snapshot) then
			conf.error_kind = if not snapshot.automatic then "requires_auto_checks" else "in_progress"
			conf.error = if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
			conf.buttons[2].disabled = true
			conf.focus = 1
			return
		end
		s.confirm = nil
		updates.set_auto_install(true)
		return
	end
	if id == "edit-launch-project" then
		local pid = conf.data.project_id
		for _, p in s.projects do if tostring(p.id) == pid then open_editor(s, p); return end end
		request(s, {op = "snapshot", view = "mine", per = 0, recent = 0}, function(data)
			for _, p in data.projects or {} do if tostring(p.id) == pid then open_editor(s, p); return end end
		end, "edit-launch")
		return
	end
	if id == "launch-accept" then if s.pending_plan then launch_route(s, s.pending_plan) end; return end
	local manual = string.match(id, "^copy%-manual%-(%d+)$")
	if manual then local cmd = (conf.data.manual_commands or {})[tonumber(manual)]; if cmd then copy(s, cmd, i18n.t("panel.resume.what_command", "command")) end; return end
	if id == "remove-confirm" and conf.kind == "remove" then
		apply_batch(s, {op = "projects-remove", projects = tern.json.array({{
			id = tostring(conf.project.id), created_ms = conf.project.created_ms,
		}})})
	elseif id == "rename-confirm" and conf.kind == "rename" then
		local title = trim_text(conf.field.text)
		if title == conf.chat.title then cancel_flow(s); return end
		mutate(s, {op = "chat-rename", uid = conf.chat.uid, title = title}, function()
			if s.confirm == conf then cancel_flow(s) end
			if s.preview and s.preview.want == conf.chat.uid then close_preview(s) end
		end)
	end
end
local function chat_action(s: any, act: string, chat: any)
	if act == "resume" then open_chat_row(s, chat)
	elseif act == "preview" then toggle_preview(s, chat)
	elseif act == "copy-resume-command" then copy(s, chat.resume and chat.resume.command or "", i18n.t("panel.resume.what_resume_command", "resume command"))
	elseif act == "copy-chat-id" then copy(s, chat.id or chat.uid, i18n.t("panel.resume.what_chat_id", "chat ID"))
	elseif act == "rename" then
		cancel_flow(s)
		s.confirm = {kind = "rename", chat = chat, field = tf.new(chat.title), selected_all = true, focus = 2, buttons = {}}
		builders.refresh_confirm_locale(s, s.confirm)
		s.cx:render()
		s.cx:frame({{"focus", RENAME_FIELD}})
	elseif act == "pin" or act == "unpin" then
		mutate(s, {op = "chat-update", uid = chat.uid, pinned = act == "pin"}, function() toast(s, "success", if act == "pin" then i18n.t("panel.pin.pinned", "Pinned") else i18n.t("panel.pin.unpinned", "Unpinned")) end)
	end
end
local function row_action(s: any, act: string, key: string)
	if act == "search-options" or act == "panel-options" then open_menu(s, ""); return end
	local row = s.rows[key]
	if not row then return end
	s.menu = nil
	if row.kind == "session" then
		chat_action(s, act, row.ref)
		return
	end
	if row.kind == "live" then
		if act == "live-focus" then action(s, "focus-live", tostring(row.ref.pane))
		elseif act == "mark-unread" then open_live(s, "unread", row.ref)
		elseif act == "live-copy-cwd" then copy(s, row.ref.cwd or "", i18n.t("panel.resume.what_folder", "folder")) end
		return
	end
	if row.kind ~= "project" then return end
	local p = row.ref
	if act == "pin-project" or act == "unpin-project" then
		if project_pins.set(s, {p}, act == "pin-project") then
			rebuild(s)
			s.page = math.floor(((table.find(s.order, key) or 1) - 1) / PAGE)
		end
		return
	end
	if act == "remove-project…" then
		cancel_flow(s)
		s.confirm = {kind = "remove", project = p, buttons = {}, focus = 1}
		builders.refresh_confirm_locale(s, s.confirm)
		return
	end
		local path = p.folders[1]
	if not path then return end
	if act == "show-folder" then
		request(s, {op = "show-folder", path = path}, function()
			s.error = nil
		end, "show-folder", function(err)
			toast(s, "error", i18n.t("panel.menu.open_failed", "Could not open folder"), fmt.error(err))
		end)
	elseif act == "copy-absolute-path" then
		copy(s, path, i18n.t("panel.resume.what_absolute_path", "absolute path"))
	elseif act == "copy-relative-path" then
		local relative = fmt.relative_path(path, s.ctx_cwd)
		if relative then
			copy(s, relative, i18n.t("panel.resume.what_relative_path", "relative path"))
		else
			toast(s, "error", i18n.t("panel.menu.relative_unavailable", "No relative path from this tab. Copy the absolute path instead."))
		end
	end
end
action = function(s: any, act: string, value: string?)
	if act == "dismiss-error" then s.error = nil; return end
	if act == "toggle-section" then
		local key = fmt.unpct(value or "")
		if s.rows[key] and s.rows[key].kind == "header" then
			s.collapsed[key] = not s.collapsed[key]
			remember_collapsed(s.collapsed)
			rebuild(s)
			s.cx:render()
		end
		return
	end
	if act == "preview-close" then close_preview(s); return end
	if act == "dock-close" then s.dock_key = nil; return end
	if act == "inspect" then
		local key = fmt.unpct(value or "")
		local row = s.rows[key]
		if row and row.kind == "session" then
			s.sel = key
			open_chat_row(s, row.ref, key)
		end
		return
	end
	if act == "focus-live" then
		local pane = tonumber(value or "")
		for _, row in s.live or {} do
			if row.pane == pane then open_live(s, "focus", row); break end
		end
		return
	end
	if act == "new-chat-anywhere" then
		cancel_flow(s)
		open_new_chat_picker(s, false, if s.ctx_cwd ~= "" then s.ctx_cwd else nil)
		return
	end
	if act == "new-chat-launcher" or act == "open-chats" then
		local payload = {}
		if type(value) == "string" and value ~= "" then
			local ok, decoded = pcall(tern.json.decode, value)
			if ok and type(decoded) == "table" then payload = decoded end
		end
		cancel_flow(s)
		if act == "new-chat-launcher" then
			local suggested = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else s.ctx_cwd
			open_new_chat_picker(s, payload.choose == true, if suggested ~= "" then suggested else nil)
		else
			local chats = payload.chats
			if type(chats) ~= "table" then chats = s.live or {} end
			open_open_chats_picker(s, chats)
		end
		return
	end
	if act == "cancel-launch" then
		if not s.launch_pending then return end
		cancel_flow(s)
		toast(s, "info", i18n.t("panel.launch.cancelled", "New chat cancelled"))
		return
	end
	if act == "update-review" then
		change_mode(s, "settings"); s.settings_focus = "update-install"; return
	elseif act == "update-copy" then
		s.settings_focus = "update-copy"
		copy(s, updates.get().command, i18n.t("panel.resume.what_update_command", "update command"))
		return
	elseif act == "update-auto-install" and (value == "off" or (value == nil and updates.get().auto_install)) then
		s.settings_focus = "update-auto-install"
		updates.set_auto_install(false)
		return
	elseif act == "update-check" or act == "update-auto" or act == "update-auto-install" or act == "update-install" then
		local snapshot = updates.get()
		if update_busy(snapshot) then return end
		if act == "update-check" then s.settings_focus = "update-check"; updates.check()
		elseif act == "update-install" then s.settings_focus = "update-install"; confirm_update(s)
		elseif act == "update-auto" then
			s.settings_focus = "update-auto"
			if value == nil or value == "on" or value == "off" then
				updates.set_automatic(if value == nil then not snapshot.automatic else value == "on")
			end
		elseif act == "update-auto-install" then
			s.settings_focus = "update-auto-install"
			if not snapshot.automatic then return end
			if (value == "on" or value == nil) and not snapshot.auto_install then
				confirm_auto_install(s)
			end
		end
		return
	end
	if s.busy then return end
	if act == "editor" then local a, v = string.match(fmt.unpct(value or ""), "^([^=]+)=(.*)$"); editor_intent(s, a or fmt.unpct(value or ""), v); return end
	if act == "mode" then change_mode(s, value or "projects")
	elseif act == "recent" then
		local filter = if value == "folder" then "folder" else "all"
		if filter == s.recent_filter then return end
		s.recent_filter = filter
		remember_filter(filter)
		reload(s)
		-- The toggle lives in the Recents header: follow it instead of jumping to the list top.
		reveal_recents(s)
	elseif act == "activity" then
		s.activity = not s.activity
		s.page = 0
		rebuild(s)
		if s.activity then reload(s) end
	elseif act == "create" and s.mode == "projects" then choose_project_folder(s)
	elseif act == "create" then open_editor(s, nil)
	elseif act == "quick-chat" then new_chat(s, fmt.unpct(value or ""), false, true)
	elseif act == "refresh" then refresh(s)
	elseif act == "reload" then reload(s)
	elseif act == "search-options" or act == "panel-options" then open_menu(s, "")
	elseif act == "scope" then s.scope = value; s.search_cwd = nil; s.offset = 0; s.page = 0; reload(s)
	elseif act == "sort" then
		if s.query.text == "" then return end
		s.sort = value or (if s.sort == "updated" then "relevance" else "updated"); s.offset = 0; reload(s)
	elseif act == "filter" then filter_picker(s)
	elseif act == "filter-project" then
		s.project_id = if value ~= "all" then value else nil; s.project_label = nil; s.search_cwd = nil
		if s.project_id then
			s.scope = "all"
			for _, p in s.project_list or {} do if tostring(p.id) == s.project_id then s.project_label = p.name end end
		end
		s.offset = 0; reload(s)
	elseif act == "page" then s.page = math.max(0, s.page + (if value == "next" then 1 else -1))
	elseif act == "search-page" then
		if s.loading or (value == "next" and s.offset + SEARCH_PAGE >= s.total) or (value ~= "next" and s.offset == 0) then return end
		s.offset = math.max(0, s.offset + (if value == "next" then SEARCH_PAGE else -SEARCH_PAGE))
		s.sel = nil; s.search_edge = if value == "next" then "first" else "last"; reload(s)
	elseif act == "clear-query" then tf.set(s.query, ""); s.query_all = false; search_changed(s)
	elseif act == "activate" then activate(s, fmt.unpct(value or ""))
	elseif act == "history" then
		local key = fmt.unpct(value or "")
		if not s.rows[key] or s.rows[key].kind ~= "project" then return end
		s.sel = key
		s.expanded[key] = true
		s.history[key] = if s.history[key] then nil else 25
		if s.history[key] and not s.full_snapshot then reload(s) end
		rebuild(s)
	elseif act == "actions" then open_menu(s, if value then fmt.unpct(value) else nil)
	elseif act == "new-chat" or act == "new-chat-with…" then new_chat(s, if value then fmt.unpct(value) else nil, act == "new-chat-with…")
	elseif act == "default-picker" then s.settings_focus = act; harness_picker(s, "default")
	elseif PLACEMENT_KEYS[act] then
		s.settings_focus = act
		local placement = chat_placement(act)
		open_picker(s, {kind = act, title = if act == "resume-placement" then i18n.t("panel.picker.placement_resume_title", "Resume chats in") else i18n.t("panel.picker.placement_new_title", "Open new chats in"), state = "ready", items = placement_items(), current = {placement}, selected = placement,
			actions = {{id = "close", label = i18n.t("common.cancel", "Cancel")}, {id = "choose", label = i18n.t("common.select", "Select"), keys = {"enter"}, primary = true}}})
	elseif act == "remove-projects" then
		cancel_flow(s)
		s.batch = batch.new(s.projects)
	elseif act == "resume" or act == "preview" or act == "copy-resume-command" or act == "copy-chat-id" then
		-- Native menus name the clicked row; the dock and shortcuts act on the selection.
		local key = if value then fmt.unpct(value) else (s.sel or "")
		-- A preview follows the selection, so previewing a clicked row selects it.
		if act == "preview" and s.rows[key] then s.sel = key end
		local chat = find_chat(s, key)
		if chat then chat_action(s, act, chat) end
	elseif value and s.rows[fmt.unpct(value)] then
		row_action(s, act, fmt.unpct(value))
	end
end
local function menu_activate(s: any, id: string)
	local m = s.menu
	if not m then return end
	if id == "search-options" or id == "panel-options" then
		open_menu(s, "")
		return
	end
	if m.target then row_action(s, id, m.target); return end
	s.menu = nil
	local act, value = string.match(id, "^([^=]+)=(.*)$")
	action(s, act or id, value)
end

-- Keyboard -------------------------------------------------------------------------------------

local function nav(s: any, dir: number)
	if s.loading and s.mode == "search" then return end
	local idx = table.find(s.order, s.sel) or (if dir < 0 then #s.order + 1 else 0)
	idx += dir
	while idx >= 1 and idx <= #s.order do
		if navigable(s.rows[s.order[idx]]) then s.sel = s.order[idx]; s.page = math.floor((idx - 1) / PAGE); return end
		idx += dir
	end
	if s.mode == "search" and s.sel then action(s, "search-page", if dir > 0 then "next" else "prev") end
end
local function settings_key(s: any, k: Key): boolean
	local name = k.name
	local idx = table.find(SETTINGS, s.settings_focus) or 0
	if name == "up" or name == "down" then
		idx = if idx == 0 then (if name == "up" then #SETTINGS else 1) else math.clamp(idx + (if name == "up" then -1 else 1), 1, #SETTINGS)
		s.settings_focus = SETTINGS[idx]
		return true
	end
	local f = s.settings_focus
	if f == "update-auto" and (name == "left" or name == "right") then action(s, "update-auto", if name == "left" then "on" else "off"); return true end
	if f == "update-auto-install" and (name == "left" or name == "right") then action(s, "update-auto-install", if name == "left" then "on" else "off"); return true end
	if (name == "enter" or name == "space") and idx > 0 then
		action(s, SETTINGS[idx], nil)
		return true
	end
	return false
end
local function menu_key(s: any, k: Key): boolean
	local m = s.menu
	if k.name == "escape" then s.menu = nil
	elseif k.name == "up" or k.name == "down" then
		local step = if k.name == "up" then -1 else 1
		local idx = (table.find(m.ids, m.selected) or 1) + step
		while m.ids[idx] == "-" do idx += step end
		if m.ids[idx] then m.selected = m.ids[idx] end
	elseif k.name == "home" then m.selected = m.ids[1]
	elseif k.name == "end" then m.selected = m.ids[#m.ids]
	elseif k.name == "enter" or k.name == "space" then menu_activate(s, m.selected) end
	return true
end
local function confirm_key(s: any, k: Key): boolean
	local conf = s.confirm
	local n = #conf.buttons
	if k.name == "escape" then confirm_action(s, "cancel")
	elseif conf.kind == "rename" and k.name ~= "enter" and k.name ~= "tab" then
		local _, all = input.key(conf.field, conf.selected_all, k, tern.runtime.os)
		conf.selected_all = all
		conf.error = nil
	elseif k.name == "tab" or k.name == "left" or k.name == "right" then
		local dir = if k.name == "left" or (k.name == "tab" and k.shift) then -1 else 1
		conf.focus = (conf.focus - 1 + dir) % n + 1
	elseif k.name == "enter" or k.name == "space" then
		local b = conf.buttons[conf.focus]
		if b then confirm_action(s, b.id) end
	end
	return true
end

-- Views ------------------------------------------------------------------------------------------

local function harness_icon(s: any, agent: string): any
	return ui.node("icon", {name = fmt.agent_icon(agent), tone = fmt.agent_tone(agent, s.settings.icon_style), title = fmt.agent_label(agent)})
end
local function panel_bar(s: any): any
	if s.mode ~= "projects" then
		local projects = i18n.t("panel.nav.projects", "Projects")
		local heading = if s.mode == "search" then i18n.t("panel.nav.search", "Search")
			else i18n.t("panel.nav.settings", "Settings")
		return ui.el("div", {key = "bar", class = "tp-bar tp-tools"}, {
			c.button(projects, "mode=projects", {key = "back", icon = "arrow-left", variant = "ghost", title = i18n.t("panel.nav.projects_title", "Projects (Tab)")}),
			ui.el("span", {class = "tp-subtitle", text = heading}),
		})
	end
	return ui.el("div", {key = "bar", class = "tp-bar tp-project-tools"}, {
		c.icon_button("search", "mode=search", i18n.t("panel.nav.search_title", "Search chats (/)"), {key = "search", variant = "ghost"}),
		c.icon_button("sliders", "panel-options", i18n.t("panel.menu.panel_options", "View options"), {key = "options", variant = "ghost"}),
		c.icon_button("folder-plus", "create", i18n.t("panel.section.create_project", "Add folder"), {key = "create", variant = "ghost"}),
	})
end
local function search_bar(s: any): {any}
	local field = ui.node("input", {
		key = "query",
		text = s.query.text,
		cursor = tf.utf16(s.query),
		anchor = if s.query_all then 0 else nil,
		placeholder = i18n.t("panel.bar.search_placeholder", "Search chat titles and messages"),
		aria = i18n.t("panel.bar.search_aria", "Search chats"),
		prompt = {ui.span("\u{f002}", "icon")},
		role = "tern-projects.search-field",
	})
	local filter_label = if s.project_id then (s.project_label or i18n.t("panel.scope.project_fallback", "Project")) else i18n.t("panel.bar.all_projects", "All projects")
	local filter = c.button(filter_label, "filter", {key = "filter", variant = if s.project_id then nil else "ghost", size = "xs", icon = if s.project_id then "funnel" else "layers", trailing = "chev", pressed = s.project_id ~= nil, title = i18n.t("panel.bar.filter_by_project", "Filter by project")})
	local count = if s.indexing or (s.loading and not s.loaded) then i18n.t("panel.bar.searching", "Searching…") else i18n.plural("panel.bar.chat_count", s.total, "{count} chat", "{count} chats")
	local caption = scope_label(s) .. " · " .. count
	local caption_kids: {any} = {ui.node("text", {text = caption, truncate = "end", grow = 1, title = caption, role = "tern-projects.caption"})}
	if (s.loading or s.indexing) and s.loaded then table.insert(caption_kids, ui.el("span", {class = "tp-spin"}, {ui.node("spinner", {style = "ring"})})) end
	local controls: {any} = {filter}
	if s.project_id then table.insert(controls, c.icon_button("x", "filter-project=all", i18n.t("panel.section.clear_project_filter", "Clear project filter"), {variant = "ghost", size = "xs"})) end
	table.insert(controls, c.grow())
	table.insert(controls, c.button(if s.sort == "updated" or s.query.text == "" then i18n.t("panel.bar.sort_newest", "Newest") else i18n.t("panel.bar.sort_best", "Best match"), "sort", {key = "sort", size = "xs", variant = "ghost", trailing = "chev", disabled = s.query.text == "", title = i18n.t("panel.bar.sort_title", "Search result order")}))
	table.insert(controls, c.icon_button("more", "search-options", i18n.t("panel.bar.search_options_title", "Search options (⇧F10)"), {key = "options", variant = "ghost", size = "xs"}))
	return {
		ui.el("div", {key = "searchbox", class = "tp-searchbox"}, {field}),
		ui.el("div", {key = "caption", class = "tp-caption"}, caption_kids),
		ui.el("div", {key = "search-controls", class = "tp-bar"}, controls),
	}
end
-- Recents scope: This folder (default; chats started where Search's Worktree scope looks) or All chats.
local function recent_filter_seg(s: any): any
	return c.seg({
		{id = "folder", label = i18n.t("panel.bar.this_folder", "This folder"), title = i18n.t("panel.bar.this_folder_title", "Recent chats started in {path}", { path = fmt.path(s.ctx_cwd) })},
		{id = "all", label = i18n.t("panel.bar.all", "All"), title = i18n.t("panel.bar.all_title", "Recent chats from every folder")},
	}, s.recent_filter, "recent", {size = "sm", key = "recent-filter"})
end
local function list_view(s: any): any
	local items = {}
	local rendered: {[string]: boolean} = {}
	local names: {[string]: number} = {}
	for _, p in s.projects do local name = string.lower(project_name(p)); names[name] = (names[name] or 0) + 1 end
	local first, last = s.page * PAGE + 1, math.min(#s.order, (s.page + 1) * PAGE)
	for i = first, last do
		local key = s.order[i]
		local row = s.rows[key]
		local r = row.ref
		if row.kind == "card" or row.kind == "cardbtn" then
			local card_key = if row.kind == "card" then key else row.parent :: string
			if not rendered[card_key] then
				rendered[card_key] = true
				local cref = s.rows[card_key].ref
				local buttons = {}
				for _, b in cref.buttons or {} do
					table.insert(buttons, c.button(b.label, b.act, {key = b.row, variant = b.variant, size = "sm", icon = b.icon, focused = s.sel == b.row}))
				end
				table.insert(items, c.empty(card_key, cref.icon, cref.title, cref.body, buttons))
			end
		elseif row.kind == "header" then
			local extra
			if key == "h:recent" then extra = recent_filter_seg(s)
			elseif key == "h:live" then
				local shortcut = if tern.runtime.os == "macos" then "⌥⌘O" else "Ctrl+Alt+O"
				extra = ui.node("button", {
					key = "open-chats", icon = "activity", size = "sm", variant = "quiet",
					title = i18n.t("panel.bar.open_chats_title", "Open chats ({shortcut})", { shortcut = shortcut }),
					actions = {click = "open-chats"},
				})
			end
			table.insert(items, c.header(key, r.label, r.value, extra, {collapsed = r.collapsed == true, act = "toggle-section=" .. fmt.pct(key)}))
		else
			local props: any = {key = key}
			local children
			local child = row.parent ~= nil
			if row.kind == "session" then
				props.icon = fmt.agent_icon(r.agent or "")
				props.label = r.title or r.uid
				props.title = fmt.agent_label(r.agent or "") .. " · " .. fmt.path(r.cwd or "")
				local snippet = s.mode == "search" and s.query.text ~= "" and type(r.snippet) == "string" and r.snippet ~= ""
				if snippet then
					local spans = fmt.snippet_spans(r.snippet, r.title)
					props.detail = spans
					props.role = "tern-projects.result"
				else
					local parts: {any} = {}
					if not child and s.mode ~= "search" then
						local label = if type(r.project_label) == "string" and r.project_label ~= "" then r.project_label else fmt.basename(r.cwd or "")
						if label ~= "" then table.insert(parts, ui.span(label, "muted")) end
					end
					if child and #(s.rows[row.parent].ref.folders or {}) > 1 then
						local folder = fmt.basename(r.cwd or "")
						if folder ~= "" then table.insert(parts, ui.span(folder, "muted")) end
					end
					if #parts > 0 then props.detail = parts end
					props.role = if child then "tern-projects.child" else "tern-projects.chat"
				end
				local pane = sv.open_pane(s.live_index, r)
				if pane then
					local label, tone = sv.status_label(pane)
					props.tone = tone
					props.title ..= " · " .. label
					if pane.focused then props.role ..= "-current" end
					if r.pinned then props.value = {ui.span("\u{f08d}", "icon")} end
				else
					props.tone = "muted"
					local age = fmt.age(r.updated_ms or 0)
					props.value = if r.pinned then {ui.span("\u{f08d} ", "icon"), ui.span(age, "muted")} else age
					if r.unread then
						local label = ui.span(i18n.t("state.unread", "Unread") .. " · ", "accent strong")
						if r.pinned then table.insert(props.value, 1, label)
						else props.value = {label, ui.span(age, "muted")} end
					end
				end
				local encoded = fmt.pct(key)
				props.actions = {click = "inspect=" .. encoded, dblclick = if pane then "ignore" else "activate=" .. encoded, menu = native_menu(s, key)}
				if child then
					children = {ui.el("div", {class = "tp-chat-line"}, {
						ui.el("span", {class = "tp-chat-name", text = props.label}),
						c.icon_button("more", "actions=" .. encoded, i18n.t("panel.dock.more_actions_title", "More actions (⇧F10)"), {key = "more", size = "xs", variant = "ghost"}),
					})}
				end
			elseif row.kind == "live" and child then
				local label, tone = sv.status_label(r)
				local _, icon = sv.row_agent(r)
				props.icon, props.tone = icon, tone
				props.label = if r.title and r.title ~= "" then r.title else i18n.t("panel.bar.new_chat", "New chat")
				props.title = props.label .. " · " .. fmt.path(r.cwd or "") .. " · " .. label
				props.role = if r.focused then "tern-projects.child-current" else "tern-projects.child"
				props.actions = {click = "focus-live=" .. tostring(r.pane), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "live" then
				local st = sv.live_state(r, os.time())
				local agent, fallback_icon, fallback_tone = sv.row_agent(r)
				props.icon = if agent then fmt.agent_icon(agent) else fallback_icon
				-- Open chat rows stay colorful by harness (or a stable palette) even in monochrome icon mode.
				props.tone = if agent then fmt.agent_tone(agent, "color") or fallback_tone else fallback_tone
				local name = if type(r.title) == "string" and r.title ~= "" then r.title else fmt.basename(r.cwd or i18n.t("agent.fallback", "Agent"))
				props.label = if r.unread then {ui.span(name, "strong")} else name
				local status = ui.span(st.text, st.tone .. " mono")
				if r.state == "working" then status.fx = "shimmer" end
				props.value = {status}
				local parts: {any} = {}
				local where = fmt.basename(r.cwd or "")
				if where ~= "" then table.insert(parts, ui.span(where, "strong")) end
				if type(r.model) == "string" and r.model ~= "" then
					if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
					table.insert(parts, ui.span(r.model, "muted"))
				end
				if r.focused then
					if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
					table.insert(parts, ui.span(i18n.t("state.current", "current"), "accent"))
				end
				if #parts > 0 then props.detail = parts end
				props.title = (r.title or "") .. " · " .. fmt.path(r.cwd or "") .. " · " .. st.text .. (if r.focused then " · " .. i18n.t("state.current_title", "Current") else "")
				props.role = if r.focused then "tern-projects.live-current" else "tern-projects.live"
				props.actions = {click = "focus-live=" .. tostring(r.pane), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "project" then
				local open = s.expanded[key] == true
				local history = open and s.history[key] ~= nil
				props.icon = r.icon or "folder"
				if open and props.icon == "folder" then props.icon = "folder-open" end
				props.label = project_name(r)
				local launch = i18n.t("panel.bar.new_chat_in", "New chat in {target} with Tern’s default agent", {target = props.label})
				local content = {ui.el("span", {class = "tp-project-name", text = props.label})}
				local count = if history then row.total else row.open_count
				if count ~= nil then table.insert(content, ui.el("span", {class = "tp-count", text = tostring(count)})) end
				local lines = {}
				for _, f in r.folders or {} do table.insert(lines, f) end
				if (names[string.lower(props.label)] or 0) > 1 and lines[1] then
					table.insert(content, ui.el("span", {class = "tp-project-detail", text = fmt.path(lines[1])}))
				end
				table.insert(content, c.grow())
				local encoded = fmt.pct(key)
				table.insert(content, c.icon_button("more", "actions=" .. encoded, i18n.t("panel.dock.more_actions_title", "More actions (⇧F10)"), {
					key = "more", variant = "ghost", class = "tp-project-more",
				}))
				table.insert(content, c.icon_button("plus", "quick-chat=" .. encoded, launch, {
					key = "new", variant = "ghost", disabled = s.launch_pending,
				}))
				local hint = if history then i18n.t("panel.rows.hide_history", "Hide history") else i18n.t("panel.rows.show_history", "Show closed chats")
				table.insert(content, c.icon_button("history", "history=" .. encoded, hint, {
					key = "history", variant = "ghost", pressed = history,
				}))
				local pin = if row.pinned then i18n.t("panel.rows.unpin_project", "Unpin project") else i18n.t("panel.rows.pin_project", "Pin project")
				table.insert(content, c.icon_button("pin", (if row.pinned then "unpin-project=" else "pin-project=") .. encoded, pin, {
					key = "pin", variant = "ghost", pressed = row.pinned,
				}))
				children = {ui.el("div", {class = "tp-project-line"}, content)}
				props.title = table.concat(lines, "\n")
				props.role = if open then "tern-projects.project-open" else "tern-projects.project"
				props.actions = {click = "activate=" .. fmt.pct(key), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "more" then
				props.icon = "chev"; props.label = i18n.t("panel.rows.show_more", "Show {count} more", { count = r.count }); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "note" then
				props.label = r.label; props.disabled = true; props.role = if child then "tern-projects.child-note" else "tern-projects.note"
			end
			table.insert(items, ui.node("item", props, children))
		end
	end
	local sel_row = s.rows[s.sel or ""]
	-- `reveal` drops the selection for one frame: the list scrolls a row into view only when `selected` changes.
	local selected = if sel_row and sel_row.kind ~= "cardbtn" and not (s.preview and s.preview.reveal) then "main.rows." .. s.sel else nil
	local empty = if not s.loaded then {ui.span(if s.mode == "search" then i18n.t("panel.bar.searching", "Searching…") else i18n.t("panel.section.loading_chats", "Loading chats…"), "muted")} else nil
	return ui.node("list", {key = "rows", role = "tern-projects.rows", max = 1, selected = selected, empty = empty}, items)
end
local function pager(s: any): any?
	if s.mode == "search" then
		if s.total <= SEARCH_PAGE then return nil end
		local from, to = s.offset + 1, math.min(s.total, s.offset + #s.results)
		return ui.el("div", {key = "pager", class = "tp-pager"}, {
			c.icon_button("chev-r", "search-page=prev", i18n.t("common.previous_page", "Previous page"), {variant = "ghost", size = "xs", class = "flip", disabled = s.loading or s.offset == 0}),
			ui.el("span", {class = "tp-pager-t", text = i18n.t("panel.rows.pager_range", "{from}–{to} of {total}", { from = from, to = to, total = s.total })}),
			c.icon_button("chev-r", "search-page=next", i18n.t("common.next_page", "Next page"), {variant = "ghost", size = "xs", disabled = s.loading or s.offset + SEARCH_PAGE >= s.total}),
		})
	end
	if #s.order <= PAGE then return nil end
	local pages = math.ceil(#s.order / PAGE)
	return ui.el("div", {key = "pager", class = "tp-pager"}, {
		c.icon_button("chev-r", "page=prev", i18n.t("common.previous_page", "Previous page"), {variant = "ghost", size = "xs", class = "flip", disabled = s.page == 0}),
		ui.el("span", {class = "tp-pager-t", text = i18n.t("panel.rows.pager_page", "Page {page} of {pages}", { page = s.page + 1, pages = pages })}),
		c.icon_button("chev-r", "page=next", i18n.t("common.next_page", "Next page"), {variant = "ghost", size = "xs", disabled = s.page + 1 >= pages}),
	})
end
local function setting_row(key: string, focused: boolean, label: string, desc: string, control: any): any
	return ui.el("div", {key = key, class = "tp-set" .. (if focused then " kfocus" else "")}, {
		ui.el("div", {class = "tp-set-l"}, {ui.el("div", {class = "tp-set-t", text = label}), ui.el("div", {class = "tp-set-d", text = desc})}),
		ui.el("div", {class = "tp-set-c"}, {control}),
	})
end
local function updates_view(s: any): any
	local snapshot = s.update_snapshot
	local f, busy = s.settings_focus, update_busy(snapshot)
	local labels = {
		idle = i18n.t("panel.updates.status_idle", "Not checked yet"), checking = i18n.t("panel.updates.status_checking", "Checking for updates…"), current = i18n.t("panel.updates.status_current", "Up to date"),
		available = i18n.t("panel.updates.status_available", "Update available"), installing = i18n.t("panel.updates.status_installing", "Installing update…"), updated = i18n.t("panel.updates.status_updated", "Update installed"), error = i18n.t("panel.updates.status_error", "Update failed"),
	}
	local descriptions = {
		idle = i18n.t("panel.updates.desc_idle", "Check hal666/tern-projects for a newer version."),
		checking = i18n.t("panel.updates.desc_checking", "Checking hal666/tern-projects on GitHub."),
		current = i18n.t("panel.updates.desc_current", "The installed version is current."),
		available = i18n.t("panel.updates.desc_available", "Review and confirm before replacing installed plugin files."),
		installing = i18n.t("panel.updates.desc_installing", "Replacing installed files and reloading the plugin. Please wait."),
		updated = i18n.t("panel.updates.desc_updated", "The new plugin version is installed."),
		error = i18n.t("panel.updates.desc_error", "Check again, or copy the update command to run in your terminal."),
	}
	local automatic = if snapshot.automatic then "on" else "off"
	local on_label, off_label = i18n.t("common.on", "On"), i18n.t("common.off", "Off")
	local rows = {
		setting_row("update-version", false, i18n.t("panel.updates.installed_version", "Installed version"), i18n.t("panel.updates.installed_version_desc", "Projects plugin on this machine."), c.note(snapshot.current_version)),
		setting_row("update-latest", false, i18n.t("panel.updates.latest_version", "Latest version"), if snapshot.checked_at then i18n.t("panel.updates.checked_ago", "Checked {ago}", { ago = fmt.ago(snapshot.checked_at * 1000) }) else i18n.t("panel.updates.no_check_yet", "No completed check yet."),
			c.note(snapshot.latest_version or i18n.t("panel.updates.not_checked", "Not checked"))),
		setting_row("update-auto", f == "update-auto", i18n.t("panel.updates.automatic_checks", "Automatic checks"), i18n.t("panel.updates.automatic_checks_desc", "At startup and every 15 minutes."),
			if busy then c.button(if snapshot.automatic then on_label else off_label, nil, {size = "sm", disabled = true, focused = f == "update-auto"})
			else c.seg({{id = "on", label = on_label}, {id = "off", label = off_label}}, automatic, "update-auto", {size = "sm", focused = if f == "update-auto" then automatic else nil})),
		setting_row("update-auto-install", f == "update-auto-install", i18n.t("panel.updates.automatic_install", "Automatic installation"),
			if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.automatic_install_desc", "Install updates without review. Off by default."),
			if not snapshot.auto_install and (busy or not snapshot.automatic) then c.button(off_label, nil, {size = "sm", disabled = true, focused = f == "update-auto-install"})
			else c.seg({{id = "on", label = on_label}, {id = "off", label = off_label}}, if snapshot.auto_install then "on" else "off", "update-auto-install", {size = "sm", focused = if f == "update-auto-install" then (if snapshot.auto_install then "on" else "off") else nil})),
		setting_row("update-check", f == "update-check", labels[snapshot.status], descriptions[snapshot.status],
			c.button(if snapshot.status == "checking" then i18n.t("panel.updates.checking_btn", "Checking…") else i18n.t("panel.updates.check_now", "Check now"), "update-check", {size = "sm", disabled = busy, focused = f == "update-check"})),
	}
	if snapshot.message then
		-- An available update only carries an error banner after a failed automatic installation.
		local failed = snapshot.status == "error" or (snapshot.status == "available" and (snapshot.auto_failed == true or string.find(snapshot.message, "^Automatic installation failed") ~= nil))
		table.insert(rows, c.banner("update-message", if failed then "error" else "info", if failed then "warn" else nil, snapshot.message))
	end
	table.insert(rows, setting_row("update-install", f == "update-install", i18n.t("panel.updates.install_btn", "Install update"),
		if snapshot.status == "available" then i18n.t("panel.updates.install_review_desc", "Review the update from hal666/tern-projects (last checked {version}).", { version = snapshot.latest_version })
		elseif snapshot.status == "installing" then i18n.t("panel.updates.install_in_progress_desc", "Installation is in progress.")
		else i18n.t("panel.updates.install_check_first", "Check for an available update first."),
		c.button(if snapshot.status == "installing" then i18n.t("panel.updates.installing_btn", "Installing…") else i18n.t("common.review_ellipsis", "Review…"), "update-install", {size = "sm", variant = "primary", disabled = snapshot.status ~= "available", focused = f == "update-install"})))
	table.insert(rows, setting_row("update-copy", f == "update-copy", i18n.t("panel.updates.terminal_update", "Terminal update"), i18n.t("panel.updates.terminal_update_desc", "Copy the manual reinstall command. Linked dev checkouts are not overwritten."),
		c.button(i18n.t("panel.updates.copy_command", "Copy command"), "update-copy", {size = "sm", icon = "copy", focused = f == "update-copy", title = snapshot.command})))
	return ui.el("div", {key = "updates", class = "tp-card"}, rows)
end
local function settings_view(s: any): any
	local f = s.settings_focus
	local default = s.settings.default_harness
	local harness = if type(default) == "string" then harness_label(s, default) else i18n.t("panel.harness.auto", "Auto")
	local function choice(id: string, label: string, value: string, hint: string?): any
		return ui.el("button", {
			key = id, class = "tp-set tp-choice" .. (if f == id then " kfocus" else ""),
			title = hint or value, actions = {click = id},
		}, {
			ui.el("span", {class = "tp-set-t", text = label}),
			ui.el("span", {class = "tp-choice-value", text = value}),
			ui.node("icon", {name = "chev"}),
		})
	end
	local sections = {
		ui.el("div", {class = "tp-card"}, {
			choice("default-picker", i18n.t("panel.harness.default_title", "Default harness"), harness,
				if type(default) ~= "string" then i18n.t("panel.harness.ask_detail", "Project + uses Tern’s default agent. Other launches ask which tool to use.") else nil),
			choice("new-chat-placement", i18n.t("panel.settings.new_chats", "New chats"), placement_label(chat_placement("new-chat-placement")),
				i18n.t("panel.settings.placement_hint", "For plugin commands. Project + groups chats by project tab.")),
			choice("resume-placement", i18n.t("panel.settings.resume_chats", "Resume chats"), placement_label(chat_placement("resume-placement"))),
		}),
	}
	if not s.update_snapshot.local_build then
		table.insert(sections, ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_updates", "Plugin updates")}))
		table.insert(sections, updates_view(s))
	end
	return ui.el("div", {key = "settings", class = "tp-settings"}, sections)
end
local function dock_view(s: any): any?
	if not s.dock_key or s.dock_key ~= s.sel then return nil end
	local row = s.rows[s.dock_key]
	if not row or row.kind ~= "session" then return nil end
	local r = row.ref
	local meta = fmt.agent_label(r.agent or "") .. " · " .. i18n.plural("panel.dock.message_count", r.messages or 0, "{count} message", "{count} messages") .. " · " .. fmt.age(r.updated_ms or 0)
	local kids = {
		ui.el("div", {key = "heading", class = "tp-dock-h"}, {
			harness_icon(s, r.agent or ""),
			ui.node("text", {text = r.title or r.uid, lines = 1, grow = 1, role = "tern-projects.dock-title"}),
			c.icon_button("x", "dock-close", i18n.t("common.close", "Close"), {key = "close", variant = "ghost", size = "sm"}),
		}),
		ui.node("text", {text = meta, truncate = "end", title = r.cwd, role = "tern-projects.dock-meta"}),
	}
	if type(r.last_assistant) == "string" and r.last_assistant ~= "" then
		table.insert(kids, ui.node("text", {text = r.last_assistant, lines = 2, role = "tern-projects.dock-preview"}))
	end
	local buttons = {c.button(i18n.t("panel.menu.resume", "Resume"), "resume", {variant = "primary", size = "sm", icon = "play", title = i18n.t("panel.dock.resume_title", "Resume (⏎)")})}
	local hint = if s.mode == "projects" then i18n.t("panel.dock.preview_title_space", "Preview (Space)") else i18n.t("panel.menu.preview", "Preview")
	table.insert(buttons, c.button(i18n.t("panel.menu.preview", "Preview"), "preview", {size = "sm", icon = "eye", title = hint}))
	table.insert(buttons, c.icon_button("more", "actions", i18n.t("panel.dock.more_actions_title", "More actions (⇧F10)"), {size = "sm"}))
	table.insert(kids, ui.el("div", {class = "tp-dock-a"}, buttons))
	return ui.col({ui.el("div", {key = "inspector", class = "tp-dock"}, kids)})
end
function builders.sync_picker_actions(p: any, fresh: {any})
	local disabled: {[string]: any} = {}
	for _, a in p.actions or {} do disabled[a.id] = a.disabled end
	for _, a in fresh do if disabled[a.id] ~= nil then a.disabled = disabled[a.id] end end
	p.actions = fresh
end
function builders.refresh_picker_locale(s: any, p: any)
	local kind = p.kind
	local data = p.data or {}
	if kind == "new-chat" then
		p.title = i18n.t("panel.bar.new_chat", "New chat")
		p.subtitle = i18n.t("panel.picker.new_chat_subtitle", "Choose where this chat runs")
		p.noun = i18n.t("panel.picker.place_noun", "places")
		p.placeholder = i18n.t("panel.picker.filter_places", "Filter places")
		p.items = builders.new_chat_items(s, data.suggested)
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if data.choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}})
	elseif kind == "open-chats" then
		p.title = i18n.t("panel.section.open_chats", "Open chats")
		p.subtitle = i18n.t("panel.picker.open_chats_subtitle", "Switch to a chat running in a Tern tab")
		p.noun = i18n.t("panel.picker.open_chats_noun", "open chats")
		p.placeholder = i18n.t("panel.picker.filter_open_chats", "Filter open chats")
		p.empty = i18n.t("panel.picker.open_chats_empty", "No open chats in this window.")
		p.items = builders.open_chats_items(data.chats or {})
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.focus_chat", "Focus chat"), keys = {"enter"}, primary = true}})
	elseif kind == "filter" then
		p.title = i18n.t("panel.picker.filter_title", "Filter by project")
		p.subtitle = i18n.t("panel.picker.filter_subtitle", "Search within a named project")
		p.noun = i18n.t("panel.picker.move_noun", "projects")
		p.placeholder = i18n.t("panel.picker.filter_projects", "Filter projects")
		local prefix = builders.filter_prefix()
		if p.state == "ready" then
			local items = table.clone(prefix)
			for _, it in project_items(s.project_list or {}, nil) do table.insert(items, it) end
			p.items = items
		else
			p.items = prefix
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.filter_btn", "Filter"), keys = {"enter"}, primary = true}})
	elseif kind == "harness" or kind == "default-harness" then
		local is_default = kind == "default-harness"
		local where = launch_label(s)
		p.title = if is_default then i18n.t("panel.harness.default_title", "Default harness") else i18n.t("panel.bar.new_chat", "New chat")
		local unavail = builders.default_unavailable_text(s)
		p.subtitle = if is_default then i18n.t("panel.harness.default_subtitle", "For plugin commands. Project + uses Tern’s default agent.")
			elseif unavail then unavail
			elseif where then i18n.t("panel.launch.start_in", "Start in {name}", { name = where })
			else i18n.t("panel.harness.choose_subtitle", "Choose a harness")
		p.noun = i18n.t("panel.harness.noun", "harnesses")
		p.placeholder = i18n.t("panel.harness.search_placeholder", "Search harnesses")
		if data.launching then p.message = i18n.t("panel.launch.preparing", "Preparing launch…") end
		p.items = if data.verified then builders.build_harness_items(s, is_default, data.harnesses or {}) else builders.build_harness_seeds(s, is_default)
		builders.sync_picker_actions(p, builders.harness_actions(is_default))
	elseif kind == "custom-commands" then
		p.title = i18n.t("panel.harness.custom_commands_title", "Custom commands")
		p.subtitle = i18n.t("panel.harness.custom_commands_subtitle", "Named commands appear in New chat with… and can be the default harness.")
		p.noun = i18n.t("panel.harness.commands_noun", "commands")
		p.placeholder = i18n.t("panel.harness.filter_commands", "Filter commands")
		p.items = builders.custom_commands_items(s)
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "choose", label = i18n.t("common.open", "Open"), keys = {"enter"}, primary = true}})
	elseif kind == "custom-command" then
		local existing = if data.edit_id then custom_command_by_id(s, data.edit_id) else nil
		p.title = if existing then i18n.t("panel.harness.edit_command_title", "Edit custom command") else i18n.t("panel.harness.add_command_title", "Add custom command")
		p.subtitle = i18n.t("panel.harness.command_subtitle", "Command run when you start a new chat, e.g. omp-astra or omp-work --profile work.")
		p.noun = i18n.t("panel.harness.commands_noun", "commands")
		p.placeholder = i18n.t("panel.harness.command_placeholder", "Command, e.g. omp-astra")
		builders.sync_picker_actions(p, builders.custom_command_actions(s, data.return_to, data.edit_id))
	elseif kind == "resume-placement" or kind == "new-chat-placement" then
		p.title = if kind == "resume-placement" then i18n.t("panel.picker.placement_resume_title", "Resume chats in") else i18n.t("panel.picker.placement_new_title", "Open new chats in")
		p.items = placement_items()
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel")}, {id = "choose", label = i18n.t("common.select", "Select"), keys = {"enter"}, primary = true}})
	end
	picker.settle(p)
end
function builders.refresh_confirm_locale(s: any, conf: any)
	local disabled: {[string]: any} = {}
	for _, b in conf.buttons or {} do disabled[b.id] = b.disabled end
	local function apply_btns(fresh: {any})
		for _, b in fresh do if disabled[b.id] ~= nil then b.disabled = disabled[b.id] end end
		conf.buttons = fresh
	end
	if conf.kind == "remove" and conf.project then
		conf.title = i18n.t("panel.project.remove_title", "Remove “{name}”?", { name = project_name(conf.project) })
		conf.body = {c.note(i18n.t("panel.project.remove_body", "Only removes the project from this list. Folders and chats are kept."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "remove-confirm", label = i18n.t("panel.project.remove_btn", "Remove project"), variant = "danger"}})
	elseif conf.kind == "rename" then
		conf.title = i18n.t("panel.menu.rename", "Rename")
		conf.body = {c.note(i18n.t("panel.menu.rename_hint", "Leave blank to use the original chat title."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "rename-confirm", label = i18n.t("panel.menu.save", "Save"), variant = "primary"}})
	elseif conf.kind == "update" then
		conf.title = i18n.t("panel.updates.confirm_title", "Install the latest Projects update?")
		conf.body = builders.update_confirm_body(conf.current_version or s.update_snapshot.current_version, conf.version or "")
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = conf.accept, label = i18n.t("panel.updates.install_btn", "Install update"), variant = "primary"}})
		if conf.error_kind == "available_changed" then
			conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
		end
	elseif conf.kind == "auto-install" then
		conf.title = i18n.t("panel.updates.auto_confirm_title", "Install updates automatically?")
		conf.body = builders.auto_install_confirm_body(conf.available_version)
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = conf.accept, label = i18n.t("panel.updates.turn_on", "Turn on"), variant = "primary"}})
		if conf.error_kind == "requires_auto_checks" then
			conf.error = i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.")
		elseif conf.error_kind == "in_progress" then
			conf.error = i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
		end
	elseif conf.kind == "launch" and conf.launch_meta then
		local meta = conf.launch_meta
		local title, body, btns = builders.launch_confirm_spec(s, meta.plan, meta.harness, meta.api_harness, meta.target)
		conf.title = title; conf.body = body; apply_btns(btns)
	elseif conf.kind == "missing-primary" then
		conf.title = i18n.t("panel.launch.missing_primary_title", "Primary folder is unavailable")
		conf.body = {c.note(conf.message or ""), c.note(i18n.t("panel.launch.missing_primary_body", "Edit the project to choose another primary source folder."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "edit-launch-project", label = i18n.t("panel.menu.edit_project", "Edit project…"), variant = "primary"}})
	end
end
function builders.refresh_open_overlays(s: any)
	if s.picker then builders.refresh_picker_locale(s, s.picker) end
	if s.confirm then builders.refresh_confirm_locale(s, s.confirm) end
	if s.menu and s.menu.target == nil then
		s.menu.title = if s.menu.mode == "search" then i18n.t("panel.menu.search_options_title", "Search options") else i18n.t("panel.menu.panel_options", "View options")
	end
	if s.editor and s.editor.browser then editor.sync_browser(s.editor) end
	if s.preview then
		if s.preview.no_selection then s.preview.hint = i18n.t("panel.preview.no_chat_selected", "No chat selected.") end
		if not s.preview.has_custom_title then s.preview.title = preview_title(nil) end
	end
end
local function confirm_view(s: any): any
	local conf = s.confirm
	local busy = s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install"
	local buttons = {}
	for i, b in conf.buttons do
		if i == 2 then table.insert(buttons, c.grow()) end
		table.insert(buttons, c.button(if busy then (if b.id == "cancel" then i18n.t("common.hide", "Hide") else s.busy_label or i18n.t("common.working", "Working…")) else b.label, "confirm=" .. b.id, {key = b.id, variant = if b.id == "cancel" then "ghost" else b.variant, focused = conf.focus == i, disabled = b.disabled or (busy and b.id ~= "cancel")}))
	end
	local body = table.clone(conf.body)
	if conf.kind == "rename" then
		table.insert(body, 1, ui.node("input", {
			key = "title", text = conf.field.text, cursor = tf.utf16(conf.field),
			anchor = if conf.selected_all then 0 else nil, aria = conf.title, role = "tern-projects.field",
		}))
	end
	if busy then table.insert(body, ui.el("div", {class = "tp-loading"}, {ui.node("spinner", {style = "ring"}), ui.el("span", {text = i18n.t("panel.busy.dialog_note", "{label} You can hide this dialog; the change will continue.", { label = s.busy_label or i18n.t("common.working", "Working…") })})})) end
	if conf.error then table.insert(body, c.banner("op-error", "error", "warn", conf.error)) end
	return ui.node("overlay", {key = "confirm:" .. conf.kind, modal = true, size = "sm", head = conf.title, ["end"] = "layer.confirm:" .. conf.kind .. ".close", actions = {outside = "confirm=cancel"}, role = "tern-projects.dialog"}, {
		c.icon_button("x", "confirm=cancel", i18n.t("common.close", "Close"), {key = "close", variant = "ghost", size = "sm"}),
		ui.el("div", {key = "body", class = "tp-form"}, body),
		c.footer(buttons),
	})
end
local function menu_view(s: any): any
	local m = s.menu
	local kids = {}
	local n = 0
	for _, id in m.ids do
		if id == "-" then
			n += 1
			table.insert(kids, ui.node("rule", {key = "sep" .. tostring(n)}))
		else
			local meta = MENU_META[id]
			local label = i18n.t(meta.key, meta.label)
			local checked = id == "scope=" .. s.scope or id == "sort=" .. s.sort or (id == "activity" and s.activity)
			local icon = if checked then "check" else meta.icon
			table.insert(kids, ui.node("item", {key = id, label = label, icon = icon, tone = meta.tone, hint = meta.hint, role = if meta.tone == "error" then "tern-projects.menu-danger" else "tern-projects.menu-item", actions = {click = "menu=" .. id}}))
		end
	end
	local node: string? = nil
	if m.target then
		local idx = table.find(s.order, m.target)
		if idx and math.floor((idx - 1) / PAGE) == s.page then node = "main.rows." .. m.target end
	elseif m.mode == "projects" then
		node = "main.bar.options"
	elseif m.mode == "search" then
		node = "main.search-controls.options"
	end
	-- Anchored menus let a click outside dismiss them and reach the underlying control.
	local head = m.title or i18n.t("panel.menu.actions_aria", "Actions")
	return ui.node("overlay", {
		key = "menu", modal = node == nil, anchor = if node then {node = node, side = "below"} else "center",
		size = "sm", head = head, ["end"] = "layer.menu.close", actions = {outside = "menu-close"}, role = "tern-projects.menu",
	}, {
		c.icon_button("x", "menu-close", i18n.t("common.close", "Close"), {key = "close", variant = "ghost", size = "sm"}),
		ui.node("list", {key = "list", selected = "layer.menu.list." .. m.selected}, kids),
	})
end
-- Your turns on the right, the agent's on the left.
local function preview_view(s: any): any
	local p = s.preview
	local data = p.data
	local kids: {any} = {}
	if p.error then
		table.insert(kids, ui.el("div", {key = "error", class = "tp-chat-msg agent", text = fmt.error(p.error)}))
	elseif not data then
		table.insert(kids, ui.el("div", {key = "loading", class = "tp-chat-meta", text = p.hint or i18n.t("common.loading", "Loading…")}))
	else
		local label = if type(data.label) == "string" then data.label else i18n.t("agent.fallback", "Agent")
		table.insert(kids, ui.el("div", {key = "meta", class = "tp-chat-meta", text = label .. " · " .. fmt.path(tostring(data.cwd or ""))}))
		local hidden = tonumber(data.hidden) or 0
		if hidden > 0 then
			table.insert(kids, ui.el("div", {key = "hidden", class = "tp-chat-meta", text = i18n.plural("panel.preview.earlier_omitted", hidden, "{count} earlier message omitted", "{count} earlier messages omitted")}))
		end
		for i, turn in data.turns do
			local user = turn.role == "user"
			table.insert(kids, ui.el("div", {key = "t" .. tostring(i), class = "tp-chat-msg " .. (if user then "user" else "agent")}, {
				ui.el("div", {class = "tp-chat-who", text = if user then i18n.t("common.you", "You") else label}),
				ui.md(turn.markdown),
			}))
		end
		if #data.turns == 0 then table.insert(kids, ui.el("div", {key = "empty", class = "tp-chat-meta", text = i18n.t("panel.preview.empty", "No messages to show.")})) end
	end
	-- Non-modal: the list above stays clickable, and keys still reach the panel.
	return ui.node("overlay", {key = "preview", side = "bottom", size = 0.6, head = p.title, icon = fmt.agent_icon(p.agent or ""), ["end"] = "layer.preview.close", aria = i18n.t("panel.preview.title", "Chat preview"), role = "tern-projects.preview"}, {
		c.icon_button("x", "preview-close", i18n.t("panel.preview.close_title", "Close preview (Esc)"), {key = "close", variant = "ghost", size = "xs"}),
		ui.el("div", {key = "chat", class = "tp-chat"}, kids),
	})
end
local function layer_view(s: any): any?
	if s.batch then return ui.col({batch.view(s.batch, s.busy)}) end
	-- Remote-folder pickers open over an editor draft; the browser owns its own picker.
	if s.picker and not (s.editor and s.editor.browser) then return ui.col({picker.view(s.picker, s.busy)}) end
	if s.editor then
		local d = s.editor
		if d.browser then return ui.col({editor.browser_view(d)}) end
		if d.quick_create then return nil end
		return ui.col({editor.view(d, s.busy)})
	end
	local kids: {any} = {}
	if s.preview and s.mode ~= "settings" then table.insert(kids, preview_view(s)) end
	if s.confirm then table.insert(kids, confirm_view(s)) elseif s.menu then table.insert(kids, menu_view(s)) end
	-- The layer's root node is never drawn, so a bare overlay would lose its sheet and spill its body over the page.
	if #kids > 0 then return ui.col(kids) end
	return nil
end

-- Shared sidebar view state ------------------------------------------------------------------------

-- Every tab has its own panel pane (lib/sidebar.luau), so they keep the view the user is looking at
-- in one KV record: mode, optional lists, search query and scope, selection and expanded projects.
-- Only the panel in the shown tab (marked active by the window) writes it; the others read it on
-- creation and when the window syncs them after a tab switch.
local SHARED_STATE_KEY = "sidebar-state:v1"

local function shared_state(): any
	local ok, value = pcall(tern.kv.get, SHARED_STATE_KEY)
	if ok and type(value) == "table" then return value end
	return nil
end

local function shared_view(s: any): any
	return {
		mode = s.mode, query = s.query.text, query_all = s.query_all == true,
		scope = s.scope, sort = s.sort, project_id = s.project_id, project_label = s.project_label,
		search_cwd = s.search_cwd, expanded = s.expanded, sel = s.sel, activity = s.activity == true,
	}
end

local function remember_shared(s: any)
	if not s.shared_active then return end
	local state = shared_view(s)
	local encoded = tern.json.encode(state)
	if encoded == s.shared_json then return end
	if pcall(tern.kv.set, SHARED_STATE_KEY, state) then s.shared_json = encoded end
end

local function init_shared(s: any, state: any)
	if type(state) ~= "table" then return end
	local mode = state.mode
	if mode == "projects" or mode == "search" or mode == "settings" then s.mode = mode end
	if state.scope == "workspace" or state.scope == "repository" or state.scope == "all" then s.scope = state.scope end
	if state.sort == "updated" or state.sort == "relevance" then s.sort = state.sort end
	if type(state.query) == "string" then tf.set(s.query, state.query); s.query_all = state.query_all == true end
	if type(state.project_id) == "string" then s.project_id = state.project_id; s.project_label = state.project_label end
	if type(state.search_cwd) == "string" then s.search_cwd = state.search_cwd end
	if type(state.expanded) == "table" then s.expanded = state.expanded end
	s.activity = state.activity == true
	if type(state.sel) == "string" then s.sel = state.sel end
end

local function apply_shared(s: any, state: any): boolean
	if type(state) ~= "table" then return false end
	local reload_needed, rebuild_needed = false, false
	local mode = state.mode
	if mode == "projects" or mode == "search" or mode == "settings" then
		if mode ~= s.mode then
			cancel_flow(s)
			s.mode = mode; s.page = 0; s.settings_focus = nil
			reload_needed, rebuild_needed = true, true
		end
	end
	if (state.scope == "workspace" or state.scope == "repository" or state.scope == "all") and state.scope ~= s.scope then
		s.scope = state.scope; reload_needed, rebuild_needed = true, true
	end
	if (state.sort == "updated" or state.sort == "relevance") and state.sort ~= s.sort then
		s.sort = state.sort; reload_needed = true
	end
	if type(state.query) == "string" and (state.query ~= s.query.text or (state.query_all == true) ~= s.query_all) then
		tf.set(s.query, state.query); s.query_all = state.query_all == true; reload_needed, rebuild_needed = true, true
	end
	local pid = if type(state.project_id) == "string" then state.project_id else nil
	if pid ~= s.project_id then
		s.project_id = pid; s.project_label = if pid then state.project_label else nil; reload_needed, rebuild_needed = true, true
	end
	local scwd = if type(state.search_cwd) == "string" then state.search_cwd else nil
	if scwd ~= s.search_cwd then s.search_cwd = scwd; reload_needed, rebuild_needed = true, true end
	if (state.activity == true) ~= (s.activity == true) then
		s.activity = state.activity == true
		rebuild_needed, reload_needed = true, true
	end
	if type(state.expanded) == "table" and tern.json.encode(state.expanded) ~= tern.json.encode(s.expanded) then
		s.expanded = state.expanded; rebuild_needed = true
	end
	if type(state.sel) == "string" and state.sel ~= s.sel then s.sel = state.sel; rebuild_needed = true end
	if reload_needed then s.offset = 0; s.page = 0 end
	if rebuild_needed then rebuild(s) end
	if reload_needed then reload(s) else follow_preview(s) end
	s.shared_json = tern.json.encode(shared_view(s))
	return true
end

-- Block --------------------------------------------------------------------------------------------

local panel: BlockDef<any> = {
	font = "sans",
	init = function(cx, args, saved)
		-- A reopened pane keeps the folder it was retargeted to, and the last Recents scope.
		local carried_cwd = if type(saved) == "table" and type(saved.ctx_cwd) == "string" then saved.ctx_cwd else nil
		local function initial_filter(): string
			if type(saved) == "table" and (saved.recents == "all" or saved.recents == "folder") then return saved.recents end
			return stored_filter() or "folder"
		end
		local s: any = {
			cx = cx, locale = i18n.locale(), mode = args and args[1] or "projects", ctx_cwd = carried_cwd or (args and args[2] or ""),
			recent_filter = initial_filter(), projects = {}, project_pins = {}, pinned = {}, recent = {}, expanded = {}, history = {}, collapsed = stored_collapsed(),
			settings = {icon_style = "color"}, query = tf.new(""), query_all = false, scope = "all", sort = "updated",
			results = {}, total = 0, offset = 0, page = 0, rows = {}, order = {}, gen = 0, tokens = {}, alive = true,
			busy = false, indexing = false, loaded = false, launch_pending = false, launch_slow = false, launch_wait_seq = 0,
			live = {},
		}
		-- init runs before the tab is laid out. Invalidate any report left by
		-- a reused pane ID; its bootstrap grid is not the sidebar's width.
		report_cols(cx, 0)
		s.passive = args ~= nil and args[3] == "passive"
		-- The initial sidebar-sync event can arrive before the panel mounts.
		-- ensure_panel marks the shown tab explicitly; hidden tabs wait for sync.
		s.shared_active = args ~= nil and args[3] == ""
		local shared = shared_state()
		if shared then
			init_shared(s, shared)
		elseif saved then
			if saved.scope == "workspace" or saved.scope == "repository" or saved.scope == "all" then s.scope = saved.scope end
			if saved.sort == "updated" or saved.sort == "relevance" then s.sort = saved.sort end
			if type(saved.query) == "string" then tf.set(s.query, saved.query) end
		end
		if s.mode ~= "search" and s.mode ~= "settings" then s.mode = "projects" end
		s.shared_json = tern.json.encode(shared_view(s))
		s.update_snapshot = updates.get()
		s.update_unsubscribe = updates.subscribe(function()
			if not live(s) then return end
			s.update_snapshot = updates.get()
			local conf, snapshot = s.confirm, s.update_snapshot
			if conf and conf.kind == "update" and (snapshot.status ~= "available" or snapshot.latest_version ~= conf.version) then
				conf.buttons[2].disabled = true
				conf.focus = 1
				conf.error_kind = "available_changed"
				conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
			end
			if conf and conf.kind == "auto-install" and (not snapshot.automatic or update_busy(snapshot)) then
				conf.buttons[2].disabled = true
				conf.focus = 1
				conf.error_kind = if not snapshot.automatic then "requires_auto_checks" else "in_progress"
				conf.error = if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
			end
			s.cx:render()
		end)
		rebuild(s)
		-- A panel in a hidden tab only reloads its list; the shown tab's panel (or one synced on
		-- becoming shown) also refreshes local transcripts.
		if s.passive then reload(s) else refresh(s, true) end
		local function tick()
			tern.timer(120000, function()
				if not live(s) then s.alive = false; return end
				if s.shared_active then refresh(s, true) end
				tick()
			end)
		end
		tick()
		-- Elapsed times in the Open chats section tick once a second while an agent runs.
		local function live_tick()
			tern.timer(1000, function()
				if not live(s) then return end
				-- A restored pane already at its final size may never get a resize.
				if not s.cols and s.shared_active and type(s.cx.cols) == "number" and s.cx.cols > 0 then
					s.cols = s.cx.cols
					report_cols(s.cx, s.cols)
				end
				if s.shared_active then
					if s.revision ~= workspace.revision() then reload(s) end
					index_new_chats(s)
					if s.activity and has_active_live(s) then s.cx:render() end
				end
				live_tick()
			end)
		end
		live_tick()
		return s
	end,
	unmount = function(s, _cx)
		-- Stop pending history callbacks from rendering into an unmounted pane
		-- (rapid open/close or a package reload).
		s.alive = false
		if s.update_unsubscribe then
			local unsubscribe = s.update_unsubscribe
			s.update_unsubscribe = nil
			pcall(unsubscribe)
		end
		pcall(cancel_flow, s)
	end,
	save = function(s)
		remember_shared(s)
		return {mode = s.mode, query = s.query.text, scope = s.scope, sort = s.sort, recents = s.recent_filter, ctx_cwd = s.ctx_cwd}
	end,
	-- Width-dependent layout (row previews, icon-only controls) must follow pane resizes.
	-- The window uses the live grid to size the sidebar until the user drags it.
	resize = function(s, cols, _rows, cx)
		s.cols = cols
		report_cols(cx, cols)
	end,
	title = function(s) return if s.mode == "projects" then i18n.t("panel.nav.title_projects", "Projects") elseif s.mode == "search" then i18n.t("panel.nav.title_search", "Projects · Search") else i18n.t("panel.nav.title_settings", "Projects · Settings") end,
	view = function(s, cx)
		local current_locale = i18n.locale()
		if s.locale ~= current_locale then
			s.locale = current_locale
			s.update_snapshot = updates.get()
			rebuild(s)
			builders.refresh_open_overlays(s)
		end
		local children: {any} = {panel_bar(s)}
		local snapshot = s.update_snapshot
		if s.mode ~= "settings" and snapshot.status == "available" then
			table.insert(children, c.banner("update-available", "info", nil, i18n.t("panel.updates.banner_available", "Projects {version} is available.", { version = snapshot.latest_version }), {c.button(i18n.t("common.review", "Review"), "update-review", {size = "xs"})}))
		end
		if s.launch_pending then
			table.insert(children, c.banner("launch-wait", "info", nil, wait_text(s, false), {c.button(i18n.t("common.cancel", "Cancel"), "cancel-launch", {size = "xs"})}, true))
		end
		if s.error then
			local buttons = {}
			if s.error_reload then table.insert(buttons, c.button(i18n.t("common.reload", "Reload"), "refresh", {size = "xs"})) end
			table.insert(buttons, c.icon_button("x", "dismiss-error", i18n.t("common.dismiss", "Dismiss"), {variant = "ghost", size = "xs"}))
			table.insert(children, c.banner("error", "error", "warn", fmt.error(s.error), buttons))
		end
		if s.busy and not s.editor and not s.picker and not s.confirm then table.insert(children, c.banner("busy", "info", nil, i18n.t("panel.busy.banner", "{label} The change is continuing.", { label = s.busy_label or i18n.t("common.working", "Working…") }), nil, true)) end
		if s.mode == "settings" then
			table.insert(children, settings_view(s))
		else
			if s.mode == "search" then for _, n in search_bar(s) do table.insert(children, n) end end
			table.insert(children, list_view(s))
			local pg = pager(s)
			if pg then table.insert(children, pg) end
			-- The drawer covers the lower part: the list keeps the selection above it.
			if s.preview then table.insert(children, ui.el("div", {key = "preview-space", class = "tp-preview-space"})) end
		end
		local result: any = {main = ui.col(children)}
		-- The drawer shows the selected chat, so the dock it would cover is left out.
		if s.mode ~= "settings" and not s.preview then result.dock = dock_view(s) end
		result.layer = layer_view(s)
		return result
	end,
	key = function(s, k, _cx)
		if k.name == "escape" and s.launch_pending then action(s, "cancel-launch", nil); return true end
		if s.busy and not (s.confirm and (s.confirm.kind == "update" or s.confirm.kind == "auto-install")) then
			if k.name == "escape" then
				-- Once the busy dialog is hidden, Esc closes the drawer that is still on screen.
				if s.preview and not (s.confirm or s.picker or s.editor or s.menu) then close_preview(s) else hide_busy(s) end
			end
			return true
		end
		if s.batch then apply_batch(s, batch.key(s.batch, k)); return true end
		if s.picker and not (s.editor and s.editor.browser) then
			local _, intent = picker.key(s.picker, k)
			picker_action(s, intent)
			return true
		end
		if s.editor then
			local d = s.editor
			if d.browser then
				local handled, intent, value = editor.browser_key(d, k)
				browser_intent(s, intent, value)
				return handled
			end
			local handled, intent, value = editor.key(d, k)
			editor_intent(s, intent, value)
			return handled
		end
		if s.confirm then return confirm_key(s, k) end
		if s.menu then return menu_key(s, k) end
		if k.name == "escape" and s.preview and s.mode ~= "settings" then close_preview(s); return true end
		if k.name == "escape" and s.dock_key then s.dock_key = nil; return true end
		local name = k.name
		if name == "tab" then
			local stops = {"projects", "search", "settings"}
			local i = table.find(stops, s.mode) or 1
			change_mode(s, stops[(i - 1 + (if k.shift then -1 else 1)) % #stops + 1])
			return true
		end
		if name == "r" and k.ctrl then action(s, "refresh"); return true end
		if name == "m" and k.alt and (k.meta or k.ctrl) then new_chat(s, nil, true); return true end
		if name == "n" and (k.meta or (k.ctrl and tern.runtime.os ~= "macos")) then new_chat(s, nil, false); return true end
		if name == "/" and s.mode ~= "search" then change_mode(s, "search"); return true end
		if name == "escape" and s.mode ~= "search" then
			s.sel = nil; s.settings_focus = nil; return true
		end
		if s.mode == "settings" then return settings_key(s, k) end
		if name == "f10" and k.shift then open_menu(s, nil); return true end
		if name == "up" or name == "down" then nav(s, if name == "up" then -1 else 1); return true end
		if name == "page_up" or name == "page_down" then for _ = 1, 10 do nav(s, if name == "page_up" then -1 else 1); if s.loading then break end end; return true end
		if name == "enter" then activate(s, s.sel); return true end
		if name == "y" and k.ctrl then action(s, "copy-resume-command", nil); return true end
		if s.mode == "projects" then
			-- Space previews here only: in Search it types into the query.
			if name == "space" then action(s, "preview", nil); return true end
			if name == "left" or name == "right" then
				local row = s.rows[s.sel or ""]
				if row and row.kind == "project" then
					s.expanded[s.sel] = name == "right"
					if name == "left" then s.history[s.sel] = nil end
					rebuild(s)
				elseif row and row.parent and name == "left" then s.sel = row.parent end
				return true
			end
		elseif s.mode == "search" then
			local before = s.query.text
			if name == "escape" and s.sel then s.sel = nil; return true end
			if name == "escape" then
				if before == "" then change_mode(s, "projects"); return true end
				tf.set(s.query, ""); s.query_all = false
			else
				local handled, all = input.key(s.query, s.query_all, k, tern.runtime.os)
				s.query_all = all
				if not handled then return false end
			end
			if before ~= s.query.text then search_changed(s) end
			return true
		end
		return false
	end,
	event = function(s, ev, cx)
		local id, name = ev.id or "", ev.ev
		if name == "action" and ev.act == "live-agents" then
			local ok, data = pcall(tern.json.decode, ev.value or "")
			if ok and type(data) == "table" and accept_live(s, data) then
				if s.mode == "projects" then
					if not s.full_snapshot and #s.live > 0 then reload(s) end
					rebuild(s)
				end
				cx:render()
			end
			return
		end
		if name == "action" and ev.act == "follow-cwd" then
			if follow_cwd(s, ev.value) then cx:render() end
			return
		end
		if name == "action" and ev.act == "sidebar-sync" then
			s.shared_active = true
			local state = shared_state()
			if state then apply_shared(s, state) end
			if project_pins.sync(s) and s.mode == "projects" then rebuild(s) end
			if s.passive then
				s.passive = false
				refresh(s, true)
			elseif os.time() - (s.refreshed_at or 0) >= 120 then
				refresh(s, true)
			elseif s.revision ~= workspace.revision() then reload(s) end
			cx:render()
			return
		end
		if name == "action" and ev.act == "sidebar-inactive" then
			remember_shared(s)
			s.shared_active = false
			s.dock_key = nil
			return
		end
		if s.batch and (name == "action" or name == "select" or name == "activate") then
			if not s.busy and name == "action" then apply_batch(s, batch.action(s.batch, ev.act, ev.value)); cx:render() end
			return
		end
		if s.menu and string.sub(id, 1, 11) ~= "layer.menu." and id ~= "layer.menu" then s.menu = nil end
		if name == "focus" or name == "edit" then
			if s.busy then return end
			local field
			if s.confirm and s.confirm.kind == "rename" and id == RENAME_FIELD then
				field = s.confirm.field
			elseif s.editor and s.editor.browser then
				if id ~= PATH_FIELD then return end
				field = s.editor.browser.picker.query
			elseif s.editor then
				if id ~= NAME_FIELD then return end
				if name == "focus" then s.editor.focus = "name" end
				if s.editor.focus ~= "name" then return end
				field = s.editor.name
			elseif not s.editor and not s.picker and not s.confirm and not s.menu and s.mode == "search" and id == SEARCH_FIELD then field = s.query end
			if not field then return end
			if name == "focus" then cx:frame({{"focus", id}})
			else
				local before = field.text
				if input.edit(field, ev) then
					if field == s.query then
						s.query_all = false
						if before ~= field.text then search_changed(s) end
					elseif s.confirm and field == s.confirm.field then
						s.confirm.selected_all = false; s.confirm.error = nil
					elseif s.editor.browser then
						s.editor.browser.picker.query_all = false
						if before ~= field.text then browser_query(s) end
					else s.editor.selected_all = false; s.editor.name_touched = true end
				end
			end
		elseif name == "select" or name == "activate" then
			local item = ev.item or ""
			if s.editor and s.editor.browser then
				local p = s.editor.browser.picker
				if id ~= "layer.browser.form.dirs" or s.editor.browser.busy then return end
				p.selected = string.match(item, "^layer%.browser%.form%.dirs%.(.+)$") or item
				editor.sync_browser(s.editor)
				if name == "activate" then local _, intent, value = editor.browser_key(s.editor, {name = "enter"} :: any); browser_intent(s, intent, value) end
			elseif s.picker then
				s.picker.selected = item
				if name == "activate" then local a = picker.primary(s.picker); if a then picker_action(s, a.id) end end
			elseif not s.editor and not s.confirm and not s.menu and id == "main.rows" then
				local key = string.match(item, "^main%.rows%.(.+)$") or item
				local row = s.rows[key]
				if row and navigable(row) then s.sel = key; if name == "activate" then activate(s, key) end end
			end
		elseif name == "action" then
			local act, value = ev.act or "", ev.value
			if act == "cancel-launch" or act == "new-chat-launcher" or act == "open-chats" then action(s, act, value)
			elseif string.sub(act, 1, 5) == "open=" then
				local payload = string.sub(act, 6)
				local mode, cwd = string.match(payload, "^([^:]+):?(.*)")
				if mode then s.shared_active = true; s.editor = nil; cancel_flow(s); if cwd ~= "" then s.ctx_cwd = cwd end; change_mode(s, mode) end
			elseif s.picker and not (s.editor and s.editor.browser) then picker_action(s, act)
			elseif s.editor then
				if s.editor.browser then
					if act == "close" or act == "add" then browser_intent(s, act, nil)
					elseif act == "go" then local _, intent, v = editor.browser_key(s.editor, {name = "enter"} :: any); browser_intent(s, intent, v)
					end
				elseif act == "editor" then action(s, act, value) end
			elseif s.confirm then
				if act == "confirm" and value then confirm_action(s, value) end
			elseif s.menu then
				if act == "menu" and value then menu_activate(s, value)
				elseif act == "menu-close" then s.menu = nil
				end
			else
				if value == nil then
					local target = string.match(id, "^main%.rows%.(.+)$")
					if target and table.find(menu_entries(s, target), act) then value = fmt.pct(target) end
				end
				action(s, act, value)
			end
		end
		cx:render()
	end,
}

-- An open preview follows the selection, whichever input moved it.
local handle_key, handle_event = panel.key, panel.event
panel.key = function(s, k, cx)
	local handled = handle_key(s, k, cx)
	follow_preview(s)
	return handled
end
panel.event = function(s, ev, cx)
	handle_event(s, ev, cx)
	follow_preview(s)
end
return panel
