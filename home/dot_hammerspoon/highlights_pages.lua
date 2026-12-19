-- Pure Highlights page-key state machine, jump runner, and alert copy (hs-free).
local M = {}

M.KEY_TIMEOUT_SECONDS = 1.0
M.MAX_COUNT_DIGITS = 6
M.MAX_JUMPS = 100
M.POSITION_EPSILON = 1e-3
M.POLL_SECONDS = 0.05
M.LAND_TIMEOUT_SECONDS = 0.75
M.PAGE_REQUEST_POLL_SECONDS = 0.1
M.PAGE_REQUEST_TIMEOUT_SECONDS = 8
M.PAGE_REQUEST_RECHECK_SECONDS = 0.4
M.BUSY_MESSAGE = "Still jumping pages"
M.SCROLL_HALF_FRACTION = 0.5
M.SCROLL_LINE_POINTS = 20

local SCROLL_KEYS = {
	d = { direction = "down", amount = "half" },
	u = { direction = "up", amount = "half" },
	e = { direction = "down", amount = "line" },
	y = { direction = "up", amount = "line" },
}

local function safe_can_arm(can_arm)
	local ok, result = pcall(can_arm)
	return ok and result == true
end

local function has_cmd_or_alt(key)
	return key.cmd == true or key.alt == true
end

local function key_plain(key)
	if type(key.plain) == "string" then
		return key.plain
	end
	return key.chars
end

local function idle_command(key)
	if has_cmd_or_alt(key) then
		return nil
	end
	if key.ctrl and not key.shift then
		local scroll = SCROLL_KEYS[key_plain(key)]
		if scroll ~= nil then
			return {
				kind = "scroll",
				direction = scroll.direction,
				amount = scroll.amount,
				autorepeat = key.autorepeat == true,
			}
		end
	end
	if key.autorepeat then
		return nil
	end
	if key.chars == "g" and not key.shift and not key.ctrl then
		return "pending_g"
	end
	if key.chars == "G" and key.ctrl ~= true then
		return { kind = "goto", target = "last" }
	end
	if not key.shift and not key.ctrl and type(key.chars) == "string" and key.chars:match("^[1-9]$") then
		return "count"
	end
	if key.ctrl and not key.shift and key_plain(key) == "o" then
		return { kind = "back" }
	end
	if key.ctrl and not key.shift and key_plain(key) == "i" then
		return { kind = "forward" }
	end
	return nil
end

--- Create the `gg` / `G` / count / Ctrl-O / Ctrl-I / scroll key state machine.
function M.new_keys(opts)
	opts = opts or {}
	local timeout = tonumber(opts.timeout) or M.KEY_TIMEOUT_SECONDS
	local self = { _state = "idle", _text = "", _last_at = 0 }

	function self:cancel()
		self._state = "idle"
		self._text = ""
	end

	function self:is_pending()
		return self._state ~= "idle"
	end

	local function arm(self, state, text, now)
		self._state = state
		self._text = text or ""
		self._last_at = now
		return { swallow = true }
	end

	local function handle_idle(self, key, now, can_arm)
		local action = idle_command(key)
		if action == nil then
			return { swallow = false }
		end
		if not safe_can_arm(can_arm) then
			return { swallow = false }
		end
		if action == "pending_g" then
			return arm(self, "g", "", now)
		elseif action == "count" then
			return arm(self, "count", key.chars, now)
		end
		return { swallow = true, command = action }
	end

	function self:on_key(key, now, can_arm)
		key = type(key) == "table" and key or {}
		now = tonumber(now) or 0
		can_arm = type(can_arm) == "function" and can_arm or function()
			return false
		end

		if self._state ~= "idle" and now - self._last_at > timeout then
			self:cancel()
			return handle_idle(self, key, now, can_arm)
		end
		if self._state == "idle" then
			return handle_idle(self, key, now, can_arm)
		end
		if key.autorepeat then
			return { swallow = true }
		end
		if key.escape then
			self:cancel()
			return { swallow = true }
		end

		local chord = has_cmd_or_alt(key) or (key.ctrl and key_plain(key) ~= "o")
		if chord then
			self:cancel()
			return handle_idle(self, key, now, can_arm)
		end

		if self._state == "g" then
			if key.chars == "g" and not key.shift and not key.ctrl then
				self:cancel()
				return { swallow = true, command = { kind = "goto", target = "first" } }
			end
			self:cancel()
			return handle_idle(self, key, now, can_arm)
		end

		if self._state == "count" then
			if type(key.chars) == "string" and key.chars:match("^%d$") then
				local next_text = self._text .. key.chars
				if #next_text > M.MAX_COUNT_DIGITS then
					self:cancel()
					return { swallow = true }
				end
				return arm(self, "count", next_text, now)
			end
			if (key.chars == "g" or key.chars == "G") and not key.ctrl then
				local target = tonumber(self._text)
				self:cancel()
				return { swallow = true, command = { kind = "goto", target = target } }
			end
			self:cancel()
			return handle_idle(self, key, now, can_arm)
		end
		self:cancel()
		return handle_idle(self, key, now, can_arm)
	end

	return self
