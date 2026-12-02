-- Annotate-on-submit session runtime for the ⌃⌥⇧S screenshot flow.
-- Owns the picker's dim backdrop after the hand-off, freezes the region with
-- `macscrot --stage`, collects box/pin/redaction marks through the pure
-- screenshot_marks_model, and ships with `macscrot --ship`.
-- Every coordinate is region-local points (origin at the region top-left) unless
-- a helper documents another space.
local Model = require("screenshot_marks_model")
local MacNotify = require("mac_notify")

local M = {}

local IDLE_TIMEOUT = 600
local FADE_IN = 0.12
local FADE_OUT = 0.1
local DEFAULT_CAPTURE_DELAY = 0.08
local TASK_PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
local PILL_FONT = ".AppleSystemUIFont"
local PILL_BOLD_FONT = ".AppleSystemUIFontBold"
local PILL_PAD_X = 8
local PILL_PAD_Y = 5
local DOT_RADIUS = 4

local session = nil

local function home_dir()
	local home = os.getenv("HOME")
	if type(home) == "string" and home ~= "" then
		return home
	end
	return "~"
end

local function default_macscrot_path()
	return home_dir() .. "/bin/macscrot"
end

local function default_staging_dir()
	return home_dir() .. "/tmp/screenshots/.staging/"
end

local function default_clock()
	if hs and hs.timer and type(hs.timer.secondsSinceEpoch) == "function" then
		local ok, value = pcall(hs.timer.secondsSinceEpoch)
		if ok and type(value) == "number" then
			return value
		end
	end
	return os.time()
end

local function default_reduce_motion()
	if hs and type(hs.execute) == "function" then
		local ok, output = pcall(hs.execute, "/usr/bin/defaults read com.apple.universalaccess reduceMotion")
		if ok and type(output) == "string" then
			return tonumber(output:match("%d+")) == 1
		end
	end
	return false
end

local function staging_dir_of(opts)
	if opts and type(opts.stagingDir) == "string" and opts.stagingDir ~= "" then
		local dir = opts.stagingDir
		if dir:sub(-1) ~= "/" then
			dir = dir .. "/"
		end
		return dir
	end
	return default_staging_dir()
end

