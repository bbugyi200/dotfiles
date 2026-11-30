local M = {}

M.OVERDUE_WARNING_AFTER_SECONDS = 10 * 60
M.OVERDUE_PULSE_LAST_SECOND = 10
M.MISSING_REMINDER_WAIT_UNIT_SECONDS = 60
M.MISSING_REMINDER_FOR_SECONDS = 10
M.PHI = "φ"
M.MAX_THEME_CODEPOINTS = 24
M.UNTITLED_THEME = "UNTITLED"
M.NO_POMODORO_TITLE = "NO POMODORO"
M.ICON = "🍅"
M.ENDED_MARK = "⇥"

local EM_DASH = "—"
local ELLIPSIS = "…"
local ARROW = " → "
local SEPARATOR = " · "
local GAP = " "

M.ALERT_COLOR = "#E3413B"
M.MISSING_COLOR = "#30d158"
M.BADGE_TEXT_COLOR = "#FFFFFF"
M.MISSING_BADGE_TEXT_COLOR = "#062E14"
M.SWATCH = "■"

-- Light/dark hex for the eight Hue slots in docs/pomodoro-homes.md (R8).
M.HUE_HEX = {
	blue = { light = "#2a78d6", dark = "#3987e5" },
	orange = { light = "#eb6834", dark = "#d95926" },
	aqua = { light = "#1baf7a", dark = "#199e70" },
	yellow = { light = "#eda100", dark = "#c98500" },
	magenta = { light = "#e87ba4", dark = "#d55181" },
	green = { light = "#008300", dark = "#008300" },
	violet = { light = "#6250d6", dark = "#9085e9" },
	red = { light = "#e34948", dark = "#e66767" },
}

