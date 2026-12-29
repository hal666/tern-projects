--!strict
-- Keep the full selection independent of the rendered page. Tern stops wiring
-- individual item actions on virtualized lists, so only mount one page at a time.
local c = require("./ui")
local fmt = require("./fmt")
local i18n = require("./i18n")
local ui = tern.ui
local PAGE = 50
local M = {}

function M.new(rows: {any}): any
	return {rows = rows, all = false, exceptions = {}, count = 0, page = 0}
end

local function checked(d: any, index: number): boolean
	return d.all ~= (d.exceptions[index] == true)
end

local function payload(d: any): any
	local values = table.create(d.count)
	for i, row in d.rows do
		if not checked(d, i) then continue end
		table.insert(values, {id = tostring(row.id), created_ms = row.created_ms})
	end
	return {op = "projects-remove", projects = tern.json.array(values)}
end

function M.action(d: any, act: string, value: string?): any
	if act == "batch-close" then return "close" end
	local total = #d.rows
	if total == 0 then return nil end
	if act == "batch-toggle" then
		local index = tonumber(value)
		if not index or not d.rows[index] then return nil end
		d.count += if checked(d, index) then -1 else 1
		d.exceptions[index] = not d.exceptions[index] or nil
		d.focus = index
	elseif act == "batch-all" or act == "batch-clear" then
		d.all = act == "batch-all"
		d.count = if d.all then total else 0
		table.clear(d.exceptions)
	elseif act == "batch-next" or act == "batch-prev" then
		d.page = math.clamp(d.page + (if act == "batch-next" then 1 else -1), 0, math.floor((total - 1) / PAGE))
		d.focus = d.page * PAGE + 1
	elseif act == "batch-apply" and d.count > 0 then
		d.error = nil
		return payload(d)
	end
	return nil
end

function M.key(d: any, k: Key): any
	local name = k.name
	if name == "escape" then return "close" end
	if name == "enter" then return M.action(d, "batch-apply") end
	if name == "a" and (k.ctrl or k.meta) then return M.action(d, if k.shift then "batch-clear" else "batch-all") end
	if #d.rows == 0 then return nil end
	if name == "page_up" or name == "page_down" then return M.action(d, if name == "page_up" then "batch-prev" else "batch-next") end
	if name == "space" or k.text == " " then return M.action(d, "batch-toggle", tostring(d.focus or 1)) end
	if name == "up" or name == "down" then
		d.focus = math.clamp((d.focus or 0) + (if name == "up" then -1 else 1), 1, #d.rows)
	elseif name == "home" then d.focus = 1
	elseif name == "end" then d.focus = #d.rows end
	if d.focus then d.page = math.floor((d.focus - 1) / PAGE) end
	return nil
end

local function item(d: any, i: number, busy: boolean): any
	local row = d.rows[i]
	local path = row.folders[1]
	local label = row.name or fmt.basename(path)
	local detail = fmt.path(path)
	if #detail > 32 then
		local tail = detail:match("([/\\][^/\\]+[/\\][^/\\]+)$")
		if tail and #tail + 4 < #detail then detail = (detail:match("^%a:") or "") .. "…" .. tail end
	end
	local on = checked(d, i)
	return ui.node("item", {
		key = tostring(i), role = "tern-projects.result", disabled = busy,
		label = label, detail = detail, title = table.concat(row.folders, "\n"),
		icon = if on then "check" else "folder",
		tone = if on then "accent" else "muted", mark = if on then "pick" else nil,
		aria = if on then i18n.t("batch.checked", "{label}, checked", {label = label}) else label,
		actions = {click = "batch-toggle=" .. tostring(i)},
	})
end

function M.view(d: any, busy: boolean): any
	local total = #d.rows
	local head = i18n.t("panel.project.remove_btn", "Remove project")
	local body = {}
	if total == 0 then
		table.insert(body, c.note(i18n.t("panel.section.no_projects_title", "No projects yet")))
	else
		table.insert(body, c.note(i18n.t("panel.project.remove_body", "Only removes the project from this list. Folders and chats are kept.")))
		table.insert(body, ui.el("div", {class = "tp-row"}, {
			c.note(i18n.t("batch.selection", "{count}/{total} selected", {count = d.count, total = total})),
			c.grow(),
			c.button(i18n.t("batch.all", "Select all"), "batch-all", {variant = "ghost", size = "xs", disabled = busy or d.count == total}),
			c.button(i18n.t("batch.clear", "Deselect all"), "batch-clear", {variant = "ghost", size = "xs", disabled = busy or d.count == 0}),
		}))
		local rows = {}
		for i = d.page * PAGE + 1, math.min(total, (d.page + 1) * PAGE) do table.insert(rows, item(d, i, busy)) end
		local key = "page" .. tostring(d.page)
		table.insert(body, ui.node("list", {
			key = key, role = "tern-projects.rows", max = 0.40,
			selected = if d.focus then "layer.batch.form." .. key .. "." .. tostring(d.focus) else nil,
		}, rows))
		if total > PAGE then
			table.insert(body, ui.el("div", {class = "tp-row"}, {
				c.icon_button("arrow-left", "batch-prev", i18n.t("common.previous_page", "Previous page"), {variant = "ghost", size = "sm", disabled = busy or d.page == 0}),
				c.grow(), c.note(tostring(d.page + 1) .. " / " .. tostring(math.ceil(total / PAGE))), c.grow(),
				c.icon_button("chev-r", "batch-next", i18n.t("common.next_page", "Next page"), {variant = "ghost", size = "sm", disabled = busy or (d.page + 1) * PAGE >= total}),
			}))
		end
	end
	if d.error then table.insert(body, c.banner("batch-error", "error", "warn", d.error)) end
	local apply = if busy then i18n.t("common.saving", "Saving…")
		else i18n.t("batch.remove", "Remove ({count})", {count = d.count})
	return ui.node("overlay", {
		key = "batch", modal = true, size = "sm", role = "tern-projects.dialog", head = head,
		["end"] = "layer.batch.close", foot = "layer.batch.foot", actions = {outside = "batch-close"},
	}, {
		c.icon_button("x", "batch-close", i18n.t("common.close", "Close"), {key = "close", variant = "ghost", disabled = busy}),
		ui.el("div", {key = "form", class = "tp-form"}, body),
		ui.el("div", {key = "foot", class = "tp-row"}, {
			c.button(i18n.t("common.cancel", "Cancel"), "batch-close", {variant = "ghost", disabled = busy}),
			c.grow(),
			c.button(apply, "batch-apply", {variant = "danger", disabled = busy or d.count == 0}),
		}),
	})
end

return M
