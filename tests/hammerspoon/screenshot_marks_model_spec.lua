local MODEL_PATH = "home/dot_hammerspoon/screenshot_marks_model.lua"
local FIXTURE_PATH = "tests/fixtures/screenshot_marks_golden_spec.json"
local model = assert(loadfile(MODEL_PATH))()
local Lua54Format = dofile("tests/hammerspoon/support/lua54_format.lua")

before_each(Lua54Format.install)
after_each(Lua54Format.restore)

local function new_state(w, h)
	return model.new({ w = w or 1440, h = h or 870 })
end

local function drag(state, x1, y1, x2, y2, opts, now)
	model.pointerDown(state, { x = x1, y = y1 }, opts)
	model.pointerMove(state, { x = x2, y = y2 })
	return model.pointerUp(state, { x = x2, y = y2 }, now)
end

local function click(state, x, y, opts, now)
	model.pointerDown(state, { x = x, y = y }, opts)
	return model.pointerUp(state, { x = x, y = y }, now)
end

local function golden_state()
	local state = new_state(1440, 870)
	drag(state, 2, 3, 210, 160)
	drag(state, 200, 150, 600, 370)
	click(state, 900, 300)
	drag(state, 260, 500, 560, 540, { alt = true })
	drag(state, 1000, 600, 1030, 610, { alt = true })
	return state
end

local function read_file(path)
	local handle = assert(io.open(path, "r"))
	local content = assert(handle:read("*a"))
	handle:close()
	return content
end

local function badge_texts(prims)
	local texts = {}
	for _, prim in ipairs(prims) do
		if prim.op == "text" and prim.text ~= "redacted" then
			table.insert(texts, prim.text)
		end
	end
	return texts
end

local function last_index_of(prims, pred)
	local last = 0
	for i, prim in ipairs(prims) do
		if pred(prim) then
			last = i
		end
	end
	return last
end

local function first_index_of(prims, pred)
	for i, prim in ipairs(prims) do
		if pred(prim) then
			return i
		end
	end
	return math.huge
end

describe("screenshot marks model constants", function()
	it("exposes every visual-spec constant", function()
		assert.equals("#FF3B30", model.STYLE.MARK_RED)
		assert.equals(0.92, model.STYLE.HALO_ALPHA)
		assert.equals(3, model.STYLE.HALO_EXTRA)
		assert.equals(4, model.STYLE.OUTSET)
		assert.equals(6, model.STYLE.CORNER_RADIUS)
		assert.equals(14, model.STYLE.PIN_RADIUS)
		assert.equals(13, model.STYLE.BADGE_OUTER_R)
		assert.equals(11, model.STYLE.BADGE_INNER_R)
		assert.equals(13, model.STYLE.BADGE_TEXT_SIZE)
		assert.equals("#1C1C1E", model.STYLE.REDACT_FILL)
		assert.equals("#8E8E93", model.STYLE.REDACT_LABEL_COLOR)
		assert.equals(11, model.STYLE.REDACT_LABEL_SIZE)
		assert.equals(72, model.STYLE.REDACT_MIN_W)
		assert.equals(20, model.STYLE.REDACT_MIN_H)
		assert.equals(6, model.STYLE.DRAG_THRESHOLD)
		assert.equals(2, model.STYLE.ESC_GUARD)
		assert.equals(1.5, model.STYLE.LIMIT_FLASH)
		assert.equals(99, model.STYLE.MAX_MARKS)
		assert.equals(50, model.STYLE.MAX_REDACTIONS)
		assert.equals(
			"Drag: box · Click: pin · ⌥-drag: redact · ⌘Z: undo · Enter: send · Esc: cancel",
			model.keysText()
		)
	end)
end)

