local MODEL_PATH = "home/dot_hammerspoon/screen_recording_model.lua"
local model = assert(loadfile(MODEL_PATH))()

local function effect_of(effects, kind)
	for _, item in ipairs(effects) do
		if item.type == kind then
			return item
		end
	end
	return nil
end

local function state(state_name, fields)
	local result = fields or {}
	result.state = state_name
	return result
end

local function rect(x, y, w, h)
	return { x = x, y = y, w = w, h = h }
end

local function status_session(overrides)
	local result = {
		schema = 1,
		id = "session",
		name = "clip",
		status = "done",
		region = rect(20, 30, 800, 450),
		mic = false,
		probe = false,
		started_at = 100,
		cap_seconds = 600,
		orphaned = false,
		acked = { notified = false, adopted = false },
		log = "/tmp/macrec/session/log",
		hosts = { apollo = "ok", athena = "ok" },
		host_detail = {},
	}
	for key, value in pairs(overrides or {}) do
		result[key] = value
	end
	return result
end

local function separated_by_gap(item, region, gap)
	local right = region.x + region.w
	local bottom = region.y + region.h
	return item.x + item.w <= region.x - gap + 0.001
		or item.x >= right + gap - 0.001
		or item.y + item.h <= region.y - gap + 0.001
		or item.y >= bottom + gap - 0.001
end

describe("screen recording model constants", function()
	it("uses the selected chord and shared visual timings", function()
		assert.same({ mods = { "ctrl", "alt", "shift" }, key = "v" }, model.CHORD)
		assert.equals("⌃⌥⇧V", model.CHORD_LABEL)
		assert.same({ mods = { "ctrl", "alt", "shift" }, key = "x" }, model.DISCARD_CHORD)
		assert.equals("⌃⌥⇧X", model.DISCARD_CHORD_LABEL)
		assert.equals("⌃⌥⇧", model.MODS_LABEL)
		assert.equals(3, model.DISCARD_CONFIRM_SECONDS)
		assert.equals(0.1, model.DISCARD_MIN_GAP)
		assert.equals("#E3413B", model.ACCENT)
		assert.equals("#FF9F0A", model.WARN)
		assert.equals("#30d158", model.OK)
		assert.equals(600, model.CAP_SECONDS)
		assert.equals(540, model.WARN_AT)
		assert.equals(0.15, model.DEBOUNCE)
		assert.equals(4, model.CHROME_GAP)
		assert.equals("macrecLastRegion", model.SETTINGS_KEY)
		assert.equals("macscrotLastRegion", model.FALLBACK_SETTINGS_KEY)
	end)
end)

