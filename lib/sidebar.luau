--!strict
-- Window-only: keeps a Projects panel pinned as the left sidebar of every tab
-- (omnipresent across tabs), remembers whether it is open, and
-- toggles it with the Projects command.
--
-- Each tab owns its panel pane at the same width, so switching tabs never
-- moves or resizes a pane and never reflows the tab's terminals. Panels share
-- their view state through `sidebar-state:v1`; the window syncs the shown
-- tab's panel whenever the shown tab changes.
local i18n = require("./i18n")
local M = {}
local KIND = "tern-projects.panel"
local OPEN_KEY = "sidebar:v1"
local COLS_PREFIX = "sidebar-cols:v1:"
local DEFAULT_WIDTH_PX = 300
-- Bootstrap the first split until the shown panel reports its grid size.
-- Cache the default separately so a drag never changes the next opening.
local default_share = 0.25
local dragged_share: number? = nil
local function current_share(): number
	return dragged_share or default_share
end

local closing = false
local last_shown_tab: number? = nil
local prev_focus: number? = nil
local queued: TimerHandle? = nil
local started = false
local checked_reload = false
-- Tab id -> its panel pane when the sidebar was last reconciled.
local known: {[number]: number} = {}
-- Only the visible pane can report a useful grid size. Pane/focus events
-- during a split are not evidence that the first resize has arrived.
local measured_panel: number? = nil
local measured_cols: number? = nil
local cols_timer: TimerHandle? = nil
local remote_cols: {[number]: number} = {}
local remote_pending: {[number]: boolean} = {}
local follow_soon: (any) -> ()

-- Window-side state lives in its own file: the panel block (host VM) writes
-- tern.kv on every resize/save, and two VMs writing kv.json at the same
-- instant race with the later rename winning.
local DATA_FILE = if tern.plugin and tern.plugin.data then tern.plugin.data .. "/sidebar-window.json" else nil
local opened: boolean? = nil

local function read_open(): boolean
	if opened ~= nil then return opened end
	local state
	if DATA_FILE then
		local ok, text = pcall(tern.fs.read, DATA_FILE, 65536)
		if ok and text then
			local valid, decoded = pcall(tern.json.decode, text)
			if valid then state = decoded end
		end
	end
	if type(state) ~= "table" or type(state.open) ~= "boolean" then
		local ok, saved = pcall(tern.kv.get, OPEN_KEY)
		if ok then state = saved end
	end
	local visible = type(state) ~= "table" or state.open ~= false
	opened = visible
	return visible
end

local function write_open(open: boolean)
	opened = open
	if DATA_FILE then pcall(tern.fs.write, DATA_FILE, tern.json.encode({open = open})) end
end

local function current_host(cx: any): any?
	local ok, host = pcall(function() return cx.hosts:current() end)
	if ok and type(host) == "table" then return host end
	return nil
end

-- A remote panel reports its width into that host's plugin data, which the
-- local window VM cannot read. Ask the plugin's host half there for it.
local function request_remote_cols(cx: any, host: any, pane: number)
	if remote_pending[pane] then return end
	local hosts = cx.hosts
	if type(hosts) ~= "table" or type(hosts.send) ~= "function" then return end
	local spec = if host.id ~= nil then host.id else host.name
	if spec == nil then return end
	remote_pending[pane] = true
	local ok = pcall(function()
		hosts:send(spec, { op = "sidebar-cols", pane = pane }, { timeout_ms = 2000 }):next(function(answer: any, err: any, fresh: any)
			remote_pending[pane] = nil
			if err or type(answer) ~= "table" then return end
			local cols = answer.cols
			if type(cols) ~= "number" or cols <= 0 then return end
			cols = math.floor(cols + 0.5)
			if remote_cols[pane] == cols then return end
			remote_cols[pane] = cols
			if fresh then follow_soon(fresh) end
		end)
	end)
	if not ok then remote_pending[pane] = nil end
end