describe("screenshot marks gestures", function()
	it("treats movement under 6pt on both axes as a click", function()
		local state = new_state()
		assert.equals("pin", drag(state, 100, 100, 105, 104))
		assert.equals("pin", click(state, 200, 200))
	end)

	it("treats 6pt on either axis as a drag", function()
		local state = new_state()
		assert.equals("box", drag(state, 100, 100, 106, 100))
		local sideways = new_state()
		assert.equals("box", drag(sideways, 100, 100, 100, 106))
	end)

	it("does nothing on option-click with no area", function()
		local state = new_state()
		model.pointerDown(state, { x = 100, y = 100 }, { alt = true })
		assert.is_nil(model.pointerUp(state, { x = 102, y = 101 }))
		assert.same({ marks = 0, redactions = 0 }, model.counts(state))
	end)

	it("does nothing on an option-drag with no area on one axis", function()
		local state = new_state()
		assert.is_nil(drag(state, 100, 100, 160, 100, { alt = true }))
		assert.is_nil(drag(state, 100, 100, 100, 140, { alt = true }))
		assert.is_nil(drag(state, 100, 100, 160, 100.5, { alt = true }))
		assert.same({ marks = 0, redactions = 0 }, model.counts(state))
		assert.same({}, state.marks)
		assert.equals("redact", drag(state, 100, 100, 160, 101, { alt = true }))
		assert.same({ marks = 0, redactions = 1 }, model.counts(state))
	end)

	it("records an option-drag as a redaction", function()
		local state = new_state()
		assert.equals("redact", drag(state, 100, 100, 160, 140, { alt = true }))
		assert.same({ marks = 0, redactions = 1 }, model.counts(state))
	end)

	it("clamps drags that leave the region", function()
		local state = new_state(400, 300)
		assert.equals("box", drag(state, 100, 100, 2000, 1000))
		local mark = state.marks[1]
		assert.equals(100, mark.x)
		assert.equals(100, mark.y)
		assert.equals(300, mark.w)
		assert.equals(200, mark.h)
	end)

	it("clamps pointerDown into the region", function()
		local state = new_state(400, 300)
		model.pointerDown(state, { x = -50, y = -40 })
		model.pointerMove(state, { x = 10, y = 10 })
		assert.equals("box", model.pointerUp(state, { x = 10, y = 10 }))
		assert.equals(0, state.marks[1].x)
		assert.equals(0, state.marks[1].y)
	end)

	it("cancels a live gesture", function()
		local state = new_state()
		model.pointerDown(state, { x = 10, y = 10 })
		model.cancelGesture(state)
		assert.is_nil(model.pointerUp(state, { x = 100, y = 100 }))
		assert.same({ marks = 0, redactions = 0 }, model.counts(state))
	end)
end)

describe("screenshot marks geometry", function()
	it("clamps the stroke width to [3, 5]", function()
		assert.equals(3, model.strokeWidth(100, 100))
		assert.equals(3.6, model.strokeWidth(1440, 870))
		assert.equals(5, model.strokeWidth(3000, 2000))
	end)

	it("outsets by 4pt and keeps the halo inside at the top-left edge", function()
		local outset = model.outsetPath({ x = 2, y = 3, w = 208, h = 157 }, 1440, 870, 3.6)
		assert.equals(6, outset.r)
		assert.is_true(outset.x >= 3.3)
		assert.is_true(outset.y >= 3.3)
		assert.is_true(outset.x + outset.w <= 1440 - 3.3)
		assert.is_true(outset.y + outset.h <= 870 - 3.3)
	end)

	it("keeps the halo inside at every edge, including a full-region box", function()
		local sw = model.strokeWidth(1440, 870)
		local half = (sw + 3) / 2
		local edges = {
			{ x = 2, y = 300, w = 200, h = 150 },
			{ x = 1230, y = 300, w = 200, h = 150 },
			{ x = 300, y = 2, w = 200, h = 150 },
			{ x = 300, y = 710, w = 200, h = 150 },
			{ x = 0, y = 0, w = 1440, h = 870 },
		}
		for _, rect in ipairs(edges) do
			local outset = model.outsetPath(rect, 1440, 870, sw)
			assert.is_true(outset.x >= half)
			assert.is_true(outset.y >= half)
			assert.is_true(outset.x + outset.w <= 1440 - half)
			assert.is_true(outset.y + outset.h <= 870 - half)
		end
	end)

	it("centres the pin ring on the click", function()
		assert.same({ cx = 900, cy = 300, r = 14 }, model.pinRing({ x = 900, y = 300 }))
	end)

	it("labels a redaction only when it is at least 72x20", function()
		local big = model.redactionLabel({ x = 260, y = 500, w = 300, h = 40 })
		assert.same({
			cx = 410,
			cy = 520,
			text = "redacted",
			size = 11,
			weight = "regular",
			color = "#8E8E93",
			alpha = 1,
		}, big)
		assert.is_nil(model.redactionLabel({ x = 0, y = 0, w = 71, h = 40 }))
		assert.is_nil(model.redactionLabel({ x = 0, y = 0, w = 300, h = 19 }))
	end)
end)