end

--- Parse the physical page and page count from a Highlights window title.
function M.parse_title(title)
	if type(title) ~= "string" then
		return nil
	end
	local page, count = title:match("[%s%-%–%—]+[Pp][Aa][Gg][Ee]%s+(%d+)%s+[Oo][Ff]%s+(%d+)%s*$")
	page, count = tonumber(page), tonumber(count)
	if page == nil or count == nil or page < 1 or count < 1 or page > count then
		return nil
	end
	return page, count
end

--- Parse the decoded query parameters from a bob-highlights-page URL.
function M.parse_page_request(params)
	if type(params) ~= "table" then
		return nil, "missing parameters"
	end
	local path = params.path
	if type(path) ~= "string" or path == "" then
		return nil, "missing path"
	end
	if path:sub(1, 1) ~= "/" or path:find("\0", 1, true) ~= nil or path:lower():sub(-4) ~= ".pdf" then
		return nil, "invalid path"
	end
	local page = params.page
	if type(page) ~= "string" or page:match("^%d+$") == nil then
		return nil, "invalid page"
	end
	page = tonumber(page)
	if page == nil or page < 1 or page > 999999 then
		return nil, "invalid page"
	end
	local raw_y = params.y
	local y = nil
	if raw_y ~= nil and raw_y ~= "" then
		if type(raw_y) ~= "string" then
			return nil, "invalid y"
		end
		if raw_y:match("^%d+$") == nil and raw_y:match("^%d+%.%d*$") == nil and raw_y:match("^%.%d+$") == nil then
			return nil, "invalid y"
		end
		local parsed_y = tonumber(raw_y)
		if parsed_y == nil or parsed_y ~= parsed_y or parsed_y < 0 or parsed_y > 1 then
			return nil, "invalid y"
		end
		y = parsed_y
	end
	return { path = path, page = page, y = y }
end

--- Compare two decoded paths by device/inode when available, otherwise by path.
function M.same_file(path_a, path_b, attributes)
	if type(path_a) ~= "string" or type(path_b) ~= "string" then
		return false
	end
	if type(attributes) == "function" then
		local ok_a, attrs_a = pcall(attributes, path_a)
		local ok_b, attrs_b = pcall(attributes, path_b)
		if
			ok_a
			and ok_b
			and type(attrs_a) == "table"
			and type(attrs_b) == "table"
			and attrs_a.dev ~= nil
			and attrs_a.ino ~= nil
			and attrs_b.dev ~= nil
			and attrs_b.ino ~= nil
		then
			return attrs_a.dev == attrs_b.dev and attrs_a.ino == attrs_b.ino
		end
	end
	return path_a == path_b
