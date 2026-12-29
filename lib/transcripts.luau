--!strict
-- Pure JSONL readers. Discovery supplies one immutable file snapshot for both
-- search and preview, including both passes over a branching OMP/Pi session.
local transcripts = {}

local MAX_ROW = 1024 * 1024
local MAX_TREE = 200000
local MAX_BODY = 256 * 1024
local MAX_PREVIEW = 128 * 1024
local MAX_TURN = 64 * 1024
local MAX_TURNS = 400

type Checkpoint = (() -> ())?
type Turn = { role: string, markdown: string }

local function field(value: any, limit: number): string?
	if type(value) == "string" and #value <= limit and value:find("%S") and not value:find("%c") and utf8.len(value) then
		return value
	end
	return nil
end

local function trim(text: string): string
	local start = text:find("%S")
	if not start then return "" end
	if start == 1 and not text:find("%s$", -1) then return text end
	local last = text:match("^.*%S()") :: number
	return text:sub(start, last - 1)
end

local function oneLine(text: string, chars: number): string
	local line = trim((text:gsub("%s+", " ")))
	local at = utf8.offset(line, chars + 1)
	if not at or at > #line then return line end
	return line:sub(1, (utf8.offset(line, 0, at - 1) :: number) - 1) .. "…"
end

local function tail(text: string, bytes: number): string
	if #text <= bytes then return text end
	local start = #text - bytes + 1
	while start <= #text and text:byte(start) >= 128 and text:byte(start) < 192 do start += 1 end
	return text:sub(start)
end