describe("screenshot marks numbering and badges", function()
	it("shows no badge for a lone mark", function()
		local state = new_state()
		click(state, 500, 400)
		assert.same({}, badge_texts(model.primitives(state)))
	end)

	it("numbers every box and pin once there are two", function()
		local state = new_state()
		drag(state, 200, 150, 600, 370)
		click(state, 900, 300)
		assert.same({ "1", "2" }, badge_texts(model.primitives(state)))
	end)

	it("renumbers on undo and restores on redo", function()
		local state = new_state()
		drag(state, 200, 150, 600, 370)
		click(state, 900, 300)
		assert.is_true(model.undo(state))
		assert.same({}, badge_texts(model.primitives(state)))
		assert.is_true(model.redo(state))
		assert.same({ "1", "2" }, badge_texts(model.primitives(state)))
	end)

	it("clears the redo stack on a new mark", function()
		local state = new_state()
		drag(state, 200, 150, 600, 370)
		assert.is_true(model.undo(state))
		drag(state, 700, 500, 800, 560)
		assert.is_false(model.redo(state))
		assert.same({}, badge_texts(model.primitives(state, { preview = false })))
		local with_two = new_state()
		drag(with_two, 200, 150, 600, 370)
		click(with_two, 900, 300)
		assert.same({ "1", "2" }, badge_texts(model.primitives(with_two)))
	end)

	it("flips the badge from NW to SE at the top-left edge", function()
		local state = new_state()
		drag(state, 2, 3, 210, 160)
		click(state, 900, 300)
		local prims = model.primitives(state)
		local badge
		for _, prim in ipairs(prims) do
			if prim.op == "circle_fill" and prim.r == 11 then
				badge = prim
				break
			end
		end
		assert.is_not_nil(badge)
		assert.is_true(badge.cx > 210)
		assert.is_true(badge.cy > 160)
	end)

	it("tries NW, NE, SW, SE and avoids earlier badges", function()
		local w, h = 1440, 870
		local geom = { x = 100, y = 100, w = 50, h = 50 }
		local first = model.badgeCenter("box", geom, w, h, {})
		assert.is_true(math.abs(first.cx - 92.22) < 0.01)
		assert.is_true(math.abs(first.cy - 92.22) < 0.01)
		local second = model.badgeCenter("box", geom, w, h, { first })
		assert.is_true(math.abs(second.cx - 157.78) < 0.01)
		assert.is_true(math.abs(second.cy - 92.22) < 0.01)
	end)

	it("clamps the NW badge inside when nothing fits", function()
		local center = model.badgeCenter("box", { x = 0, y = 0, w = 4, h = 4 }, 1440, 870, {})
		assert.equals(13, center.cx)
		assert.equals(13, center.cy)
	end)
end)