local function panel_cols(cx: any, pane: number, host: any?): number?
	local h = host or current_host(cx)
	if h and h.kind ~= nil and h.kind ~= "local" then
		request_remote_cols(cx, h, pane)
		return remote_cols[pane]
	end
	if tern.plugin and tern.plugin.data and tern.fs and tern.fs.read then
		local ok, text = pcall(tern.fs.read, tern.plugin.data .. "/sidebar-cols-" .. tostring(pane), 32)
		if ok and type(text) == "string" then
			local cols = tonumber(text)
			if cols and cols > 0 then return math.floor(cols + 0.5) end
		end
	end
	local ok, value = pcall(tern.kv.get, COLS_PREFIX .. tostring(pane))
	if ok and type(value) == "number" and value > 0 then return math.floor(value + 0.5) end
	return nil
end

-- Block resize gives whole terminal columns, not the pane's pixel bounds.
-- Estimate the middle of the reported cell interval using Tern's grid settings.
local function target_share(cx: any, share: number, cols: number): number
	local settings = cx.settings
	local cell = settings:get("font_size") * 0.6
	local adjust = settings:get("adjust_cell_width")
	if type(adjust) == "number" then
		cell += adjust
	elseif type(adjust) == "string" then
		local percent = tonumber(adjust:match("^(.-)%%$"))
		if percent then cell *= 1 + percent / 100 end
	end
	cell = math.max(1, cell)
	local width = (cols + 0.5) * cell + 2 * settings:get("padding_x")
	-- Do not oscillate between two neighbouring cell counts.
	if math.abs(width - DEFAULT_WIDTH_PX) <= cell * 0.65 then return share end
	local gap = settings:get("pane_gap")
	local frame = 2 + (if type(gap) == "number" then gap else 4)
	return math.min(0.95, share * (DEFAULT_WIDTH_PX + frame) / (width + frame))
end

-- The window's tab list spans attached machines; a panel lives on the current
-- host, so tabs of other hosts must never be counted as a panel the user closed.
local function current_host_sessions(cx: any): {[number]: boolean}?
	local host = current_host(cx)
	if host and type(host.sessions) == "table" and #host.sessions > 0 then
		local set: {[number]: boolean} = {}
		for _, id in host.sessions do set[id] = true end
		return set
	end
	return nil
end

local function local_tabs(cx: any): {any}
	local sessions = current_host_sessions(cx)
	local out = {}
	for _, info in cx.session:tabs() do
		if sessions == nil or sessions[info.session] then table.insert(out, info) end
	end
	return out
end

local function host_is_local(cx: any): boolean
	local host = current_host(cx)
	return host == nil or host.kind == nil or host.kind == "local"
end

local function host_label(cx: any): string
	local host = current_host(cx)
	if host then
		if type(host.name) == "string" and host.name ~= "" then return host.name end
		if type(host.address) == "string" and host.address ~= "" then return host.address end
	end
	return i18n.t("sidebar.this_host", "this host")
end

-- A panel block lives on the current host; remote hosts need tern-projects
-- installed there too (host half).
local function host_panel_supported(cx: any): boolean
	if host_is_local(cx) then return true end
	local ok, types = pcall(function() return cx.session:block_types() end)
	if not ok or type(types) ~= "table" then return true end
	for _, t in types do
		if type(t) == "table" and t.kind == KIND then return true end
	end
	return false
end

local function first_leaf(node: any): number
	while not node.pane do node = node[1] end
	return node.pane
end

-- A sidebar occupies the first side of the tab's outer divider. A left
-- descendant of a down split is only a corner, not a sidebar.
local function is_sidebar(root: any, pane: number): boolean
	return root.split == "right" and root[1].pane == pane
end

local function left_share(cx: any, tab: number, pane: number): number?
	local layout = cx.session:layout(tab)
	if layout and is_sidebar(layout.root, pane) then return layout.root.ratio end
	return nil
end

local function set_share(cx: any, tab: number, pane: number)
	local layout = cx.session:layout(tab)
	if not layout or not is_sidebar(layout.root, pane) then return end
	local root = layout.root
	local want = current_share()
	if math.abs(root.ratio - want) > 0.0001 then
		cx.layout:set_ratio(tab, root.id, want)
	end
end

-- Strip just the panel from a read-only layout. Reuse unaffected subtrees.
local function work_tree(node: any, pane: number): any
	if node.pane then return if node.pane == pane then nil else node end
	local a, b = work_tree(node[1], pane), work_tree(node[2], pane)
	if not a or not b then return a or b end
	if a == node[1] and b == node[2] then return node end
	return {split = node.split, ratio = node.ratio, a, b}
end

local QUIET = {focus = false}

