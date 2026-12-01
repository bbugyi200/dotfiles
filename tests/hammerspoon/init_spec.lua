local INIT_PATH = "home/dot_hammerspoon/init.lua"
local COUNTDOWN_PATH = "home/dot_hammerspoon/pomodoro_countdown.lua"

local function make_started_object(kind)
	return {
		kind = kind,
		started = false,
		stop_calls = 0,
		start_calls = 0,
		start = function(self)
			self.started = true
			self.start_calls = self.start_calls + 1
			return self
		end,
		stop = function(self)
			self.started = false
			self.stop_calls = self.stop_calls + 1
		end,
	}
end

local function make_menu(env, autosave_name)
	local menu = {
		autosave_name = autosave_name,
		title = nil,
		tooltip = nil,
		menu = nil,
		set_menu_calls = 0,
		removed = false,
		returned = false,
	}

	function menu:setTitle(title)
		self.title = title
		table.insert(env.menu_title_calls, { menu = self, title = title })
		return self
	end

	function menu:setTooltip(tooltip)
		self.tooltip = tooltip
		return self
	end

	function menu:setMenu(items)
		self.menu = items
		self.set_menu_calls = self.set_menu_calls + 1
		return self
	end

	function menu:removeFromMenuBar()
		self.removed = true
		return self
	end

	function menu:returnToMenuBar()
		self.returned = true
		self.removed = false
		return self
	end

	return menu
end

local function json_decode(text)
	local source = tostring(text or "")
	local index = 1

	local function peek()
		return source:sub(index, index)
	end

	local function skip()
		while source:sub(index, index):match("%s") do
			index = index + 1
		end
	end

	local parse_value
	local function parse_string()
		index = index + 1
		local chars = {}
		while true do
			local char = source:sub(index, index)
			if char == "" then
				error("unterminated string")
			end
			if char == '"' then
				index = index + 1
				break
			end
			if char == "\\" then
				local escaped = source:sub(index + 1, index + 1)
				local mapped = ({
					n = "\n",
					t = "\t",
					r = "\r",
					['"'] = '"',
					["\\"] = "\\",
					["/"] = "/",
				})[escaped]
				table.insert(chars, mapped or escaped)
				index = index + 2
			else
				table.insert(chars, char)
				index = index + 1
			end
		end
		return table.concat(chars)
	end

	local function parse_number()
		local start = index
		if peek() == "-" then
			index = index + 1
		end
		while source:sub(index, index):match("%d") do
			index = index + 1
		end
		if peek() == "." then
			index = index + 1
			while source:sub(index, index):match("%d") do
				index = index + 1
			end
		end
		return tonumber(source:sub(start, index - 1))
	end

	local function parse_array()
		index = index + 1
		skip()
		local array = {}
		if peek() == "]" then
			index = index + 1
			return array
		end
		while true do
			table.insert(array, parse_value())
			skip()
			if peek() == "]" then
				index = index + 1
				break
			end
			if peek() ~= "," then
				error("expected comma")
			end
			index = index + 1
			skip()
		end
		return array
	end

	local function parse_object()
		index = index + 1
		skip()
		local object = {}
		if peek() == "}" then
			index = index + 1
			return object
		end
		while true do
			skip()
			if peek() ~= '"' then
				error("expected key")
			end
			local key = parse_string()
			skip()
			if peek() ~= ":" then
				error("expected colon")
			end
			index = index + 1
			object[key] = parse_value()
			skip()
			if peek() == "}" then
				index = index + 1
				break
			end
			if peek() ~= "," then
				error("expected comma")
			end
			index = index + 1
		end
		return object
	end

	parse_value = function()
		skip()
		local char = peek()
		if char == '"' then
			return parse_string()
		end
		if char == "{" then
			return parse_object()
		end
		if char == "[" then
			return parse_array()
		end
		if source:sub(index, index + 3) == "true" then
			index = index + 4
			return true
		end
		if source:sub(index, index + 4) == "false" then
			index = index + 5
			return false
		end
		if source:sub(index, index + 3) == "null" then
			index = index + 4
			return nil
		end
		if char == "-" or char:match("%d") then
			return parse_number()
		end
		error("unexpected json at " .. tostring(char))
	end

	return parse_value()
end

local function args_has(args, flag)
	if type(args) ~= "table" then
		return false
	end
	for _, arg in ipairs(args) do
		if arg == flag then
			return true
		end
	end
	return false
end

local function make_task(env, command, callback, args)
	local task = {
		command = command,
		callback = callback,
		args = args,
		started = false,
		terminated = false,
		start_calls = 0,
		env = nil,
	}

	function task:setEnvironment(environment)
		assert(not self.started, "setEnvironment must run before start")
		self.env = environment
		return self
	end

	function task:start()
		self.started = true
		self.start_calls = self.start_calls + 1
		local completion = nil
		if args and args[1] == "themes" then
			completion = env.theme_completion
		elseif args and args[1] == "pomodoro" then
			if args_has(args, "--gaps") then
				completion = env.task_completion
			elseif args_has(args, "--last") then
				completion = env.last_completion or env.task_completion
			else
				completion = env.fallback_completion or env.task_completion
			end
		else
			completion = env.task_completion
		end
		if callback and completion then
			callback(completion.exit_code, completion.stdout, completion.stderr)
		end
		return self
	end

	function task:terminate()
		self.terminated = true
	end

	table.insert(env.tasks, task)
	return task
end

local function make_styledtext(env)
	local styled_mt = {}
	styled_mt.__concat = function(a, b)
		local function parts(value)
			if type(value) == "string" then
				return value, { { text = value, attributes = nil } }
			end
			if type(value) == "table" and value.is_styledtext then
				return value.text, value.spans
			end
			error("cannot concatenate " .. type(value))
		end

		local a_text, a_spans = parts(a)
		local b_text, b_spans = parts(b)
		local new_spans = {}
		for _, span in ipairs(a_spans) do
			table.insert(new_spans, span)
		end
		for _, span in ipairs(b_spans) do
			table.insert(new_spans, span)
		end
		local composed = {
			text = a_text .. b_text,
			spans = new_spans,
			is_styledtext = true,
		}
		setmetatable(composed, styled_mt)
		table.insert(env.styled_compositions, { text = composed.text, spans = new_spans })
		return composed
	end

	return {
		defaultFonts = {
			menuBar = { name = ".AppleSystemUIFont", size = 14 },
		},
		fontTraits = {
			boldFont = "bold",
		},
		convertFont = function(font, trait)
			table.insert(env.convert_font_calls, { font = font, trait = trait })
			return {
				name = ".SFNS-Bold",
				size = font and font.size or nil,
			}
		end,
		validFont = function(name)
			env.valid_font_calls[name] = (env.valid_font_calls[name] or 0) + 1
			if env.invalid_fonts and env.invalid_fonts[name] then
				return false
			end
			return name ~= ".SFNS-Bold"
		end,
		new = function(text, attributes)
			if env.fail_styling then
				error("injected styling failure")
			end
			table.insert(env.styled_text_calls, {
				text = text,
				attributes = attributes,
			})
			local object = {
				text = text,
				attributes = attributes,
				spans = { { text = text, attributes = attributes } },
				is_styledtext = true,
			}
			setmetatable(object, styled_mt)
			return object
		end,
	}
end