local function is_finite_number(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function trim(text)
	local result = tostring(text or "")
	result = result:gsub("^%s+", "")
	result = result:gsub("%s+$", "")
	return result
end

local function codepoint_length(text)
	local count = 0
	local value = tostring(text or "")
	for index = 1, #value do
		local byte = value:byte(index)
		if byte < 128 or byte >= 192 then
			count = count + 1
		end
	end
	return count
end

local function truncate_to_codepoints(text, max_codepoints)
	local value = tostring(text or "")
	if codepoint_length(value) <= max_codepoints then
		return value
	end

	local count = 0
	local index = 1
	local total = #value
	local cut = total
	while index <= total do
		count = count + 1
		local byte = value:byte(index)
		local char_len = 1
		if byte >= 240 then
			char_len = 4
		elseif byte >= 224 then
			char_len = 3
		elseif byte >= 192 then
			char_len = 2
		end
		if count == max_codepoints then
			cut = index + char_len - 1
			break
		end
		index = index + char_len
	end
	return value:sub(1, cut)
end

local function format_seconds(seconds)
	local sign = ""
	if seconds < 0 then
		sign = "+"
		seconds = -seconds
	end

	seconds = math.floor(seconds)
	return string.format("%s%02d:%02d", sign, math.floor(seconds / 60), seconds % 60)
end

function M.normalize_theme(task_text)
	local label = tostring(task_text or "")
	label = label:gsub("%s+", " ")
	label = trim(label)

	if label:sub(1, #EM_DASH) == EM_DASH then
		label = trim(label:sub(#EM_DASH + 1))
	end

	if label == "" then
		return M.UNTITLED_THEME
	end
	return label
end

function M.shorten_theme(theme)
	local value = tostring(theme or "")
	if trim(value) == "" then
		return M.UNTITLED_THEME
	end
	if codepoint_length(value) <= M.MAX_THEME_CODEPOINTS then
		return value
	end

	local prefix = truncate_to_codepoints(value, M.MAX_THEME_CODEPOINTS - 1)
	prefix = prefix:gsub("%s+$", "")
	return prefix .. ELLIPSIS
end

function M.normalize_theme_key(component)
	local label = trim(tostring(component or ""))
	label = label:gsub("%s+", " ")
	return label:lower()
end

function M.split_theme_components(name)
	local label = M.normalize_theme(name)
	if label == "" or label == M.UNTITLED_THEME then
		return {}
	end

	local components = {}
	for part in (label .. "+"):gmatch("([^%+]*)%+") do
		local component = trim(part)
		if component ~= "" then
			table.insert(components, component)
		end
	end
	return components
end

function M.hue_hex(hue, appearance)
	if type(hue) ~= "string" or hue == "" then
		return nil
	end
	local slot = M.HUE_HEX[hue:lower()]
	if type(slot) ~= "table" then
		return nil
	end
	if appearance == "dark" then
		return slot.dark
	end
	return slot.light
end

local function theme_entry_is_swatchable(theme)
	if type(theme) ~= "table" then
		return false
	end
	if theme.exempt == true or theme.hue_source == "exempt" then
		return false
	end
	return type(theme.hue) == "string" and theme.hue ~= ""
end

function M.swatch_hues(name, catalog)
	if type(catalog) ~= "table" then
		return {}
	end

	local hues = {}
	for _, component in ipairs(M.split_theme_components(name)) do
		local theme = catalog[M.normalize_theme_key(component)]
		if theme_entry_is_swatchable(theme) then
			table.insert(hues, theme.hue:lower())
		end
	end
	return hues
end

function M.parse_theme_catalog(decoded)
	if type(decoded) ~= "table" or type(decoded.themes) ~= "table" then
		return nil
	end

	local catalog = {}
	for _, theme in ipairs(decoded.themes) do
		if type(theme) == "table" and type(theme.key) == "string" and theme.key ~= "" then
			catalog[theme.key] = {
				hue = theme.hue,
				hue_source = theme.hue_source,
				exempt = theme.exempt == true,
			}
		end
	end
	return catalog
end

function M.format_stop_time(end_hour, end_minute)
	return string.format("%02d:%02d", end_hour, end_minute)
end

function M.duration_minutes(start_hour, start_minute, end_hour, end_minute)
	if type(start_hour) ~= "number" or type(start_minute) ~= "number" then
		return nil
	end
	if type(end_hour) ~= "number" or type(end_minute) ~= "number" then
		return nil
	end
	local start_total = start_hour * 60 + start_minute
	local end_total = end_hour * 60 + end_minute
	local diff = (end_total - start_total) % 1440
	if diff == 0 then
		return nil
	end
	return diff
end

function M.format_duration(minutes)
	if not is_finite_number(minutes) then
		return nil
	end
	local floored = math.floor(minutes)
	if floored < 1 then
		return nil
	end
	return string.format("%dm", floored)
end

function M.format_worked(minutes)
	if not is_finite_number(minutes) or minutes < 0 then
		return nil
	end
	local whole_minutes = math.floor(minutes)
	local hours = math.floor(whole_minutes / 60)
	local minute_part = whole_minutes % 60
	return string.format("%dh%dm", hours, minute_part)
end

function M.format_gap_time(minutes)
	if not is_finite_number(minutes) or minutes < 0 then
		return nil
	end
	local whole_minutes = math.floor(minutes)
	local hours = math.floor(whole_minutes / 60)
	local rest = whole_minutes % 60
	if hours > 0 then
		return string.format("%dh %02dm", hours, rest)
	end
	return string.format("%dm", rest)
end

function M.format_gap_time_line(minutes, coverage)
	local display = M.format_gap_time(minutes)
	if display == nil then
		return nil
	end
	if type(coverage) ~= "string" then
		return nil
	end
	local percent = trim(coverage)
	if percent == "" then
		return nil
	end
	return "Gap time today " .. display .. " · " .. percent .. " tracked"
end

function M.idle_title(context)
	local worked_minutes = type(context) == "table" and context.workedMinutes or nil
	return M.format_worked(worked_minutes) or M.NO_POMODORO_TITLE
end

function M.missing_reminder_step(shown_seconds)
	if not is_finite_number(shown_seconds) or shown_seconds < 0 then
		return nil
	end
	local previous, wait_minutes, wait_start = 0, 1, 0
	while true do
		local start_seconds = wait_start + wait_minutes * M.MISSING_REMINDER_WAIT_UNIT_SECONDS
		local end_seconds = start_seconds + M.MISSING_REMINDER_FOR_SECONDS
		if shown_seconds < end_seconds then
			return {
				active = shown_seconds >= start_seconds,
				waitMinutes = wait_minutes,
				startSeconds = start_seconds,
				endSeconds = end_seconds,
			}
		end
		wait_start = end_seconds
		previous, wait_minutes = wait_minutes, previous + wait_minutes
	end
end

function M.missing_reminder_active(shown_seconds)
	local step = M.missing_reminder_step(shown_seconds)
	return step ~= nil and step.active
end

function M.next_missing_reminder(shown_seconds)
	local step = M.missing_reminder_step(shown_seconds)
	if step == nil then
		return nil
	end
	if step.active then
		return M.missing_reminder_step(step.endSeconds)
	end
	return step
end

function M.overdue_pulse_active(remaining_seconds)
	if not is_finite_number(remaining_seconds) then
		return false
	end
	if remaining_seconds >= 0 or remaining_seconds <= -M.OVERDUE_WARNING_AFTER_SECONDS then
		return false
	end
	return math.floor(-remaining_seconds) % 60 <= M.OVERDUE_PULSE_LAST_SECOND
end

function M.presentation(remaining_seconds, flash_on, context)
	if remaining_seconds == nil then
		local shown_seconds = nil
		local worked_minutes = nil
		local last_stop = nil
		if type(context) == "table" then
			shown_seconds = context.missingShownSeconds
			if is_finite_number(context.workedMinutes) and context.workedMinutes >= 0 then
				worked_minutes = math.floor(context.workedMinutes)
			end
			if type(context.lastStop) == "string" and context.lastStop:match("^%d%d:%d%d$") then
				last_stop = context.lastStop
			end
		end
		local idle_title = M.idle_title(context)
		local step = M.missing_reminder_step(shown_seconds)
		if step ~= nil and step.active then
			local waited = M.format_duration(step.waitMinutes)
			local segments = {}
			if last_stop ~= nil then
				table.insert(segments, { text = M.ENDED_MARK .. " ", role = "arrow" })
				table.insert(segments, { text = last_stop, role = "stop" })
				table.insert(segments, { text = SEPARATOR, role = "separator" })
			end
			table.insert(segments, { text = idle_title, role = "missing" })
			table.insert(segments, { text = " " .. M.PHI .. " ", role = "phi" })
			table.insert(segments, { text = waited, role = "waited" })
			local parts = {}
			for _, segment in ipairs(segments) do
				table.insert(parts, segment.text)
			end
			return {
				title = table.concat(parts),
				appearance = flash_on and "missing_flash" or "missing",
				status = idle_title,
				duration = nil,
				waitedMinutes = step.waitMinutes,
				workedMinutes = worked_minutes,
				lastStop = last_stop,
				segments = segments,
			}
		end
		local steady_segments = {}
		if last_stop ~= nil then
			table.insert(steady_segments, { text = M.ENDED_MARK .. " ", role = "arrow" })
			table.insert(steady_segments, { text = last_stop, role = "stop" })
			table.insert(steady_segments, { text = SEPARATOR, role = "separator" })
		end
		table.insert(steady_segments, { text = idle_title, role = "missing" })
		local steady_parts = {}
		for _, segment in ipairs(steady_segments) do
			table.insert(steady_parts, segment.text)
		end
		return {
			title = table.concat(steady_parts),
			appearance = "missing",
			status = idle_title,
			duration = nil,
			waitedMinutes = nil,
			workedMinutes = worked_minutes,
			lastStop = last_stop,
			segments = steady_segments,
		}
	end

	local full_theme = M.UNTITLED_THEME
	local stop = "00:00"
	if type(context) == "table" then
		local raw_theme = context.theme or context.fullTheme
		if raw_theme ~= nil and tostring(raw_theme) ~= "" then
			full_theme = M.normalize_theme(raw_theme)
		end
		if context.stop ~= nil and tostring(context.stop) ~= "" then
			stop = tostring(context.stop)
		elseif context.stopTime ~= nil and tostring(context.stopTime) ~= "" then
			stop = tostring(context.stopTime)
		elseif context.endHour ~= nil and context.endMinute ~= nil then
			stop = M.format_stop_time(context.endHour, context.endMinute)
		end
	end

	local display_theme = M.shorten_theme(full_theme)
	local swatch_hues = {}
	local menu_bar_appearance = "light"
	if type(context) == "table" then
		if context.menuBarAppearance == "dark" then
			menu_bar_appearance = "dark"
		end
		if type(context.swatchHues) == "table" then
			swatch_hues = context.swatchHues
		elseif type(context.themeCatalog) == "table" then
			swatch_hues = M.swatch_hues(full_theme, context.themeCatalog)
		end
	end

	local duration = nil
	local duration_minutes = nil
	if type(context) == "table" then
		if type(context.duration) == "string" and context.duration ~= "" then
			duration = context.duration
		elseif context.durationMinutes ~= nil then
			duration = M.format_duration(context.durationMinutes)
		end
		if is_finite_number(context.durationMinutes) then
			duration_minutes = context.durationMinutes
		end
	end

	local status_text
	local appearance
	if remaining_seconds <= -M.OVERDUE_WARNING_AFTER_SECONDS then
		status_text = "OVERDUE"
		appearance = flash_on and "overdue_warning_flash" or "overdue_warning"
	elseif remaining_seconds < 0 then
		status_text = format_seconds(remaining_seconds)
		appearance = (flash_on and M.overdue_pulse_active(remaining_seconds)) and "overdue_flash" or "overdue"
	else
		status_text = format_seconds(remaining_seconds)
		appearance = "normal"
	end

	local segments = {}
	for _, hue in ipairs(swatch_hues) do
		local hex = M.hue_hex(hue, menu_bar_appearance)
		if hex ~= nil then
			table.insert(segments, {
				text = M.SWATCH,
				role = "swatch",
				hue = hue,
				hex = hex,
			})
			table.insert(segments, { text = GAP, role = "gap" })
		end
	end
	table.insert(segments, { text = display_theme, role = "theme" })
	if duration ~= nil then
		table.insert(segments, { text = GAP, role = "gap" })
		table.insert(segments, { text = "(" .. duration .. ")", role = "duration" })
	end
	if remaining_seconds < 0 or duration == nil then
		table.insert(segments, { text = ARROW, role = "arrow" })
		table.insert(segments, { text = stop, role = "stop" })
	end
	table.insert(segments, { text = SEPARATOR, role = "separator" })
	table.insert(segments, { text = M.ICON, role = "icon" })
	table.insert(segments, { text = GAP, role = "gap" })
	table.insert(segments, { text = status_text, role = "status" })

	local parts = {}
	for _, segment in ipairs(segments) do
		table.insert(parts, segment.text)
	end

	return {
		title = table.concat(parts),
		appearance = appearance,
		status = status_text,
		theme = display_theme,
		fullTheme = full_theme,
		stop = stop,
		duration = duration,
		durationMinutes = duration_minutes,
		icon = M.ICON,
		segments = segments,
	}
end

return M