-- Tern can only split a leaf. Keep the first work pane beside Projects and
-- rebuild its original tree there, moving each other pane once, never closing it.
local function group_work(cx: any, tree: any, first: number): boolean
	if tree.pane then return true end
	local second = first_leaf(tree[2])
	return cx.layout:move(second, first, tree.split, QUIET)
		and group_work(cx, tree[1], first)
		and group_work(cx, tree[2], second)
end

-- Moves can renumber dividers. Match the new tree by pane, not old split id.
local function size_tree(cx: any, tab: number, node: any, want: any): boolean
	if want.pane then return node.pane == want.pane end
	if node.split ~= want.split then return false end
	if math.abs(node.ratio - want.ratio) > 0.0001 and not cx.layout:set_ratio(tab, node.id, want.ratio) then
		return false
	end
	return size_tree(cx, tab, node[1], want[1]) and size_tree(cx, tab, node[2], want[2])
end

local refused: {[number]: number} = {}
local function pin_left(cx: any, tab: number, pane: number, root: any)
	if root.pane or is_sidebar(root, pane) or refused[tab] == pane then return end
	local work = work_tree(root, pane)
	if work == root then return end -- floating or not yet present in the split tree
	local first = first_leaf(work)
	local edge = root
	while not edge[1].pane do edge = edge[1] end
	local beside = is_sidebar(edge, pane) and edge[2].pane == first
	-- Roll back only this synchronous rearrangement, never restore a snapshot
	-- across a hide/show (the user may have edited the layout in between).
	local before = cx.layout:snapshot()
	if (beside or cx.layout:move(pane, first, "left", QUIET)) and group_work(cx, work, first) then
		local layout = cx.session:layout(tab)
		local want = {split = "right", ratio = current_share(), {pane = pane}, work}
		if layout and size_tree(cx, tab, layout.root, want) then return end
	end
	refused[tab] = pane
	cx.layout:restore(before)
	cx:toast("error", i18n.t("sidebar.unavailable_title", "Projects sidebar unavailable"), i18n.t("sidebar.unavailable_body", "This tab cannot show a sidebar."))
end

-- Every panel pane in this window, by tab, and the window's pane list. Windows
-- attached to one host can each give a new tab a panel before seeing the
-- other's; the lowest id is the tab's panel, so they all keep the same one.
local function collect(cx: any): ({[number]: number}, {number}, {any})
	local by_tab: {[number]: number} = {}
	local all: {number} = {}
	local infos = cx.session:panes()
	local sessions = current_host_sessions(cx)
	local local_tab: {[number]: boolean} = {}
	if sessions ~= nil then
		for _, info in cx.session:tabs() do
			if sessions[info.session] then local_tab[info.id] = true end
		end
	end
	for _, p in infos do
		if p.block == KIND then
			table.insert(all, p.pane)
			if type(p.tab) == "number" and (sessions == nil or local_tab[p.tab]) then
				by_tab[p.tab] = math.min(by_tab[p.tab] or p.pane, p.pane)
			end
		end
	end
	return by_tab, all, infos
end

-- A plugin reload replaces the block type; panes from the old load show an
-- error until they are reopened. Close those so they are recreated.
local function drop_broken(cx: any)
	local _, all, infos = collect(cx)
	local broken: {number} = {}
	for _, p in infos do
		if p.block == KIND and type(p.error) == "string" and p.error ~= "" then table.insert(broken, p.pane) end
	end
	if not checked_reload then
		checked_reload = true
		if #all > 0 then
			for _, pane in all do
				local ok, read = pcall(function() return cx.session:read(pane) end)
				if ok and type(read) == "table" and read.kind == "plugin" and type(read.text) == "string" and string.find(read.text, "no block type", 1, true) then
					table.insert(broken, pane)
				end
			end
		end
	end
	if #broken > 0 then
		closing = true
		for _, pane in broken do
			pcall(function() cx.layout:close(pane) end)
			for tab, p in known do if p == pane then known[tab] = nil end end
			remote_cols[pane] = nil
			remote_pending[pane] = nil
		end
		closing = false
	end
end

local function shown_tab(cx: any): number?
	local focused = cx.session:focused()
	if not focused then return nil end
	return cx.session:tab_of(focused)
end

local function tab_exists(cx: any, tab: number): boolean
	for _, info in local_tabs(cx) do
		if info.id == tab then return true end
	end
	return false