local function is_staging_path(dir, path)
	if type(path) ~= "string" then
		return false
	end
	if path:sub(1, #dir) ~= dir then
		return false
	end
	local rest = path:sub(#dir + 1)
	if rest == "" or rest:find("/", 1, true) then
		return false
	end
	if rest:find("%.%.", 1, true) then
		return false
	end
	return true
end

local function rounded(value)
	local number = tonumber(value) or 0
	if number ~= number or number == math.huge or number == -math.huge then
		return 0
	end
	return math.floor(number + 0.5)
end

local function copy_rect(rect)
	return {
		x = rounded(rect.x),
		y = rounded(rect.y),
		w = rounded(rect.w),
		h = rounded(rect.h),
	}
end

local function hex_to_color(hex, alpha)
	local r = tonumber(hex:sub(2, 3), 16) or 0
	local g = tonumber(hex:sub(4, 5), 16) or 0
	local b = tonumber(hex:sub(6, 7), 16) or 0
	return { red = r / 255, green = g / 255, blue = b / 255, alpha = alpha }
end

local function white(alpha)
	return { white = 1, alpha = alpha }
end

local function measure_text(canvas, text, size)
	local spec = { text = text, textSize = size, textFont = PILL_FONT }
	local ok, measured = pcall(function()
		return canvas:minimumTextSize(spec)
	end)
	if ok and type(measured) == "table" then
		local w = tonumber(measured.w)
		local h = tonumber(measured.h)
		if w and h then
			return w, h
		end
	end
	local longest = 0
	local lines = 1
	for line in tostring(text):gmatch("[^\n]+") do
		if #line > longest then
			longest = #line
		end
	end
	for _ in tostring(text):gmatch("\n") do
		lines = lines + 1
	end
	return longest * 7, lines * 16
end

-- Map one model primitive to a single hs.canvas element. Marks-canvas elements
-- live in region-local points, so primitive coordinates need no translation.
local function primitive_element(canvas, prim)
	if prim.op == "rect_fill" then
		return {
			type = "rectangle",
			action = "fill",
			frame = { x = prim.x, y = prim.y, w = prim.w, h = prim.h },
			fillColor = hex_to_color(prim.color, prim.alpha),
		}
	elseif prim.op == "rect_stroke" then
		local element = {
			type = "rectangle",
			action = "stroke",
			frame = { x = prim.x, y = prim.y, w = prim.w, h = prim.h },
			strokeColor = hex_to_color(prim.color, prim.alpha),
			strokeWidth = prim.width,
		}
		if prim.dashed then
			element.strokeDashPattern = "dash"
		end
		return element
	elseif prim.op == "rrect_stroke" then
		return {
			type = "rectangle",
			action = "stroke",
			frame = { x = prim.x, y = prim.y, w = prim.w, h = prim.h },
			strokeColor = hex_to_color(prim.color, prim.alpha),
			strokeWidth = prim.width,
			roundedRectRadii = { xRadius = prim.r, yRadius = prim.r },
		}
	elseif prim.op == "circle_stroke" then
		return {
			type = "circle",
			action = "stroke",
			center = { x = prim.cx, y = prim.cy },
			radius = prim.r,
			strokeColor = hex_to_color(prim.color, prim.alpha),
			strokeWidth = prim.width,
		}
	elseif prim.op == "circle_fill" then
		return {
			type = "circle",
			action = "fill",
			center = { x = prim.cx, y = prim.cy },
			radius = prim.r,
			fillColor = hex_to_color(prim.color, prim.alpha),
		}
	elseif prim.op == "text" then
		local font = PILL_FONT
		if prim.weight == "bold" then
			font = PILL_BOLD_FONT
		end
		local w, h = measure_text(canvas, prim.text, prim.size)
		w = math.max(w + 8, 26)
		h = math.max(h + 4, 18)
		return {
			type = "text",
			action = "fill",
			frame = { x = prim.cx - w / 2, y = prim.cy - h / 2, w = w, h = h },
			text = prim.text,
			textColor = hex_to_color(prim.color, prim.alpha),
			textFont = font,
			textSize = prim.size,
			textAlignment = "center",
			textLineBreak = "clip",
		}
	end
	return nil
end

local unpack_table = table.unpack or unpack
local guard

local function stop_timer(timer)
	if timer and type(timer.stop) == "function" then
		pcall(function()
			timer:stop()
		end)
	end
end

local function stop_input(cur)
	if cur.tap then
		pcall(function()
			cur.tap:stop()
		end)
		cur.tap = nil
	end
	stop_timer(cur.freezeTimer)
	cur.freezeTimer = nil
	stop_timer(cur.escTimer)
	cur.escTimer = nil
	stop_timer(cur.limitTimer)
	cur.limitTimer = nil
	stop_timer(cur.idleTimer)
	cur.idleTimer = nil
end

-- Idempotent teardown: stop every tap and timer, delete every canvas, and drop
-- the image and the session. Staged files are removed here only by callers that
-- pass remove_staged (cancel paths); send paths leave them for macscrot.
local function teardown(cur, remove_staged)
	if cur.torn_down then
		return
	end
	cur.torn_down = true
	cur.finished = true
	stop_input(cur)
	stop_timer(cur.teardownTimer)
	cur.teardownTimer = nil
	for _, canvas in ipairs({ cur.chrome, cur.marks, cur.backdrop }) do
		if canvas then
			pcall(function()
				canvas:hide(0)
			end)
			pcall(function()
				canvas:delete()
			end)
		end
	end
	cur.chrome = nil
	cur.marks = nil
	cur.backdrop = nil
	cur.image = nil
	if remove_staged then
		for _, path in ipairs({ cur.staged, cur.specPath }) do
			if path and is_staging_path(cur.stagingDir, path) then
				os.remove(path)
			end
		end
		cur.staged = nil
		cur.specPath = nil
	end
	if session == cur then
		session = nil
	end
end

-- Fade the overlay out, then tear down. The tap is already stopped by the
-- caller so no input can land during the fade. With Reduce Motion (or a zero
-- fade) the teardown is synchronous.
local function finish_overlay(cur, remove_staged)
	if cur.finished then
		return
	end
	cur.finished = true
	stop_input(cur)
	local fade = cur.reduceMotion and 0 or FADE_OUT
	for _, canvas in ipairs({ cur.chrome, cur.marks, cur.backdrop }) do
		if canvas then
			pcall(function()
				canvas:hide(fade)
			end)
		end
	end
	if fade <= 0 then
		teardown(cur, remove_staged)
		return
	end
	cur.teardownTimer = hs.timer.doAfter(fade + 0.05, function()
		guard(cur, function()
			teardown(cur, remove_staged)
		end)
	end)
end

local function notify(title, body)
	MacNotify.post(title, "", body or "")
end

local function short_error(traceback)
	local first_line = tostring(traceback):match("^[^\r\n]*") or tostring(traceback)
	first_line = first_line:match("([^/]+:%d+:.*)") or first_line
	return first_line:sub(1, 160)
end

guard = function(cur, fn, ...)
	local args = { ... }
	local ok, result = xpcall(function()
		return fn(unpack_table(args))
	end, debug.traceback)
	if ok then
		return result
	end
	local traceback = tostring(result)
	if hs.printf then
		pcall(hs.printf, "Screenshot annotation error: %s", traceback)
	end
	local detail = short_error(traceback)
	if session == cur and not cur.finished then
		pcall(notify, "Annotation failed — nothing uploaded", detail)
		local finish_ok = pcall(finish_overlay, cur, true)
		if not finish_ok then
			pcall(teardown, cur, true)
		end
	else
		pcall(notify, "Screenshot not uploaded", detail)
	end
	return false
end

local function stage_failure(cur, reason)
	if cur.finished then
		return
	end
	notify("Screenshot failed", reason)
	if cur.staged and is_staging_path(cur.stagingDir, cur.staged) then
		os.remove(cur.staged)
		cur.staged = nil
	end
	finish_overlay(cur, false)
end

local function paint_marks(cur)
	if not cur.marks then
		return
	end
	local elements = {}
	for _, prim in ipairs(Model.primitives(cur.model, { preview = true })) do
		local element = primitive_element(cur.marks, prim)
		if element then
			table.insert(elements, element)
		end
	end
	cur.marks:replaceElements(unpack_table(elements))
end

-- Live-gesture rectangle in screen space for the pill fade, or nil.
local function live_gesture_frame(cur)
	local gesture = cur.model.gesture
	if gesture == nil then
		return nil
	end
	return {
		x = cur.region.x + math.min(gesture.start.x, gesture.current.x),
		y = cur.region.y + math.min(gesture.start.y, gesture.current.y),
		w = math.abs(gesture.current.x - gesture.start.x),
		h = math.abs(gesture.current.y - gesture.start.y),
	}
end

local function paint_chrome(cur, force)
	if not cur.chrome then
		return
	end
	local now = cur.clock()
	local status = Model.status(cur.model, now)
	local line1 = status.text
	local line2 = Model.keysText()
	local w1, h1 = measure_text(cur.chrome, line1, 13)
	local w2, h2 = measure_text(cur.chrome, line2, 12)
	local pill_w = math.ceil(math.max(w1 + PILL_PAD_X * 2 + DOT_RADIUS * 2 + 6, w2 + PILL_PAD_X * 2))
	local pill_h = math.ceil(PILL_PAD_Y * 2 + math.max(18, h1) + math.max(16, h2))
	pill_w = math.min(pill_w, math.max(1, cur.screen.w - 16))
	local placement = Model.pillPlacement({
		region = cur.region,
		screen = cur.screen,
		pill = { w = pill_w, h = pill_h },
		pointer = cur.pointer,
		gesture = live_gesture_frame(cur),
		previous = cur.lastPillSide,
	})
	cur.lastPillSide = placement.side
	-- Placement runs in global desktop points (region, pointer, and gesture all do);
	-- the chrome canvas origin is the screen frame origin, so translate once here.
	local frame = {
		x = math.floor(placement.frame.x - cur.screen.x + 0.5),
		y = math.floor(placement.frame.y - cur.screen.y + 0.5),
		w = placement.frame.w,
		h = placement.frame.h,
	}
	local key = line1
		.. "\n"
		.. status.tone
		.. "\n"
		.. string.format(
			"%.2f,%.2f,%.2f,%.2f|%.2f|%s",
			frame.x,
			frame.y,
			frame.w,
			frame.h,
			placement.alpha or 1,
			placement.side
		)
	if not force and cur.chromeKey == key then
		return
	end
	cur.chromeKey = key
	local dot_color = Model.STYLE.MARK_RED
	if status.tone == "warn" then
		dot_color = Model.STYLE.ESC_AMBER
	end
	-- The pill fades while a live gesture covers it; the hairline stays solid.
	local fade = placement.alpha or 1
	local hairline = {
		x = cur.region.x - cur.screen.x - 1,
		y = cur.region.y - cur.screen.y - 1,
		w = cur.region.w + 2,
		h = cur.region.h + 2,
	}
	local dot_cx = frame.x + PILL_PAD_X + DOT_RADIUS
	local dot_cy = frame.y + PILL_PAD_Y + 9
	local text_x = dot_cx + DOT_RADIUS + 6
	cur.chrome:replaceElements({
		type = "rectangle",
		action = "stroke",
		frame = hairline,
		strokeColor = white(Model.STYLE.FRAME_ALPHA),
		strokeWidth = Model.STYLE.FRAME_WIDTH,
	}, {
		type = "rectangle",
		action = "fill",
		frame = frame,
		fillColor = { red = 0, green = 0, blue = 0, alpha = Model.STYLE.PILL_BG_ALPHA * fade },
		roundedRectRadii = { xRadius = Model.STYLE.PILL_RADIUS, yRadius = Model.STYLE.PILL_RADIUS },
	}, {
		type = "circle",
		action = "fill",
		center = { x = dot_cx, y = dot_cy },
		radius = DOT_RADIUS,
		fillColor = hex_to_color(dot_color, fade),
	}, {
		type = "text",
		action = "fill",
		frame = { x = text_x, y = frame.y + PILL_PAD_Y, w = frame.x + frame.w - PILL_PAD_X - text_x, h = 18 },
		text = line1,
		textColor = white(0.98 * fade),
		textFont = PILL_FONT,
		textSize = 13,
		textAlignment = "left",
		textLineBreak = "clip",
	}, {
		type = "text",
		action = "fill",
		frame = { x = frame.x + PILL_PAD_X, y = frame.y + PILL_PAD_Y + 18, w = frame.w - PILL_PAD_X * 2, h = 16 },
		text = line2,
		textColor = white(0.98 * fade),
		textFont = PILL_FONT,
		textSize = 12,
		textAlignment = "center",
		textLineBreak = "clip",
	})
end

local function poke_idle(cur)
	stop_timer(cur.idleTimer)
	cur.idleTimer = hs.timer.doAfter(IDLE_TIMEOUT, function()
		guard(cur, function()
			if session ~= cur or cur.finished then
				return
			end
			notify("Annotation timed out — nothing uploaded", "")
			finish_overlay(cur, true)
		end)
	end)
end

local function tidy(text)
	return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function ship_capture(cur)
	local counts = Model.counts(cur.model)
	local total = counts.marks + counts.redactions
	local spec_arg = nil
	if total > 0 then
		local spec = Model.spec(cur.model)
		local encoded_ok, encoded = pcall(Model.encodeSpec, spec)
		if not encoded_ok or type(encoded) ~= "string" then
			notify("Screenshot not uploaded", "could not encode annotations; kept " .. tostring(cur.staged))
			finish_overlay(cur, false)
			return
		end
		local spec_path = cur.staged:gsub("%.png$", "") .. ".marks.json"
		local tmp_path = spec_path .. ".tmp"
		local handle = io.open(tmp_path, "w")
		if not handle then
			notify("Screenshot not uploaded", "could not write annotations; kept " .. tostring(cur.staged))
			finish_overlay(cur, false)
			return
		end
		handle:write(encoded)
		handle:close()
		local renamed = os.rename(tmp_path, spec_path)
		if not renamed then
			os.remove(tmp_path)
			notify("Screenshot not uploaded", "could not write annotations; kept " .. tostring(cur.staged))
			finish_overlay(cur, false)
			return
		end
		cur.specPath = spec_path
		spec_arg = spec_path
	end
	local argv = { "--ship", cur.staged }
	if spec_arg then
		table.insert(argv, "--marks")
		table.insert(argv, spec_arg)
	end
	local task_ok, task = pcall(function()
		return hs.task.new(cur.macscrotPath, function(exit_code, _, std_err)
			if exit_code ~= 0 then
				local detail = tidy(std_err)
				if detail == "" then
					detail = "ship failed"
				end
				notify("Screenshot not uploaded", detail)
			end
		end, argv)
	end)
	if not task_ok or not task then
		notify("Screenshot not uploaded", "could not start ship; kept " .. tostring(cur.staged))
		return
	end
	pcall(function()
		if task.setEnvironment then
			task:setEnvironment({ PATH = TASK_PATH, HOME = os.getenv("HOME") or "" })
		end
	end)
	local started_ok, started = pcall(function()
		return task:start()
	end)
	if not started_ok or not started then
		notify("Screenshot not uploaded", "could not start ship; kept " .. tostring(cur.staged))
	end
end

local function send_now(cur)
	if cur.finished or not cur.frozen then
		return
	end
	-- The tap stops first so no input can land while the overlay fades.
	stop_input(cur)
	finish_overlay(cur, false)
	ship_capture(cur)
end

local function do_send(cur)
	if cur.finished or cur.down then
		return
	end
	if not cur.frozen then
		cur.pendingSend = true
		return
	end
	send_now(cur)
end

local function do_cancel(cur)
	if cur.finished then
		return
	end
	finish_overlay(cur, true)
end

local function schedule_chrome_repaint(cur, delay)
	if delay == "esc" then
		stop_timer(cur.escTimer)
		cur.escTimer = hs.timer.doAfter(Model.STYLE.ESC_GUARD, function()
			guard(cur, function()
				if session ~= cur or cur.finished then
					return
				end
				paint_chrome(cur, true)
			end)
		end)
	else
		stop_timer(cur.limitTimer)
		cur.limitTimer = hs.timer.doAfter(Model.STYLE.LIMIT_FLASH, function()
			guard(cur, function()
				if session ~= cur or cur.finished then
					return
				end
				paint_chrome(cur, true)
			end)
		end)
	end
end

local function in_region(cur, point)
	return point.x >= cur.region.x
		and point.x <= cur.region.x + cur.region.w
		and point.y >= cur.region.y
		and point.y <= cur.region.y + cur.region.h
end

local function to_local(cur, point)
	return { x = point.x - cur.region.x, y = point.y - cur.region.y }
end

local function key_name(event)
	local code_ok, code = pcall(function()
		return event:getKeyCode()
	end)
	if code_ok and hs.keycodes and hs.keycodes.map then
		local map = hs.keycodes.map
		if code == map.escape then
			return "escape"
		end
		if code == map["return"] or code == map.padenter then
			return "return"
		end
		if code == map.delete then
			return "delete"
		end
	end
	if type(event.getCharacters) == "function" then
		local ok, chars = pcall(function()
			return event:getCharacters()
		end)
		if ok and type(chars) == "string" and #chars > 0 then
			return chars:sub(1, 1):lower()
		end
	end
	return nil
end

local function handle_event(cur, event)
	local types = hs.eventtap.event.types
	local event_type = event:getType()
	if event_type == types.keyDown then
		poke_idle(cur)
		local flags = event:getFlags() or {}
		local name = key_name(event)
		local action = name and Model.keyAction(name, flags) or nil
		if action == "undo" or action == "redo" then
			if cur.down then
				return true
			end
			if action == "undo" then
				Model.undo(cur.model)
			else
				Model.redo(cur.model)
			end
			paint_marks(cur)
			paint_chrome(cur, true)
			return true
		elseif action == "send" then
			do_send(cur)
			return true
		elseif action == "esc" then
			if cur.down then
				Model.cancelGesture(cur.model)
				cur.down = false
				paint_marks(cur)
				paint_chrome(cur, true)
				return true
			end
			local outcome = Model.escape(cur.model, cur.clock())
			if outcome == "cancel" then
				do_cancel(cur)
			else
				paint_chrome(cur, true)
				schedule_chrome_repaint(cur, "esc")
			end
			return true
		end
		-- Anything else (incl. ⌃⌥⇧S/⌃⌥⇧V) is swallowed. No re-entry.
		return true
	end
	if event_type == types.leftMouseDown then
		poke_idle(cur)
		local point = event:location()
		cur.pointer = { x = point.x, y = point.y }
		if not in_region(cur, point) then
			return true
		end
		local flags = event:getFlags() or {}
		Model.pointerDown(cur.model, to_local(cur, point), { alt = flags.alt == true })
		cur.down = true
		cur.pendingSend = false
		paint_marks(cur)
		paint_chrome(cur, true)
		return true
	end
	if event_type == types.leftMouseDragged then
		local point = event:location()
		cur.pointer = { x = point.x, y = point.y }
		if not cur.down then
			paint_chrome(cur, false)
			return true
		end
		poke_idle(cur)
		Model.pointerMove(cur.model, to_local(cur, point))
		paint_marks(cur)
		paint_chrome(cur, false)
		return true
	end
	if event_type == types.leftMouseUp then
		local point = event:location()
		cur.pointer = { x = point.x, y = point.y }
		if not cur.down then
			return true
		end
		poke_idle(cur)
		cur.down = false
		local outcome = Model.pointerUp(cur.model, to_local(cur, point), cur.clock())
		paint_marks(cur)
		paint_chrome(cur, true)
		if outcome == "limit" then
			schedule_chrome_repaint(cur, "limit")
		end
		return true
	end
	if types.mouseMoved and event_type == types.mouseMoved then
		poke_idle(cur)
		local point = event:location()
		cur.pointer = { x = point.x, y = point.y }
		paint_chrome(cur, false)
		return true
	end
	return true
end

local function freeze_region(cur)
	if session ~= cur or cur.finished or cur.frozen then
		return
	end
	local argv = {
		"--stage",
		string.format("%d,%d,%d,%d", cur.region.x, cur.region.y, cur.region.w, cur.region.h),
	}
	local task_ok, task = pcall(function()
		return hs.task.new(cur.macscrotPath, function(exit_code, std_out, std_err)
			guard(cur, function()
				if session ~= cur then
					local late = tidy(std_out):match("^staged=(.+)$")
					if late and is_staging_path(cur.stagingDir, late) then
						os.remove(late)
					end
					return
				end
				if cur.finished then
					local late = tidy(std_out):match("^staged=(.+)$")
					if late and is_staging_path(cur.stagingDir, late) then
						os.remove(late)
					end
					return
				end
				local reason = tidy(std_err)
				if exit_code ~= 0 and reason == "" then
					reason = "capture failed"
				end
				local staged = tidy(std_out):match("^staged=(.+)$")
				if exit_code == 0 and staged and is_staging_path(cur.stagingDir, staged) then
					local image_ok, image = pcall(function()
						return hs.image.imageFromPath(staged)
					end)
					if image_ok and image then
						cur.staged = staged
						cur.image = image
						cur.frozen = true
						if hs.printf then
							hs.printf("Screenshot annotation frozen in %.2fs", cur.clock() - cur.freezeStart)
						end
						local local_frame = {
							x = cur.region.x - cur.screen.x,
							y = cur.region.y - cur.screen.y,
							w = cur.region.w,
							h = cur.region.h,
						}
						local dim_alpha = 0.56
						local dim = { red = 0, green = 0, blue = 0, alpha = dim_alpha }
						local function dim_rect(frame)
							return { type = "rectangle", action = "fill", frame = frame, fillColor = dim }
						end
						local right = local_frame.x + local_frame.w
						local bottom = local_frame.y + local_frame.h
						cur.backdrop:replaceElements(
							dim_rect({ x = 0, y = 0, w = cur.screen.w, h = local_frame.y }),
							dim_rect({ x = 0, y = local_frame.y, w = local_frame.x, h = local_frame.h }),
							dim_rect({ x = right, y = local_frame.y, w = cur.screen.w - right, h = local_frame.h }),
							dim_rect({ x = 0, y = bottom, w = cur.screen.w, h = cur.screen.h - bottom }),
							{
								type = "image",
								image = image,
								frame = local_frame,
								imageScaling = "scaleAxesIndependently",
							}
						)
						paint_marks(cur)
						cur.marks:show()
						paint_chrome(cur, true)
						if cur.reduceMotion then
							cur.chrome:show(0)
						else
							cur.chrome:show(FADE_IN)
						end
						if cur.pendingSend and not cur.down then
							cur.pendingSend = false
							send_now(cur)
						end
						return
					end
					reason = "could not load staged capture"
				end
				if reason == "" then
					reason = "capture failed"
				end
				stage_failure(cur, reason)
			end)
		end, argv)
	end)
	if not task_ok or not task then
		stage_failure(cur, "could not start capture")
		return
	end
	pcall(function()
		if task.setEnvironment then
			task:setEnvironment({ PATH = TASK_PATH, HOME = os.getenv("HOME") or "" })
		end
	end)
	local started_ok, started = pcall(function()
		return task:start()
	end)
	if not started_ok or not started then
		stage_failure(cur, "could not start capture")
	end
end

-- Start an annotation session on the picker's handed-over backdrop. Returns true
-- on success, false when a session is already active or the canvases or tap
-- cannot be created (the caller must delete the backdrop itself then).
function M.start(region, handoff, opts)
	if session and not session.finished then
		return false
	end
	opts = opts or {}
	if type(region) ~= "table" or type(handoff) ~= "table" or not handoff.backdrop then
		return false
	end
	local screen = handoff.screenFrame
	if type(screen) ~= "table" then
		return false
	end
	local clock = opts.clock or default_clock
	local reduce_motion = opts.reduceMotion
	if reduce_motion == nil then
		reduce_motion = default_reduce_motion()
	elseif type(reduce_motion) == "function" then
		local ok, value = pcall(reduce_motion)
		reduce_motion = ok and value and true or false
	else
		reduce_motion = reduce_motion and true or false
	end
	local cur = {
		region = copy_rect(region),
		screen = copy_rect(screen),
		model = nil,
		backdrop = handoff.backdrop,
		marks = nil,
		chrome = nil,
		tap = nil,
		freezeTimer = nil,
		escTimer = nil,
		limitTimer = nil,
		idleTimer = nil,
		teardownTimer = nil,
		frozen = false,
		finished = false,
		torn_down = false,
		down = false,
		pendingSend = false,
		pointer = nil,
		lastPillSide = nil,
		chromeKey = nil,
		staged = nil,
		specPath = nil,
		image = nil,
		macscrotPath = opts.macscrotPath or default_macscrot_path(),
		stagingDir = staging_dir_of(opts),
		clock = clock,
		reduceMotion = reduce_motion,
		freezeStart = clock(),
	}
	cur.model = Model.new({ w = cur.region.w, h = cur.region.h })
	local capture_delay = tonumber(handoff.captureDelay)
	if capture_delay == nil then
		capture_delay = DEFAULT_CAPTURE_DELAY
	end
	local marks_ok, marks = pcall(function()
		return hs.canvas.new(cur.region)
	end)
	local chrome_ok, chrome = pcall(function()
		return hs.canvas.new(cur.screen)
	end)
	if not marks_ok or not marks or not chrome_ok or not chrome then
		return false
	end
	cur.marks = marks
	cur.chrome = chrome
	for _, canvas in ipairs({ cur.marks, cur.chrome }) do
		pcall(function()
			canvas:level("screenSaver")
		end)
		pcall(function()
			canvas:behaviorAsLabels({ "canJoinAllSpaces", "fullScreenAuxiliary" })
		end)
		pcall(function()
			canvas:clickActivating(false)
		end)
	end
	local tap_types = {}
	for _, name in ipairs({ "leftMouseDown", "leftMouseDragged", "leftMouseUp", "mouseMoved", "keyDown" }) do
		local event_type = hs.eventtap.event.types[name]
		if event_type then
			table.insert(tap_types, event_type)
		end
	end
	local tap_ok, tap = pcall(function()
		return hs.eventtap.new(tap_types, function(event)
			return guard(cur, function()
				return handle_event(cur, event)
			end)
		end)
	end)
	if not tap_ok or not tap then
		pcall(function()
			cur.marks:delete()
		end)
		pcall(function()
			cur.chrome:delete()
		end)
		return false
	end
	cur.tap = tap
	session = cur
	-- Order the stack backdrop < marks < chrome, then arm the tap in the same
	-- turn the picker's tap stopped so no input can slip through.
	pcall(function()
		cur.marks:bringToFront(true)
	end)
	pcall(function()
		cur.chrome:bringToFront(true)
	end)
	local started_ok, started = pcall(function()
		return tap:start()
	end)
	if not started_ok or not started then
		teardown(cur, false)
		return false
	end
	poke_idle(cur)
	cur.freezeTimer = hs.timer.doAfter(capture_delay, function()
		guard(cur, function()
			freeze_region(cur)
		end)
	end)
	return true
end

-- True while a session owns the annotation overlay.
function M.active()
	return session ~= nil and not session.finished
end

-- Silently cancel the active session, if any. Staged files are removed.
function M.cancel()
	if session == nil or session.finished then
		return false
	end
	local cur = session
	do_cancel(cur)
	return true
end

return M