local function make_hs(env)
	local hs = {}

	hs.hotkey = {
		bind = function(mods, key, message, fn)
			local binding = { mods = mods, key = key, message = message, fn = fn }
			table.insert(env.hotkeys, binding)
			return binding
		end,
	}

	hs.task = {
		new = function(command, callback, args, ...)
			-- Real hs.task.new ignores anything after the arguments table.
			assert(select("#", ...) == 0, "hs.task.new takes no environment argument")
			local task = make_task(env, command, callback, args)
			if args and args[1] == "themes" then
				table.remove(env.tasks)
				table.insert(env.theme_tasks, task)
			end
			return task
		end,
	}

	hs.timer = {
		new = function(interval, callback, continue_on_error)
			local timer = make_started_object("timer")
			timer.interval = interval
			timer.callback = callback
			timer.continue_on_error = continue_on_error
			table.insert(env.timers, timer)
			return timer
		end,
		delayed = {
			new = function(delay, fn)
				local timer = make_started_object("delayed_timer")
				timer.delay = delay
				timer.fn = fn
				timer.running = false
				local base_start = timer.start
				timer.start = function(self)
					base_start(self)
					self.running = true
					return self
				end
				local base_stop = timer.stop
				timer.stop = function(self)
					base_stop(self)
					self.running = false
					return self
				end
				table.insert(env.delayed_timers, timer)
				return timer
			end,
		},
	}

	hs.menubar = {
		new = function(autosave_name)
			local menu = make_menu(env, autosave_name)
			table.insert(env.menus, menu)
			return menu
		end,
	}

	hs.caffeinate = {
		watcher = {
			systemDidWake = 1,
			screensDidWake = 2,
			screensDidUnlock = 3,
			new = function(callback)
				local watcher = make_started_object("wake_watcher")
				watcher.callback = callback
				table.insert(env.wake_watchers, watcher)
				return watcher
			end,
		},
	}

	hs.pathwatcher = {
		new = function(path, callback)
			local is_vault = type(path) == "string" and path:sub(-#"/bob") == "/bob"
			if is_vault then
				if env.options and env.options.vault_watcher_error then
					error(env.options.vault_watcher_error)
				end
				if env.options and env.options.pathwatcher_error then
					error(env.options.pathwatcher_error)
				end
				if env.options and (env.options.vault_watcher_nil or env.options.pathwatcher_nil) then
					return nil
				end
			end
			local watcher = make_started_object("path_watcher")
			watcher.path = path
			watcher.callback = callback
			table.insert(env.path_watchers, watcher)
			return watcher
		end,
	}

	hs.styledtext = make_styledtext(env)

	hs.json = {
		decode = function(text)
			table.insert(env.json_decode_calls, text)
			if env.json_decode_error then
				error(env.json_decode_error)
			end
			return json_decode(text)
		end,
	}

	hs.host = {
		interfaceStyle = function()
			env.host_calls = (env.host_calls or 0) + 1
			if env.host_error then
				error(env.host_error)
			end
			return env.interface_style
		end,
	}

	function hs.printf(...)
		table.insert(env.printf_calls, { ... })
	end

	function hs.reload()
		env.reload_calls = env.reload_calls + 1
	end

	return hs
end

local function load_real_presentation()
	local chunk = assert(loadfile(COUNTDOWN_PATH))
	return chunk()
end

local function setup_hammerspoon_init_environment(options)
	options = options or {}
	local env = {
		previous_hs = _G.hs,
		previous_runtime = _G.BobPomodoroCountdown,
		previous_pomodoro_module = package.loaded.pomodoro_countdown,
		previous_screenshot_module = package.loaded.screenshot_region,
		previous_ping_module = package.loaded.ping_indicator,
		previous_highlights_module = package.loaded.highlights_tab_keys,
		previous_screen_recorder_module = package.loaded.screen_recorder,
		previous_screenshot_marks_module = package.loaded.screenshot_marks,
		previous_mac_notify_module = package.loaded.mac_notify,
		hotkeys = {},
		ping_start_calls = {},
		highlights_start_calls = {},
		screen_recorder_start_calls = {},
		screen_recorder_chord_calls = {},
		screen_recorder_region_calls = {},
		screenshot_pick_options = {},
		screenshot_marks_active = options.screenshot_marks_active == true,
		screenshot_marks_start_calls = {},
		tasks = {},
		theme_tasks = {},
		timers = {},
		delayed_timers = {},
		menus = {},
		wake_watchers = {},
		path_watchers = {},
		notifications = {},
		options = options,
		printf_calls = {},
		menu_title_calls = {},
		styled_text_calls = {},
		styled_compositions = {},
		convert_font_calls = {},
		valid_font_calls = {},
		json_decode_calls = {},
		task_completion = options.task_completion,
		last_completion = options.last_completion,
		fallback_completion = options.fallback_completion,
		theme_completion = options.theme_completion,
		reload_calls = 0,
		fail_styling = false,
		host_calls = 0,
		invalid_fonts = options.invalid_fonts,
	}

	_G.hs = make_hs(env)
	package.loaded.mac_notify = {
		post = function(title, subtitle, body)
			table.insert(env.notifications, { title, subtitle, body })
		end,
	}
	_G.BobPomodoroCountdown = options.runtime
	if options.presentation ~= nil then
		package.loaded.pomodoro_countdown = { presentation = options.presentation }
	else
		package.loaded.pomodoro_countdown = load_real_presentation()
	end
	package.loaded.screenshot_region = {
		pick = function(callback, opts)
			table.insert(env.screenshot_pick_callbacks, callback)
			table.insert(env.screenshot_pick_options, opts)
		end,
	}
	package.loaded.ping_indicator = {
		start = function(...)
			table.insert(env.ping_start_calls, { ... })
			if options.ping_start_error then
				error(options.ping_start_error)
			end
		end,
	}
	package.loaded.highlights_tab_keys = {
		start = function(...)
			table.insert(env.highlights_start_calls, { ... })
			if options.highlights_start_error then
				error(options.highlights_start_error)
			end
		end,
	}
	package.loaded.screenshot_marks = {
		active = function()
			return env.screenshot_marks_active
		end,
		start = function(region, handoff)
			table.insert(env.screenshot_marks_start_calls, { region = region, handoff = handoff })
			return true
		end,
	}
	package.loaded.screen_recorder = {
		CHORD = { mods = { "ctrl", "alt", "shift" }, key = "v" },
		isChordEvent = function(event)
			return event and event.key == "v" and event.mods == "video"
		end,
		startRegion = function(region)
			table.insert(env.screen_recorder_region_calls, region)
		end,
		start = function(...)
			table.insert(env.screen_recorder_start_calls, { ... })
			if options.screen_recorder_start_error then
				error(options.screen_recorder_start_error)
			end
		end,
		onChord = function(...)
			table.insert(env.screen_recorder_chord_calls, { ... })
		end,
	}
	env.screenshot_pick_callbacks = {}

	function env.load_init()
		return dofile(INIT_PATH)
	end

	function env.restore()
		_G.hs = env.previous_hs
		_G.BobPomodoroCountdown = env.previous_runtime
		package.loaded.pomodoro_countdown = env.previous_pomodoro_module
		package.loaded.screenshot_region = env.previous_screenshot_module
		package.loaded.ping_indicator = env.previous_ping_module
		package.loaded.highlights_tab_keys = env.previous_highlights_module
		package.loaded.screen_recorder = env.previous_screen_recorder_module
		package.loaded.screenshot_marks = env.previous_screenshot_marks_module
		package.loaded.mac_notify = env.previous_mac_notify_module
	end

	return env
end

local active_env = nil

local function load_init_with(options)
	active_env = setup_hammerspoon_init_environment(options)
	local ok, error_message = xpcall(active_env.load_init, debug.traceback)
	return ok, error_message, active_env
end

local function title_text(title)
	if type(title) == "string" then
		return title
	end
	if type(title) == "table" and type(title.text) == "string" then
		return title.text
	end
	return tostring(title)
end

local function title_spans(title)
	if type(title) == "table" and type(title.spans) == "table" then
		return title.spans
	end
	return nil
end

local function find_span_with_text(spans, needle)
	for _, span in ipairs(spans) do
		if type(span.text) == "string" and span.text:find(needle, 1, true) then
			return span
		end
	end
	return nil
end

local function freeze_clock()
	local real_time = os.time
	local real_date = os.date
	local fixed = real_time()
	local original_time = real_time
	os.time = function(table_value)
		if table_value == nil then
			return fixed
		end
		return original_time(table_value)
	end
	os.date = function(format, time_value)
		if time_value == nil then
			return real_date(format, fixed)
		end
		return real_date(format, time_value)
	end
	return function()
		os.time = real_time
		os.date = real_date
	end, fixed
end

local function freeze_clock_at(fixed)
	local real_time = os.time
	local real_date = os.date
	local original_time = real_time
	os.time = function(table_value)
		if table_value == nil then
			return fixed
		end
		return original_time(table_value)
	end
	os.date = function(format, time_value)
		if time_value == nil then
			return real_date(format, fixed)
		end
		return real_date(format, time_value)
	end
	return function()
		os.time = real_time
		os.date = real_date
	end
end

local function today_at(hour, minute)
	local day = os.date("*t")
	day.hour = hour
	day.min = minute
	day.sec = 0
	day.isdst = nil
	return os.time(day)
end

local function task_command_text(task)
	if type(task.args) == "table" then
		return table.concat(task.args, " ")
	end
	return ""
end

local BOB_THEME_LIST_JSON = [[{
  "schema_version": 1,
  "themes": [
    {"key": "bob", "name": "BOB", "hue": "magenta", "hue_source": "hash", "exempt": false},
    {"key": "decks", "name": "DECKS", "hue": "blue", "hue_source": "hash", "exempt": false},
    {"key": "gtd", "name": "GTD", "hue": null, "hue_source": "exempt", "exempt": true},
    {"key": "job", "name": "JOB", "hue": "aqua", "hue_source": "area", "exempt": false}
  ]
}]]

local function menu_items(menu)
	if type(menu.menu) == "function" then
		return menu.menu()
	end
	return menu.menu
end

local function menu_refresh_fn(menu)
	local items = menu_items(menu)
	if type(items) ~= "table" then
		return nil
	end
	for _, item in ipairs(items) do
		if type(item) == "table" and item.title == "Refresh" and type(item.fn) == "function" then
			return item.fn
		end
	end
	return nil
end

describe("Hammerspoon init", function()
	after_each(function()
		if active_env then
			active_env.restore()
			active_env = nil
		end
	end)

	it("loads in a fresh Lua state and installs Pomodoro runtime objects", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("table", type(runtime))
		assert.is_not_nil(runtime.menu)
		assert.is_not_nil(runtime.task)
		assert.is_not_nil(runtime.tickTimer)
		assert.is_not_nil(runtime.syncTimer)
		assert.is_not_nil(runtime.wakeWatcher)
		assert.is_true(runtime.tickTimer.started)
		assert.equals(0.5, runtime.tickTimer.interval)
		assert.is_true(runtime.syncTimer.started)
		assert.is_true(runtime.wakeWatcher.started)
		assert.equals(3, #env.hotkeys)
		assert.equals(1, #env.menus)
		assert.equals(2, #env.timers)
		assert.equals(1, #env.wake_watchers)
		assert.equals(1, #env.path_watchers)
	end)

	it("posts screenshot failures through the shared notification module", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		env.task_completion = { exit_code = 7, stdout = "", stderr = "upload failed" }
		package.loaded.screen_recorder.captureStill({ x = 10, y = 20, w = 30, h = 40 })
		assert.same({ { "Screenshot failed", "", "upload failed" } }, env.notifications)
	end)

	it("replaces a stale non-table Pomodoro runtime global", function()
		local ok, error_message = load_init_with({ runtime = "stale" })
		assert.is_true(ok, error_message)
		assert.equals("table", type(_G.BobPomodoroCountdown))
	end)

	it("starts the ping indicator exactly once", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		assert.equals(1, #env.ping_start_calls)
	end)

	it("starts the Highlights tab keys exactly once", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		assert.equals(1, #env.highlights_start_calls)
	end)

	it("starts the screen recorder exactly once", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		assert.equals(1, #env.screen_recorder_start_calls)
	end)

	it("binds the region-recording chord next to the screenshot chord", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		assert.equals(3, #env.hotkeys)
		assert.same({ "ctrl", "alt", "shift" }, env.hotkeys[2].mods)
		assert.equals("s", env.hotkeys[2].key)
		assert.same({ "ctrl", "alt", "shift" }, env.hotkeys[3].mods)
		assert.equals("v", env.hotkeys[3].key)
		env.hotkeys[3].fn()
		assert.equals(1, #env.screen_recorder_chord_calls)
	end)

	it("cross-triggers a recording from the screenshot picker selection", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		env.hotkeys[2].fn()
		local opts = env.screenshot_pick_options[1]
		assert.is_function(opts.onKey)
		local cancelled = false
		local region = { x = 30, y = 40, w = 250, h = 180 }
		assert.is_true(opts.onKey({ key = "v", mods = "video" }, {
			region = function()
				return region
			end,
			cancel = function()
				cancelled = true
			end,
		}))
		assert.is_true(cancelled)
		assert.same(region, env.screen_recorder_region_calls[1])
	end)

	it("hands annotation off to the marks session", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		env.hotkeys[2].fn()
		local opts = env.screenshot_pick_options[1]
		assert.is_function(opts.onAnnotate)
		local region = { x = 30, y = 40, w = 250, h = 180 }
		local handoff = { backdrop = "backdrop" }
		assert.is_true(opts.onAnnotate(region, handoff))
		assert.same({ { region = region, handoff = handoff } }, env.screenshot_marks_start_calls)
	end)

	it("ignores the screenshot chord while an annotation session is active", function()
		local ok, error_message, env = load_init_with({ screenshot_marks_active = true })
		assert.is_true(ok, error_message)
		env.hotkeys[2].fn()
		assert.equals(0, #env.screenshot_pick_options)
		assert.equals(0, #env.screenshot_marks_start_calls)
	end)

	it("logs a throwing Highlights start and still installs the Pomodoro runtime", function()
		local ok, error_message, env = load_init_with({ highlights_start_error = "boom" })
		assert.is_true(ok, error_message)
		assert.equals(1, #env.highlights_start_calls)

		local logged = false
		for _, call in ipairs(env.printf_calls) do
			if tostring(call[1]):find("Bob Highlights tab keys start failed", 1, true) ~= nil then
				logged = true
			end
		end
		assert.is_true(logged)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("table", type(runtime))
		assert.is_not_nil(runtime.menu)
		assert.is_not_nil(runtime.tickTimer)
		assert.is_not_nil(runtime.syncTimer)
		assert.is_not_nil(runtime.wakeWatcher)
		assert.equals(1, #env.menus)
		assert.equals(2, #env.timers)
		assert.equals(1, #env.wake_watchers)
		assert.equals(1, #env.path_watchers)
		assert.equals(3, #env.hotkeys)
	end)

	it("logs a throwing screen recorder start and still installs the Pomodoro runtime", function()
		local ok, error_message, env = load_init_with({ screen_recorder_start_error = "boom" })
		assert.is_true(ok, error_message)
		assert.equals(1, #env.screen_recorder_start_calls)

		local logged = false
		for _, call in ipairs(env.printf_calls) do
			if tostring(call[1]):find("Bob screen recorder start failed", 1, true) ~= nil then
				logged = true
			end
		end
		assert.is_true(logged)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("table", type(runtime))
		assert.is_not_nil(runtime.menu)
		assert.is_not_nil(runtime.tickTimer)
		assert.is_not_nil(runtime.syncTimer)
		assert.is_not_nil(runtime.wakeWatcher)
		assert.equals(1, #env.menus)
		assert.equals(2, #env.timers)
		assert.equals(1, #env.wake_watchers)
		assert.equals(1, #env.path_watchers)
		assert.equals(3, #env.hotkeys)
	end)

	it("logs a throwing ping start and still installs the Pomodoro runtime", function()
		local ok, error_message, env = load_init_with({ ping_start_error = "boom" })
		assert.is_true(ok, error_message)
		assert.equals(1, #env.ping_start_calls)

		local logged = false
		for _, call in ipairs(env.printf_calls) do
			if tostring(call[1]):find("Bob ping start failed", 1, true) ~= nil then
				logged = true
			end
		end
		assert.is_true(logged)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("table", type(runtime))
		assert.is_not_nil(runtime.menu)
		assert.is_not_nil(runtime.tickTimer)
		assert.is_not_nil(runtime.syncTimer)
		assert.is_not_nil(runtime.wakeWatcher)
		assert.equals(1, #env.menus)
		assert.equals(2, #env.timers)
		assert.equals(1, #env.wake_watchers)
		assert.equals(1, #env.path_watchers)
	end)

	it("cleans up retained Pomodoro runtime objects and reuses the menu on reload", function()
		local ok, error_message = load_init_with()
		assert.is_true(ok, error_message)

		local first_env = active_env
		local runtime = _G.BobPomodoroCountdown
		local old_menu = runtime.menu
		local old_task = runtime.task
		local old_tick_timer = runtime.tickTimer
		local old_sync_timer = runtime.syncTimer
		local old_wake_watcher = runtime.wakeWatcher
		local old_vault_watcher = runtime.vaultWatcher
		local old_debounce = runtime.vaultChangeDebounce

		local second_env = setup_hammerspoon_init_environment({ runtime = runtime })
		active_env = {
			restore = function()
				second_env.restore()
				first_env.restore()
			end,
		}

		ok, error_message = xpcall(second_env.load_init, debug.traceback)
		assert.is_true(ok, error_message)

		assert.equals(old_menu, runtime.menu)
		assert.is_true(old_task.terminated)
		assert.equals(1, old_tick_timer.stop_calls)
		assert.equals(1, old_sync_timer.stop_calls)
		assert.equals(1, old_wake_watcher.stop_calls)
		assert.equals(1, old_vault_watcher.stop_calls)
		assert.equals(1, old_debounce.stop_calls)
		assert.is_not_nil(runtime.task)
		assert.not_equals(old_task, runtime.task)
		assert.is_not_nil(runtime.tickTimer)
		assert.not_equals(old_tick_timer, runtime.tickTimer)
		assert.is_not_nil(runtime.syncTimer)
		assert.not_equals(old_sync_timer, runtime.syncTimer)
		assert.is_not_nil(runtime.wakeWatcher)
		assert.not_equals(old_wake_watcher, runtime.wakeWatcher)
		assert.is_not_nil(runtime.vaultWatcher)
		assert.not_equals(old_vault_watcher, runtime.vaultWatcher)
		assert.is_not_nil(runtime.vaultChangeDebounce)
		assert.not_equals(old_debounce, runtime.vaultChangeDebounce)
	end)

	it("delivers a named active payload with full context and keeps --show-stale --worked", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("DEEP WORK", runtime.state.fullTheme)
		assert.equals("10:15", runtime.state.stopTime)
		assert.equals("0950-1015", runtime.state.range)
		assert.equals("25m", runtime.state.duration)
		assert.equals(25, runtime.state.durationMinutes)
		assert.equals(9, runtime.state.startHour)
		assert.equals(50, runtime.state.startMinute)

		assert.is_true(#env.tasks >= 1)
		assert.is_true(task_command_text(env.tasks[1]):find("--show-stale", 1, true) ~= nil)
		assert.is_true(task_command_text(env.tasks[1]):find("--worked", 1, true) ~= nil)

		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("🍅", 1, true) ~= nil)
		assert.is_true(title:find("DEEP WORK", 1, true) ~= nil)
		assert.is_true(title:find("(25m)", 1, true) ~= nil)
		assert.is_nil(title:find("10:15", 1, true))

		assert.is_true(runtime.menu.tooltip:find("DEEP WORK (25m)", 1, true) == 1)
		assert.is_true(runtime.menu.tooltip:find("Stops at 10:15", 1, true) ~= nil)
		assert.is_true(runtime.menu.tooltip:find(runtime.state.rawOutput, 1, true) ~= nil)

		assert.equals("DEEP WORK (25m) → 10:15", menu_items(runtime.menu)[1].title)
		assert.equals(runtime.state.rawOutput, menu_items(runtime.menu)[2].title)
		assert.is_true(menu_items(runtime.menu)[3].title:find("Last sync", 1, true) ~= nil)
		assert.is_not_nil(menu_refresh_fn(runtime.menu))
	end)

	it("delivers an unnamed linked-task payload as a derived home title", function()
		local restore_clock = freeze_clock_at(today_at(9, 0))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0900-0950 sase",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("sase", runtime.state.fullTheme)
		assert.equals("09:50", runtime.state.stopTime)
		assert.equals("0900-0950", runtime.state.range)
		assert.equals("50m", runtime.state.duration)

		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("🍅", 1, true) ~= nil)
		assert.is_true(title:find("sase", 1, true) ~= nil)
		assert.is_true(title:find("(50m)", 1, true) ~= nil)
		assert.is_nil(title:find("UNTITLED", 1, true))
		assert.is_true(task_command_text(env.tasks[1]):find("--show-stale", 1, true) ~= nil)
	end)

	it("shows worked totals on idle syncs and preserves the reminder anchor", function()
		local restore_clock, fixed = freeze_clock()
		local worked_output = "No current Pomodoro · 1h35m worked today"
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 0, stdout = "[WORKED 95m]\n", stderr = "" },
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("missing", runtime.state.status)
		assert.equals(95, runtime.state.workedMinutes)
		assert.equals("\194\1601h35m\194\160", title_text(runtime.menu.title))
		assert.equals(worked_output, runtime.menu.tooltip)
		assert.equals(worked_output, menu_items(runtime.menu)[1].title)
		assert.is_true(menu_items(runtime.menu)[2].title:find("Next reminder at", 1, true) ~= nil)
		assert.is_not_nil(menu_refresh_fn(runtime.menu))
		assert.is_true(task_command_text(env.tasks[1]):find("--show-stale", 1, true) ~= nil)
		assert.is_true(task_command_text(env.tasks[1]):find("--worked", 1, true) ~= nil)

		local reminder_anchor = runtime.state.missingShownEpoch
		runtime.state.missingShownEpoch = fixed - 60
		runtime.tickTimer.callback()
		assert.equals("\194\1601h35m φ 1m\194\160", title_text(env.menu_title_calls[#env.menu_title_calls].title))

		runtime.state.missingShownEpoch = reminder_anchor
		env.task_completion = { exit_code = 0, stdout = "[WORKED 120m]", stderr = "" }
		runtime.syncTimer.callback()
		restore_clock()
		assert.equals(reminder_anchor, runtime.state.missingShownEpoch)
		assert.equals(120, runtime.state.workedMinutes)
		assert.equals("\194\1602h0m\194\160", title_text(runtime.menu.title))
		assert.equals("No current Pomodoro · 2h0m worked today", runtime.menu.tooltip)
	end)

	it("requests --gaps with an exit-2 fallback through --last to the worked-only view", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		local command = task_command_text(env.tasks[1])
		assert.equals("pomodoro --show-stale --worked --last --gaps", command)
		assert.is_true(env.tasks[1].command:match("/.cargo/bin/bob$") ~= nil)
		assert.same({
			HOME = os.getenv("HOME"),
			PATH = os.getenv("HOME") .. "/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
			LANG = os.getenv("LANG") or "en_US.UTF-8",
			BOB_DIR = os.getenv("HOME") .. "/bob",
		}, env.tasks[1].env)
	end)

	it("shows the last-end mark on idle syncs with tooltip and dropdown rows", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 230m] [LAST 1430-1435] — BUILD",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("missing", runtime.state.status)
		assert.equals(230, runtime.state.workedMinutes)
		assert.equals("14:35", runtime.state.lastStopTime)
		assert.equals("BUILD", runtime.state.lastTheme)
		assert.equals("5m", runtime.state.lastDuration)

		local worked_output = "No current Pomodoro · 3h50m worked today"
		assert.equals(worked_output .. "\nBUILD (5m) ended at 14:35", runtime.menu.tooltip)

		local items = menu_items(runtime.menu)
		assert.equals(worked_output, items[1].title)
		assert.equals("BUILD (5m) ended at 14:35", items[2].title)
		assert.is_true(items[2].disabled)
		assert.is_true(items[3].title:find("Next reminder at", 1, true) ~= nil)

		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("⇥ 14:35 ·", 1, true) ~= nil)
		assert.is_true(title:find("3h50m", 1, true) ~= nil)
		assert.is_nil(title:find("🍅", 1, true))

		local spans = assert(title_spans(runtime.menu.title))
		assert.equals("⇥ ", spans[1].text)
		assert.equals("14:35", spans[2].text)
		assert.equals(" · ", spans[3].text)
		assert.is_true(spans[4].text:find("3h50m", 1, true) ~= nil)
		assert.are.same({ list = "System", name = "labelColor", alpha = 1 }, spans[1].attributes.color)
		assert.are.same({ list = "System", name = "labelColor", alpha = 1 }, spans[2].attributes.color)
		assert.is_nil(spans[1].attributes.backgroundColor)
		assert.is_nil(spans[2].attributes.backgroundColor)
		assert.is_nil(spans[3].attributes.backgroundColor)

		runtime.state.missingShownEpoch = fixed - 60
		runtime.tickTimer.callback()
		local reminder_title = title_text(env.menu_title_calls[#env.menu_title_calls].title)
		assert.is_true(reminder_title:find("⇥ 14:35 ·", 1, true) ~= nil)
		assert.is_true(reminder_title:find("3h50m", 1, true) ~= nil)
		assert.is_true(reminder_title:find("φ 1m", 1, true) ~= nil)
		local reminder_spans = assert(title_spans(env.menu_title_calls[#env.menu_title_calls].title))
		assert.equals("⇥ ", reminder_spans[1].text)
		assert.equals("14:35", reminder_spans[2].text)
		assert.is_nil(reminder_spans[1].attributes.backgroundColor)
		assert.is_nil(reminder_spans[2].attributes.backgroundColor)

		env.task_completion = { exit_code = 0, stdout = "[WORKED 95m]", stderr = "" }
		runtime.syncTimer.callback()
		restore_clock()
		assert.is_nil(runtime.state.lastStopTime)
		assert.is_nil(runtime.state.lastTheme)
		assert.equals(worked_output:gsub("3h50m", "1h35m"), runtime.menu.tooltip)
	end)

	it("keeps the bare worked view without a last-end row or tooltip line", function()
		local ok, error_message = load_init_with({
			task_completion = { exit_code = 0, stdout = "[WORKED 95m]\n", stderr = "" },
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.is_nil(runtime.state.lastStopTime)
		assert.equals("No current Pomodoro · 1h35m worked today", runtime.menu.tooltip)
		local items = menu_items(runtime.menu)
		for _, item in ipairs(items) do
			assert.is_nil((item.title or ""):find("ended at", 1, true))
		end
		assert.is_true(items[2].title:find("Next reminder at", 1, true) ~= nil)
	end)

	it("hides the menu when the last-end token is invalid or trailed by junk", function()
		for _, stdout in ipairs({
			"[WORKED 95m] [LAST 2560-0000]",
			"[WORKED 95m] junk",
			"[WORKED 95m] [GAPS 360m]",
			"[WORKED 95m] [GAPS 360m 37]",
			"[WORKED 95m] [GAPS 360 37%]",
			"[WORKED 95m] [FOO 1]",
			"[WORKED 95m] [GAPS 360m 37%] junk",
		}) do
			local ok, error_message = load_init_with({
				task_completion = { exit_code = 0, stdout = stdout, stderr = "" },
			})
			assert.is_true(ok, error_message, stdout)
			assert.is_nil(_G.BobPomodoroCountdown.state, stdout)
			assert.is_true(_G.BobPomodoroCountdown.menu.removed, stdout)
		end
	end)

	it("shows Gap Time tooltip and dropdown lines without changing the idle title", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 175m] [GAPS 360m 37%] [LAST 1700-1710] — READ",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("missing", runtime.state.status)
		assert.equals(175, runtime.state.workedMinutes)
		assert.equals(360, runtime.state.gapMinutes)
		assert.equals("37%", runtime.state.gapCoverage)
		assert.equals("17:10", runtime.state.lastStopTime)
		assert.equals("READ", runtime.state.lastTheme)

		local gap_line = "Gap time today 6h 00m · 37% tracked"
		local worked_output = "No current Pomodoro · 2h55m worked today"
		assert.equals(worked_output .. "\n" .. gap_line .. "\nREAD (10m) ended at 17:10", runtime.menu.tooltip)

		local items = menu_items(runtime.menu)
		assert.equals(worked_output, items[1].title)
		assert.equals(gap_line, items[2].title)
		assert.is_true(items[2].disabled)
		assert.equals("READ (10m) ended at 17:10", items[3].title)
		assert.is_true(items[4].title:find("Next reminder at", 1, true) ~= nil)

		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("⇥ 17:10 ·", 1, true) ~= nil)
		assert.is_true(title:find("2h55m", 1, true) ~= nil)
		assert.is_nil(title:find("Gap time", 1, true))
		assert.is_nil(title:find("6h 00m", 1, true))
		assert.is_nil(title:find("🍅", 1, true))
		restore_clock()
		assert.equals(fixed, runtime.state.lastSyncEpoch)
	end)

	it("shows the Gap Time line without a last-end row when the day has a span but no LAST token", function()
		local ok, error_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 45m] [GAPS 15m 75%]",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals(15, runtime.state.gapMinutes)
		assert.equals("75%", runtime.state.gapCoverage)
		assert.is_nil(runtime.state.lastStopTime)
		local gap_line = "Gap time today 15m · 75% tracked"
		assert.equals("No current Pomodoro · 0h45m worked today\n" .. gap_line, runtime.menu.tooltip)
		local items = menu_items(runtime.menu)
		assert.equals(gap_line, items[2].title)
		assert.is_true(items[3].title:find("Next reminder at", 1, true) ~= nil)
		assert.is_nil(title_text(runtime.menu.title):find("Gap time", 1, true))
	end)

	it("anchors the missing reminder to today's last end so phi tracks the open gap", function()
		local last_end = today_at(17, 10)
		local now = last_end + 60
		local restore_clock = freeze_clock_at(now)
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 175m] [GAPS 360m 37%] [LAST 1700-1710] — READ",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals(last_end, runtime.state.missingShownEpoch)

		runtime.tickTimer.callback()
		local reminder_title = title_text(env.menu_title_calls[#env.menu_title_calls].title)
		assert.is_true(reminder_title:find("⇥ 17:10 ·", 1, true) ~= nil)
		assert.is_true(reminder_title:find("φ 1m", 1, true) ~= nil)

		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(last_end, runtime.state.missingShownEpoch)
		restore_clock()
	end)

	it("keeps the app-local reminder anchor when no last end is known", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 0, stdout = "[WORKED 95m] [GAPS 15m 80%]", stderr = "" },
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals(fixed, runtime.state.missingShownEpoch)
		assert.equals(15, runtime.state.gapMinutes)

		restore_clock()
		restore_clock = freeze_clock_at(fixed + 90)
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(fixed, runtime.state.missingShownEpoch)
		restore_clock()
		assert.is_not_nil(env)
	end)

	it("re-anchors wake and unlock to last end when LAST is present", function()
		local last_end = today_at(14, 35)
		local now = last_end + 300
		local restore_clock = freeze_clock_at(now)
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 230m] [LAST 1430-1435] — BUILD",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals(last_end, runtime.state.missingShownEpoch)

		for _, eventType in ipairs({
			_G.hs.caffeinate.watcher.systemDidWake,
			_G.hs.caffeinate.watcher.screensDidWake,
			_G.hs.caffeinate.watcher.screensDidUnlock,
		}) do
			runtime.task = nil
			runtime.wakeWatcher.callback(eventType)
			assert.equals(last_end, runtime.state.missingShownEpoch)
		end
		restore_clock()
		assert.is_not_nil(env)
	end)

	it("clears the active context when moving to idle with a last end", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("DEEP WORK", runtime.state.fullTheme)

		env.task_completion = {
			exit_code = 0,
			stdout = "[WORKED 230m] [LAST 1430-1435] — BUILD",
			stderr = "",
		}
		runtime.syncTimer.callback()
		restore_clock()

		assert.equals("missing", runtime.state.status)
		assert.is_nil(runtime.state.fullTheme)
		assert.is_nil(runtime.state.stopTime)
		assert.is_nil(runtime.state.endEpoch)
		assert.equals("14:35", runtime.state.lastStopTime)
		assert.equals("BUILD", runtime.state.lastTheme)
		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("⇥ 14:35 ·", 1, true) ~= nil)
		assert.is_nil(title:find("🍅", 1, true))
	end)

	it("shows the last-end row without a duration when the range is degenerate", function()
		local ok, error_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 95m] [LAST 1430-1430] — BUILD",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals("14:30", runtime.state.lastStopTime)
		assert.equals("BUILD", runtime.state.lastTheme)
		assert.is_nil(runtime.state.lastDuration)
		assert.equals("No current Pomodoro · 1h35m worked today\nBUILD ended at 14:30", runtime.menu.tooltip)
		assert.equals("BUILD ended at 14:30", menu_items(runtime.menu)[2].title)

		local untitled_ok, untitled_message, untitled_env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 95m] [LAST 1430-1435]",
				stderr = "",
			},
		})
		assert.is_true(untitled_ok, untitled_message)
		local untitled_runtime = _G.BobPomodoroCountdown
		assert.equals("UNTITLED", untitled_runtime.state.lastTheme)
		assert.equals("5m", untitled_runtime.state.lastDuration)

		local linked_ok, linked_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[WORKED 95m] [LAST 0950-1015] sase",
				stderr = "",
			},
		})
		assert.is_true(linked_ok, linked_message)
		local linked_runtime = _G.BobPomodoroCountdown
		assert.equals("sase", linked_runtime.state.lastTheme)
		assert.equals(
			"No current Pomodoro · 1h35m worked today\nsase (25m) ended at 10:15",
			linked_runtime.menu.tooltip
		)
		-- Silence unused-variable warnings for the second and third loads.
		assert.is_not_nil(untitled_env)
	end)

	it("retries the direct bob call without --gaps then without --last only on exit 2", function()
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 2, stdout = "", stderr = "unsupported --gaps" },
			fallback_completion = { exit_code = 0, stdout = "[WORKED 25m]", stderr = "" },
		})
		assert.is_true(ok, error_message)
		assert.equals(3, #env.tasks)
		assert.equals("pomodoro --show-stale --worked --last --gaps", task_command_text(env.tasks[1]))
		assert.equals("pomodoro --show-stale --worked --last", task_command_text(env.tasks[2]))
		assert.equals("pomodoro --show-stale --worked", task_command_text(env.tasks[3]))
		assert.equals("missing", _G.BobPomodoroCountdown.state.status)
	end)

	it("does not fall back when --gaps fails with a non-2 exit", function()
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 1, stdout = "", stderr = "boom" },
			last_completion = {
				exit_code = 0,
				stdout = "[WORKED 25m] [LAST 1430-1435] — BUILD",
				stderr = "",
			},
			fallback_completion = { exit_code = 0, stdout = "[WORKED 25m]", stderr = "" },
		})
		assert.is_true(ok, error_message)
		assert.equals(1, #env.tasks)
		assert.equals("pomodoro --show-stale --worked --last --gaps", task_command_text(env.tasks[1]))
		assert.is_nil(_G.BobPomodoroCountdown.state)
		assert.is_true(_G.BobPomodoroCountdown.menu.removed)
	end)

	it("stops the fallback at --last when older bob only rejects --gaps", function()
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 2, stdout = "", stderr = "unsupported --gaps" },
			last_completion = {
				exit_code = 0,
				stdout = "[WORKED 230m] [LAST 1430-1435] — BUILD",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		assert.equals(2, #env.tasks)
		assert.equals("pomodoro --show-stale --worked --last --gaps", task_command_text(env.tasks[1]))
		assert.equals("pomodoro --show-stale --worked --last", task_command_text(env.tasks[2]))
		local runtime = _G.BobPomodoroCountdown
		assert.equals("missing", runtime.state.status)
		assert.equals("14:35", runtime.state.lastStopTime)
		assert.is_nil(runtime.state.gapMinutes)
	end)

	it("clears active context when worked output replaces the current session", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		env.task_completion = { exit_code = 0, stdout = "[WORKED 25m]", stderr = "" }
		runtime.syncTimer.callback()
		restore_clock()

		assert.equals("missing", runtime.state.status)
		assert.is_nil(runtime.state.fullTheme)
		assert.is_nil(runtime.state.stopTime)
		assert.is_nil(runtime.state.duration)
		assert.equals("\194\1600h25m\194\160", title_text(runtime.menu.title))
	end)

	it("hides the menu when the worked line is malformed", function()
		local ok, error_message = load_init_with({
			task_completion = { exit_code = 0, stdout = "[WORKED xm]", stderr = "" },
		})
		assert.is_true(ok, error_message)
		assert.is_nil(_G.BobPomodoroCountdown.state)
		assert.is_true(_G.BobPomodoroCountdown.menu.removed)
	end)

	it("renders the same state without the stop before the end and with it after", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "[<13m] 0950-1015 — DEEP WORK",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "10:15",
			startHour = 9,
			startMinute = 50,
			endHour = 10,
			endMinute = 15,
			durationMinutes = 25,
			duration = "25m",
			endEpoch = fixed + 60,
			lastSyncEpoch = fixed,
		}
		runtime.tickTimer.callback()
		local running_title = title_text(env.menu_title_calls[#env.menu_title_calls].title)
		assert.is_true(running_title:find("(25m)", 1, true) ~= nil)
		assert.is_nil(running_title:find("10:15", 1, true))

		runtime.state.endEpoch = fixed - 1
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		env.task_completion = { exit_code = 0, stdout = "[OVERDUE by 0m] 0950-1015 — DEEP WORK", stderr = "" }
		runtime.tickTimer.callback()
		restore_clock()
		local overdue_title = title_text(env.menu_title_calls[#env.menu_title_calls].title)
		assert.is_true(overdue_title:find("(25m)", 1, true) ~= nil)
		assert.is_true(overdue_title:find("→", 1, true) ~= nil)
		assert.is_true(overdue_title:find("10:15", 1, true) ~= nil)
	end)

	it("delivers a stale-overdue payload with theme, stop time, and OVERDUE status", function()
		-- Freeze after the 09:15 stop (not at the wall clock): the stale
		-- payload only renders stop time and OVERDUE once now is past the stop.
		local restore_clock = freeze_clock_at(today_at(10, 0))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[OVERDUE by 45m] 0900-0915 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("DEEP WORK", runtime.state.fullTheme)
		assert.equals("09:15", runtime.state.stopTime)
		assert.equals("overdue", runtime.state.status)
		assert.equals("15m", runtime.state.duration)

		assert.is_true(task_command_text(env.tasks[1]):find("--show-stale", 1, true) ~= nil)

		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("DEEP WORK", 1, true) ~= nil)
		assert.is_true(title:find("(15m)", 1, true) ~= nil)
		assert.is_true(title:find("09:15", 1, true) ~= nil)
		assert.is_true(title:find("OVERDUE", 1, true) ~= nil)
		assert.is_nil(title:find("OVERDUE POMODORO", 1, true))
	end)

	it("flashes only the OVERDUE badge with constant text and context styling", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "[OVERDUE by 15m] 0900-0915 — DEEP WORK",
			status = "overdue",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "09:15",
			endHour = 9,
			endMinute = 15,
			durationMinutes = 15,
			duration = "15m",
			endEpoch = fixed - 901,
			lastSyncEpoch = fixed,
		}
		local base_calls = #env.menu_title_calls
		runtime.tickTimer.callback()
		runtime.tickTimer.callback()
		restore_clock()

		assert.equals(base_calls + 2, #env.menu_title_calls)
		local first_title = env.menu_title_calls[base_calls + 1].title
		local second_title = env.menu_title_calls[base_calls + 2].title
		assert.equals(title_text(first_title), title_text(second_title))

		local first_spans = assert(title_spans(first_title))
		local second_spans = assert(title_spans(second_title))
		assert.equals(9, #first_spans)
		assert.equals(9, #second_spans)
		assert.equals("DEEP WORK", first_spans[1].text)
		assert.equals(" ", first_spans[2].text)
		assert.equals("(15m)", first_spans[3].text)
		assert.equals(" → ", first_spans[4].text)
		assert.equals("09:15", first_spans[5].text)
		assert.equals(" · ", first_spans[6].text)
		assert.equals("🍅", first_spans[7].text)
		assert.equals(" ", first_spans[8].text)

		local badge_text = first_spans[9].text
		assert.equals(second_spans[9].text, badge_text)
		assert.is_true(badge_text:find("OVERDUE", 1, true) ~= nil)
		assert.is_nil(badge_text:find("POMODORO", 1, true))
		assert.equals("\194\160OVERDUE\194\160", badge_text)

		for index = 1, 8 do
			assert.are.same(first_spans[index].attributes, second_spans[index].attributes)
			assert.is_nil(first_spans[index].attributes.backgroundColor)
		end
		assert.are.same({ list = "System", name = "labelColor", alpha = 1 }, first_spans[3].attributes.color)

		local first_badge = first_spans[9].attributes
		local second_badge = second_spans[9].attributes
		assert.equals(first_badge.font.name, second_badge.font.name)
		assert.equals(first_badge.font.size, second_badge.font.size)
		assert.is_false(
			first_badge.color.hex == second_badge.color.hex
				and first_badge.backgroundColor == second_badge.backgroundColor
		)
		local steady, flash = first_badge, second_badge
		if steady.backgroundColor ~= nil then
			steady, flash = second_badge, first_badge
		end
		assert.is_nil(steady.backgroundColor)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, steady.color)
		assert.are.same({ hex = "#FFFFFF", alpha = 1 }, flash.color)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, flash.backgroundColor)

		local context_color = { list = "System", name = "labelColor", alpha = 1 }
		assert.are.same(context_color, first_spans[1].attributes.color)
		assert.are.same(context_color, first_spans[5].attributes.color)
		assert.are.same(context_color, first_spans[7].attributes.color)
	end)

	it("pulses only the overdue count for the first ten seconds of each minute", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "[<13m] 0950-1015 — DEEP WORK",
			status = "overdue",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "10:15",
			startHour = 9,
			startMinute = 50,
			endHour = 10,
			endMinute = 15,
			durationMinutes = 15,
			duration = "15m",
			endEpoch = fixed - 62,
			lastSyncEpoch = fixed,
			zeroSyncRequested = true,
		}
		local base_calls = #env.menu_title_calls
		runtime.tickTimer.callback()
		runtime.tickTimer.callback()
		local first_title = env.menu_title_calls[base_calls + 1].title
		local second_title = env.menu_title_calls[base_calls + 2].title
		assert.equals(title_text(first_title), title_text(second_title))

		local first_spans = assert(title_spans(first_title))
		local second_spans = assert(title_spans(second_title))
		assert.equals(9, #first_spans)
		assert.equals(9, #second_spans)

		local count_text = first_spans[9].text
		assert.equals(second_spans[9].text, count_text)
		assert.equals("\194\160+01:02\194\160", count_text)

		for index = 1, 8 do
			assert.are.same(first_spans[index].attributes, second_spans[index].attributes)
			assert.is_nil(first_spans[index].attributes.backgroundColor)
		end

		local first_count = first_spans[9].attributes
		local second_count = second_spans[9].attributes
		assert.equals(first_count.font.name, second_count.font.name)
		assert.equals(first_count.font.size, second_count.font.size)
		assert.is_false(
			first_count.color.hex == second_count.color.hex
				and first_count.backgroundColor == second_count.backgroundColor
		)
		local steady, flash = first_count, second_count
		if steady.backgroundColor ~= nil then
			steady, flash = second_count, first_count
		end
		assert.is_nil(steady.backgroundColor)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, steady.color)
		assert.are.same({ hex = "#FFFFFF", alpha = 1 }, flash.color)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, flash.backgroundColor)

		runtime.state.endEpoch = fixed - 71
		runtime.state.zeroSyncRequested = true
		runtime.tickTimer.callback()
		runtime.tickTimer.callback()
		restore_clock()
		local third_title = env.menu_title_calls[base_calls + 3].title
		local fourth_title = env.menu_title_calls[base_calls + 4].title
		assert.equals(title_text(third_title), title_text(fourth_title))
		local third_spans = assert(title_spans(third_title))
		local fourth_spans = assert(title_spans(fourth_title))
		assert.equals("\194\160+01:11\194\160", third_spans[9].text)
		assert.equals("\194\160+01:11\194\160", fourth_spans[9].text)
		for _, spans in ipairs({ third_spans, fourth_spans }) do
			assert.is_nil(spans[9].attributes.backgroundColor)
			assert.are.same({ hex = "#E3413B", alpha = 1 }, spans[9].attributes.color)
		end
	end)

	it("does not animate countdown, recently overdue between pulses, or missing states", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local states = {
			{ status = "active", endEpoch = fixed + 300, fullTheme = "DEEP WORK", stopTime = "10:15" },
			{ status = "overdue", endEpoch = fixed - 30, fullTheme = "DEEP WORK", stopTime = "10:15" },
			{ status = "missing" },
		}
		local runtime = _G.BobPomodoroCountdown
		for _, state in ipairs(states) do
			if state.status == "missing" then
				runtime.state = {
					rawOutput = "No current Pomodoro",
					status = "missing",
					lastSyncEpoch = fixed,
					missingShownEpoch = fixed - 120,
				}
			else
				runtime.state = {
					rawOutput = "0900-0915 Test task",
					status = state.status,
					taskText = "— DEEP WORK",
					fullTheme = state.fullTheme,
					displayTheme = state.fullTheme,
					stopTime = state.stopTime,
					endHour = 10,
					endMinute = 15,
					endEpoch = state.endEpoch,
					lastSyncEpoch = fixed,
				}
			end
			local first_call = #env.menu_title_calls + 1
			_G.BobPomodoroCountdown.tickTimer.callback()
			_G.BobPomodoroCountdown.tickTimer.callback()
			local first_title = env.menu_title_calls[first_call].title
			local second_title = env.menu_title_calls[first_call + 1].title
			assert.equals(title_text(first_title), title_text(second_title))
			if state.status == "overdue" then
				local steady_first = assert(title_spans(first_title))
				local steady_second = assert(title_spans(second_title))
				assert.equals("\194\160+00:30\194\160", steady_first[#steady_first].text)
				assert.equals("\194\160+00:30\194\160", steady_second[#steady_second].text)
			end
			for index = first_call, first_call + 1 do
				local spans = title_spans(env.menu_title_calls[index].title)
				if spans then
					for _, span in ipairs(spans) do
						assert.is_nil(span.attributes.backgroundColor)
					end
				end
			end
		end
		restore_clock()
	end)

	it("validates converted bold fonts and resolves mono fonts once per load", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = os.time(),
			missingShownEpoch = os.time() - 60,
		}
		runtime.tickTimer.callback()
		runtime.tickTimer.callback()
		runtime.state = {
			rawOutput = "0900-0915 Test task",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "09:15",
			endHour = 9,
			endMinute = 15,
			endEpoch = os.time() - 901,
			lastSyncEpoch = os.time(),
		}
		runtime.tickTimer.callback()
		runtime.tickTimer.callback()

		assert.equals(1, env.valid_font_calls[".SFNS-Bold"])
		assert.is_true((env.valid_font_calls["Helvetica-Bold"] or 0) >= 1)
		assert.is_true((env.valid_font_calls["Menlo-Regular"] or 0) >= 1)
		assert.is_true((env.valid_font_calls["Menlo-Bold"] or 0) >= 1)

		local missing_call = nil
		local saw_missing_flash = false
		local saw_missing_suffix_flash = false
		local saw_warning_flash = false
		local saw_warning_steady = false
		for _, call in ipairs(env.styled_text_calls) do
			if call.text == "\194\160NO POMODORO" then
				if call.attributes.backgroundColor then
					saw_missing_flash = true
					assert.are.same({ hex = "#062E14", alpha = 1 }, call.attributes.color)
					assert.are.same({ hex = "#30d158", alpha = 1 }, call.attributes.backgroundColor)
					assert.not_equals(".SFNS-Bold", call.attributes.font.name)
					assert.is_true((env.valid_font_calls[call.attributes.font.name] or 0) >= 1)
				else
					missing_call = call
				end
			elseif call.text == " φ " or call.text == "1m\194\160" then
				if call.attributes.backgroundColor then
					saw_missing_suffix_flash = true
					assert.are.same({ hex = "#062E14", alpha = 1 }, call.attributes.color)
					assert.are.same({ hex = "#30d158", alpha = 1 }, call.attributes.backgroundColor)
				else
					assert.are.same({ hex = "#30d158", alpha = 1 }, call.attributes.color)
					assert.is_nil(call.attributes.backgroundColor)
				end
			elseif call.text == "\194\160OVERDUE\194\160" or call.text == "OVERDUE" then
				if call.attributes.backgroundColor then
					saw_warning_flash = true
					assert.are.same({ hex = "#FFFFFF", alpha = 1 }, call.attributes.color)
					assert.are.same({ hex = "#E3413B", alpha = 1 }, call.attributes.backgroundColor)
				elseif call.text == "\194\160OVERDUE\194\160" then
					saw_warning_steady = true
					assert.are.same({ hex = "#E3413B", alpha = 1 }, call.attributes.color)
				end
			end

			local font = call.attributes and call.attributes.font
			if font then
				assert.not_equals(".SFNS-Bold", font.name)
				if font.name ~= ".AppleSystemUIFont" then
					assert.is_true((env.valid_font_calls[font.name] or 0) >= 1)
				end
			end
		end

		assert.is_not_nil(missing_call)
		assert.are.same({ hex = "#30d158", alpha = 1 }, missing_call.attributes.color)
		assert.is_true(saw_missing_flash)
		assert.is_true(saw_missing_suffix_flash)
		assert.is_true(saw_warning_flash)
		assert.is_true(saw_warning_steady)
	end)

	it("leaves a complete readable title when styling fails", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "[<13m] 0950-1015 — DEEP WORK",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "10:15",
			endHour = 10,
			endMinute = 15,
			durationMinutes = 25,
			duration = "25m",
			endEpoch = fixed + 60,
			lastSyncEpoch = fixed,
		}
		env.fail_styling = true
		runtime.tickTimer.callback()
		restore_clock()

		local title = env.menu_title_calls[#env.menu_title_calls].title
		assert.equals("string", type(title))
		assert.is_true(title:find("🍅", 1, true) ~= nil)
		assert.is_true(title:find("DEEP WORK", 1, true) ~= nil)
		assert.is_true(title:find("(25m)", 1, true) ~= nil)
	end)

	it("replaces displayed context on rename and retime", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		assert.equals("DEEP WORK", _G.BobPomodoroCountdown.state.fullTheme)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		_G.BobPomodoroCountdown.syncTimer.callback()
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("FOCUS TIME", runtime.state.fullTheme)
		assert.equals("10:20", runtime.state.stopTime)
		assert.equals("20m", runtime.state.duration)
		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("FOCUS TIME", 1, true) ~= nil)
		assert.is_true(title:find("(20m)", 1, true) ~= nil)
		assert.is_nil(title:find("DEEP WORK", 1, true))
		assert.is_true(runtime.menu.tooltip:find("FOCUS TIME (20m)", 1, true) ~= nil)
		assert.is_true(runtime.menu.tooltip:find("Stops at 10:20", 1, true) ~= nil)
		assert.equals("FOCUS TIME (20m) → 10:20", menu_items(runtime.menu)[1].title)
	end)

	it("keeps one installed Pomodoro menu builder across syncs, ticks, and hide/recover", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.equals("function", type(runtime.menu.menu))
		local builder = runtime.menu.menu
		assert.equals(1, runtime.menu.set_menu_calls)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		_G.BobPomodoroCountdown.syncTimer.callback()
		_G.BobPomodoroCountdown.tickTimer.callback()
		_G.BobPomodoroCountdown.wakeWatcher.callback(_G.hs.caffeinate.watcher.systemDidWake)

		active_env.task_completion = { exit_code = 0, stdout = "not a pomodoro", stderr = "" }
		runtime.syncTimer.callback()
		assert.is_nil(runtime.state)
		assert.is_true(runtime.menu.removed)
		assert.same({}, menu_items(runtime.menu))

		active_env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.syncTimer.callback()
		restore_clock()

		assert.equals("FOCUS TIME", runtime.state.fullTheme)
		assert.equals(1, runtime.menu.set_menu_calls)
		assert.is_true(runtime.menu.menu == builder)
		assert.equals("FOCUS TIME (20m) → 10:20", menu_items(runtime.menu)[1].title)
	end)

	it("clears old context on empty success and recovers on later valid output", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		assert.equals("DEEP WORK", _G.BobPomodoroCountdown.state.fullTheme)

		env.task_completion = { exit_code = 0, stdout = "   \n", stderr = "" }
		_G.BobPomodoroCountdown.syncTimer.callback()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("missing", runtime.state.status)
		assert.is_nil(runtime.state.fullTheme)
		assert.is_nil(runtime.state.stopTime)
		assert.is_nil(runtime.state.duration)
		assert.equals("\194\160NO POMODORO\194\160", title_text(runtime.menu.title))
		assert.equals("No current Pomodoro", runtime.menu.tooltip)
		assert.equals("No current Pomodoro", menu_items(runtime.menu)[1].title)
		assert.is_nil(runtime.menu.tooltip:find("DEEP WORK", 1, true))
		assert.is_nil(runtime.menu.tooltip:find("Stops at", 1, true))
		assert.is_nil(runtime.menu.tooltip:find("(25m)", 1, true))

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		_G.BobPomodoroCountdown.syncTimer.callback()
		restore_clock()

		assert.equals("FOCUS TIME", runtime.state.fullTheme)
		local title = title_text(runtime.menu.title)
		assert.is_true(title:find("FOCUS TIME", 1, true) ~= nil)
	end)

	it("hides the menu on malformed output and recovers on later valid output", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.is_not_nil(runtime.state)

		active_env.task_completion = { exit_code = 0, stdout = "not a pomodoro", stderr = "" }
		runtime.syncTimer.callback()
		assert.is_nil(runtime.state)
		assert.is_true(runtime.menu.removed)
		assert.is_true(#active_env.printf_calls >= 1)

		active_env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.syncTimer.callback()
		restore_clock()
		assert.equals("FOCUS TIME", runtime.state.fullTheme)
	end)

	it("hides the menu on nonzero exit and recovers on later valid output", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown

		active_env.task_completion = { exit_code = 1, stdout = "", stderr = "boom" }
		runtime.syncTimer.callback()
		assert.is_nil(runtime.state)
		assert.is_true(runtime.menu.removed)

		active_env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.syncTimer.callback()
		restore_clock()
		assert.equals("FOCUS TIME", runtime.state.fullTheme)
	end)

	it("starts only one sync task at a time", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		assert.equals(1, #env.tasks)

		_G.BobPomodoroCountdown.syncTimer.callback()
		assert.equals(1, #env.tasks)
	end)

	it("installs a vault watcher on $HOME/bob with a 60s safety poll", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		local home = os.getenv("HOME")
		local vault_watcher = nil
		for _, watcher in ipairs(env.path_watchers) do
			if watcher.path == home .. "/bob" then
				vault_watcher = watcher
			end
		end
		assert.is_not_nil(vault_watcher)
		assert.equals(runtime.vaultWatcher, vault_watcher)
		assert.is_true(vault_watcher.started)
		assert.equals(60, runtime.syncTimer.interval)
		assert.equals(1, #env.path_watchers)
		assert.equals(2, #env.timers)
		assert.equals(1, #env.delayed_timers)
		assert.equals(0.25, runtime.vaultChangeDebounce.delay)
		assert.equals(runtime.vaultChangeDebounce, env.delayed_timers[1])
	end)

	it("re-syncs through the debounce when today's day file changes", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local home = os.getenv("HOME")
		local today_path = home .. "/bob/" .. os.date("%Y") .. "/" .. os.date("%Y%m%d") .. ".md"
		local vault_watcher = nil
		for _, watcher in ipairs(env.path_watchers) do
			if watcher.path == home .. "/bob" then
				vault_watcher = watcher
			end
		end
		assert.is_not_nil(vault_watcher)

		local tasks_before = #env.tasks
		vault_watcher.callback({ today_path }, {})
		assert.equals(1, runtime.vaultChangeDebounce.start_calls)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.vaultChangeDebounce.fn()
		restore_clock()
		assert.equals(tasks_before + 1, #env.tasks)
		assert.is_true(task_command_text(env.tasks[#env.tasks]):find("--show-stale", 1, true) ~= nil)
	end)

	it("ignores vault events outside today's day file", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local fixed = os.time()
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local home = os.getenv("HOME")
		local year = os.date("%Y")
		local stamp = os.date("%Y%m%d")
		local yesterday = fixed - 86400
		local unrelated = {
			home .. "/bob/.git/FETCH_HEAD",
			home .. "/bob/.obsidian/workspace.json",
			home .. "/bob/" .. os.date("%Y", yesterday) .. "/" .. os.date("%Y%m%d", yesterday) .. ".md",
			home .. "/bob/" .. year .. "/NOTES.md",
			home .. "/bob/other-" .. stamp .. ".md",
		}
		local vault_watcher = nil
		for _, watcher in ipairs(env.path_watchers) do
			if watcher.path == home .. "/bob" then
				vault_watcher = watcher
			end
		end
		assert.is_not_nil(vault_watcher)

		local tasks_before = #env.tasks
		for _, path in ipairs(unrelated) do
			vault_watcher.callback({ path }, {})
		end
		restore_clock()
		assert.equals(0, runtime.vaultChangeDebounce.start_calls)
		assert.equals(tasks_before, #env.tasks)
	end)

	it("collapses a burst of day-file saves into one sync", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local home = os.getenv("HOME")
		local today_path = home .. "/bob/" .. os.date("%Y") .. "/" .. os.date("%Y%m%d") .. ".md"
		local vault_watcher = nil
		for _, watcher in ipairs(env.path_watchers) do
			if watcher.path == home .. "/bob" then
				vault_watcher = watcher
			end
		end
		assert.is_not_nil(vault_watcher)

		local tasks_before = #env.tasks
		vault_watcher.callback({ today_path }, {})
		vault_watcher.callback({ today_path }, {})
		vault_watcher.callback({ today_path }, {})
		assert.equals(3, runtime.vaultChangeDebounce.start_calls)
		assert.equals(tasks_before, #env.tasks)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.vaultChangeDebounce.fn()
		restore_clock()
		assert.equals(tasks_before + 1, #env.tasks)
	end)

	it("queues one follow-up sync for changes that land mid-sync", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local valid_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — DEEP WORK",
			stderr = "",
		}
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.is_not_nil(runtime.task)
		assert.equals(1, #env.tasks)

		local home = os.getenv("HOME")
		local today_path = home .. "/bob/" .. os.date("%Y") .. "/" .. os.date("%Y%m%d") .. ".md"
		local vault_watcher = nil
		for _, watcher in ipairs(env.path_watchers) do
			if watcher.path == home .. "/bob" then
				vault_watcher = watcher
			end
		end
		assert.is_not_nil(vault_watcher)

		vault_watcher.callback({ today_path }, {})
		runtime.vaultChangeDebounce.fn()
		assert.equals(1, #env.tasks)
		assert.is_true(runtime.resyncRequested)

		env.task_completion = valid_completion
		local first_task = env.tasks[1]
		first_task.callback(0, valid_completion.stdout, valid_completion.stderr)
		assert.equals(2, #env.tasks)
		assert.is_false(runtime.resyncRequested)

		env.task_completion = nil
		runtime.syncTimer.callback()
		assert.equals(3, #env.tasks)
		local third_task = env.tasks[3]

		vault_watcher.callback({ today_path }, {})
		runtime.vaultChangeDebounce.fn()
		vault_watcher.callback({ today_path }, {})
		runtime.vaultChangeDebounce.fn()
		assert.equals(3, #env.tasks)
		assert.is_true(runtime.resyncRequested)

		env.task_completion = valid_completion
		third_task.callback(0, valid_completion.stdout, valid_completion.stderr)
		restore_clock()
		assert.equals(4, #env.tasks)
		assert.is_false(runtime.resyncRequested)
		assert.is_nil(runtime.task)

		local follow_up = env.tasks[4]
		follow_up.callback(0, valid_completion.stdout, valid_completion.stderr)
		assert.equals(4, #env.tasks)
	end)

	it("drops poll ticks that land mid-sync without queueing a follow-up", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local valid_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — DEEP WORK",
			stderr = "",
		}
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		assert.is_not_nil(runtime.task)

		runtime.syncTimer.callback()
		assert.equals(1, #env.tasks)
		assert.is_false(runtime.resyncRequested)

		env.task_completion = valid_completion
		env.tasks[1].callback(0, valid_completion.stdout, valid_completion.stderr)
		restore_clock()
		assert.equals(1, #env.tasks)
		assert.is_nil(runtime.task)
	end)

	it("falls back to the 15s poll when the vault watcher cannot start", function()
		local cases = {
			{ vault_watcher_error = "boom" },
			{ vault_watcher_nil = true },
		}
		for _, options in ipairs(cases) do
			local restore_clock = freeze_clock_at(today_at(9, 50))
			options.task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			}
			local ok, error_message, env = load_init_with(options)
			assert.is_true(ok, error_message)

			local runtime = _G.BobPomodoroCountdown
			assert.is_nil(runtime.vaultWatcher)
			assert.is_not_nil(runtime.menu)
			assert.is_not_nil(runtime.tickTimer)
			assert.is_not_nil(runtime.syncTimer)
			assert.is_not_nil(runtime.wakeWatcher)
			assert.equals(15, runtime.syncTimer.interval)
			assert.equals(0, #env.path_watchers)

			local logged = false
			for _, call in ipairs(env.printf_calls) do
				if tostring(call[1]):find("vault watcher unavailable", 1, true) ~= nil then
					logged = true
				end
			end
			assert.is_true(logged)
			restore_clock()
			active_env.restore()
			active_env = nil
		end
	end)

	it("registers no config watcher: chezmoi owns Hammerspoon restarts", function()
		-- Config restarts are owned by chezmoi's
		-- run_onchange_after_restart_hammerspoon hook, not an in-config watcher.
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local home = os.getenv("HOME")
		for _, watcher in ipairs(env.path_watchers) do
			assert.not_equals(home .. "/.hammerspoon/", watcher.path)
		end
		assert.equals(0, env.reload_calls)
	end)

	it("requests one sync when crossing zero", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		env.task_completion = {
			exit_code = 0,
			stdout = "[OVERDUE by 0m] 0900-0915 — DEEP WORK",
			stderr = "",
		}

		runtime.state = {
			rawOutput = "[<1m] 0900-0915 — DEEP WORK",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "09:15",
			endHour = 9,
			endMinute = 15,
			endEpoch = fixed - 1,
			lastSyncEpoch = fixed,
			zeroSyncRequested = nil,
		}
		runtime.task = nil
		local tasks_before = #env.tasks
		local old_state = runtime.state
		runtime.tickTimer.callback()
		assert.equals(tasks_before + 1, #env.tasks)
		assert.is_true(old_state.zeroSyncRequested)
		assert.equals("overdue", runtime.state.status)

		local tasks_after_first = #env.tasks
		runtime.tickTimer.callback()
		assert.equals(tasks_after_first, #env.tasks)
		restore_clock()
	end)

	it("syncs on wake and unlock", function()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		runtime.task = nil
		local tasks_before = #env.tasks

		runtime.wakeWatcher.callback(_G.hs.caffeinate.watcher.systemDidWake)
		runtime.task = nil
		runtime.wakeWatcher.callback(_G.hs.caffeinate.watcher.screensDidUnlock)
		assert.equals(tasks_before + 2, #env.tasks)
	end)

	it("anchors missing reminder time on first idle sync and carries it forward", function()
		local T0 = os.time()
		local restore_clock = freeze_clock_at(T0)
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 0, stdout = "", stderr = "" },
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		assert.equals(T0, runtime.state.missingShownEpoch)
		assert.equals(T0, runtime.state.lastSyncEpoch)

		restore_clock()
		restore_clock = freeze_clock_at(T0 + 15)
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(T0, runtime.state.missingShownEpoch)
		assert.equals(T0 + 15, runtime.state.lastSyncEpoch)

		restore_clock()
		restore_clock = freeze_clock_at(T0 + 615)
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(T0, runtime.state.missingShownEpoch)
		assert.equals(T0 + 615, runtime.state.lastSyncEpoch)

		restore_clock()
		restore_clock = freeze_clock_at(today_at(9, 50))
		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — DEEP WORK",
			stderr = "",
		}
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.is_nil(runtime.state.missingShownEpoch)

		restore_clock()
		local T1 = T0 + 800
		restore_clock = freeze_clock_at(T1)
		env.task_completion = { exit_code = 0, stdout = "", stderr = "" }
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(T1, runtime.state.missingShownEpoch)

		restore_clock()
		restore_clock = freeze_clock_at(T1 + 10)
		env.task_completion = { exit_code = 1, stdout = "", stderr = "boom" }
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.is_nil(runtime.state)

		restore_clock()
		local T2 = T1 + 20
		restore_clock = freeze_clock_at(T2)
		env.task_completion = { exit_code = 0, stdout = "", stderr = "" }
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(T2, runtime.state.missingShownEpoch)

		restore_clock()
		local now = T2 + 50
		restore_clock = freeze_clock_at(now)
		runtime.state.missingShownEpoch = now + 100
		runtime.task = nil
		runtime.syncTimer.callback()
		assert.equals(now, runtime.state.missingShownEpoch)
		restore_clock()
	end)

	it("re-anchors the missing reminder on wake and unlock", function()
		local fixed = today_at(9, 50)
		local restore_clock = freeze_clock_at(fixed)
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		env.task_completion = { exit_code = 0, stdout = "", stderr = "" }
		for _, eventType in ipairs({
			_G.hs.caffeinate.watcher.systemDidWake,
			_G.hs.caffeinate.watcher.screensDidWake,
			_G.hs.caffeinate.watcher.screensDidUnlock,
		}) do
			runtime.state = {
				rawOutput = "No current Pomodoro",
				status = "missing",
				lastSyncEpoch = fixed - 300,
				missingShownEpoch = fixed - 300,
			}
			runtime.task = nil
			runtime.wakeWatcher.callback(eventType)
			assert.equals(fixed, runtime.state.missingShownEpoch)
			local first_call = #env.menu_title_calls + 1
			runtime.tickTimer.callback()
			runtime.tickTimer.callback()
			for index = first_call, first_call + 1 do
				local title = env.menu_title_calls[index].title
				assert.equals("\194\160NO POMODORO\194\160", title_text(title))
				local spans = assert(title_spans(title))
				assert.equals(1, #spans)
				assert.equals("\194\160NO POMODORO\194\160", spans[1].text)
				assert.is_nil(spans[1].attributes.backgroundColor)
			end
		end

		local session_state = {
			rawOutput = "[<13m] 0950-1015 — DEEP WORK",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "10:15",
			endHour = 10,
			endMinute = 15,
			endEpoch = fixed + 60,
			lastSyncEpoch = fixed,
		}
		runtime.state = session_state
		runtime.task = nil
		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — DEEP WORK",
			stderr = "",
		}
		runtime.wakeWatcher.callback(_G.hs.caffeinate.watcher.systemDidWake)
		assert.is_nil(session_state.missingShownEpoch)
		assert.is_nil(runtime.state.missingShownEpoch)
		restore_clock()
	end)

	it("flashes the missing reminder inside the window with constant padded width", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local function is_pill(span)
			return span.attributes.color.hex == "#062E14"
				and span.attributes.backgroundColor
				and span.attributes.backgroundColor.hex == "#30d158"
		end
		local function is_steady(span)
			return span.attributes.color.hex == "#30d158" and span.attributes.backgroundColor == nil
		end

		local cases = {
			{ shown = 60, waited = "1m" },
			{ shown = 69, waited = "1m" },
			{ shown = 130, waited = "1m" },
			{ shown = 139, waited = "1m" },
			{ shown = 260, waited = "2m" },
			{ shown = 450, waited = "3m" },
			{ shown = 760, waited = "5m" },
		}
		for _, case in ipairs(cases) do
			runtime.state = {
				rawOutput = "No current Pomodoro",
				status = "missing",
				lastSyncEpoch = fixed,
				missingShownEpoch = fixed - case.shown,
			}
			local padded = "\194\160NO POMODORO φ " .. case.waited .. "\194\160"
			local first_call = #env.menu_title_calls + 1
			runtime.tickTimer.callback()
			runtime.tickTimer.callback()
			runtime.tickTimer.callback()
			runtime.tickTimer.callback()

			local frames = {}
			for index = first_call, first_call + 3 do
				local title = env.menu_title_calls[index].title
				assert.equals(padded, title_text(title))
				local spans = assert(title_spans(title))
				assert.equals(3, #spans)
				assert.equals("\194\160NO POMODORO", spans[1].text)
				assert.equals(" φ ", spans[2].text)
				assert.equals(case.waited .. "\194\160", spans[3].text)
				table.insert(frames, spans)
			end

			for _, spans in ipairs(frames) do
				if is_pill(spans[1]) then
					assert.is_true(is_pill(spans[2]))
					assert.is_true(is_pill(spans[3]))
				else
					assert.is_true(is_steady(spans[1]))
					assert.is_true(is_steady(spans[2]))
					assert.is_true(is_steady(spans[3]))
				end
			end
			for index = 2, 4 do
				if is_pill(frames[index - 1][1]) then
					assert.is_true(is_steady(frames[index][1]))
				else
					assert.is_true(is_pill(frames[index][1]))
				end
			end

			for span_index = 1, 3 do
				local font_name = frames[1][span_index].attributes.font.name
				local font_size = frames[1][span_index].attributes.font.size
				for frame_index = 1, 4 do
					assert.equals(font_name, frames[frame_index][span_index].attributes.font.name)
					assert.equals(font_size, frames[frame_index][span_index].attributes.font.size)
				end
			end
			assert.are.same(frames[1][1].attributes.font, frames[1][3].attributes.font)
			assert.equals(".AppleSystemUIFont", frames[1][2].attributes.font.name)
			assert.not_equals(frames[1][1].attributes.font.name, frames[1][2].attributes.font.name)
		end
		restore_clock()
	end)

	it("keeps the missing reminder steady outside the window at constant padded width", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local padded = "\194\160NO POMODORO\194\160"
		local cases = {
			{ missingShownEpoch = fixed },
			{ missingShownEpoch = fixed - 59 },
			{ missingShownEpoch = fixed - 70 },
			{ missingShownEpoch = fixed - 129 },
			{ missingShownEpoch = fixed - 140 },
			{ missingShownEpoch = fixed - 200 },
			{ missingShownEpoch = fixed - 259 },
			{ missingShownEpoch = fixed - 270 },
			{ missingShownEpoch = fixed - 449 },
			{ missingShownEpoch = fixed - 460 },
			{ missingShownEpoch = fixed - 759 },
			{},
		}
		for _, case in ipairs(cases) do
			runtime.state = {
				rawOutput = "No current Pomodoro",
				status = "missing",
				lastSyncEpoch = fixed,
				missingShownEpoch = case.missingShownEpoch,
			}
			local first_call = #env.menu_title_calls + 1
			runtime.tickTimer.callback()
			runtime.tickTimer.callback()
			local first_title = env.menu_title_calls[first_call].title
			local second_title = env.menu_title_calls[first_call + 1].title
			assert.equals(title_text(first_title), title_text(second_title))
			assert.equals(padded, title_text(first_title))
			for _, title in ipairs({ first_title, second_title }) do
				local spans = assert(title_spans(title))
				assert.equals(1, #spans)
				assert.equals(padded, spans[1].text)
				assert.is_nil(spans[1].attributes.backgroundColor)
			end
		end
		restore_clock()
	end)

	it("gains and loses the φ suffix exactly at step boundaries", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local shown_cases = {
			{ shown = 59, expected = "\194\160NO POMODORO\194\160" },
			{ shown = 60, expected = "\194\160NO POMODORO φ 1m\194\160" },
			{ shown = 69, expected = "\194\160NO POMODORO φ 1m\194\160" },
			{ shown = 70, expected = "\194\160NO POMODORO\194\160" },
			{ shown = 129, expected = "\194\160NO POMODORO\194\160" },
			{ shown = 130, expected = "\194\160NO POMODORO φ 1m\194\160" },
			{ shown = 139, expected = "\194\160NO POMODORO φ 1m\194\160" },
			{ shown = 140, expected = "\194\160NO POMODORO\194\160" },
		}
		for _, case in ipairs(shown_cases) do
			runtime.state = {
				rawOutput = "No current Pomodoro",
				status = "missing",
				lastSyncEpoch = fixed,
				missingShownEpoch = fixed - case.shown,
			}
			runtime.tickTimer.callback()
			assert.equals(case.expected, title_text(env.menu_title_calls[#env.menu_title_calls].title))
		end
		restore_clock()
	end)

	it("previews the next Fibonacci reminder in the missing-state dropdown", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local function dropdown_titles()
			return menu_items(runtime.menu)
		end

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
			missingShownEpoch = fixed - 30,
		}
		local items = dropdown_titles()
		assert.equals("No current Pomodoro", items[1].title)
		assert.equals("Next reminder at " .. os.date("%H:%M", fixed - 30 + 60) .. " · φ 1m", items[2].title)
		assert.is_true(items[2].disabled)
		assert.is_not_nil(menu_refresh_fn(runtime.menu))

		runtime.state.missingShownEpoch = fixed - 65
		items = dropdown_titles()
		assert.equals("Next reminder at " .. os.date("%H:%M", fixed - 65 + 130) .. " · φ 1m", items[2].title)

		runtime.state.missingShownEpoch = fixed - 250
		items = dropdown_titles()
		assert.equals("Next reminder at " .. os.date("%H:%M", fixed - 250 + 260) .. " · φ 2m", items[2].title)

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
		}
		items = dropdown_titles()
		assert.equals("No current Pomodoro", items[1].title)
		assert.is_nil(items[2].title:find("Next reminder", 1, true))
		assert.is_not_nil(menu_refresh_fn(runtime.menu))
		restore_clock()
	end)

	it("supports manual refresh from the menu", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		local tasks_before = #env.tasks
		local refresh = menu_refresh_fn(runtime.menu)
		assert.is_not_nil(refresh)
		refresh()
		restore_clock()
		assert.equals(tasks_before + 1, #env.tasks)
	end)

	it("rejects stale task callbacks", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		local runtime = _G.BobPomodoroCountdown
		local first_task = env.tasks[1]
		assert.is_not_nil(first_task)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.syncTimer.callback()
		assert.equals("FOCUS TIME", runtime.state.fullTheme)

		first_task.callback(0, "[<13m] 0950-1015 — DEEP WORK", "")
		restore_clock()
		assert.equals("FOCUS TIME", runtime.state.fullTheme)
	end)
end)

describe("Hammerspoon init Pomodoro countdown colors", function()
	after_each(function()
		if active_env then
			active_env.restore()
			active_env = nil
		end
	end)

	local LABEL_COLOR = { list = "System", name = "labelColor", alpha = 1 }

	local function running_state(fixed, remaining_seconds, minutes)
		return {
			rawOutput = "[<13m] 0950-1015 — DEEP WORK",
			status = "active",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "10:15",
			startHour = 9,
			startMinute = 50,
			endHour = 10,
			endMinute = 15,
			durationMinutes = minutes,
			duration = minutes and (minutes .. "m") or nil,
			endEpoch = fixed + remaining_seconds,
			lastSyncEpoch = fixed,
		}
	end

	local function last_spans(env)
		local title = env.menu_title_calls[#env.menu_title_calls].title
		return title_text(title), assert(title_spans(title))
	end

	local ALERT_COLOR = "#E3413B"
	local MISSING_COLOR = "#30d158"
	local BADGE_TEXT_COLOR = "#FFFFFF"
	local MISSING_BADGE_TEXT_COLOR = "#062E14"

	it("paints the running countdown in the system foreground with bold mono digits", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		env.interface_style = "Dark"

		local runtime = _G.BobPomodoroCountdown
		runtime.state = running_state(fixed, 3000, 50)
		runtime.tickTimer.callback()
		restore_clock()

		local text, spans = last_spans(env)
		assert.equals("DEEP WORK (50m) · 🍅 50:00", text)
		assert.equals(7, #spans)
		assert.equals("50:00", spans[7].text)
		assert.are.same(LABEL_COLOR, spans[7].attributes.color)
		assert.equals("Menlo-Bold", spans[7].attributes.font.name)
		assert.equals(".AppleSystemUIFont", spans[3].attributes.font.name)

		assert.are.same(LABEL_COLOR, spans[1].attributes.color)
		assert.are.same(LABEL_COLOR, spans[3].attributes.color)
		assert.are.same(LABEL_COLOR, spans[5].attributes.color)
		for _, span in ipairs(spans) do
			assert.is_nil(span.attributes.backgroundColor)
		end
		assert.equals(0, env.host_calls)
	end)

	it("ignores the system appearance, a missing host module, and host errors", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = running_state(fixed, 3000, 50)
		local hs_host = _G.hs.host

		local snapshots = {}
		local function snapshot()
			local text, spans = last_spans(env)
			local colors = {}
			local fonts = {}
			local texts = {}
			for index, span in ipairs(spans) do
				texts[index] = span.text
				colors[index] = span.attributes.color
				fonts[index] = span.attributes.font
			end
			return { text = text, count = #spans, texts = texts, colors = colors, fonts = fonts }
		end

		env.interface_style = "Dark"
		runtime.tickTimer.callback()
		table.insert(snapshots, snapshot())

		env.interface_style = nil
		runtime.tickTimer.callback()
		table.insert(snapshots, snapshot())

		env.interface_style = "Light"
		runtime.tickTimer.callback()
		table.insert(snapshots, snapshot())

		env.interface_style = "Solarized"
		runtime.tickTimer.callback()
		table.insert(snapshots, snapshot())

		_G.hs.host = nil
		runtime.tickTimer.callback()
		table.insert(snapshots, snapshot())

		_G.hs.host = hs_host
		env.host_error = "boom"
		runtime.tickTimer.callback()
		restore_clock()
		table.insert(snapshots, snapshot())

		for index = 2, #snapshots do
			assert.equals(snapshots[1].text, snapshots[index].text)
			assert.equals(snapshots[1].count, snapshots[index].count)
			assert.are.same(snapshots[1].texts, snapshots[index].texts)
			assert.are.same(snapshots[1].colors, snapshots[index].colors)
			assert.are.same(snapshots[1].fonts, snapshots[index].fonts)
		end
		assert.equals("DEEP WORK (50m) · 🍅 50:00", snapshots[1].text)
		assert.are.same(LABEL_COLOR, snapshots[1].colors[#snapshots[1].colors])
		assert.equals("Menlo-Bold", snapshots[1].fonts[#snapshots[1].fonts].name)
		assert.equals(0, env.host_calls)
	end)

	it("paints unknown durations in the system foreground", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)
		env.interface_style = "Dark"

		local runtime = _G.BobPomodoroCountdown
		runtime.state = running_state(fixed, 60, nil)
		runtime.state.duration = nil
		runtime.state.durationMinutes = nil
		runtime.tickTimer.callback()
		restore_clock()

		local text, spans = last_spans(env)
		assert.equals("DEEP WORK → 10:15 · 🍅 01:00", text)
		assert.are.same(LABEL_COLOR, spans[#spans].attributes.color)
		assert.equals("Menlo-Bold", spans[#spans].attributes.font.name)
		assert.equals(0, env.host_calls)
	end)

	it("paints overdue countdowns and badges in alert red", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = running_state(fixed, -30, 15)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.state.endEpoch = fixed - 30
		runtime.tickTimer.callback()
		local _, overdue_spans = last_spans(env)
		assert.equals("\194\160+00:30\194\160", overdue_spans[#overdue_spans].text)
		assert.are.same({ hex = ALERT_COLOR, alpha = 1 }, overdue_spans[#overdue_spans].attributes.color)
		assert.equals("Menlo-Bold", overdue_spans[#overdue_spans].attributes.font.name)

		runtime.state = {
			rawOutput = "[OVERDUE by 15m] 0900-0915 — DEEP WORK",
			status = "overdue",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "09:15",
			endHour = 9,
			endMinute = 15,
			durationMinutes = 15,
			duration = "15m",
			endEpoch = fixed - 901,
			lastSyncEpoch = fixed,
		}
		runtime.tickTimer.callback()
		local _, steady_spans = last_spans(env)
		runtime.tickTimer.callback()
		restore_clock()
		local _, flash_spans = last_spans(env)

		local steady, flash = steady_spans[#steady_spans], flash_spans[#flash_spans]
		if steady.attributes.backgroundColor ~= nil then
			steady, flash = flash, steady
		end
		assert.is_nil(steady.attributes.backgroundColor)
		assert.are.same({ hex = ALERT_COLOR, alpha = 1 }, steady.attributes.color)
		assert.are.same({ hex = BADGE_TEXT_COLOR, alpha = 1 }, flash.attributes.color)
		assert.are.same({ hex = ALERT_COLOR, alpha = 1 }, flash.attributes.backgroundColor)
	end)

	it("paints the missing state in green", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
			missingShownEpoch = fixed - 120,
		}
		runtime.tickTimer.callback()
		restore_clock()

		local text, spans = last_spans(env)
		assert.equals("\194\160NO POMODORO\194\160", text)
		assert.equals(1, #spans)
		local missing_span = spans[1]
		assert.equals("\194\160NO POMODORO\194\160", missing_span.text)
		assert.are.same({ hex = MISSING_COLOR, alpha = 1 }, missing_span.attributes.color)
		assert.is_nil(missing_span.attributes.backgroundColor)
		assert.is_nil(text:find("🍅", 1, true))
	end)

	it("falls back to regular mono when Menlo-Bold is unavailable", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with({ invalid_fonts = { ["Menlo-Bold"] = true } })
		assert.is_true(ok, error_message)
		assert.equals(1, env.valid_font_calls["Menlo-Bold"])
		local calls_after_load = env.valid_font_calls["Menlo-Bold"]

		local runtime = _G.BobPomodoroCountdown
		runtime.state = running_state(fixed, 3000, 50)
		runtime.tickTimer.callback()
		local running_text, running_spans = last_spans(env)
		assert.equals("DEEP WORK (50m) · 🍅 50:00", running_text)
		assert.are.same(LABEL_COLOR, running_spans[#running_spans].attributes.color)
		assert.equals("Menlo-Regular", running_spans[#running_spans].attributes.font.name)

		runtime.state = running_state(fixed, 60, nil)
		runtime.state.duration = nil
		runtime.state.durationMinutes = nil
		runtime.tickTimer.callback()
		local _, neutral_spans = last_spans(env)
		assert.are.same(LABEL_COLOR, neutral_spans[#neutral_spans].attributes.color)
		assert.equals("Menlo-Regular", neutral_spans[#neutral_spans].attributes.font.name)

		runtime.state = running_state(fixed, -30, 15)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.state.endEpoch = fixed - 30
		runtime.tickTimer.callback()
		local _, overdue_spans = last_spans(env)
		assert.equals("\194\160+00:30\194\160", overdue_spans[#overdue_spans].text)
		assert.are.same({ hex = ALERT_COLOR, alpha = 1 }, overdue_spans[#overdue_spans].attributes.color)
		assert.equals("Menlo-Regular", overdue_spans[#overdue_spans].attributes.font.name)

		runtime.state = running_state(fixed, -62, 15)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.state.endEpoch = fixed - 62
		runtime.tickTimer.callback()
		local _, first_pulse_spans = last_spans(env)
		runtime.tickTimer.callback()
		restore_clock()
		local _, second_pulse_spans = last_spans(env)
		local steady_pulse, flash_pulse = first_pulse_spans[#first_pulse_spans], second_pulse_spans[#second_pulse_spans]
		if steady_pulse.attributes.backgroundColor ~= nil then
			steady_pulse, flash_pulse = flash_pulse, steady_pulse
		end
		assert.equals("\194\160+01:02\194\160", steady_pulse.text)
		assert.equals("\194\160+01:02\194\160", flash_pulse.text)
		assert.equals("Menlo-Regular", flash_pulse.attributes.font.name)
		assert.is_nil(steady_pulse.attributes.backgroundColor)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, steady_pulse.attributes.color)
		assert.are.same({ hex = "#FFFFFF", alpha = 1 }, flash_pulse.attributes.color)
		assert.are.same({ hex = "#E3413B", alpha = 1 }, flash_pulse.attributes.backgroundColor)

		assert.equals(calls_after_load, env.valid_font_calls["Menlo-Bold"])
	end)

	it("carries durationMinutes from sync without an extra request", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		env.interface_style = "Dark"

		local runtime = _G.BobPomodoroCountdown
		assert.equals(25, runtime.state.durationMinutes)
		assert.equals("25m", runtime.state.duration)

		local tasks_before = #env.tasks
		runtime.tickTimer.callback()
		local full_text, full_spans = last_spans(env)
		assert.equals("DEEP WORK (25m) · 🍅 25:00", full_text)
		assert.are.same(LABEL_COLOR, full_spans[#full_spans].attributes.color)

		runtime.state.endEpoch = runtime.state.endEpoch - 150
		runtime.tickTimer.callback()
		restore_clock()
		assert.equals(tasks_before, #env.tasks)
		local boundary_text, boundary_spans = last_spans(env)
		assert.equals("DEEP WORK (25m) · 🍅 22:30", boundary_text)
		assert.are.same(LABEL_COLOR, boundary_spans[#boundary_spans].attributes.color)
	end)

	it("keeps the countdown color on retime and rename", function()
		local restore_clock = freeze_clock_at(today_at(10, 10))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — DEEP WORK",
				stderr = "",
			},
		})
		assert.is_true(ok, error_message)
		env.interface_style = "Dark"

		local runtime = _G.BobPomodoroCountdown
		runtime.tickTimer.callback()
		local _, first_spans = last_spans(env)
		assert.equals(25, runtime.state.durationMinutes)
		assert.are.same(LABEL_COLOR, first_spans[#first_spans].attributes.color)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — FOCUS TIME",
			stderr = "",
		}
		runtime.syncTimer.callback()
		assert.equals(20, runtime.state.durationMinutes)
		assert.equals("20m", runtime.state.duration)
		local retime_text, retime_spans = last_spans(env)
		assert.is_true(retime_text:find("FOCUS TIME (20m) · 🍅 10:00", 1, true) ~= nil)
		assert.are.same(LABEL_COLOR, retime_spans[#retime_spans].attributes.color)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<5m] 1000-1020 — DEEP REST",
			stderr = "",
		}
		runtime.syncTimer.callback()
		restore_clock()
		local rename_text, rename_spans = last_spans(env)
		assert.is_true(rename_text:find("DEEP REST (20m) · 🍅 10:00", 1, true) ~= nil)
		assert.are.same(retime_spans[#retime_spans].attributes.color, rename_spans[#rename_spans].attributes.color)
	end)

	it("audits every painted color against the fixed set", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		local vetted = {}
		vetted[ALERT_COLOR] = true
		vetted[MISSING_COLOR] = true
		vetted[BADGE_TEXT_COLOR] = true
		vetted[MISSING_BADGE_TEXT_COLOR] = true

		local function audit_current_title()
			local title = env.menu_title_calls[#env.menu_title_calls].title
			local spans = assert(title_spans(title))
			for _, span in ipairs(spans) do
				local attributes = assert(span.attributes)
				local color = attributes.color
				if color.hex then
					assert.equals(1, color.alpha)
					assert.is_true(vetted[color.hex] == true, "unvetted foreground " .. color.hex)
					if color.hex == BADGE_TEXT_COLOR then
						assert.are.same(
							{ hex = ALERT_COLOR, alpha = 1 },
							attributes.backgroundColor,
							"badge text outside alert background"
						)
					elseif color.hex == MISSING_BADGE_TEXT_COLOR then
						assert.are.same(
							{ hex = MISSING_COLOR, alpha = 1 },
							attributes.backgroundColor,
							"missing badge text outside missing background"
						)
					end
				else
					assert.are.same(LABEL_COLOR, color)
				end
				local background = attributes.backgroundColor
				if background ~= nil then
					assert.is_true(
						(background.hex == ALERT_COLOR or background.hex == MISSING_COLOR) and background.alpha == 1,
						"unexpected background " .. tostring(background.hex)
					)
				end
			end
		end

		for _, remaining in ipairs({ 3000, 1500, 300, 0 }) do
			runtime.state = running_state(fixed, remaining, 50)
			runtime.tickTimer.callback()
			audit_current_title()
		end

		runtime.state = running_state(fixed, 60, nil)
		runtime.state.duration = nil
		runtime.state.durationMinutes = nil
		runtime.tickTimer.callback()
		audit_current_title()

		runtime.state = running_state(fixed, -1, 15)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.state.endEpoch = fixed - 1
		runtime.tickTimer.callback()
		audit_current_title()

		runtime.state = running_state(fixed, -62, 15)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.state.endEpoch = fixed - 62
		runtime.tickTimer.callback()
		audit_current_title()
		runtime.tickTimer.callback()
		audit_current_title()

		runtime.state = {
			rawOutput = "[OVERDUE by 15m] 0900-0915 — DEEP WORK",
			status = "overdue",
			taskText = "— DEEP WORK",
			fullTheme = "DEEP WORK",
			displayTheme = "DEEP WORK",
			stopTime = "09:15",
			endHour = 9,
			endMinute = 15,
			durationMinutes = 15,
			duration = "15m",
			endEpoch = fixed - 901,
			lastSyncEpoch = fixed,
		}
		runtime.tickTimer.callback()
		audit_current_title()
		runtime.tickTimer.callback()
		audit_current_title()

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
			missingShownEpoch = fixed - 120,
		}
		runtime.tickTimer.callback()
		audit_current_title()

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
			missingShownEpoch = fixed - 60,
		}
		runtime.tickTimer.callback()
		audit_current_title()
		runtime.tickTimer.callback()
		restore_clock()
		audit_current_title()

		assert.equals(0, env.host_calls)
	end)

	it("leaves complete plain titles with the relocated tomato when styling fails", function()
		local restore_clock, fixed = freeze_clock()
		local ok, error_message, env = load_init_with()
		assert.is_true(ok, error_message)

		local runtime = _G.BobPomodoroCountdown
		env.fail_styling = true

		runtime.state = running_state(fixed, 60, 25)
		runtime.tickTimer.callback()
		local running_title = env.menu_title_calls[#env.menu_title_calls].title
		assert.equals("string", type(running_title))
		assert.equals("DEEP WORK (25m) · 🍅 01:00", running_title)

		runtime.state = running_state(fixed, -1, 25)
		runtime.state.status = "overdue"
		runtime.state.zeroSyncRequested = true
		runtime.tickTimer.callback()
		local overdue_title = env.menu_title_calls[#env.menu_title_calls].title
		assert.equals("string", type(overdue_title))
		assert.equals("DEEP WORK (25m) → 10:15 · 🍅 +00:01", overdue_title)

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
		}
		runtime.tickTimer.callback()
		local missing_title = env.menu_title_calls[#env.menu_title_calls].title
		assert.equals("string", type(missing_title))
		assert.equals("NO POMODORO", missing_title)

		runtime.state = {
			rawOutput = "No current Pomodoro",
			status = "missing",
			lastSyncEpoch = fixed,
			missingShownEpoch = fixed - 60,
		}
		runtime.tickTimer.callback()
		restore_clock()
		local flashing_missing_title = env.menu_title_calls[#env.menu_title_calls].title
		assert.equals("string", type(flashing_missing_title))
		assert.equals("NO POMODORO φ 1m", flashing_missing_title)
	end)

	it("fetches bob themes with a direct task after a successful pomodoro read", function()
		local ok, error_message, env = load_init_with({
			task_completion = { exit_code = 0, stdout = "[WORKED 25m]", stderr = "" },
			theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" },
		})
		assert.is_true(ok, error_message)
		local command = task_command_text(env.tasks[1])
		assert.is_true(command:find("--show-stale", 1, true) ~= nil)
		assert.is_true(command:find("--worked", 1, true) ~= nil)
		assert.equals("themes list -a -f json", task_command_text(env.theme_tasks[1]))
		assert.is_true(env.theme_tasks[1].command:match("/.cargo/bin/bob$") ~= nil)
		assert.same(env.tasks[1].env, env.theme_tasks[1].env)
		assert.is_nil(env.theme_tasks[1].env.DATE)
	end)

	it("prepends a hue swatch before the title and never tints the name", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — BOB",
				stderr = "",
			},
			theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" },
		})
		assert.is_true(ok, error_message)
		restore_clock()

		local runtime = _G.BobPomodoroCountdown
		assert.equals("BOB", runtime.state.fullTheme)
		assert.is_not_nil(runtime.themeCatalog)
		assert.equals("magenta", runtime.themeCatalog.bob.hue)

		local title = runtime.menu.title
		assert.equals("■ BOB (25m) · 🍅 25:00", title_text(title))
		local spans = assert(title_spans(title))
		assert.equals("■", spans[1].text)
		assert.are.same({ hex = "#e87ba4", alpha = 1 }, spans[1].attributes.color)
		assert.equals("BOB", spans[3].text)
		assert.are.same({ list = "System", name = "labelColor", alpha = 1 }, spans[3].attributes.color)
		assert.is_nil(spans[3].attributes.backgroundColor)
	end)

	it("prepends a swatch per non-exempt composite theme and skips the rest", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — BOB + DECKS",
				stderr = "",
			},
			theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" },
		})
		assert.is_true(ok, error_message)

		assert.equals(
			"■ ■ BOB + DECKS (25m) · 🍅 25:00",
			title_text(env.menu_title_calls[#env.menu_title_calls].title)
		)
		local spans = assert(title_spans(env.menu_title_calls[#env.menu_title_calls].title))
		assert.equals("■", spans[1].text)
		assert.are.same({ hex = "#e87ba4", alpha = 1 }, spans[1].attributes.color)
		assert.equals("■", spans[3].text)
		assert.are.same({ hex = "#2a78d6", alpha = 1 }, spans[3].attributes.color)

		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — GTD",
			stderr = "",
		}
		env.theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" }
		_G.BobPomodoroCountdown.syncTimer.callback()
		assert.equals("GTD (25m) · 🍅 25:00", title_text(_G.BobPomodoroCountdown.menu.title))

		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — DEEP WORK",
			stderr = "",
		}
		env.theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" }
		_G.BobPomodoroCountdown.syncTimer.callback()
		restore_clock()
		assert.equals("DEEP WORK (25m) · 🍅 25:00", title_text(_G.BobPomodoroCountdown.menu.title))
	end)

	it("uses the dark hex when the menu bar appearance is dark", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — JOB",
				stderr = "",
			},
			theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" },
		})
		assert.is_true(ok, error_message)
		env.interface_style = "Dark"
		_G.BobPomodoroCountdown.tickTimer.callback()
		restore_clock()
		local spans = assert(title_spans(_G.BobPomodoroCountdown.menu.title))
		assert.equals("■", spans[1].text)
		assert.are.same({ hex = "#199e70", alpha = 1 }, spans[1].attributes.color)
		assert.equals("JOB", spans[3].text)
		assert.are.same({ list = "System", name = "labelColor", alpha = 1 }, spans[3].attributes.color)
	end)

	it("drops swatches when the themes payload is missing or unparsable", function()
		local restore_clock = freeze_clock_at(today_at(9, 50))
		local ok, error_message, env = load_init_with({
			task_completion = {
				exit_code = 0,
				stdout = "[<13m] 0950-1015 — BOB",
				stderr = "",
			},
			theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" },
		})
		assert.is_true(ok, error_message)
		assert.equals("■ BOB (25m) · 🍅 25:00", title_text(_G.BobPomodoroCountdown.menu.title))

		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — BOB",
			stderr = "",
		}
		env.theme_completion = { exit_code = 0, stdout = "not json", stderr = "" }
		_G.BobPomodoroCountdown.syncTimer.callback()
		assert.equals("BOB (25m) · 🍅 25:00", title_text(_G.BobPomodoroCountdown.menu.title))
		assert.is_nil(_G.BobPomodoroCountdown.themeCatalog)

		env.json_decode_error = "boom"
		env.task_completion = {
			exit_code = 0,
			stdout = "[<13m] 0950-1015 — BOB",
			stderr = "",
		}
		env.theme_completion = { exit_code = 0, stdout = BOB_THEME_LIST_JSON, stderr = "" }
		_G.BobPomodoroCountdown.syncTimer.callback()
		restore_clock()
		assert.equals("BOB (25m) · 🍅 25:00", title_text(_G.BobPomodoroCountdown.menu.title))
		assert.is_nil(_G.BobPomodoroCountdown.themeCatalog)
	end)
end)