end

local function tab_cwd(cx: any, tab: number, infos: {any}): string
	local focused = cx.session:focused()
	local fallback = ""
	for _, p in infos do
		if p.tab == tab and p.block ~= KIND and type(p.cwd) == "string" and p.cwd ~= "" then
			if p.pane == focused then return p.cwd end
			if fallback == "" then fallback = p.cwd end
		end
	end
	return fallback
end

local function send_cwd(cx: any, panel: number, infos: {any})
	local tab = cx.session:tab_of(panel)
	if tab == nil then return end
	local cwd = tab_cwd(cx, tab, infos)
	if cwd ~= "" then
		pcall(function() cx.session:event(panel, { ev = "action", id = "main", act = "follow-cwd", value = cwd }) end)
	end
end

local function sync_panel(cx: any, panel: number)
	pcall(function() cx.session:event(panel, { ev = "action", id = "main", act = "sidebar-sync" }) end)
end

-- A panel in `tab` at the current window's sidebar width.
local function ensure_panel(cx: any, tab: number, mode: string?, cwd: string?, by_tab: {[number]: number}): number?
	local layout = cx.session:layout(tab)
	if not layout or layout.zoomed then return nil end
	local pane = by_tab[tab]
	-- `by_tab` is built from pane metadata and the current host's tabs; the pane
	-- recorded for this tab is still its panel for as long as the window lists
	-- it (not parked, still a panel, and not moved to another tab), so reuse it
	-- instead of splitting in a second one.
	if pane == nil and known[tab] ~= nil then
		for _, p in cx.session:panes() do
			if p.pane == known[tab] and not p.parked and (p.block == KIND or p.block == nil) and (p.tab == nil or p.tab == tab) then
				pane = p.pane; by_tab[tab] = pane; break
			end
		end
	end
	if pane ~= nil then
		pin_left(cx, tab, pane, layout.root)
		return pane
	end
	local target = first_leaf(layout.root)
	-- Hidden tabs' panels stay quiet until they are shown (their sync activates them).
	local args = { mode or "projects", cwd or "", if tab ~= shown_tab(cx) then "passive" else "" }
	local created = cx:new_block(KIND, args, "split", { target = target, dir = "left", ratio = current_share(), focus = false })
	if created == nil then
		created = cx.layout:split(target, "left", { block = KIND, args = args }, { focus = false })
		if created ~= nil then set_share(cx, tab, created) end
	end
	if created ~= nil then
		by_tab[tab] = created
		known[tab] = created
		if not layout.root.pane then
			local placed = cx.session:layout(tab)
			if placed then pin_left(cx, tab, created, placed.root) end
		end
	end
	return created
end

local function close_panels(cx: any, list: {number})
	closing = true
	for _, pane in list do
		pcall(function() cx.layout:close(pane) end)
		remote_cols[pane] = nil
		remote_pending[pane] = nil
	end
	closing = false
end

local function close_all(cx: any, all: {number}, restore_tab: number?)
	local previous = prev_focus
	prev_focus = nil
	dragged_share = nil
	if cols_timer then cols_timer:cancel(); cols_timer = nil end
	measured_panel, measured_cols = nil, nil
	close_panels(cx, all)
	known = {}
	table.clear(refused)
	if restore_tab and previous and cx.session:tab_of(previous) == restore_tab then
		cx.layout:focus(previous)
	end
end

local follow: (any) -> ()

local function measure_width(cx: any, tab: number, panel: number)
	local cols = panel_cols(cx, panel)
	if measured_panel == panel and measured_cols == cols then return end
	if cols_timer then cols_timer:cancel() end
	measured_panel, measured_cols = panel, cols

	-- The host can temporarily report a previous pane's columns at mount.
	-- Only a delayed second reading may commit a ratio, never a focus event.
	cols_timer = tern.timer(if cols then 150 else 250, function(fresh: any)
		cols_timer = nil
		if not fresh or dragged_share or known[tab] ~= panel or shown_tab(fresh) ~= tab then return end
		if not cols or panel_cols(fresh, panel) ~= cols then
			follow(fresh)
			return
		end
		local share = left_share(fresh, tab, panel)
		if not share then return end
		default_share = target_share(fresh, share, cols)
		if math.abs(default_share - share) > 0.0001 then
			for id, pane in known do set_share(fresh, id, pane) end
		end
	end)