end

--- Advance the URL request's wait state using one front/document/page snapshot.
function M.page_request_step(state, observation)
	state = type(state) == "table" and state or {}
	observation = type(observation) == "table" and observation or {}
	if observation.frontmost ~= true then
		if state.saw_front == true then
			return "cancel"
		end
		state.stable_page = nil
		return "wait"
	end
	state.saw_front = true
	if
		observation.busy == true
		or observation.same_document ~= true
		or observation.has_pdf_view ~= true
		or observation.title_valid ~= true
		or type(observation.page) ~= "number"
		or observation.page < 1
		or observation.page % 1 ~= 0
	then
		state.stable_page = nil
		return "wait"
	end
	if state.stable_page == observation.page then
		return "ready", observation.page
	end
	state.stable_page = observation.page
	return "wait"
end

local function is_finite(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function normalize_position(entry, y_override)
	if type(entry) == "number" then
		if not is_finite(entry) or entry < 1 or entry % 1 ~= 0 then
			return nil
		end
		if y_override ~= nil then
			if not is_finite(y_override) or y_override < 0 or y_override > 1 then
				return nil
			end
			return { page = entry, y = y_override }
		end
		return entry
	end
	if type(entry) == "table" and is_finite(entry.page) and entry.page >= 1 and entry.page % 1 == 0 then
		local y = y_override ~= nil and y_override or entry.y
		if y == nil then
			return entry.page
		end
		if not is_finite(y) or y < 0 or y > 1 then
			return nil
		end
		return { page = entry.page, y = y }
	end
	return nil
end

local function position_parts(entry)
	if type(entry) == "number" then
		return entry, 0
	end
	if type(entry) == "table" and type(entry.page) == "number" then
		local y = type(entry.y) == "number" and entry.y or 0
		return entry.page, y
	end
	return nil, nil
end

local function same_position(a, b)
	local page_a, y_a = position_parts(a)
	local page_b, y_b = position_parts(b)
	if page_a == nil or page_b == nil then
		return false
	end
	return page_a == page_b and math.abs(y_a - y_b) <= M.POSITION_EPSILON
end

--- Add a position (integer page or `{ page, y }`) to one document's bounded, duplicate-free jump stack.
function M.push_jump(jumps, document, position, y)
	if type(jumps) ~= "table" or type(document) ~= "string" or document == "" then
		return false
	end
	local entry = normalize_position(position, y)
	if entry == nil then
		return false
	end
	local stack = jumps[document]
	if type(stack) ~= "table" then
		stack = {}
		jumps[document] = stack
	end
	if same_position(stack[#stack], entry) then
		return false
	end
	stack[#stack + 1] = entry
	while #stack > M.MAX_JUMPS do
		table.remove(stack, 1)
	end
	return true
end

--- Create an empty back/forward jump history (one stack per PDF per side).
function M.new_history()
	return { back = {}, forward = {} }
end

--- Add a half-page or line scroll command to a coalesced batch.
function M.add_scroll(batch, command)
	if type(batch) ~= "table" then
		batch = { half = 0, line = 0, fresh = false }
	end
	batch.half = tonumber(batch.half) or 0
	batch.line = tonumber(batch.line) or 0
	batch.fresh = batch.fresh == true
	command = type(command) == "table" and command or {}
	local amount = command.amount
	local direction = command.direction
	if (amount == "half" or amount == "line") and (direction == "up" or direction == "down") then
		local sign = direction == "down" and 1 or -1
		batch[amount] = batch[amount] + sign
	end
	if command.autorepeat ~= true then
		batch.fresh = true
	end
	return batch
end

--- Apply a coalesced signed scroll batch using current PDF geometry.
function M.scroll(batch, deps)
	batch = type(batch) == "table" and batch or {}
	deps = type(deps) == "table" and deps or {}
	local geometry, reason
	if type(deps.scroll_geometry) == "function" then
		local ok, value, why = pcall(deps.scroll_geometry)
		if ok then
			geometry, reason = value, why
		else
			reason = tostring(value)
		end
	end
	if
		type(geometry) ~= "table"
		or type(geometry.value) ~= "number"
		or type(geometry.view_h) ~= "number"
		or type(geometry.document_h) ~= "number"
	then
		return { status = "failed", kind = "scroll", reason = reason or "couldn't find the PDF view" }
	end
	local delta = (tonumber(batch.half) or 0) * geometry.view_h * M.SCROLL_HALF_FRACTION
		+ (tonumber(batch.line) or 0) * M.SCROLL_LINE_POINTS
	local maximum = geometry.document_h - geometry.view_h
	if maximum <= 0 or delta == 0 then
		return { status = "edge", kind = "scroll" }
	end
	local target = math.max(0, math.min(1, geometry.value + delta / maximum))
	if math.abs(target - geometry.value) < 1e-6 then
		return { status = "edge", kind = "scroll" }
	end
	local ok, result, set_reason = pcall(function()
		if type(deps.set_scroll_value) ~= "function" then
			return false, "the PDF didn't scroll"
		end
		return deps.set_scroll_value(geometry, target)
	end)
	if ok and result == true then
		return { status = "done", kind = "scroll", from = geometry.value, to = target }
	end
	if not ok then
		set_reason = tostring(result)
	elseif type(result) == "string" and set_reason == nil then
		set_reason = result
	end
	return { status = "failed", kind = "scroll", reason = set_reason or "the PDF didn't scroll" }
end

--- Pop the newest entry not equal to the current position, returning `page, y`.
function M.pop_jump(jumps, document, current)
	if type(jumps) ~= "table" or type(document) ~= "string" then
		return nil
	end
	local stack = jumps[document]
	if type(stack) ~= "table" then
		return nil
	end
	while #stack > 0 do
		local top = stack[#stack]
		if current ~= nil and same_position(top, current) then
			table.remove(stack)
		elseif normalize_position(top) == nil then
			table.remove(stack)
		else
			break
		end
	end
	local popped = table.remove(stack)
	if type(popped) == "number" then
		return popped, nil
	end
	if type(popped) == "table" and type(popped.page) == "number" then
		return popped.page, popped.y
	end
	return nil
end

local function call(fn, ...)
	if type(fn) ~= "function" then
		return false, nil, "missing dependency"
	end
	local ok, first, second = pcall(fn, ...)
	if not ok then
		return false, nil, tostring(first)
	end
	return true, first, second
end

local function read_page_info(deps)
	local ok, info, reason = call(deps.page_info)
	if not ok or type(info) ~= "table" then
		return nil, reason or (type(info) == "string" and info) or "couldn't read Highlights' page number"
	end
	if type(info.page) ~= "number" or type(info.count) ~= "number" or type(info.document) ~= "string" then
		return nil, "couldn't read Highlights' page number"
	end
	return info
end

local function safe_now(deps)
	local ok, value = call(deps.now)
	if ok and type(value) == "number" then
		return value
	end
	return os.clock()
end

local function read_departure(deps, info)
	if type(deps.viewport_position) == "function" then
		local ok, pos = call(deps.viewport_position, info)
		if
			ok
			and type(pos) == "table"
			and is_finite(pos.page)
			and pos.page >= 1
			and pos.page <= info.count
			and pos.page % 1 == 0
			and is_finite(pos.y)
			and pos.y >= 0
			and pos.y <= 1
		then
			return { page = pos.page, y = pos.y }
		end
	end
	return info.page
end

--- Run a page jump, polling the title and geometry until one mechanism lands.
--- History holds a back stack and a forward stack per PDF. A command changes
--- history only once its jump lands (`done`), except a back/forward target is
--- popped up front and restored on failure.
function M.run(command, history, deps, on_done)
	command = type(command) == "table" and command or {}
	if type(history) ~= "table" then
		history = {}
	end
	if type(history.back) ~= "table" then
		history.back = {}
	end
	if type(history.forward) ~= "table" then
		history.forward = {}
	end
	deps = type(deps) == "table" and deps or {}
	on_done = type(on_done) == "function" and on_done or function() end
	local completed = false
	local function finish(result)
		if completed then
			return
		end
		completed = true
		pcall(on_done, result)
	end

	local info = read_page_info(deps)
	if info == nil then
		finish({ status = "failed", kind = command.kind, reason = "couldn't read Highlights' page number" })
		return
	end
	local departure = read_departure(deps, info)
	local departure_page = type(departure) == "table" and departure.page or departure

	local target = command.target
	local target_y = nil
	if command.kind == "goto" then
		if target == "first" then
			target = 1
		elseif target == "last" then
			target = info.count
		end
		if type(target) ~= "number" or target < 1 or target > info.count or target % 1 ~= 0 then
			finish({ status = "out_of_range", kind = "goto", page = target, count = info.count, from = info.page })
			return
		end
		if is_finite(command.y) and command.y >= 0 and command.y <= 1 then
			target_y = command.y
		end
	elseif command.kind == "back" then
		target, target_y = M.pop_jump(history.back, info.document, departure)
		if target == nil then
			finish({ status = "empty", kind = "back", page = nil, count = info.count, from = info.page })
			return
		end
	elseif command.kind == "forward" then
		target, target_y = M.pop_jump(history.forward, info.document, departure)
		if target == nil then
			finish({ status = "empty", kind = "forward", page = nil, count = info.count, from = info.page })
			return
		end
	else
		finish({ status = "failed", kind = command.kind, reason = "unknown page command" })
		return
	end

	local result_from = target_y ~= nil and departure_page or info.page

	local function record_landed()
		if command.kind == "goto" then
			local changed
			if target_y ~= nil then
				changed = not same_position(departure, { page = target, y = target_y })
			else
				changed = target ~= info.page
			end
			if changed then
				M.push_jump(history.back, info.document, departure)
				history.forward[info.document] = nil
			end
		elseif command.kind == "back" then
			M.push_jump(history.forward, info.document, departure)
		elseif command.kind == "forward" then
			M.push_jump(history.back, info.document, departure)
		end
	end

	local function failed(reason)
		local restore = target_y ~= nil and { page = target, y = target_y } or target
		if command.kind == "back" then
			M.push_jump(history.back, info.document, restore)
		elseif command.kind == "forward" then
			M.push_jump(history.forward, info.document, restore)
		end
		finish({
			status = "failed",
			kind = command.kind,
			page = target,
			count = info.count,
			from = result_from,
			reason = reason,
		})
	end

	local expected_document = command.document or info.document
	local function is_same_document(current)
		if current == nil then
			return false
		end
		if type(deps.same_document) == "function" then
			local same_ok, same = call(deps.same_document, current.document, expected_document)
			return same_ok and same == true
		end
		return current.document == expected_document
	end

	local function anchor_landed(y)
		local landed_ok, landed = call(deps.landed, target, y)
		return landed_ok and landed == true
	end

	local attempts = {
		{ name = "scroll_bar", fn = deps.scroll_to, y = target_y },
		{ name = "scroll_to_visible", fn = deps.scroll_to_visible, y = nil },
	}
	local function complete(via)
		record_landed()
		finish({
			status = "done",
			kind = command.kind,
			page = target,
			count = info.count,
			from = result_from,
			via = via,
			origin = command.origin,
		})
	end
	local run_attempts
	local function on_landed(via, allow_recheck)
		if command.origin ~= "url" or not allow_recheck then
			complete(via)
			return
		end
		local function recheck()
			if completed then
				return
			end
			local current = read_page_info(deps)
			local same_document = is_same_document(current)
			if same_document then
				if via == "scroll_bar" and target_y ~= nil then
					if not anchor_landed(target_y) then
						run_attempts(false)
						return
					end
				elseif current.page ~= target then
					run_attempts(false)
					return
				end
			end
			complete(via)
		end
		local recheck_ok = call(deps.after, M.PAGE_REQUEST_RECHECK_SECONDS, recheck)
		if not recheck_ok then
			complete(via)
		end
	end
	run_attempts = function(allow_recheck)
		local attempt_index = 0
		local started_count = 0
		local function attempt_next()
			attempt_index = attempt_index + 1
			local attempt = attempts[attempt_index]
			if attempt == nil then
				failed(started_count == 0 and "couldn't find the PDF view" or "didn't reach page " .. tostring(target))
				return
			end
			local precheck = read_page_info(deps)
			if precheck ~= nil and not is_same_document(precheck) then
				failed("the PDF changed")
				return
			end
			local ok, started
			if attempt.y ~= nil then
				ok, started = call(attempt.fn, target, attempt.y)
			else
				ok, started = call(attempt.fn, target)
			end
			if not ok or started ~= true then
				attempt_next()
				return
			end
			started_count = started_count + 1
			local deadline = safe_now(deps) + M.LAND_TIMEOUT_SECONDS
			local function poll()
				if completed then
					return
				end
				local current = read_page_info(deps)
				if current ~= nil and not is_same_document(current) then
					failed("the PDF changed")
					return
				end
				local is_landed = false
				if current ~= nil and is_same_document(current) then
					if attempt.y ~= nil then
						is_landed = anchor_landed(attempt.y)
					else
						local landed_ok, landed = call(deps.landed, target)
						is_landed = (current.page == target) or (landed_ok and landed == true)
					end
				end
				if is_landed then
					if attempt.name == "scroll_to_visible" then
						call(deps.log, "Highlights page scroll-bar jump missed; AXScrollToVisible landed")
					end
					on_landed(attempt.name, allow_recheck)
					return
				end
				if safe_now(deps) >= deadline then
					attempt_next()
					return
				end
				local after_ok = call(deps.after, M.POLL_SECONDS, poll)
				if not after_ok then
					attempt_next()
				end
			end
			poll()
		end
		attempt_next()
	end
	run_attempts(true)
end

--- Alert copy. Successful jumps and scrolls deliberately return nil.
function M.message(result)
	result = result or {}
	if result.kind == "scroll" then
		if result.status == "failed" then
			return string.format("Couldn't scroll the PDF: %s", tostring(result.reason or "the PDF didn't scroll"))
		end
		return nil
	end
	if result.status == "busy" then
		return M.BUSY_MESSAGE
	elseif result.status == "done" then
		if result.origin == "url" then
			local message = string.format("Page %s of %s", tostring(result.page), tostring(result.count))
			if type(result.from) == "number" and result.from ~= result.page then
				message = message .. string.format(" · ⌃O back to p. %s", tostring(result.from))
			end
			return message
		end
		return nil
	elseif result.status == "out_of_range" then
		local noun = result.count == 1 and "page" or "pages"
		return string.format("No page %s — this PDF has %s %s", tostring(result.page), tostring(result.count), noun)
	elseif result.status == "empty" then
		if result.kind == "forward" then
			return "No later page"
		end
		return "No earlier page"
	elseif result.status == "failed" then
		if result.reason == "couldn't read Highlights' page number" then
			return "Couldn't read Highlights' page number"
		end
		if result.kind == "back" then
			return string.format("Couldn't go back to page %s: %s", tostring(result.page), tostring(result.reason))
		end
		if result.kind == "forward" then
			return string.format("Couldn't go forward to page %s: %s", tostring(result.page), tostring(result.reason))
		end
		return string.format("Couldn't jump to page %s: %s", tostring(result.page), tostring(result.reason))
	end
	return nil
end

return M