describe("screen recording reducer", function()
	it("opens the selector from idle and cancels it with the chord", function()
		local selecting, effects = model.reduce(state("idle"), { type = "chord" }, 1)
		assert.equals("selecting", selecting.state)
		local open = assert(effect_of(effects, "open_selector"))
		assert.equals(model.SETTINGS_KEY, open.settings_key)
		assert.equals(model.FALLBACK_SETTINGS_KEY, open.fallback_settings_key)

		local idle, cancel_effects = model.reduce(selecting, { type = "chord" }, 2)
		assert.equals("idle", idle.state)
		assert.is_truthy(effect_of(cancel_effects, "close_selector"))
	end)

	it("debounces a paired picker and hotkey chord and ignores autorepeat", function()
		local selecting = model.reduce(state("idle"), { type = "chord" }, 10)
		local still_selecting, effects = model.reduce(selecting, { type = "chord" }, 10.1)
		assert.equals("selecting", still_selecting.state)
		assert.equals(0, #effects)
		local repeat_model, repeat_effects = model.reduce(selecting, { type = "chord", ["repeat"] = true }, 11)
		assert.equals("selecting", repeat_model.state)
		assert.equals(0, #repeat_effects)
		local idle = model.reduce(selecting, { type = "chord" }, 10.16)
		assert.equals("idle", idle.state)
	end)

	it("starts from a valid selection and records the mic and save-default choice", function()
		local selecting = state("selecting")
		local starting, effects = model.reduce(selecting, {
			type = "enter",
			region = rect(20, 30, 800, 450),
			mic = true,
			command_enter = true,
		}, 100)
		assert.equals("starting", starting.state)
		assert.is_truthy(effect_of(effects, "close_selector"))
		local start = assert(effect_of(effects, "start_recorder"))
		assert.same(rect(20, 30, 800, 450), start.region)
		assert.is_true(start.mic)
		assert.equals("all", start.keys)
		assert.is_true(start.save_default)
		assert.equals(600, start.max_seconds)

		local recording, start_effects = model.reduce(starting, {
			type = "start_ok",
			session = { id = "abc", name = "clip", started_at = 101 },
		}, 101)
		assert.equals("recording", recording.state)
		assert.equals("abc", recording.session.id)
		assert.is_true(recording.session.mic)
		assert.equals("all", recording.session.keys)
		assert.same(rect(20, 30, 800, 450), recording.session.region)
		assert.is_truthy(effect_of(start_effects, "show_chrome"))
		local shown = assert(effect_of(start_effects, "show_keys"))
		assert.equals("abc", shown.session_id)
		assert.equals("all", shown.mode)
		assert.same(rect(20, 30, 800, 450), shown.region)
	end)

	it("returns idle and notifies when the recorder fails to start", function()
		local starting = state("starting", { selection = { region = rect(0, 0, 40, 30) } })
		local idle, effects = model.reduce(starting, { type = "start_fail", reason = "permission denied" }, 1)
		assert.equals("idle", idle.state)
		local notification = assert(effect_of(effects, "notify")).notification
		assert.equals("Recording didn't start", notification.title)
		assert.equals("permission denied", notification.body)
	end)

	it("discards once the recorder is ready if the chord was pressed while starting", function()
		local starting = state("starting")
		local pending = model.reduce(starting, { type = "chord" }, 1)
		assert.is_true(pending.discardPending)
		local stopping, effects = model.reduce(pending, { type = "start_ok", id = "late" }, 2)
		assert.equals("stopping", stopping.state)
		assert.is_truthy(effect_of(effects, "discard"))
		assert.is_truthy(effect_of(effects, "discard_fade"))
		assert.is_nil(effect_of(effects, "show_chrome"))
		assert.is_nil(effect_of(effects, "show_keys"))
		assert.is_truthy(effect_of(effects, "hide_keys"))
	end)

	it("arms on the first discard chord and confirms after the minimum gap", function()
		local recording = state("recording", { session = { id = "discard-me", started_at = 0 } })
		local armed, arm_effects = model.reduce(recording, { type = "discard_chord" }, 10)
		assert.equals("recording", armed.state)
		assert.equals(10, armed.discardArmedAt)
		assert.equals(13, armed.discardArmedUntil)
		assert.equals(3, model.discardArmRemaining(armed, 10))
		assert.same(
			{ session_id = "discard-me", armed_at = 10, seconds = 3, type = "arm_discard" },
			assert(effect_of(arm_effects, "arm_discard"))
		)
		assert.is_nil(effect_of(arm_effects, "discard"))

		local stopping, confirm_effects = model.reduce(armed, { type = "discard_chord", change_count = 7 }, 10.4)
		assert.equals("stopping", stopping.state)
		assert.equals("discard", stopping.stopReason)
		assert.equals("discard-me", assert(effect_of(confirm_effects, "discard")).session_id)
		assert.equals(7, stopping.clipboardBaselines["discard-me"])
	end)

	it("ignores the debounce gap and autorepeat without confirming", function()
		local armed = model.reduce(state("recording", { session = { id = "one" } }), { type = "discard_chord" }, 2)
		local early, early_effects = model.reduce(armed, { type = "discard_chord" }, 2.05)
		assert.equals("recording", early.state)
		assert.equals(0, #early_effects)
		local repeated, repeat_effects = model.reduce(armed, { type = "discard_chord", ["repeat"] = true }, 2.5)
		assert.equals("recording", repeated.state)
		assert.equals(0, #repeat_effects)
	end)

	it("re-arms after the three-second window and ignores stale disarm timers", function()
		local recording = state("recording", { session = { id = "one" } })
		local armed = model.reduce(recording, { type = "discard_chord" }, 10)
		local rearmed, effects = model.reduce(armed, { type = "discard_chord" }, 13.2)
		assert.equals(13.2, rearmed.discardArmedAt)
		assert.is_truthy(effect_of(effects, "arm_discard"))
		local stale, stale_effects = model.reduce(rearmed, { type = "discard_disarm", armed_at = 10 }, 13.4)
		assert.equals(13.2, stale.discardArmedAt)
		assert.equals(0, #stale_effects)
		local disarmed, disarm_effects = model.reduce(stale, { type = "discard_disarm", armed_at = 13.2 }, 13.5)
		assert.is_nil(disarmed.discardArmedAt)
		assert.is_truthy(effect_of(disarm_effects, "disarm_discard"))

		local expired, tick_effects = model.reduce(armed, { type = "tick" }, 13.1)
		assert.is_nil(expired.discardArmedAt)
		assert.is_truthy(effect_of(tick_effects, "disarm_discard"))
	end)

	it("lets stop and upload win while discard is armed", function()
		local armed = model.reduce(state("recording", { session = { id = "one" } }), { type = "discard_chord" }, 5)
		local stopping, effects = model.reduce(armed, { type = "chord" }, 5.4)
		assert.equals("stopping", stopping.state)
		assert.equals("chord", stopping.stopReason)
		assert.is_nil(stopping.discardArmedAt)
		assert.is_truthy(effect_of(effects, "stop_recorder"))
		assert.is_nil(effect_of(effects, "discard"))
	end)

	it("uses the discard chord to close selection and cancel a pending start", function()
		local idle, selector_effects = model.reduce(state("selecting"), { type = "discard_chord" }, 1)
		assert.equals("idle", idle.state)
		assert.is_truthy(effect_of(selector_effects, "close_selector"))
		local pending, start_effects = model.reduce(state("starting"), { type = "discard_chord" }, 2)
		assert.is_true(pending.discardPending)
		assert.is_true(pending.cancelPending)
		assert.is_truthy(effect_of(start_effects, "update_menu"))
		local stopping, finish_effects = model.reduce(pending, { type = "start_ok", id = "late" }, 2.5)
		assert.equals("stopping", stopping.state)
		assert.is_truthy(effect_of(finish_effects, "discard_fade"))
	end)

	it("ignores discard presses in states without a live recording", function()
		for _, name in ipairs({ "idle", "stopping", "shipping", "done", "failed" }) do
			local unchanged, effects = model.reduce(state(name), { type = "discard_chord" }, 1)
			assert.equals(name, unchanged.state)
			assert.equals(0, #effects)
		end
	end)

	it("stops on chord and ignores another chord while stopping", function()
		local recording = state("recording", { session = { id = "one" } })
		local stopping, effects = model.reduce(recording, { type = "chord", change_count = 4 }, 1)
		assert.equals("stopping", stopping.state)
		assert.equals(4, stopping.clipboardBaseline)
		assert.is_truthy(effect_of(effects, "flash_shutter"))
		assert.equals("chord", assert(effect_of(effects, "stop_recorder")).reason)
		local unchanged, duplicate_effects = model.reduce(stopping, { type = "chord" }, 2)
		assert.equals("stopping", unchanged.state)
		assert.equals(0, #duplicate_effects)
	end)

	it("applies picker cancellation and ignores Enter outside the selector", function()
		local selecting, effects = model.reduce(state("selecting"), { type = "picker_cancel" }, 1)
		assert.equals("idle", selecting.state)
		assert.is_truthy(effect_of(effects, "close_selector"))
		local unchanged, ignored = model.reduce(state("idle"), { type = "enter", region = rect(1, 1, 5, 5) }, 2)
		assert.equals("idle", unchanged.state)
		assert.equals(0, #ignored)
	end)

	for _, scenario in ipairs({
		{ event = "sleep", reason = "sleep" },
		{ event = "lock", reason = "lock" },
		{ event = "display_loss", reason = "display" },
	}) do
		it("stops for " .. scenario.event, function()
			local recording = state("recording", { session = { id = "one" } })
			local stopping, effects = model.reduce(recording, { type = scenario.event, change_count = 8 }, 5)
			assert.equals("stopping", stopping.state)
			assert.equals(scenario.reason, assert(effect_of(effects, "stop_recorder")).reason)
			assert.equals(8, stopping.clipboardBaseline)
		end)
	end

	it("confirms a discard with the discard exit effect and never moves it into shipping", function()
		local recording = state("recording", { session = { id = "discard-me" } })
		local stopping, effects = model.reduce(recording, { type = "discard_confirmed", change_count = 9 }, 2)
		assert.equals("stopping", stopping.state)
		assert.equals("discard", stopping.stopReason)
		assert.equals("discard-me", assert(effect_of(effects, "discard")).session_id)
		assert.is_truthy(effect_of(effects, "discard_fade"))
		assert.is_nil(effect_of(effects, "flash_shutter"))
		assert.is_nil(effect_of(effects, "stop_recorder"))
		assert.same({ "hide_keys", "hide_chrome", "discard_fade", "discard", "update_menu" }, {
			effects[1].type,
			effects[2].type,
			effects[3].type,
			effects[4].type,
			effects[5].type,
		})
		local idle = model.reduce(stopping, { type = "recorder_gone", id = "discard-me" }, 3)
		assert.equals("idle", idle.state)
	end)

	it("enters background shipping after stop completion or an external recorder exit", function()
		local stopping = state("stopping", { session = { id = "one" } })
		local shipping, effects = model.reduce(stopping, { type = "stop_done", id = "one" }, 3)
		assert.equals("shipping", shipping.state)
		assert.is_truthy(effect_of(effects, "update_menu"))
		local external = model.reduce(state("recording", { session = { id = "two" } }), {
			type = "recorder_gone",
			id = "two",
			reason = "cap",
		}, 4)
		assert.equals("shipping", external.state)
		assert.equals("cap", external.stopReason)
	end)

	it("ignores events for stale session ids", function()
		local recording = state("recording", { session = { id = "current" } })
		local unchanged, effects = model.reduce(recording, { type = "chord", id = "stale" }, 2)
		assert.equals("recording", unchanged.state)
		assert.equals(0, #effects)
	end)

	it("updates the timer and enforces the cap", function()
		local recording = state("recording", { session = { id = "one", started_at = 100 } })
		local still_recording, effects = model.reduce(recording, { type = "tick" }, 640)
		assert.equals("recording", still_recording.state)
		assert.equals(540, assert(effect_of(effects, "update_menu")).elapsed)
		local stopping, cap_effects = model.reduce(recording, { type = "tick" }, 700)
		assert.equals("stopping", stopping.state)
		assert.equals("cap", assert(effect_of(cap_effects, "stop_recorder")).reason)
	end)

	it("transitions from a status refresh and notifies a terminal session once", function()
		local active = {
			id = "active",
			name = "clip",
			state = "recording",
			region = rect(10, 20, 300, 200),
			mic = false,
			probe = false,
			started_at = 10,
			cap_seconds = 600,
			recorder_alive = true,
		}
		local recording, active_effects = model.reduce(state("idle"), {
			type = "status_refresh",
			status = { state = "recording", active = active, sessions = {} },
		}, 11)
		assert.equals("recording", recording.state)
		assert.is_truthy(effect_of(active_effects, "show_chrome"))

		local done_session = status_session({
			id = "active",
			mp4 = "/tmp/clip.mp4",
			duration_s = 42,
			bytes = 4800000,
		})
		local done, done_effects = model.reduce(recording, {
			type = "status_refresh",
			status = { state = "idle", active = nil, sessions = { done_session } },
			clipboard_change_count = 3,
		}, 60)
		assert.equals("done", done.state)
		assert.is_truthy(effect_of(done_effects, "hide_chrome"))
		-- The baseline is absent, so status adoption never overwrites the clipboard.
		assert.is_truthy(effect_of(done_effects, "notify"))
		-- The model never acks notified; runtime acks only after osascript exits 0.
		assert.is_nil(effect_of(done_effects, "ack"))
		assert.is_nil(effect_of(done_effects, "copy_path"))
	end)

	it("uses the portable path in notification and clipboard details", function()
		local session = status_session({
			id = "tilde",
			name = "20261115_195328",
			mp4 = "/Users/bbugyi/tmp/screencasts/20261115_195328.mp4",
			duration_s = 42,
			bytes = 4800000,
		})
		local notification = model.notification(session, { copied = true })
		assert.equals("~/tmp/screencasts/20261115_195328.mp4", notification.copy_path)
		assert.equals("~/tmp/screencasts/20261115_195328.mp4", notification.body:match("~/tmp/screencasts/[^ ]+%.mp4"))
		assert.is_truthy(notification.body:find("path copied", 1, true))

		local failed = status_session({
			id = "failed-tilde",
			name = "20261115_195328",
			status = "failed",
			mp4 = "/Users/bbugyi/tmp/screencasts/20261115_195328.mp4",
		})
		local failed_notification = model.notification(failed, {})
		assert.equals("~/tmp/screencasts/20261115_195328.mp4", failed_notification.copy_path)
		assert.is_truthy(failed_notification.body:find("~/tmp/screencasts/20261115_195328.mp4", 1, true))

		assert.equals("~/tmp/screencasts/clip.mp4", model.displayPath({ mp4 = "/tmp/clip.mp4", name = "clip" }))
		assert.equals("~/tmp/screencasts/clip.mp4", model.displayPath({ name = "clip" }))
		assert.equals("the saved recording", model.displayPath({}))

		-- End-to-end through the reducer: the tilde path reaches copy and notification.
		local recording = state("shipping", { session = { id = "tilde" }, clipboardBaseline = 7 })
		local done, effects = model.reduce(recording, {
			type = "status_refresh",
			status = {
				state = "idle",
				sessions = {
					status_session({
						id = "tilde",
						name = "20261115_195328",
						mp4 = "/Users/bbugyi/tmp/screencasts/20261115_195328.mp4",
					}),
				},
			},
			clipboard_change_count = 7,
		}, 60)
		assert.equals("done", done.state)
		local copied = assert(effect_of(effects, "copy_path"))
		assert.equals("~/tmp/screencasts/20261115_195328.mp4", copied.path)
		local notified = assert(effect_of(effects, "notify"))
		assert.equals("~/tmp/screencasts/20261115_195328.mp4", notified.notification.copy_path)
		assert.is_nil(effect_of(effects, "ack"))
	end)

	it("suppresses clipboard copy and names the reason when a failed capture saved no clip", function()
		for _, mp4_value in ipairs({ false, "" }) do
			local failed_session = status_session({
				id = "unsaved",
				name = "20261115_142233",
				status = "failed",
				mp4 = mp4_value ~= false and mp4_value or nil,
				error = "raw has no video stream (truncated capture)",
				hosts = { apollo = "pending", athena = "pending" },
			})
			local shipping = state("shipping", { session = { id = "unsaved" }, clipboardBaseline = 7 })
			local failed_state, effects = model.reduce(shipping, {
				type = "status_refresh",
				status = { state = "idle", sessions = { failed_session } },
				clipboard_change_count = 7,
			}, 60)
			assert.equals("failed", failed_state.state)
			assert.is_nil(effect_of(effects, "copy_path"))
			local notified = assert(effect_of(effects, "notify"))
			assert.equals("Recording not uploaded", notified.notification.title)
			assert.equals("No clip saved: raw has no video stream (truncated capture)", notified.notification.body)
			assert.equals("~/tmp/screencasts/20261115_142233.mp4", notified.notification.copy_path)
		end

		local saved_failed = status_session({
			id = "saved-failed",
			name = "20261115_142233",
			status = "failed",
			mp4 = "/Users/bbugyi/tmp/screencasts/20261115_142233.mp4",
			error = "upload failed (apollo: failed, athena: failed)",
			hosts = { apollo = "failed", athena = "failed" },
		})
		local shipping_saved = state("shipping", { session = { id = "saved-failed" }, clipboardBaseline = 7 })
		local _, saved_effects = model.reduce(shipping_saved, {
			type = "status_refresh",
			status = { state = "idle", sessions = { saved_failed } },
			clipboard_change_count = 7,
		}, 60)
		local copied = assert(effect_of(saved_effects, "copy_path"))
		assert.equals("~/tmp/screencasts/20261115_142233.mp4", copied.path)
		local saved_notified = assert(effect_of(saved_effects, "notify"))
		assert.equals(
			"Saved locally: ~/tmp/screencasts/20261115_142233.mp4 · Retry from the menu bar",
			saved_notified.notification.body
		)
	end)

	it("requests orphan recovery and ignores subsequent duplicate recovery requests", function()
		local orphan = status_session({
			id = "orphan",
			status = "recording",
			orphaned = true,
			recovered = false,
		})
		local shipping, effects = model.reduce(state("idle"), {
			type = "status_refresh",
			status = { state = "idle", sessions = { orphan } },
		}, 1)
		assert.equals("shipping", shipping.state)
		assert.equals("orphan", assert(effect_of(effects, "recover")).session_id)
		local again, again_effects = model.reduce(shipping, {
			type = "status_refresh",
			status = { state = "idle", sessions = { orphan } },
		}, 2)
		assert.equals("shipping", again.state)
		assert.is_nil(effect_of(again_effects, "recover"))
	end)

	it("keeps doctor probe sessions out of the recording UI", function()
		local probe_active = {
			id = "probe",
			name = "clip",
			state = "recording",
			region = rect(10, 20, 240, 150),
			mic = false,
			probe = true,
			started_at = 10,
			cap_seconds = 8,
			recorder_alive = true,
		}
		local live, live_effects = model.reduce(state("idle"), {
			type = "status_refresh",
			status = { state = "recording", active = probe_active, sessions = {} },
		}, 11)
		assert.equals("idle", live.state)
		assert.is_nil(effect_of(live_effects, "show_chrome"))
		assert.is_nil(effect_of(live_effects, "show_keys"))

		local terminal_probes = {
			status_session({ id = "probe-done", probe = true }),
			status_session({ id = "probe-failed", probe = true, status = "failed" }),
			status_session({ id = "probe-orphan", probe = true, status = "recording", orphaned = true }),
		}
		local after, after_effects = model.reduce(state("idle"), {
			type = "status_refresh",
			status = { state = "idle", sessions = terminal_probes },
		}, 12)
		assert.equals("idle", after.state)
		assert.is_nil(effect_of(after_effects, "notify"))
		assert.is_nil(effect_of(after_effects, "ack"))
		assert.is_nil(effect_of(after_effects, "recover"))

		local view = model.userStatus({
			state = "recording",
			active = probe_active,
			sessions = { terminal_probes[1], status_session({ id = "real" }) },
		})
		assert.equals("idle", view.state)
		assert.is_nil(view.active)
		assert.equals(1, #view.sessions)
		assert.equals("real", view.sessions[1].id)
	end)

	it("keeps a dismissed failure resolved across status refreshes", function()
		local failed = status_session({
			id = "failed",
			status = "failed",
			acked = { notified = true, adopted = true },
		})
		local shown = model.reduce(state("idle", { session = { id = "failed" } }), {
			type = "status_refresh",
			status = { state = "idle", sessions = { failed } },
		}, 1)
		assert.equals("failed", shown.state)

		local dismissed = status_session({
			id = "failed",
			status = "failed",
			acked = { notified = true, adopted = true, dismissed = true },
		})
		assert.is_true(model.isDismissed(dismissed))
		assert.is_false(model.isDismissed(failed))
		local resolved, effects = model.reduce(state("idle", { session = { id = "failed" } }), {
			type = "status_refresh",
			status = { state = "idle", sessions = { dismissed } },
		}, 2)
		assert.equals("idle", resolved.state)
		assert.is_nil(effect_of(effects, "notify"))
	end)
end)

describe("screen recording keys mode", function()
	local function effect_index(effects, kind, from)
		for index = from or 1, #effects do
			if effects[index].type == kind then
				return index
			end
		end
		return nil
	end

	local function recording_active(overrides)
		local active = {
			id = "live",
			name = "clip",
			state = "recording",
			region = rect(10, 20, 300, 200),
			mic = false,
			probe = false,
			started_at = 10,
			cap_seconds = 600,
			recorder_alive = true,
		}
		for key, value in pairs(overrides or {}) do
			active[key] = value
		end
		return active
	end

	local function live_refresh(active)
		return { type = "status_refresh", status = { state = "recording", active = active, sessions = {} } }
	end

	it("normalizes modes and cycles all → chords → off → all", function()
		assert.equals("all", model.KEYS_DEFAULT)
		assert.equals("all", model.normalizeKeysMode(nil, model.KEYS_DEFAULT))
		assert.equals("all", model.normalizeKeysMode("bogus", model.KEYS_DEFAULT))
		assert.equals("chords", model.normalizeKeysMode("chords", model.KEYS_DEFAULT))
		assert.equals("off", model.normalizeKeysMode(nil, "off"))
		assert.equals("off", model.normalizeKeysMode("bogus", "off"))
		assert.equals("off", model.normalizeKeysMode("off", model.KEYS_DEFAULT))
		assert.equals("chords", model.nextKeysMode("all"))
		assert.equals("off", model.nextKeysMode("chords"))
		assert.equals("all", model.nextKeysMode("off"))
		assert.equals("all", model.nextKeysMode("bogus"))
	end)

	it("carries the selection mode into start_recorder and prefers the decoded mode on start_ok", function()
		local selecting = state("selecting")
		local starting, enter_effects = model.reduce(selecting, {
			type = "enter",
			region = rect(20, 30, 800, 450),
			keys = "chords",
		}, 100)
		assert.equals("chords", starting.selection.keys)
		assert.equals("chords", assert(effect_of(enter_effects, "start_recorder")).keys)

		local recording, start_effects = model.reduce(starting, {
			type = "start_ok",
			session = { id = "abc", started_at = 101, keys = "off" },
		}, 101)
		assert.equals("off", recording.session.keys)
		local shown = assert(effect_of(start_effects, "show_keys"))
		assert.equals("abc", shown.session_id)
		assert.equals("off", shown.mode)
		assert.same(rect(20, 30, 800, 450), shown.region)
		assert.is_true(effect_index(start_effects, "show_chrome") < effect_index(start_effects, "show_keys"))
	end)

	it("drops hide_keys before hide_chrome on every stop path", function()
		local clips = {
			chord = { type = "chord" },
			menu = { type = "stop", reason = "menu" },
			sleep = { type = "sleep" },
			lock = { type = "lock" },
			display = { type = "display_loss" },
			discard = { type = "discard_confirmed" },
		}
		for _, event in pairs(clips) do
			local recording = state("recording", {
				session = { id = "one", region = rect(0, 0, 10, 10), keys = "all", started_at = 1 },
			})
			local _, effects = model.reduce(recording, event, 5)
			local hide_keys = assert(effect_index(effects, "hide_keys"), event.type)
			local hide_chrome = assert(effect_index(effects, "hide_chrome"), event.type)
			assert.is_true(hide_keys < hide_chrome)
		end

		local capping = state("recording", {
			session = { id = "one", region = rect(0, 0, 10, 10), keys = "all", started_at = 100 },
		})
		local _, cap_effects = model.reduce(capping, { type = "tick" }, 700)
		assert.equals("cap", assert(effect_of(cap_effects, "stop_recorder")).reason)
		assert.is_true(effect_index(cap_effects, "hide_keys") < effect_index(cap_effects, "hide_chrome"))

		local stopping, chord_effects = model.reduce(
			state("recording", { session = { id = "one", keys = "all", started_at = 1 } }),
			{ type = "chord" },
			6
		)
		assert.equals("stopping", stopping.state)
		assert.is_true(effect_index(chord_effects, "hide_keys") < effect_index(chord_effects, "hide_chrome"))
		assert.is_true(effect_index(chord_effects, "hide_chrome") < effect_index(chord_effects, "flash_shutter"))
		assert.is_true(effect_index(chord_effects, "flash_shutter") < effect_index(chord_effects, "stop_recorder"))

		local _, gone_effects = model.reduce(
			state("recording", { session = { id = "two", keys = "all", started_at = 1 } }),
			{ type = "recorder_gone", id = "two", reason = "cap" },
			7
		)
		assert.is_true(effect_index(gone_effects, "hide_keys") < effect_index(gone_effects, "hide_chrome"))

		local _, done_effects = model.reduce(
			state("stopping", { session = { id = "two", keys = "all", started_at = 1 } }),
			{ type = "stop_done", id = "two" },
			8
		)
		assert.is_true(effect_index(done_effects, "hide_keys") < effect_index(done_effects, "hide_chrome"))
	end)

	it("hides keys on terminal and idle status refreshes", function()
		local done_session = status_session({ id = "one", mp4 = "/tmp/clip.mp4", duration_s = 42, bytes = 10 })
		local done, done_effects = model.reduce(
			state("recording", { session = { id = "one", keys = "all", started_at = 1 } }),
			{ type = "status_refresh", status = { state = "idle", sessions = { done_session } } },
			9
		)
		assert.equals("done", done.state)
		assert.is_true(effect_index(done_effects, "hide_keys") < effect_index(done_effects, "hide_chrome"))

		local idle, idle_effects = model.reduce(
			state("recording", { session = { id = "one", keys = "all", started_at = 1 } }),
			{ type = "status_refresh", status = { state = "idle", sessions = {} } },
			10
		)
		assert.equals("idle", idle.state)
		assert.is_true(effect_index(idle_effects, "hide_keys") < effect_index(idle_effects, "hide_chrome"))
	end)

	it("shows keys on adoption and only on transitions afterwards", function()
		local recording, first = model.reduce(state("idle"), live_refresh(recording_active({ keys = "all" })), 11)
		assert.equals("recording", recording.state)
		assert.equals("all", recording.session.keys)
		assert.is_truthy(effect_of(first, "show_chrome"))
		assert.equals("all", assert(effect_of(first, "show_keys")).mode)

		local same, second = model.reduce(recording, live_refresh(recording_active({ keys = "all" })), 12)
		assert.equals("recording", same.state)
		assert.is_nil(effect_of(second, "show_chrome"))
		assert.is_nil(effect_of(second, "show_keys"))
		assert.is_truthy(effect_of(second, "update_menu"))

		local moved, third = model.reduce(same, live_refresh(recording_active({ id = "live2", keys = "chords" })), 13)
		assert.equals("live2", moved.session.id)
		assert.equals("chords", moved.session.keys)
		assert.is_truthy(effect_of(third, "show_chrome"))
		assert.equals("live2", assert(effect_of(third, "show_keys")).session_id)

		local off, off_effects = model.reduce(state("idle"), live_refresh(recording_active({ keys = "off" })), 14)
		assert.equals("off", off.session.keys)
		assert.equals("off", assert(effect_of(off_effects, "show_keys")).mode)
	end)

	it("prefers the model keys over a stale status value for the same session", function()
		local held = state("recording", {
			session = { id = "sess1", region = rect(0, 0, 10, 10), keys = "chords", started_at = 1 },
		})
		local kept, effects = model.reduce(held, live_refresh(recording_active({ id = "sess1", keys = "all" })), 2)
		assert.equals("chords", kept.session.keys)
		assert.is_nil(effect_of(effects, "show_chrome"))
		assert.is_nil(effect_of(effects, "show_keys"))
	end)

	it("cycles the mode mid-clip, persists it, and ignores cycle_keys elsewhere", function()
		local recording = state("recording", {
			session = { id = "s1", region = rect(1, 2, 30, 40), keys = "all", started_at = 1 },
		})
		local chords, chord_effects = model.reduce(recording, { type = "cycle_keys" }, 2)
		assert.equals("chords", chords.session.keys)
		local shown = assert(effect_of(chord_effects, "show_keys"))
		assert.equals("s1", shown.session_id)
		assert.equals("chords", shown.mode)
		assert.same(rect(1, 2, 30, 40), shown.region)
		local persisted = assert(effect_of(chord_effects, "persist_keys"))
		assert.equals("s1", persisted.session_id)
		assert.equals("chords", persisted.mode)
		assert.is_true(effect_index(chord_effects, "show_keys") < effect_index(chord_effects, "persist_keys"))
		assert.is_true(effect_index(chord_effects, "persist_keys") < effect_index(chord_effects, "update_menu"))

		local off = model.reduce(chords, { type = "cycle_keys" }, 3)
		assert.equals("off", off.session.keys)
		local all, _ = model.reduce(off, { type = "cycle_keys" }, 4)
		assert.equals("all", all.session.keys)

		local broken = state("recording", {
			session = { id = "s1", region = rect(1, 2, 30, 40), keys = "bogus", started_at = 1 },
		})
		local reset = model.reduce(broken, { type = "cycle_keys" }, 5)
		assert.equals("all", reset.session.keys)

		for _, name in ipairs({ "idle", "selecting", "starting", "stopping", "shipping", "done", "failed" }) do
			local unchanged, ignored =
				model.reduce(state(name, { session = { id = "s1", keys = "all" } }), { type = "cycle_keys" }, 6)
			assert.equals(name, unchanged.state)
			assert.equals(0, #ignored)
		end
	end)

	it("tolerates missing and bogus keys in status parsing", function()
		local missing = model.parseStatus({ schema = 1, active = recording_active(), sessions = {} })
		assert.is_nil(missing.reason)
		assert.equals("off", missing.active.keys)

		local bogus = model.parseStatus({
			schema = 1,
			active = recording_active({ keys = "yelling" }),
			sessions = { status_session({ id = "s", keys = "yelling" }) },
		})
		assert.is_nil(bogus.reason)
		assert.equals("off", bogus.active.keys)
		assert.equals("off", bogus.sessions[1].keys)

		local kept = model.parseStatus({
			schema = 1,
			active = recording_active({ keys = "chords" }),
			sessions = { status_session({ id = "s", keys = "all" }) },
		})
		assert.equals("chords", kept.active.keys)
		assert.equals("all", kept.sessions[1].keys)
	end)

	it("renders the keys menu row, badge, and hint for every mode", function()
		local labels = { all = "Show Keys: All", chords = "Show Keys: Chords Only", off = "Show Keys: Off" }
		for _, mode in ipairs({ "all", "chords", "off" }) do
			local items = model.menuItems(state("recording", {
				session = { region = rect(0, 0, 1280, 720), keys = mode },
			}))
			assert.equals("info", items[2].kind)
			assert.equals(labels[mode], items[3].segments[1].text)
			assert.equals("cycle_keys", items[3].action)
		end
		assert.equals("● REC · KEYS · 1280 × 720", model.selectorBadge({ region = rect(0, 0, 1280, 720) }))
		assert.equals(
			"● REC · MIC · CHORDS · 1280 × 720",
			model.selectorBadge({ region = rect(0, 0, 1280, 720), mic = true, keys = "chords" })
		)
		assert.equals("● REC", model.selectorBadgeText({ keys = "off" }))
		assert.is_truthy(model.selectorHint({ keys = "off" }):find("K: keys off", 1, true))
	end)
end)

describe("screen recording chrome geometry", function()
	it("places all strips and bracket segments outside the recording region", function()
		local screen = rect(-500, 0, 1800, 1000)
		local regions = {
			rect(-500, 0, 400, 300),
			rect(900, 700, 400, 300),
			rect(-200, 300, 900, 500),
			rect(-500, 0, 1800, 1000),
		}
		for _, region in ipairs(regions) do
			local layout = model.chromeLayout(region, screen)
			assert.is_truthy(layout.strips.top)
			assert.is_truthy(layout.strips.bottom)
			assert.is_truthy(layout.strips.left)
			assert.is_truthy(layout.strips.right)
			for _, strip in pairs(layout.strips) do
				assert.is_true(separated_by_gap(strip, region, model.CHROME_GAP))
			end
			assert.equals(8, #layout.brackets)
			for _, bracket in ipairs(layout.brackets) do
				assert.is_true(separated_by_gap(bracket, region, model.CHROME_GAP))
			end
			if region.w == screen.w and region.h == screen.h then
				assert.equals("hidden", layout.pill.placement)
			end
		end
	end)

	it("keeps every generated piece outside randomized regions at display edges", function()
		local screen = rect(0, 0, 1440, 900)
		local regions = {
			rect(0, 0, 200, 160),
			rect(1240, 0, 200, 160),
			rect(0, 740, 200, 160),
			rect(1240, 740, 200, 160),
		}
		for index = 1, 80 do
			local x = (index * 137) % 1240
			local y = (index * 71) % 740
			table.insert(regions, rect(x, y, 200, 160))
		end
		for _, region in ipairs(regions) do
			local layout = model.chromeLayout(region, screen)
			for _, strip in pairs(layout.strips) do
				assert.is_true(separated_by_gap(strip, region, model.CHROME_GAP))
			end
			for _, bracket in ipairs(layout.brackets) do
				assert.is_true(separated_by_gap(bracket, region, model.CHROME_GAP))
			end
			if layout.pill.frame then
				assert.is_true(separated_by_gap(layout.pill.frame, region, model.CHROME_GAP))
			end
		end
	end)

	it("chooses the pill placement in the specified priority order", function()
		assert.equals(232, model.PILL_WIDTH)
		local screen = rect(0, 0, 1440, 900)
		assert.equals("bottom_right", model.chromeLayout(rect(200, 200, 500, 300), screen).pillPlacement)
		assert.equals("top_right", model.chromeLayout(rect(200, 700, 500, 180), screen).pillPlacement)
		assert.equals("right", model.chromeLayout(rect(900, 20, 300, 860), screen).pillPlacement)
		assert.equals("hidden", model.chromeLayout(rect(0, 0, 1300, 880), screen).pillPlacement)
	end)

	it("returns an empty safe layout for invalid geometry", function()
		local layout = model.chromeLayout(rect(1, 1, -2, 3), rect(0, 0, 10, 10))
		assert.equals("invalid region or screen frame", layout.reason)
		assert.equals(0, #layout.brackets)
		assert.equals("hidden", layout.pillPlacement)
	end)
end)

describe("screen recording presentation helpers", function()
	it("formats the normal, armed, and discarded pill copy", function()
		assert.same({ left = "0:42", right = "⌃⌥⇧ V stop · X discard" }, model.pillText("normal", 42))
		assert.same({ left = "✕ Discard 0:42?", right = "⌃⌥⇧X again" }, model.pillText("armed", 42))
		assert.same({ center = "✕ Recording discarded" }, model.pillText("discarded", 42))
		local chord_key = model.CHORD.key
		model.CHORD.key = "escape"
		assert.equals("⌃⌥⇧ ⎋ stop · X discard", model.pillText("normal", 0).right)
		model.CHORD.key = chord_key
	end)

	it("places a floating pill below the usable screen top", function()
		assert.same({ x = 284, y = 37, w = 232, h = 30 }, model.floatingPillFrame(rect(-100, 25, 1000, 800)))
		assert.is_nil(model.floatingPillFrame(rect(0, 0, 0, 0)))
	end)

	it("formats elapsed time and warning tone", function()
		assert.equals("0:00", model.formatElapsed(-1))
		assert.equals("9:00", model.formatElapsed(540.9))
		assert.equals("10:00", model.formatElapsed(600))
		assert.equals("accent", model.timerTone(539.9))
		assert.equals("warn", model.timerTone(540))
	end)

	it("builds menu title segments and action rows from the state", function()
		local title = model.menuTitle(
			state("recording", {
				session = { started_at = 100, mic = true },
			}),
			640
		)
		assert.equals("● 9:00 · 1:00 left · MIC", title[1].text)
		assert.equals("warn", title[1].role)
		assert.equals(0, #model.menuTitle("idle", 0))
		local armed_title = model.menuTitle({
			state = "recording",
			session = { started_at = 100 },
			discard_remaining = 2,
		}, 142)
		assert.equals("✕ Discard? 0:42", armed_title[1].text)
		assert.equals("accent", armed_title[1].role)
		assert.equals(0, #model.menuTitle({ state = "stopping", discarding = true }, 0))

		local items = model.menuItems(
			state("recording", {
				session = {
					started_at = 100,
					region = rect(0, 0, 1280, 720),
					display_name = "Built-in Retina Display",
					mic = false,
				},
			}),
			142
		)
		assert.equals("header", items[1].kind)
		assert.equals("Show Keys: Off", items[3].segments[1].text)
		assert.equals("cycle_keys", items[3].action)
		assert.equals("Stop & Upload  " .. model.CHORD_LABEL, items[4].segments[1].text)
		assert.equals("stop_upload", items[4].action)
		assert.equals("Discard Recording…  " .. model.DISCARD_CHORD_LABEL, items[5].segments[1].text)
		assert.equals("discard", items[5].action)
		local armed_items = model.menuItems({
			state = "recording",
			session = { started_at = 100 },
			discard_remaining = 2,
		}, 142)
		assert.equals("✕ Discard recording? · 0:42", armed_items[1].segments[1].text)
		assert.same({ "discard_now", "keep_recording", "stop_upload" }, {
			armed_items[2].action,
			armed_items[3].action,
			armed_items[4].action,
		})
		assert.equals("Discard Now  " .. model.DISCARD_CHORD_LABEL, armed_items[2].segments[1].text)
		assert.equals(0, #model.menuItems({ state = "stopping", discarding = true }, 0))
		local failed = model.menuItems("failed")
		assert.same({ "retry", "reveal", "show_log", "dismiss" }, {
			failed[2].action,
			failed[3].action,
			failed[4].action,
			failed[5].action,
		})
	end)

	it("builds mic-aware selector badge and hint", function()
		assert.equals("● REC · KEYS · 1280 × 720", model.selectorBadge({ region = rect(0, 0, 1280, 720) }))
		assert.equals(
			"● REC · MIC · KEYS · 1280 × 720",
			model.selectorBadge({ region = rect(0, 0, 1280, 720), mic = true })
		)
		assert.equals("● REC · MIC · CHORDS", model.selectorBadgeText({ mic = true, keys = "chords" }))
		assert.equals("● REC", model.selectorBadgeText({ keys = "off" }))
		assert.is_truthy(model.selectorHint({ mic = false }):find("M: mic off", 1, true))
		assert.is_truthy(model.selectorHint({ mic = true }):find("M: mic on", 1, true))
		assert.is_truthy(model.selectorHint({}):find("K: keys all", 1, true))
		assert.is_truthy(model.selectorHint({ keys = "chords" }):find("K: keys chords", 1, true))
		assert.is_truthy(model.selectorHint({}):find("F: full screen · W: window", 1, true))
		assert.is_truthy(model.selectorHint({}):find("Esc or " .. model.CHORD_LABEL .. ": cancel", 1, true))
	end)

	it("formats host outcomes, byte sizes, and clipboard decisions", function()
		assert.equals("Apollo + Athena", model.hostsLabel({ apollo = "ok", athena = "ok" }))
		assert.equals("Athena · apollo failed", model.hostsLabel({ apollo = "failed", athena = "ok" }))
		assert.equals(
			"Athena · apollo skipped (low disk)",
			model.hostsLabel({ apollo = "skipped", athena = "ok" }, { apollo = "low disk" })
		)
		assert.equals("4.8 MB", model.formatBytes(4800000))
		assert.equals("0 B", model.formatBytes(-1))
		assert.is_true(model.clipboardDecision(4, 4, false))
		assert.is_false(model.clipboardDecision(4, 5, false))
		assert.is_false(model.clipboardDecision(4, 4, true))
		assert.is_false(model.clipboardDecision(nil, nil, false))
	end)

	it("builds the normal, partial, skipped, cap, recovered, and failed notifications", function()
		local base = {
			id = "done",
			name = "clip",
			status = "done",
			mp4 = "/Users/bbugyi/tmp/screencasts/clip.mp4",
			duration_s = 42,
			bytes = 4800000,
			hosts = { apollo = "ok", athena = "ok" },
		}
		local done = model.notification(base, { copied = true })
		assert.equals("done", done.kind)
		assert.equals("Recording uploaded", done.title)
		assert.is_truthy(done.body:find("path copied", 1, true))
		assert.is_nil(done.action)
		assert.is_nil(done.poster)
		assert.equals("~/tmp/screencasts/clip.mp4", done.copy_path)
		assert.is_truthy(done.body:find("~/tmp/screencasts/clip.mp4", 1, true))

		local partial_session = {}
		for key, value in pairs(base) do
			partial_session[key] = value
		end
		partial_session.hosts = { apollo = "failed", athena = "ok" }
		local partial = model.notification(partial_session, {})
		assert.equals("partial", partial.kind)
		assert.is_truthy(partial.subtitle:find("Athena · apollo failed", 1, true))
		assert.equals("~/tmp/screencasts/clip.mp4 · clipboard kept", partial.body)

		local skipped_session = {}
		for key, value in pairs(base) do
			skipped_session[key] = value
		end
		skipped_session.hosts = { apollo = "skipped", athena = "ok" }
		skipped_session.host_detail = { apollo = "low disk" }
		local skipped = model.notification(skipped_session, {})
		assert.equals("skipped", skipped.kind)
		assert.is_truthy(skipped.subtitle:find("apollo skipped (low disk)", 1, true))

		local cap_session = {}
		for key, value in pairs(base) do
			cap_session[key] = value
		end
		cap_session.stop_reason = "cap"
		cap_session.duration_s = 600
		local capped = model.notification(cap_session, { copied = true })
		assert.is_truthy(capped.subtitle:find("Stopped at 10:00 cap", 1, true))

		local recovered = model.notification(base, { recovered = true })
		assert.equals("Recovered recording uploaded", recovered.title)

		local failed_session = {}
		for key, value in pairs(base) do
			failed_session[key] = value
		end
		failed_session.status = "failed"
		failed_session.hosts = { apollo = "failed", athena = "failed" }
		local failed = model.notification(failed_session, {})
		assert.equals("failed", failed.kind)
		assert.equals("Recording not uploaded", failed.title)
		assert.is_truthy(failed.body:find("Saved locally:", 1, true))
		assert.is_truthy(failed.body:find("Retry from the menu bar", 1, true))
		assert.is_truthy(failed.body:find("~/tmp/screencasts/clip.mp4", 1, true))
		assert.equals("~/tmp/screencasts/clip.mp4", failed.copy_path)
	end)

	it("names the failure reason when no clip was saved and keeps the saved-clip wording otherwise", function()
		local omitted_mp4 = model.notification({
			id = "s1",
			name = "20261115_142233",
			status = "failed",
			error = "raw has no video stream (truncated capture)",
			hosts = { apollo = "pending", athena = "pending" },
		}, {})
		assert.equals("failed", omitted_mp4.kind)
		assert.equals("Recording not uploaded", omitted_mp4.title)
		assert.equals("No clip saved: raw has no video stream (truncated capture)", omitted_mp4.body)
		assert.equals("~/tmp/screencasts/20261115_142233.mp4", omitted_mp4.copy_path)

		local empty_mp4 = model.notification({
			id = "s2",
			name = "20261115_142233",
			status = "failed",
			mp4 = "",
			error = "raw has no video stream (truncated capture)",
			hosts = { apollo = "pending", athena = "pending" },
		}, {})
		assert.equals("failed", empty_mp4.kind)
		assert.equals("Recording not uploaded", empty_mp4.title)
		assert.equals("No clip saved: raw has no video stream (truncated capture)", empty_mp4.body)
		assert.equals("~/tmp/screencasts/20261115_142233.mp4", empty_mp4.copy_path)

		local saved_mp4 = model.notification({
			id = "s3",
			name = "20261115_142233",
			status = "failed",
			mp4 = "/Users/bbugyi/tmp/screencasts/20261115_142233.mp4",
			error = "upload failed (apollo: failed, athena: failed)",
			hosts = { apollo = "failed", athena = "failed" },
		}, {})
		assert.equals("Saved locally: ~/tmp/screencasts/20261115_142233.mp4 · Retry from the menu bar", saved_mp4.body)
		assert.equals("~/tmp/screencasts/20261115_142233.mp4", saved_mp4.copy_path)

		local saved_mov = model.notification({
			id = "s4",
			name = "20261115_142233",
			status = "failed",
			mp4 = "/Users/bbugyi/tmp/screencasts/20261115_142233.mov",
			error = "upload failed (apollo: failed, athena: failed)",
			hosts = { apollo = "failed", athena = "failed" },
		}, {})
		assert.equals("Saved locally: ~/tmp/screencasts/20261115_142233.mov · Retry from the menu bar", saved_mov.body)
		assert.equals("~/tmp/screencasts/20261115_142233.mov", saved_mov.copy_path)

		local empty_error = model.notification({
			id = "s5",
			name = "20261115_142233",
			status = "failed",
			mp4 = "",
			error = "",
			hosts = { apollo = "failed", athena = "failed" },
		}, {})
		assert.equals(
			"Saved locally: ~/tmp/screencasts/20261115_142233.mp4 · Retry from the menu bar",
			empty_error.body
		)
	end)
end)

describe("screen recording status parser", function()
	local valid_active = {
		id = "live",
		name = "clip",
		state = "recording",
		region = rect(20, 30, 800, 450),
		mic = false,
		probe = false,
		started_at = 100,
		cap_seconds = 600,
		recorder_alive = true,
	}

	it("accepts schema 1 active and session data", function()
		local parsed = model.parseStatus({ schema = 1, active = valid_active, sessions = {} })
		assert.equals("recording", parsed.state)
		local expected = { keys = "off" }
		for key, value in pairs(valid_active) do
			expected[key] = value
		end
		assert.same(expected, parsed.active)
		assert.equals(0, #parsed.sessions)
		local no_active = model.parseStatus({ schema = 1, sessions = {} })
		assert.equals("idle", no_active.state)
	end)

	it("degrades malformed top-level data and unsupported schemas to idle", function()
		assert.equals("status is not an object", model.parseStatus("bad").reason)
		assert.equals("unsupported status schema", model.parseStatus({ schema = 2, sessions = {} }).reason)
		assert.equals("sessions is not an array", model.parseStatus({ schema = 1 }).reason)
	end)

	it("rejects malformed active state and region fields", function()
		local malformed = {}
		for key, value in pairs(valid_active) do
			malformed[key] = value
		end
		malformed.state = "uploading"
		assert.equals(
			"invalid active recording",
			model.parseStatus({ schema = 1, active = malformed, sessions = {} }).reason
		)
		malformed.state = "recording"
		malformed.region = rect(0, 0, 0, 10)
		assert.equals(
			"invalid active recording",
			model.parseStatus({ schema = 1, active = malformed, sessions = {} }).reason
		)
	end)

	it("rejects malformed session entries and non-array keys", function()
		local invalid_session = { id = "x", name = "clip", status = "unknown" }
		local invalid = model.parseStatus({ schema = 1, active = nil, sessions = { invalid_session } })
		assert.equals("invalid session at index 1", invalid.reason)
		local invalid_array = { schema = 1, sessions = { named = true } }
		assert.equals("sessions is not an array", model.parseStatus(invalid_array).reason)
	end)

	it("accepts regionless imports through shipping and notifies without an ack", function()
		local imported = status_session({
			id = "imported",
			stop_reason = "import",
			region = rect(0, 0, 0, 0),
			mp4 = "/tmp/screencasts/imported.mp4",
		})
		for _, phase in ipairs({ "recording", "finalizing", "encoding", "uploading", "done", "failed" }) do
			imported.status = phase
			local parsed = model.parseStatus({ schema = 1, sessions = { imported, status_session() } })
			assert.is_nil(parsed.reason)
			assert.equals(2, #parsed.sessions)
		end
		imported.status = "done"
		local parsed = model.parseStatus({ schema = 1, sessions = { imported } })
		local _, effects = model.reduce(state("idle"), { type = "status_refresh", status = parsed }, 120)
		assert.equals("imported", effect_of(effects, "notify").session_id)
		assert.is_nil(effect_of(effects, "ack"))
		assert.is_nil(effect_of(effects, "copy_path"))
	end)

	it("keeps invalid capture regions and malformed import sentinels invalid", function()
		local session = status_session({ region = rect(0, 0, 0, 0), stop_reason = "chord" })
		assert.equals("invalid session at index 1", model.parseStatus({ schema = 1, sessions = { session } }).reason)
		session.stop_reason = "import"
		for _, region in ipairs({ rect(0, 0, -1, 0), rect(1, 0, 0, 0), rect(0, 0, 0, 10), {} }) do
			session.region = region
			assert.equals(
				"invalid session at index 1",
				model.parseStatus({ schema = 1, sessions = { session } }).reason
			)
		end
		local active = {}
		for key, value in pairs(valid_active) do
			active[key] = value
		end
		active.region = rect(0, 0, 0, 0)
		active.stop_reason = "import"
		assert.equals(
			"invalid active recording",
			model.parseStatus({ schema = 1, active = active, sessions = {} }).reason
		)
	end)

	it("validates session upload states, host results, and acknowledgement types", function()
		local session = status_session({
			id = "done",
			hosts = { apollo = "ok", athena = "pending" },
			acked = { notified = false, adopted = true },
		})
		local parsed = model.parseStatus({ schema = 1, sessions = { session } })
		assert.equals("idle", parsed.state)
		assert.equals(1, #parsed.sessions)
		session.hosts.apollo = "unknown"
		assert.equals("invalid session at index 1", model.parseStatus({ schema = 1, sessions = { session } }).reason)
		session.hosts.apollo = "ok"
		session.acked.notified = "false"
		assert.equals("invalid session at index 1", model.parseStatus({ schema = 1, sessions = { session } }).reason)
		session.acked = { notified = true, adopted = true, dismissed = true }
		assert.equals(1, #model.parseStatus({ schema = 1, sessions = { session } }).sessions)
		session.acked.dismissed = "yes"
		assert.equals("invalid session at index 1", model.parseStatus({ schema = 1, sessions = { session } }).reason)
	end)
end)
