-- Pure annotation marks model for the screenshot annotate flow.
-- This module intentionally has no Hammerspoon dependencies or side effects.
-- All coordinates are region-local points with the origin at the region top-left,
-- unless a function documents another space. pillPlacement is space-agnostic.
local M = {}

M.STYLE = {
	MARK_RED = "#FF3B30",
	HALO_ALPHA = 0.92,
	HALO_EXTRA = 3,
	OUTSET = 4,
	CORNER_RADIUS = 6,
	PIN_RADIUS = 14,
	BADGE_OUTER_R = 13,
	BADGE_INNER_R = 11,
	BADGE_TEXT_SIZE = 13,
	BADGE_DIAG = 0.7071067811865476,
	REDACT_FILL = "#1C1C1E",
	REDACT_LABEL_COLOR = "#8E8E93",
	REDACT_LABEL_SIZE = 11,
	REDACT_MIN_W = 72,
	REDACT_MIN_H = 20,
	DRAG_THRESHOLD = 6,
	ESC_GUARD = 2,
	LIMIT_FLASH = 1.5,
	MAX_MARKS = 99,
	MAX_REDACTIONS = 50,
	STROKE_MIN = 3,
	STROKE_MAX = 5,
	STROKE_DIV = 400,
	FRAME_OFFSET = 1,
	FRAME_WIDTH = 1,
	FRAME_ALPHA = 0.5,
	PILL_BG_ALPHA = 0.72,
	PILL_RADIUS = 8,
	PILL_PAD_X = 8,
	PILL_PAD_Y = 5,
	PILL_GAP = 8,
	PILL_EDGE = 16,
	PILL_DODGE_DIST = 40,
	PILL_DODGE_RELEASE = 80,
	PILL_FADE_ALPHA = 0.25,
	ESC_AMBER = "#FF9F0A",
	LIMIT_TEXT = "Mark limit reached",
}

M.KEYS_TEXT = "Drag: box · Click: pin · ⌥-drag: redact · ⌘Z: undo · Enter: send · Esc: cancel"

