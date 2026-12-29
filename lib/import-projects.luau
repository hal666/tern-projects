--!strict
-- Only the desktop window has a database context. The local host decides
-- whether a read is needed and rechecks that decision when the rows arrive.
local i18n = require("./i18n")
local importer = {}

local QUERY = [[
SELECT CAST(p.id AS TEXT), p.name, p.icon, p.created_ms, f.path, count(*) OVER ()
FROM projects p JOIN project_folders f ON f.project_id = p.id
WHERE f.path NOT LIKE 'ssh://%'
ORDER BY p.created_ms DESC, p.id, f.position
]]

local function failed(cx: any, err: any)
	tern.log.error("Cannot import projects from library.sqlite: " .. tostring(err))
	if cx then cx:toast("error", i18n.t("library.import_failed", "Could not import saved projects"), tostring(err)) end
end

local function read_projects(cx: any, db: number, limit: number?)
	cx.db:query(db, QUERY, {limit = limit or 1000}):next(function(result: any, err: any, fresh: any)
		if err then failed(fresh, err); return end
		if not fresh then return end
		local rows = result.rows
		-- The API caps results without a truncation flag. For a large library,
		-- take another complete snapshot, never combine pages from two reads.
		if #rows > 0 and rows[1][6] ~= #rows then
			if not limit then read_projects(fresh, db, rows[1][6])
			else failed(fresh, i18n.t("library.project_changed", "The project changed or was removed. Refresh and try again.")) end
			return
		end
		fresh.hosts:send("local", {op = "import-projects", rows = rows}):next(function(answer: any, problem: any, current: any)
			if problem or answer.error then failed(current, problem or answer.error) end
		end)
	end)
end

local function open_library(answer: any, err: any, cx: any)
	if err or answer.error then failed(cx, err or answer.error); return end
	if answer.done or not cx then return end
	cx.db:open(answer.path, {read_only = true}):next(function(db: number, problem: any, fresh: any)
		if problem then failed(fresh, problem); return end
		if fresh then read_projects(fresh, db) end
	end)
end

function importer.start()
	-- A reload may already have missed window_start.
	tern.timer(0, function(cx: any)
		if cx and cx.db then cx.hosts:send("local", {op = "import-projects"}):next(open_library) end
	end)
end

return importer