describe("screenshot marks paint order", function()
	it("paints redactions, then halos, then reds, then badges", function()
		local prims = model.primitives(golden_state())
		local last_fill = last_index_of(prims, function(p)
			return p.op == "rect_fill" or (p.op == "text" and p.text == "redacted")
		end)
		local first_halo = first_index_of(prims, function(p)
			return p.color == "#FFFFFF" and (p.op == "rrect_stroke" or p.op == "circle_stroke")
		end)
		local first_red = first_index_of(prims, function(p)
			return p.color == "#FF3B30" and (p.op == "rrect_stroke" or p.op == "circle_stroke")
		end)
		local first_badge = first_index_of(prims, function(p)
			return p.op == "circle_fill"
		end)
		assert.is_true(last_fill < first_halo)
		assert.is_true(first_halo < first_red)
		assert.is_true(first_red < first_badge)
	end)

	it("never numbers redactions", function()
		local state = new_state()
		drag(state, 260, 500, 560, 540, { alt = true })
		drag(state, 1000, 600, 1030, 610, { alt = true })
		assert.same({}, badge_texts(model.primitives(state)))
		assert.same({ marks = 0, redactions = 2 }, model.counts(state))
	end)

	it("keeps preview-only ops out of the committed list", function()
		local state = new_state()
		model.pointerDown(state, { x = 100, y = 100 })
		model.pointerMove(state, { x = 200, y = 200 })
		local committed = model.primitives(state)
		local preview = model.primitives(state, { preview = true })
		assert.is_true(#preview > #committed)
		for _, prim in ipairs(committed) do
			assert.is_nil(prim.preview)
			assert.is_true(prim.op ~= "rect_stroke")
		end
		local live_red = false
		for _, prim in ipairs(preview) do
			if prim.op == "rrect_stroke" and prim.color == "#FF3B30" then
				live_red = true
			end
		end
		assert.is_true(live_red)
	end)

	it("previews a live redaction as translucent fill plus dashed outline", function()
		local state = new_state()
		model.pointerDown(state, { x = 100, y = 100 }, { alt = true })
		model.pointerMove(state, { x = 200, y = 200 })
		local preview = model.primitives(state, { preview = true })
		local fill, outline = nil, nil
		for _, prim in ipairs(preview) do
			if prim.op == "rect_fill" and prim.preview then
				fill = prim
			end
			if prim.op == "rect_stroke" and prim.preview then
				outline = prim
			end
		end
		assert.is_not_nil(fill)
		assert.equals(0.75, fill.alpha)
		assert.is_not_nil(outline)
		assert.equals(1, outline.width)
		assert.is_true(outline.dashed)
	end)
end)

describe("screenshot marks limits", function()
	it("ignores marks beyond 99 and flashes for 1.5s", function()
		local state = new_state()
		for i = 1, 99 do
			click(state, (i % 100) + 10, ((i * 7) % 100) + 10)
		end
		assert.same({ marks = 99, redactions = 0 }, model.counts(state))
		model.pointerDown(state, { x = 500, y = 500 })
		assert.equals("limit", model.pointerUp(state, { x = 500, y = 500 }, 1000))
		assert.same({ marks = 99, redactions = 0 }, model.counts(state))
		assert.same({ text = "Mark limit reached", tone = "warn" }, model.status(state, 1001))
		assert.equals("normal", model.status(state, 1002).tone)
	end)

	it("ignores redactions beyond 50", function()
		local state = new_state()
		for i = 1, 50 do
			drag(state, 10, 10 + i, 100, 40 + i, { alt = true })
		end
		assert.same({ marks = 0, redactions = 50 }, model.counts(state))
		model.pointerDown(state, { x = 10, y = 10 }, { alt = true })
		model.pointerMove(state, { x = 100, y = 100 })
		assert.equals("limit", model.pointerUp(state, { x = 100, y = 100 }, 50))
		assert.same({ marks = 0, redactions = 50 }, model.counts(state))
	end)
end)

describe("screenshot marks escape guard", function()
	it("cancels at once with no marks", function()
		assert.equals("cancel", model.escape(new_state(), 10))
	end)

	it("arms on the first Esc and cancels on the second within 2s", function()
		local state = new_state()
		click(state, 100, 100)
		assert.equals("armed", model.escape(state, 100))
		assert.same({ text = "Press Esc again to discard 1 mark", tone = "warn" }, model.status(state, 101))
		assert.equals("cancel", model.escape(state, 101))
	end)

	it("re-arms after the guard expires", function()
		local state = new_state()
		click(state, 100, 100)
		assert.equals("armed", model.escape(state, 100))
		assert.equals("armed", model.escape(state, 103))
		assert.equals("cancel", model.escape(state, 104))
	end)

	it("shows the armed text with counts for marks and redactions", function()
		local state = golden_state()
		model.escape(state, 10)
		assert.equals("Press Esc again to discard 3 marks · 2 redactions", model.status(state, 11).text)
		assert.equals("warn", model.status(state, 11).tone)
	end)
end)

describe("screenshot marks counts and keys", function()
	it("phrases counts with singulars and plurals", function()
		assert.equals("", model.countsPhrase({ marks = 0, redactions = 0 }))
		assert.equals("1 mark", model.countsPhrase({ marks = 1, redactions = 0 }))
		assert.equals("2 marks", model.countsPhrase({ marks = 2, redactions = 0 }))
		assert.equals("1 redaction", model.countsPhrase({ marks = 0, redactions = 1 }))
		assert.equals("2 redactions", model.countsPhrase({ marks = 0, redactions = 2 }))
		assert.equals("1 mark · 1 redaction", model.countsPhrase({ marks = 1, redactions = 1 }))
		assert.equals("2 marks · 1 redaction", model.countsPhrase({ marks = 2, redactions = 1 }))
	end)

	it("maps keys to undo, redo, send, and esc", function()
		assert.equals("undo", model.keyAction("z", { cmd = true }))
		assert.equals("undo", model.keyAction("delete", {}))
		assert.equals("undo", model.keyAction("backspace", {}))
		assert.equals("redo", model.keyAction("z", { cmd = true, shift = true }))
		assert.equals("send", model.keyAction("return", {}))
		assert.equals("send", model.keyAction("padenter", {}))
		assert.equals("esc", model.keyAction("escape", {}))
		assert.is_nil(model.keyAction("z", {}))
		assert.is_nil(model.keyAction("z", { cmd = true, ctrl = true }))
		assert.is_nil(model.keyAction("a", {}))
	end)

	it("reports the normal status line with counts", function()
		assert.same({ text = "● Annotate", tone = "normal" }, model.status(new_state(), 0))
		local state = new_state()
		click(state, 100, 100)
		assert.same({ text = "● Annotate · 1 mark", tone = "normal" }, model.status(state, 0))
	end)
end)

describe("screenshot marks pill placement", function()
	local screen = { x = 0, y = 0, w = 1440, h = 900 }
	local pill = { w = 400, h = 44 }

	it("places the pill below the region when there is room", function()
		local placement = model.pillPlacement({
			region = { x = 100, y = 100, w = 800, h = 400 },
			screen = screen,
			pill = pill,
		})
		assert.equals("below", placement.side)
		assert.equals(508, placement.frame.y)
		assert.equals(1, placement.alpha)
	end)

	it("places the pill above the region when below does not fit", function()
		local placement = model.pillPlacement({
			region = { x = 100, y = 500, w = 800, h = 350 },
			screen = screen,
			pill = pill,
		})
		assert.equals("above", placement.side)
		assert.equals(500 - 8 - 44, placement.frame.y)
	end)

	it("places the pill inside at bottom-centre on a full-screen region", function()
		local placement = model.pillPlacement({
			region = { x = 0, y = 0, w = 1440, h = 900 },
			screen = screen,
			pill = pill,
		})
		assert.equals("inside-bottom", placement.side)
		assert.equals(900 - 16 - 44, placement.frame.y)
	end)

	it("dodges to top-centre when the pointer is near, with hysteresis", function()
		local region = { x = 0, y = 0, w = 1440, h = 900 }
		local bottom = model.pillPlacement({ region = region, screen = screen, pill = pill })
		local near = { x = bottom.frame.x + 10, y = bottom.frame.y + 10 }
		local dodged = model.pillPlacement({
			region = region,
			screen = screen,
			pill = pill,
			pointer = near,
		})
		assert.equals("inside-top", dodged.side)
		assert.equals(16, dodged.frame.y)
		local held = model.pillPlacement({
			region = region,
			screen = screen,
			pill = pill,
			pointer = { x = 600, y = 30 },
			previous = "inside-top",
		})
		assert.equals("inside-top", held.side)
		local released = model.pillPlacement({
			region = region,
			screen = screen,
			pill = pill,
			pointer = { x = 720, y = 700 },
			previous = "inside-top",
		})
		assert.equals("inside-bottom", released.side)
	end)

	it("fades while a live gesture intersects the pill", function()
		local region = { x = 0, y = 0, w = 1440, h = 900 }
		local bottom = model.pillPlacement({ region = region, screen = screen, pill = pill })
		local over = model.pillPlacement({
			region = region,
			screen = screen,
			pill = pill,
			gesture = {
				x = bottom.frame.x,
				y = bottom.frame.y - 100,
				w = 50,
				h = 200,
			},
		})
		assert.equals(0.25, over.alpha)
		assert.equals(1, bottom.alpha)
	end)

	it("is invariant under a shared origin shift", function()
		local dx, dy = 1440, 30
		local function shift_point(pt)
			if pt == nil then
				return nil
			end
			return { x = pt.x + dx, y = pt.y + dy }
		end
		local function shift_rect(rect)
			return { x = rect.x + dx, y = rect.y + dy, w = rect.w, h = rect.h }
		end
		local fixtures = {
			{
				region = { x = 100, y = 100, w = 800, h = 400 },
				screen = screen,
				pill = pill,
			},
			{
				region = { x = 100, y = 500, w = 800, h = 350 },
				screen = screen,
				pill = pill,
			},
			{
				region = { x = 0, y = 0, w = 1440, h = 900 },
				screen = screen,
				pill = pill,
			},
			(function()
				local region = { x = 0, y = 0, w = 1440, h = 900 }
				local bottom = model.pillPlacement({ region = region, screen = screen, pill = pill })
				return {
					region = region,
					screen = screen,
					pill = pill,
					pointer = { x = bottom.frame.x + 10, y = bottom.frame.y + 10 },
				}
			end)(),
		}
		for _, opts in ipairs(fixtures) do
			local unshifted = model.pillPlacement(opts)
			local shifted = model.pillPlacement({
				region = shift_rect(opts.region),
				screen = shift_rect(opts.screen),
				pill = opts.pill,
				pointer = shift_point(opts.pointer),
			})
			assert.equals(unshifted.side, shifted.side)
			assert.equals(unshifted.alpha, shifted.alpha)
			assert.same(shift_rect(unshifted.frame), shifted.frame)
		end
	end)
end)

describe("screenshot marks spec encoding", function()
	it("prints integers bare and trims float decimals", function()
		local encoded = model.encodeSpec({
			schema = 1,
			region = { w = 1440, h = 870 },
			counts = { marks = 2, redactions = 1 },
			primitives = {
				{
					op = "rrect_stroke",
					x = 196,
					y = 146,
					w = 408,
					h = 228,
					r = 6,
					width = 6.6,
					color = "#FFFFFF",
					alpha = 0.92,
				},
			},
		})
		assert.is_true(encoded:find('"w": 1440', 1, true) ~= nil)
		assert.is_true(encoded:find('"width": 6.6', 1, true) ~= nil)
		assert.is_true(encoded:find('"alpha": 0.92', 1, true) ~= nil)
		assert.is_true(encoded:find('"x": 196', 1, true) ~= nil)
	end)

	it("keeps top-level and op keys in spec order", function()
		local encoded = model.encodeSpec(model.spec(golden_state()))
		local schema_at = assert(encoded:find('"schema"', 1, true))
		local region_at = assert(encoded:find('"region"', 1, true))
		local counts_at = assert(encoded:find('"counts"', 1, true))
		local prims_at = assert(encoded:find('"primitives"', 1, true))
		assert.is_true(schema_at < region_at and region_at < counts_at and counts_at < prims_at)
		local fill = assert(encoded:find('"op": "rect_fill"', 1, true))
		local x_at = assert(encoded:find('"x": 260', 1, true))
		assert.is_true(fill < x_at)
	end)

	it("raises on NaN and infinities", function()
		local bad = {
			schema = 1,
			region = { w = 1440, h = 870 },
			counts = { marks = 0, redactions = 0 },
			primitives = {},
		}
		assert.has_error(function()
			model.encodeSpec({
				schema = 1,
				region = { w = 0 / 0, h = 870 },
				counts = { marks = 0, redactions = 0 },
				primitives = {},
			})
		end)
		assert.has_error(function()
			bad.region = { w = math.huge, h = 870 }
			model.encodeSpec(bad)
		end)
	end)

	it("matches the golden fixture byte for byte plus a trailing newline", function()
		local encoded = model.encodeSpec(model.spec(golden_state()))
		assert.equals(encoded .. "\n", read_file(FIXTURE_PATH))
	end)
end)