end

-- Keep a panel in every tab while open; remove them all while hidden.
follow = function(cx: any)
	if not cx or not host_panel_supported(cx) then return end
	drop_broken(cx)
	local tab = shown_tab(cx)
	if tab == nil then return end
	local by_tab, all, infos = collect(cx)
	if not read_open() then
		if #all > 0 then close_all(cx, all) end
		last_shown_tab = nil
		return
	end
	-- A panel that vanished from a tab that is still open was closed by the user.
	-- Judge that by the pane id recorded for the tab, not by `by_tab`: that map
	-- is derived from pane metadata (block kind, tab, the current host's
	-- sessions), so a listed pane whose metadata is not settled yet or whose tab
	-- is filtered out for this host is absent from it without having been
	-- closed. Only a pane id missing from the window's own pane list is gone.
	if not closing then
		local present: {[number]: boolean} = {}
		local has_panel: {[number]: boolean} = {}
		for _, p in infos do
			if not p.parked then present[p.pane] = true end
			if p.block == KIND and type(p.tab) == "number" and not p.parked then has_panel[p.tab] = true end
		end
		for known_tab, known_pane in known do
			-- A recorded panel that left the pane list is a user close only when its tab
			-- still exists and lists no other panel: another client may have replaced it
			-- (a duplicate cleanup, or a new panel made by another window).
			if not present[known_pane] and not has_panel[known_tab] and tab_exists(cx, known_tab) then
				write_open(false)
				close_all(cx, all)
				last_shown_tab = nil
				return
			end
		end
	end
	local extra: {number} = {}
	for _, p in infos do
		if p.block == KIND and type(p.tab) == "number" and by_tab[p.tab] ~= nil and by_tab[p.tab] ~= p.pane then
			table.insert(extra, p.pane)
			-- Keep `known` on the surviving panel for hidden tabs: a duplicate this window
			-- closes is not a panel the user closed. The shown tab is updated below, after
			-- `replaced` compares it.
			if p.tab ~= tab and known[p.tab] == p.pane then known[p.tab] = by_tab[p.tab] end
		end
	end
	close_panels(cx, extra)
	for _, info in local_tabs(cx) do
		ensure_panel(cx, info.id, "projects", tab_cwd(cx, info.id, infos), by_tab)
	end
	-- Keep `known` on each hidden tab's current panel too, so a panel another client
	-- replaced is not read as a user close on a later tick.
	for _, info in local_tabs(cx) do
		if info.id ~= tab and by_tab[info.id] ~= nil then known[info.id] = by_tab[info.id] end
	end
	for known_tab in known do
		if not tab_exists(cx, known_tab) then known[known_tab] = nil end
	end
	local panel = by_tab[tab]
	if panel == nil then return end
	local replaced = known[tab] ~= nil and known[tab] ~= panel
	known[tab] = panel
	if not dragged_share then measure_width(cx, tab, panel) end
	-- The tab's panel catches up with the view state and folder the user left in the last tab.
	if last_shown_tab ~= tab or replaced then
		local previous = if last_shown_tab ~= nil then by_tab[last_shown_tab] else nil
		if previous ~= nil and previous ~= panel then
			pcall(function() cx.session:event(previous, { ev = "action", id = "main", act = "sidebar-inactive" }) end)
		end
		sync_panel(cx, panel)
		send_cwd(cx, panel, infos)
	end
	last_shown_tab = tab
end

follow_soon = function(cx: any)
	if queued ~= nil then return end
	queued = tern.timer(0, function(fresh: any)
		queued = nil
		follow(fresh or cx)
	end)
end