local function bookends(text: string): string
	if #text <= MAX_BODY then return text end
	local cut = utf8.offset(text, 0, MAX_BODY / 2 + 1) :: number
	local gap = "\n…\n"
	return text:sub(1, cut - 1) .. gap .. tail(text, MAX_BODY - cut + 1 - #gap)
end

-- Embedded instructions can be separate content blocks or share a block with
-- real text. Skip through their closing tag, never exposing an unfinished one.
local USER_TAGS: {[string]: boolean} = {
	["task-resumption-reminder"] = true,
	["task-notification"] = true, ["local-command-caveat"] = true,
	["local-command-stdout"] = true, ["local-command-stderr"] = true,
	["command-name"] = true, ["command-message"] = true, ["command-args"] = true,
	environment_context = true, user_instructions = true, developer_instructions = true,
	INSTRUCTIONS = true, context = true, turn_aborted = true, collaboration_mode = true,
}

local function visible(text: any, user: boolean, checkpoint: Checkpoint): string?
	if type(text) ~= "string" or not utf8.len(text) then return nil end
	text = trim(text)
	if user and text:find("^# AGENTS%.md instructions") then
		local _, last = text:find("</INSTRUCTIONS>", 1, true)
		if not last then return nil end
		text = trim(text:sub(last + 1))
	end
	if text:find("<", 1, true) then
		local keep: {string}? = nil
		local first, pos, count = 1, 1, 0
		while true do
			local start, stop, tag = text:find("<([%a_%-]+)[%s>]", pos)
			if not start or not stop then break end
			pos = stop + 1
			if (user and USER_TAGS[tag]) or tag == "system-reminder" or tag == "thinking" or tag == "think" then
				keep = keep or {}
				table.insert(keep, text:sub(first, start - 1))
				local _, last = text:find("</" .. tag .. ">", pos, true)
				first = if last then last + 1 else #text + 1
				pos = first
			end
			count += 1
			if checkpoint and count % 256 == 0 then checkpoint() end
		end
		if keep then
			table.insert(keep, text:sub(first))
			text = trim(table.concat(keep))
		end
	end
	return if text ~= "" then text else nil
end

local function contentText(content: any, user: boolean, checkpoint: Checkpoint): string?
	if type(content) == "string" then return visible(content, user, checkpoint) end
	if type(content) ~= "table" then return nil end
	local first: string? = nil
	local parts: {string}? = nil
	local kind = if user then "input_text" else "output_text"
	for i, block in ipairs(content) do
		if checkpoint and i % 256 == 0 then checkpoint() end
		if type(block) ~= "table" or (block.type ~= "text" and block.type ~= kind) then continue end
		local text = block.text
		if type(text) ~= "string" or text == "" then continue end
		if first then
			parts = parts or {first}
			table.insert(parts, text)
		else
			first = text
		end
	end
	-- An injected reminder can span adjacent text blocks.
	return visible(if parts then table.concat(parts, "\n") else first, user, checkpoint)
end

-- Numeric timestamps in the session formats are milliseconds. Tern's os.time
-- reads date tables in local time, so convert RFC 3339 dates independently.
local MONTH_DAYS = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
local function timestamp(value: any): number?
	if type(value) == "number" then
		return if value >= 0 and value < 253402300800000 then math.floor(value) else nil
	end
	if type(value) ~= "string" or #value > 48 then return nil end
	local y, m, d, h, min, sec, rest = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt](%d%d):(%d%d):(%d%d)(.*)$")
	if not y then return nil end
	local year, month, day = tonumber(y) :: number, tonumber(m) :: number, tonumber(d) :: number
	local hour, minute, second = tonumber(h) :: number, tonumber(min) :: number, tonumber(sec) :: number
	if year < 1970 or month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59 then return nil end
	local leap = year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0)
	if day < 1 or day > (if leap and month == 2 then 29 else MONTH_DAYS[month]) then return nil end
	local fraction = rest:match("^%.(%d+)")
	local ms = 0
	if fraction then
		ms = tonumber((fraction .. "00"):sub(1, 3)) :: number
		rest = rest:sub(#fraction + 2)
	end
	local offset = 0
	if rest ~= "Z" and rest ~= "z" then
		local sign, oh, om = rest:match("^([+-])(%d%d):(%d%d)$")
		if not sign then return nil end
		local hours, minutes = tonumber(oh) :: number, tonumber(om) :: number
		if hours > 23 or minutes > 59 then return nil end
		offset = (hours * 60 + minutes) * (if sign == "-" then -1 else 1)
	end
	-- March-based years put the leap day at the end of a year.
	if month <= 2 then year -= 1; month += 12 end
	local days = year * 365 + year // 4 - year // 100 + year // 400
		+ (153 * (month - 3) + 2) // 5 + day - 1 - 719468
	return ((days * 24 + hour) * 60 + minute - offset) * 60000 + second * 1000 + ms
end

-- Avoid splitting (and thus duplicating) the entire file. For giant OMP tool
-- results keep just the envelope linking the messages on either side of it.
local function scan(raw: string, tree: boolean, checkpoint: Checkpoint, visit: (any, string) -> ())
	local start = if raw:sub(1, 3) == "\239\187\191" then 4 else 1
	local rows, bytes = 0, 0
	while start <= #raw do
		local stop = raw:find("\n", start, true) or #raw + 1
		local size = stop - start
		if size > 0 and size <= MAX_ROW then
			local line = raw:sub(start, stop - 1)
			local ok, row = pcall(tern.json.decode, line)
			if ok and type(row) == "table" and type(row.type) == "string" then visit(row, line) end
		elseif size > MAX_ROW and tree then
			local header = raw:sub(start, start + 4095):match('^(.-)"message"%s*:%s*{')
			if header then
				visit({
					type = "message",
					id = header:match('"id"%s*:%s*"([%w_%-]+)"'),
					parentId = header:match('"parentId"%s*:%s*"([%w_%-]+)"'),
					activeLeafId = header:match('"activeLeafId"%s*:%s*"([%w_%-]+)"'),
				}, header)
			end
		end
		start = stop + 1
		rows += 1
		bytes += size
		if checkpoint and (rows >= 32 or bytes >= 65536) then
			checkpoint()
			rows, bytes = 0, 0
		end
	end
end

-- Tern drops null-valued object members. Recover explicit tree resets without
-- mistaking a null inside tool arguments for a top-level key.
local function explicitNull(line: string, key: string): boolean
	local needle = '"' .. key .. '"'
	if not line:find(needle, 1, true) then return false end
	local i, depth, quoted = 1, 0, false
	while true do
		local at = line:find('[{}"\\]', i)
		if not at then return false end
		i = at + 1
		local token = line:byte(at)
		if token == 34 then
			if not quoted and depth == 1 and line:find("^" .. needle .. "%s*:%s*null", at) then return true end
			quoted = not quoted
		elseif quoted then
			if token == 92 then i += 1 end
		elseif token == 123 then depth += 1
		elseif token == 125 then depth -= 1 end
	end
end

-- A branch summary or a model change can select a leaf, too. A late result
-- written on a different branch names the leaf to keep in activeLeafId.
local function branch(raw: string, checkpoint: Checkpoint): {[string]: string | boolean}?
	if not raw:find('"parentId"', 1, true) then return nil end
	local parents: {[string]: string | boolean} = {}
	local leaf, fallback = "", ""
	local linked, count = false, 0
	scan(raw, true, checkpoint, function(row, line)
		local id = field(row.id, 256)
		if not id or count > MAX_TREE then return end
		local parent = field(row.parentId, 256)
		local hasParent = parent ~= nil or (row.parentId == nil and explicitNull(line, "parentId"))
		if hasParent then
			if row.type == "message" then linked = true end
			local active = field(row.activeLeafId, 256)
			if active and active ~= id then leaf = active
			elseif row.activeLeafId == nil and explicitNull(line, "activeLeafId") then leaf = ""
			else leaf, fallback = id, id end
		elseif row.type ~= "message" then return end
		parents[id] = parent or ""
		count += 1
	end)
	if not linked then return nil end
	if count > MAX_TREE then return {} end
	if leaf ~= "" and not parents[leaf] then leaf = fallback end
	-- Mark the selected chain in place. Also terminates on a corrupt cycle.
	local steps = 0
	while leaf ~= "" do
		local parent = parents[leaf]
		if type(parent) ~= "string" then break end
		parents[leaf] = true
		leaf = parent
		steps += 1
		if checkpoint and steps % 512 == 0 then checkpoint() end
	end
	return parents
end

-- Merge consecutive entries by speaker. Keep a bounded ring so eviction is
-- constant time even for thousands of tiny turns.
local function previewBuilder()
	local ring: {Turn} = {}
	local total, omitted, used = 0, 0, 0
	local role, size = "", 0
	local blocks: {string} = {}
	local function markdown(): string
		local joined = table.concat(blocks, "\n\n")
		if #joined <= MAX_TURN then return joined end
		local cut = "…\n\n"
		return cut .. tail(joined, MAX_TURN - #cut)
	end
	local function flush()
		if size == 0 then return end
		local text = markdown()
		while total - omitted >= MAX_TURNS or used + #text > MAX_PREVIEW do
			local index = omitted % MAX_TURNS + 1
			used -= #ring[index].markdown
			ring[index] = nil
			omitted += 1
		end
		ring[total % MAX_TURNS + 1] = {role = role, markdown = text}
		used += #text
		total += 1
		table.clear(blocks)
		size = 0
	end
	local function push(speaker: string, text: string)
		if role ~= speaker then flush(); role = speaker end
		table.insert(blocks, text)
		size += #text + 2
		if size > 2 * MAX_TURN then
			blocks = {markdown()}
			size = #blocks[1]
		end
	end
	local function finish(): ({Turn}, number)
		flush()
		if omitted == 0 then return ring, 0 end
		local turns: {Turn} = table.create(total - omitted)
		for i = omitted, total - 1 do table.insert(turns, ring[i % MAX_TURNS + 1]) end
		return turns, omitted
	end
	return push, finish
end

function transcripts.parse(agent: string, path: string, raw: string, preview: boolean, checkpoint: Checkpoint): any?
	local tree = agent == "omp" or agent == "pi"
	if not tree and agent ~= "claude" and agent ~= "codex" then return nil end
	local selected = if tree then branch(raw, checkpoint) else nil
	local stem = (path:match("([^/\\]+)$") or ""):gsub("%.jsonl$", "")
	local id: string? = nil
	local cwd: string? = nil
	local gitBranch: string? = nil
	local model: string? = nil
	local title: string? = nil
	local generated: string? = nil
	local sessionTitle: string? = nil
	local created: number? = nil
	local updated: number? = nil
	local firstUser: string? = nil
	local lastAssistant = ""
	local messages, size = 0, 0
	local body: {string} = {}
	local push, finish
	if preview then push, finish = previewBuilder() end
	local subagent = false
	local previousSource, previousRole, previousText = "", "", ""

	local function rememberTime(ms: number?)
		if ms then
			created = if created then math.min(created, ms) else ms
			updated = if updated then math.max(updated, ms) else ms
		end
	end
	local function location(row: any)
		cwd = cwd or field(row.cwd, 32768)
		local git = if type(row.git) == "table" then row.git else row
		local name = field(row.gitBranch, 1024) or field(git.branch, 1024)
		if name and name ~= "HEAD" then gitBranch = name end
	end
	local function name(value: any): string?
		local text = visible(value, true, checkpoint)
		return if text then oneLine(text, 120) else nil
	end
	local function add(role: any, content: any, source: string?)
		if role ~= "user" and role ~= "assistant" then return end
		local text = contentText(content, role == "user", checkpoint)
		if not text then return end
		-- Codex can persist the same send in both the UI event stream and
		-- model response items, in either order. Repeated real sends still count.
		if source then
			if previousSource ~= source and previousRole == role and previousText == text then
				previousSource, previousRole, previousText = "", "", ""
				return
			end
			previousSource, previousRole, previousText = source, role, text
		end
		if role == "user" then firstUser = firstUser or text
		else lastAssistant = text end
		messages += 1
		table.insert(body, text)
		size += #text + 1
		if size > MAX_BODY * 2 then
			body = {bookends(table.concat(body, "\n"))}
			size = #body[1]
		end
		if push then push(role, text) end
	end

	scan(raw, false, checkpoint, function(row, _line)
		local kind = row.type
		if tree then
			local msg = if type(row.message) == "table" then row.message else row
			if kind == "session" then
				id = field(row.id, 512) or id
				location(row)
				model = field(row.modelId, 256) or field(row.model, 256) or model
				sessionTitle = name(row.title) or sessionTitle
			elseif kind == "title" then title = title or name(row.title)
			elseif kind == "title_change" then generated = name(row.title) or generated
			elseif kind == "session_info" then generated = name(row.name) or generated
			elseif kind == "session_summary" then
				sessionTitle = name(row.title) or name(row.summary) or sessionTitle
			elseif selected and (kind == "message" or row.parentId ~= nil) and selected[row.id] ~= true then
				return
			elseif kind == "model_change" then
				model = field(row.modelId, 256) or field(row.model, 256) or model
			elseif kind == "message" then
				if msg.role == "assistant" then model = field(msg.model, 256) or model end
				add(msg.role, msg.content)
			end
			rememberTime(timestamp(row.timestamp) or timestamp(msg.timestamp))
		elseif agent == "claude" then
			if row.isSidechain == true or row.isMeta == true or row.isCompactSummary == true then return end
			local origin = if type(row.origin) == "table" then row.origin.kind else row.origin
			if type(origin) == "string" and origin ~= "human" then return end
			location(row)
			rememberTime(timestamp(row.timestamp))
			local msg = if type(row.message) == "table" then row.message else row
			if kind == "custom-title" then title = name(msg.customTitle) or name(row.customTitle) or title
			elseif kind == "ai-title" then generated = name(msg.aiTitle) or name(row.aiTitle) or generated
			elseif kind == "attachment" then
				local item = row.attachment
				if type(item) == "table" and item.type == "queued_command" and item.commandMode == "prompt" then
					add("user", item.prompt)
				end
			elseif kind == "user" or kind == "assistant" then
				if kind == "assistant" then
					if msg.model == "<synthetic>" then return end
					model = field(msg.model, 256) or model
				end
				add(kind, msg.content or row.content)
			end
		else
			local payload = row.payload
			if type(payload) ~= "table" or subagent then return end
			rememberTime(timestamp(row.timestamp))
			if kind == "session_meta" then
				local source = payload.source
				if payload.thread_source == "subagent" or source == "subagent"
					or (type(source) == "table" and source.subagent ~= nil) then
					subagent = true
					return
				end
				id = id or field(payload.id, 512)
				location(payload)
				rememberTime(timestamp(payload.timestamp))
				model = field(payload.model, 256) or model
				title = name(payload.name) or name(payload.title) or title
			elseif kind == "turn_context" then
				location(payload)
				model = field(payload.model, 256) or model
			elseif kind == "response_item" and payload.type == "message" then
				add(payload.role, payload.content or payload.output, kind)
			elseif kind == "event_msg" then
				if payload.type == "user_message" then add("user", payload.message, kind)
				elseif payload.type == "agent_message" then add("assistant", payload.message, kind)
				elseif payload.type == "thread_name_updated" then title = name(payload.thread_name) or title end
			end
		end
	end)
	if not firstUser or subagent then return nil end
	if agent == "codex" then
		if not id and stem:find("^rollout%-") then
			local uuid = stem:sub(-36)
			if uuid:find("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x+$") then id = uuid end
		end
	else
		id = id or field(stem, 512)
	end
	if not id then return nil end
	local label = title or generated or sessionTitle or oneLine(firstUser, if agent == "codex" then 120 else 80)
	local result: any = {
		id = id, title = label, cwd = cwd or "", branch = gitBranch, model = model,
		created_ms = created or 0, updated_ms = updated or 0,
		messages = messages, last_assistant = if lastAssistant == "" then "" else oneLine(lastAssistant, 300),
		body = bookends(label .. "\n" .. table.concat(body, "\n")),
	}
	if finish then result.turns, result.omitted = finish() end
	return result
end

return transcripts