local function is_finite_number(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function clamp(value, low, high)
	if high < low then
		return low
	end
	if value < low then
		return low
	end
	if value > high then
		return high
	end
	return value
end

local function clamp_point(p, w, h)
	return {
		x = clamp(tonumber(p and p.x) or 0, 0, w),
		y = clamp(tonumber(p and p.y) or 0, 0, h),
	}
end

local function normalized_rect(x1, y1, x2, y2)
	return {
		x = math.min(x1, x2),
		y = math.min(y1, y2),
		w = math.abs(x2 - x1),
		h = math.abs(y2 - y1),
	}
end

local function is_drag(gesture)
	if gesture == nil then
		return false
	end
	local dx = math.abs(gesture.current.x - gesture.start.x)
	local dy = math.abs(gesture.current.y - gesture.start.y)
	return dx >= M.STYLE.DRAG_THRESHOLD or dy >= M.STYLE.DRAG_THRESHOLD
end

-- Box stroke width from the region size, clamped to [3, 5].
function M.strokeWidth(w, h)
	local biggest = math.max(tonumber(w) or 0, tonumber(h) or 0)
	return clamp(biggest / M.STYLE.STROKE_DIV, M.STYLE.STROKE_MIN, M.STYLE.STROKE_MAX)
end

-- Outset path for a dragged box: 4pt outside the dragged rectangle, then shrunk
-- so the halo (width + 3, centred on the path) stays inside the image.
function M.outsetPath(rect, w, h, stroke_width)
	local sw = tonumber(stroke_width) or M.strokeWidth(w, h)
	local half = (sw + M.STYLE.HALO_EXTRA) / 2
	local ox = rect.x - M.STYLE.OUTSET
	local oy = rect.y - M.STYLE.OUTSET
	local ow = rect.w + M.STYLE.OUTSET * 2
	local oh = rect.h + M.STYLE.OUTSET * 2
	local left = math.max(ox, half)
	local top = math.max(oy, half)
	local right = math.min(ox + ow, w - half)
	local bottom = math.min(oy + oh, h - half)
	return { x = left, y = top, w = right - left, h = bottom - top, r = M.STYLE.CORNER_RADIUS }
end

-- Pin ring centred on the click, radius to the stroke centre.
function M.pinRing(point)
	return { cx = point.x, cy = point.y, r = M.STYLE.PIN_RADIUS }
end

-- Centred `redacted` label for a redaction, or nil when too small for one.
function M.redactionLabel(rect)
	if rect.w >= M.STYLE.REDACT_MIN_W and rect.h >= M.STYLE.REDACT_MIN_H then
		return {
			cx = rect.x + rect.w / 2,
			cy = rect.y + rect.h / 2,
			text = "redacted",
			size = M.STYLE.REDACT_LABEL_SIZE,
			weight = "regular",
			color = M.STYLE.REDACT_LABEL_COLOR,
			alpha = 1,
		}
	end
	return nil
end

local function badge_fits(cx, cy, w, h)
	return cx - M.STYLE.BADGE_OUTER_R >= 0
		and cx + M.STYLE.BADGE_OUTER_R <= w
		and cy - M.STYLE.BADGE_OUTER_R >= 0
		and cy + M.STYLE.BADGE_OUTER_R <= h
end

local function badge_overlaps(cx, cy, placed)
	for _, other in ipairs(placed or {}) do
		local ox = tonumber(other.cx or other.x) or 0
		local oy = tonumber(other.cy or other.y) or 0
		local dx = cx - ox
		local dy = cy - oy
		if dx * dx + dy * dy < (M.STYLE.BADGE_OUTER_R * 2) * (M.STYLE.BADGE_OUTER_R * 2) then
			return true
		end
	end
	return false
end

-- Badge centre for a mark. kind is "box" (geom is the outset path) or "pin"
-- (geom is { x, y }). Tries NW, NE, SW, SE and takes the first centre that fits
-- fully inside the image without overlapping an earlier badge; otherwise the NW
-- centre clamped inside. placed is an array of earlier { cx, cy } centres.
function M.badgeCenter(kind, geom, w, h, placed)
	local off = M.STYLE.BADGE_DIAG * M.STYLE.BADGE_INNER_R
	local corners
	if kind == "pin" then
		local reach = M.STYLE.BADGE_DIAG * M.STYLE.PIN_RADIUS + off
		corners = {
			{ x = geom.x - reach, y = geom.y - reach },
			{ x = geom.x + reach, y = geom.y - reach },
			{ x = geom.x - reach, y = geom.y + reach },
			{ x = geom.x + reach, y = geom.y + reach },
		}
	else
		corners = {
			{ x = geom.x - off, y = geom.y - off },
			{ x = geom.x + geom.w + off, y = geom.y - off },
			{ x = geom.x - off, y = geom.y + geom.h + off },
			{ x = geom.x + geom.w + off, y = geom.y + geom.h + off },
		}
	end
	for _, corner in ipairs(corners) do
		if badge_fits(corner.x, corner.y, w, h) and not badge_overlaps(corner.x, corner.y, placed) then
			return { cx = corner.x, cy = corner.y }
		end
	end
	local fallback = corners[1]
	local cx = fallback.x
	local cy = fallback.y
	if w < M.STYLE.BADGE_OUTER_R * 2 then
		cx = w / 2
	else
		cx = clamp(cx, M.STYLE.BADGE_OUTER_R, w - M.STYLE.BADGE_OUTER_R)
	end
	if h < M.STYLE.BADGE_OUTER_R * 2 then
		cy = h / 2
	else
		cy = clamp(cy, M.STYLE.BADGE_OUTER_R, h - M.STYLE.BADGE_OUTER_R)
	end
	return { cx = cx, cy = cy }
end

-- New empty state for a region of w by h points.
function M.new(region)
	assert(type(region) == "table", "region must be a table")
	local w = tonumber(region.w)
	local h = tonumber(region.h)
	assert(is_finite_number(w) and is_finite_number(h), "region w/h must be numbers")
	return {
		region = { w = w, h = h },
		marks = {},
		redoStack = {},
		gesture = nil,
		escArmedAt = nil,
		limitFlashedAt = nil,
	}
end

local function region_size(state)
	return state.region.w, state.region.h
end

local function mark_counts(state)
	local marks = 0
	local redactions = 0
	for _, mark in ipairs(state.marks) do
		if mark.kind == "redact" then
			redactions = redactions + 1
		else
			marks = marks + 1
		end
	end
	return marks, redactions
end

-- { marks, redactions }: boxes plus pins count as marks.
function M.counts(state)
	local marks, redactions = mark_counts(state)
	return { marks = marks, redactions = redactions }
end

-- "2 marks · 1 redaction", with singulars, or "" when there is nothing.
function M.countsPhrase(counts)
	local marks = tonumber(counts and counts.marks) or 0
	local redactions = tonumber(counts and counts.redactions) or 0
	local parts = {}
	if marks > 0 then
		if marks == 1 then
			table.insert(parts, "1 mark")
		else
			table.insert(parts, string.format("%d marks", marks))
		end
	end
	if redactions > 0 then
		if redactions == 1 then
			table.insert(parts, "1 redaction")
		else
			table.insert(parts, string.format("%d redactions", redactions))
		end
	end
	return table.concat(parts, " · ")
end

function M.pointerDown(state, p, opts)
	local w, h = region_size(state)
	local at = clamp_point(p, w, h)
	local alt = false
	if type(opts) == "table" then
		alt = opts.alt and true or false
	end
	state.gesture = { start = at, current = { x = at.x, y = at.y }, alt = alt }
	state.escArmedAt = nil
	return true
end

function M.pointerMove(state, p)
	if state.gesture == nil then
		return false
	end
	local w, h = region_size(state)
	state.gesture.current = clamp_point(p, w, h)
	return true
end

-- Finish the live gesture. Returns "box" | "pin" | "redact" | "limit" | nil.
-- An option-drag with no area does nothing (nil): an option-click, or a drag
-- that spans less than 1 pt on either axis (a redaction must cover something).
-- now stamps the limit flash.
function M.pointerUp(state, p, now)
	if state.gesture == nil then
		return nil
	end
	local w, h = region_size(state)
	if p ~= nil then
		state.gesture.current = clamp_point(p, w, h)
	end
	local gesture = state.gesture
	state.gesture = nil
	local moment = tonumber(now) or 0
	local start = gesture.start
	local current = gesture.current
	if gesture.alt then
		if not is_drag(gesture) then
			return nil
		end
		local rect = normalized_rect(start.x, start.y, current.x, current.y)
		if rect.w < 1 or rect.h < 1 then
			return nil
		end
		local _, redactions = mark_counts(state)
		if redactions >= M.STYLE.MAX_REDACTIONS then
			state.limitFlashedAt = moment
			return "limit"
		end
		table.insert(state.marks, { kind = "redact", x = rect.x, y = rect.y, w = rect.w, h = rect.h })
		state.redoStack = {}
		state.escArmedAt = nil
		state.limitFlashedAt = nil
		return "redact"
	end
	if not is_drag(gesture) then
		local marks, _ = mark_counts(state)
		if marks >= M.STYLE.MAX_MARKS then
			state.limitFlashedAt = moment
			return "limit"
		end
		table.insert(state.marks, { kind = "pin", x = start.x, y = start.y })
		state.redoStack = {}
		state.escArmedAt = nil
		state.limitFlashedAt = nil
		return "pin"
	end
	local rect = normalized_rect(start.x, start.y, current.x, current.y)
	local marks, _ = mark_counts(state)
	if marks >= M.STYLE.MAX_MARKS then
		state.limitFlashedAt = moment
		return "limit"
	end
	table.insert(state.marks, { kind = "box", x = rect.x, y = rect.y, w = rect.w, h = rect.h })
	state.redoStack = {}
	state.escArmedAt = nil
	state.limitFlashedAt = nil
	return "box"
end

function M.cancelGesture(state)
	state.gesture = nil
	return true
end

function M.undo(state)
	if #state.marks == 0 then
		return false
	end
	table.insert(state.redoStack, table.remove(state.marks))
	state.escArmedAt = nil
	state.limitFlashedAt = nil
	return true
end

function M.redo(state)
	if #state.redoStack == 0 then
		return false
	end
	table.insert(state.marks, table.remove(state.redoStack))
	state.escArmedAt = nil
	state.limitFlashedAt = nil
	return true
end

local function push_box_halo(list, outset, halo_width)
	table.insert(list, {
		op = "rrect_stroke",
		x = outset.x,
		y = outset.y,
		w = outset.w,
		h = outset.h,
		r = M.STYLE.CORNER_RADIUS,
		width = halo_width,
		color = "#FFFFFF",
		alpha = M.STYLE.HALO_ALPHA,
	})
end

local function push_box_red(list, outset, stroke_width)
	table.insert(list, {
		op = "rrect_stroke",
		x = outset.x,
		y = outset.y,
		w = outset.w,
		h = outset.h,
		r = M.STYLE.CORNER_RADIUS,
		width = stroke_width,
		color = M.STYLE.MARK_RED,
		alpha = 1,
	})
end

local function push_pin_halo(list, x, y, halo_width)
	table.insert(list, {
		op = "circle_stroke",
		cx = x,
		cy = y,
		r = M.STYLE.PIN_RADIUS,
		width = halo_width,
		color = "#FFFFFF",
		alpha = M.STYLE.HALO_ALPHA,
	})
end

local function push_pin_red(list, x, y, stroke_width)
	table.insert(list, {
		op = "circle_stroke",
		cx = x,
		cy = y,
		r = M.STYLE.PIN_RADIUS,
		width = stroke_width,
		color = M.STYLE.MARK_RED,
		alpha = 1,
	})
end

local function push_badge(list, cx, cy, numeral)
	table.insert(list, {
		op = "circle_fill",
		cx = cx,
		cy = cy,
		r = M.STYLE.BADGE_OUTER_R,
		color = "#FFFFFF",
		alpha = 1,
	})
	table.insert(list, {
		op = "circle_fill",
		cx = cx,
		cy = cy,
		r = M.STYLE.BADGE_INNER_R,
		color = M.STYLE.MARK_RED,
		alpha = 1,
	})
	table.insert(list, {
		op = "text",
		cx = cx,
		cy = cy,
		text = tostring(numeral),
		size = M.STYLE.BADGE_TEXT_SIZE,
		weight = "bold",
		color = "#FFFFFF",
		alpha = 1,
	})
end

-- Paint-ordered primitive list: redactions (+ labels), every halo, every red
-- stroke, then badges. With preview = true the live gesture is appended using
-- the final style, except a live redaction which is translucent with a dashed
-- white outline (preview-only ops never appear in a spec).
function M.primitives(state, opts)
	local w, h = region_size(state)
	local sw = M.strokeWidth(w, h)
	local halo_width = sw + M.STYLE.HALO_EXTRA
	local want_preview = type(opts) == "table" and opts.preview and true or false
	local list = {}
	for _, mark in ipairs(state.marks) do
		if mark.kind == "redact" then
			table.insert(list, {
				op = "rect_fill",
				x = mark.x,
				y = mark.y,
				w = mark.w,
				h = mark.h,
				color = M.STYLE.REDACT_FILL,
				alpha = 1,
			})
			local label = M.redactionLabel(mark)
			if label then
				table.insert(list, {
					op = "text",
					cx = label.cx,
					cy = label.cy,
					text = label.text,
					size = label.size,
					weight = label.weight,
					color = label.color,
					alpha = label.alpha,
				})
			end
		end
	end
	for _, mark in ipairs(state.marks) do
		if mark.kind == "box" then
			push_box_halo(list, M.outsetPath(mark, w, h, sw), halo_width)
		elseif mark.kind == "pin" then
			push_pin_halo(list, mark.x, mark.y, halo_width)
		end
	end
	for _, mark in ipairs(state.marks) do
		if mark.kind == "box" then
			push_box_red(list, M.outsetPath(mark, w, h, sw), sw)
		elseif mark.kind == "pin" then
			push_pin_red(list, mark.x, mark.y, sw)
		end
	end
	local numbered = 0
	for _, mark in ipairs(state.marks) do
		if mark.kind == "box" or mark.kind == "pin" then
			numbered = numbered + 1
		end
	end
	if numbered >= 2 then
		local placed = {}
		local numeral = 0
		for _, mark in ipairs(state.marks) do
			if mark.kind == "box" or mark.kind == "pin" then
				numeral = numeral + 1
				local geom
				if mark.kind == "box" then
					geom = M.outsetPath(mark, w, h, sw)
				else
					geom = { x = mark.x, y = mark.y }
				end
				local center = M.badgeCenter(mark.kind, geom, w, h, placed)
				table.insert(placed, center)
				push_badge(list, center.cx, center.cy, numeral)
			end
		end
	end
	if want_preview and state.gesture ~= nil then
		local gesture = state.gesture
		if gesture.alt then
			if is_drag(gesture) then
				local rect = normalized_rect(gesture.start.x, gesture.start.y, gesture.current.x, gesture.current.y)
				table.insert(list, {
					op = "rect_fill",
					x = rect.x,
					y = rect.y,
					w = rect.w,
					h = rect.h,
					color = M.STYLE.REDACT_FILL,
					alpha = 0.75,
					preview = true,
				})
				table.insert(list, {
					op = "rect_stroke",
					x = rect.x,
					y = rect.y,
					w = rect.w,
					h = rect.h,
					width = 1,
					color = "#FFFFFF",
					alpha = 1,
					dashed = true,
					preview = true,
				})
			end
		elseif is_drag(gesture) then
			local rect = normalized_rect(gesture.start.x, gesture.start.y, gesture.current.x, gesture.current.y)
			local outset = M.outsetPath(rect, w, h, sw)
			push_box_halo(list, outset, halo_width)
			push_box_red(list, outset, sw)
		else
			push_pin_halo(list, gesture.start.x, gesture.start.y, halo_width)
			push_pin_red(list, gesture.start.x, gesture.start.y, sw)
		end
	end
	return list
end

-- Full spec-1 table for the renderer and shipper.
function M.spec(state)
	return {
		schema = 1,
		region = { w = state.region.w, h = state.region.h },
		counts = M.counts(state),
		primitives = M.primitives(state),
	}
end

local function format_number(value)
	if type(value) ~= "number" then
		error("spec number must be a number", 2)
	end
	if value ~= value or value == math.huge or value == -math.huge then
		error("spec number must be finite", 2)
	end
	if value == math.floor(value) and math.abs(value) < 4503599627370496 then
		return string.format("%d", value)
	end
	local text = string.format("%.2f", value)
	text = text:gsub("0+$", ""):gsub("%.$", "")
	if text == "-0" then
		text = "0"
	end
	return text
end

local function escape_json_string(value)
	local text = tostring(value)
	text = text:gsub("\\", "\\\\"):gsub('"', '\\"')
	text = text:gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
	return '"' .. text .. '"'
end

local OP_KEY_ORDER = {
	rect_fill = { "op", "x", "y", "w", "h", "color", "alpha" },
	rrect_stroke = { "op", "x", "y", "w", "h", "r", "width", "color", "alpha" },
	circle_stroke = { "op", "cx", "cy", "r", "width", "color", "alpha" },
	circle_fill = { "op", "cx", "cy", "r", "color", "alpha" },
	text = { "op", "cx", "cy", "text", "size", "weight", "color", "alpha" },
	rect_stroke = { "op", "x", "y", "w", "h", "width", "color", "alpha" },
}

local function encode_value(value)
	local kind = type(value)
	if kind == "string" then
		return escape_json_string(value)
	elseif kind == "number" then
		return format_number(value)
	elseif kind == "boolean" then
		if value then
			return "true"
		end
		return "false"
	else
		error("unsupported spec value type: " .. kind, 2)
	end
end

local function encode_primitive(prim)
	local order = OP_KEY_ORDER[prim.op]
	if order == nil then
		error("unknown spec op: " .. tostring(prim.op), 2)
	end
	local parts = {}
	for _, key in ipairs(order) do
		table.insert(parts, escape_json_string(key) .. ": " .. encode_value(prim[key]))
	end
	return "{" .. table.concat(parts, ", ") .. "}"
end

-- Deterministic spec-1 JSON: fixed key order, single spaces after : and ,,
-- integers bare and other numbers as %.2f trimmed. Uses string.format, never
-- tostring, so LuaJIT and Lua 5.4 agree. Raises on non-finite numbers.
function M.encodeSpec(spec)
	assert(type(spec) == "table", "spec must be a table")
	local parts = {}
	table.insert(parts, escape_json_string("schema") .. ": " .. encode_value(spec.schema))
	local region = assert(spec.region, "spec.region is required")
	table.insert(
		parts,
		escape_json_string("region")
			.. ": {"
			.. escape_json_string("w")
			.. ": "
			.. encode_value(region.w)
			.. ", "
			.. escape_json_string("h")
			.. ": "
			.. encode_value(region.h)
			.. "}"
	)
	local counts = assert(spec.counts, "spec.counts is required")
	table.insert(
		parts,
		escape_json_string("counts")
			.. ": {"
			.. escape_json_string("marks")
			.. ": "
			.. encode_value(counts.marks)
			.. ", "
			.. escape_json_string("redactions")
			.. ": "
			.. encode_value(counts.redactions)
			.. "}"
	)
	local encoded_prims = {}
	for _, prim in ipairs(assert(spec.primitives, "spec.primitives is required")) do
		table.insert(encoded_prims, encode_primitive(prim))
	end
	table.insert(parts, escape_json_string("primitives") .. ": [" .. table.concat(encoded_prims, ", ") .. "]")
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function normalize_flags(flags)
	if type(flags) ~= "table" then
		return { cmd = false, shift = false, ctrl = false, alt = false }
	end
	return {
		cmd = (flags.cmd or flags.command or flags.meta) and true or false,
		shift = flags.shift and true or false,
		ctrl = (flags.ctrl or flags.control) and true or false,
		alt = (flags.alt or flags.option) and true or false,
	}
end

-- Key meaning in annotate mode: "undo" | "redo" | "send" | "esc" | nil.
-- ⌘Z (or bare ⌫) undoes, ⇧⌘Z redoes, ⏎/padenter sends, Esc arms/cancels.
function M.keyAction(key, flags)
	local name = tostring(key or ""):lower()
	if name == "escape" or name == "esc" or name == "⎋" then
		return "esc"
	end
	if name == "return" or name == "enter" or name == "padenter" or name == "↩" or name == "↩︎" then
		return "send"
	end
	local mods = normalize_flags(flags)
	if name == "z" and mods.cmd and not mods.ctrl and not mods.alt then
		if mods.shift then
			return "redo"
		end
		return "undo"
	end
	if
		(name == "delete" or name == "backspace" or name == "⌫" or name == "back")
		and not mods.cmd
		and not mods.ctrl
		and not mods.alt
	then
		return "undo"
	end
	return nil
end

-- Esc semantics: no marks cancels at once; otherwise the first Esc arms the
-- 2s guard ("armed") and a second Esc inside it cancels ("cancel").
function M.escape(state, now)
	local moment = tonumber(now) or 0
	local marks, redactions = mark_counts(state)
	if marks + redactions == 0 then
		state.escArmedAt = nil
		return "cancel"
	end
	if state.escArmedAt ~= nil and (moment - state.escArmedAt) < M.STYLE.ESC_GUARD then
		state.escArmedAt = nil
		return "cancel"
	end
	state.escArmedAt = moment
	return "armed"
end

-- Pill line 1. The limit flash wins, then the armed Esc guard, then the
-- normal "● Annotate · counts" status.
function M.status(state, now)
	local moment = tonumber(now) or 0
	if state.limitFlashedAt ~= nil and (moment - state.limitFlashedAt) < M.STYLE.LIMIT_FLASH then
		return { text = M.STYLE.LIMIT_TEXT, tone = "warn" }
	end
	local counts = M.counts(state)
	local total = counts.marks + counts.redactions
	if total > 0 and state.escArmedAt ~= nil and (moment - state.escArmedAt) < M.STYLE.ESC_GUARD then
		return { text = "Press Esc again to discard " .. M.countsPhrase(counts), tone = "warn" }
	end
	local phrase = M.countsPhrase(counts)
	if phrase == "" then
		return { text = "● Annotate", tone = "normal" }
	end
	return { text = "● Annotate · " .. phrase, tone = "normal" }
end

-- Pill line 2.
function M.keysText()
	return M.KEYS_TEXT
end

local function point_rect_distance(px, py, frame)
	local dx = 0
	if px < frame.x then
		dx = frame.x - px
	elseif px > frame.x + frame.w then
		dx = px - (frame.x + frame.w)
	end
	local dy = 0
	if py < frame.y then
		dy = frame.y - py
	elseif py > frame.y + frame.h then
		dy = py - (frame.y + frame.h)
	end
	return math.sqrt(dx * dx + dy * dy)
end

local function rects_intersect(a, b)
	return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

-- Pill placement is space-agnostic: region, screen, pointer, and gesture must
-- share one coordinate space, and the returned frame is in that space. The
-- runtime passes global desktop points and translates the result into
-- chrome-canvas-local points when painting. region is the frozen region, screen
-- the screen frame, pill the pill size, pointer the pointer position
-- (optional), gesture the live-gesture rectangle in the same space (optional),
-- previous the previous side for dodge hysteresis.
-- Returns { frame, alpha, side } with side one of
-- "below" | "above" | "inside-bottom" | "inside-top".
function M.pillPlacement(opts)
	assert(type(opts) == "table", "opts must be a table")
	local region = assert(opts.region, "region is required")
	local screen = assert(opts.screen, "screen is required")
	local pill = assert(opts.pill, "pill is required")
	local pill_w = assert(tonumber(pill.w), "pill.w is required")
	local pill_h = assert(tonumber(pill.h), "pill.h is required")
	local gap = M.STYLE.PILL_GAP
	local edge = M.STYLE.PILL_EDGE

	local function clamped_x(x, lo, hi)
		if hi < lo then
			return (lo + hi) / 2
		end
		return clamp(x, lo, hi)
	end

	local frame
	local side
	local below_y = region.y + region.h + gap
	local below_fits = below_y + pill_h <= screen.y + screen.h - gap and below_y >= screen.y + gap
	if below_fits then
		local x = clamped_x(region.x + (region.w - pill_w) / 2, screen.x + gap, screen.x + screen.w - gap - pill_w)
		frame = { x = x, y = below_y, w = pill_w, h = pill_h }
		side = "below"
	else
		local above_y = region.y - gap - pill_h
		if above_y >= screen.y + gap then
			local x = clamped_x(region.x + (region.w - pill_w) / 2, screen.x + gap, screen.x + screen.w - gap - pill_w)
			frame = { x = x, y = above_y, w = pill_w, h = pill_h }
			side = "above"
		else
			local x = clamped_x(region.x + (region.w - pill_w) / 2, region.x + gap, region.x + region.w - gap - pill_w)
			if region.w < pill_w + gap * 2 then
				x = clamped_x(region.x + (region.w - pill_w) / 2, screen.x + gap, screen.x + screen.w - gap - pill_w)
			end
			local y = region.y + region.h - edge - pill_h
			y = clamp(y, region.y + gap, region.y + region.h - gap - pill_h)
			frame = { x = x, y = y, w = pill_w, h = pill_h }
			side = "inside-bottom"
		end
	end

	if side == "inside-bottom" and opts.pointer ~= nil then
		local px = tonumber(opts.pointer.x) or 0
		local py = tonumber(opts.pointer.y) or 0
		local top_frame = { x = frame.x, y = region.y + edge, w = pill_w, h = pill_h }
		local previous = opts.previous
		if type(previous) == "table" then
			previous = previous.side
		end
		if previous == "inside-top" then
			if point_rect_distance(px, py, top_frame) <= M.STYLE.PILL_DODGE_RELEASE then
				frame = top_frame
				side = "inside-top"
			end
		elseif point_rect_distance(px, py, frame) <= M.STYLE.PILL_DODGE_DIST then
			frame = top_frame
			side = "inside-top"
		end
	end

	local alpha = 1
	if opts.gesture ~= nil and rects_intersect(opts.gesture, frame) then
		alpha = M.STYLE.PILL_FADE_ALPHA
	end
	return { frame = frame, alpha = alpha, side = side }
end

return M
