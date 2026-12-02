local RUNTIME_PATH = "home/dot_hammerspoon/screenshot_marks.lua"
local MODEL_PATH = "home/dot_hammerspoon/screenshot_marks_model.lua"
local Lua54Format = dofile("tests/hammerspoon/support/lua54_format.lua")

local REGION = { x = 100, y = 100, w = 400, h = 300 }
local SCREEN = { x = 0, y = 0, w = 1440, h = 900 }
-- MacBook measured hs.screen:frame(): 1440×900 display under a 30 pt menu bar.
local MAC_SCREEN = { x = 0, y = 30, w = 1440, h = 870 }

local function copy_rect(rect)
	return { x = rect.x, y = rect.y, w = rect.w, h = rect.h }
end

local front_sequence = 0

local function make_canvas(env, frame)
	front_sequence = front_sequence + 1
	local canvas = {
		frame = copy_rect(frame),
		replaceCalls = {},
		showCalls = {},
		hideCalls = {},
		deleted = false,
		shown = false,
		frontOrder = 0,
		levels = {},
		behaviors = {},
		clickActivatingCalls = {},
	}
	function canvas:replaceElements(...)
		if env.backdropReplaceFails and self == env.backdrop then
			error("injected backdrop failure")
		end
		if env.chromeReplaceFails and self == env.canvases[3] then
			error("injected chrome failure")
		end
		table.insert(self.replaceCalls, { ... })
	end
	function canvas:level(label)
		table.insert(self.levels, label)
		return self
	end
	function canvas:behaviorAsLabels(labels)
		table.insert(self.behaviors, labels)
		return self
	end
	function canvas:clickActivating(flag)
		table.insert(self.clickActivatingCalls, flag)
		return self
	end
	function canvas:show(duration)
		table.insert(self.showCalls, duration)
		self.shown = true
		return self
	end
	function canvas:hide(duration)
		table.insert(self.hideCalls, duration)
		self.shown = false
		return self
	end
	function canvas:delete()
		self.deleted = true
	end
	function canvas:bringToFront(_flag)
		front_sequence = front_sequence + 1
		self.frontOrder = front_sequence
		return self
	end
	function canvas:minimumTextSize(spec)
		local text = spec
		if type(spec) == "table" then
			text = spec.text or ""
		end
		text = tostring(text)
		local longest = 0
		for line in string.gmatch(text, "[^\n]+") do
			if #line > longest then
				longest = #line
			end
		end
		return { w = longest * 6.37 + 0.53125, h = 16.5 }
	end
	table.insert(env.canvases, canvas)
	return canvas
end

local function make_hs(env)
	local hs = {}
	hs.canvas = {
		new = function(frame)
			if env.canvasFails then
				return nil
			end
			return make_canvas(env, frame)
		end,
	}
	hs.eventtap = {
		event = {
			types = {
				leftMouseDown = "leftMouseDown",
				leftMouseDragged = "leftMouseDragged",
				leftMouseUp = "leftMouseUp",
				mouseMoved = "mouseMoved",
				keyDown = "keyDown",
			},
		},
		new = function(types, callback)
			if env.tapFails then
				return nil
			end
			local tap = { types = types, started = false, stopped = false, startCalls = 0 }
			function tap:start()
				self.startCalls = self.startCalls + 1
				self.started = true
				return true
			end
			function tap:stop()
				self.stopped = true
			end
			env.tap = tap
			env.tapCallback = callback
			return tap
		end,
	}
	hs.keycodes = {
		map = {
			escape = 53,
			["return"] = 36,
			padenter = 76,
			delete = 51,
			a = 0,
			z = 6,
		},
	}
	hs.task = {
		new = function(command, callback, args)
			local task = {
				command = command,
				callback = callback,
				args = args,
				environment = nil,
				started = false,
			}
			function task:setEnvironment(environment)
				self.environment = environment
			end
			function task:start()
				self.started = true
				return true
			end
			table.insert(env.tasks, task)
			return task
		end,
	}
	hs.timer = {
		doAfter = function(delay, fn)
			local timer = { delay = delay, fn = fn, stopped = false }
			function timer:stop()
				self.stopped = true
			end
			table.insert(env.timers, timer)
			return timer
		end,
	}
	hs.image = {
		imageFromPath = function(path)
			table.insert(env.imageCalls, path)
			return env.imageResult
		end,
	}
	hs.execute = function(_command)
		return "0"
	end
	function hs.printf(...)
		table.insert(env.printfCalls, { ... })
	end
	return hs