-- Show the sidebar (creating panels in every tab when absent), optionally
-- switching the shown panel's mode, and focus it. Used by window commands.
local function show(cx: any, mode: string?, cwd: string?): number?
	if not host_panel_supported(cx) then
		if host_is_local(cx) then
			cx:toast("error", i18n.t("sidebar.unavailable_title", "Projects sidebar unavailable"), i18n.t("sidebar.unavailable_body", "This tab cannot show a sidebar."))
		else
			local name = host_label(cx)
			cx:toast(
				"error",
				i18n.t("sidebar.remote_unavailable_title", "Projects isn't available on {host}", { host = name }),
				i18n.t("sidebar.remote_unavailable_body", "Run `tern plugin install github.com/hal666/tern-projects` in a pane on {host}, then try again.", { host = name })
			)
		end
		return nil
	end
	drop_broken(cx)
	write_open(true)
	local tab = shown_tab(cx)
	if tab == nil then return nil end
	local by_tab, all, infos = collect(cx)
	for _, info in local_tabs(cx) do
		ensure_panel(cx, info.id, mode or "projects", tab_cwd(cx, info.id, infos), by_tab)
	end
	local panel = by_tab[tab]
	if panel == nil then
		cx:toast("error", i18n.t("sidebar.unavailable_title", "Projects sidebar unavailable"), i18n.t("sidebar.unavailable_body", "This tab cannot show a sidebar."))
		return nil
	end
	follow_soon(cx)
	local focused = cx.session:focused()
	if last_shown_tab ~= tab then
		local previous = if last_shown_tab ~= nil then by_tab[last_shown_tab] else nil
		if previous ~= nil and previous ~= panel then
			pcall(function() cx.session:event(previous, { ev = "action", id = "main", act = "sidebar-inactive" }) end)
		end
	end
	sync_panel(cx, panel)
	last_shown_tab = tab
	if mode ~= nil then
		cx.session:event(panel, { ev = "action", id = "main", act = "open=" .. mode .. ":" .. (cwd or ""), value = mode .. ":" .. (cwd or "") })
	end
	if focused ~= nil and focused ~= panel then prev_focus = focused end
	cx.layout:focus(panel)
	if cwd ~= nil and cwd ~= "" then
		cx.session:event(panel, { ev = "action", id = "main", act = "follow-cwd", value = cwd })
	end
	return panel
end

function M.show(cx: any, mode: string?, cwd: string?): number?
	return show(cx, mode, cwd)
end

-- Hide the sidebar in every tab and give focus back to the pane it covered.
function M.hide(cx: any)
	write_open(false)
	drop_broken(cx)
	local by_tab, all = collect(cx)
	local tab = shown_tab(cx)
	close_all(cx, all, if tab and by_tab[tab] == cx.session:focused() then tab else nil)
	last_shown_tab = nil
end

function M.toggle(cx: any, mode: string, cwd: string?)
	drop_broken(cx)
	local by_tab = collect(cx)
	local tab = shown_tab(cx)
	local panel = if tab ~= nil then by_tab[tab] else nil
	if panel ~= nil then
		local focused = cx.session:focused()
		if (focused ~= panel or mode == "projects") then
			-- Visible: hide it (same key again, or Projects while it is not focused).
			M.hide(cx)
			return
		end
	end
	show(cx, mode, cwd)
end

function M.focus(cx: any): boolean
	local by_tab = collect(cx)
	local tab = shown_tab(cx)
	local panel = if tab ~= nil then by_tab[tab] else nil
	if panel == nil then return false end
	cx.layout:focus(panel)
	return true
end

function M.start()
	if started then return end
	started = true
	-- Only user edits emit split_resized. A work split must never override
	-- the sidebar width, and a sidebar drag lasts only until close_all.
	tern.on("split_resized", function(ev: any, cx: any)
		local pane = known[ev.tab]
		if not pane or not cx then return end
		local layout = cx.session:layout(ev.tab)
		if not layout or layout.root.id ~= ev.split or not is_sidebar(layout.root, pane) then return end
		dragged_share = ev.ratio
		for tab, other in known do
			if tab ~= ev.tab then set_share(cx, tab, other) end
		end
	end)
	for _, name in { "focus", "tab_created", "tab_closed", "pane_created", "pane_closed", "session_ended", "zoom_changed" } do
		tern.on(name, function(ev: any, cx: any)
			if not cx then return end
			follow_soon(cx)
		end)
	end
	tern.on("budget", function(ev: any, cx: any)
		if ev and ev.state == "resumed" and cx then follow_soon(cx) end
	end)
	-- A light safety tick keeps the sidebar in the shown tab even after a
	-- missed event or a plugin reload.
	local function tick()
		tern.timer(1200, function(cx: any)
			-- Always reconcile: a reload with open=false must still close panels
			-- left over from the previous plugin load.
			if cx then follow(cx) end
			tick()
		end)
	end
	tick()
end

return M