end

local function make_event(env, eventType, x, y, flags, keyCode, characters, failLocation)
	return {
		getType = function(_self)
			return eventType
		end,
		location = function(_self)
			if failLocation then
				error("injected location failure")
			end
			return { x = x, y = y }
		end,
		getFlags = function(_self)
			return flags or {}
		end,
		getKeyCode = function(_self)
			return keyCode
		end,
		getCharacters = function(_self)
			return characters
		end,
	}
end

local function setup(options)
	options = options or {}
	local tmp = os.tmpname()
	os.remove(tmp)
	local staging = tmp .. ".d/"
	assert(os.execute('mkdir -p "' .. staging .. '"'))
	local now = { value = 1000 }
	local env = {
		previous_hs = _G.hs,
		previous_mac_notify = package.loaded.mac_notify,
		previous_model = package.loaded.screenshot_marks_model,
		canvases = {},
		tasks = {},
		timers = {},
		notifications = {},
		printfCalls = {},
		imageCalls = {},
		imageResult = { fake = "image" },
		tap = nil,
		tapCallback = nil,
		tapFails = options.tapFails == true,
		canvasFails = options.canvasFails == true,
		backdropReplaceFails = options.backdropReplaceFails == true,
		chromeReplaceFails = options.chromeReplaceFails == true,
		staging = staging,
		now = now,
	}
	if options.imageResult ~= nil then
		env.imageResult = options.imageResult
	end
	_G.hs = make_hs(env)
	package.loaded.mac_notify = {
		post = function(title, subtitle, body)
			table.insert(env.notifications, { title, subtitle, body })
		end,
	}
	package.loaded.screenshot_marks_model = assert(loadfile(MODEL_PATH))()
	local runtime = assert(loadfile(RUNTIME_PATH))()

	function env.restore()
		_G.hs = env.previous_hs
		package.loaded.mac_notify = env.previous_mac_notify
		package.loaded.screenshot_marks_model = env.previous_model
		os.execute('rm -rf "' .. staging .. '"')
	end

	function env.clock()
		return now.value
	end

	function env.start_session(startOpts)
		startOpts = startOpts or {}
		local region = copy_rect(startOpts.region or REGION)
		local screen = copy_rect(startOpts.screen or SCREEN)
		local backdrop = make_canvas(env, screen)
		local handoff = {
			backdrop = backdrop,
			screenFrame = screen,
			saveDefault = false,
			captureDelay = startOpts.captureDelay ~= nil and startOpts.captureDelay or 10,
		}
		env.backdrop = backdrop
		local opts = {
			macscrotPath = "/fake/macscrot",
			stagingDir = staging,
			clock = env.clock,
			reduceMotion = startOpts.reduceMotion,
		}
		if startOpts.reduceMotion == nil then
			opts.reduceMotion = false
		end
		if startOpts.opts then
			for key, value in pairs(startOpts.opts) do
				opts[key] = value
			end
		end
		env.region = region
		env.screen = screen
		local result = runtime.start(region, handoff, opts)
		env.runtime = runtime
		return result
	end

	-- Fire every captured timer with the given delay (that has not been
	-- stopped), in capture order. Matches with an epsilon because the runtime
	-- schedules FADE_OUT + 0.05, which is not exactly 0.15 in floating point.
	function env.fireTimers(delay)
		for _, timer in ipairs(env.timers) do
			if math.abs(timer.delay - delay) < 1e-9 and not timer.stopped and timer.fn then
				local fn = timer.fn
				timer.fn = nil
				fn()
			end
		end
	end

	function env.fireLastTask(exitCode, stdOut, stdErr)
		local task = env.tasks[#env.tasks]
		assert.is_not_nil(task, "expected a task to exist")
		assert.is_true(task.started)
		task.callback(exitCode, stdOut, stdErr)
	end

	return env
end

local function fire(env, eventType, x, y, flags, keyCode, characters, failLocation)
	local event = make_event(env, eventType, x, y, flags, keyCode, characters, failLocation)
	local types = _G.hs.eventtap.event.types
	assert.is_not_nil(env.tapCallback, "expected an event tap")
	return env.tapCallback(event), event, types
end

local function press(env, x, y, flags)
	return fire(env, "leftMouseDown", x, y, flags, nil, nil)
end

local function drag(env, x, y)
	return fire(env, "leftMouseDragged", x, y, {}, nil, nil)
end

local function release(env, x, y)
	return fire(env, "leftMouseUp", x, y, {}, nil, nil)
end

local function move(env, x, y)
	return fire(env, "mouseMoved", x, y, {}, nil, nil)
end

local function key(env, name, flags, characters)
	local code = _G.hs.keycodes.map[name]
	return fire(env, "keyDown", 0, 0, flags or {}, code, characters)
end

local function key_z(env, flags)
	return key(env, "z", flags or {}, "z")
end

local function key_return(env, flags)
	return key(env, "return", flags or {}, nil)
end

local function key_escape(env)
	return key(env, "escape", {}, nil)
end

local function key_delete(env)
	return key(env, "delete", {}, nil)
end

local function marks_canvas(env)
	-- canvases[1] is the backdrop; [2] marks; [3] chrome.
	return env.canvases[2]
end

local function chrome_canvas(env)
	return env.canvases[3]
end

local function last_chrome_elements(env)
	local chrome = chrome_canvas(env)
	return chrome.replaceCalls[#chrome.replaceCalls]
end

local function last_pill_and_keys(env)
	local elements = last_chrome_elements(env)
	return elements[2].frame, elements[5].frame
end

local function stage_ok(env, stagedName)
	stagedName = stagedName or "20261201_120000_1_2.png"
	env.fireTimers(10)
	assert.equals(1, #env.tasks)
	local staged = env.staging .. stagedName
	env.fireLastTask(0, "staged=" .. staged .. "\n", "")
	return staged
end

local function write_file(path, content)
	local handle = assert(io.open(path, "w"))
	handle:write(content or "x")
	handle:close()
end

local function file_exists(path)
	local handle = io.open(path, "r")
	if handle then
		handle:close()
		return true
	end
	return false
end

local function read_file(path)
	local handle = assert(io.open(path, "r"))
	local content = assert(handle:read("*a"))
	handle:close()
	return content
end

local env = nil

before_each(function()
	Lua54Format.install()
	env = setup()
end)

after_each(function()
	if env then
		env.restore()
		env = nil
	end
	Lua54Format.restore()
end)

local function notifications_with(title)
	local found = {}
	for _, note in ipairs(env.notifications) do
		if note[1] == title then
			table.insert(found, note)
		end
	end
	return found
end

describe("screenshot marks session start", function()
	it("starts the tap synchronously and refuses a second session", function()
		assert.is_true(env.start_session())
		assert.is_not_nil(env.tap)
		assert.is_true(env.tap.started)
		assert.equals(1, env.tap.startCalls)
		assert.is_true(env.runtime.active())
		assert.is_false(env.start_session())
	end)

	it("frames the canvases to the region and screen with picker chrome", function()
		assert.is_true(env.start_session())
		local marks = marks_canvas(env)
		local chrome = chrome_canvas(env)
		assert.same(REGION, marks.frame)
		assert.same(SCREEN, chrome.frame)
		assert.same({ "screenSaver" }, marks.levels)
		assert.same({ "screenSaver" }, chrome.levels)
		assert.same({ { "canJoinAllSpaces", "fullScreenAuxiliary" } }, marks.behaviors)
		assert.same({ false }, marks.clickActivatingCalls)
		assert.is_true(marks.frontOrder > 0)
		assert.is_true(chrome.frontOrder > marks.frontOrder)
		assert.is_false(marks.shown)
		assert.is_false(chrome.shown)
		assert.is_false(env.backdrop.deleted)
	end)

	it("returns false when canvases cannot be created", function()
		env.restore()
		env = setup({ canvasFails = true })
		assert.is_false(env.start_session())
		assert.is_false(env.runtime.active())
	end)

	it("returns false when the tap cannot be created and drops its canvases", function()
		env.restore()
		env = setup({ tapFails = true })
		assert.is_false(env.start_session())
		assert.is_false(env.runtime.active())
		assert.is_true(env.canvases[2].deleted)
		assert.is_true(env.canvases[3].deleted)
	end)

	it("runs the stage argv with an explicit environment", function()
		assert.is_true(env.start_session())
		env.fireTimers(10)
		assert.equals(1, #env.tasks)
		local task = env.tasks[1]
		assert.equals("/fake/macscrot", task.command)
		assert.same({ "--stage", "100,100,400,300" }, task.args)
		assert.same({
			PATH = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
			HOME = os.getenv("HOME"),
		}, task.environment)
	end)

	it("rounds fractional region geometry before formatting the stage argv", function()
		assert.is_true(env.start_session({ region = { x = 100.5, y = 100.5, w = 399.5, h = 299.5 } }))
		env.fireTimers(10)
		assert.same({ "--stage", "101,101,400,300" }, env.tasks[1].args)
	end)
end)

describe("screenshot marks freeze", function()
	it("handles fractional text metrics and ships after mouse input", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		move(env, 300, 250)
		press(env, 150, 150)
		drag(env, 250, 220)
		release(env, 250, 220)
		assert.equals(0, #notifications_with("Annotation failed — nothing uploaded"))
		assert.is_true(env.tap.started)
		assert.is_false(env.tap.stopped)
		assert.is_true(chrome_canvas(env).shown)
		local elements = chrome_canvas(env).replaceCalls[#chrome_canvas(env).replaceCalls]
		local frame = elements[2].frame
		assert.equals(math.floor(frame.x), frame.x)
		assert.equals(math.floor(frame.y), frame.y)
		assert.equals(math.floor(frame.w), frame.w)
		assert.equals(math.floor(frame.h), frame.h)
		assert.is_true(key_return(env))
		assert.is_true(env.tap.stopped)
		assert.equals("--ship", env.tasks[#env.tasks].args[1])
		assert.equals(staged, env.tasks[#env.tasks].args[2])
	end)

	it("fails closed when the freeze callback raises", function()
		assert.is_true(env.start_session())
		env.fireTimers(10)
		local staged = env.staging .. "freeze-error.png"
		write_file(staged, "pixels")
		env.backdropReplaceFails = true
		env.fireLastTask(0, "staged=" .. staged .. "\n", "")
		local notes = notifications_with("Annotation failed — nothing uploaded")
		assert.equals(1, #notes)
		assert.is_true(tostring(notes[1][3]):find("injected backdrop failure", 1, true) ~= nil)
		assert.is_true(env.tap.stopped)
		assert.equals(1, #env.tasks)
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
		assert.is_true(marks_canvas(env).deleted)
		assert.is_true(chrome_canvas(env).deleted)
		assert.is_false(file_exists(staged))
	end)

	it("freezes the staged pixels under the dim with the right frame and scaling", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		assert.same({ staged }, env.imageCalls)
		local backdrop = env.backdrop
		assert.equals(1, #backdrop.replaceCalls)
		local elements = backdrop.replaceCalls[1]
		assert.equals(5, #elements)
		local image = elements[5]
		assert.equals("image", image.type)
		assert.equals("scaleAxesIndependently", image.imageScaling)
		assert.same({ x = 100, y = 100, w = 400, h = 300 }, image.frame)
		for index = 1, 4 do
			assert.equals("rectangle", elements[index].type)
			assert.equals("fill", elements[index].action)
		end
		assert.is_true(marks_canvas(env).shown)
		assert.same({ 0.12 }, chrome_canvas(env).showCalls)
		assert.equals(1, #env.printfCalls)
		assert.is_true(tostring(env.printfCalls[1][1]):find("frozen in") ~= nil)
	end)

	it("keeps gestures hidden until the freeze lands", function()
		assert.is_true(env.start_session())
		press(env, 150, 150)
		drag(env, 250, 220)
		release(env, 250, 220)
		local marks = marks_canvas(env)
		assert.is_true(#marks.replaceCalls > 0)
		assert.is_false(marks.shown)
		assert.is_false(chrome_canvas(env).shown)
		stage_ok(env)
		assert.is_true(marks.shown)
		local last = marks.replaceCalls[#marks.replaceCalls]
		local found = false
		for _, element in ipairs(last) do
			if element.type == "rectangle" and element.action == "stroke" then
				found = true
			end
		end
		assert.is_true(found)
	end)

	it("sends a queued return once the freeze lands", function()
		assert.is_true(env.start_session())
		assert.is_true(key_return(env))
		assert.equals(0, #env.tasks)
		local staged = stage_ok(env)
		assert.equals(2, #env.tasks)
		local ship = env.tasks[2]
		assert.equals("/fake/macscrot", ship.command)
		assert.same({ "--ship", staged }, ship.args)
	end)

	it("fails closed on an empty capture", function()
		assert.is_true(env.start_session())
		env.fireTimers(10)
		env.fireLastTask(1, "", "capture cancelled")
		assert.same({ { "Screenshot failed", "", "capture cancelled" } }, env.notifications)
		assert.is_false(env.runtime.active())
		assert.equals(1, #env.tasks)
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
	end)

	it("fails closed when staged= escapes the staging directory", function()
		assert.is_true(env.start_session())
		env.fireTimers(10)
		env.fireLastTask(0, "staged=/tmp/evil.png\n", "")
		assert.equals(1, #notifications_with("Screenshot failed"))
		assert.is_false(env.runtime.active())
		assert.equals(1, #env.tasks)
	end)

	it("fails closed when the staged image cannot be loaded", function()
		env.restore()
		env = setup({ imageResult = false })
		assert.is_true(env.start_session())
		env.fireTimers(10)
		env.fireLastTask(0, "staged=" .. env.staging .. "stuck.png\n", "")
		assert.equals(1, #notifications_with("Screenshot failed"))
		assert.is_false(env.runtime.active())
		assert.equals(1, #env.tasks)
	end)
end)

describe("screenshot marks input", function()
	it("ignores presses outside the region", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		assert.is_true(press(env, 10, 10))
		assert.is_true(release(env, 10, 10))
		assert.is_true(key_return(env))
		assert.equals(2, #env.tasks)
		assert.equals("--ship", env.tasks[2].args[1])
		assert.equals(2, #env.tasks[2].args)
	end)

	it("ignores return mid-drag", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		assert.is_true(key_return(env))
		assert.equals(1, #env.tasks)
		release(env, 250, 220)
		assert.is_true(key_return(env))
		assert.equals(2, #env.tasks)
	end)

	it("aborts the live gesture on escape and keeps the session", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		drag(env, 250, 220)
		assert.is_true(key_escape(env))
		assert.is_true(env.runtime.active())
		assert.equals(0, #env.notifications)
		assert.is_true(key_return(env))
		assert.equals(2, #env.tasks)
		assert.equals(2, #env.tasks[2].args)
	end)

	it("swallows unmapped keys", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		assert.is_true(key(env, "a", {}, "a"))
		assert.is_true(env.runtime.active())
		assert.equals(1, #env.tasks)
	end)

	it("undoes and redoes through the keyboard", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		local marks = marks_canvas(env)
		press(env, 150, 150)
		release(env, 150, 150)
		local with_pin = #marks.replaceCalls
		local pin_elements = marks.replaceCalls[with_pin]
		local circles = 0
		for _, element in ipairs(pin_elements) do
			if element.type == "circle" then
				circles = circles + 1
			end
		end
		assert.is_true(circles > 0)
		assert.is_true(key_z(env, { cmd = true }))
		local undone = marks.replaceCalls[#marks.replaceCalls]
		local undone_circles = 0
		for _, element in ipairs(undone) do
			if element.type == "circle" then
				undone_circles = undone_circles + 1
			end
		end
		assert.equals(0, undone_circles)
		assert.is_true(key_z(env, { cmd = true, shift = true }))
		local redone = marks.replaceCalls[#marks.replaceCalls]
		assert.same(pin_elements, redone)
		assert.is_true(key_delete(env))
		local deleted = marks.replaceCalls[#marks.replaceCalls]
		assert.same(undone, deleted)
	end)

	it("redraws only the marks canvas on a drag away from the pill", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		local marks = marks_canvas(env)
		local chrome = chrome_canvas(env)
		local marks_before = #marks.replaceCalls
		local chrome_before = #chrome.replaceCalls
		drag(env, 200, 200)
		assert.equals(marks_before + 1, #marks.replaceCalls)
		assert.equals(chrome_before, #chrome.replaceCalls)
		release(env, 250, 220)
		assert.equals(chrome_before + 1, #chrome.replaceCalls)
	end)

	it("cancels silently on escape with no marks and deletes the staged file", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		write_file(staged, "pixels")
		assert.is_true(key_escape(env))
		assert.equals(0, #env.notifications)
		assert.is_false(env.runtime.active())
		env.fireTimers(0.15)
		assert.is_false(file_exists(staged))
		assert.is_true(env.backdrop.deleted)
		assert.is_true(marks_canvas(env).deleted)
		assert.is_true(chrome_canvas(env).deleted)
	end)

	it("arms the escape guard with marks and cancels on the second press", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		release(env, 250, 220)
		assert.is_true(key_escape(env))
		assert.is_true(env.runtime.active())
		assert.equals(0, #env.notifications)
		local chrome = chrome_canvas(env)
		local last = chrome.replaceCalls[#chrome.replaceCalls]
		assert.is_true(tostring(last[4].text):find("Press Esc again") ~= nil)
		assert.is_true(key_escape(env))
		assert.is_false(env.runtime.active())
	end)

	it("re-arms the escape guard after it expires", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		release(env, 250, 220)
		assert.is_true(key_escape(env))
		env.now.value = env.now.value + 10
		assert.is_true(key_escape(env))
		assert.is_true(env.runtime.active())
		env.fireTimers(2)
	end)

	it("fails closed when the escape repaint timer raises", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		write_file(staged, "pixels")
		press(env, 150, 150)
		release(env, 150, 150)
		assert.is_true(key_escape(env))
		env.chromeReplaceFails = true
		env.fireTimers(2)
		local notes = notifications_with("Annotation failed — nothing uploaded")
		assert.equals(1, #notes)
		assert.is_true(tostring(notes[1][3]):find("injected chrome failure", 1, true) ~= nil)
		assert.is_true(env.tap.stopped)
		assert.equals(1, #env.tasks)
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
		assert.is_true(marks_canvas(env).deleted)
		assert.is_true(chrome_canvas(env).deleted)
		assert.is_false(file_exists(staged))
	end)
end)

describe("screenshot marks send", function()
	it("ships the frozen capture unchanged with zero marks", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		assert.is_true(key_return(env))
		assert.equals(2, #env.tasks)
		local ship = env.tasks[2]
		assert.same({ "--ship", staged }, ship.args)
		assert.is_false(file_exists(staged:gsub("%.png$", "") .. ".marks.json"))
		env.fireLastTask(0, "local: x\n", "")
		assert.equals(0, #env.notifications)
		assert.is_false(env.runtime.active())
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
	end)

	it("writes the spec atomically and ships it with the marks", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		press(env, 150, 150)
		drag(env, 250, 220)
		release(env, 250, 220)
		assert.is_true(key_return(env))
		local spec = staged:gsub("%.png$", "") .. ".marks.json"
		assert.is_true(file_exists(spec))
		assert.is_false(file_exists(spec .. ".tmp"))
		local content = read_file(spec)
		assert.is_true(content:find('"schema": 1', 1, true) ~= nil)
		assert.is_true(content:find('"marks": 1', 1, true) ~= nil)
		assert.is_true(content:find('"op": "rrect_stroke"', 1, true) ~= nil)
		assert.is_true(content:find("#FF3B30", 1, true) ~= nil)
		assert.equals(2, #env.tasks)
		assert.same({ "--ship", staged, "--marks", spec }, env.tasks[2].args)
	end)

	it("keeps the staged capture when the spec write fails", function()
		env.restore()
		env = setup()
		local missing = env.staging .. "missing/"
		assert.is_true(env.start_session({ opts = { stagingDir = missing } }))
		env.fireTimers(10)
		assert.equals(1, #env.tasks)
		local staged = missing .. "late.png"
		env.fireLastTask(0, "staged=" .. staged .. "\n", "")
		press(env, 150, 150)
		drag(env, 250, 220)
		release(env, 250, 220)
		assert.is_true(key_return(env))
		local notes = notifications_with("Screenshot not uploaded")
		assert.equals(1, #notes)
		assert.is_true(tostring(notes[1][3]):find(staged, 1, true) ~= nil)
		assert.equals(1, #env.tasks)
		assert.is_false(env.runtime.active())
	end)

	it("posts the ship error without uploading again", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		press(env, 150, 150)
		release(env, 250, 220)
		assert.is_true(key_return(env))
		assert.equals(2, #env.tasks)
		env.fireLastTask(1, "", "upload failed")
		assert.same({ { "Screenshot not uploaded", "", "upload failed" } }, env.notifications)
		assert.equals(2, #env.tasks)
		assert.is_false(file_exists(staged .. ".phantom"))
	end)
end)

describe("screenshot marks safety", function()
	it("stops the tap and ships nothing when the handler throws", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		press(env, 150, 150)
		local event = make_event(env, "leftMouseDragged", 200, 200, {}, nil, nil, true)
		assert.is_false(env.tapCallback(event))
		assert.is_true(env.tap.stopped)
		local notes = notifications_with("Annotation failed — nothing uploaded")
		assert.equals(1, #notes)
		assert.is_true(tostring(notes[1][3]):find("injected location failure", 1, true) ~= nil)
		assert.equals(1, #env.tasks)
		assert.is_false(env.runtime.active())
	end)

	it("auto-cancels after ten idle minutes with a timeout notice", function()
		assert.is_true(env.start_session())
		local staged = stage_ok(env)
		write_file(staged, "pixels")
		env.fireTimers(600)
		assert.same({ { "Annotation timed out — nothing uploaded", "", "" } }, env.notifications)
		assert.is_false(env.runtime.active())
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
		assert.is_false(file_exists(staged))
	end)

	it("deletes a staged file that arrives after a cancel", function()
		assert.is_true(env.start_session())
		env.fireTimers(10)
		assert.is_true(env.runtime.cancel())
		local late = env.staging .. "late.png"
		write_file(late, "pixels")
		env.fireLastTask(0, "staged=" .. late .. "\n", "")
		assert.is_false(file_exists(late))
		assert.equals(0, #notifications_with("Screenshot failed"))
	end)

	it("resets the idle timer on input", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		local first = nil
		for _, timer in ipairs(env.timers) do
			if timer.delay == 600 and not timer.stopped then
				first = timer
			end
		end
		assert.is_not_nil(first)
		move(env, 300, 300)
		assert.is_true(first.stopped)
		local second = nil
		for _, timer in ipairs(env.timers) do
			if timer.delay == 600 and not timer.stopped then
				second = timer
			end
		end
		assert.is_not_nil(second)
		assert.is_true(first ~= second)
	end)
end)

describe("screenshot marks reduce motion", function()
	it("makes the chrome fades instant and tears down synchronously", function()
		assert.is_true(env.start_session({ reduceMotion = true }))
		stage_ok(env)
		assert.same({ 0 }, chrome_canvas(env).showCalls)
		assert.is_true(env.runtime.cancel())
		-- finish_overlay hides, then the synchronous teardown hides again.
		assert.same({ 0, 0 }, chrome_canvas(env).hideCalls)
		assert.is_true(env.backdrop.deleted)
		assert.is_false(env.runtime.active())
	end)

	it("fades the overlay out on send without reduce motion", function()
		assert.is_true(env.start_session())
		stage_ok(env)
		assert.is_true(key_return(env))
		assert.same({ 0.1 }, chrome_canvas(env).hideCalls)
		assert.is_false(env.backdrop.deleted)
		env.fireTimers(0.15)
		assert.is_true(env.backdrop.deleted)
	end)
end)

describe("screenshot marks pill on an offset screen", function()
	local Model = assert(loadfile(MODEL_PATH))()

	it("keeps a full-screen pill and keys line inside MAC_SCREEN", function()
		assert.is_true(env.start_session({ region = MAC_SCREEN, screen = MAC_SCREEN }))
		stage_ok(env)
		local pill, keys = last_pill_and_keys(env)
		assert.equals(45, pill.h)
		assert.equals(809, pill.y)
		assert.equals(MAC_SCREEN.h - 16, pill.y + pill.h)
		assert.is_true(pill.x >= 0)
		assert.is_true(keys.y + keys.h <= MAC_SCREEN.h)
	end)

	it("places a below pill 8 pt under the region's local bottom", function()
		local region = { x = 200, y = 400, w = 800, h = 430 }
		assert.is_true(env.start_session({ region = region, screen = MAC_SCREEN }))
		stage_ok(env)
		local pill = last_pill_and_keys(env)
		assert.equals(808, pill.y)
		assert.is_true(pill.y + pill.h <= MAC_SCREEN.h)
		local local_center_x = (region.x - MAC_SCREEN.x) + region.w / 2
		assert.is_true(math.abs((pill.x + pill.w / 2) - local_center_x) <= 1)
	end)

	it("translates a secondary-display origin into canvas-local points", function()
		local screen = { x = 1440, y = -120, w = 1920, h = 1080 }
		local region = { x = 1640, y = 0, w = 800, h = 500 }
		assert.is_true(env.start_session({ region = region, screen = screen }))
		stage_ok(env)
		local pill = last_pill_and_keys(env)
		assert.equals(628, pill.y)
		assert.is_true(math.abs((pill.x + pill.w / 2) - 600) <= 1)
		assert.is_true(pill.x >= 0)
		assert.is_true(pill.x + pill.w <= screen.w)
		assert.is_true(pill.y >= 0)
		assert.is_true(pill.y + pill.h <= screen.h)
	end)

	it("dodges in one space when the pointer is over the drawn pill", function()
		assert.is_true(env.start_session({ region = MAC_SCREEN, screen = MAC_SCREEN }))
		stage_ok(env)
		local pill = last_pill_and_keys(env)
		move(env, pill.x + 10 + MAC_SCREEN.x, pill.y + 10 + MAC_SCREEN.y)
		local dodged = last_pill_and_keys(env)
		assert.equals(Model.STYLE.PILL_EDGE, dodged.y)
	end)
end)
